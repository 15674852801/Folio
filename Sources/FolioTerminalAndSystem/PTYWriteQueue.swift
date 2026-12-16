import Darwin
import Foundation
import os

/// Bounded, non-blocking write queue for a POSIX descriptor (the PTY master).
///
/// `enqueue(_:)` may be called from the main thread (keyboard input, paste, commands). It only
/// copies bytes into a bounded pending buffer under a lock — it never performs a blocking write.
/// A dedicated serial queue drains the buffer using a `DispatchSourceWrite` that is armed only
/// while bytes are pending and disarmed when the buffer empties (an always-writable pipe would
/// otherwise deliver writable events continuously).
///
/// The queue owns the descriptor it is created with:
/// - `cancel()` stops accepting data, clears pending bytes, cancels the write source, and waits
///   for any in-flight write handler to finish. It does not close the descriptor.
/// - `cancelAndClose()` does the above and then closes the descriptor exactly once, after the
///   barrier guarantees no handler can still be using it.
///
/// `deinit` performs `cancelAndClose()` so a dropped queue never leaks the descriptor.
final class PTYWriteQueue: @unchecked Sendable {
    /// Called at most once per overflow burst when incoming bytes had to be dropped because the
    /// pending buffer reached `maxPendingBytes`. The burst ends when pending bytes drain empty.
    var onOverflow: (@Sendable () -> Void)?

    /// Maximum number of bytes kept pending (default 4 MiB, comfortably larger than a 512 KiB
    /// paste).
    let maxPendingBytes: Int

    private struct State {
        var fd: Int32
        var pending: Data = Data()
        /// Number of leading bytes of `pending` already written to the descriptor.
        var pendingOffset: Int = 0
        var source: DispatchSourceWrite?
        var sourceResumed: Bool = false
        var cancelled: Bool = false
        var closed: Bool = false
        /// Set after a fatal write error (e.g. the peer closed); future enqueues are ignored.
        var broken: Bool = false
        var overflowNotified: Bool = false
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let writeQueue: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()

    init(
        fd: Int32,
        maxPendingBytes: Int = 4 * 1024 * 1024,
        queue: DispatchQueue? = nil,
        onOverflow: (@Sendable () -> Void)? = nil
    ) {
        self.maxPendingBytes = max(0, maxPendingBytes)
        self.onOverflow = onOverflow
        let workQueue = queue ?? DispatchQueue(label: "com.folio.terminal.pty.write", qos: .userInitiated)
        self.writeQueue = workQueue
        self.lock = OSAllocatedUnfairLock(initialState: State(fd: fd))
        workQueue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        cancelAndClose()
    }

    // MARK: - Diagnostics

    /// Bytes accepted and waiting to be flushed to the descriptor.
    var pendingByteCount: Int {
        lock.withLock { max(0, $0.pending.count - $0.pendingOffset) }
    }

    /// Backing storage currently held by the pending buffer (pending bytes plus any not-yet
    /// compacted prefix already written).
    var bufferedByteCount: Int {
        lock.withLock { $0.pending.count }
    }

    var isCancelled: Bool {
        lock.withLock { $0.cancelled }
    }

    var isClosed: Bool {
        lock.withLock { $0.closed }
    }

    // MARK: - Enqueue

    /// Enqueues `data` for asynchronous writing and returns immediately.
    ///
    /// If the pending buffer would exceed `maxPendingBytes`, the excess is dropped (keeping the
    /// buffer and memory bounded) and `onOverflow` is invoked once for the burst. Returns `false`
    /// when the queue is cancelled/closed/broken or some bytes were dropped.
    @discardableResult
    func enqueue(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }

        let outcome: (acceptedAll: Bool, notifyOverflow: Bool) = lock.withLock { state in
            guard !state.cancelled, !state.closed, !state.broken else {
                return (false, false)
            }
            var acceptedAll = true
            var notifyOverflow = false
            let pendingBytes = state.pending.count - state.pendingOffset
            let capacity = max(0, maxPendingBytes - pendingBytes)
            if data.count <= capacity {
                state.pending.append(data)
            } else {
                acceptedAll = false
                if capacity > 0 {
                    state.pending.append(data.prefix(capacity))
                }
                if !state.overflowNotified {
                    state.overflowNotified = true
                    notifyOverflow = true
                }
            }
            if state.pending.count > state.pendingOffset {
                armSourceLocked(&state)
            }
            return (acceptedAll, notifyOverflow)
        }

        if outcome.notifyOverflow {
            onOverflow?()
        }
        return outcome.acceptedAll
    }

    // MARK: - Cancellation & Teardown

    /// Stops accepting data, clears pending bytes, cancels the write source, and waits for any
    /// in-flight write handler to finish. The descriptor stays open (see `cancelAndClose()`).
    /// Safe to call from any thread; idempotent.
    func cancel() {
        lock.withLock { state in
            guard !state.cancelled else { return }
            state.cancelled = true
            state.pending = Data()
            state.pendingOffset = 0
            state.overflowNotified = false
            if let source = state.source {
                if !state.sourceResumed {
                    // A suspended dispatch source never delivers cancellation until resumed.
                    state.sourceResumed = true
                    source.resume()
                }
                source.cancel()
            }
        }
        // Serial-queue barrier: once this returns no write handler can still touch the fd, and
        // any later handler observes `cancelled` before using it.
        if !isOnWriteQueue {
            writeQueue.sync {}
        }
    }

    /// Cancels the queue and closes the owned descriptor exactly once. Safe to call repeatedly
    /// and from any thread.
    func cancelAndClose() {
        cancel()
        let fdToClose: Int32? = lock.withLock { state in
            guard !state.closed else { return nil }
            state.closed = true
            let fd = state.fd
            state.fd = -1
            return fd >= 0 ? fd : nil
        }
        if let fd = fdToClose {
            Darwin.close(fd)
        }
    }

    // MARK: - Source Management (lock held by caller)

    private var isOnWriteQueue: Bool {
        DispatchQueue.getSpecific(key: queueKey) != nil
    }

    /// Creates/arms the write source. Called with the lock held; `resume()`/`suspend()` are
    /// balanced under the same lock so concurrent enqueue/drain cannot unbalance them.
    private func armSourceLocked(_ state: inout State) {
        if state.source == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: state.fd, queue: writeQueue)
            source.setEventHandler { [weak self] in
                self?.drain()
            }
            state.source = source
        }
        guard let source = state.source, !state.sourceResumed else { return }
        state.sourceResumed = true
        source.resume()
    }

    private func suspendSourceLocked(_ state: inout State) {
        guard state.sourceResumed, let source = state.source else { return }
        state.sourceResumed = false
        source.suspend()
    }

    /// Drops the already-written prefix once it is worth compacting, keeping memory bounded
    /// (`pendingByteCount <= maxPendingBytes` plus at most ~64 KiB of written prefix).
    private func compactPendingLocked(_ state: inout State) {
        let offset = state.pendingOffset
        guard offset > 0 else { return }
        guard offset >= 64 * 1024 || offset * 2 >= state.pending.count else { return }
        state.pending = Data(state.pending[offset...])
        state.pendingOffset = 0
    }

    // MARK: - Drain (runs on writeQueue)

    private enum DrainStep {
        case stop
        case write(fd: Int32, snapshot: Data, offset: Int, length: Int)
    }

    private func drain() {
        while true {
            let step: DrainStep = lock.withLock { state in
                guard !state.cancelled, !state.closed, !state.broken, state.fd >= 0 else {
                    return .stop
                }
                let pendingBytes = state.pending.count - state.pendingOffset
                guard pendingBytes > 0 else { return .stop }
                return .write(
                    fd: state.fd,
                    snapshot: state.pending,
                    offset: state.pendingOffset,
                    length: pendingBytes
                )
            }

            switch step {
            case .stop:
                return

            case .write(let fd, let snapshot, let offset, let length):
                // The snapshot shares storage copy-on-write with `state.pending`; concurrent
                // appends copy instead of mutating these bytes, so the write can run without
                // holding the lock.
                let written = snapshot.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(fd, base.advanced(by: offset), length)
                }

                if written > 0 {
                    let shouldContinue: Bool = lock.withLock { state in
                        guard !state.cancelled, !state.closed, !state.broken else { return false }
                        state.pendingOffset += written
                        if state.pendingOffset >= state.pending.count {
                            // Buffer drained: release storage and disarm the source until the
                            // next enqueue; a new overflow burst may then notify again.
                            state.pending = Data()
                            state.pendingOffset = 0
                            state.overflowNotified = false
                            suspendSourceLocked(&state)
                            return false
                        }
                        compactPendingLocked(&state)
                        return true
                    }
                    if !shouldContinue { return }
                } else if written == 0 {
                    // No progress; stay armed for the next writable event.
                    return
                } else {
                    let error = errno
                    if error == EINTR { continue }
                    if error == EAGAIN || error == EWOULDBLOCK { return }
                    // Fatal write error (e.g. EIO/EPIPE after the peer closed): drop pending
                    // bytes and stop arming the source so the handler cannot spin.
                    lock.withLock { state in
                        guard !state.cancelled, !state.closed else { return }
                        state.broken = true
                        state.pending = Data()
                        state.pendingOffset = 0
                        state.overflowNotified = false
                        suspendSourceLocked(&state)
                    }
                    return
                }
            }
        }
    }
}

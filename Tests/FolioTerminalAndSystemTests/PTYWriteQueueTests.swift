import Darwin
import Foundation
import Testing
@testable import FolioTerminalAndSystem

// MARK: - Pipe Test Helpers

private struct PipeTestError: Error {}

/// Creates a real pipe with both ends non-blocking (the PTY master is configured O_NONBLOCK, and
/// the tests poll the read end without parking a thread).
private func makeNonBlockingPipe() throws -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { throw PipeTestError() }
    for fd in fds {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }
    return (fds[0], fds[1])
}

private let fillerByte: UInt8 = 0x5A
private let fillerChunk = [UInt8](repeating: fillerByte, count: 4096)

/// Fills the pipe's write end until the kernel reports EAGAIN (no reader consuming).
private func fillPipeToEAGAIN(_ writeFD: Int32) -> Int {
    var total = 0
    while true {
        let written = fillerChunk.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.write(writeFD, base, raw.count)
        }
        if written > 0 {
            total += written
            continue
        }
        if written < 0 && errno == EINTR { continue }
        break
    }
    return total
}

/// Deterministic byte pattern so ordering and integrity can be verified byte-for-byte.
private func makePattern(count: Int, seed: UInt8) -> Data {
    var data = Data(capacity: count)
    var value = seed
    for _ in 0..<count {
        data.append(value)
        value &+= 1
    }
    return data
}

/// Reads exactly `count` bytes from a non-blocking fd, polling until the deadline.
private func readExactly(_ count: Int, from fd: Int32, timeout: Duration = .seconds(5)) async -> Data {
    let deadline = ContinuousClock.now + timeout
    var data = Data()
    data.reserveCapacity(count)
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while data.count < count {
        let readCount = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.read(fd, base, raw.count)
        }
        if readCount > 0 {
            data.append(contentsOf: buffer[0..<readCount])
            continue
        }
        if readCount == 0 { break }
        let error = errno
        if error == EINTR { continue }
        if error == EAGAIN || error == EWOULDBLOCK {
            if ContinuousClock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(2))
            continue
        }
        break
    }
    return data
}

private func waitUntil(
    timeout: Duration = .seconds(3),
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

// MARK: - Tests

@Suite("PTY Write Queue Tests")
struct PTYWriteQueueTests {
    @Test("512 KiB paste enqueues immediately on a full pipe and arrives intact and in order")
    func enqueueLargePayloadWhenPipeFullReturnsImmediately() async throws {
        let (readFD, writeFD) = try makeNonBlockingPipe()
        defer { close(readFD) }

        // Reader is not consuming: fill the pipe until the write end reports EAGAIN.
        let fillerCount = fillPipeToEAGAIN(writeFD)
        #expect(fillerCount > 0)

        let overflowCount = LockedCounter()
        // Default bound is 4 MiB: a 512 KiB paste must fit completely.
        let queue = PTYWriteQueue(fd: writeFD) {
            overflowCount.increment()
        }
        #expect(queue.maxPendingBytes == 4 * 1024 * 1024)

        let payload = makePattern(count: 512 * 1024, seed: 0x21)

        // The enqueue call runs on the "main thread" side: it must only buffer and return.
        let enqueueStart = ContinuousClock.now
        queue.enqueue(payload)
        let enqueueElapsed = ContinuousClock.now - enqueueStart

        #expect(enqueueElapsed < .milliseconds(200))
        #expect(queue.pendingByteCount == payload.count)
        #expect(overflowCount.value == 0)
        #expect(!queue.isCancelled)

        // Resume reading: the writable-source drain must deliver every queued byte in order,
        // after the filler that was already sitting in the pipe.
        let received = await readExactly(fillerCount + payload.count, from: readFD)
        #expect(received.count == fillerCount + payload.count)
        let fillerPrefix = received.prefix(fillerCount)
        #expect(fillerPrefix.allSatisfy { $0 == fillerByte })
        let queued = Data(received.suffix(payload.count))
        #expect(queued == payload)

        let drained = await waitUntil { queue.pendingByteCount == 0 }
        #expect(drained)
        #expect(queue.bufferedByteCount == 0)
        #expect(overflowCount.value == 0)

        queue.cancelAndClose()
        #expect(queue.isClosed)
    }

    @Test("Multiple enqueues preserve FIFO byte order across writable events")
    func multipleEnqueuesPreserveOrder() async throws {
        let (readFD, writeFD) = try makeNonBlockingPipe()
        defer { close(readFD) }
        let fillerCount = fillPipeToEAGAIN(writeFD)

        let queue = PTYWriteQueue(fd: writeFD)
        let chunkA = makePattern(count: 100 * 1024, seed: 0x01)
        let chunkB = makePattern(count: 100 * 1024, seed: 0x41)
        let chunkC = makePattern(count: 80 * 1024, seed: 0x81)
        let expected = chunkA + chunkB + chunkC

        let start = ContinuousClock.now
        queue.enqueue(chunkA)
        queue.enqueue(chunkB)
        queue.enqueue(chunkC)
        #expect(ContinuousClock.now - start < .milliseconds(200))
        #expect(queue.pendingByteCount == expected.count)

        let received = await readExactly(fillerCount + expected.count, from: readFD)
        #expect(received.count == fillerCount + expected.count)
        #expect(Data(received.suffix(expected.count)) == expected)

        let drained = await waitUntil { queue.pendingByteCount == 0 }
        #expect(drained)
        queue.cancelAndClose()
    }

    @Test("Bounded buffer drops excess data, reports overflow once per burst, and stays bounded")
    func boundedBufferOverflow() async throws {
        let (readFD, writeFD) = try makeNonBlockingPipe()
        defer { close(readFD) }
        let fillerCount = fillPipeToEAGAIN(writeFD)

        let overflowCount = LockedCounter()
        let maxPending = 1024
        let queue = PTYWriteQueue(fd: writeFD, maxPendingBytes: maxPending) {
            overflowCount.increment()
        }
        #expect(queue.maxPendingBytes == maxPending)

        let first = makePattern(count: 700, seed: 0x10)
        let second = makePattern(count: 700, seed: 0x50)
        let third = makePattern(count: 100, seed: 0x90)

        // 700 accepted.
        queue.enqueue(first)
        #expect(queue.pendingByteCount == 700)
        #expect(queue.bufferedByteCount == 700)
        #expect(overflowCount.value == 0)

        // Only 324 of the next 700 fit; the remaining 376 are dropped and the burst is reported.
        queue.enqueue(second)
        #expect(queue.pendingByteCount == maxPending)
        #expect(queue.bufferedByteCount == maxPending)
        #expect(overflowCount.value == 1)

        // Further excess in the same burst is dropped silently (still reported only once).
        queue.enqueue(third)
        #expect(queue.pendingByteCount == maxPending)
        #expect(queue.bufferedByteCount <= maxPending + 64 * 1024)
        #expect(overflowCount.value == 1)

        let acceptedSecond = Data(second.prefix(maxPending - first.count))
        let expected = first + acceptedSecond
        #expect(expected.count == maxPending)

        // The reader receives exactly the accepted bytes in order: dropped bytes never appear.
        let received = await readExactly(fillerCount + expected.count, from: readFD)
        #expect(received.count == fillerCount + expected.count)
        // Exactly the accepted prefix is delivered; the dropped bytes never appear.
        #expect(Data(received.suffix(expected.count)) == expected)

        let drained = await waitUntil { queue.pendingByteCount == 0 }
        #expect(drained)
        #expect(queue.bufferedByteCount == 0)

        // The burst ended when the buffer emptied. Refill the pipe and overflow again: the new
        // burst reports one more overflow.
        let refill = fillPipeToEAGAIN(writeFD)
        #expect(refill > 0)
        let largeBurst = makePattern(count: 2048, seed: 0xC0)
        queue.enqueue(largeBurst)
        #expect(queue.pendingByteCount == maxPending)
        #expect(overflowCount.value == 2)

        // Teardown clears the pending bytes and closes the descriptor without delivering them.
        queue.cancelAndClose()
        #expect(queue.pendingByteCount == 0)
        #expect(queue.isClosed)
    }

    @Test("cancel while the pipe is full clears pending, stops writes, and keeps the fd open")
    func cancelWhilePipeFullClearsPending() async throws {
        let (readFD, writeFD) = try makeNonBlockingPipe()
        defer { close(readFD) }
        let fillerCount = fillPipeToEAGAIN(writeFD)

        let overflowCount = LockedCounter()
        let queue = PTYWriteQueue(fd: writeFD, maxPendingBytes: 512 * 1024) {
            overflowCount.increment()
        }
        let payload = makePattern(count: 512 * 1024, seed: 0x33)

        queue.enqueue(payload)
        #expect(queue.pendingByteCount == payload.count)

        let cancelStart = ContinuousClock.now
        queue.cancel()
        let cancelElapsed = ContinuousClock.now - cancelStart
        #expect(cancelElapsed < .milliseconds(500))
        #expect(queue.isCancelled)
        #expect(!queue.isClosed)
        #expect(queue.pendingByteCount == 0)
        #expect(queue.bufferedByteCount == 0)
        #expect(overflowCount.value == 0)

        // The descriptor is still open after cancel() alone (cancelAndClose owns the close).
        #expect(fcntl(writeFD, F_GETFD) != -1)

        // The queued payload was cleared before it could be written: only the original filler is
        // in the pipe, and no queued byte reaches the reader.
        let filler = await readExactly(fillerCount, from: readFD)
        #expect(filler.count == fillerCount)
        #expect(filler.allSatisfy { $0 == fillerByte })
        // Nothing else becomes readable after draining the filler.
        try await Task.sleep(for: .milliseconds(30))
        let extra = await readExactly(1, from: readFD, timeout: .milliseconds(100))
        #expect(extra.isEmpty)

        // Further enqueues are ignored after cancellation.
        queue.enqueue(makePattern(count: 128, seed: 0x01))
        #expect(queue.pendingByteCount == 0)

        queue.cancelAndClose()
        #expect(queue.isClosed)
        errno = 0
        #expect(fcntl(writeFD, F_GETFD) == -1)
        #expect(errno == EBADF)
    }

    @Test("Early terminate while the pipe is full returns promptly, clears pending, and closes cleanly")
    func earlyCancelAndCloseWhilePipeFull() async throws {
        let (readFD, writeFD) = try makeNonBlockingPipe()
        defer { close(readFD) }
        let fillerCount = fillPipeToEAGAIN(writeFD)
        #expect(fillerCount > 0)

        let overflowCount = LockedCounter()
        let queue = PTYWriteQueue(fd: writeFD, maxPendingBytes: 4 * 1024 * 1024) {
            overflowCount.increment()
        }
        let payload = makePattern(count: 512 * 1024, seed: 0x77)

        let enqueueStart = ContinuousClock.now
        queue.enqueue(payload)
        #expect(ContinuousClock.now - enqueueStart < .milliseconds(200))
        #expect(queue.pendingByteCount == payload.count)

        // Terminate/stop while the reader has never consumed anything and the pipe is full.
        let closeStart = ContinuousClock.now
        queue.cancelAndClose()
        let closeElapsed = ContinuousClock.now - closeStart

        #expect(closeElapsed < .milliseconds(500))
        #expect(queue.isCancelled)
        #expect(queue.isClosed)
        #expect(queue.pendingByteCount == 0)
        #expect(queue.bufferedByteCount == 0)
        #expect(overflowCount.value == 0)

        // The owned descriptor is closed exactly once and further enqueues are ignored.
        errno = 0
        #expect(fcntl(writeFD, F_GETFD) == -1)
        #expect(errno == EBADF)

        queue.enqueue(makePattern(count: 64, seed: 0x05))
        #expect(queue.pendingByteCount == 0)
        queue.cancel()
        queue.cancelAndClose()
        #expect(queue.isClosed)

        // The read end can still be drained/closed without deadlocking on any queue state.
        _ = await readExactly(fillerCount, from: readFD)
    }

    @Test("Enqueue called from the main actor returns immediately even on a full pipe")
    @MainActor
    func enqueueFromMainActorReturnsImmediately() async throws {
        let (readFD, writeFD) = try makeNonBlockingPipe()
        defer { close(readFD) }
        let fillerCount = fillPipeToEAGAIN(writeFD)
        #expect(fillerCount > 0)

        let queue = PTYWriteQueue(fd: writeFD, maxPendingBytes: 4 * 1024 * 1024)
        let payload = makePattern(count: 512 * 1024, seed: 0x44)

        // This runs on the main actor: the paste entry point must only enqueue and return.
        let start = ContinuousClock.now
        queue.enqueue(payload)
        let elapsed = ContinuousClock.now - start

        #expect(elapsed < .milliseconds(200))
        #expect(queue.pendingByteCount == payload.count)

        // Teardown from the main actor also completes promptly and drops the pending bytes.
        let cancelStart = ContinuousClock.now
        queue.cancelAndClose()
        #expect(ContinuousClock.now - cancelStart < .milliseconds(500))
        #expect(queue.pendingByteCount == 0)
        #expect(queue.isClosed)
    }

    @Test("Data enqueued after the descriptor is closed is ignored and no queue state is leaked")
    func enqueueAfterCloseIsIgnored() throws {
        let (readFD, writeFD) = try makeNonBlockingPipe()
        defer { close(readFD) }

        // Keep the pipe full so the pending bytes stay observable until teardown.
        _ = fillPipeToEAGAIN(writeFD)
        let queue = PTYWriteQueue(fd: writeFD, maxPendingBytes: 4096)
        let accepted = queue.enqueue(Data(repeating: 0x11, count: 128))
        #expect(accepted)
        #expect(queue.pendingByteCount == 128)

        queue.cancelAndClose()
        #expect(queue.pendingByteCount == 0)

        let acceptedAfterClose = queue.enqueue(Data(repeating: 0x22, count: 128))
        #expect(!acceptedAfterClose)
        #expect(queue.pendingByteCount == 0)
        #expect(queue.bufferedByteCount == 0)
    }
}

import Foundation

// MARK: - Non-blocking async test primitives
//
// Tests in this target run concurrently on Swift's cooperative thread pool. Blocking a
// cooperative thread (a synchronous sleep or semaphore wait) inside an async test or a
// synchronous callback invoked by a Swift task can starve the pool and produce cascading,
// unrelated timeouts across the suite. The helpers below only ever suspend via continuations,
// or briefly hold an NSLock for an O(1) state update; they never wait on a thread.

/// Pure async start gate (actor + `CheckedContinuation`): a test task suspends at `wait()` until
/// the test has armed its cancellation trigger and calls `open()`. No thread is blocked.
actor AsyncStartGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if isOpen {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

/// One-shot, non-blocking async signal that can be raised from synchronous callbacks or GCD
/// queues (via the synchronous, thread-safe `signal()`) and awaited from async tests with a
/// timeout. A timed-out wait unregisters its continuation, so a later signal can never
/// double-resume it. Binary waits after a signal succeed immediately.
final class AsyncTestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    /// Marks the signal as raised and wakes every current waiter. Safe from any thread; never
    /// blocks (the lock is only held for dictionary mutations, and continuations are resumed
    /// after unlocking).
    func signal() {
        lock.lock()
        signaled = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for (_, continuation) in pending {
            continuation.resume(returning: true)
        }
    }

    /// Suspends until `signal()` is called or `timeout` seconds elapse.
    /// - Returns: `true` when signaled, `false` on timeout (or task cancellation).
    func waitForSignal(timeout: TimeInterval) async -> Bool {
        let alreadySignaled = lock.withLock { signaled }
        if alreadySignaled { return true }

        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if signaled {
                    lock.unlock()
                    continuation.resume(returning: true)
                    return
                }
                waiters[id] = continuation
                lock.unlock()

                // Timeout runs in a detached task so sleeping never occupies a cooperative thread
                // that another test needs. `expire` unregisters the waiter atomically with signal.
                let delay = UInt64(max(0, timeout) * 1_000_000_000)
                Task.detached { [weak self] in
                    try? await Task.sleep(nanoseconds: delay)
                    self?.expire(id)
                }
            }
        } onCancel: {
            expire(id)
        }
    }

    private func expire(_ id: UUID) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(returning: false)
    }
}

/// Synchronous `onStep` observer that cancels an in-flight operation at a deterministic
/// preprocessing step without ever blocking the task or the cooperative pool.
///
/// The test creates the operation task so that it first awaits `startGate.wait()`, then arms
/// `arm { task.cancel() }`, then opens the start gate. When the operation's synchronous step hook
/// reaches `step >= targetStep`, `observe` invokes the armed trigger. `Task.cancel()` is an
/// instantaneous, thread-safe flag update; the cancellation checkpoint immediately after the hook
/// (or the next step for a detached listing task cancelled via `AsyncThrowingStream.onTermination`)
/// throws `CancellationError`. No synchronous sleep or semaphore wait is involved.
final class StepCancellationGate: @unchecked Sendable {
    let targetStep: Int
    let startGate = AsyncStartGate()

    private let lock = NSLock()
    private var trigger: (@Sendable () -> Void)?
    private var triggered = false
    private var observed = 0
    private var maxStep = 0
    private var observedTaskCancellation = false
    private var triggerTime: Date?
    private var finishTime: Date?

    init(targetStep: Int) {
        self.targetStep = targetStep
    }

    /// Installs the cancellation action. Must be called after the task is created (and before the
    /// start gate opens) so the task cannot reach `targetStep` before the trigger is armed.
    func arm(_ cancelTrigger: @escaping @Sendable () -> Void) {
        lock.withLock { trigger = cancelTrigger }
    }

    /// Synchronous step hook invoked by the operation. Counts steps and, at the first step
    /// at/after `targetStep`, fires the armed non-blocking cancellation trigger exactly once.
    func observe(_ step: Int) {
        var cancelTrigger: (@Sendable () -> Void)?
        lock.lock()
        observed += 1
        maxStep = max(maxStep, step)
        if !triggered && step >= targetStep {
            triggered = true
            cancelTrigger = trigger
            triggerTime = Date()
        }
        lock.unlock()

        if let cancelTrigger {
            cancelTrigger()
        }
        // Direct cancellation on the current task is visible immediately; for a detached listing
        // task cancelled through `AsyncThrowingStream.onTermination`, a later step (if any) sees
        // `Task.isCancelled` before the cancellation checkpoint throws.
        if Task.isCancelled {
            lock.withLock { observedTaskCancellation = true }
        }
    }

    /// True once the gate fired its cancellation trigger (preprocessing genuinely started).
    var hasEntered: Bool { lock.withLock { triggered } }
    var didTriggerCancellation: Bool { lock.withLock { triggered } }
    var observedStepCount: Int { lock.withLock { observed } }
    var maxObservedStep: Int { lock.withLock { maxStep } }
    /// True when the current task was directly observed as cancelled after the trigger.
    var didObserveTaskCancellation: Bool { lock.withLock { observedTaskCancellation } }
    /// True when the gate fired its non-blocking cancellation trigger and/or observed
    /// `Task.isCancelled` inside the operation. The `CancellationError` outcome separately proves
    /// that the operation actually honoured cancellation.
    var sawTaskCancellation: Bool { lock.withLock { observedTaskCancellation || triggered } }
    /// Marks the operation as returned (call from a `defer` inside the tested task). Together
    /// with the trigger instant this measures cancellation response *inside* the task, without
    /// counting how long the test runner takes to resume the awaiting test task under load.
    func markFinished() {
        lock.withLock { finishTime = Date() }
    }

    /// Time between firing cancellation and the tested task returning; nil when the trigger
    /// never fired or the task never returned.
    var elapsedSinceCancellation: TimeInterval? {
        lock.withLock {
            guard let triggerTime, let finishTime else { return nil }
            return finishTime.timeIntervalSince(triggerTime)
        }
    }
}

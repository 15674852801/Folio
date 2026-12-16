import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - R4-07: `waitForJob` must wait through the background `isPausable` admission window
//
// A sync `enqueue` returns its `UUID` before the actor has registered the job: `actor.enqueue`
// first suspends in `resolvePausability` (background ZIP evaluation) before inserting into
// `jobs`. Previously `waitForJob` only checked `jobs`/history, so a caller that waited once during
// that window (production `WorkspaceViewModel.refreshAfterJob`) got `nil` and silently missed the
// failure toast / cache invalidation / pane refresh.
//
// The fix has two layers:
//   * actor: `admittingJobIDs` marks in-flight admissions; `actor.waitForJob(id)` suspends a
//     continuation while the id is admitting; rejected admissions wake waiters with `nil`.
//   * engine: `pendingAdmittedEnqueueTasks` tracks the registration task so `engine.waitForJob`
//     awaits it before asking the actor (covering the "task not yet inside the actor" window and
//     concurrent `waitForJob` during `enqueueAsync`).
//
// Evaluator gates below are non-blocking (actor + `CheckedContinuation` + lock-only O(1) state):
// no `usleep`, no semaphore waits, no blocking of cooperative threads.

/// Non-blocking evaluator gate: the injected async `pausabilityEvaluator` suspends in
/// `enterAndWait()` until the test calls `open()`. Uses only an actor and continuations.
private actor EvaluatorAdmissionGate {
    private var opened = false
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    /// Called by the evaluator: signals that the admission is suspended in background evaluation,
    /// then awaits release.
    func enterAndWait() async {
        entered = true
        let pendingEntered = enteredWaiters
        enteredWaiters.removeAll()
        for waiter in pendingEntered {
            waiter.resume()
        }
        if opened { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if opened {
                continuation.resume()
            } else {
                releaseWaiters.append(continuation)
            }
        }
    }

    /// Suspends until the evaluator has entered the gate (deterministic; no polling/sleeping).
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if entered {
                continuation.resume()
            } else {
                enteredWaiters.append(continuation)
            }
        }
    }

    /// Releases the suspended evaluator.
    func open() {
        opened = true
        let pendingRelease = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in pendingRelease {
            waiter.resume()
        }
    }
}

/// Actor-isolated invocation counter for the injected evaluator (no global mutable state).
private actor AdmissionCounter {
    private var count = 0

    func increment() {
        count += 1
    }

    var value: Int { count }
}

/// Non-blocking one-shot result signal: `resolve` wakes every waiter; `waitResolved(timeout:)`
/// suspends until resolved or times out. The lock is only held for O(1) state mutations — no
/// thread is ever blocked, and a timed-out wait unregisters its continuation so it can never be
/// double-resumed.
private final class SnapshotSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var snapshot: TransferJobSnapshot?
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func resolve(_ snapshot: TransferJobSnapshot?) {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        self.snapshot = snapshot
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for (_, continuation) in pending {
            continuation.resume(returning: true)
        }
    }

    /// Suspends until resolved or `timeout` elapses. Returns `true` when resolved in time.
    func waitResolved(timeout: TimeInterval) async -> Bool {
        if lock.withLock({ resolved }) { return true }
        let id = UUID()
        let timeoutTask = Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
            self?.expire(id)
        }
        defer { timeoutTask.cancel() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            lock.lock()
            if resolved {
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            waiters[id] = continuation
            lock.unlock()
        }
    }

    private func expire(_ id: UUID) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(returning: false)
    }

    var isResolved: Bool { lock.withLock { resolved } }
    var value: TransferJobSnapshot? { lock.withLock { snapshot } }
}

private func makeR4TempDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
private func makeR4Engine(
    evaluator: @escaping @Sendable (String) async -> Bool
) -> TransferQueueEngine {
    let router = VFSRouter(registerDefaults: false)
    router.register(LocalFileProvider())
    return TransferQueueEngine(
        router: router,
        conflictResolver: ConflictResolver(),
        undoManager: nil,
        cutboard: nil,
        maxConcurrentJobs: 2,
        pausabilityEvaluator: evaluator
    )
}

@MainActor
private func r4WaitForCondition(
    timeout: TimeInterval = 5,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@MainActor
private func r4WaitForActorCondition(
    timeout: TimeInterval = 5,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !(await condition()) {
        if Date() >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

@Suite("R4-07: waitForJob across background isPausable admission")
@MainActor
final class R4WaitForJobAdmissionTests {
    private let root: URL

    init() throws {
        root = try makeR4TempDir("R4WaitForJobAdmission")
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeArchiveURL(name: String, bytes: Data) throws -> URL {
        let url = root.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6)).zip")
        try bytes.write(to: url)
        return url
    }

    private func makeDestinationURL() -> URL {
        root.appendingPathComponent("dest-\(UUID().uuidString.prefix(6))", isDirectory: true)
    }

    /// A real ZIP whose member is flagged encrypted: `ArchiveUtility` rejects it with a clear error
    /// before creating the destination, so the extract job deterministically ends in `.failed`.
    private func encryptedZIPData() -> Data {
        buildZIP(entries: [("secret.txt", Data("r4-07-secret".utf8), 0, true)])
    }

    /// A valid stored ZIP: extraction completes and leaves `hello.txt` in the destination.
    private func validZIPData() -> Data {
        buildZIP(entries: [("hello.txt", Data("r4-07-payload".utf8), 0, false)])
    }

    // MARK: - (A) Engine sync entry + exactly one waitForJob

    @Test("R4-07: engine.waitForJob (one call) waits through a delayed pausability evaluation and returns the final failed snapshot")
    func engineWaitForJobWaitsThroughDelayedEvaluation() async throws {
        let gate = EvaluatorAdmissionGate()
        let counter = AdmissionCounter()
        let engine = makeR4Engine { path in
            await gate.enterAndWait()
            await counter.increment()
            return ArchiveUtility.isZIPExtractionPausable(atPath: path)
        }
        let archiveURL = try makeArchiveURL(name: "encrypted", bytes: encryptedZIPData())
        let destURL = makeDestinationURL()

        // REAL sync entry: returns immediately while the actor registers/evaluates asynchronously.
        let jobID = try #require(engine.enqueueExtract(
            archiveURI: FileURI.fileURL(archiveURL),
            to: FileURI.fileURL(destURL)
        ))
        #expect(engine.pendingAdmittedEnqueueCount == 1)

        // Wait until the background pausability evaluation is suspended at the non-blocking gate.
        await gate.waitUntilEntered()
        #expect(await counter.value == 0, "the evaluation must still be suspended at the gate")

        // The ONE waitForJob call, made during the admission window (no retry loop).
        let signal = SnapshotSignal()
        let waitTask = Task {
            let snapshot = await engine.waitForJob(jobID)
            signal.resolve(snapshot)
        }
        // Let the waiter enter waitForJob and suspend on the pending admission task. With the
        // pre-R4-07 behavior it would return nil here immediately and resolve the signal.
        for _ in 0..<5 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(80))
        #expect(!signal.isResolved, "waitForJob must not return while the admission is suspended in pausability evaluation")
        #expect(engine.historyJobs.isEmpty, "no job history may exist while the admission is still being evaluated")

        // Release the delayed evaluation; the encrypted archive then fails extraction cleanly.
        await gate.open()
        let resolved = await signal.waitResolved(timeout: 10)
        #expect(resolved, "waitForJob must return after the admitted job completes")
        if !resolved { return }
        _ = await waitTask.value

        let snapshot = try #require(signal.value, "waitForJob must return the final snapshot, not nil")
        #expect(snapshot.id == jobID)
        #expect(snapshot.kind == .extract)
        #expect(snapshot.isPausable == false, "the encrypted archive's encrypted member is not pausable")
        guard case .failed(let failureMessage) = snapshot.status else {
            Issue.record("Expected the encrypted archive extraction to fail, got \(snapshot.status)")
            return
        }
        #expect(failureMessage.contains("加密"), "unexpected extraction failure: \(failureMessage)")
        #expect(snapshot.errorMessage == failureMessage)
        // Both the delayed evaluation and the actual extraction finished before waitForJob returned.
        #expect(await counter.value == 1, "the evaluator must have completed exactly once")
        let actorSnapshot = await engine.actor.currentSnapshot()
        #expect(actorSnapshot.activeJobs.isEmpty)
        #expect(actorSnapshot.historyJobs.contains { $0.id == jobID && $0.status == snapshot.status })
        #expect(await engine.actor.completionWaiterCountForTesting == 0)
        #expect(engine.pendingAdmittedEnqueueTaskCount == 0)
        #expect(engine.pendingAdmittedEnqueueCount == 0)
    }

    // MARK: - (B1) Direct actor.waitForJob during a delayed evaluation

    @Test("R4-07: direct actor.waitForJob registers a waiter during delayed evaluation and returns the final completed snapshot")
    func actorWaitForJobWaitsThroughDelayedEvaluation() async throws {
        let gate = EvaluatorAdmissionGate()
        let counter = AdmissionCounter()
        let evaluator: @Sendable (String) async -> Bool = { path in
            await gate.enterAndWait()
            await counter.increment()
            return ArchiveUtility.isZIPExtractionPausable(atPath: path)
        }
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let actor = TransferQueueActor(
            router: router,
            conflictResolver: ConflictResolver(),
            maxConcurrentJobs: 1,
            onSnapshot: { _ in await Task.yield() },
            pausabilityEvaluator: evaluator
        )
        let archiveURL = try makeArchiveURL(name: "valid", bytes: validZIPData())
        let destURL = makeDestinationURL()
        let id = UUID()

        // Start a direct actor admission with a known id; it suspends in resolvePausability.
        let enqueueTask = Task.detached {
            await actor.enqueue(
                id: id,
                kind: .extract,
                sources: [FileURI.fileURL(archiveURL)],
                destinationDirectory: FileURI.fileURL(destURL)
            )
        }
        await gate.waitUntilEntered()
        #expect(await actor.admittingJobCountForTesting == 1, "the admission must be tracked in admittingJobIDs")
        #expect(await actor.currentSnapshot().activeJobs.isEmpty)

        // Direct actor.waitForJob during the admission window must register a waiter, not return nil.
        let signal = SnapshotSignal()
        let waiterTask = Task {
            let snapshot = await actor.waitForJob(id)
            signal.resolve(snapshot)
        }
        let waiterRegistered = await r4WaitForActorCondition { await actor.completionWaiterCountForTesting == 1 }
        #expect(waiterRegistered, "actor.waitForJob must suspend a continuation while the job is still admitting")
        #expect(!signal.isResolved, "waitForJob must not return while the admission is suspended")
        #expect(await actor.admittingJobCountForTesting == 1)

        // Release evaluation: the job registers, extracts the valid ZIP and finishes; the waiter
        // resumes with the final snapshot.
        await gate.open()
        let admitted = await enqueueTask.value
        #expect(admitted == id)
        let resolved = await signal.waitResolved(timeout: 10)
        #expect(resolved, "the waiter must be resumed with the final snapshot")
        if !resolved { return }
        _ = await waiterTask.value

        let snapshot = try #require(signal.value, "waitForJob must return the final snapshot, not nil")
        #expect(snapshot.id == id)
        #expect(snapshot.status == .completed)
        #expect(snapshot.isPausable == true)
        #expect(try Data(contentsOf: destURL.appendingPathComponent("hello.txt")) == Data("r4-07-payload".utf8))
        #expect(await counter.value == 1, "the evaluator must have completed exactly once")
        #expect(await actor.completionWaiterCountForTesting == 0, "no completion waiter may leak")
        #expect(await actor.admittingJobCountForTesting == 0, "no admission may remain in flight")
        let actorSnapshot = await actor.currentSnapshot()
        #expect(actorSnapshot.activeJobs.isEmpty)
        #expect(actorSnapshot.historyJobs.contains { $0.id == id })
    }

    // MARK: - (B2) Rejected-during-evaluation wakes the direct actor waiter with nil

    @Test("R4-07: direct actor.waitForJob wakes promptly with nil when the admission is rejected during pausability evaluation")
    func actorWaitForJobWakesWithNilWhenAdmissionRejectedDuringEvaluation() async throws {
        let gate = EvaluatorAdmissionGate()
        let evaluator: @Sendable (String) async -> Bool = { _ in
            await gate.enterAndWait()
            return false
        }
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let actor = TransferQueueActor(
            router: router,
            conflictResolver: ConflictResolver(),
            maxConcurrentJobs: 1,
            onSnapshot: { _ in await Task.yield() },
            pausabilityEvaluator: evaluator
        )
        let archiveURL = try makeArchiveURL(name: "rejected", bytes: Data("rejected-before-extraction".utf8))
        let destURL = makeDestinationURL()
        let id = UUID()

        let enqueueTask = Task.detached {
            await actor.enqueue(
                id: id,
                kind: .extract,
                sources: [FileURI.fileURL(archiveURL)],
                destinationDirectory: FileURI.fileURL(destURL)
            )
        }
        await gate.waitUntilEntered()
        #expect(await actor.admittingJobCountForTesting == 1)

        // Waiter registers while the admission is suspended in evaluation.
        let signal = SnapshotSignal()
        let waiterTask = Task {
            let snapshot = await actor.waitForJob(id)
            signal.resolve(snapshot)
        }
        let waiterRegistered = await r4WaitForActorCondition { await actor.completionWaiterCountForTesting == 1 }
        #expect(waiterRegistered)
        #expect(!signal.isResolved)

        // Suspend the actor-level admission gate while evaluation is in flight, then release: the
        // admission is rejected (returns nil) and must wake the waiter with nil, never hang.
        await actor.suspendEnqueuesForRelaunch()
        await gate.open()

        let admitted = await enqueueTask.value
        #expect(admitted == nil, "the admission must be rejected after the gate was suspended mid-evaluation")
        let resolved = await signal.waitResolved(timeout: 5)
        #expect(resolved, "waitForJob must wake promptly with nil when the admission is rejected")
        if !resolved { return }
        _ = await waiterTask.value

        #expect(signal.value == nil, "a rejected admission must resolve waitForJob with nil")
        #expect(await actor.completionWaiterCountForTesting == 0, "the rejected admission must not leak continuations")
        #expect(await actor.admittingJobCountForTesting == 0)
        let actorSnapshot = await actor.currentSnapshot()
        #expect(actorSnapshot.activeJobs.isEmpty, "no job may be created for a rejected admission")
        #expect(actorSnapshot.historyJobs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: destURL.path), "no extraction destination may be created")
        // A later waitForJob for the rejected id returns nil immediately without hanging or leaking.
        #expect(await actor.waitForJob(id) == nil)
        #expect(await actor.completionWaiterCountForTesting == 0)
    }

    // MARK: - (A/D) Engine sync enqueue rejected during evaluation

    @Test("R4-07: engine.waitForJob wakes promptly with nil when a pending sync admission is rejected during evaluation")
    func engineWaitForJobWakesWithNilWhenPendingAdmissionIsRejected() async throws {
        let gate = EvaluatorAdmissionGate()
        let engine = makeR4Engine { _ in
            await gate.enterAndWait()
            return false
        }
        let archiveURL = try makeArchiveURL(name: "pending-reject", bytes: Data("rejected-before-extraction".utf8))
        let destURL = makeDestinationURL()

        let jobID = try #require(engine.enqueueExtract(
            archiveURI: FileURI.fileURL(archiveURL),
            to: FileURI.fileURL(destURL)
        ))
        #expect(engine.pendingAdmittedEnqueueCount == 1)
        #expect(engine.pendingAdmittedEnqueueTaskCount == 1)
        await gate.waitUntilEntered()

        let signal = SnapshotSignal()
        let waitTask = Task {
            let snapshot = await engine.waitForJob(jobID)
            signal.resolve(snapshot)
        }
        for _ in 0..<5 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(60))
        #expect(!signal.isResolved, "waitForJob must wait for the pending admission task, not return nil early")

        // Suspend the actor gate while evaluation is in flight, then release: the actor rejects the
        // pending admission (nil); the engine task cleans up and the waiter receives nil.
        await engine.actor.suspendEnqueuesForRelaunch()
        await gate.open()

        let resolved = await signal.waitResolved(timeout: 5)
        #expect(resolved, "waitForJob must wake promptly with nil when the pending admission is rejected")
        if !resolved { return }
        _ = await waitTask.value
        #expect(signal.value == nil)
        #expect(engine.pendingAdmittedEnqueueTaskCount == 0, "the pending admission task entry must be removed")
        #expect(engine.pendingAdmittedEnqueueCount == 0)
        #expect(engine.rejectedEnqueueCount == 1, "a rejected admission must be counted")
        let actorSnapshot = await engine.actor.currentSnapshot()
        #expect(actorSnapshot.activeJobs.isEmpty)
        #expect(actorSnapshot.historyJobs.isEmpty)
        #expect(await engine.actor.admittingJobCountForTesting == 0)
        #expect(await engine.actor.completionWaiterCountForTesting == 0)
        #expect(!FileManager.default.fileExists(atPath: destURL.path))
        engine.resumeNewEnqueues()
    }

    // MARK: - Concurrent waitForJob during an in-flight enqueueAsync admission

    @Test("R4-07: engine.waitForJob called while enqueueAsync is still in the admission window waits for the final snapshot")
    func engineWaitForJobWaitsForInFlightAsyncEnqueueAdmission() async throws {
        let gate = EvaluatorAdmissionGate()
        let counter = AdmissionCounter()
        let engine = makeR4Engine { path in
            await gate.enterAndWait()
            await counter.increment()
            return ArchiveUtility.isZIPExtractionPausable(atPath: path)
        }
        let archiveURL = try makeArchiveURL(name: "async-encrypted", bytes: encryptedZIPData())
        let destURL = makeDestinationURL()

        // Start the async enqueue; it registers its pending admission task on the MainActor before
        // the actor admission completes.
        let enqueueTask = Task {
            await engine.enqueueAsync(
                kind: .extract,
                sources: [FileURI.fileURL(archiveURL)],
                destinationDirectory: FileURI.fileURL(destURL)
            )
        }
        let pendingObserved = await r4WaitForCondition(timeout: 5) {
            engine.pendingAdmittedEnqueueCount == 1 && engine.pendingAdmittedEnqueueTaskCount == 1
        }
        #expect(pendingObserved, "enqueueAsync must expose its pending admission while it awaits the actor")
        let jobID = try #require(engine.pendingAdmittedEnqueueIDsForTesting.first)

        // The admission is suspended in the delayed background evaluation.
        await gate.waitUntilEntered()

        // A concurrent caller waits for the same id while enqueueAsync is still in flight.
        let signal = SnapshotSignal()
        let waitTask = Task {
            let snapshot = await engine.waitForJob(jobID)
            signal.resolve(snapshot)
        }
        for _ in 0..<5 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(60))
        #expect(!signal.isResolved, "waitForJob must wait for an in-flight async admission instead of returning nil")

        await gate.open()
        let resolved = await signal.waitResolved(timeout: 10)
        #expect(resolved, "waitForJob must return the final snapshot after the async admission completes")
        if !resolved { return }
        _ = await waitTask.value

        let snapshot = try #require(signal.value, "waitForJob must return the final snapshot, not nil")
        #expect(snapshot.id == jobID)
        guard case .failed(let failureMessage) = snapshot.status else {
            Issue.record("Expected the encrypted archive extraction to fail, got \(snapshot.status)")
            return
        }
        #expect(failureMessage.contains("加密"), "unexpected extraction failure: \(failureMessage)")
        let registered = await enqueueTask.value
        #expect(registered == jobID, "enqueueAsync must return the id of the job it admitted")
        #expect(await counter.value == 1)
        #expect(engine.pendingAdmittedEnqueueTaskCount == 0)
        #expect(engine.pendingAdmittedEnqueueCount == 0)
        #expect(engine.rejectedEnqueueCount == 0)
        #expect(await engine.actor.completionWaiterCountForTesting == 0)
    }

    // MARK: - Unknown ids stay a prompt nil

    @Test("R4-07: waitForJob returns nil immediately for an id that was never admitted or registered")
    func waitForJobReturnsNilForUnknownID() async throws {
        let engine = makeR4Engine { _ in true }
        let unknown = UUID()
        #expect(await engine.waitForJob(unknown) == nil)
        #expect(await engine.actor.waitForJob(unknown) == nil)
        #expect(await engine.actor.completionWaiterCountForTesting == 0)
        #expect(await engine.actor.admittingJobCountForTesting == 0)
        #expect(engine.pendingAdmittedEnqueueTaskCount == 0)
        #expect(engine.pendingAdmittedEnqueueCount == 0)
    }
}

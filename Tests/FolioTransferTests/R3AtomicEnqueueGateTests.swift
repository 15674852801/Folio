import AppKit
import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - R3-15: Atomic enqueue gate & explicit enqueue failures
//
// The update-relaunch gate must be atomic with respect to the async actor registration:
//   * a sync `enqueue` admitted on the MainActor but not yet registered/published blocks the gate,
//   * `trySuspendNewEnqueuesForRelaunchIfIdle()` only reports idle when pending admissions, active
//     jobs and conflict prompts are all absent — and suspends both MainActor + actor admission,
//   * rejected enqueue APIs return `nil` / `[]` (never a fake UUID) and create no job/history,
//   * `resumeNewEnqueues()` clears both gates; an immediate sync enqueue after resume cannot race
//     the async actor-side resume.

private func makeGateTempDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Non-blocking evaluator gate for the in-flight admission test: the async evaluator marks entry
/// and suspends on a continuation until the test releases it. No thread is ever blocked.
private actor EvaluatorAdmissionGate {
    private var started = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func markStartedAndWait() async {
        started = true
        if released { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if released {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    var hasStarted: Bool { started }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

@MainActor
private func gateWaitForCondition(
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

/// `enqueue` (sync) admits on the MainActor and registers asynchronously; `waitForJob` returns
/// nil for an id that has not reached the actor yet, so poll until it is registered/completed.
@MainActor
private func gateAwaitJob(
    _ engine: TransferQueueEngine,
    id: UUID,
    timeout: TimeInterval = 8
) async -> TransferJobSnapshot? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let job = await engine.waitForJob(id) {
            return job
        }
        if let history = engine.historyJobs.first(where: { $0.id == id }) {
            return history
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await engine.waitForJob(id)
}

@Suite("R3-15: atomic enqueue gate & explicit enqueue failures")
@MainActor
final class R3AtomicEnqueueGateTests {
    private let root: URL

    init() throws {
        root = try makeGateTempDir("R3AtomicGate")
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Harness

    private struct LocalFixture {
        let source: FileURI
        let destination: FileURI
        let destinationURL: URL
        let sourceURL: URL
    }

    private func makeLocalFixture() throws -> LocalFixture {
        let fm = FileManager.default
        let sourceDir = root.appendingPathComponent("src-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let destDir = root.appendingPathComponent("dst-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("payload.txt")
        try Data("r3-atomic-gate-payload".utf8).write(to: sourceURL)
        return LocalFixture(
            source: FileURI.fileURL(sourceURL),
            destination: FileURI.fileURL(destDir),
            destinationURL: destDir,
            sourceURL: sourceURL
        )
    }

    private func makeBlockingRemoteEngine() -> (engine: TransferQueueEngine, destination: FileURI, remoteSource: FileURI) {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(GateBlockingRemoteProvider())
        let destinationURL = root.appendingPathComponent("remote-dst-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: nil,
            maxConcurrentJobs: 1
        )
        let remoteSource = FileURI.remote(scheme: .sftp, host: "gate-host", path: "/big.bin")
        return (engine, FileURI.fileURL(destinationURL), remoteSource)
    }

    // MARK: - Gate vs. sync-enqueue interleaving

    @Test("R3-15: a sync enqueue admitted on the MainActor but not yet registered blocks the atomic gate; active job blocks; idle passes")
    func syncEnqueueAdmittedBeforeActorRegistrationBlocksGate() async throws {
        let (engine, destination, remoteSource) = makeBlockingRemoteEngine()

        // Admit synchronously on the MainActor. The actor registration task has not run yet: the
        // job is "admitted but not yet registered/published" when the gate is attempted in this
        // same MainActor turn.
        let jobID = try #require(engine.enqueueCopy(sources: [remoteSource], to: destination))
        #expect(engine.pendingAdmittedEnqueueCount == 1)
        #expect(!engine.hasActiveJobs, "the published snapshot is still empty during the pending window")

        let suspendedWhilePending = await engine.trySuspendNewEnqueuesForRelaunchIfIdle()
        #expect(suspendedWhilePending == false, "the atomic gate must not pass while an admitted sync enqueue is pending registration")
        #expect(!engine.newEnqueuesSuspendedForRelaunch, "a refused gate attempt must roll back / not set the MainActor gate")
        #expect(engine.isAcceptingNewEnqueues)
        #expect(await engine.actor.isEnqueuesSuspendedForRelaunch == false)

        // Once the job is running/active, the gate still refuses.
        let active = await gateWaitForCondition(timeout: 5) {
            engine.activeJobs.contains { $0.id == jobID && ($0.status == .running || $0.status == .preparing) }
                && engine.pendingAdmittedEnqueueCount == 0
        }
        #expect(active, "the blocking remote read should keep the copy job active")
        #expect(engine.pendingAdmittedEnqueueCount == 0)
        #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == false)
        #expect(!engine.newEnqueuesSuspendedForRelaunch)
        #expect(await engine.actor.isEnqueuesSuspendedForRelaunch == false)

        // Drain the queue: the idle gate passes and suspends BOTH MainActor and actor admission.
        engine.cancelAll()
        let drained = await gateWaitForCondition(timeout: 8) { !engine.hasActiveJobs }
        #expect(drained, "cancelAll must drain the blocking job")
        #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == true)
        #expect(engine.newEnqueuesSuspendedForRelaunch)
        #expect(!engine.isAcceptingNewEnqueues)
        #expect(await engine.actor.isEnqueuesSuspendedForRelaunch)

        // Idempotent while already suspended and idle.
        #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == true)
        #expect(engine.newEnqueuesSuspendedForRelaunch)
    }

    @Test("R3-15: paused and conflict-waiting jobs both keep the idle gate closed until the queue is truly empty")
    func pausedAndConflictWaitingJobsBlockGate() async throws {
        // --- Paused job blocks the gate ---
        do {
            let (engine, destination, remoteSource) = makeBlockingRemoteEngine()
            let jobID = try #require(engine.enqueueCopy(sources: [remoteSource], to: destination))
            let running = await gateWaitForCondition(timeout: 5) {
                engine.activeJobs.contains { $0.id == jobID && ($0.status == .running || $0.status == .preparing) }
            }
            #expect(running)

            engine.pause(jobID: jobID)
            let paused = await gateWaitForCondition(timeout: 5) {
                engine.activeJobs.contains { $0.id == jobID && $0.status.isPaused }
            }
            #expect(paused, "the stream-based copy job must reach .paused")
            #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == false)
            #expect(!engine.newEnqueuesSuspendedForRelaunch)

            engine.cancelAll()
            #expect(await gateWaitForCondition(timeout: 8) { !engine.hasActiveJobs })
            #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == true)
            #expect(engine.newEnqueuesSuspendedForRelaunch)
        }

        // --- Conflict-waiting job / active conflict prompt block the gate ---
        do {
            let fixture = try makeLocalFixture()
            // Existing target with the same name forces an interactive conflict prompt. No automatic
            // handler is installed, so the job waits for a user decision.
            try Data("existing-target".utf8).write(to: fixture.destinationURL.appendingPathComponent("payload.txt"))
            let router = VFSRouter(registerDefaults: false)
            router.register(LocalFileProvider())
            let resolver = ConflictResolver()
            let engine = TransferQueueEngine(
                router: router,
                conflictResolver: resolver,
                undoManager: nil,
                cutboard: nil,
                maxConcurrentJobs: 1
            )

            let jobID = try #require(engine.enqueueCopy(sources: [fixture.source], to: fixture.destination))
            let waiting = await gateWaitForCondition(timeout: 6) {
                engine.activeJobs.contains { $0.id == jobID && $0.status == .waitingForConflict }
                    && engine.activeConflict != nil
            }
            #expect(waiting, "the duplicate destination must put the copy job in .waitingForConflict with an active prompt")

            #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == false)
            #expect(!engine.newEnqueuesSuspendedForRelaunch)
            #expect(await engine.actor.isEnqueuesSuspendedForRelaunch == false)

            // Cancelling resolves the prompt and drains the waiting job; only then may the gate pass.
            engine.cancelAll()
            let drained = await gateWaitForCondition(timeout: 8) {
                !engine.hasActiveJobs && engine.activeConflict == nil
            }
            #expect(drained, "cancelAll must resolve the conflict prompt and drain the waiting job")
            #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == true)
            #expect(engine.newEnqueuesSuspendedForRelaunch)
            #expect(await engine.actor.isEnqueuesSuspendedForRelaunch)
        }
    }

    @Test("R3-15: an in-flight admission (pausability evaluation still running) counts as busy for the actor idle gate")
    func inFlightAdmissionBlocksActorIdleGate() async throws {
        let fm = FileManager.default
        let fakeZip = root.appendingPathComponent("fake-eval.zip")
        try Data("not-a-zip-but-local-path".utf8).write(to: fakeZip)
        let destinationURL = root.appendingPathComponent("actor-dest-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)

        let gate = EvaluatorAdmissionGate()
        let evaluator: @Sendable (String) async -> Bool = { _ in
            await gate.markStartedAndWait()
            return true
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

        // Start an extract admission: it suspends in the background pausability evaluation.
        // The async evaluator gate suspends via a continuation, so no cooperative thread is blocked.
        let jobTask = Task {
            await actor.enqueue(
                kind: .extract,
                sources: [FileURI.fileURL(fakeZip)],
                destinationDirectory: FileURI.fileURL(destinationURL)
            )
        }
        // Poll for the evaluator to be invoked off-main without blocking the MainActor.
        var evaluatorStarted = false
        for _ in 0..<500 {
            if await gate.hasStarted {
                evaluatorStarted = true
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(evaluatorStarted, "the evaluator must be invoked off-main for a local extract")
        // The admission is in flight (admittingJobCount > 0) with no job tracked yet: the actor
        // idle gate must report busy, never idle.
        #expect(await actor.trySuspendEnqueuesIfIdle() == false)
        #expect(await actor.isEnqueuesSuspendedForRelaunch == false)

        // Let the evaluation finish and the job register + run to termination.
        await gate.release()
        let jobID = try #require(await jobTask.value)
        _ = await actor.waitForJob(jobID)
        let snapshot = await actor.currentSnapshot()
        #expect(snapshot.activeJobs.isEmpty, "the fake ZIP extract must have reached a terminal state")
        // Now truly idle: the actor gate sets and is idempotent.
        #expect(await actor.trySuspendEnqueuesIfIdle() == true)
        #expect(await actor.isEnqueuesSuspendedForRelaunch)
        #expect(await actor.trySuspendEnqueuesIfIdle() == true)
    }

    // MARK: - Rejection return types, zero side effects, resume

    @Test("R3-15: after the gate passes, every enqueue API returns nil/[] and starts no jobs; resume restores admission including immediate sync/paste/duplicate")
    func gatePassRejectsAllEnqueueAPIsAndResumeRestoresThem() async throws {
        let fixture = try makeLocalFixture()
        let cutboard = CutboardState(pasteboard: NSPasteboard.withUniqueName())
        cutboard.cut([fixture.source])
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: cutboard,
            maxConcurrentJobs: 2
        )

        #expect(await engine.trySuspendNewEnqueuesForRelaunchIfIdle() == true)
        #expect(engine.newEnqueuesSuspendedForRelaunch)
        #expect(await engine.actor.isEnqueuesSuspendedForRelaunch)

        // Every high-level API rejects explicitly (nil / []) while the gate is set; no fake UUIDs.
        #expect(engine.enqueueCopy(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueMove(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueUpload(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueDownload(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueExtract(archiveURI: fixture.source, to: fixture.destination) == nil)
        #expect(engine.enqueueCompress(
            sources: [fixture.source],
            to: fixture.destination.appendingPathComponent("out.zip")
        ) == nil)
        #expect(engine.enqueue(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        ) == nil)
        #expect(engine.enqueueDuplicate(sources: [fixture.source]).isEmpty)
        let asyncID = await engine.enqueueAsync(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        )
        #expect(asyncID == nil)
        #expect(engine.pasteFromCutboard(to: fixture.destination) == nil)
        // copy, move, upload, download, extract, compress, generic enqueue, duplicate, async, paste
        #expect(engine.rejectedEnqueueCount == 10)
        #expect(engine.pendingAdmittedEnqueueCount == 0)

        // Give any (incorrectly) scheduled actor work time to land: zero jobs, zero history, no snapshot.
        try await Task.sleep(for: .milliseconds(150))
        #expect(engine.activeJobs.isEmpty)
        #expect(engine.historyJobs.isEmpty)
        #expect(engine.activeCount == 0)
        let actorSnapshot = await engine.actor.currentSnapshot()
        #expect(actorSnapshot.activeJobs.isEmpty)
        #expect(actorSnapshot.historyJobs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationURL.appendingPathComponent("payload.txt").path))
        #expect(cutboard.isCutting, "a rejected paste must not consume the cut state")

        // Resume restores BOTH gates. An immediate sync enqueue in the same MainActor turn must
        // not lose a race with the asynchronous actor-side resume (its admission task awaits the
        // pending transition), and duplicate / paste work again.
        engine.resumeNewEnqueues()
        #expect(!engine.newEnqueuesSuspendedForRelaunch)
        #expect(engine.isAcceptingNewEnqueues)
        let syncID = try #require(engine.enqueueCopy(sources: [fixture.source], to: fixture.destination))
        let syncJob = await gateAwaitJob(engine, id: syncID)
        #expect(syncJob?.status == .completed, "sync status: \(String(describing: syncJob?.status))")
        #expect(FileManager.default.fileExists(atPath: fixture.destinationURL.appendingPathComponent("payload.txt").path))

        let duplicateIDs = engine.enqueueDuplicate(sources: [fixture.source])
        #expect(duplicateIDs.count == 1)
        let duplicateJob = await gateAwaitJob(engine, id: try #require(duplicateIDs.first))
        #expect(duplicateJob?.status == .completed, "duplicate status: \(String(describing: duplicateJob?.status))")

        let pasteDestinationURL = root.appendingPathComponent("paste-dst-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: pasteDestinationURL, withIntermediateDirectories: true)
        let pastedID = try #require(engine.pasteFromCutboard(to: FileURI.fileURL(pasteDestinationURL)))
        let pastedJob = await gateAwaitJob(engine, id: pastedID)
        #expect(pastedJob?.status == .completed, "paste status: \(String(describing: pastedJob?.status))")
        #expect(FileManager.default.fileExists(atPath: pasteDestinationURL.appendingPathComponent("payload.txt").path))
        // The rejection counter is cumulative and was not reset by resume.
        #expect(engine.rejectedEnqueueCount == 10)
    }

    @Test("R3-15: actor-level suspension rejects direct actor/engine admissions with no job or snapshot; engine resume clears it")
    func actorLevelSuspensionRejectsAdmissionsWithoutJobOrSnapshot() async throws {
        let fixture = try makeLocalFixture()
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: nil,
            maxConcurrentJobs: 2
        )
        let actor = engine.actor

        #expect(await actor.trySuspendEnqueuesIfIdle() == true)
        #expect(await actor.isEnqueuesSuspendedForRelaunch)

        // Direct actor admission is rejected (nil), creating no job/history/snapshot.
        let directID = await actor.enqueue(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        )
        #expect(directID == nil, "actor-level suspension must reject direct enqueue calls")

        // Engine async admission sees the actor rejection and returns nil (never a fake UUID),
        // increments the rejection counter and leaves the queue untouched.
        let rejectedID = await engine.enqueueAsync(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        )
        #expect(rejectedID == nil)
        #expect(engine.rejectedEnqueueCount == 1)
        try await Task.sleep(for: .milliseconds(120))
        let rejectedSnapshot = await actor.currentSnapshot()
        #expect(rejectedSnapshot.activeJobs.isEmpty)
        #expect(rejectedSnapshot.historyJobs.isEmpty)
        #expect(engine.activeJobs.isEmpty)
        #expect(engine.historyJobs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationURL.appendingPathComponent("payload.txt").path))

        // Engine-level resume clears the actor gate so admission works again.
        engine.resumeNewEnqueues()
        let acceptedID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        ))
        let acceptedJob = await engine.waitForJob(acceptedID)
        #expect(acceptedJob?.status == .completed)
        #expect(FileManager.default.fileExists(atPath: fixture.destinationURL.appendingPathComponent("payload.txt").path))
    }
}

// MARK: - Blocking SFTP-like provider for the gate interleaving tests

private final class GateBlockingRemoteProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme = .sftp
    let capabilities: ProviderCapabilities = .remoteFull

    private let payload = Data(repeating: 0x33, count: 4096)

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let items: [FileItem]
        if uri.path == "/" || uri.path.isEmpty {
            items = [
                FileItem(
                    uri: FileURI.remote(scheme: .sftp, host: uri.host ?? "gate-host", path: "/big.bin"),
                    name: "big.bin",
                    kind: .regularFile,
                    size: Int64(payload.count)
                )
            ]
        } else {
            items = []
        }
        return AsyncThrowingStream { continuation in
            if !items.isEmpty { continuation.yield(items) }
            continuation.finish()
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        if uri.path == "/big.bin" {
            return FileItem(
                uri: uri,
                name: "big.bin",
                kind: .regularFile,
                size: Int64(payload.count)
            )
        }
        if uri.path == "/" || uri.path.isEmpty {
            return FileItem(uri: uri, name: "/", kind: .folder)
        }
        throw VFSError.notFound(uri)
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        guard uri.path == "/big.bin" else { throw VFSError.notFound(uri) }
        return GateBlockingReadStream(payload: payload)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        throw VFSError.unsupportedOperation("read-only test provider")
    }

    func createDirectory(at uri: FileURI) async throws {}
    func move(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.unsupportedOperation("read-only test provider")
    }
    func trash(itemAt uri: FileURI) async throws {}
    func deletePermanently(itemAt uri: FileURI) async throws {}
}

private final class GateBlockingReadStream: FileReadStream, @unchecked Sendable {
    private let payload: Data
    let totalBytes: Int64?

    init(payload: Data) {
        self.payload = payload
        self.totalBytes = Int64(payload.count)
    }

    func read(maxLength: Int) async throws -> Data {
        // Suspend until the transfer task is cancelled; cancellation wakes Task.sleep and throws.
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return payload
    }

    func close() async throws {}
}

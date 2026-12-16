import AppKit
import FolioCore
import FolioTransfer
import Foundation
import Testing

// MARK: - R2-14: Update relaunch quiesce on TransferQueueEngine
//
// While an in-app update is inside its final replace/terminate window, the coordinator calls
// `TransferQueueEngine.suspendNewEnqueuesForRelaunch()` so a transfer started in the last moments
// cannot be interrupted by the relaunch. Every high-level enqueue API must then reject new work
// without touching the active queue or history (duplicate returns empty IDs), while existing
// jobs and `cancelAll()` keep working. `resumeNewEnqueues()` restores acceptance when the install
// aborts before termination.

private func makeQuiesceTempDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
private func quiesceWaitForCondition(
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

private func quiesceIsCompleted(_ status: TransferJobStatus?) -> Bool {
    guard let status else { return false }
    if case .completed = status { return true }
    return false
}

/// `enqueueDuplicate` / `pasteFromCutboard` enqueue through the fire-and-forget `enqueue` path, so
/// the job may not be registered on the actor yet when the caller immediately awaits it.
private func quiesceAwaitJob(
    _ engine: TransferQueueEngine,
    id: UUID,
    timeout: TimeInterval = 5
) async -> TransferJobSnapshot? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let job = await engine.waitForJob(id) {
            return job
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return nil
}

@Suite("R2-14: update relaunch quiesce")
@MainActor
final class R2UpdateRelaunchQuiesceTests {
    private let root: URL

    init() throws {
        root = try makeQuiesceTempDir("R2Quiesce")
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Harness

    private func makeLocalFixture() throws -> (source: FileURI, destination: FileURI, destinationURL: URL, sourceURL: URL) {
        let fm = FileManager.default
        let sourceDir = root.appendingPathComponent("source-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let destDir = root.appendingPathComponent("dest-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("payload.txt")
        try Data("folio-quiesce-payload".utf8).write(to: sourceURL)
        return (FileURI.fileURL(sourceURL), FileURI.fileURL(destDir), destDir, sourceURL)
    }

    private func makeLocalEngine(cutboard: CutboardState? = nil) -> TransferQueueEngine {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: cutboard,
            maxConcurrentJobs: 2
        )
    }

    private func makeBlockingRemoteEngine() -> (engine: TransferQueueEngine, destination: FileURI, remoteSource: FileURI) {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(QuiesceBlockingRemoteProvider())
        let destination = root.appendingPathComponent("remote-dest-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: nil,
            maxConcurrentJobs: 1
        )
        let remoteSource = FileURI.remote(scheme: .sftp, host: "quiesce-host", path: "/big.bin")
        return (engine, FileURI.fileURL(destination), remoteSource)
    }

    // MARK: Tests

    @Test("While quiesced every high-level enqueue API is rejected without creating jobs/history and increments rejectedEnqueueCount")
    func suspendedEnqueuesAreRejected() async throws {
        let fixture = try makeLocalFixture()
        let cutboard = CutboardState(pasteboard: NSPasteboard.withUniqueName())
        cutboard.cut([fixture.source])
        let engine = makeLocalEngine(cutboard: cutboard)

        #expect(engine.isAcceptingNewEnqueues)
        #expect(!engine.newEnqueuesSuspendedForRelaunch)
        #expect(engine.rejectedEnqueueCount == 0)

        engine.suspendNewEnqueuesForRelaunch()
        #expect(engine.newEnqueuesSuspendedForRelaunch)
        #expect(!engine.isAcceptingNewEnqueues)

        // R3-15: rejected enqueues return nil / [] (never a fake UUID) and create no job.
        #expect(engine.enqueueCopy(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueMove(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueUpload(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueDownload(sources: [fixture.source], to: fixture.destination) == nil)
        #expect(engine.enqueueExtract(archiveURI: fixture.source, to: fixture.destination) == nil)
        #expect(engine.enqueueCompress(
            sources: [fixture.source],
            to: fixture.destination.appendingPathComponent("archive.zip")
        ) == nil)
        #expect(engine.enqueue(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        ) == nil)
        let duplicateIDs = engine.enqueueDuplicate(sources: [fixture.source])
        let asyncID = await engine.enqueueAsync(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        )
        let pastedID = engine.pasteFromCutboard(to: fixture.destination)

        // copy, move, upload, download, extract, compress, generic enqueue, duplicate, async, paste
        #expect(engine.rejectedEnqueueCount == 10)
        #expect(duplicateIDs.isEmpty)
        #expect(pastedID == nil)
        #expect(asyncID == nil)

        // Give any (incorrectly) scheduled actor work time to land before asserting nothing happened.
        try await Task.sleep(for: .milliseconds(120))
        #expect(engine.activeCount == 0)
        #expect(engine.activeJobs.isEmpty)
        #expect(engine.historyJobs.isEmpty)
        #expect(!engine.hasActiveJobs)
        #expect(!FileManager.default.fileExists(atPath: fixture.destinationURL.appendingPathComponent("payload.txt").path))
        // The cut state was not consumed by the rejected paste.
        #expect(cutboard.isCutting)
    }

    @Test("Existing active jobs and cancelAll keep working while quiesced; resume allows new enqueues again")
    func existingJobsAndCancelAllWorkWhileSuspended() async throws {
        let (engine, destination, remoteSource) = makeBlockingRemoteEngine()
        let jobID = try #require(engine.enqueueCopy(sources: [remoteSource], to: destination))

        let becameActive = await quiesceWaitForCondition(timeout: 5) {
            engine.activeJobs.contains { $0.id == jobID && ($0.status == .running || $0.status == .preparing) }
        }
        #expect(becameActive, "the blocking remote read should keep the copy job active")
        #expect(engine.hasActiveJobs)

        engine.suspendNewEnqueuesForRelaunch()
        #expect(engine.newEnqueuesSuspendedForRelaunch)

        // Existing job is unaffected by the suspension.
        try await Task.sleep(for: .milliseconds(60))
        #expect(engine.activeJobs.contains { $0.id == jobID })
        #expect(engine.hasActiveJobs)

        // New enqueue is rejected and does not change the active count.
        let acceptedBefore = engine.activeCount
        #expect(engine.enqueueCopy(sources: [remoteSource], to: destination) == nil)
        #expect(engine.rejectedEnqueueCount == 1)
        #expect(engine.activeCount == acceptedBefore)

        // cancelAll() still cancels and drains the pre-existing job.
        engine.cancelAll()
        let drained = await quiesceWaitForCondition(timeout: 8) { !engine.hasActiveJobs }
        #expect(drained, "cancelAll must keep working while new enqueues are suspended")
        let cancelled = await engine.waitForJob(jobID)
        #expect(cancelled?.status == .cancelled)
        #expect(engine.historyJobs.contains { $0.id == jobID && $0.status == .cancelled })

        // Resume restores acceptance; new work is scheduled and completes.
        engine.resumeNewEnqueues()
        #expect(!engine.newEnqueuesSuspendedForRelaunch)
        #expect(engine.isAcceptingNewEnqueues)

        let fixture = try makeLocalFixture()
        let resumedID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [fixture.source],
            destinationDirectory: fixture.destination
        ))
        let completed = await engine.waitForJob(resumedID)
        #expect(completed?.status == .completed)
        #expect(FileManager.default.fileExists(atPath: fixture.destinationURL.appendingPathComponent("payload.txt").path))
        #expect(engine.historyJobs.contains { $0.id == resumedID })
        // The rejection counter is cumulative and was not reset by resume.
        #expect(engine.rejectedEnqueueCount == 1)
    }

    @Test("resumeNewEnqueues restores duplicate and paste-from-cutboard enqueue paths")
    func resumeRestoresDuplicateAndPastePaths() async throws {
        let fixture = try makeLocalFixture()
        // Use independent destination directories for the sync copy and the paste: reusing the
        // same directory for both would make the second payload.txt hit the interactive conflict
        // resolver (no one answers prompts in tests) and permanently block the job.
        let syncDestinationURL = root.appendingPathComponent("sync-dest-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let pasteDestinationURL = root.appendingPathComponent("paste-dest-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: syncDestinationURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pasteDestinationURL, withIntermediateDirectories: true)
        let syncDestination = FileURI.fileURL(syncDestinationURL)
        let pasteDestination = FileURI.fileURL(pasteDestinationURL)
        let cutboard = CutboardState(pasteboard: NSPasteboard.withUniqueName())
        let engine = makeLocalEngine(cutboard: cutboard)

        engine.suspendNewEnqueuesForRelaunch()
        #expect(engine.enqueueDuplicate(sources: [fixture.source]).isEmpty)
        cutboard.cut([fixture.source])
        #expect(engine.pasteFromCutboard(to: pasteDestination) == nil)
        #expect(engine.rejectedEnqueueCount == 2)

        engine.resumeNewEnqueues()
        // R3-15: an immediate sync enqueue right after resume must not race the async actor-side
        // resume; its admission task awaits the pending resume transition before registering.
        let syncID = try #require(engine.enqueueCopy(sources: [fixture.source], to: syncDestination))
        let syncJob = await quiesceAwaitJob(engine, id: syncID)
        #expect(quiesceIsCompleted(syncJob?.status), "sync status: \(String(describing: syncJob?.status))")

        let duplicateIDs = engine.enqueueDuplicate(sources: [fixture.source])
        #expect(duplicateIDs.count == 1)
        let duplicateJob = await quiesceAwaitJob(engine, id: try #require(duplicateIDs.first))
        #expect(quiesceIsCompleted(duplicateJob?.status), "duplicate status: \(String(describing: duplicateJob?.status))")

        let pastedID = try #require(engine.pasteFromCutboard(to: pasteDestination))
        let pastedJob = await quiesceAwaitJob(engine, id: pastedID)
        #expect(quiesceIsCompleted(pastedJob?.status), "pasted status: \(String(describing: pastedJob?.status))")
        #expect(FileManager.default.fileExists(atPath: pasteDestinationURL.appendingPathComponent("payload.txt").path))
        #expect(engine.rejectedEnqueueCount == 2)
    }
}

// MARK: - Blocking SFTP-like provider for the quiesce integration test

private final class QuiesceBlockingRemoteProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme = .sftp
    let capabilities: ProviderCapabilities = .remoteFull

    private let payload = Data(repeating: 0x5A, count: 4096)

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let items: [FileItem]
        if uri.path == "/" || uri.path.isEmpty {
            items = [
                FileItem(
                    uri: FileURI.remote(scheme: .sftp, host: uri.host ?? "quiesce-host", path: "/big.bin"),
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
        return QuiesceBlockingReadStream(payload: payload)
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

private final class QuiesceBlockingReadStream: FileReadStream, @unchecked Sendable {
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

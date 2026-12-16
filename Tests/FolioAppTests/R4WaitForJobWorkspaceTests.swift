import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R4-07: production `WorkspaceViewModel.extractArchive` → `refreshAfterJob` → `waitForJob`
//
// `WorkspaceViewModel.refreshAfterJob` calls `transferEngine.waitForJob(jobID)` exactly once and
// relies on its result for folder-size cache invalidation, visible pane reload and the failure
// toast. While the extraction job's background `isPausable` evaluation is in flight, the sync
// `enqueueExtract` has already returned its job id, so `waitForJob` must wait instead of returning
// `nil` (R4-07). These tests drive the real production Workspace API with an injected engine whose
// pausability evaluator is delayed by a non-blocking gate (actor + `CheckedContinuation` only — no
// thread blocking, no sleeps used as synchronization).

/// Non-blocking evaluator gate; see `R4WaitForJobAdmissionTests` for the same pattern.
private actor WorkspaceAdmissionGate {
    private var opened = false
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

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

    /// Suspends until the evaluator has entered the gate (deterministic).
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
private actor WorkspaceEvaluationCounter {
    private var count = 0

    func increment() {
        count += 1
    }

    var value: Int { count }
}

/// Non-blocking poll helper for conditions that need `await` (e.g. FolderSizeCalculator cache
/// state). Uses tiny `Task.sleep` yields only to wait for already-scheduled MainActor/actor work.
@MainActor
private func waitForWorkspaceAsyncCondition(
    timeout: TimeInterval = 8,
    _ condition: @escaping @MainActor () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !(await condition()) {
        if Date() >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

/// Minimal stored single-entry ZIP writer (optional traditional encryption flag) for the
/// extraction fixtures. Encrypted ZIPs make `ArchiveUtility.extract` fail deterministically with
/// the clear "加密压缩包" error before creating any destination.
private func makeWorkspaceZIP(entryName: String, data: Data, encrypted: Bool) -> Data {
    func appendLE16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }
    func appendLE32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var crc = UInt32(index)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }
    func crc32(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    let flags: UInt16 = 0x0800 | (encrypted ? 0x0001 : 0)
    let nameBytes = Data(entryName.utf8)
    let crc = crc32(data)
    let dosTime: UInt16 = 0x6000
    let dosDate: UInt16 = 0x5822

    var archive = Data()
    appendLE32(0x0403_4B50, to: &archive)
    appendLE16(20, to: &archive)
    appendLE16(flags, to: &archive)
    appendLE16(0, to: &archive) // stored
    appendLE16(dosTime, to: &archive)
    appendLE16(dosDate, to: &archive)
    appendLE32(crc, to: &archive)
    appendLE32(UInt32(data.count), to: &archive)
    appendLE32(UInt32(data.count), to: &archive)
    appendLE16(UInt16(nameBytes.count), to: &archive)
    appendLE16(0, to: &archive)
    archive.append(nameBytes)
    archive.append(data)

    let centralOffset = UInt32(archive.count)
    var central = Data()
    appendLE32(0x0201_4B50, to: &central)
    appendLE16(0x031E, to: &central)
    appendLE16(20, to: &central)
    appendLE16(flags, to: &central)
    appendLE16(0, to: &central)
    appendLE16(dosTime, to: &central)
    appendLE16(dosDate, to: &central)
    appendLE32(crc, to: &central)
    appendLE32(UInt32(data.count), to: &central)
    appendLE32(UInt32(data.count), to: &central)
    appendLE16(UInt16(nameBytes.count), to: &central)
    appendLE16(0, to: &central)
    appendLE16(0, to: &central)
    appendLE16(0, to: &central)
    appendLE16(0, to: &central)
    appendLE32(UInt32(0o100644) << 16, to: &central)
    appendLE32(0, to: &central) // local header offset
    central.append(nameBytes)
    let centralSize = UInt32(central.count)
    archive.append(central)

    appendLE32(0x0605_4B50, to: &archive)
    appendLE16(0, to: &archive)
    appendLE16(0, to: &archive)
    appendLE16(1, to: &archive)
    appendLE16(1, to: &archive)
    appendLE32(centralSize, to: &archive)
    appendLE32(centralOffset, to: &archive)
    appendLE16(0, to: &archive)
    return archive
}

@MainActor
private struct R4WorkspaceHarness {
    let base: URL
    let archiveDir: URL
    let destDir: URL
    let visibleDir: URL
    let archiveURI: FileURI
    let destURI: FileURI
    let archiveDirURI: FileURI
    let workspace: WorkspaceViewModel
    let pane: PaneViewModel
    let engine: TransferQueueEngine
    let gate: WorkspaceAdmissionGate
    let counter: WorkspaceEvaluationCounter

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }
}

@MainActor
private func makeR4WorkspaceHarness(
    archiveName: String,
    archiveBytes: Data
) async throws -> R4WorkspaceHarness {
    let base = try makeUniqueTempDir("R4WaitForJobWorkspace-\(UUID().uuidString.prefix(6))")
    let fm = FileManager.default
    let archiveDir = base.appendingPathComponent("archives", isDirectory: true)
    let destDir = base.appendingPathComponent("extracts", isDirectory: true)
    let visibleDir = base.appendingPathComponent("visible", isDirectory: true)
    try fm.createDirectory(at: archiveDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: visibleDir, withIntermediateDirectories: true)
    try Data("visible-a".utf8).write(to: visibleDir.appendingPathComponent("a.txt"))
    try Data("visible-b".utf8).write(to: visibleDir.appendingPathComponent("b.txt"))
    let archiveURL = archiveDir.appendingPathComponent(archiveName)
    try archiveBytes.write(to: archiveURL)

    let router = VFSRouter(registerDefaults: false)
    router.register(LocalFileProvider())
    let cutboard = CutboardState(pasteboard: NSPasteboard.withUniqueName())
    let undoManager = UndoTransactionManager(router: router)
    let resolver = ConflictResolver()
    let gate = WorkspaceAdmissionGate()
    let counter = WorkspaceEvaluationCounter()
    let engine = TransferQueueEngine(
        router: router,
        conflictResolver: resolver,
        undoManager: undoManager,
        cutboard: cutboard,
        maxConcurrentJobs: 2,
        pausabilityEvaluator: { path in
            await gate.enterAndWait()
            await counter.increment()
            return ArchiveUtility.isZIPExtractionPausable(atPath: path)
        }
    )
    let workspace = WorkspaceViewModel(
        router: router,
        cutboard: cutboard,
        undoManager: undoManager,
        transferEngine: engine,
        conflictResolver: resolver,
        initialDirectoryURI: FileURI.fileURL(visibleDir),
        scheduleBackgroundWork: false
    )
    let pane = workspace.activePane
    // Load the visible pane so the production reload after the job has a real listing generation.
    pane.navigate(to: FileURI.fileURL(visibleDir), recordHistory: false)
    let loaded = await waitForCondition(timeout: 3) {
        pane.displayedItems.count == 2 && !pane.isLoading
    }
    try #require(loaded, "the visible pane must load its two marker files before the extraction starts")

    return R4WorkspaceHarness(
        base: base,
        archiveDir: archiveDir,
        destDir: destDir,
        visibleDir: visibleDir,
        archiveURI: FileURI.fileURL(archiveURL),
        destURI: FileURI.fileURL(destDir),
        archiveDirURI: FileURI.fileURL(archiveDir),
        workspace: workspace,
        pane: pane,
        engine: engine,
        gate: gate,
        counter: counter
    )
}

@Suite("R4-07: Workspace extractArchive waits for admitted extraction jobs")
@MainActor
final class R4WaitForJobWorkspaceTests {

    @Test("R4-07: production extractArchive waits through delayed pausability admission and still reports failure toast, pane refresh and cache invalidation")
    func workspaceFailurePathWaitsThroughAdmission() async throws {
        let zipBytes = makeWorkspaceZIP(entryName: "secret.txt", data: Data("r4-07-secret".utf8), encrypted: true)
        let harness = try await makeR4WorkspaceHarness(archiveName: "encrypted.zip", archiveBytes: zipBytes)
        defer { harness.cleanup() }
        let workspace = harness.workspace
        let pane = harness.pane
        let engine = harness.engine

        // Seed the folder-size cache for the archive's parent directory. Only the production
        // refreshAfterJob result (non-nil final snapshot) can invalidate it, because the visible
        // pane lives in a sibling directory whose invalidation chain does not include archives/.
        _ = try await FolderSizeCalculator.shared.size(for: harness.archiveDirURI)
        let cacheSeeded = await FolderSizeCalculator.shared.cachedSize(for: harness.archiveDirURI) != nil
        #expect(cacheSeeded, "the folder-size cache entry must be seeded before extraction")
        let generationBefore = pane.loadGenerationForTesting
        let refreshBefore = pane.refreshEpoch

        let item = FileItem(
            uri: harness.archiveURI,
            name: "encrypted.zip",
            kind: .regularFile,
            size: Int64(zipBytes.count)
        )
        workspace.extractArchive(item: item, to: harness.destURI)

        // The sync enqueue returned; the job's background pausability evaluation is now suspended
        // at the non-blocking gate, and production refreshAfterJob is awaiting waitForJob exactly once.
        await harness.gate.waitUntilEntered()
        #expect(workspace.toastMessage?.hasPrefix("正在解压") == true, "only the in-progress toast may exist before the job finishes")

        // Give a broken/early-returning waitForJob time to let refreshAfterJob run. With the bug,
        // refreshAfterJob would immediately reload the pane and never show the failure toast.
        for _ in 0..<5 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(80))
        #expect(pane.loadGenerationForTesting == generationBefore, "pane reload must not start before the admitted extraction job finishes")
        #expect(pane.refreshEpoch == refreshBefore)
        #expect(await FolderSizeCalculator.shared.cachedSize(for: harness.archiveDirURI) != nil, "cache must not be invalidated before the job finishes")
        #expect(workspace.toastMessage?.hasPrefix("正在解压") == true, "failure toast must not appear before the job finishes")

        // Release the delayed evaluation; the encrypted archive then fails extraction cleanly.
        await harness.gate.open()

        let refreshed = await waitForWorkspaceAsyncCondition(timeout: 10) {
            pane.loadGenerationForTesting > generationBefore
                && pane.refreshEpoch > refreshBefore
                && workspace.toastMessage?.hasPrefix("解压失败：") == true
        }
        #expect(refreshed, "refreshAfterJob must reload the visible pane and show the failure toast after waitForJob returns")

        // The final snapshot is the failed extraction; the failure toast quotes its message.
        let actorSnapshot = await engine.actor.currentSnapshot()
        let finished = try #require(
            actorSnapshot.historyJobs.first { $0.kind == .extract && $0.sourceURIs == [harness.archiveURI] },
            "the extract job must have reached history"
        )
        #expect(actorSnapshot.activeJobs.isEmpty)
        guard case .failed(let failureMessage) = finished.status else {
            Issue.record("Expected the encrypted archive extraction to fail, got \(finished.status)")
            return
        }
        #expect(failureMessage.contains("加密"), "unexpected extraction failure: \(failureMessage)")
        #expect(finished.errorMessage == failureMessage)
        let expectedTarget = ArchiveNaming.uniqueExtractionDirectoryURL(baseName: item.baseName, in: harness.destDir)
        #expect(finished.destinationDirectory == FileURI.fileURL(expectedTarget), "the job must target the unique extraction directory")
        #expect(workspace.toastMessage == "解压失败：\(failureMessage)", "the failure toast must carry the extraction failure message")
        #expect(await harness.counter.value == 1, "the pausability evaluator must run exactly once")

        // Folder-size cache for the archive parent was invalidated by the production refresh path.
        let cacheInvalidated = await waitForWorkspaceAsyncCondition(timeout: 5) {
            await FolderSizeCalculator.shared.cachedSize(for: harness.archiveDirURI) == nil
        }
        #expect(cacheInvalidated, "folder-size cache for the archive parent must be invalidated after the failed extraction refresh")
    }

    @Test("R4-07: production extractArchive completes a delayed valid ZIP, refreshes the visible pane and invalidates the folder-size cache")
    func workspaceSuccessPathWaitsThroughAdmission() async throws {
        let zipBytes = makeWorkspaceZIP(entryName: "hello.txt", data: Data("r4-07-success".utf8), encrypted: false)
        let harness = try await makeR4WorkspaceHarness(archiveName: "valid.zip", archiveBytes: zipBytes)
        defer { harness.cleanup() }
        let workspace = harness.workspace
        let pane = harness.pane
        let engine = harness.engine

        _ = try await FolderSizeCalculator.shared.size(for: harness.archiveDirURI)
        let cacheSeeded = await FolderSizeCalculator.shared.cachedSize(for: harness.archiveDirURI) != nil
        #expect(cacheSeeded, "the folder-size cache entry must be seeded before extraction")
        let generationBefore = pane.loadGenerationForTesting
        let refreshBefore = pane.refreshEpoch

        let item = FileItem(
            uri: harness.archiveURI,
            name: "valid.zip",
            kind: .regularFile,
            size: Int64(zipBytes.count)
        )
        workspace.extractArchive(item: item, to: harness.destURI)

        await harness.gate.waitUntilEntered()
        for _ in 0..<5 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(80))
        #expect(pane.loadGenerationForTesting == generationBefore, "pane reload must not start before the admitted extraction job finishes")
        #expect(pane.refreshEpoch == refreshBefore)
        #expect(await FolderSizeCalculator.shared.cachedSize(for: harness.archiveDirURI) != nil, "cache must not be invalidated before the job finishes")

        await harness.gate.open()

        let targetURL = ArchiveNaming.uniqueExtractionDirectoryURL(baseName: item.baseName, in: harness.destDir)
        let extractedURL = targetURL.appendingPathComponent("hello.txt")
        let completed = await waitForWorkspaceAsyncCondition(timeout: 10) {
            FileManager.default.fileExists(atPath: extractedURL.path)
                && pane.loadGenerationForTesting > generationBefore
                && pane.refreshEpoch > refreshBefore
        }
        #expect(completed, "the delayed valid ZIP extract must complete and refresh the visible pane")
        #expect(try Data(contentsOf: extractedURL) == Data("r4-07-success".utf8))

        let actorSnapshot = await engine.actor.currentSnapshot()
        let finished = try #require(
            actorSnapshot.historyJobs.first { $0.kind == .extract && $0.sourceURIs == [harness.archiveURI] },
            "the extract job must have reached history"
        )
        #expect(finished.status == .completed)
        #expect(finished.errorMessage == nil)
        #expect(finished.isPausable == true, "the valid native ZIP extraction must be marked pausable")
        #expect(finished.resultingDestinations.first == FileURI.fileURL(targetURL))
        #expect(await harness.counter.value == 1, "the pausability evaluator must run exactly once")
        // A successful install must not show a failure toast.
        #expect(workspace.toastMessage?.hasPrefix("解压失败：") != true, "no failure toast may appear for a completed extraction")

        let cacheInvalidated = await waitForWorkspaceAsyncCondition(timeout: 5) {
            await FolderSizeCalculator.shared.cachedSize(for: harness.archiveDirURI) == nil
        }
        #expect(cacheInvalidated, "folder-size cache for the archive parent must be invalidated after the successful extraction refresh")
    }
}

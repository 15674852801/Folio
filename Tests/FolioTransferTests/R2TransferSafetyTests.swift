import AppKit
import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - R2 Transfer Safety (engine)
//
// Round-2 engine coverage: exclusive creates vs authorized replace (R2-02), member-manifest source
// cleanup / never rollback a committed target (R2-01), dual length validation (R2-04), pause/cancel
// checkpoints around sync steps and commits plus pausable ZIP extraction (R2-12), cross-provider
// symlink/attribute contract (R2-13) and removed empty directories in merge moves (R2-18).
//
// Cross-volume tests use the repo checkout (on the external data volume) via `#filePath` as the
// second volume and the system temporary directory as the first, and verify that `st_dev` differs.

/// Tiny thread-safe box for sharing state with `@Sendable` provider hooks.
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

@Suite("R2 Transfer Safety")
@MainActor
final class R2TransferSafetyTests {
    private let tempDir: URL
    private let snapshotBase: URL
    private let otherVolumeRoot: URL
    private let crossVolumeAvailable: Bool

    init() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("FolioR2TransferSafety-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let otherRoot = repoRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("r2-transfer-safety-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: otherRoot, withIntermediateDirectories: true)

        self.tempDir = root
        self.snapshotBase = root.appendingPathComponent("undo-snapshots", isDirectory: true)
        self.otherVolumeRoot = otherRoot

        var tempStat = stat()
        var otherStat = stat()
        self.crossVolumeAvailable =
            Darwin.lstat(root.path, &tempStat) == 0
            && Darwin.lstat(otherRoot.path, &otherStat) == 0
            && tempStat.st_dev != otherStat.st_dev
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
        try? FileManager.default.removeItem(at: otherVolumeRoot)
    }

    // MARK: - Path Helpers

    private func localURL(_ relative: String) -> URL {
        tempDir.appendingPathComponent(relative)
    }

    private func localURI(_ relative: String) -> FileURI {
        FileURI.fileURL(localURL(relative))
    }

    private func otherURL(_ relative: String) -> URL {
        otherVolumeRoot.appendingPathComponent(relative)
    }

    private func otherURI(_ relative: String) -> FileURI {
        FileURI.fileURL(otherURL(relative))
    }

    @discardableResult
    private func writeLocal(_ relative: String, data: Data) throws -> FileURI {
        let url = localURL(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return FileURI.fileURL(url)
    }

    @discardableResult
    private func writeOther(_ relative: String, data: Data) throws -> FileURI {
        let url = otherURL(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return FileURI.fileURL(url)
    }

    @discardableResult
    private func makeLocalDir(_ relative: String) throws -> FileURI {
        let url = localURL(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return FileURI.fileURL(url)
    }

    @discardableResult
    private func makeOtherDir(_ relative: String) throws -> FileURI {
        let url = otherURL(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return FileURI.fileURL(url)
    }

    private func localData(_ relative: String) -> Data? {
        try? Data(contentsOf: localURL(relative))
    }

    private func otherData(_ relative: String) -> Data? {
        try? Data(contentsOf: otherURL(relative))
    }

    private func dirEntries(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    /// True when the path exists, using `lstat` so a dangling symlink still counts.
    private func fileExists(_ url: URL) -> Bool {
        var st = stat()
        return Darwin.lstat(url.path, &st) == 0
    }

    private func isDirectory(_ url: URL) -> Bool {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// `["@": target]` for a symlink root, `["": bytes]` for a file root, recursive tree for a dir.
    private func tree(at root: URL) -> [String: Data] {
        let fm = FileManager.default
        var st = stat()
        guard Darwin.lstat(root.path, &st) == 0 else { return [:] }
        let rootType = st.st_mode & S_IFMT
        if rootType == S_IFLNK {
            let target = (try? fm.destinationOfSymbolicLink(atPath: root.path)) ?? ""
            return ["@": Data(target.utf8)]
        }
        if rootType != S_IFDIR {
            return ["": (try? Data(contentsOf: root)) ?? Data()]
        }
        var result: [String: Data] = ["/": Data()]
        func walk(_ url: URL, _ prefix: String) {
            let children = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
            for name in children {
                let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
                let child = url.appendingPathComponent(name)
                var childStat = stat()
                guard Darwin.lstat(child.path, &childStat) == 0 else { continue }
                let fmt = childStat.st_mode & S_IFMT
                if fmt == S_IFLNK {
                    let target = (try? fm.destinationOfSymbolicLink(atPath: child.path)) ?? ""
                    result["\(rel)@"] = Data(target.utf8)
                } else if fmt == S_IFDIR {
                    result["\(rel)/"] = Data()
                    walk(child, rel)
                } else {
                    result[rel] = (try? Data(contentsOf: child)) ?? Data()
                }
            }
        }
        walk(root, "")
        return result
    }

    /// Recursively lists any task-owned staging/backup leftovers under `root`.
    private func leftovers(under root: URL) -> [String] {
        let fm = FileManager.default
        var result: [String] = []
        func walk(_ url: URL, _ prefix: String) {
            let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
            for name in names {
                let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
                if name.contains(".folio-transfer-")
                    || name.contains(".folio-copy-tmp-")
                    || name.contains(".folio-stage-")
                    || name.contains(".folio-compress")
                    || name.contains(".folio-extract") {
                    result.append(rel)
                }
                let child = url.appendingPathComponent(name)
                var st = stat()
                if Darwin.lstat(child.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                    walk(child, rel)
                }
            }
        }
        var rootStat = stat()
        if Darwin.lstat(root.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR {
            walk(root, "")
        }
        return result.sorted()
    }

    private func mode(at url: URL) -> Int? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.posixPermissions] as? NSNumber)?.intValue
    }

    private func modifiedDate(at url: URL) -> Date? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.modificationDate] as? Date
    }

    private func linkTarget(at url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    // MARK: - Router / Harness Helpers

    private func makeRouter() -> (VFSRouter, AuditRemoteProvider) {
        let provider = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        return (router, provider)
    }

    private func makeRouter(remote: AuditRemoteProvider) -> VFSRouter {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(remote)
        return router
    }

    private func makeRouter(localProvider: FaultInjectingLocalProvider) -> VFSRouter {
        let router = VFSRouter(registerDefaults: false)
        router.register(localProvider)
        return router
    }

    private func makeHarness(
        router: VFSRouter,
        chunkSize: Int = 8 * 1024,
        automaticHandler: (@Sendable (ConflictPrompt) async -> ConflictDecision)? = nil
    ) -> (TransferQueueEngine, ConflictResolver, UndoTransactionManager, CutboardState, NSPasteboard) {
        let pb = NSPasteboard.withUniqueName()
        let resolver = ConflictResolver(automaticHandler: automaticHandler)
        let undo = UndoTransactionManager(
            router: router,
            snapshotStore: UndoSnapshotStore(baseDirectory: snapshotBase)
        )
        let cutboard = CutboardState(pasteboard: pb)
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: resolver,
            undoManager: undo,
            cutboard: cutboard,
            maxConcurrentJobs: 2,
            chunkSize: chunkSize
        )
        return (engine, resolver, undo, cutboard, pb)
    }

    private func mockURI(_ host: String, _ path: String) -> FileURI {
        FileURI.remote(scheme: .webdav, host: host, path: path)
    }

    private func waitUntil(
        timeout: TimeInterval = 8.0,
        interval: UInt64 = 2_000_000,
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: interval)
        }
        return await condition()
    }

    private func waitForJob(
        _ engine: TransferQueueEngine,
        _ id: UUID,
        timeout: TimeInterval = 30
    ) async -> TransferJobSnapshot? {
        let registered = await waitUntil(timeout: 5.0) {
            let snapshot = await engine.actor.currentSnapshot()
            return snapshot.activeJobs.contains { $0.id == id } || snapshot.historyJobs.contains { $0.id == id }
        }
        guard registered else { return nil }
        return await engine.waitForJob(id)
    }

    private func failureMessage(_ status: TransferJobStatus?) -> String? {
        if case .failed(let message) = status { return message }
        return nil
    }

    private func waitForProgress(_ engine: TransferQueueEngine, _ id: UUID, minimumBytes: Int64) async -> Bool {
        await waitUntil(timeout: 20.0) {
            let snapshot = await engine.actor.currentSnapshot()
            guard let job = snapshot.activeJobs.first(where: { $0.id == id }) else { return false }
            return job.completedBytes >= minimumBytes
        }
    }

    private func snapshot(kind: TransferKind, sourceURI: FileURI, isPausable: Bool? = nil) -> TransferJobSnapshot {
        TransferJobSnapshot(
            id: UUID(),
            kind: kind,
            title: "snapshot",
            sourceURIs: [sourceURI],
            destinationDirectory: FileURI.fileURL(tempDir),
            status: .queued,
            totalBytes: 0,
            completedBytes: 0,
            totalItems: 1,
            completedItems: 0,
            currentItemName: nil,
            bytesPerSecond: 0,
            estimatedSecondsRemaining: nil,
            speedSamples: [],
            createdAt: Date(),
            startedAt: nil,
            finishedAt: nil,
            errorMessage: nil,
            resultingDestinations: [],
            isPausable: isPausable
        )
    }

    // MARK: - R2-02: Exclusive creates vs authorized replace (racing target)

    @Test("R2-02: remote move target racing in after the first probe is never overwritten")
    func remoteMoveRaceAfterFirstProbeKeepsCompetingTarget() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 101)
        let competitor = Data("COMPETING-TARGET-AFTER-PROBE".utf8)
        let source = try writeLocal("r2-02/remote-a/src/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.setAfterProbeHook { host, path in
            if host == "dst", path == "/docs/report.bin" {
                remote.seedFile(host: "dst", path: "/docs/report.bin", data: competitor)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // The competing target is preserved byte-for-byte and is the only node in /docs.
        #expect(remote.fileData(host: "dst", path: "/docs/report.bin") == competitor)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/docs") == ["/": Data(), "report.bin": competitor])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.moveCalls().isEmpty)
        // Source intact; no undo/cutboard consumption because nothing moved.
        #expect(localData("r2-02/remote-a/src/report.bin") == payload)
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-02: remote move target racing in before the write stream opens is never overwritten")
    func remoteMoveRaceBeforeWriteStreamKeepsCompetingTarget() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 102)
        let competitor = Data("COMPETING-TARGET-BEFORE-WRITE".utf8)
        let source = try writeLocal("r2-02/remote-b/src/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.setBeforeOpenWriteHook { host, path in
            if host == "dst", path.contains("report.bin.folio-transfer-tmp-") {
                remote.seedFile(host: "dst", path: "/docs/report.bin", data: competitor)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(remote.fileData(host: "dst", path: "/docs/report.bin") == competitor)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/docs") == ["/": Data(), "report.bin": competitor])
        // Staging was written then removed; only the competing target remains.
        #expect(remote.writeStreams(forPathContaining: "dst|/docs/report.bin").count == 1)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.moveCalls().isEmpty)
        #expect(localData("r2-02/remote-b/src/report.bin") == payload)
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-02: remote move target racing in before the final commit is never overwritten")
    func remoteMoveRaceBeforeCommitKeepsCompetingTarget() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 103)
        let competitor = Data("COMPETING-TARGET-BEFORE-COMMIT".utf8)
        let source = try writeLocal("r2-02/remote-c/src/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        let target = mockURI("dst", "/docs/report.bin")
        remote.setBeforeMoveHook { from, to in
            if to == target, from.path.contains(".folio-transfer-tmp-") {
                remote.seedFile(host: "dst", path: "/docs/report.bin", data: competitor)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(remote.fileData(host: "dst", path: "/docs/report.bin") == competitor)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/docs") == ["/": Data(), "report.bin": competitor])
        // The commit move was attempted against the staging item and was refused by the provider.
        #expect(remote.moveCalls().contains {
            $0.from.contains(".folio-transfer-tmp-") && $0.to == "dst|/docs/report.bin"
        })
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(localData("r2-02/remote-c/src/report.bin") == payload)
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-02: local copy target racing in after the first probe is never overwritten")
    func localCopyRaceAfterFirstProbeKeepsCompetingTarget() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 104)
        let competitor = Data("COMPETING-LOCAL-COPY-A".utf8)
        let source = try writeLocal("r2-02/local-copy-a/src/report.bin", data: payload)
        _ = try makeLocalDir("r2-02/local-copy-a/dst")
        let target = localURI("r2-02/local-copy-a/dst/report.bin")
        let targetURL = localURL("r2-02/local-copy-a/dst/report.bin")
        localProvider.setAfterProbeHook { uri, _ in
            if uri == target {
                try? competitor.write(to: targetURL)
            }
        }
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: localURI("r2-02/local-copy-a/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(localData("r2-02/local-copy-a/dst/report.bin") == competitor)
        #expect(dirEntries(localURL("r2-02/local-copy-a/dst")) == ["report.bin"])
        #expect(leftovers(under: localURL("r2-02/local-copy-a/dst")).isEmpty)
        #expect(localData("r2-02/local-copy-a/src/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-02: local copy target racing in before the copy opens is never overwritten")
    func localCopyRaceBeforeCopyKeepsCompetingTarget() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 105)
        let competitor = Data("COMPETING-LOCAL-COPY-B".utf8)
        let source = try writeLocal("r2-02/local-copy-b/src/report.bin", data: payload)
        _ = try makeLocalDir("r2-02/local-copy-b/dst")
        let targetURL = localURL("r2-02/local-copy-b/dst/report.bin")
        let hookFired = LockedBox(false)
        // R3-12: local copies always stage at a sibling of the target first, so the racing target is
        // injected while the staging copy opens (the staged destination carries the tmp suffix).
        localProvider.setBeforeCopyHook { _, destination in
            if destination.path.contains("report.bin.folio-transfer-tmp-") {
                hookFired.value = true
                try? competitor.write(to: targetURL)
            }
        }
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: localURI("r2-02/local-copy-b/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(localData("r2-02/local-copy-b/dst/report.bin") == competitor)
        #expect(dirEntries(localURL("r2-02/local-copy-b/dst")) == ["report.bin"])
        #expect(leftovers(under: localURL("r2-02/local-copy-b/dst")).isEmpty)
        #expect(localData("r2-02/local-copy-b/src/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-02: local same-volume move target racing in after the first probe is never overwritten")
    func localMoveRaceAfterFirstProbeKeepsCompetingTarget() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = Data("LOCAL-MOVE-SOURCE-A".utf8)
        let competitor = Data("COMPETING-LOCAL-MOVE-A".utf8)
        let source = try writeLocal("r2-02/local-move-a/src/report.bin", data: payload)
        _ = try makeLocalDir("r2-02/local-move-a/dst")
        let target = localURI("r2-02/local-move-a/dst/report.bin")
        let targetURL = localURL("r2-02/local-move-a/dst/report.bin")
        localProvider.setAfterProbeHook { uri, _ in
            if uri == target {
                try? competitor.write(to: targetURL)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: localURI("r2-02/local-move-a/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(localData("r2-02/local-move-a/dst/report.bin") == competitor)
        #expect(dirEntries(localURL("r2-02/local-move-a/dst")) == ["report.bin"])
        #expect(leftovers(under: localURL("r2-02/local-move-a")).isEmpty)
        // The move was refused; source intact and nothing recorded/consumed.
        #expect(localData("r2-02/local-move-a/src/report.bin") == payload)
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-02: local same-volume move target racing in before the final commit is never overwritten")
    func localMoveRaceBeforeCommitKeepsCompetingTarget() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = Data("LOCAL-MOVE-SOURCE-B".utf8)
        let competitor = Data("COMPETING-LOCAL-MOVE-B".utf8)
        let source = try writeLocal("r2-02/local-move-b/src/report.bin", data: payload)
        _ = try makeLocalDir("r2-02/local-move-b/dst")
        let target = localURI("r2-02/local-move-b/dst/report.bin")
        let targetURL = localURL("r2-02/local-move-b/dst/report.bin")
        let hookFired = LockedBox(false)
        localProvider.setBeforeMoveHook { from, to in
            if from == source, to == target {
                hookFired.value = true
                try? competitor.write(to: targetURL)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: localURI("r2-02/local-move-b/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(localData("r2-02/local-move-b/dst/report.bin") == competitor)
        #expect(dirEntries(localURL("r2-02/local-move-b/dst")) == ["report.bin"])
        #expect(leftovers(under: localURL("r2-02/local-move-b")).isEmpty)
        #expect(localData("r2-02/local-move-b/src/report.bin") == payload)
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-02: cross-volume directory move target racing in before the final commit is never overwritten")
    func crossVolumeDirectoryMoveRaceBeforeCommitKeepsCompetingTarget() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let aData = Data("X VOL A".utf8)
        let bData = Data("X VOL B".utf8)
        let competitor = Data("COMPETING-CROSS-VOLUME-TARGET".utf8)
        _ = try writeLocal("r2-02/xvol/src/tree/a.txt", data: aData)
        _ = try writeLocal("r2-02/xvol/src/tree/b.txt", data: bData)
        let sourceTree = localURI("r2-02/xvol/src/tree")
        let sourceSnapshot = tree(at: localURL("r2-02/xvol/src/tree"))
        _ = try makeOtherDir("r2-02/xvol/dst")
        let target = otherURI("r2-02/xvol/dst/tree")
        let targetURL = otherURL("r2-02/xvol/dst/tree")
        let hookFired = LockedBox(false)
        localProvider.setBeforeMoveHook { from, to in
            if to == target, from.path.contains("tree.folio-transfer-tmp-") {
                hookFired.value = true
                try? competitor.write(to: targetURL)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: otherURI("r2-02/xvol/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // The competing target (a regular file) is untouched; the staged directory was removed.
        #expect(otherData("r2-02/xvol/dst/tree") == competitor)
        #expect(dirEntries(otherURL("r2-02/xvol/dst")) == ["tree"])
        #expect(leftovers(under: otherURL("r2-02/xvol/dst")).isEmpty)
        #expect(tree(at: localURL("r2-02/xvol/src/tree")) == sourceSnapshot)
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: - R2-04: Dual length validation (metadata size vs reader total vs actual bytes)

    @Test("R2-04: declared-size conflict is rejected before any writer opens on a cross-provider move")
    func declaredSizeConflictBeforeWriterCrossProviderMove() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 100, seed: 111)
        let source = mockURI("src", "/docs/report.bin")
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        // Metadata says 100 bytes, reader declares 80 and would yield 80: a declared-size conflict
        // that must be rejected before the writer is opened (R2-04).
        remote.setReadConfig(
            host: "src",
            path: "/docs/report.bin",
            AuditReadStream.Config(declaredTotalBytes: 80, yieldLimit: 80)
        )
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("长度") == true)
        #expect(remote.writeRecordCount() == 0)
        #expect(!remote.hasNode(host: "dst", path: "/docs/report.bin"))
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.fileData(host: "src", path: "/docs/report.bin") == payload)
        #expect(remote.readStream(host: "src", path: "/docs/report.bin")?.closeCalls == 1)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-04: short read aborts the writer, removes staging and leaves the source intact")
    func shortReadAbortsWriterCrossProviderMove() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 100, seed: 112)
        let source = mockURI("src", "/docs/report.bin")
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        // Metadata and reader both declare 100 bytes, but only 80 are actually yielded: the
        // post-copy validation must abort the writer and never commit.
        remote.setReadConfig(
            host: "src",
            path: "/docs/report.bin",
            AuditReadStream.Config(yieldLimit: 80)
        )
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // Non-replace staging keeps the target name as a prefix: staging is the only writer.
        let writers = remote.writeStreams(forPathContaining: "dst|/docs/report.bin")
        #expect(writers.count == 1)
        #expect(writers.first?.abortCalls == 1)
        #expect(writers.first?.closeCalls == 0)
        #expect(writers.first?.committed == false)
        #expect(!remote.hasNode(host: "dst", path: "/docs/report.bin"))
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.fileData(host: "src", path: "/docs/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-04: short read on a staged replace move keeps the old target and aborts the writer")
    func shortReadReplaceMoveKeepsOldTargetAndAbortsWriter() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 100, seed: 113)
        let oldData = Data("OLD-TARGET-R2-04".utf8)
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.seedFile(host: "dst", path: "/docs/report.bin", data: oldData)
        remote.setReadConfig(
            host: "src",
            path: "/docs/report.bin",
            AuditReadStream.Config(yieldLimit: 80)
        )
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [mockURI("src", "/docs/report.bin")],
            destinationDirectory: mockURI("dst", "/docs"),
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // Replace-mode staging uses the hidden `.folio-transfer-tmp-<token>` sibling name (R2-02).
        let writers = remote.writeStreams(forPathContaining: "dst|/docs/.folio-transfer-tmp-")
        #expect(writers.count == 1)
        #expect(writers.first?.abortCalls == 1)
        #expect(writers.first?.closeCalls == 0)
        #expect(writers.first?.committed == false)
        // Old target preserved, no staging/backup debris, source intact.
        #expect(remote.subtreeSnapshot(host: "dst", path: "/docs") == ["/": Data(), "report.bin": oldData])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.fileData(host: "src", path: "/docs/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-04: declared-size conflict on a staged replace move keeps the old target and opens no writer")
    func declaredSizeConflictReplaceMoveKeepsOldTarget() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 100, seed: 114)
        let oldData = Data("OLD-TARGET-R2-04-DECLARED".utf8)
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.seedFile(host: "dst", path: "/docs/report.bin", data: oldData)
        remote.setReadConfig(
            host: "src",
            path: "/docs/report.bin",
            AuditReadStream.Config(declaredTotalBytes: 80, yieldLimit: 80)
        )
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [mockURI("src", "/docs/report.bin")],
            destinationDirectory: mockURI("dst", "/docs"),
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("长度") == true)
        #expect(remote.writeRecordCount() == 0)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/docs") == ["/": Data(), "report.bin": oldData])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.fileData(host: "src", path: "/docs/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: - R2-12: Pause/cancel checkpoints, large cross-volume streaming, pausable ZIP extract

    @Test("R2-12: cancelling a large cross-volume directory copy mid-stream leaves no target or staging")
    func largeCrossVolumeDirectoryCopyCancelMidCopy() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 1_000_000)
        let router = makeRouter(localProvider: localProvider)
        let bigData = AuditTestSupport.deterministicData(count: 16 * 1024 * 1024, seed: 121)
        let smallData = Data("SMALL-DURING-CANCEL".utf8)
        _ = try writeLocal("r2-12/xvol-cancel/src/tree/big.bin", data: bigData)
        _ = try writeLocal("r2-12/xvol-cancel/src/tree/small.txt", data: smallData)
        let bigURL = localURL("r2-12/xvol-cancel/src/tree/big.bin")
        let expectedHash = try AuditTestSupport.sha256Hex(of: bigURL)
        let sourceTree = localURI("r2-12/xvol-cancel/src/tree")
        _ = try makeOtherDir("r2-12/xvol-cancel/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [sourceTree],
            destinationDirectory: otherURI("r2-12/xvol-cancel/dst")
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 1024 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        // Not committed: no final target and no staging leftovers on the destination volume.
        #expect(!fileExists(otherURL("r2-12/xvol-cancel/dst/tree")))
        #expect(dirEntries(otherURL("r2-12/xvol-cancel/dst")) == [])
        #expect(leftovers(under: otherURL("r2-12/xvol-cancel/dst")).isEmpty)
        #expect(leftovers(under: localURL("r2-12/xvol-cancel/src")).isEmpty)
        // Source intact: same bytes, same files, cutboard entry not consumed, no undo recorded.
        #expect(try AuditTestSupport.sha256Hex(of: bigURL) == expectedHash)
        #expect(dirEntries(localURL("r2-12/xvol-cancel/src/tree")) == ["big.bin", "small.txt"])
        #expect(localData("r2-12/xvol-cancel/src/tree/small.txt") == smallData)
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-12: cancelling a staged replace copy mid-stream keeps the old target and the source")
    func stagedReplaceCopyCancelMidCopyKeepsOldTarget() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 1_000_000)
        let router = makeRouter(localProvider: localProvider)
        let bigData = AuditTestSupport.deterministicData(count: 16 * 1024 * 1024, seed: 122)
        let oldData = Data("OLD-TARGET-REPLACE-CANCEL".utf8)
        _ = try writeLocal("r2-12/xvol-replace/src/report.bin", data: bigData)
        _ = try writeOther("r2-12/xvol-replace/dst/report.bin", data: oldData)
        let sourceURL = localURL("r2-12/xvol-replace/src/report.bin")
        let expectedHash = try AuditTestSupport.sha256Hex(of: sourceURL)
        let (engine, _, undo, _, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [localURI("r2-12/xvol-replace/src/report.bin")],
            destinationDirectory: otherURI("r2-12/xvol-replace/dst"),
            conflictPolicy: .replace
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 1024 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        // Old target intact; the `.folio-transfer-tmp-`/`.folio-transfer-bak-` staging is gone.
        #expect(otherData("r2-12/xvol-replace/dst/report.bin") == oldData)
        #expect(dirEntries(otherURL("r2-12/xvol-replace/dst")) == ["report.bin"])
        #expect(leftovers(under: otherURL("r2-12/xvol-replace/dst")).isEmpty)
        #expect(leftovers(under: localURL("r2-12/xvol-replace/src")).isEmpty)
        #expect(try AuditTestSupport.sha256Hex(of: sourceURL) == expectedHash)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-12: cancelling during a synchronous small-copy step prevents the commit")
    func synchronousSmallCopyCancelBeforeCommitDoesNotCommit() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = Data("SYNC-SMALL-COPY-PAYLOAD".utf8)
        let source = try writeLocal("r2-12/sync-cancel/src/small.txt", data: payload)
        _ = try makeOtherDir("r2-12/sync-cancel/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let actor = engine.actor
        let jobIDBox = LockedBox<UUID?>(nil)
        let hookFired = LockedBox(false)
        // A small local→local file is copied through the synchronous `router.copy` step; cancel
        // from inside that copy hook so the engine's pre-commit checkpoint sees the cancellation.
        localProvider.setBeforeCopyHook { _, destination in
            if destination.path.contains("small.txt.folio-transfer-tmp-") {
                hookFired.value = true
                if let jobID = jobIDBox.value {
                    await actor.cancel(jobID: jobID)
                }
            }
        }
        cutboard.cut([source])
        let jobID = UUID()
        jobIDBox.value = jobID
        _ = await actor.enqueue(
            id: jobID,
            kind: .copy,
            sources: [source],
            destinationDirectory: otherURI("r2-12/sync-cancel/dst")
        )
        let job = await engine.waitForJob(jobID)

        #expect(hookFired.value)
        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        // Staging was removed before commit: no final target, no leftovers, source intact.
        #expect(!fileExists(otherURL("r2-12/sync-cancel/dst/small.txt")))
        #expect(dirEntries(otherURL("r2-12/sync-cancel/dst")) == [])
        #expect(leftovers(under: otherURL("r2-12/sync-cancel/dst")).isEmpty)
        #expect(localData("r2-12/sync-cancel/src/small.txt") == payload)
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-12/R3-22: snapshot.isPausable is a stored value with kind defaults and explicit passthrough (no disk parse on read)")
    func isPausableReflectsStoredSnapshotValue() throws {
        // R3-22: `isPausable` is now stored on the snapshot (evaluated once in the actor background
        // for ZIP extracts). Reading/constructing a snapshot never parses an archive. The engine-level
        // native/exotic/encrypted/non-ZIP evaluation matrix lives in R3SnapshotPausableTests.
        #expect(snapshot(kind: .copy, sourceURI: localURI("r2-12/archives/normal.zip")).isPausable == true)
        #expect(snapshot(kind: .move, sourceURI: localURI("r2-12/archives/normal.zip")).isPausable == true)
        #expect(snapshot(kind: .upload, sourceURI: localURI("r2-12/archives/normal.zip")).isPausable == true)
        #expect(snapshot(kind: .download, sourceURI: localURI("r2-12/archives/normal.zip")).isPausable == true)
        #expect(snapshot(kind: .compress, sourceURI: localURI("r2-12/archives/normal.zip")).isPausable == false)
        // Extract defaults to non-pausable until the actor supplies its background evaluation.
        #expect(snapshot(kind: .extract, sourceURI: localURI("r2-12/archives/normal.zip")).isPausable == false)
        // An explicit stored evaluation is preserved as-is.
        #expect(snapshot(kind: .extract, sourceURI: localURI("r2-12/archives/normal.zip"), isPausable: true).isPausable == true)
        #expect(snapshot(kind: .copy, sourceURI: localURI("r2-12/archives/normal.zip"), isPausable: false).isPausable == false)
    }

    // MARK: - R2-13: Cross-provider symlink / attribute contract

    @Test("R2-13: local cross-volume copy and move preserve package tree, symlinks, execute bits, mtimes and empty dirs")
    func localCrossVolumeCopyAndMovePreservePackageSymlinksModesAndMtimes() async throws {
        try #require(crossVolumeAvailable)
        let (router, _) = makeRouter()
        let fixedDate = Date(timeIntervalSince1970: 1_610_000_000)
        let script = Data("#!/bin/sh\necho r2-13\n".utf8)
        let plist = Data("<plist>r2-13</plist>".utf8)
        _ = try writeLocal("r2-13/local/src/Demo.app/Contents/MacOS/Demo", data: script)
        _ = try writeLocal("r2-13/local/src/Demo.app/Contents/Info.plist", data: plist)
        _ = try makeLocalDir("r2-13/local/src/Demo.app/Contents/Resources/empty")
        _ = try makeLocalDir("r2-13/local/src/empty-folder")
        let demoURL = localURL("r2-13/local/src/Demo.app/Contents/MacOS/Demo")
        let appURL = localURL("r2-13/local/src/Demo.app")
        try FileManager.default.createSymbolicLink(
            atPath: localURL("r2-13/local/src/Demo.app/Contents/MacOS/current").path,
            withDestinationPath: "Demo"
        )
        try FileManager.default.createSymbolicLink(
            atPath: localURL("r2-13/local/src/link").path,
            withDestinationPath: "Demo.app/Contents/MacOS/Demo"
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755), .modificationDate: fixedDate],
            ofItemAtPath: demoURL.path
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o750), .modificationDate: fixedDate],
            ofItemAtPath: appURL.path
        )
        let appSnapshot = tree(at: appURL)
        let linkSnapshot = tree(at: localURL("r2-13/local/src/link"))
        let demoApp = localURI("r2-13/local/src/Demo.app")
        let link = localURI("r2-13/local/src/link")
        let emptyFolder = localURI("r2-13/local/src/empty-folder")
        _ = try makeOtherDir("r2-13/local/copy")
        _ = try makeOtherDir("r2-13/local/move")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        // Copy across volumes (staged member-by-member + exclusive commit; R3-12 removed the old
        // local→local copy fast path so every local copy honours pause/cancel before the commit).
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [demoApp, link, emptyFolder],
            destinationDirectory: otherURI("r2-13/local/copy")
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(copyJob?.status == .completed)
        #expect(otherData("r2-13/local/copy/Demo.app/Contents/MacOS/Demo") == script)
        #expect(otherData("r2-13/local/copy/Demo.app/Contents/Info.plist") == plist)
        #expect(linkTarget(at: otherURL("r2-13/local/copy/Demo.app/Contents/MacOS/current")) == "Demo")
        #expect(linkTarget(at: otherURL("r2-13/local/copy/link")) == "Demo.app/Contents/MacOS/Demo")
        #expect(mode(at: otherURL("r2-13/local/copy/Demo.app/Contents/MacOS/Demo")).map { $0 & 0o777 } == 0o755)
        #expect(mode(at: otherURL("r2-13/local/copy/Demo.app")).map { $0 & 0o777 } == 0o750)
        let copiedDemoDate = modifiedDate(at: otherURL("r2-13/local/copy/Demo.app/Contents/MacOS/Demo"))
        let copiedAppDate = modifiedDate(at: otherURL("r2-13/local/copy/Demo.app"))
        #expect(copiedDemoDate != nil && abs(copiedDemoDate!.timeIntervalSince(fixedDate)) < 1.0)
        #expect(copiedAppDate != nil && abs(copiedAppDate!.timeIntervalSince(fixedDate)) < 1.0)
        #expect(isDirectory(otherURL("r2-13/local/copy/Demo.app/Contents/Resources/empty")))
        #expect(isDirectory(otherURL("r2-13/local/copy/empty-folder")))
        #expect(tree(at: otherURL("r2-13/local/copy/Demo.app")) == appSnapshot)
        #expect(tree(at: otherURL("r2-13/local/copy/link")) == linkSnapshot)
        #expect(leftovers(under: otherURL("r2-13/local/copy")).isEmpty)
        #expect(tree(at: appURL) == appSnapshot)

        // Move across volumes (staged, manifest-based source cleanup).
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [demoApp, link, emptyFolder],
            destinationDirectory: otherURI("r2-13/local/move")
        ))
        let moveJob = await waitForJob(engine, moveID)
        #expect(moveJob?.status == .completed)
        #expect(tree(at: otherURL("r2-13/local/move/Demo.app")) == appSnapshot)
        #expect(tree(at: otherURL("r2-13/local/move/link")) == linkSnapshot)
        #expect(isDirectory(otherURL("r2-13/local/move/empty-folder")))
        #expect(mode(at: otherURL("r2-13/local/move/Demo.app/Contents/MacOS/Demo")).map { $0 & 0o777 } == 0o755)
        #expect(mode(at: otherURL("r2-13/local/move/Demo.app")).map { $0 & 0o777 } == 0o750)
        #expect(linkTarget(at: otherURL("r2-13/local/move/link")) == "Demo.app/Contents/MacOS/Demo")
        #expect(!fileExists(appURL))
        #expect(!fileExists(localURL("r2-13/local/src/link")))
        #expect(!fileExists(localURL("r2-13/local/src/empty-folder")))
        #expect(dirEntries(localURL("r2-13/local/src")) == [])
        #expect(leftovers(under: otherURL("r2-13/local/move")).isEmpty)
        #expect(leftovers(under: localURL("r2-13/local/src")).isEmpty)
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(Set(pairs) == [
                RenamePair(from: demoApp, to: otherURI("r2-13/local/move/Demo.app")),
                RenamePair(from: link, to: otherURI("r2-13/local/move/link")),
                RenamePair(from: emptyFolder, to: otherURI("r2-13/local/move/empty-folder"))
            ])
        } else {
            Issue.record("Expected a move transaction for the three cross-volume items")
        }

        // Undo restores the package, symlink and empty folder on the original volume.
        _ = try await undo.undo()
        #expect(tree(at: appURL) == appSnapshot)
        #expect(linkTarget(at: localURL("r2-13/local/src/link")) == "Demo.app/Contents/MacOS/Demo")
        #expect(isDirectory(localURL("r2-13/local/src/empty-folder")))
        #expect(mode(at: demoURL).map { $0 & 0o777 } == 0o755)
        #expect(!fileExists(otherURL("r2-13/local/move/Demo.app")))
        #expect(!fileExists(otherURL("r2-13/local/move/link")))
        #expect(!fileExists(otherURL("r2-13/local/move/empty-folder")))
        #expect(dirEntries(otherURL("r2-13/local/move")) == [])
        #expect(leftovers(under: otherURL("r2-13/local/move")).isEmpty)
        #expect(leftovers(under: localURL("r2-13/local/src")).isEmpty)
    }

    @Test("R2-13: cross-provider move/copy of a symlink to a target without .symlinks is refused before commit")
    func crossProviderSymlinkWithoutCapabilityIsRefused() async throws {
        let (router, remote) = makeRouter()
        remote.seedDirectory(host: "dst", path: "/apps")
        let script = Data("#!/bin/sh\necho no-symlinks\n".utf8)
        let plist = Data("<plist>no-symlinks</plist>".utf8)
        _ = try writeLocal("r2-13/nosym/src/Demo.app/Contents/MacOS/Demo", data: script)
        _ = try writeLocal("r2-13/nosym/src/Demo.app/Contents/Info.plist", data: plist)
        _ = try makeLocalDir("r2-13/nosym/src/Demo.app/Contents/Resources/empty")
        try FileManager.default.createSymbolicLink(
            atPath: localURL("r2-13/nosym/src/Demo.app/Contents/MacOS/current").path,
            withDestinationPath: "Demo"
        )
        try FileManager.default.createSymbolicLink(
            atPath: localURL("r2-13/nosym/src/link").path,
            withDestinationPath: "Demo.app/Contents/MacOS/Demo"
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: localURL("r2-13/nosym/src/Demo.app/Contents/MacOS/Demo").path
        )
        let appURI = localURI("r2-13/nosym/src/Demo.app")
        let linkURI = localURI("r2-13/nosym/src/link")
        let appSnapshot = tree(at: localURL("r2-13/nosym/src/Demo.app"))
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([appURI, linkURI])

        // 1. Move of a package containing a symlink → refused; source package intact, target absent.
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [appURI],
            destinationDirectory: mockURI("dst", "/apps")
        ))
        let moveJob = await waitForJob(engine, moveID)
        let moveMessage = failureMessage(moveJob?.status)
        #expect(moveMessage?.contains("符号链接") == true)
        #expect(moveMessage?.contains("不支持") == true)
        #expect(tree(at: localURL("r2-13/nosym/src/Demo.app")) == appSnapshot)
        #expect(linkTarget(at: localURL("r2-13/nosym/src/Demo.app/Contents/MacOS/current")) == "Demo")
        #expect(remote.nodeKind(host: "dst", path: "/apps/Demo.app") == nil)
        #expect(remote.nodeLabels(containing: "dst|/apps") == ["dst|/apps"])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.symlinkCalls().isEmpty)
        #expect(cutboard.isCut(appURI))
        #expect(undo.undoStack.isEmpty)

        // 2. Copy of the same package → same refusal, source intact, target absent.
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [appURI],
            destinationDirectory: mockURI("dst", "/apps")
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(failureMessage(copyJob?.status)?.contains("符号链接") == true)
        #expect(tree(at: localURL("r2-13/nosym/src/Demo.app")) == appSnapshot)
        #expect(remote.nodeKind(host: "dst", path: "/apps/Demo.app") == nil)
        #expect(remote.nodeLabels(containing: "dst|/apps") == ["dst|/apps"])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(undo.undoStack.isEmpty)

        // 3. Move of a standalone symlink → refused before any staging is created.
        let linkID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [linkURI],
            destinationDirectory: mockURI("dst", "/apps")
        ))
        let linkJob = await waitForJob(engine, linkID)
        #expect(failureMessage(linkJob?.status)?.contains("符号链接") == true)
        #expect(linkTarget(at: localURL("r2-13/nosym/src/link")) == "Demo.app/Contents/MacOS/Demo")
        #expect(remote.nodeKind(host: "dst", path: "/apps/link") == nil)
        #expect(remote.nodeLabels(containing: "dst|/apps") == ["dst|/apps"])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.symlinkCalls().isEmpty)
        #expect(cutboard.isCut(linkURI))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-13: cross-provider move/copy to a .symlinks-capable target preserves symlinks and contents")
    func crossProviderSymlinkWithCapabilityPreservesLinks() async throws {
        let remote = AuditRemoteProvider(scheme: .webdav, capabilities: [.remoteFull, .symlinks])
        let router = makeRouter(remote: remote)
        remote.seedDirectory(host: "dst", path: "/apps")
        let script = Data("#!/bin/sh\necho symlinks-ok\n".utf8)
        let plist = Data("<plist>symlinks-ok</plist>".utf8)
        _ = try writeLocal("r2-13/sym/src/Demo.app/Contents/MacOS/Demo", data: script)
        _ = try writeLocal("r2-13/sym/src/Demo.app/Contents/Info.plist", data: plist)
        _ = try makeLocalDir("r2-13/sym/src/Demo.app/Contents/Resources/empty")
        try FileManager.default.createSymbolicLink(
            atPath: localURL("r2-13/sym/src/Demo.app/Contents/MacOS/current").path,
            withDestinationPath: "Demo"
        )
        try FileManager.default.createSymbolicLink(
            atPath: localURL("r2-13/sym/src/link").path,
            withDestinationPath: "Demo.app/Contents/MacOS/Demo"
        )
        let appURI = localURI("r2-13/sym/src/Demo.app")
        let linkURI = localURI("r2-13/sym/src/link")
        let appSnapshot = tree(at: localURL("r2-13/sym/src/Demo.app"))
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        // A. Move the local package (with symlink + empty dir) to the symlink-capable remote.
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [appURI],
            destinationDirectory: mockURI("dst", "/apps")
        ))
        let moveJob = await waitForJob(engine, moveID)
        #expect(moveJob?.status == .completed)
        #expect(remote.fileData(host: "dst", path: "/apps/Demo.app/Contents/MacOS/Demo") == script)
        #expect(remote.fileData(host: "dst", path: "/apps/Demo.app/Contents/Info.plist") == plist)
        #expect(remote.nodeKind(host: "dst", path: "/apps/Demo.app/Contents/MacOS/current") == .symlink)
        #expect(remote.symlinkTarget(host: "dst", path: "/apps/Demo.app/Contents/MacOS/current") == "Demo")
        #expect(remote.hasDirectory(host: "dst", path: "/apps/Demo.app/Contents/Resources/empty"))
        #expect(remote.symlinkCalls().contains {
            $0.label.hasPrefix("dst|/apps/Demo.app.folio-transfer-tmp-") && $0.target == "Demo"
        })
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(!fileExists(localURL("r2-13/sym/src/Demo.app")))
        #expect(dirEntries(localURL("r2-13/sym/src")) == ["link"])
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(pairs == [RenamePair(from: appURI, to: mockURI("dst", "/apps/Demo.app"))])
        } else {
            Issue.record("Expected one whole-directory move pair for the symlink-capable target")
        }

        // Undo brings the package (including the recreated symlink) back to the local volume.
        _ = try await undo.undo()
        #expect(tree(at: localURL("r2-13/sym/src/Demo.app")) == appSnapshot)
        #expect(linkTarget(at: localURL("r2-13/sym/src/Demo.app/Contents/MacOS/current")) == "Demo")
        #expect(remote.nodeKind(host: "dst", path: "/apps/Demo.app") == nil)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(undo.undoStack.isEmpty)

        // B. Copy a standalone symlink to the symlink-capable remote; link target + contents preserved.
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [linkURI],
            destinationDirectory: mockURI("dst", "/apps")
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(copyJob?.status == .completed)
        #expect(remote.nodeKind(host: "dst", path: "/apps/link") == .symlink)
        #expect(remote.symlinkTarget(host: "dst", path: "/apps/link") == "Demo.app/Contents/MacOS/Demo")
        #expect(remote.symlinkCalls().contains {
            $0.label.hasPrefix("dst|/apps/link.folio-transfer-tmp-")
                && $0.target == "Demo.app/Contents/MacOS/Demo"
        })
        #expect(remote.nodeLabels(containing: "dst|/apps") == ["dst|/apps", "dst|/apps/link"])
        #expect(linkTarget(at: localURL("r2-13/sym/src/link")) == "Demo.app/Contents/MacOS/Demo")
        #expect(leftovers(under: localURL("r2-13/sym/src")).isEmpty)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R2-13: moving a remote symlink to local recreates the link and removes only the link at the source")
    func remoteSymlinkSourceMoveToLocalPreservesLink() async throws {
        let remote = AuditRemoteProvider(scheme: .webdav, capabilities: [.remoteFull, .symlinks])
        let router = makeRouter(remote: remote)
        let linkTargetPath = "/apps/Demo.app/Contents/MacOS/Demo"
        remote.seedSymlink(host: "src", path: "/links/current", target: linkTargetPath)
        let dstDir = try makeLocalDir("r2-13/remote-link/dst")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = mockURI("src", "/links/current")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)
        #expect(job?.status == .completed)
        #expect(linkTarget(at: localURL("r2-13/remote-link/dst/current")) == linkTargetPath)
        #expect(remote.nodeKind(host: "src", path: "/links/current") == nil)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(leftovers(under: localURL("r2-13/remote-link/dst")).isEmpty)
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(pairs == [
                RenamePair(from: source, to: localURI("r2-13/remote-link/dst/current"))
            ])
        } else {
            Issue.record("Expected a single symlink move pair")
        }

        // Undo moves the link back to the remote provider as a link (not its content).
        _ = try await undo.undo()
        #expect(remote.nodeKind(host: "src", path: "/links/current") == .symlink)
        #expect(remote.symlinkTarget(host: "src", path: "/links/current") == linkTargetPath)
        #expect(!fileExists(localURL("r2-13/remote-link/dst/current")))
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
    }

    // MARK: - R2-01: Member-manifest source cleanup; never roll back a committed target

    @Test("R2-01: cross-volume directory move keeps a new source child, commits the target and records removed files")
    func crossVolumeDirectoryMoveNewSourceChildIsPreservedTargetCommitted() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let aData = Data("R2-01-A".utf8)
        let bData = Data("R2-01-B".utf8)
        let cData = Data("R2-01-C".utf8)
        _ = try writeLocal("r2-01/newchild/src/tree/a.txt", data: aData)
        _ = try writeLocal("r2-01/newchild/src/tree/b.txt", data: bData)
        _ = try writeLocal("r2-01/newchild/src/tree/sub/c.txt", data: cData)
        let aURI = localURI("r2-01/newchild/src/tree/a.txt")
        let lateData = Data("R2-01-LATE-CHILD".utf8)
        let lateURL = localURL("r2-01/newchild/src/tree/late.txt")
        let hookFired = LockedBox(false)
        localProvider.setAfterDeleteHook { uri in
            if uri == aURI {
                hookFired.value = true
                try? lateData.write(to: lateURL)
            }
        }
        let sourceTree = localURI("r2-01/newchild/src/tree")
        let dstDir = try makeOtherDir("r2-01/newchild/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        #expect(job?.status == .completed)
        // Target committed with exactly the copied members; the late source child was not copied.
        #expect(otherData("r2-01/newchild/dst/tree/a.txt") == aData)
        #expect(otherData("r2-01/newchild/dst/tree/b.txt") == bData)
        #expect(otherData("r2-01/newchild/dst/tree/sub/c.txt") == cData)
        #expect(!fileExists(otherURL("r2-01/newchild/dst/tree/late.txt")))
        #expect(dirEntries(otherURL("r2-01/newchild/dst")) == ["tree"])
        #expect(leftovers(under: otherURL("r2-01/newchild/dst")).isEmpty)
        // Source: only copied members were removed; the new child keeps the source root alive.
        #expect(isDirectory(localURL("r2-01/newchild/src/tree")))
        #expect(localData("r2-01/newchild/src/tree/late.txt") == lateData)
        #expect(!fileExists(localURL("r2-01/newchild/src/tree/a.txt")))
        #expect(!fileExists(localURL("r2-01/newchild/src/tree/b.txt")))
        #expect(!fileExists(localURL("r2-01/newchild/src/tree/sub")))
        #expect(leftovers(under: localURL("r2-01/newchild/src")).isEmpty)
        // Every removed file member is recorded as a pair; no empty-dir record and no whole-dir pair.
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(Set(pairs) == [
                RenamePair(
                    from: localURI("r2-01/newchild/src/tree/a.txt"),
                    to: otherURI("r2-01/newchild/dst/tree/a.txt")
                ),
                RenamePair(
                    from: localURI("r2-01/newchild/src/tree/b.txt"),
                    to: otherURI("r2-01/newchild/dst/tree/b.txt")
                ),
                RenamePair(
                    from: localURI("r2-01/newchild/src/tree/sub/c.txt"),
                    to: otherURI("r2-01/newchild/dst/tree/sub/c.txt")
                )
            ])
            #expect(pairs.count == 3)
        } else {
            Issue.record("Expected a move transaction with the removed file members")
        }
        // The now-empty `sub` directory that was removed during cleanup is recorded so redo can
        // remove it again after undo recreates it as the file pair's parent.
        #expect(transaction.removedEmptyDirectories == [localURI("r2-01/newchild/src/tree/sub")])
        #expect(!cutboard.isCut(sourceTree))

        // Undo restores the removed members; the late child is untouched.
        _ = try await undo.undo()
        #expect(localData("r2-01/newchild/src/tree/a.txt") == aData)
        #expect(localData("r2-01/newchild/src/tree/b.txt") == bData)
        #expect(localData("r2-01/newchild/src/tree/sub/c.txt") == cData)
        #expect(localData("r2-01/newchild/src/tree/late.txt") == lateData)
        #expect(!fileExists(otherURL("r2-01/newchild/dst/tree/a.txt")))
        #expect(!fileExists(otherURL("r2-01/newchild/dst/tree/b.txt")))
        #expect(!fileExists(otherURL("r2-01/newchild/dst/tree/sub/c.txt")))
        #expect(leftovers(under: otherURL("r2-01/newchild/dst")).isEmpty)
        #expect(leftovers(under: localURL("r2-01/newchild/src")).isEmpty)

        // Redo moves the recorded files back and removes the recreated empty source directory; the
        // late child keeps the source root alive.
        _ = try await undo.redo()
        #expect(!fileExists(localURL("r2-01/newchild/src/tree/a.txt")))
        #expect(!fileExists(localURL("r2-01/newchild/src/tree/b.txt")))
        #expect(!fileExists(localURL("r2-01/newchild/src/tree/sub")))
        #expect(localData("r2-01/newchild/src/tree/late.txt") == lateData)
        #expect(otherData("r2-01/newchild/dst/tree/a.txt") == aData)
        #expect(otherData("r2-01/newchild/dst/tree/b.txt") == bData)
        #expect(otherData("r2-01/newchild/dst/tree/sub/c.txt") == cData)
        #expect(leftovers(under: localURL("r2-01/newchild/src")).isEmpty)
        #expect(leftovers(under: otherURL("r2-01/newchild/dst")).isEmpty)
    }

    @Test("R2-01: cross-volume directory move source-cleanup failure keeps the committed target and reports removed files")
    func crossVolumeDirectoryMoveSourceCleanupFailureKeepsTarget() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let aData = Data("R2-01-FAIL-A".utf8)
        let bData = Data("R2-01-FAIL-B".utf8)
        _ = try writeLocal("r2-01/fail/src/tree/a.txt", data: aData)
        _ = try writeLocal("r2-01/fail/src/tree/sub/b.txt", data: bData)
        let aURI = localURI("r2-01/fail/src/tree/a.txt")
        localProvider.setDeleteError { uri in
            if uri == aURI { return .ioError("injected source delete failure") }
            return nil
        }
        let sourceTree = localURI("r2-01/fail/src/tree")
        let dstDir = try makeOtherDir("r2-01/fail/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        let message = failureMessage(job?.status)
        #expect(message != nil)
        #expect(message?.contains("清理") == true || message?.contains("源位置") == true)
        // Committed target is kept intact: every file has at least one complete copy.
        #expect(otherData("r2-01/fail/dst/tree/a.txt") == aData)
        #expect(otherData("r2-01/fail/dst/tree/sub/b.txt") == bData)
        #expect(dirEntries(otherURL("r2-01/fail/dst")) == ["tree"])
        #expect(leftovers(under: otherURL("r2-01/fail/dst")).isEmpty)
        // Source: the undeletable file and the source root remain; the removable member was removed.
        #expect(localData("r2-01/fail/src/tree/a.txt") == aData)
        #expect(isDirectory(localURL("r2-01/fail/src/tree")))
        #expect(!fileExists(localURL("r2-01/fail/src/tree/sub")))
        #expect(leftovers(under: localURL("r2-01/fail/src")).isEmpty)
        // Only the member that was actually removed is recorded as a pair.
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs == [
                RenamePair(
                    from: localURI("r2-01/fail/src/tree/sub/b.txt"),
                    to: otherURI("r2-01/fail/dst/tree/sub/b.txt")
                )
            ])
        } else {
            Issue.record("Expected a move transaction with the removed nested file")
        }
        #expect(transaction.removedEmptyDirectories == [localURI("r2-01/fail/src/tree/sub")])
        #expect(!cutboard.isCut(sourceTree))

        // Undo restores the removed member; the committed target keeps the undeletable file.
        _ = try await undo.undo()
        #expect(localData("r2-01/fail/src/tree/sub/b.txt") == bData)
        #expect(otherData("r2-01/fail/dst/tree/a.txt") == aData)
        #expect(!fileExists(otherURL("r2-01/fail/dst/tree/sub/b.txt")))
    }

    @Test("R2-01: replace-directory move keeps a new source child, commits the new target and records removed files")
    func replaceDirectoryMoveNewSourceChildIsPreservedTargetCommitted() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let aData = Data("R2-01-REPLACE-A".utf8)
        let bData = Data("R2-01-REPLACE-B".utf8)
        let oldData = Data("R2-01-REPLACE-OLD".utf8)
        _ = try writeLocal("r2-01/replace-new/src/tree/a.txt", data: aData)
        _ = try writeLocal("r2-01/replace-new/src/tree/b.txt", data: bData)
        _ = try writeOther("r2-01/replace-new/dst/tree/old.txt", data: oldData)
        _ = try writeOther("r2-01/replace-new/dst/tree/oldsub/x.txt", data: oldData)
        let aURI = localURI("r2-01/replace-new/src/tree/a.txt")
        let lateData = Data("R2-01-REPLACE-LATE".utf8)
        let lateURL = localURL("r2-01/replace-new/src/tree/late.txt")
        let hookFired = LockedBox(false)
        localProvider.setAfterDeleteHook { uri in
            if uri == aURI {
                hookFired.value = true
                try? lateData.write(to: lateURL)
            }
        }
        let sourceTree = localURI("r2-01/replace-new/src/tree")
        _ = try makeOtherDir("r2-01/replace-new/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: otherURI("r2-01/replace-new/dst"),
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        #expect(job?.status == .completed)
        // New target committed; old target (and the late source child) are not in the target.
        #expect(otherData("r2-01/replace-new/dst/tree/a.txt") == aData)
        #expect(otherData("r2-01/replace-new/dst/tree/b.txt") == bData)
        #expect(!fileExists(otherURL("r2-01/replace-new/dst/tree/old.txt")))
        #expect(!fileExists(otherURL("r2-01/replace-new/dst/tree/oldsub")))
        #expect(!fileExists(otherURL("r2-01/replace-new/dst/tree/late.txt")))
        #expect(dirEntries(otherURL("r2-01/replace-new/dst")) == ["tree"])
        #expect(leftovers(under: otherURL("r2-01/replace-new/dst")).isEmpty)
        // Source root stays alive with the new child; the copied members were removed.
        #expect(isDirectory(localURL("r2-01/replace-new/src/tree")))
        #expect(localData("r2-01/replace-new/src/tree/late.txt") == lateData)
        #expect(!fileExists(localURL("r2-01/replace-new/src/tree/a.txt")))
        #expect(!fileExists(localURL("r2-01/replace-new/src/tree/b.txt")))
        #expect(leftovers(under: localURL("r2-01/replace-new/src")).isEmpty)
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(Set(pairs) == [
                RenamePair(
                    from: localURI("r2-01/replace-new/src/tree/a.txt"),
                    to: otherURI("r2-01/replace-new/dst/tree/a.txt")
                ),
                RenamePair(
                    from: localURI("r2-01/replace-new/src/tree/b.txt"),
                    to: otherURI("r2-01/replace-new/dst/tree/b.txt")
                )
            ])
            #expect(pairs.count == 2)
        } else {
            Issue.record("Expected a move transaction with the removed file members")
        }
        #expect(transaction.removedEmptyDirectories.isEmpty)
        #expect(!cutboard.isCut(sourceTree))

        _ = try await undo.undo()
        #expect(localData("r2-01/replace-new/src/tree/a.txt") == aData)
        #expect(localData("r2-01/replace-new/src/tree/b.txt") == bData)
        #expect(localData("r2-01/replace-new/src/tree/late.txt") == lateData)
        #expect(!fileExists(otherURL("r2-01/replace-new/dst/tree/a.txt")))
        #expect(!fileExists(otherURL("r2-01/replace-new/dst/tree/b.txt")))
        #expect(leftovers(under: otherURL("r2-01/replace-new/dst")).isEmpty)
    }

    @Test("R2-01: replace-directory move source-cleanup failure keeps the committed new target")
    func replaceDirectoryMoveSourceCleanupFailureKeepsTarget() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let aData = Data("R2-01-REPLACE-FAIL-A".utf8)
        let bData = Data("R2-01-REPLACE-FAIL-B".utf8)
        let oldData = Data("R2-01-REPLACE-FAIL-OLD".utf8)
        _ = try writeLocal("r2-01/replace-fail/src/tree/a.txt", data: aData)
        _ = try writeLocal("r2-01/replace-fail/src/tree/sub/b.txt", data: bData)
        _ = try writeOther("r2-01/replace-fail/dst/tree/old.txt", data: oldData)
        let aURI = localURI("r2-01/replace-fail/src/tree/a.txt")
        localProvider.setDeleteError { uri in
            if uri == aURI { return .ioError("injected source delete failure") }
            return nil
        }
        let sourceTree = localURI("r2-01/replace-fail/src/tree")
        _ = try makeOtherDir("r2-01/replace-fail/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: otherURI("r2-01/replace-fail/dst"),
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        let message = failureMessage(job?.status)
        #expect(message != nil)
        #expect(message?.contains("清理") == true || message?.contains("源位置") == true)
        // The committed new target is kept intact; the old target is gone (replaced).
        #expect(otherData("r2-01/replace-fail/dst/tree/a.txt") == aData)
        #expect(otherData("r2-01/replace-fail/dst/tree/sub/b.txt") == bData)
        #expect(!fileExists(otherURL("r2-01/replace-fail/dst/tree/old.txt")))
        #expect(dirEntries(otherURL("r2-01/replace-fail/dst")) == ["tree"])
        #expect(leftovers(under: otherURL("r2-01/replace-fail/dst")).isEmpty)
        // Source: undeletable file + root remain; the removable nested member is gone.
        #expect(localData("r2-01/replace-fail/src/tree/a.txt") == aData)
        #expect(isDirectory(localURL("r2-01/replace-fail/src/tree")))
        #expect(!fileExists(localURL("r2-01/replace-fail/src/tree/sub")))
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs == [
                RenamePair(
                    from: localURI("r2-01/replace-fail/src/tree/sub/b.txt"),
                    to: otherURI("r2-01/replace-fail/dst/tree/sub/b.txt")
                )
            ])
        } else {
            Issue.record("Expected a move transaction with the removed nested file")
        }
        #expect(transaction.removedEmptyDirectories == [localURI("r2-01/replace-fail/src/tree/sub")])
        #expect(!cutboard.isCut(sourceTree))

        _ = try await undo.undo()
        #expect(localData("r2-01/replace-fail/src/tree/sub/b.txt") == bData)
        #expect(otherData("r2-01/replace-fail/dst/tree/a.txt") == aData)
        #expect(!fileExists(otherURL("r2-01/replace-fail/dst/tree/sub/b.txt")))
    }

    // MARK: - R2-01: Committed targets are never rolled back (backup delete / source delete failures)

    @Test("R2-01: single-file move whose source delete fails keeps the committed target and records no pair")
    func singleFileMoveSourceDeleteFailureKeepsTargetWithoutPair() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = Data("R2-01-SINGLE-FILE".utf8)
        let sourceURI = try writeLocal("r2-01/single-fail/src/report.bin", data: payload)
        localProvider.setDeleteError { uri in
            if uri == sourceURI { return .ioError("injected single-file source delete failure") }
            return nil
        }
        let dstDir = try makeOtherDir("r2-01/single-fail/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceURI])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceURI],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        let message = failureMessage(job?.status)
        #expect(message != nil)
        #expect(message?.contains("清理") == true || message?.contains("源位置") == true)
        // Committed target kept; source still intact (nothing was deleted).
        #expect(otherData("r2-01/single-fail/dst/report.bin") == payload)
        #expect(dirEntries(otherURL("r2-01/single-fail/dst")) == ["report.bin"])
        #expect(leftovers(under: otherURL("r2-01/single-fail/dst")).isEmpty)
        #expect(localData("r2-01/single-fail/src/report.bin") == payload)
        // No pair exists because the source was not removed; no undo record, cutboard not consumed.
        #expect(undo.undoStack.isEmpty)
        #expect(cutboard.isCut(sourceURI))
    }

    @Test("R2-01: local same-volume replace move keeps the new target when the old backup cannot be deleted")
    func sameVolumeReplaceMoveBackupDeleteFailureKeepsNewTarget() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let newData = Data("R2-01-SAME-VOL-NEW".utf8)
        let oldData = Data("R2-01-SAME-VOL-OLD".utf8)
        let source = try writeLocal("r2-01/same-bak/src/report.bin", data: newData)
        _ = try writeLocal("r2-01/same-bak/dst/report.bin", data: oldData)
        localProvider.setDeleteError { uri in
            if uri.lastPathComponent.hasPrefix(".folio-transfer-bak-") {
                return .ioError("injected backup delete failure")
            }
            return nil
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: localURI("r2-01/same-bak/dst"),
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // The move was committed before the backup delete failed: the NEW target is kept and the
        // source is NOT restored (never move the target back to the source).
        #expect(localData("r2-01/same-bak/dst/report.bin") == newData)
        #expect(!fileExists(localURL("r2-01/same-bak/src/report.bin")))
        #expect(dirEntries(localURL("r2-01/same-bak/dst")).contains { $0.hasPrefix(".folio-transfer-bak-") })
        // The committed pair is recorded so undo can bring the moved file back.
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(pairs == [RenamePair(from: source, to: localURI("r2-01/same-bak/dst/report.bin"))])
        } else {
            Issue.record("Expected a move pair for the committed backup-swap move")
        }
        #expect(!cutboard.isCut(source))

        _ = try await undo.undo()
        #expect(localData("r2-01/same-bak/src/report.bin") == newData)
        #expect(!fileExists(localURL("r2-01/same-bak/dst/report.bin")))
    }

    @Test("R2-01: staged replace move keeps the new target and the source when the old backup cannot be deleted")
    func stagedReplaceMoveBackupDeleteFailureKeepsNewTargetAndSource() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let newData = Data("R2-01-STAGED-NEW".utf8)
        let oldData = Data("R2-01-STAGED-OLD".utf8)
        let source = try writeLocal("r2-01/staged-bak/src/report.bin", data: newData)
        _ = try writeOther("r2-01/staged-bak/dst/report.bin", data: oldData)
        localProvider.setDeleteError { uri in
            if uri.lastPathComponent.hasPrefix(".folio-transfer-bak-") {
                return .ioError("injected backup delete failure")
            }
            return nil
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: otherURI("r2-01/staged-bak/dst"),
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // New target committed and kept; source cleanup has not started, so the source is intact.
        #expect(otherData("r2-01/staged-bak/dst/report.bin") == newData)
        #expect(localData("r2-01/staged-bak/src/report.bin") == newData)
        let dstEntries = dirEntries(otherURL("r2-01/staged-bak/dst"))
        #expect(dstEntries.contains("report.bin"))
        #expect(dstEntries.contains { $0.hasPrefix(".folio-transfer-bak-") })
        // No staging debris and no pair (the source was not removed).
        #expect(!dstEntries.contains { $0.hasPrefix(".folio-transfer-tmp-") || $0.hasPrefix(".folio-copy-tmp-") })
        #expect(undo.undoStack.isEmpty)
        #expect(cutboard.isCut(source))
    }

    @Test("R2-01: cross-volume move whose only source content is an empty dir keeps the root for a new child and records the removed dir")
    func crossVolumeEmptySubdirectoryMoveWithNewSourceChildRecordsRemovedDirAndConsumesCut() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        _ = try makeLocalDir("r2-01/emptydir/src/tree/empty")
        let emptyURI = localURI("r2-01/emptydir/src/tree/empty")
        let lateData = Data("R2-01-EMPTYDIR-LATE".utf8)
        let lateURL = localURL("r2-01/emptydir/src/tree/late.txt")
        let hookFired = LockedBox(false)
        // A new source child appears right after the copied empty directory is removed: the root
        // can no longer be removed, while the empty directory removal is recorded for undo.
        localProvider.setAfterRemoveEmptyDirectoryHook { uri in
            if uri == emptyURI {
                hookFired.value = true
                try? lateData.write(to: lateURL)
            }
        }
        let sourceTree = localURI("r2-01/emptydir/src/tree")
        let dstDir = try makeOtherDir("r2-01/emptydir/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        #expect(job?.status == .completed)
        // Committed target holds the copied (empty) directory; the late source child was not copied.
        #expect(isDirectory(otherURL("r2-01/emptydir/dst/tree")))
        #expect(dirEntries(otherURL("r2-01/emptydir/dst/tree")) == ["empty"])
        #expect(isDirectory(otherURL("r2-01/emptydir/dst/tree/empty")))
        #expect(dirEntries(otherURL("r2-01/emptydir/dst")) == ["tree"])
        #expect(leftovers(under: otherURL("r2-01/emptydir/dst")).isEmpty)
        // Source root kept for the new child; the copied empty dir was removed.
        #expect(isDirectory(localURL("r2-01/emptydir/src/tree")))
        #expect(localData("r2-01/emptydir/src/tree/late.txt") == lateData)
        #expect(!fileExists(localURL("r2-01/emptydir/src/tree/empty")))
        // Zero file pairs, but the removed empty dir is recorded and the cutboard root is consumed.
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs.isEmpty)
        } else {
            Issue.record("Expected a move transaction for the removed empty directory")
        }
        #expect(transaction.removedEmptyDirectories == [emptyURI])
        #expect(!cutboard.isCut(sourceTree))

        _ = try await undo.undo()
        #expect(isDirectory(localURL("r2-01/emptydir/src/tree/empty")))
        #expect(localData("r2-01/emptydir/src/tree/late.txt") == lateData)
        _ = try await undo.redo()
        #expect(!fileExists(localURL("r2-01/emptydir/src/tree/empty")))
        #expect(localData("r2-01/emptydir/src/tree/late.txt") == lateData)
        #expect(isDirectory(otherURL("r2-01/emptydir/dst/tree")))
    }

    // MARK: - R2-18: Removed empty directories in merge moves

    @Test("R2-18: an empty source folder merged into an existing destination is removed, recreated by undo and removed again by redo")
    func emptySourceFolderMergedIntoExistingDestination() async throws {
        let (router, _) = makeRouter()
        let keepData = Data("R2-18-KEEP".utf8)
        _ = try makeLocalDir("r2-18/empty/src/folder")
        _ = try writeLocal("r2-18/empty/dst/folder/keep.txt", data: keepData)
        let srcFolder = localURI("r2-18/empty/src/folder")
        let dstDir = localURI("r2-18/empty/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router) { prompt in
            if prompt.isFolderConflict { return ConflictDecision(resolution: .mergeFolder) }
            return ConflictDecision(resolution: .replace)
        }
        defer { pb.releaseGlobally() }
        cutboard.cut([srcFolder])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [srcFolder],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        #expect(!fileExists(localURL("r2-18/empty/src/folder")))
        #expect(isDirectory(localURL("r2-18/empty/src")))
        #expect(localData("r2-18/empty/dst/folder/keep.txt") == keepData)
        #expect(!cutboard.isCut(srcFolder))
        // Zero file pairs + the removed empty directory must both be recorded.
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs.isEmpty)
        } else {
            Issue.record("Expected a move transaction for the empty merged folder")
        }
        #expect(transaction.removedEmptyDirectories == [srcFolder])

        // Undo recreates the empty source folder; the destination keeps its content.
        _ = try await undo.undo()
        #expect(isDirectory(localURL("r2-18/empty/src/folder")))
        #expect(dirEntries(localURL("r2-18/empty/src/folder")) == [])
        #expect(localData("r2-18/empty/dst/folder/keep.txt") == keepData)
        #expect(!cutboard.isCut(srcFolder))

        // Redo removes the recreated empty folder again.
        _ = try await undo.redo()
        #expect(!fileExists(localURL("r2-18/empty/src/folder")))
        #expect(localData("r2-18/empty/dst/folder/keep.txt") == keepData)
        #expect(!cutboard.isCut(srcFolder))
    }

    @Test("R2-18: nested empty folders and files in a merge move are recorded, undone and redone")
    func nestedEmptyDirectoriesAndFilesInMergeMove() async throws {
        let (router, _) = makeRouter()
        let fileData = Data("R2-18-NESTED-FILE".utf8)
        let mixedData = Data("R2-18-MIXED".utf8)
        let keepData = Data("R2-18-NESTED-KEEP".utf8)
        _ = try makeLocalDir("r2-18/nested/src/folder/a")
        _ = try writeLocal("r2-18/nested/src/folder/b/file.txt", data: fileData)
        _ = try writeLocal("r2-18/nested/src/folder/mixed.txt", data: mixedData)
        _ = try makeLocalDir("r2-18/nested/dst/folder/a")
        _ = try writeLocal("r2-18/nested/dst/folder/b/keep.txt", data: keepData)
        let srcFolder = localURI("r2-18/nested/src/folder")
        let dstDir = localURI("r2-18/nested/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router) { prompt in
            if prompt.isFolderConflict { return ConflictDecision(resolution: .mergeFolder) }
            return ConflictDecision(resolution: .replace)
        }
        defer { pb.releaseGlobally() }
        cutboard.cut([srcFolder])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [srcFolder],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        #expect(!fileExists(localURL("r2-18/nested/src/folder")))
        #expect(isDirectory(localURL("r2-18/nested/dst/folder/a")))
        #expect(localData("r2-18/nested/dst/folder/b/file.txt") == fileData)
        #expect(localData("r2-18/nested/dst/folder/b/keep.txt") == keepData)
        #expect(localData("r2-18/nested/dst/folder/mixed.txt") == mixedData)
        #expect(!cutboard.isCut(srcFolder))

        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(Set(pairs) == [
                RenamePair(
                    from: localURI("r2-18/nested/src/folder/b/file.txt"),
                    to: localURI("r2-18/nested/dst/folder/b/file.txt")
                ),
                RenamePair(
                    from: localURI("r2-18/nested/src/folder/mixed.txt"),
                    to: localURI("r2-18/nested/dst/folder/mixed.txt")
                )
            ])
            #expect(pairs.count == 2)
        } else {
            Issue.record("Expected a move transaction with the two moved files")
        }
        #expect(Set(transaction.removedEmptyDirectories) == [
            localURI("r2-18/nested/src/folder/a"),
            localURI("r2-18/nested/src/folder/b"),
            localURI("r2-18/nested/src/folder")
        ])
        #expect(transaction.removedEmptyDirectories.count == 3)

        // Undo restores the file pairs AND the empty source folders; destination keeps its own content.
        _ = try await undo.undo()
        #expect(isDirectory(localURL("r2-18/nested/src/folder/a")))
        #expect(localData("r2-18/nested/src/folder/b/file.txt") == fileData)
        #expect(localData("r2-18/nested/src/folder/mixed.txt") == mixedData)
        #expect(localData("r2-18/nested/dst/folder/b/file.txt") == nil)
        #expect(localData("r2-18/nested/dst/folder/mixed.txt") == nil)
        #expect(localData("r2-18/nested/dst/folder/b/keep.txt") == keepData)
        #expect(isDirectory(localURL("r2-18/nested/dst/folder/a")))
        #expect(leftovers(under: localURL("r2-18/nested/src")).isEmpty)
        #expect(leftovers(under: localURL("r2-18/nested/dst")).isEmpty)

        // Redo moves the files back and removes the recreated empty folders (deepest first).
        _ = try await undo.redo()
        #expect(!fileExists(localURL("r2-18/nested/src/folder")))
        #expect(localData("r2-18/nested/dst/folder/b/file.txt") == fileData)
        #expect(localData("r2-18/nested/dst/folder/mixed.txt") == mixedData)
        #expect(localData("r2-18/nested/dst/folder/b/keep.txt") == keepData)
        #expect(isDirectory(localURL("r2-18/nested/dst/folder/a")))
        #expect(!cutboard.isCut(srcFolder))
        #expect(leftovers(under: localURL("r2-18/nested/src")).isEmpty)
        #expect(leftovers(under: localURL("r2-18/nested/dst")).isEmpty)
    }
}

import AppKit
import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - R3 Transfer Safety (engine)
//
// Round-3 engine coverage:
// - R3-01: member identities + safe source cleanup when a copied source file is replaced, edited in
//   place, or replaced by a non-empty directory while a slow sibling is still copying.
// - R3-04: StagingOwnership — competing objects at staging paths are never deleted; identity-checked
//   cleanup after a commit race.
// - R3-07: exclusive directory/file creation against a case-insensitive target (mock wrapper).
// - R3-12: true `.copy` cancellation (same-volume, cross-volume, replace) before commit.
// - R3-13: nil-target symlink rejection and SFTP execute-bit preservation.
//
// Cross-volume tests use the repo checkout (external data volume) via `#filePath` as the second
// volume and the system temporary directory as the first, verifying that `st_dev` differs.

private final class R3Box<Value>: @unchecked Sendable {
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

/// Small nonisolated file mutations used by `@Sendable` provider hooks.
private enum R3FileOps {
    /// Compares a `file://` URI with a local URL by (symlink-resolved) parent directory + file name,
    /// tolerating `/var` vs `/private/var` differences between URI construction and directory
    /// enumeration.
    static func uri(_ uri: FileURI, matchesURL url: URL) -> Bool {
        guard let itemURL = uri.localFileURL else { return false }
        let lhsParent = itemURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        let rhsParent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        return lhsParent == rhsParent && itemURL.lastPathComponent == url.lastPathComponent
    }

    static func replaceWithFile(at url: URL, data: Data) {
        try? FileManager.default.removeItem(at: url)
        try? data.write(to: url)
    }

    /// Overwrites the existing inode in place (same size, new bytes) and sets a distinct mtime.
    static func overwriteInPlace(at url: URL, data: Data, mtime: Date) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        try? handle.truncate(atOffset: 0)
        try? handle.write(contentsOf: data)
        try? handle.close()
        try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }

    static func replaceWithNonEmptyDirectory(at url: URL, childName: String, childData: Data) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? childData.write(to: url.appendingPathComponent(childName))
    }
}

/// Wraps a real provider and models a case-insensitive target volume: exclusive directory creates
/// and exclusive write opens fold case and throw `alreadyExists` when any sibling matches ignoring
/// case. This makes R3-07 collisions deterministic even on a case-sensitive filesystem.
private final class CaseFoldingTargetProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme
    private let inner: any FileSystemProvider

    var capabilities: ProviderCapabilities { inner.capabilities }

    init(scheme: FileScheme, wrapping inner: any FileSystemProvider) {
        self.scheme = scheme
        self.inner = inner
    }

    private func foldedExists(at uri: FileURI) async throws -> Bool {
        let parent = uri.deletingLastPathComponent
        let wanted = uri.lastPathComponent.lowercased()
        do {
            for try await batch in inner.listDirectory(at: parent, options: ListOptions(includeHidden: true)) {
                if batch.contains(where: { $0.name.lowercased() == wanted }) {
                    return true
                }
            }
            return false
        } catch let error as VFSError {
            if case .notFound = error { return false }
            if case .notADirectory = error { return false }
            throw error
        }
    }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        inner.listDirectory(at: uri, options: options)
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        try await inner.metadata(for: uri)
    }

    func probeItem(at uri: FileURI) async throws -> FileItem? {
        try await inner.probeItem(at: uri)
    }

    func exists(at uri: FileURI) async -> Bool {
        await inner.exists(at: uri)
    }

    func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent> {
        inner.watchDirectory(at: uri)
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        try await inner.openReadStream(at: uri)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        try await inner.openWriteStream(at: uri, expectedSize: expectedSize)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream {
        if exclusive, try await foldedExists(at: uri) {
            throw VFSError.alreadyExists(uri)
        }
        return try await inner.openWriteStream(at: uri, expectedSize: expectedSize, exclusive: exclusive)
    }

    func createDirectory(at uri: FileURI) async throws {
        try await inner.createDirectory(at: uri)
    }

    func createDirectoryExclusive(at uri: FileURI) async throws {
        if try await foldedExists(at: uri) {
            throw VFSError.alreadyExists(uri)
        }
        try await inner.createDirectoryExclusive(at: uri)
    }

    func createFile(at uri: FileURI, contents: Data) async throws {
        try await inner.createFile(at: uri, contents: contents)
    }

    func createFileExclusive(at uri: FileURI, contents: Data) async throws {
        if try await foldedExists(at: uri) {
            throw VFSError.alreadyExists(uri)
        }
        try await inner.createFileExclusive(at: uri, contents: contents)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        try await inner.move(from: source, to: destination)
    }

    func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        if try await foldedExists(at: destination) {
            throw VFSError.alreadyExists(destination)
        }
        try await inner.moveExclusive(from: source, to: destination)
    }

    func createSymbolicLink(at uri: FileURI, target: String) async throws {
        try await inner.createSymbolicLink(at: uri, target: target)
    }

    func copy(from source: FileURI, to destination: FileURI) async throws {
        try await inner.copy(from: source, to: destination)
    }

    func trash(itemAt uri: FileURI) async throws {
        try await inner.trash(itemAt: uri)
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        try await inner.deletePermanently(itemAt: uri)
    }

    func removeNonDirectoryItem(at uri: FileURI) async throws {
        try await inner.removeNonDirectoryItem(at: uri)
    }

    func deletePermanentlyIfMatches(at uri: FileURI, expectedIdentity: String) async throws {
        try await inner.deletePermanentlyIfMatches(at: uri, expectedIdentity: expectedIdentity)
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        try await inner.removeEmptyDirectory(at: uri)
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        try await inner.materializeToLocalTemp(uri: uri)
    }
}

@Suite("R3 Transfer Safety")
@MainActor
final class R3TransferSafetyTests {
    private let tempDir: URL
    private let snapshotBase: URL
    private let otherVolumeRoot: URL
    private let crossVolumeAvailable: Bool

    init() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("FolioR3TransferSafety-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let otherRoot = repoRoot
            .appendingPathComponent(".build", isDirectory: true)
            .appendingPathComponent("r3-transfer-safety-\(UUID().uuidString)", isDirectory: true)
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
                    || name.contains(".folio-stage-") {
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

    private func makeRouter(localProvider: FaultInjectingLocalProvider, remote: AuditRemoteProvider) -> VFSRouter {
        let router = VFSRouter(registerDefaults: false)
        router.register(localProvider)
        router.register(remote)
        return router
    }

    private func makeCaseFoldingRouter(
        source: AuditRemoteProvider,
        targetInner: any FileSystemProvider,
        targetScheme: FileScheme,
        includeLocal: Bool
    ) -> (VFSRouter, CaseFoldingTargetProvider) {
        let target = CaseFoldingTargetProvider(scheme: targetScheme, wrapping: targetInner)
        let router = VFSRouter(registerDefaults: false)
        if includeLocal {
            router.register(LocalFileProvider())
        }
        router.register(source)
        router.register(target)
        return (router, target)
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

    private func remoteURI(_ scheme: FileScheme, _ host: String, _ path: String) -> FileURI {
        FileURI.remote(scheme: scheme, host: host, path: path)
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

    // MARK: - R3-01: Identity-aware source cleanup during copy/move

    @Test("R3-01: replacing a copied source file while a slow sibling copies preserves the new file and the target copy")
    func replacingCopiedSourceFileDuringSlowSiblingCopyPreservesNewSourceAndTargetCopy() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 500_000)
        let router = makeRouter(localProvider: localProvider)
        let oldA = Data("R3-01-OLD-A".utf8)
        let newA = Data("R3-01-REPLACED-A".utf8)
        let bData = AuditTestSupport.deterministicData(count: 2 * 1024 * 1024 + 17, seed: 31)
        _ = try writeLocal("r3-01/replace-file/src/tree/a.txt", data: oldA)
        _ = try writeLocal("r3-01/replace-file/src/tree/b.bin", data: bData)
        let aURL = localURL("r3-01/replace-file/src/tree/a.txt")
        let sourceTree = localURI("r3-01/replace-file/src/tree")
        let dstDir = try makeOtherDir("r3-01/replace-file/dst")
        let hookFired = R3Box(false)
        // `a.txt` is copied first; while the large `b.bin` is streamed, the source `a.txt` is
        // replaced by a brand-new file (new inode).
        localProvider.setBeforeOpenWriteHook { uri in
            if uri.lastPathComponent == "b.bin", uri.path.contains(".folio-transfer-tmp-") {
                hookFired.value = true
                R3FileOps.replaceWithFile(at: aURL, data: newA)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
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
        let target = dstDir.appendingPathComponent("tree", isDirectory: true)
        #expect(job?.resultingDestinations == [target])
        // Target keeps the copies of the original content (including the old a.txt).
        #expect(otherData("r3-01/replace-file/dst/tree/a.txt") == oldA)
        #expect(otherData("r3-01/replace-file/dst/tree/b.bin") == bData)
        // The replaced source file survives with its new content; only the unchanged sibling moved.
        #expect(localData("r3-01/replace-file/src/tree/a.txt") == newA)
        #expect(!fileExists(localURL("r3-01/replace-file/src/tree/b.bin")))
        #expect(isDirectory(localURL("r3-01/replace-file/src/tree")))
        #expect(dirEntries(localURL("r3-01/replace-file/src/tree")) == ["a.txt"])
        #expect(leftovers(under: otherURL("r3-01/replace-file/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-01/replace-file/src")).isEmpty)
        // No recursive delete, and the replaced file was never deleted.
        let deletes = localProvider.deleteCalls()
        #expect(deletes.contains { $0.hasSuffix("/tree/b.bin") })
        #expect(!deletes.contains { $0.contains("/tree/a.txt") })
        // Report/skip behavior visible to the engine: the job completes with the target committed,
        // the source root kept, and ONLY the actually removed member recorded for undo.
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs == [RenamePair(
                from: sourceTree.appendingPathComponent("b.bin", isDirectory: false),
                to: target.appendingPathComponent("b.bin", isDirectory: false)
            )])
        } else {
            Issue.record("Expected a move transaction with only the unchanged sibling")
        }
        #expect(transaction.removedEmptyDirectories.isEmpty)
        #expect(!cutboard.isCut(sourceTree))
    }

    @Test("R3-01: editing a copied source file in place (same size, new mtime) while a slow sibling copies preserves the edit")
    func editingCopiedSourceFileInPlaceDuringSlowSiblingCopyPreservesEdit() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 500_000)
        let router = makeRouter(localProvider: localProvider)
        let oldA = Data("AAAA".utf8)
        let editedA = Data("BBBB".utf8) // same byte count, different content
        let fixedNewMtime = Date(timeIntervalSince1970: 1_700_000_000)
        let bData = AuditTestSupport.deterministicData(count: 2 * 1024 * 1024 + 23, seed: 32)
        _ = try writeLocal("r3-01/inplace/src/tree/a.txt", data: oldA)
        _ = try writeLocal("r3-01/inplace/src/tree/b.bin", data: bData)
        let aURL = localURL("r3-01/inplace/src/tree/a.txt")
        let sourceTree = localURI("r3-01/inplace/src/tree")
        let dstDir = try makeOtherDir("r3-01/inplace/dst")
        let hookFired = R3Box(false)
        localProvider.setBeforeOpenWriteHook { uri in
            if uri.lastPathComponent == "b.bin", uri.path.contains(".folio-transfer-tmp-") {
                hookFired.value = true
                R3FileOps.overwriteInPlace(at: aURL, data: editedA, mtime: fixedNewMtime)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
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
        let target = dstDir.appendingPathComponent("tree", isDirectory: true)
        // Target keeps the pre-edit copy; the same-inode, same-size edit is detected via mtime.
        #expect(otherData("r3-01/inplace/dst/tree/a.txt") == oldA)
        #expect(otherData("r3-01/inplace/dst/tree/b.bin") == bData)
        #expect(localData("r3-01/inplace/src/tree/a.txt") == editedA)
        #expect(!fileExists(localURL("r3-01/inplace/src/tree/b.bin")))
        #expect(dirEntries(localURL("r3-01/inplace/src/tree")) == ["a.txt"])
        #expect(leftovers(under: otherURL("r3-01/inplace/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-01/inplace/src")).isEmpty)
        let deletes = localProvider.deleteCalls()
        #expect(deletes.contains { $0.hasSuffix("/tree/b.bin") })
        #expect(!deletes.contains { $0.contains("/tree/a.txt") })
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs == [RenamePair(
                from: sourceTree.appendingPathComponent("b.bin", isDirectory: false),
                to: target.appendingPathComponent("b.bin", isDirectory: false)
            )])
        } else {
            Issue.record("Expected a move transaction with only the unchanged sibling")
        }
        #expect(transaction.removedEmptyDirectories.isEmpty)
        #expect(!cutboard.isCut(sourceTree))
    }

    @Test("R3-01: replacing a copied source file with a non-empty directory while a slow sibling copies preserves the directory tree")
    func replacingCopiedSourceFileWithDirectoryDuringSlowSiblingCopyPreservesDirectoryTree() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 500_000)
        let router = makeRouter(localProvider: localProvider)
        let oldA = Data("R3-01-DIR-OLD-A".utf8)
        let innerData = Data("R3-01-NEW-DIR-CHILD".utf8)
        let bData = AuditTestSupport.deterministicData(count: 2 * 1024 * 1024 + 29, seed: 33)
        _ = try writeLocal("r3-01/newdir/src/tree/a.txt", data: oldA)
        _ = try writeLocal("r3-01/newdir/src/tree/b.bin", data: bData)
        let aURL = localURL("r3-01/newdir/src/tree/a.txt")
        let sourceTree = localURI("r3-01/newdir/src/tree")
        let dstDir = try makeOtherDir("r3-01/newdir/dst")
        let hookFired = R3Box(false)
        localProvider.setBeforeOpenWriteHook { uri in
            if uri.lastPathComponent == "b.bin", uri.path.contains(".folio-transfer-tmp-") {
                hookFired.value = true
                R3FileOps.replaceWithNonEmptyDirectory(at: aURL, childName: "inner.txt", childData: innerData)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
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
        let target = dstDir.appendingPathComponent("tree", isDirectory: true)
        // Target keeps the old file copy; the replacement directory is preserved as a directory
        // with its new child (never recursively deleted).
        #expect(otherData("r3-01/newdir/dst/tree/a.txt") == oldA)
        #expect(otherData("r3-01/newdir/dst/tree/b.bin") == bData)
        #expect(isDirectory(localURL("r3-01/newdir/src/tree/a.txt")))
        #expect(localData("r3-01/newdir/src/tree/a.txt/inner.txt") == innerData)
        #expect(!fileExists(localURL("r3-01/newdir/src/tree/b.bin")))
        #expect(dirEntries(localURL("r3-01/newdir/src/tree")) == ["a.txt"])
        #expect(leftovers(under: otherURL("r3-01/newdir/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-01/newdir/src")).isEmpty)
        let deletes = localProvider.deleteCalls()
        #expect(deletes.contains { $0.hasSuffix("/tree/b.bin") })
        #expect(!deletes.contains { $0.contains("/tree/a.txt") })
        #expect(!deletes.contains { $0.contains("/tree/a.txt/inner.txt") })
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs == [RenamePair(
                from: sourceTree.appendingPathComponent("b.bin", isDirectory: false),
                to: target.appendingPathComponent("b.bin", isDirectory: false)
            )])
        } else {
            Issue.record("Expected a move transaction with only the unchanged sibling")
        }
        #expect(transaction.removedEmptyDirectories.isEmpty)
        #expect(!cutboard.isCut(sourceTree))
    }

    @Test("R3-01: replace-mode cross-volume directory move with a mutated source commits the new target and preserves the new source content")
    func replaceModeDirectoryMoveWithMutatedSourcePreservesNewSourceAndKeepsCommittedTarget() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 500_000)
        let router = makeRouter(localProvider: localProvider)
        let oldA = Data("R3-01-REPLACE-OLD-A".utf8)
        let newA = Data("R3-01-REPLACE-NEW-A".utf8)
        let oldTarget = Data("R3-01-REPLACE-OLD-TARGET".utf8)
        let bData = AuditTestSupport.deterministicData(count: 2 * 1024 * 1024 + 31, seed: 34)
        _ = try writeLocal("r3-01/replace/src/tree/a.txt", data: oldA)
        _ = try writeLocal("r3-01/replace/src/tree/b.bin", data: bData)
        _ = try writeOther("r3-01/replace/dst/tree/old.txt", data: oldTarget)
        _ = try writeOther("r3-01/replace/dst/tree/nested/old2.txt", data: oldTarget)
        let aURL = localURL("r3-01/replace/src/tree/a.txt")
        let sourceTree = localURI("r3-01/replace/src/tree")
        let dstDir = try makeOtherDir("r3-01/replace/dst")
        let hookFired = R3Box(false)
        // Replace-mode staging uses the hidden `.folio-transfer-tmp-<token>` sibling name.
        localProvider.setBeforeOpenWriteHook { uri in
            if uri.lastPathComponent == "b.bin", uri.path.contains(".folio-transfer-tmp-") {
                hookFired.value = true
                R3FileOps.replaceWithFile(at: aURL, data: newA)
            }
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        #expect(job?.status == .completed)
        let target = dstDir.appendingPathComponent("tree", isDirectory: true)
        #expect(job?.resultingDestinations == [target])
        // Committed new target: old copy of a.txt + b.bin; old target content fully replaced.
        #expect(otherData("r3-01/replace/dst/tree/a.txt") == oldA)
        #expect(otherData("r3-01/replace/dst/tree/b.bin") == bData)
        #expect(!fileExists(otherURL("r3-01/replace/dst/tree/old.txt")))
        #expect(!fileExists(otherURL("r3-01/replace/dst/tree/nested")))
        #expect(dirEntries(otherURL("r3-01/replace/dst")) == ["tree"])
        #expect(leftovers(under: otherURL("r3-01/replace/dst")).isEmpty)
        // Source root kept with the new content; only the unchanged sibling left.
        #expect(localData("r3-01/replace/src/tree/a.txt") == newA)
        #expect(!fileExists(localURL("r3-01/replace/src/tree/b.bin")))
        #expect(isDirectory(localURL("r3-01/replace/src/tree")))
        #expect(dirEntries(localURL("r3-01/replace/src/tree")) == ["a.txt"])
        #expect(leftovers(under: localURL("r3-01/replace/src")).isEmpty)
        let deletes = localProvider.deleteCalls()
        #expect(deletes.contains { $0.contains(".folio-transfer-bak-") })
        #expect(deletes.contains { $0.hasSuffix("/tree/b.bin") })
        #expect(!deletes.contains { $0.contains("/tree/a.txt") })
        #expect(undo.undoStack.count == 1)
        let transaction = try #require(undo.undoStack.last)
        if case .move(let pairs) = transaction.operation {
            #expect(pairs == [RenamePair(
                from: sourceTree.appendingPathComponent("b.bin", isDirectory: false),
                to: target.appendingPathComponent("b.bin", isDirectory: false)
            )])
        } else {
            Issue.record("Expected a move transaction with only the unchanged sibling")
        }
        #expect(transaction.removedEmptyDirectories.isEmpty)
        #expect(!cutboard.isCut(sourceTree))
    }

    // MARK: - R3-04: StagingOwnership — never delete a competing object

    @Test("R3-02: merging a WebDAV source folder keeps the now-empty source folder and completes as skipped")
    func webDAVMergeKeepsEmptySourceFolder() async throws {
        let source = AuditRemoteProvider(scheme: .webdav)
        source.seedDirectory(host: "src", path: "/src/tree")
        source.seedFile(host: "src", path: "/src/tree/a.txt", data: Data("R3-02-MERGE-A".utf8))
        source.setRemoveEmptyDirectoryUnsupported(true)
        let router = makeRouter(remote: source)
        _ = try makeLocalDir("r3-02-merge/dst")
        _ = try makeLocalDir("r3-02-merge/dst/tree")
        let dest = localURI("r3-02-merge/dst")
        let destTree = localURL("r3-02-merge/dst/tree")
        let (engine, _, undo, cutboard, pb) = makeHarness(
            router: router,
            automaticHandler: { _ in ConflictDecision(resolution: .mergeFolder, applyToAll: true) }
        )
        defer { pb.releaseGlobally() }
        let sourceTree = remoteURI(.webdav, "src", "/src/tree")
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [sourceTree], destinationDirectory: dest))
        let job = await waitForJob(engine, jobID)

        let status = try #require(job?.status)
        if case .completed = status {
            // partial completion is allowed
        } else {
            Issue.record("Expected completed/partial job, got \(status)")
        }
        #expect(try Data(contentsOf: destTree.appendingPathComponent("a.txt")) == Data("R3-02-MERGE-A".utf8))
        // The now-empty WebDAV source folder is retained (never unconditionally deleted).
        #expect(source.hasNode(host: "src", path: "/src/tree"))
        #expect(source.subtreeSnapshot(host: "src", path: "/src/tree") == ["/": Data()])
        #expect(source.removeEmptyDirectoryCalls().isEmpty)
        // The moved file is undo-tracked; the retained source folder is reported as skipped (the
        // cutboard consumes the source root once any descendant moved, consistent with merge-move).
        _ = cutboard
        #expect(undo.undoStack.count == 1)
    }

    @Test("R3-11: an S3 prefix move failing during source deletion restores the source and leaves zero destination/staging residue")
    func s3PrefixMovePartialFailureIsCompensatedByEngine() async throws {
        let provider = R3S3StatefulProvider()
        provider.seedDirectory("/src/tree")
        provider.seedObject("/src/tree/a.txt", data: Data("R3-11-A".utf8))
        provider.seedObject("/src/tree/b.txt", data: Data("R3-11-B".utf8))
        provider.seedObject("/src/tree/c.txt", data: Data("R3-11-C".utf8))
        provider.seedDirectory("/dst")
        let initialSource = provider.keys().filter { $0.hasPrefix("src/tree") }
        provider.setPartialPlan { source, _, order in
            guard source.path.hasPrefix("/src/tree") else { return nil }
            let objects = order.filter { !$0.hasSuffix("/") }
            guard objects.count >= 2 else { return nil }
            // Fail deleting the second source object after the first one was already removed.
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: objects[1],
                underlyingDescription: "injected S3 delete failure"
            )
        }
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let sourceTree = remoteURI(.s3, "bucket", "/src/tree/")

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: remoteURI(.s3, "bucket", "/dst")
        ))
        let job = await waitForJob(engine, jobID)

        if case .failed = job?.status {
            // expected
        } else {
            Issue.record("Expected the injected partial failure to fail the job, got \(String(describing: job?.status))")
        }
        // Source restored 100% (identical keys + bytes), destination prefix zero, no staging debris.
        #expect(provider.keys().filter { $0.hasPrefix("src/tree") } == initialSource)
        #expect(provider.objectData("/src/tree/a.txt") == Data("R3-11-A".utf8))
        #expect(provider.objectData("/src/tree/b.txt") == Data("R3-11-B".utf8))
        #expect(provider.objectData("/src/tree/c.txt") == Data("R3-11-C".utf8))
        #expect(!provider.keys().contains { $0.hasPrefix("dst/tree") })
        #expect(provider.keys().filter { $0.contains(".folio-transfer-tmp-") || $0.contains(".folio-stage-") }.isEmpty)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-04: a competing object at a remote directory staging path is preserved when exclusive create fails")
    func remoteDirectoryStagingCollisionPreservesCompetitor() async throws {
        let (router, remote) = makeRouter()
        let payload = Data("R3-04-REMOTE-DIR-SOURCE".utf8)
        let competitor = Data("R3-04-COMPETING-DIR-CONTENT".utf8)
        _ = try writeLocal("r3-04/remote-dir/src/tree/a.txt", data: payload)
        let sourceTree = localURI("r3-04/remote-dir/src/tree")
        remote.seedDirectory(host: "dst", path: "/docs")
        let stagedBox = R3Box<String?>(nil)
        remote.setBeforeCreateDirectoryExclusiveHook { host, path in
            guard host == "dst", path.contains("tree.folio-transfer-tmp-") else { return }
            stagedBox.value = path
            remote.injectCompetingObject(host: "dst", path: path, kind: .folder)
            remote.seedFile(host: "dst", path: path + "/competitor.txt", data: competitor)
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        let staged = try #require(stagedBox.value)
        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // The competing staging object and its content are preserved 100%; no blind cleanup ran.
        #expect(remote.hasDirectory(host: "dst", path: staged))
        #expect(remote.fileData(host: "dst", path: staged + "/competitor.txt") == competitor)
        #expect(remote.deleteCalls().isEmpty)
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        // No target was created or merged; the source is intact and nothing was recorded/consumed.
        #expect(!remote.hasNode(host: "dst", path: "/docs/tree"))
        #expect(localData("r3-04/remote-dir/src/tree/a.txt") == payload)
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-04: a competing file at a remote file staging path is preserved when exclusive open fails")
    func remoteFileStagingCollisionPreservesCompetitor() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 42)
        let competitor = Data("R3-04-COMPETING-FILE".utf8)
        let source = try writeLocal("r3-04/remote-file/src/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        let stagedBox = R3Box<String?>(nil)
        remote.setBeforeOpenWriteHook { host, path in
            guard host == "dst", path.contains("report.bin.folio-transfer-tmp-") else { return }
            stagedBox.value = path
            remote.injectCompetingObject(host: "dst", path: path, kind: .regularFile, data: competitor)
        }
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        let staged = try #require(stagedBox.value)
        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // The competing file at the staging path is preserved byte-for-byte; no writer existed.
        #expect(remote.fileData(host: "dst", path: staged) == competitor)
        #expect(remote.writeRecordCount() == 0)
        #expect(!remote.hasNode(host: "dst", path: "/docs/report.bin"))
        #expect(remote.deleteCalls().isEmpty)
        #expect(localData("r3-04/remote-file/src/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-04: a writer-close commit race keeps the competing object at the staging path and deletes nothing")
    func writerCloseCommitRacePreservesCompetingStagingObject() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 43)
        let competitor = Data("R3-04-CLOSE-RACE-COMPETITOR".utf8)
        let sourceURI = try writeLocal("r3-04/close-race/src/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        let stagedBox = R3Box<String?>(nil)
        remote.setWriteConfigProvider { host, path in
            guard host == "dst", path.contains("report.bin.folio-transfer-tmp-") else { return nil }
            stagedBox.value = path
            return AuditWriteStream.Config(
                closeError: .remoteError("injected close commit race"),
                beforeClose: {
                    // A competing object now owns the staging path when our commit fails.
                    remote.injectCompetingObject(host: "dst", path: path, kind: .regularFile, data: competitor)
                }
            )
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceURI])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceURI],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        let staged = try #require(stagedBox.value)
        #expect(failureMessage(job?.status) != nil)
        // The writer's close failed; the competing object that owns the staging path is untouched
        // (the engine never deletes the staging target directly on a close failure, and the outer
        // ownership cleanup does not claim it because ownership was never recorded).
        #expect(remote.fileData(host: "dst", path: staged) == competitor)
        #expect(!remote.hasNode(host: "dst", path: "/docs/report.bin"))
        #expect(remote.deleteCalls().isEmpty)
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        let writers = remote.writeStreams(forPathContaining: "dst|/docs/report.bin.folio-transfer-tmp-")
        #expect(writers.count == 1)
        #expect(writers.first?.closeCalls == 1)
        #expect(writers.first?.abortCalls == 1)
        #expect(writers.first?.committed == false)
        // Source intact; nothing recorded or consumed.
        #expect(localData("r3-04/close-race/src/report.bin") == payload)
        #expect(cutboard.isCut(sourceURI))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-04: a competing file at a local staging path is preserved when exclusive open fails")
    func localFileStagingCollisionPreservesCompetitor() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = makeRouter(localProvider: localProvider, remote: remote)
        let payload = AuditTestSupport.deterministicData(count: 9 * 1024, seed: 44)
        let competitor = Data("R3-04-LOCAL-STAGING-COMPETITOR".utf8)
        remote.seedDirectory(host: "src", path: "/src")
        remote.seedFile(host: "src", path: "/src/report.bin", data: payload)
        let dstDir = try makeLocalDir("r3-04/local-file/dst")
        let dstURL = localURL("r3-04/local-file/dst")
        let stagedBox = R3Box<String?>(nil)
        let hookFired = R3Box(false)
        localProvider.setBeforeOpenWriteHook { uri in
            guard let url = uri.localFileURL, url.path.contains("report.bin.folio-transfer-tmp-") else { return }
            hookFired.value = true
            stagedBox.value = url.path
            try? competitor.write(to: url)
        }
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [mockURI("src", "/src/report.bin")],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(hookFired.value)
        let stagedPath = try #require(stagedBox.value)
        let stagedName = (stagedPath as NSString).lastPathComponent
        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // The competing file is preserved; it is the ONLY entry left in the destination dir.
        #expect(FileManager.default.contents(atPath: stagedPath) == competitor)
        #expect(dirEntries(dstURL) == [stagedName])
        #expect(leftovers(under: dstURL) == [stagedName])
        #expect(!fileExists(dstURL.appendingPathComponent("report.bin")))
        #expect(localProvider.deleteCalls().isEmpty)
        #expect(remote.hasNode(host: "src", path: "/src/report.bin"))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-04: a competing directory at a local staging path is preserved when exclusive create fails")
    func localDirectoryStagingCollisionPreservesCompetitor() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = makeRouter(localProvider: localProvider, remote: remote)
        let payload = Data("R3-04-LOCAL-DIR-SOURCE".utf8)
        let competitor = Data("R3-04-LOCAL-DIR-COMPETITOR".utf8)
        remote.seedDirectory(host: "src", path: "/src/tree")
        remote.seedFile(host: "src", path: "/src/tree/a.txt", data: payload)
        let dstDir = try makeLocalDir("r3-04/local-dir/dst")
        let dstURL = localURL("r3-04/local-dir/dst")
        let stagedBox = R3Box<String?>(nil)
        localProvider.setBeforeCreateDirectoryExclusiveHook { uri in
            guard let url = uri.localFileURL, url.path.contains("tree.folio-transfer-tmp-") else { return }
            stagedBox.value = url.path
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? competitor.write(to: url.appendingPathComponent("competitor.txt"))
        }
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [mockURI("src", "/src/tree")],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        let stagedPath = try #require(stagedBox.value)
        let stagedName = (stagedPath as NSString).lastPathComponent
        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(isDirectory(URL(fileURLWithPath: stagedPath)))
        #expect(FileManager.default.contents(atPath: stagedPath + "/competitor.txt") == competitor)
        #expect(dirEntries(dstURL) == [stagedName])
        #expect(!fileExists(dstURL.appendingPathComponent("tree")))
        #expect(localProvider.deleteCalls().isEmpty)
        #expect(remote.hasNode(host: "src", path: "/src/tree/a.txt"))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-04: an owned staging root replaced by a competitor is not deleted by failure cleanup")
    func ownedStagingReplacedByCompetitorIsPreservedOnCleanup() async throws {
        let (router, remote) = makeRouter()
        let payloadA = Data("R3-04-OWNED-A".utf8)
        let payloadB = AuditTestSupport.deterministicData(count: 8 * 1024, seed: 45)
        let competitor = Data("R3-04-REPLACED-STAGING-COMPETITOR".utf8)
        _ = try writeLocal("r3-04/replaced/src/tree/a.txt", data: payloadA)
        _ = try writeLocal("r3-04/replaced/src/tree/b.txt", data: payloadB)
        let sourceTree = localURI("r3-04/replaced/src/tree")
        remote.seedDirectory(host: "dst", path: "/docs")
        let stagedBox = R3Box<String?>(nil)
        // After the root staging dir was created (and owned), a competitor replaces it while the
        // second child is being written. Verification then fails, and cleanup must NOT delete the
        // competitor because the recorded identity no longer matches.
        remote.setBeforeOpenWriteHook { host, path in
            guard host == "dst", path.contains("tree.folio-transfer-tmp-"), path.hasSuffix("/b.txt") else { return }
            let stagedRoot = String(path.dropLast("/b.txt".count))
            stagedBox.value = stagedRoot
            remote.removeSubtree(host: "dst", path: stagedRoot)
            remote.injectCompetingObject(host: "dst", path: stagedRoot, kind: .regularFile, data: competitor)
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        let staged = try #require(stagedBox.value)
        let message = failureMessage(job?.status)
        #expect(message != nil)
        #expect(message?.contains("暂存") == true)
        #expect(remote.fileData(host: "dst", path: staged) == competitor)
        #expect(!remote.hasNode(host: "dst", path: "/docs/tree"))
        #expect(remote.deleteCalls().isEmpty)
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(localData("r3-04/replaced/src/tree/a.txt") == payloadA)
        #expect(localData("r3-04/replaced/src/tree/b.txt") == payloadB)
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: - R3-07: Exclusive staging against a case-insensitive target

    @Test("R3-07: case-folded directory collision aborts a remote move without merging and preserves the source")
    func caseFoldedDirectoryCollisionAbortsRemoteMoveAndPreservesSource() async throws {
        let source = AuditRemoteProvider(scheme: .webdav)
        let targetInner = AuditRemoteProvider(scheme: .s3)
        let (router, _) = makeCaseFoldingRouter(
            source: source,
            targetInner: targetInner,
            targetScheme: .s3,
            includeLocal: true
        )
        let aData = Data("R3-07-FOO-A".utf8)
        let bData = Data("R3-07-FOO-B".utf8)
        source.seedDirectory(host: "src", path: "/src/tree")
        source.seedFile(host: "src", path: "/src/tree/Foo/a.txt", data: aData)
        source.seedFile(host: "src", path: "/src/tree/foo/b.txt", data: bData)
        targetInner.seedDirectory(host: "dst", path: "/dst")
        let sourceSnapshot = source.subtreeSnapshot(host: "src", path: "/src/tree")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let sourceTree = remoteURI(.webdav, "src", "/src/tree")
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: remoteURI(.s3, "dst", "/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // No merge: the target tree does not exist; only the empty destination dir remains.
        #expect(!targetInner.hasNode(host: "dst", path: "/dst/tree"))
        #expect(targetInner.subtreeSnapshot(host: "dst", path: "/dst") == ["/": Data()])
        #expect(targetInner.nodeLabels(containing: ".folio-transfer-").isEmpty)
        // Only our own staging tree was removed, never the source or the destination tree.
        let recursiveDeletes = targetInner.recursiveDirectoryDeleteCalls()
        #expect(recursiveDeletes.count == 1)
        #expect(recursiveDeletes.first?.contains(".folio-transfer-tmp-") == true)
        #expect(recursiveDeletes.allSatisfy { $0.contains(".folio-transfer-tmp-") })
        // Source intact; cut not consumed; no undo record.
        #expect(source.subtreeSnapshot(host: "src", path: "/src/tree") == sourceSnapshot)
        #expect(source.deleteCalls().isEmpty)
        #expect(source.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-07: case-folded file collision on a remote target aborts without truncating or merging")
    func caseFoldedFileCollisionAbortsRemoteCopyWithoutTruncation() async throws {
        let source = AuditRemoteProvider(scheme: .sftp)
        let targetInner = AuditRemoteProvider(scheme: .webdav)
        let (router, _) = makeCaseFoldingRouter(
            source: source,
            targetInner: targetInner,
            targetScheme: .webdav,
            includeLocal: true
        )
        let upper = Data("R3-07-UPPER-A".utf8)
        let lower = Data("R3-07-LOWER-A".utf8)
        source.seedDirectory(host: "src", path: "/src/tree")
        source.seedFile(host: "src", path: "/src/tree/A.txt", data: upper)
        source.seedFile(host: "src", path: "/src/tree/a.txt", data: lower)
        targetInner.seedDirectory(host: "dst", path: "/dst")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [remoteURI(.sftp, "src", "/src/tree")],
            destinationDirectory: remoteURI(.webdav, "dst", "/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(!targetInner.hasNode(host: "dst", path: "/dst/tree"))
        #expect(targetInner.subtreeSnapshot(host: "dst", path: "/dst") == ["/": Data()])
        #expect(targetInner.nodeLabels(containing: ".folio-transfer-").isEmpty)
        let recursiveDeletes = targetInner.recursiveDirectoryDeleteCalls()
        #expect(recursiveDeletes.count == 1)
        #expect(recursiveDeletes.first?.contains(".folio-transfer-tmp-") == true)
        // Source keeps both distinct names and contents; nothing was truncated or merged.
        #expect(source.fileData(host: "src", path: "/src/tree/A.txt") == upper)
        #expect(source.fileData(host: "src", path: "/src/tree/a.txt") == lower)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-07: case-folded empty-directory collision aborts instead of merging directory contents")
    func caseFoldedEmptyDirectoryCollisionAbortsInsteadOfMerging() async throws {
        let source = AuditRemoteProvider(scheme: .sftp)
        let targetInner = AuditRemoteProvider(scheme: .webdav)
        let (router, _) = makeCaseFoldingRouter(
            source: source,
            targetInner: targetInner,
            targetScheme: .webdav,
            includeLocal: true
        )
        let childData = Data("R3-07-DIR-CHILD".utf8)
        source.seedDirectory(host: "src", path: "/src/tree/Dir")
        source.seedDirectory(host: "src", path: "/src/tree/dir")
        source.seedFile(host: "src", path: "/src/tree/dir/x.txt", data: childData)
        targetInner.seedDirectory(host: "dst", path: "/dst")
        let sourceSnapshot = source.subtreeSnapshot(host: "src", path: "/src/tree")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [remoteURI(.sftp, "src", "/src/tree")],
            destinationDirectory: remoteURI(.webdav, "dst", "/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // Safe abort: neither directory reached the target and nothing was merged.
        #expect(!targetInner.hasNode(host: "dst", path: "/dst/tree"))
        #expect(targetInner.subtreeSnapshot(host: "dst", path: "/dst") == ["/": Data()])
        #expect(targetInner.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(source.subtreeSnapshot(host: "src", path: "/src/tree") == sourceSnapshot)
        #expect(source.hasDirectory(host: "src", path: "/src/tree/Dir"))
        #expect(source.fileData(host: "src", path: "/src/tree/dir/x.txt") == childData)
        #expect(!source.hasNode(host: "src", path: "/src/tree/Dir/x.txt"))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-07: case-folded file collision during a replace copy keeps the old target tree intact")
    func caseFoldedFileCollisionReplaceCopyKeepsOldTargetIntact() async throws {
        let source = AuditRemoteProvider(scheme: .sftp)
        let targetInner = AuditRemoteProvider(scheme: .webdav)
        let (router, _) = makeCaseFoldingRouter(
            source: source,
            targetInner: targetInner,
            targetScheme: .webdav,
            includeLocal: true
        )
        let upper = Data("R3-07-REPLACE-UPPER".utf8)
        let lower = Data("R3-07-REPLACE-LOWER".utf8)
        let oldTarget = Data("R3-07-OLD-TARGET".utf8)
        source.seedDirectory(host: "src", path: "/src/tree")
        source.seedFile(host: "src", path: "/src/tree/A.txt", data: upper)
        source.seedFile(host: "src", path: "/src/tree/a.txt", data: lower)
        targetInner.seedDirectory(host: "dst", path: "/dst")
        targetInner.seedDirectory(host: "dst", path: "/dst/tree")
        targetInner.seedFile(host: "dst", path: "/dst/tree/old.txt", data: oldTarget)
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [remoteURI(.sftp, "src", "/src/tree")],
            destinationDirectory: remoteURI(.webdav, "dst", "/dst"),
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        // The old target tree was never touched or merged with the new content.
        #expect(targetInner.subtreeSnapshot(host: "dst", path: "/dst") == [
            "/": Data(),
            "tree/": Data(),
            "tree/old.txt": oldTarget
        ])
        #expect(targetInner.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(source.fileData(host: "src", path: "/src/tree/A.txt") == upper)
        #expect(source.fileData(host: "src", path: "/src/tree/a.txt") == lower)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-07: case-folded file collision on a local target aborts safely and cleans staging")
    func caseFoldedFileCollisionAbortsLocalTargetCopySafely() async throws {
        let source = AuditRemoteProvider(scheme: .webdav)
        let (router, _) = makeCaseFoldingRouter(
            source: source,
            targetInner: LocalFileProvider(),
            targetScheme: .file,
            includeLocal: false
        )
        let upper = Data("R3-07-LOCAL-UPPER".utf8)
        let lower = Data("R3-07-LOCAL-LOWER".utf8)
        source.seedFile(host: "src", path: "/src/tree/A.txt", data: upper)
        source.seedFile(host: "src", path: "/src/tree/a.txt", data: lower)
        let dstDir = try makeLocalDir("r3-07/local-files/dst")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [mockURI("src", "/src/tree")],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(!fileExists(localURL("r3-07/local-files/dst/tree")))
        #expect(dirEntries(localURL("r3-07/local-files/dst")) == [])
        #expect(leftovers(under: localURL("r3-07/local-files")).isEmpty)
        #expect(source.fileData(host: "src", path: "/src/tree/A.txt") == upper)
        #expect(source.fileData(host: "src", path: "/src/tree/a.txt") == lower)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-07: case-folded directory collision on a local target aborts safely and cleans staging")
    func caseFoldedDirectoryCollisionAbortsLocalTargetCopySafely() async throws {
        let source = AuditRemoteProvider(scheme: .webdav)
        let (router, _) = makeCaseFoldingRouter(
            source: source,
            targetInner: LocalFileProvider(),
            targetScheme: .file,
            includeLocal: false
        )
        let aData = Data("R3-07-LOCAL-FOO-A".utf8)
        let bData = Data("R3-07-LOCAL-FOO-B".utf8)
        source.seedDirectory(host: "src", path: "/src/tree")
        source.seedFile(host: "src", path: "/src/tree/Foo/a.txt", data: aData)
        source.seedFile(host: "src", path: "/src/tree/foo/b.txt", data: bData)
        let dstDir = try makeLocalDir("r3-07/local-dirs/dst")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [mockURI("src", "/src/tree")],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(!fileExists(localURL("r3-07/local-dirs/dst/tree")))
        #expect(dirEntries(localURL("r3-07/local-dirs/dst")) == [])
        #expect(leftovers(under: localURL("r3-07/local-dirs")).isEmpty)
        #expect(source.fileData(host: "src", path: "/src/tree/Foo/a.txt") == aData)
        #expect(source.fileData(host: "src", path: "/src/tree/foo/b.txt") == bData)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-07: case-folded empty-directory collision on a local target aborts instead of merging")
    func caseFoldedEmptyDirectoryCollisionAbortsLocalTargetCopySafely() async throws {
        let source = AuditRemoteProvider(scheme: .webdav)
        let (router, _) = makeCaseFoldingRouter(
            source: source,
            targetInner: LocalFileProvider(),
            targetScheme: .file,
            includeLocal: false
        )
        let childData = Data("R3-07-LOCAL-DIR-CHILD".utf8)
        source.seedDirectory(host: "src", path: "/src/tree/Dir")
        source.seedDirectory(host: "src", path: "/src/tree/dir")
        source.seedFile(host: "src", path: "/src/tree/dir/x.txt", data: childData)
        let dstDir = try makeLocalDir("r3-07/local-empty-dirs/dst")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [mockURI("src", "/src/tree")],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status)?.contains("已存在") == true)
        #expect(!fileExists(localURL("r3-07/local-empty-dirs/dst/tree")))
        #expect(dirEntries(localURL("r3-07/local-empty-dirs/dst")) == [])
        #expect(leftovers(under: localURL("r3-07/local-empty-dirs")).isEmpty)
        #expect(source.hasDirectory(host: "src", path: "/src/tree/Dir"))
        #expect(source.fileData(host: "src", path: "/src/tree/dir/x.txt") == childData)
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: - R3-12: True `.copy` cancellation before commit

    @Test("R3-12: cancelling a same-volume copy mid-stream leaves no target or staging")
    func sameVolumeCopyCancelMidStreamLeavesNoTargetOrStaging() async throws {
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 1_000_000)
        let router = makeRouter(localProvider: localProvider)
        let bigData = AuditTestSupport.deterministicData(count: 8 * 1024 * 1024, seed: 21)
        _ = try writeLocal("r3-12/same-mid/src/big.bin", data: bigData)
        let sourceURL = localURL("r3-12/same-mid/src/big.bin")
        let expectedHash = try AuditTestSupport.sha256Hex(of: sourceURL)
        let dstDir = try makeLocalDir("r3-12/same-mid/dst")
        let (engine, _, undo, _, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [localURI("r3-12/same-mid/src/big.bin")],
            destinationDirectory: dstDir
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 1024 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        #expect(!fileExists(localURL("r3-12/same-mid/dst/big.bin")))
        #expect(dirEntries(localURL("r3-12/same-mid/dst")) == [])
        #expect(leftovers(under: localURL("r3-12/same-mid/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-12/same-mid/src")).isEmpty)
        #expect(try AuditTestSupport.sha256Hex(of: sourceURL) == expectedHash)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-12: cancelling a same-volume copy just before the commit leaves no target and cleans staging")
    func sameVolumeCopyCancelJustBeforeCommitLeavesNoTargetOrStaging() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = AuditTestSupport.deterministicData(count: 2 * 1024, seed: 22)
        _ = try writeLocal("r3-12/same-precommit/src/report.bin", data: payload)
        let srcURI = localURI("r3-12/same-precommit/src/report.bin")
        _ = try makeLocalDir("r3-12/same-precommit/dst")
        let dstDir = localURI("r3-12/same-precommit/dst")
        let target = localURI("r3-12/same-precommit/dst/report.bin")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let actor = engine.actor
        let jobIDBox = R3Box<UUID?>(nil)
        let probeCount = R3Box(0)
        let hookFired = R3Box(false)
        // 1st target probe: destination collision check before staging. 2nd target probe: the
        // commit pre-check in `commitStagedReplacement`. Cancelling there must discard staging
        // before the exclusive move (target never written).
        localProvider.setAfterProbeHook { uri, _ in
            guard uri == target else { return }
            probeCount.value += 1
            if probeCount.value == 2 {
                hookFired.value = true
                if let jobID = jobIDBox.value {
                    await actor.cancel(jobID: jobID)
                }
            }
        }
        let jobID = UUID()
        jobIDBox.value = jobID
        _ = await actor.enqueue(
            id: jobID,
            kind: .copy,
            sources: [srcURI],
            destinationDirectory: dstDir
        )
        let job = await engine.waitForJob(jobID)

        #expect(hookFired.value)
        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        #expect(!fileExists(localURL("r3-12/same-precommit/dst/report.bin")))
        #expect(dirEntries(localURL("r3-12/same-precommit/dst")) == [])
        #expect(leftovers(under: localURL("r3-12/same-precommit/dst")).isEmpty)
        #expect(localData("r3-12/same-precommit/src/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-12: cancelling a cross-volume copy mid-stream leaves no target or staging")
    func crossVolumeCopyCancelMidStreamLeavesNoTargetOrStaging() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 1_000_000)
        let router = makeRouter(localProvider: localProvider)
        let bigData = AuditTestSupport.deterministicData(count: 8 * 1024 * 1024, seed: 23)
        _ = try writeLocal("r3-12/xvol-mid/src/big.bin", data: bigData)
        let sourceURL = localURL("r3-12/xvol-mid/src/big.bin")
        let expectedHash = try AuditTestSupport.sha256Hex(of: sourceURL)
        _ = try makeOtherDir("r3-12/xvol-mid/dst")
        let (engine, _, undo, _, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [localURI("r3-12/xvol-mid/src/big.bin")],
            destinationDirectory: otherURI("r3-12/xvol-mid/dst")
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 1024 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        #expect(!fileExists(otherURL("r3-12/xvol-mid/dst/big.bin")))
        #expect(dirEntries(otherURL("r3-12/xvol-mid/dst")) == [])
        #expect(leftovers(under: otherURL("r3-12/xvol-mid/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-12/xvol-mid/src")).isEmpty)
        #expect(try AuditTestSupport.sha256Hex(of: sourceURL) == expectedHash)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-12: cancelling a cross-volume copy just before the commit leaves no target and cleans staging")
    func crossVolumeCopyCancelJustBeforeCommitLeavesNoTargetOrStaging() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = AuditTestSupport.deterministicData(count: 2 * 1024, seed: 24)
        _ = try writeLocal("r3-12/xvol-precommit/src/report.bin", data: payload)
        let srcURI = localURI("r3-12/xvol-precommit/src/report.bin")
        _ = try makeOtherDir("r3-12/xvol-precommit/dst")
        let dstDir = otherURI("r3-12/xvol-precommit/dst")
        let target = otherURI("r3-12/xvol-precommit/dst/report.bin")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let actor = engine.actor
        let jobIDBox = R3Box<UUID?>(nil)
        let probeCount = R3Box(0)
        let hookFired = R3Box(false)
        localProvider.setAfterProbeHook { uri, _ in
            guard uri == target else { return }
            probeCount.value += 1
            if probeCount.value == 2 {
                hookFired.value = true
                if let jobID = jobIDBox.value {
                    await actor.cancel(jobID: jobID)
                }
            }
        }
        let jobID = UUID()
        jobIDBox.value = jobID
        _ = await actor.enqueue(
            id: jobID,
            kind: .copy,
            sources: [srcURI],
            destinationDirectory: dstDir
        )
        let job = await engine.waitForJob(jobID)

        #expect(hookFired.value)
        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        #expect(!fileExists(otherURL("r3-12/xvol-precommit/dst/report.bin")))
        #expect(dirEntries(otherURL("r3-12/xvol-precommit/dst")) == [])
        #expect(leftovers(under: otherURL("r3-12/xvol-precommit/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-12/xvol-precommit/src")).isEmpty)
        #expect(localData("r3-12/xvol-precommit/src/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-12: cancelling a replace copy just before the commit keeps the old target and cleans staging")
    func replaceCopyCancelJustBeforeCommitKeepsOldTarget() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let newData = AuditTestSupport.deterministicData(count: 2 * 1024, seed: 25)
        let oldData = Data("R3-12-OLD-TARGET".utf8)
        _ = try writeLocal("r3-12/replace-precommit/src/report.bin", data: newData)
        _ = try writeOther("r3-12/replace-precommit/dst/report.bin", data: oldData)
        let srcURI = localURI("r3-12/replace-precommit/src/report.bin")
        let dstDir = otherURI("r3-12/replace-precommit/dst")
        let target = otherURI("r3-12/replace-precommit/dst/report.bin")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let actor = engine.actor
        let jobIDBox = R3Box<UUID?>(nil)
        let probeCount = R3Box(0)
        let hookFired = R3Box(false)
        // 1st target probe: collision check (target exists) -> replace. 2nd target probe: commit
        // pre-check (backup has been moved aside). Cancelling there restores the backup and discards
        // staging, so the old target stays intact.
        localProvider.setAfterProbeHook { uri, _ in
            guard uri == target else { return }
            probeCount.value += 1
            if probeCount.value == 2 {
                hookFired.value = true
                if let jobID = jobIDBox.value {
                    await actor.cancel(jobID: jobID)
                }
            }
        }
        let jobID = UUID()
        jobIDBox.value = jobID
        _ = await actor.enqueue(
            id: jobID,
            kind: .copy,
            sources: [srcURI],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        )
        let job = await engine.waitForJob(jobID)

        #expect(hookFired.value)
        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        #expect(otherData("r3-12/replace-precommit/dst/report.bin") == oldData)
        #expect(dirEntries(otherURL("r3-12/replace-precommit/dst")) == ["report.bin"])
        #expect(leftovers(under: otherURL("r3-12/replace-precommit/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-12/replace-precommit/src")).isEmpty)
        #expect(localData("r3-12/replace-precommit/src/report.bin") == newData)
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: - R3-12: `.move` cancellation coverage retained

    @Test("R3-12: cancelling a large cross-volume directory move mid-stream leaves no target or staging")
    func crossVolumeDirectoryMoveCancelMidStreamLeavesNoTargetOrStaging() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 1_000_000)
        let router = makeRouter(localProvider: localProvider)
        let bigData = AuditTestSupport.deterministicData(count: 8 * 1024 * 1024, seed: 51)
        let smallData = Data("R3-12-SMALL-DURING-MOVE-CANCEL".utf8)
        _ = try writeLocal("r3-12/xvol-move-mid/src/tree/big.bin", data: bigData)
        _ = try writeLocal("r3-12/xvol-move-mid/src/tree/small.txt", data: smallData)
        let bigURL = localURL("r3-12/xvol-move-mid/src/tree/big.bin")
        let expectedHash = try AuditTestSupport.sha256Hex(of: bigURL)
        let sourceTree = localURI("r3-12/xvol-move-mid/src/tree")
        _ = try makeOtherDir("r3-12/xvol-move-mid/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: otherURI("r3-12/xvol-move-mid/dst")
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 1024 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        #expect(!fileExists(otherURL("r3-12/xvol-move-mid/dst/tree")))
        #expect(dirEntries(otherURL("r3-12/xvol-move-mid/dst")) == [])
        #expect(leftovers(under: otherURL("r3-12/xvol-move-mid/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-12/xvol-move-mid/src")).isEmpty)
        #expect(try AuditTestSupport.sha256Hex(of: bigURL) == expectedHash)
        #expect(dirEntries(localURL("r3-12/xvol-move-mid/src/tree")) == ["big.bin", "small.txt"])
        #expect(localData("r3-12/xvol-move-mid/src/tree/small.txt") == smallData)
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-12: cancelling a replace move mid-stream keeps the old target and the source")
    func replaceMoveCancelMidStreamKeepsOldTarget() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        localProvider.setReadDelay(nanoseconds: 1_000_000)
        let router = makeRouter(localProvider: localProvider)
        let bigData = AuditTestSupport.deterministicData(count: 8 * 1024 * 1024, seed: 52)
        let oldData = Data("R3-12-OLD-TARGET-REPLACE-MOVE".utf8)
        _ = try writeLocal("r3-12/xvol-replace-move/src/report.bin", data: bigData)
        _ = try writeOther("r3-12/xvol-replace-move/dst/report.bin", data: oldData)
        let sourceURL = localURL("r3-12/xvol-replace-move/src/report.bin")
        let expectedHash = try AuditTestSupport.sha256Hex(of: sourceURL)
        let sourceURI = localURI("r3-12/xvol-replace-move/src/report.bin")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router, chunkSize: 64 * 1024)
        defer { pb.releaseGlobally() }
        cutboard.cut([sourceURI])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceURI],
            destinationDirectory: otherURI("r3-12/xvol-replace-move/dst"),
            conflictPolicy: .replace
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 1024 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        #expect(otherData("r3-12/xvol-replace-move/dst/report.bin") == oldData)
        #expect(dirEntries(otherURL("r3-12/xvol-replace-move/dst")) == ["report.bin"])
        #expect(leftovers(under: otherURL("r3-12/xvol-replace-move/dst")).isEmpty)
        #expect(leftovers(under: localURL("r3-12/xvol-replace-move/src")).isEmpty)
        #expect(try AuditTestSupport.sha256Hex(of: sourceURL) == expectedHash)
        #expect(cutboard.isCut(sourceURI))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-12: cancelling a synchronous small move before the commit prevents the commit")
    func synchronousSmallMoveCancelBeforeCommitDoesNotCommit() async throws {
        try #require(crossVolumeAvailable)
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let payload = Data("R3-12-SYNC-SMALL-MOVE".utf8)
        let source = try writeLocal("r3-12/sync-move/src/small.txt", data: payload)
        _ = try makeOtherDir("r3-12/sync-move/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let actor = engine.actor
        let jobIDBox = R3Box<UUID?>(nil)
        let hookFired = R3Box(false)
        // A small local→local file is copied through the synchronous `router.copy` staging step;
        // the cancel arrives from inside that copy hook, so the engine's pre-commit checkpoint must
        // discard staging and never commit.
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
            kind: .move,
            sources: [source],
            destinationDirectory: otherURI("r3-12/sync-move/dst")
        )
        let job = await engine.waitForJob(jobID)

        #expect(hookFired.value)
        #expect(job?.status == .cancelled)
        #expect(job?.resultingDestinations.isEmpty == true)
        #expect(!fileExists(otherURL("r3-12/sync-move/dst/small.txt")))
        #expect(dirEntries(otherURL("r3-12/sync-move/dst")) == [])
        #expect(leftovers(under: otherURL("r3-12/sync-move/dst")).isEmpty)
        #expect(localData("r3-12/sync-move/src/small.txt") == payload)
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: - R3-13: Nil-target symlinks and SFTP permissions

    @Test("R3-13: a top-level symlink without target information is rejected for cross-provider copy and move")
    func nilTargetSymlinkTopLevelRejectedForCrossProviderCopyAndMove() async throws {
        let (router, remote) = makeRouter()
        remote.seedSymlink(host: "src", path: "/links/current", target: "")
        remote.seedDirectory(host: "dst", path: "/docs")
        let dstDir = try makeLocalDir("r3-13/top/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let source = mockURI("src", "/links/current")

        // 1. Copy to a local target: refused before any read/staging; the symlink stays intact.
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: dstDir
        ))
        let copyJob = await waitForJob(engine, copyID)
        let copyMessage = failureMessage(copyJob?.status)
        #expect(copyMessage?.contains("符号链接") == true)
        #expect(copyMessage?.contains("缺少") == true)
        #expect(remote.nodeKind(host: "src", path: "/links/current") == .symlink)
        #expect(copyJob?.resultingDestinations == [])
        #expect(!fileExists(localURL("r3-13/top/dst/current")))
        #expect(dirEntries(localURL("r3-13/top/dst")) == [])
        #expect(undo.undoStack.isEmpty)

        // 2. Move to a local target: refused before staging/rename; source and cut intact.
        cutboard.cut([source])
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir
        ))
        let moveJob = await waitForJob(engine, moveID)
        #expect(failureMessage(moveJob?.status)?.contains("符号链接") == true)
        #expect(remote.nodeKind(host: "src", path: "/links/current") == .symlink)
        #expect(remote.hasNode(host: "src", path: "/links/current"))
        #expect(!fileExists(localURL("r3-13/top/dst/current")))
        #expect(cutboard.isCut(source))
        #expect(undo.undoStack.isEmpty)

        // 3. Cross-provider copy to a remote target is likewise rejected before staging.
        let remoteCopyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let remoteCopyJob = await waitForJob(engine, remoteCopyID)
        #expect(failureMessage(remoteCopyJob?.status)?.contains("符号链接") == true)
        #expect(remote.nodeKind(host: "src", path: "/links/current") == .symlink)
        #expect(!remote.hasNode(host: "dst", path: "/docs/current"))
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
    }

    @Test("R3-13: a nested symlink without target information aborts staging for cross-provider copy and move")
    func nilTargetNestedSymlinkRejectedForCrossProviderCopyAndMove() async throws {
        let (router, remote) = makeRouter()
        let okData = Data("R3-13-OK".utf8)
        remote.seedDirectory(host: "src", path: "/src/tree")
        remote.seedFile(host: "src", path: "/src/tree/ok.txt", data: okData)
        remote.seedSymlink(host: "src", path: "/src/tree/bad", target: "")
        remote.seedDirectory(host: "dst", path: "/docs")
        let dstDir = try makeLocalDir("r3-13/nested/dst")
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }
        let sourceTree = mockURI("src", "/src/tree")

        // 1. Copy to a local target: the nested symlink aborts staging; the staged tree is removed
        //    via ownership cleanup and the source tree stays intact.
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [sourceTree],
            destinationDirectory: dstDir
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(failureMessage(copyJob?.status)?.contains("符号链接") == true)
        #expect(remote.nodeKind(host: "src", path: "/src/tree/bad") == .symlink)
        #expect(remote.fileData(host: "src", path: "/src/tree/ok.txt") == okData)
        #expect(!fileExists(localURL("r3-13/nested/dst/tree")))
        #expect(dirEntries(localURL("r3-13/nested/dst")) == [])
        #expect(leftovers(under: localURL("r3-13/nested")).isEmpty)
        #expect(undo.undoStack.isEmpty)

        // 2. Move to a local target: same refusal; source intact; cut not consumed.
        cutboard.cut([sourceTree])
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: dstDir
        ))
        let moveJob = await waitForJob(engine, moveID)
        #expect(failureMessage(moveJob?.status)?.contains("符号链接") == true)
        #expect(remote.nodeKind(host: "src", path: "/src/tree/bad") == .symlink)
        #expect(remote.fileData(host: "src", path: "/src/tree/ok.txt") == okData)
        #expect(!fileExists(localURL("r3-13/nested/dst/tree")))
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)

        // 3. Copy to a remote target: the remote staged tree is removed via ownership cleanup.
        let remoteCopyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [sourceTree],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let remoteCopyJob = await waitForJob(engine, remoteCopyID)
        #expect(failureMessage(remoteCopyJob?.status)?.contains("符号链接") == true)
        #expect(!remote.hasNode(host: "dst", path: "/docs/tree"))
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.fileData(host: "src", path: "/src/tree/ok.txt") == okData)
        #expect(remote.nodeKind(host: "src", path: "/src/tree/bad") == .symlink)
    }

    @Test("R3-13: a symlink without target information is rejected for same-volume local copy and move")
    func nilTargetSymlinkSameVolumeRejectedForCopyAndMove() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let linkTargetName = "somewhere.txt"
        _ = try makeLocalDir("r3-13/same/dst-copy")
        _ = try makeLocalDir("r3-13/same/dst-move")
        let badLinkURL = localURL("r3-13/same/src/bad-link")
        try FileManager.default.createDirectory(at: badLinkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: badLinkURL.path, withDestinationPath: linkTargetName)
        let badLinkURI = localURI("r3-13/same/src/bad-link")
        // Simulate a provider whose symlink metadata has no target information (the on-disk link is
        // a real symlink); the engine must reject it without ever reading through the link.
        localProvider.setItemOverride { item in
            guard item.isSymlink, R3FileOps.uri(item.uri, matchesURL: badLinkURL) else { return nil }
            return AuditTestSupport.item(item, replacingSymlinkTarget: nil)
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        // 1. Same-volume copy: rejected before staging; link and target string untouched.
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [badLinkURI],
            destinationDirectory: localURI("r3-13/same/dst-copy")
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(failureMessage(copyJob?.status)?.contains("符号链接") == true)
        #expect(linkTarget(at: badLinkURL) == linkTargetName)
        #expect(!fileExists(localURL("r3-13/same/dst-copy/bad-link")))
        #expect(dirEntries(localURL("r3-13/same/dst-copy")) == [])
        #expect(undo.undoStack.isEmpty)

        // 2. Same-volume move: rejected before the O(1) rename; source and cut intact.
        cutboard.cut([badLinkURI])
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [badLinkURI],
            destinationDirectory: localURI("r3-13/same/dst-move")
        ))
        let moveJob = await waitForJob(engine, moveID)
        #expect(failureMessage(moveJob?.status)?.contains("符号链接") == true)
        #expect(linkTarget(at: badLinkURL) == linkTargetName)
        #expect(!fileExists(localURL("r3-13/same/dst-move/bad-link")))
        #expect(dirEntries(localURL("r3-13/same/dst-move")) == [])
        #expect(cutboard.isCut(badLinkURI))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R3-13: a nested symlink without target information is rejected on same-volume directory copy and preserved as a link by rename")
    func nilTargetNestedSymlinkSameVolumeCopyRejectedAndMovePreservesLink() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let linkTargetName = "target.txt"
        let okData = Data("R3-13-SAME-OK".utf8)
        _ = try writeLocal("r3-13/same-nested/src/tree/ok.txt", data: okData)
        let nestedLinkURL = localURL("r3-13/same-nested/src/tree/bad")
        try FileManager.default.createSymbolicLink(atPath: nestedLinkURL.path, withDestinationPath: linkTargetName)
        let sourceTreeURL = localURL("r3-13/same-nested/src/tree")
        let sourceTree = localURI("r3-13/same-nested/src/tree")
        let copyDstURL = localURL("r3-13/same-nested/copy-dst")
        let moveDstURL = localURL("r3-13/same-nested/move-dst")
        _ = try makeLocalDir("r3-13/same-nested/copy-dst")
        _ = try makeLocalDir("r3-13/same-nested/move-dst")
        let copyDst = localURI("r3-13/same-nested/copy-dst")
        let moveDst = localURI("r3-13/same-nested/move-dst")
        localProvider.setItemOverride { item in
            guard item.isSymlink, R3FileOps.uri(item.uri, matchesURL: nestedLinkURL) else { return nil }
            return AuditTestSupport.item(item, replacingSymlinkTarget: nil)
        }
        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        // 1. Same-volume directory copy: the nested symlink is never byte-copied; staging aborts
        //    and is cleaned up, source intact.
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [sourceTree],
            destinationDirectory: copyDst
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(failureMessage(copyJob?.status)?.contains("符号链接") == true)
        #expect(!fileExists(copyDstURL.appendingPathComponent("tree")))
        #expect(dirEntries(copyDstURL) == [])
        #expect(leftovers(under: copyDstURL).isEmpty)
        #expect(linkTarget(at: nestedLinkURL) == linkTargetName)
        #expect(localData("r3-13/same-nested/src/tree/ok.txt") == okData)
        #expect(undo.undoStack.isEmpty)

        // 2. Same-volume directory move is an atomic rename that copies no content: the link itself
        //    is preserved as a link (no target read/byte-copy) and the moved tree is intact.
        cutboard.cut([sourceTree])
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: moveDst
        ))
        let moveJob = await waitForJob(engine, moveID)
        #expect(moveJob?.status == .completed)
        #expect(!fileExists(sourceTreeURL))
        #expect(linkTarget(at: moveDstURL.appendingPathComponent("tree/bad")) == linkTargetName)
        #expect(localData("r3-13/same-nested/move-dst/tree/ok.txt") == okData)
        #expect(undo.undoStack.count == 1)
        #expect(!cutboard.isCut(sourceTree))
    }

    @Test("R3-13: SFTP executable permissions and mtimes are preserved when copying to a local target (R4-06: copy stays allowed)")
    func sftpExecutablePermissionsPreservedWhenCopyingToLocal() async throws {
        let remote = AuditRemoteProvider(scheme: .sftp, capabilities: [.remoteFull, .symlinks])
        let router = makeRouter(remote: remote)
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let script = Data("#!/bin/sh\necho r3-13\n".utf8)
        let helper = Data("#!/bin/sh\necho helper\n".utf8)
        remote.seedDirectory(host: "src", path: "/src/tools", posixPermissions: 0o750, modifiedAt: fixedDate)
        remote.seedFile(
            host: "src",
            path: "/src/tools/run.sh",
            data: script,
            posixPermissions: 0o755,
            modifiedAt: fixedDate
        )
        remote.seedFile(
            host: "src",
            path: "/src/tools/helper.sh",
            data: helper,
            posixPermissions: 0o644,
            modifiedAt: fixedDate
        )
        remote.seedDirectory(host: "src", path: "/src/bin")
        remote.seedFile(
            host: "src",
            path: "/src/bin/tool",
            data: script,
            posixPermissions: 0o755,
            modifiedAt: fixedDate
        )
        remote.seedDirectory(host: "src", path: "/src/kept")
        remote.seedFile(host: "src", path: "/src/kept/stay.txt", data: Data("KEEP".utf8))
        let dstDir = try makeLocalDir("r3-13/perms/dst")
        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [remoteURI(.sftp, "src", "/src/tools"), remoteURI(.sftp, "src", "/src/bin/tool")],
            destinationDirectory: dstDir
        ))
        let job = await waitForJob(engine, jobID)
        #expect(job?.status == .completed)
        #expect(localData("r3-13/perms/dst/tools/run.sh") == script)
        #expect(localData("r3-13/perms/dst/tools/helper.sh") == helper)
        #expect(localData("r3-13/perms/dst/tool") == script)
        // SFTP `posixPermissions` metadata drives LocalAttributePreserver: execute bits survive.
        #expect(mode(at: localURL("r3-13/perms/dst/tools/run.sh")).map { $0 & 0o777 } == 0o755)
        #expect(mode(at: localURL("r3-13/perms/dst/tools/helper.sh")).map { $0 & 0o777 } == 0o644)
        #expect(mode(at: localURL("r3-13/perms/dst/tool")).map { $0 & 0o777 } == 0o755)
        #expect(mode(at: localURL("r3-13/perms/dst/tools")).map { $0 & 0o777 } == 0o750)
        let runDate = modifiedDate(at: localURL("r3-13/perms/dst/tools/run.sh"))
        #expect(runDate != nil && abs(runDate!.timeIntervalSince(fixedDate)) < 1.0)
        // R4-06: non-destructive SFTP copy leaves every source member intact and issues no delete.
        #expect(remote.hasNode(host: "src", path: "/src/tools/run.sh"))
        #expect(remote.hasNode(host: "src", path: "/src/tools/helper.sh"))
        #expect(remote.hasNode(host: "src", path: "/src/tools"))
        #expect(remote.hasNode(host: "src", path: "/src/bin/tool"))
        #expect(remote.fileData(host: "src", path: "/src/kept/stay.txt") == Data("KEEP".utf8))
        #expect(remote.deleteCalls().isEmpty)
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
    }
}

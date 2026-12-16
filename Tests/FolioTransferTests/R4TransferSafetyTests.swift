import AppKit
import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - R4 transfer safety (R4-01/03/04/05/06)

private final class R4ValueBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    var get: Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}

/// Wrapper around `AuditRemoteProvider` that can make the conditional DELETE execute server-side
/// and then fail with a lost response, and can fail subsequent read-only probes (R4-01).
final class R4DeleteOutcomeProvider: FileSystemProvider, @unchecked Sendable {
    let inner: AuditRemoteProvider
    var scheme: FileScheme { inner.scheme }
    var capabilities: ProviderCapabilities { inner.capabilities }

    private let lock = NSLock()
    private var deleteHook: (@Sendable (FileURI) async throws -> Void)?
    private var probeErrorProvider: (@Sendable () -> VFSError?)?

    init(inner: AuditRemoteProvider) {
        self.inner = inner
    }

    func setDeleteHook(_ hook: (@Sendable (FileURI) async throws -> Void)?) {
        lock.withLock { deleteHook = hook }
    }

    func setProbeErrorProvider(_ provider: (@Sendable () -> VFSError?)?) {
        lock.withLock { probeErrorProvider = provider }
    }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        inner.listDirectory(at: uri, options: options)
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        try await inner.metadata(for: uri)
    }

    func probeItem(at uri: FileURI) async throws -> FileItem? {
        if let error = lock.withLock({ probeErrorProvider?() }) {
            throw error
        }
        return try await inner.probeItem(at: uri)
    }

    func exists(at uri: FileURI) async -> Bool { (try? await probeItem(at: uri)) != nil }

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
        try await inner.openWriteStream(at: uri, expectedSize: expectedSize, exclusive: exclusive)
    }

    func createDirectory(at uri: FileURI) async throws {
        try await inner.createDirectory(at: uri)
    }

    func createDirectoryExclusive(at uri: FileURI) async throws {
        try await inner.createDirectoryExclusive(at: uri)
    }

    func createFile(at uri: FileURI, contents: Data) async throws {
        try await inner.createFile(at: uri, contents: contents)
    }

    func createFileExclusive(at uri: FileURI, contents: Data) async throws {
        try await inner.createFileExclusive(at: uri, contents: contents)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        try await inner.move(from: source, to: destination)
    }

    func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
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
        if let hook = lock.withLock({ deleteHook }) {
            try await hook(uri)
            return
        }
        try await inner.deletePermanentlyIfMatches(at: uri, expectedIdentity: expectedIdentity)
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        try await inner.removeEmptyDirectory(at: uri)
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        try await inner.materializeToLocalTemp(uri: uri)
    }
}

@Suite("R4 Transfer Safety")
@MainActor
final class R4TransferSafetyTests {
    private let tempDir: URL
    private let snapshotBase: URL

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioR4TransferSafety-\(UUID().uuidString)", isDirectory: true)
        self.tempDir = root
        self.snapshotBase = root.appendingPathComponent("snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private func localURL(_ relative: String) -> URL {
        tempDir.appendingPathComponent(relative)
    }

    private func makeManager(router: VFSRouter) -> UndoTransactionManager {
        UndoTransactionManager(
            router: router,
            snapshotStore: UndoSnapshotStore(baseDirectory: snapshotBase)
        )
    }

    private func snapshotFiles() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: snapshotBase.path) else { return [] }
        return names.sorted()
    }

    private func makeEngine(
        router: VFSRouter,
        chunkSize: Int = 64 * 1024
    ) -> (TransferQueueEngine, ConflictResolver, UndoTransactionManager, CutboardState, NSPasteboard) {
        let pb = NSPasteboard.withUniqueName()
        let resolver = ConflictResolver()
        let undo = makeManager(router: router)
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

    private func remoteURI(_ host: String, _ path: String) -> FileURI {
        FileURI.remote(scheme: .webdav, host: host, path: path)
    }

    // MARK: R4-01: remote undo conditional-delete outcome handling

    @Test("R4-01: remote create-file undo where the server deleted the source then timed out keeps the snapshot and completes")
    func undoRemoteDeleteExecutedThenTimedOutKeepsSnapshot() async throws {
        let inner = AuditRemoteProvider(scheme: .webdav)
        let provider = R4DeleteOutcomeProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)
        let uri = remoteURI("mock", "/docs/note.md")
        try await manager.performCreateFile(at: uri, contents: Data("REMOTE-ORIGINAL".utf8))
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == Data("REMOTE-ORIGINAL".utf8))

        // Server executes DELETE, then the response is lost to a transport timeout.
        provider.setDeleteHook { target in
            try await inner.deletePermanently(itemAt: target)
            throw URLError(.timedOut)
        }

        let transaction = try await manager.undo()
        // Source is confirmed absent by the read-only probe: the snapshot is kept as the redo
        // snapshot and the undo completes (data always keeps at least one complete copy).
        #expect(inner.hasNode(host: "mock", path: "/docs/note.md") == false)
        #expect(snapshotFiles().count == 1)
        if case .createFileSnapshotTracked(_, let snapshotPath, _) = transaction?.operation {
            #expect(try Data(contentsOf: UndoSnapshotStore(baseDirectory: snapshotBase).resolveURL(for: snapshotPath)) == Data("REMOTE-ORIGINAL".utf8))
        } else {
            Issue.record("Expected a snapshot-tracked undo transaction, got \(String(describing: transaction?.operation))")
        }
        #expect(manager.undoStack.isEmpty)
        #expect(manager.redoStack.count == 1)

        // Redo restores the exact snapshotted bytes and discards the snapshot only after success.
        _ = try await manager.redo()
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == Data("REMOTE-ORIGINAL".utf8))
        #expect(snapshotFiles().isEmpty)
    }

    @Test("R5-01: remote undo timeout with the source still visible keeps the snapshot; a delayed server delete never loses the last copy")
    func undoRemoteDeleteTimedOutSourceVisibleKeepsSnapshot() async throws {
        let inner = AuditRemoteProvider(scheme: .webdav)
        let provider = R4DeleteOutcomeProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)
        let uri = remoteURI("mock", "/docs/note.md")
        try await manager.performCreateFile(at: uri, contents: Data("REMOTE-DELAYED".utf8))

        // The DELETE request times out before reaching the handler and the first probe still sees
        // the source. The server may yet execute a queued delete, so the snapshot MUST be kept.
        provider.setDeleteHook { _ in throw URLError(.timedOut) }

        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoUnknownDeleteOutcomeError while DELETE outcome is unknown")
        } catch let error as UndoUnknownDeleteOutcomeError {
            #expect(error.uri == uri)
            #expect(error.localizedDescription.contains("已保留本地撤销快照以防延迟删除生效"))
            #expect(FileManager.default.fileExists(atPath: error.snapshotURLPath))
            #expect(try Data(contentsOf: URL(fileURLWithPath: error.snapshotURLPath)) == Data("REMOTE-DELAYED".utf8))
        } catch {
            Issue.record("Expected UndoUnknownDeleteOutcomeError, got \(error)")
        }
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == Data("REMOTE-DELAYED".utf8))
        let retained = snapshotFiles()
        #expect(retained.count == 1, "the local snapshot must not be discarded while DELETE is uncertain")
        #expect(try Data(contentsOf: snapshotBase.appendingPathComponent(try #require(retained.first))) == Data("REMOTE-DELAYED".utf8))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)

        // Simulate the queued server-side DELETE completing after the undo attempt. The source is
        // now gone, but the kept local snapshot still holds the complete original bytes.
        try await inner.deletePermanently(itemAt: uri)
        #expect(inner.hasNode(host: "mock", path: "/docs/note.md") == false)
        #expect(try Data(contentsOf: snapshotBase.appendingPathComponent(try #require(retained.first))) == Data("REMOTE-DELAYED".utf8))
    }

    @Test("R4-01: remote undo timeout plus failed probe never discards the snapshot and reports its location")
    func undoRemoteDeleteUnknownWithFailedProbeKeepsSnapshot() async throws {
        let inner = AuditRemoteProvider(scheme: .webdav)
        let provider = R4DeleteOutcomeProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)
        let uri = remoteURI("mock", "/docs/note.md")
        try await manager.performCreateFile(at: uri, contents: Data("REMOTE-UNKNOWN".utf8))

        let deleteStarted = R4ValueBox(false)
        provider.setDeleteHook { _ in
            deleteStarted.set(true)
            throw URLError(.timedOut)
        }
        provider.setProbeErrorProvider {
            deleteStarted.get ? VFSError.remoteError("网络请求失败：probe timeout") : nil
        }

        do {
            _ = try await manager.undo()
            Issue.record("Expected an unknown-delete-outcome error")
        } catch let error as UndoUnknownDeleteOutcomeError {
            #expect(error.uri == uri)
            #expect(error.snapshotPath.contains("note"))
            #expect(error.localizedDescription.contains("已保留撤销快照"))
            #expect(FileManager.default.fileExists(atPath: error.snapshotURLPath))
            #expect(try Data(contentsOf: URL(fileURLWithPath: error.snapshotURLPath)) == Data("REMOTE-UNKNOWN".utf8))
        } catch {
            Issue.record("Expected UndoUnknownDeleteOutcomeError, got \(error)")
        }
        // Source untouched by the failed delete, snapshot retained, transaction restored for retry.
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == Data("REMOTE-UNKNOWN".utf8))
        #expect(snapshotFiles().count == 1)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R4-01: a definite 403 rejection discards the snapshot and leaves the source intact")
    func undoRemoteDeleteDefiniteRejectionDiscardsSnapshot() async throws {
        let inner = AuditRemoteProvider(scheme: .webdav)
        let provider = R4DeleteOutcomeProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)
        let uri = remoteURI("mock", "/docs/note.md")
        try await manager.performCreateFile(at: uri, contents: Data("REMOTE-403".utf8))

        provider.setDeleteHook { _ in
            throw VFSError.authenticationRequired("HTTP 403 认证失败或无权限")
        }
        do {
            _ = try await manager.undo()
            Issue.record("Expected undo to fail on definite 403 rejection")
        } catch {
            // Expected: the server definitely did not delete; snapshot is redundant.
        }
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == Data("REMOTE-403".utf8))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    // MARK: R4-05: undo never records a racing directory creation

    @Test("R4-05: a racing existing directory makes performCreateDirectory fail with destinationAlreadyExists and records no undo")
    func undoCreateDirectoryRaceRecordsNoTransaction() async throws {
        let inner = AuditRemoteProvider(scheme: .webdav)
        let provider = R4DeleteOutcomeProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)
        let dirURI = remoteURI("mock", "/docs/newdir")

        try await manager.performCreateDirectory(at: dirURI)
        #expect(inner.hasNode(host: "mock", path: "/docs/newdir"))
        #expect(manager.undoStack.count == 1)

        // A second exclusive creation against the same existing directory must not adopt it or
        // append a second (foreign) undo record.
        do {
            try await manager.performCreateDirectory(at: dirURI)
            Issue.record("Expected destinationAlreadyExists for an existing directory")
        } catch let error as TransferError {
            if case .destinationAlreadyExists = error {
                // expected
            } else {
                Issue.record("Unexpected TransferError: \(error)")
            }
        }
        #expect(manager.undoStack.count == 1, "a conflict must not record another undo transaction")
        #expect(inner.hasNode(host: "mock", path: "/docs/newdir"))
    }

    // MARK: R4-01: AtomicBatchMover uncertain source compensation

    @Test("R4-01: AtomicBatchMover restores a source actually deleted then timed out from its destination copy")
    func atomicBatchUncertainDeleteRestoredFromDestination() async throws {
        let provider = R3S3StatefulProvider()
        provider.seedDirectory("/src/")
        provider.seedObject("/src/a.txt", data: Data("A".utf8))
        provider.seedObject("/src/b.txt", data: Data("B".utf8))
        provider.seedObject("/src/c.txt", data: Data("C".utf8))
        provider.setPartialPlan { source, _, order in
            let objects = order.filter { !$0.hasSuffix("/") }
            guard source.path.hasPrefix("/src"), objects.count >= 3 else { return nil }
            // Server deletes the 2nd source object, then the response is lost (uncertain).
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: objects[1],
                underlyingDescription: "网络请求失败：timeout",
                deleteFailingKeyBeforeThrowing: true,
                uncertain: true
            )
        }
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let source = FileURI.remote(scheme: .s3, host: "bucket", path: "/src/")
        let destination = FileURI.remote(scheme: .s3, host: "bucket", path: "/dst/")

        do {
            try await AtomicBatchMover.execute(pairs: [RenamePair(from: source, to: destination)], router: router)
            Issue.record("Expected the uncertain S3 partial move to fail")
        } catch {
            // Expected: compensation ran and the original partial error surfaced.
        }

        // Every source object is restored exactly once; destination/staging prefixes are empty.
        #expect(provider.keys() == ["/src/", "/src/a.txt", "/src/b.txt", "/src/c.txt"])
        #expect(provider.objectData("/src/a.txt") == Data("A".utf8))
        #expect(provider.objectData("/src/b.txt") == Data("B".utf8))
        #expect(provider.objectData("/src/c.txt") == Data("C".utf8))
        #expect(!provider.hasPrefix("/dst/"))
        #expect(provider.stageLeftovers().isEmpty)
    }

    // MARK: R4-04: staging directory replacement (remote + local) preserves competitor trees

    @Test("R4-04: a remote staging directory replaced by another directory is never recursively deleted")
    func remoteStagingDirectoryReplacementPreserved() async throws {
        let local = FaultInjectingLocalProvider()
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(local)
        router.register(remote)
        let payloadA = Data("R4-04-REMOTE-A".utf8)
        let payloadB = Data("R4-04-REMOTE-B".utf8)
        let competitor = Data("KEEP-COMPETITOR-DIR".utf8)
        try FileManager.default.createDirectory(
            at: localURL("r4-04/remote/src/tree"),
            withIntermediateDirectories: true
        )
        try payloadA.write(to: localURL("r4-04/remote/src/tree/a.txt"))
        try payloadB.write(to: localURL("r4-04/remote/src/tree/b.txt"))
        remote.seedDirectory(host: "dst", path: "/docs")
        let stagedBox = R4ValueBox<String?>(nil)
        remote.setBeforeOpenWriteHook { host, path in
            guard host == "dst", path.contains("tree.folio-transfer-tmp-"), path.hasSuffix("/b.txt") else { return }
            let stagedRoot = String(path.dropLast("/b.txt".count))
            stagedBox.set(stagedRoot)
            // Replace the owned staging directory (including its ownership marker) with a
            // competing directory that contains user data.
            remote.removeSubtree(host: "dst", path: stagedRoot)
            remote.injectCompetingObject(host: "dst", path: stagedRoot, kind: .folder)
            remote.injectCompetingObject(host: "dst", path: "\(stagedRoot)/keep.txt", kind: .regularFile, data: competitor)
        }
        let (engine, _, undo, cutboard, pb) = makeEngine(router: router)
        defer { pb.releaseGlobally() }
        let sourceTree = FileURI.fileURL(localURL("r4-04/remote/src/tree"))
        cutboard.cut([sourceTree])

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceTree],
            destinationDirectory: remoteURI("dst", "/docs")
        ))
        let job = await engine.waitForJob(jobID)

        #expect(job?.status != .completed)
        let staged = try #require(stagedBox.get)
        #expect(remote.fileData(host: "dst", path: "\(staged)/keep.txt") == competitor)
        #expect(remote.hasNode(host: "dst", path: staged))
        #expect(!remote.hasNode(host: "dst", path: "/docs/tree"))
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty, "an unverified replaced staging directory must not be recursively deleted")
        #expect(try Data(contentsOf: localURL("r4-04/remote/src/tree/a.txt")) == payloadA)
        #expect(try Data(contentsOf: localURL("r4-04/remote/src/tree/b.txt")) == payloadB)
        #expect(cutboard.isCut(sourceTree))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R4-04: a local staging directory replaced by another directory is never recursively deleted")
    func localStagingDirectoryReplacementPreserved() async throws {
        let local = FaultInjectingLocalProvider()
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(local)
        router.register(remote)
        let payloadA = Data("R4-04-LOCAL-A".utf8)
        let payloadB = Data("R4-04-LOCAL-B".utf8)
        let competitor = Data("KEEP-LOCAL-COMPETITOR".utf8)
        remote.seedDirectory(host: "src", path: "/src/tree")
        remote.seedFile(host: "src", path: "/src/tree/a.txt", data: payloadA)
        remote.seedFile(host: "src", path: "/src/tree/b.txt", data: payloadB)
        let dstDir = localURL("r4-04/local/dst")
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)
        let stagedBox = R4ValueBox<String?>(nil)
        local.setBeforeOpenWriteHook { uri in
            guard let url = uri.localFileURL, url.path.contains("tree.folio-transfer-tmp-"), url.lastPathComponent == "b.txt" else { return }
            let stagedRoot = url.deletingLastPathComponent()
            stagedBox.set(stagedRoot.path)
            // Replace the task-owned staging root with a competing directory tree.
            try? FileManager.default.removeItem(at: stagedRoot)
            try? FileManager.default.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
            try? competitor.write(to: stagedRoot.appendingPathComponent("keep.txt"))
        }
        let (engine, _, undo, _, pb) = makeEngine(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [remoteURI("src", "/src/tree")],
            destinationDirectory: FileURI.fileURL(dstDir)
        ))
        let job = await engine.waitForJob(jobID)

        #expect(job?.status != .completed)
        let staged = try #require(stagedBox.get)
        let keepURL = URL(fileURLWithPath: staged).appendingPathComponent("keep.txt")
        #expect(try Data(contentsOf: keepURL) == competitor)
        #expect(!FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("tree").path))
        #expect(remote.hasNode(host: "src", path: "/src/tree/a.txt"))
        #expect(remote.hasNode(host: "src", path: "/src/tree/b.txt"))
        #expect(local.deleteCalls().isEmpty)
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: R4-06: engine SFTP move rejection and SFTP copy permission preservation

    private func makeSFTPProvider(
        script: Data
    ) throws -> (provider: RemoteFileProvider, bookmark: RemoteBookmark, commands: R4ValueBox<[[String]]>, root: URL) {
        let root = tempDir.appendingPathComponent("sftp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = RemoteBookmarkStore(storageURL: root.appendingPathComponent("bookmarks.json"))
        let bookmark = RemoteBookmark(name: "SFTP", protocolType: .sftp, host: "sftp.mock", username: "alice", basePath: "/")
        try store.upsert(bookmark)
        let commands = R4ValueBox<[[String]]>([])
        let executor: RemoteFileProvider.SFTPBatchExecutor = { _, batch in
            commands.set(commands.get + [batch])
            for command in batch {
                if command.hasPrefix("ls ") {
                    return "-rwxr-xr-x    1 alice staff       18 Jan  2 12:34 script.sh\n"
                }
                if command.hasPrefix("get ") {
                    // `get "<remote>" "<local>"`: write the simulated remote bytes to the local temp.
                    let parts = command.components(separatedBy: "\"")
                    if parts.count >= 4 {
                        try script.write(to: URL(fileURLWithPath: parts[3]))
                    }
                    return ""
                }
                if command.hasPrefix("ls -la ") {
                    return ""
                }
            }
            return ""
        }
        let provider = RemoteFileProvider(
            scheme: .sftp,
            bookmarkStore: store,
            sftpBatchExecutor: executor
        )
        return (provider, bookmark, commands, root)
    }

    @Test("R4-06: engine rejects SFTP→local and SFTP→SFTP destructive moves before any SFTP command or undo record")
    func engineRejectsSFTPDestructiveMoves() async throws {
        let script = Data("#!/bin/sh\necho ok\n".utf8)
        let (provider, bookmark, commands, _) = try makeSFTPProvider(script: script)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let localDest = localURL("r4-06/move-dst")
        try FileManager.default.createDirectory(at: localDest, withIntermediateDirectories: true)
        let source = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/docs/script.sh")
        let remoteDest = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/dst")

        for destination in [FileURI.fileURL(localDest), remoteDest] {
            let (engine, _, undo, _, pb) = makeEngine(router: router)
            defer { pb.releaseGlobally() }
            let jobID = try #require(await engine.enqueueAsync(
                kind: .move,
                sources: [source],
                destinationDirectory: destination
            ))
            let job = await engine.waitForJob(jobID)
            guard case .failed(let message)? = job?.status else {
                Issue.record("Expected SFTP destructive move to fail, got \(String(describing: job?.status))")
                continue
            }
            #expect(message.contains("SFTP 协议不支持原子独占提交"))
            #expect(undo.undoStack.isEmpty)
            #expect(commands.get.isEmpty, "rejection must happen before any SFTP command (no delete/rename)")
            #expect(!FileManager.default.fileExists(atPath: localDest.appendingPathComponent("script.sh").path))
        }
    }

    @Test("R4-06: SFTP→local copy still works and preserves executable permissions without deleting the source")
    func engineSFTPCopyPreservesPermissionsWithoutDeletingSource() async throws {
        let script = Data("#!/bin/sh\necho ok\n".utf8)
        let (provider, bookmark, commands, _) = try makeSFTPProvider(script: script)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let localDest = localURL("r4-06/copy-dst")
        try FileManager.default.createDirectory(at: localDest, withIntermediateDirectories: true)
        let source = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/docs/script.sh")
        let (engine, _, undo, _, pb) = makeEngine(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: FileURI.fileURL(localDest)
        ))
        let job = await engine.waitForJob(jobID)
        guard case .completed? = job?.status else {
            Issue.record("Expected SFTP→local copy to complete, got \(String(describing: job?.status))")
            return
        }
        let targetURL = localDest.appendingPathComponent("script.sh")
        #expect(try Data(contentsOf: targetURL) == script)
        var st = stat()
        #expect(Darwin.lstat(targetURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o755)
        // Non-destructive: no rm/rename/put commands; source is only read/list.
        let flat = commands.get.flatMap { $0 }
        #expect(flat.allSatisfy { command in
            !command.hasPrefix("rm ") && !command.hasPrefix("rename ") && !command.hasPrefix("put ")
        })
        #expect(flat.contains { $0.hasPrefix("get ") })
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: R4-06: undo layer refuses and never records SFTP destructive moves

    @Test("R4-06: undo layer rejects SFTP destructive moves and record() refuses un-executable move entries")
    func undoLayerRejectsSFTPMoves() async throws {
        let root = tempDir.appendingPathComponent("r4-06-undo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let manager = UndoTransactionManager(
            router: router,
            snapshotStore: UndoSnapshotStore(baseDirectory: root.appendingPathComponent("snapshots"))
        )
        let source = FileURI.remote(scheme: .sftp, host: "host", path: "/docs/a.txt")
        let destination = FileURI.fileURL(root.appendingPathComponent("a.txt"))

        do {
            try await manager.performMove(pairs: [RenamePair(from: source, to: destination)])
            Issue.record("Expected undo-layer SFTP move to be rejected")
        } catch let error as VFSError {
            if case .unsupportedOperation(let message) = error {
                #expect(message.contains("SFTP 协议不支持原子独占提交"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(manager.undoStack.isEmpty)
        manager.record(.move(pairs: [RenamePair(from: source, to: destination)], removedEmptyDirectories: []))
        #expect(manager.undoStack.isEmpty, "record() must refuse an un-executable SFTP move transaction")
    }

    // MARK: R5-05: ownership marker failure aborts immediately; marker read errors/invalid bytes are never success

    @Test("R5-05: ownership marker write failure aborts immediately with zero member files uploaded/copied")
    func ownershipMarkerWriteFailureAbortsBeforeMembers() async throws {
        let local = FaultInjectingLocalProvider()
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(local)
        router.register(remote)
        let srcDir = localURL("r5-05/write-fail/src/tree")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("MEMBER-A".utf8).write(to: srcDir.appendingPathComponent("a.txt"))
        try Data("MEMBER-B".utf8).write(to: srcDir.appendingPathComponent("b.txt"))
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.setWriteConfigProvider { _, path in
            guard path.contains(".folio-stage-owner-") else { return nil }
            return AuditWriteStream.Config(
                writeFailureAtChunk: 1,
                error: .remoteError("injected ownership marker write failure")
            )
        }
        let (engine, _, undo, _, pb) = makeEngine(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [FileURI.fileURL(srcDir)],
            destinationDirectory: remoteURI("dst", "/docs")
        ))
        let job = await engine.waitForJob(jobID)

        guard case .failed? = job?.status else {
            Issue.record("Expected marker write failure to fail the job, got \(String(describing: job?.status))")
            return
        }
        // Zero member streams were opened, zero member files exist, and nothing was committed.
        #expect(remote.writeStreams(forPathContaining: "a.txt").isEmpty, "no member upload may start after marker failure")
        #expect(remote.writeStreams(forPathContaining: "b.txt").isEmpty)
        #expect(remote.nodeLabels(containing: "a.txt").isEmpty)
        #expect(remote.nodeLabels(containing: "b.txt").isEmpty)
        #expect(!remote.hasNode(host: "dst", path: "/docs/tree"))
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(try Data(contentsOf: srcDir.appendingPathComponent("a.txt")) == Data("MEMBER-A".utf8))
        #expect(try Data(contentsOf: srcDir.appendingPathComponent("b.txt")) == Data("MEMBER-B".utf8))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R5-05: a marker that exists but fails to read is not verified, rejects commit, and is never recursively deleted")
    func ownershipMarkerReadTimeoutRejectsCommitAndCleanup() async throws {
        let local = FaultInjectingLocalProvider()
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(local)
        router.register(remote)
        let srcDir = localURL("r5-05/read-timeout/src/tree")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("MEMBER-READ-TIMEOUT".utf8).write(to: srcDir.appendingPathComponent("a.txt"))
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.setReadConfigProvider { _, path in
            guard path.contains(".folio-stage-owner-") else { return nil }
            return AuditReadStream.Config(
                throwAfterBytes: 0,
                error: .remoteError("injected ownership marker read timeout")
            )
        }
        let (engine, _, undo, _, pb) = makeEngine(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [FileURI.fileURL(srcDir)],
            destinationDirectory: remoteURI("dst", "/docs")
        ))
        let job = await engine.waitForJob(jobID)

        guard case .failed? = job?.status else {
            Issue.record("Expected unreadable ownership marker to reject commit, got \(String(describing: job?.status))")
            return
        }
        // Commit was refused; cleanup refused to recursively delete the unverifiable staging tree.
        #expect(!remote.hasNode(host: "dst", path: "/docs/tree"))
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(remote.nodeLabels(containing: "a.txt").contains { $0.contains("tree.folio-transfer-tmp-") })
        #expect(try Data(contentsOf: srcDir.appendingPathComponent("a.txt")) == Data("MEMBER-READ-TIMEOUT".utf8))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("R5-05: invalid UTF-8 or wrong-token marker content fails verification and cleanup never recursively deletes")
    func ownershipMarkerContentMismatchNeverVerified() async throws {
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(remote)
        remote.seedDirectory(host: "dst", path: "/docs")
        let staging = remoteURI("dst", "/docs/stage")
        try await router.createDirectory(at: staging)
        let ownership = StagingOwnership(uri: staging)
        try await ownership.writeOwnershipMarker(router: router)
        let markerLabel = try #require(remote.nodeLabels(containing: ".folio-stage-owner-").first)
        let markerPath = try #require(markerLabel.split(separator: "|", maxSplits: 1).last.map(String.init))
        remote.injectCompetingObject(
            host: "dst",
            path: "/docs/stage/keep.txt",
            kind: .regularFile,
            data: Data("KEEP-COMPETITOR".utf8)
        )

        for invalid in [Data([0xFF, 0xFE, 0x80]), Data("wrong-token".utf8)] {
            remote.injectCompetingObject(host: "dst", path: markerPath, kind: .regularFile, data: invalid)
            let verified = await ownership.verifyOwnership(router: router)
            #expect(verified == false, "marker content \(invalid.count) bytes must not verify")
            let cleaned = await ownership.cleanup(router: router)
            #expect(cleaned == false, "unverifiable marker must never allow recursive cleanup")
            #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
            #expect(remote.fileData(host: "dst", path: "/docs/stage/keep.txt") == Data("KEEP-COMPETITOR".utf8))
            #expect(remote.hasNode(host: "dst", path: "/docs/stage"))
        }
    }

    // MARK: R5-06: lookalike filenames receive no SFTP move exemption

    @Test("R5-06: SFTP filenames containing internal staging/backup fragments are rejected by engine and undo layer")
    func sftpLookalikeNamesRejectedByEngineAndUndo() async throws {
        let script = Data("lookalike".utf8)
        let (provider, bookmark, commands, _) = try makeSFTPProvider(script: script)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let localDest = localURL("r5-06/lookalike-dst")
        try FileManager.default.createDirectory(at: localDest, withIntermediateDirectories: true)
        let names = [".folio-stage-123", ".folio-transfer-tmp-abc", ".folio-backup-1"]
        let manager = makeManager(router: router)

        for name in names {
            let source = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/docs/\(name)")
            let destination = FileURI.fileURL(localDest.appendingPathComponent("out-\(name)"))
            let (engine, _, undo, _, pb) = makeEngine(router: router)
            defer { pb.releaseGlobally() }
            let jobID = try #require(await engine.enqueueAsync(
                kind: .move,
                sources: [source],
                destinationDirectory: FileURI.fileURL(localDest)
            ))
            let job = await engine.waitForJob(jobID)
            guard case .failed(let message)? = job?.status else {
                Issue.record("Expected SFTP move of \(name) to be rejected, got \(String(describing: job?.status))")
                continue
            }
            #expect(message.contains("SFTP 协议不支持原子独占提交"))
            #expect(undo.undoStack.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: destination.localFileURL!.path))

            // Undo layer: performMove throws (no filename exemption), record refuses the transaction.
            do {
                try await manager.performMove(pairs: [RenamePair(from: source, to: destination)])
                Issue.record("Expected undo performMove to reject SFTP lookalike \(name)")
            } catch let error as VFSError {
                if case .unsupportedOperation(let message) = error {
                    #expect(message.contains("SFTP 协议不支持原子独占提交"))
                } else {
                    Issue.record("Unexpected error for \(name): \(error)")
                }
            }
            manager.record(.move(pairs: [RenamePair(from: source, to: destination)], removedEmptyDirectories: []))
            #expect(manager.undoStack.isEmpty)
        }
        // Zero SFTP commands were issued for any lookalike name: no delete/rename/put.
        #expect(commands.get.isEmpty, "no SFTP command may run for rejected lookalike moves")
    }


    @Test("R5-05: VFSRouter staged remote copy aborts immediately when the ownership marker cannot be written")
    func vfsRouterOwnershipMarkerWriteFailureAbortsBeforeMembers() async throws {
        let local = FaultInjectingLocalProvider()
        let remote = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(local)
        router.register(remote)
        let srcDir = localURL("r5-05/router-write-fail/tree")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("ROUTER-MEMBER".utf8).write(to: srcDir.appendingPathComponent("a.txt"))
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.setWriteConfigProvider { _, path in
            guard path.contains(".folio-stage-owner-") else { return nil }
            return AuditWriteStream.Config(
                writeFailureAtChunk: 1,
                error: .remoteError("injected marker write failure")
            )
        }

        do {
            try await router.copy(from: FileURI.fileURL(srcDir), to: remoteURI("dst", "/docs/tree"))
            Issue.record("Expected VFSRouter copy to abort on ownership marker write failure")
        } catch {
            // Expected: abort before any member copy.
        }
        #expect(remote.writeStreams(forPathContaining: "a.txt").isEmpty)
        #expect(remote.nodeLabels(containing: "a.txt").isEmpty)
        #expect(!remote.hasNode(host: "dst", path: "/docs/tree"))
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(try Data(contentsOf: srcDir.appendingPathComponent("a.txt")) == Data("ROUTER-MEMBER".utf8))
    }


    // MARK: R6-01: engine S3 staging failure compensation never moves an updated final target

    @Test("R6-01: engine S3 upload failure cleanup keeps an updated final target A while restoring/cleaning only staging")
    func engineS3CompensationPreservesUpdatedFinalTarget() async throws {
        let provider = R3S3StatefulProvider()
        provider.seedDirectory("/dst")
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let srcDir = localURL("r6-01/s3-upload/tree")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try Data("AAA".utf8).write(to: srcDir.appendingPathComponent("a.txt"))
        try Data("BBB".utf8).write(to: srcDir.appendingPathComponent("b.txt"))

        provider.setPartialPlan { source, destination, order in
            guard source.path.contains(".folio-transfer-tmp-"),
                  destination.path == "/dst/tree/" || destination.path == "/dst/tree" else { return nil }
            let objects = order.filter { !$0.hasSuffix("/") }
            guard let failKey = objects.first(where: { $0.hasSuffix("/b.txt") }) else { return nil }
            // By the time deleting staging B fails, the staging ownership marker and staging A
            // have been deleted. Another client updates the FINAL target A.
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: failKey,
                underlyingDescription: "injected S3 staging delete failure",
                mutateDestinationKey: "/dst/tree/a.txt",
                mutateDestinationData: Data("UPDATED-FINAL-A".utf8)
            )
        }
        let (engine, _, undo, _, pb) = makeEngine(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [FileURI.fileURL(srcDir)],
            destinationDirectory: FileURI.remote(scheme: .s3, host: "bucket", path: "/dst")
        ))
        let job = await engine.waitForJob(jobID)

        guard case .failed(let message)? = job?.status else {
            Issue.record("Expected S3 partial commit failure to fail the job, got \(String(describing: job?.status))")
            return
        }
        // R6-01: compensation skipped restoring A because its destination version changed, reported
        // it, and the updated final target A was never moved into staging or deleted by cleanup.
        #expect(message.contains("目标版本已变化"))
        #expect(message.contains("已保留目标"))
        #expect(message.contains("保留更新后的目标"))
        #expect(provider.objectData("/dst/tree/a.txt") == Data("UPDATED-FINAL-A".utf8))
        // Target B (source staging B intact, non-uncertain) was conditionally removed.
        #expect(provider.objectData("/dst/tree/b.txt") == nil)
        // Updated A keeps the target folder alive; the staging tree/marker were cleaned up.
        #expect(provider.nodeKind("/dst/tree/") == .folder)
        #expect(!provider.keys().contains { $0.contains(".folio-transfer-tmp-") || $0.contains(".folio-stage-owner-") })
        // Local source is untouched.
        #expect(try Data(contentsOf: srcDir.appendingPathComponent("a.txt")) == Data("AAA".utf8))
        #expect(try Data(contentsOf: srcDir.appendingPathComponent("b.txt")) == Data("BBB".utf8))
        #expect(undo.undoStack.isEmpty)
    }

}

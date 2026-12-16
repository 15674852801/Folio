import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - P0-01 Regression: Remote "move to trash" must never silently permanently delete
//
// `TrashCoordinator` partitions a trash request by `VFSRouter.supportsTrash(for:)`:
//   * Remote VFS providers (SFTP / WebDAV / S3 / SMB) and mounted volumes without a Trash must
//     require an explicit permanent-delete confirmation. Declining performs ZERO operations.
//   * Confirming permanently deletes only the unsupported items and never calls `provider.trash`.
//   * Trashable local items go through `UndoTransactionManager.performTrash` so ⌘Z can restore them.
//   * `UndoTransactionManager.performTrash` itself pre-validates every URI so a remote item can
//     never reach the provider's trash path (and mixed selections leave local items untouched).

// MARK: - Test Doubles

/// Minimal remote-like provider: only metadata/exists/delete are functional. `trash` records the
/// call and throws like `RemoteFileProvider.trash` (it must never be reached for remote storage).
private final class TrashMockProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme
    let capabilities: ProviderCapabilities = .remoteFull

    private let lock = NSLock()
    private var entries: [FileURI: FileItem] = [:]
    private var _trashCalls: [FileURI] = []
    private var _deleteCalls: [FileURI] = []
    private var failingDeleteURIs: Set<FileURI> = []

    init(scheme: FileScheme) {
        self.scheme = scheme
    }

    func seed(_ uri: FileURI, name: String? = nil) {
        lock.withLock {
            entries[uri] = FileItem(
                uri: uri,
                name: name ?? uri.lastPathComponent,
                kind: .regularFile,
                size: 4
            )
        }
    }

    func failDelete(for uri: FileURI) {
        lock.withLock { _ = failingDeleteURIs.insert(uri) }
    }

    var trashCallCount: Int { lock.withLock { _trashCalls.count } }
    var trashCalls: [FileURI] { lock.withLock { _trashCalls } }
    var deleteCallCount: Int { lock.withLock { _deleteCalls.count } }
    var deleteCalls: [FileURI] { lock.withLock { _deleteCalls } }
    func isIntact(_ uri: FileURI) -> Bool { lock.withLock { entries[uri] != nil } }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        try lock.withLock {
            guard let item = entries[uri] else { throw VFSError.notFound(uri) }
            return item
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support reads")
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support writes")
    }

    func createDirectory(at uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support mkdir")
    }

    func createFile(at uri: FileURI, contents: Data) async throws {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support createFile")
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support move")
    }

    func copy(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support copy")
    }

    func trash(itemAt uri: FileURI) async throws {
        lock.withLock { _trashCalls.append(uri) }
        throw VFSError.unsupportedOperation("远程文件系统不支持移至废纸篓")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        try lock.withLock {
            if failingDeleteURIs.contains(uri) {
                throw VFSError.remoteError("mock delete failure")
            }
            _deleteCalls.append(uri)
            guard entries.removeValue(forKey: uri) != nil else {
                throw VFSError.notFound(uri)
            }
        }
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support rmdir")
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        throw VFSError.unsupportedOperation("TrashMockProvider does not support materialize")
    }
}

/// Thread-safe recorder for the confirmation callback (which is `@Sendable`).
private final class ConfirmationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let shouldConfirm: Bool
    private var _calls: [[FileURI]] = []
    private var _volumeNames: [String] = []

    init(shouldConfirm: Bool) {
        self.shouldConfirm = shouldConfirm
    }

    func record(_ uris: [FileURI], _ volumeName: String) -> Bool {
        lock.withLock {
            _calls.append(uris)
            _volumeNames.append(volumeName)
            return shouldConfirm
        }
    }

    var calls: [[FileURI]] { lock.withLock { _calls } }
    var volumeNames: [String] { lock.withLock { _volumeNames } }
}

// MARK: - Suite

@Suite("TrashCoordinator (P0-01: remote trash never silently deletes)")
@MainActor
final class TrashCoordinatorTests {
    private let tempDir: URL

    init() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioTrashCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private static let remoteSchemes: [FileScheme] = [.sftp, .webdav, .s3, .smb]

    private func makeLocalFile(_ name: String, contents: String = "payload") throws -> (uri: FileURI, url: URL) {
        let url = tempDir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return (FileURI.fileURL(url), url)
    }

    private func makeRemoteFixture(
        scheme: FileScheme,
        path: String = "/docs/report.pdf"
    ) -> (provider: TrashMockProvider, uri: FileURI, host: String, router: VFSRouter, manager: UndoTransactionManager) {
        let host = "mock-\(scheme.rawValue)-\(UUID().uuidString.prefix(8))"
        let provider = TrashMockProvider(scheme: scheme)
        let uri = FileURI.remote(scheme: scheme, host: host, path: path)
        provider.seed(uri)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = UndoTransactionManager(router: router)
        return (provider, uri, host, router, manager)
    }

    private func makeRouterWithLocalAndRemote(
        scheme: FileScheme = .sftp
    ) -> (provider: TrashMockProvider, router: VFSRouter, host: String) {
        let host = "mock-\(scheme.rawValue)-\(UUID().uuidString.prefix(8))"
        let provider = TrashMockProvider(scheme: scheme)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        return (provider, router, host)
    }

    // MARK: P0-01: Remote providers (SFTP / WebDAV / S3 / SMB)

    @Test("P0-01: declining permanent delete performs zero trash/delete calls and leaves remote items intact", arguments: [FileScheme.sftp, .webdav, .s3, .smb])
    func remoteDeclineCancelsWithoutSideEffects(scheme: FileScheme) async throws {
        let fixture = makeRemoteFixture(scheme: scheme)
        #expect(!fixture.router.supportsTrash(for: fixture.uri), "\(scheme.rawValue) must not advertise Trash")
        let recorder = ConfirmationRecorder(shouldConfirm: false)
        let coordinator = TrashCoordinator(router: fixture.router, undoManager: fixture.manager)

        let outcome = try await coordinator.trash(uris: [fixture.uri]) { uris, name in
            recorder.record(uris, name)
        }

        #expect(outcome == .cancelled)
        #expect(recorder.calls == [[fixture.uri]], "confirm must be asked exactly once for the remote item")
        #expect(recorder.volumeNames.first == fixture.host)
        #expect(fixture.provider.trashCallCount == 0, "a declined request must never call provider.trash")
        #expect(fixture.provider.deleteCallCount == 0, "a declined request must never delete anything")
        #expect(fixture.provider.isIntact(fixture.uri), "the remote item must remain intact")
        #expect(!fixture.manager.canUndo, "cancellation must not record any undo transaction")
    }

    @Test("P0-01: confirming permanently deletes the remote item exactly once and never calls trash", arguments: [FileScheme.sftp, .webdav, .s3, .smb])
    func remoteConfirmDeletesPermanentlyExactlyOnce(scheme: FileScheme) async throws {
        let fixture = makeRemoteFixture(scheme: scheme)
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        let coordinator = TrashCoordinator(router: fixture.router, undoManager: fixture.manager)

        let outcome = try await coordinator.trash(uris: [fixture.uri]) { uris, name in
            recorder.record(uris, name)
        }

        #expect(recorder.calls == [[fixture.uri]])
        guard case .completed(let records, let permanentlyDeleted) = outcome else {
            Issue.record("Expected .completed, got \(outcome)")
            return
        }
        #expect(records.isEmpty, "remote items can never produce Trash undo records")
        #expect(permanentlyDeleted == 1)
        #expect(outcome.trashedCount == 0)
        #expect(outcome.permanentlyDeletedCount == 1)
        #expect(fixture.provider.trashCallCount == 0, "remote items must never go through provider.trash")
        #expect(fixture.provider.deleteCallCount == 1)
        #expect(fixture.provider.deleteCalls == [fixture.uri])
        #expect(!fixture.provider.isIntact(fixture.uri))
        #expect(!fixture.manager.canUndo, "permanent deletions are not undoable")
    }

    // MARK: P0-01: Mixed local + remote selection

    @Test("P0-01: mixed local + remote selection confirms only remote, trashes local via undo, deletes remote")
    func mixedSelectionConfirmsOnlyRemoteAndTrashesLocal() async throws {
        let (provider, router, host) = makeRouterWithLocalAndRemote(scheme: .webdav)
        let local = try makeLocalFile("mixed-local.txt", contents: "local-data")
        guard router.supportsTrash(for: local.uri) else {
            // Test volume has no usable Trash: local-trash assertions cannot run in this environment.
            return
        }
        let remoteURI = FileURI.remote(scheme: .webdav, host: host, path: "/shared/clip.mov")
        provider.seed(remoteURI)
        let manager = UndoTransactionManager(router: router)
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        let coordinator = TrashCoordinator(router: router, undoManager: manager)

        let outcome = try await coordinator.trash(uris: [local.uri, remoteURI]) { uris, name in
            recorder.record(uris, name)
        }

        #expect(recorder.calls == [[remoteURI]], "confirmation must list ONLY the unsupported remote item")
        #expect(recorder.volumeNames.first == host)
        guard case .completed(let records, let permanentlyDeleted) = outcome else {
            Issue.record("Expected .completed, got \(outcome)")
            return
        }
        #expect(permanentlyDeleted == 1)
        #expect(records.count == 1)
        #expect(records.first?.originalURI == local.uri)
        #expect(!FileManager.default.fileExists(atPath: local.url.path), "local item must be moved to Trash")
        #expect(provider.deleteCalls == [remoteURI], "remote item must be permanently deleted")
        #expect(provider.trashCallCount == 0)
        #expect(!provider.isIntact(remoteURI))
        #expect(manager.canUndo, "local trash must be undoable")

        // Undo restores the local item and leaves the permanently deleted remote item gone.
        _ = try await manager.undo()
        #expect(FileManager.default.fileExists(atPath: local.url.path))
        #expect(try String(contentsOf: local.url, encoding: .utf8) == "local-data")
        #expect(!provider.isIntact(remoteURI))
    }

    @Test("P0-01: declining mixed selection leaves BOTH the local and remote items untouched")
    func mixedSelectionDeclineTouchesNothing() async throws {
        let (provider, router, host) = makeRouterWithLocalAndRemote(scheme: .sftp)
        let local = try makeLocalFile("mixed-decline.txt")
        guard router.supportsTrash(for: local.uri) else { return }
        let remoteURI = FileURI.remote(scheme: .sftp, host: host, path: "/shared/archive.tar")
        provider.seed(remoteURI)
        let manager = UndoTransactionManager(router: router)
        let recorder = ConfirmationRecorder(shouldConfirm: false)
        let coordinator = TrashCoordinator(router: router, undoManager: manager)

        let outcome = try await coordinator.trash(uris: [local.uri, remoteURI]) { uris, name in
            recorder.record(uris, name)
        }

        #expect(outcome == .cancelled)
        #expect(recorder.calls == [[remoteURI]])
        #expect(FileManager.default.fileExists(atPath: local.url.path), "declining must not trash the local item")
        #expect(provider.deleteCallCount == 0)
        #expect(provider.trashCallCount == 0)
        #expect(provider.isIntact(remoteURI))
        #expect(!manager.canUndo)
    }

    // MARK: P0-01: Local-only selection

    @Test("P0-01: local-only selection trashes through undo with no confirmation prompt")
    func localOnlySelectionTrashesViaUndo() async throws {
        let local = try makeLocalFile("local-only.txt", contents: "local-payload")
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        guard router.supportsTrash(for: local.uri) else {
            // Test volume has no usable Trash: local-trash assertions cannot run in this environment.
            return
        }
        let manager = UndoTransactionManager(router: router)
        let recorder = ConfirmationRecorder(shouldConfirm: false)
        let coordinator = TrashCoordinator(router: router, undoManager: manager)

        let outcome = try await coordinator.trash(uris: [local.uri]) { uris, name in
            recorder.record(uris, name)
        }

        #expect(recorder.calls.isEmpty, "trashable local items must never show a permanent-delete prompt")
        guard case .completed(let records, let permanentlyDeleted) = outcome else {
            Issue.record("Expected .completed, got \(outcome)")
            return
        }
        #expect(permanentlyDeleted == 0)
        #expect(records.count == 1)
        #expect(records.first?.originalURI == local.uri)
        #expect(!FileManager.default.fileExists(atPath: local.url.path))
        #expect(manager.canUndo)

        _ = try await manager.undo()
        #expect(FileManager.default.fileExists(atPath: local.url.path))
        #expect(try String(contentsOf: local.url, encoding: .utf8) == "local-payload")
    }

    // MARK: P0-01: UndoTransactionManager pre-validation

    @Test("P0-01: performTrash rejects remote URIs with trashNotSupportedOnVolume before any mutation")
    func performTrashRejectsRemoteBeforeMutation() async throws {
        let host = "mock-sftp-\(UUID().uuidString.prefix(8))"
        let provider = TrashMockProvider(scheme: .sftp)
        let remoteURI = FileURI.remote(scheme: .sftp, host: host, path: "/remote/note.txt")
        provider.seed(remoteURI)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = UndoTransactionManager(router: router)

        do {
            _ = try await manager.performTrash(uris: [remoteURI])
            Issue.record("Expected TransferError.trashNotSupportedOnVolume")
        } catch let error as TransferError {
            guard case .trashNotSupportedOnVolume(let volumeName, let uris) = error else {
                Issue.record("Unexpected TransferError: \(error)")
                return
            }
            #expect(volumeName == host)
            #expect(uris == [remoteURI])
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(provider.trashCallCount == 0, "pre-validation must not call provider.trash")
        #expect(provider.deleteCallCount == 0, "pre-validation must not delete anything")
        #expect(provider.isIntact(remoteURI), "the remote item must remain intact")
        #expect(!manager.canUndo)
    }

    @Test("P0-01: performTrash with mixed local + remote leaves the local item untouched too")
    func performTrashMixedRejectsBeforeMutatingLocal() async throws {
        let host = "mock-sftp-\(UUID().uuidString.prefix(8))"
        let provider = TrashMockProvider(scheme: .sftp)
        let remoteURI = FileURI.remote(scheme: .sftp, host: host, path: "/remote/note.txt")
        provider.seed(remoteURI)
        let local = try makeLocalFile("mixed-prevalidate.txt", contents: "keep-me")
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let manager = UndoTransactionManager(router: router)

        do {
            _ = try await manager.performTrash(uris: [local.uri, remoteURI])
            Issue.record("Expected TransferError.trashNotSupportedOnVolume")
        } catch let error as TransferError {
            guard case .trashNotSupportedOnVolume(_, let uris) = error else {
                Issue.record("Unexpected TransferError: \(error)")
                return
            }
            #expect(uris == [remoteURI], "only the unsupported remote URI must be reported")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(FileManager.default.fileExists(atPath: local.url.path), "pre-validation must run before trashing local items")
        #expect(try String(contentsOf: local.url, encoding: .utf8) == "keep-me")
        #expect(provider.trashCallCount == 0)
        #expect(provider.deleteCallCount == 0)
        #expect(provider.isIntact(remoteURI))
        #expect(!manager.canUndo)
    }

    // MARK: Edge cases

    @Test("P0-01: empty request is a no-op and never prompts")
    func emptyRequestIsNoOp() async throws {
        let router = VFSRouter(registerDefaults: false)
        let manager = UndoTransactionManager(router: router)
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        let outcome = try await TrashCoordinator(router: router, undoManager: manager).trash(uris: []) { uris, name in
            recorder.record(uris, name)
        }
        #expect(outcome == .empty)
        #expect(recorder.calls.isEmpty)
    }

    @Test("P0-01: duplicate URIs are deduplicated before confirmation and deletion")
    func duplicateURIsAreDeduplicated() async throws {
        let fixture = makeRemoteFixture(scheme: .smb, path: "/dupe.txt")
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        let coordinator = TrashCoordinator(router: fixture.router, undoManager: fixture.manager)

        let outcome = try await coordinator.trash(uris: [fixture.uri, fixture.uri]) { uris, name in
            recorder.record(uris, name)
        }

        #expect(recorder.calls == [[fixture.uri]])
        guard case .completed(_, let permanentlyDeleted) = outcome else {
            Issue.record("Expected .completed, got \(outcome)")
            return
        }
        #expect(permanentlyDeleted == 1)
        #expect(fixture.provider.deleteCallCount == 1)
    }
}

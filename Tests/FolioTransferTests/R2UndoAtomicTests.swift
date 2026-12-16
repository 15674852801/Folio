import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - S3-Semantics Mock Provider (R2-08)
//
// S3 has no real directories: a key ending in `/` is a folder prefix and a key without the slash
// is an object. `foo` (object) and `foo/` (prefix) can coexist and must be moved/deleted
// independently. This mock stores exact path keys and implements delimiter-style listings so the
// batch mover's object-vs-prefix identity handling can be verified deterministically.

final class S3MockWriteStream: FileWriteStream, @unchecked Sendable {
    private let provider: S3SemanticMockProvider
    private let uri: FileURI
    private let lock = NSLock()
    private var buffer = Data()
    private var state = 0 // 0 = open, 1 = committed, 2 = aborted

    init(provider: S3SemanticMockProvider, uri: FileURI) {
        self.provider = provider
        self.uri = uri
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        lock.withLock { buffer.append(data) }
    }

    func close() async throws {
        let payload: Data? = lock.withLock {
            guard state == 0 else { return nil }
            state = 1
            return buffer
        }
        guard let payload else { return }
        provider.commitWrite(uri: uri, data: payload)
    }

    func abort() async {
        lock.withLock {
            if state == 0 { state = 2 }
        }
    }
}

final class S3SemanticMockProvider: FileSystemProvider, @unchecked Sendable {
    struct Node {
        var kind: FileKind
        var data: Data?
        var identity: String = UUID().uuidString
    }

    let scheme: FileScheme = .s3
    let capabilities: ProviderCapabilities = .remoteFull

    private let lock = NSLock()
    /// Exact S3 keys: objects have no trailing slash, folder markers end in `/`. Root `/` is implicit.
    private var nodes: [String: Node] = [:]
    private var moveErrorProvider: (@Sendable (FileURI, FileURI) -> VFSError?)?
    private var recordedMoveCalls: [(from: String, to: String)] = []

    // MARK: Key Normalization / Inspection

    static func normalize(_ path: String) -> String {
        var p = path.isEmpty ? "/" : path
        if !p.hasPrefix("/") { p = "/" + p }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        return p
    }

    private static func isDirectoryPath(_ path: String) -> Bool {
        path == "/" || path.hasSuffix("/")
    }

    private static func parent(of path: String) -> String {
        if path == "/" { return "/" }
        var trimmed = path
        if trimmed.hasSuffix("/") { trimmed.removeLast() }
        let parent = (trimmed as NSString).deletingLastPathComponent
        if parent.isEmpty || parent == "/" { return "/" }
        return parent + "/"
    }

    private func ensureParentPrefixesLocked(_ path: String) {
        var dir = Self.parent(of: path)
        while dir != "/" {
            if nodes[dir] == nil {
                nodes[dir] = Node(kind: .folder, data: nil)
            }
            dir = Self.parent(of: dir)
        }
    }

    private static func prefixExistsLocked(_ path: String, nodes: [String: Node]) -> Bool {
        if nodes[path] != nil { return true }
        return nodes.keys.contains { $0.hasPrefix(path) }
    }

    func seedObject(_ path: String, data: Data) {
        let p = Self.normalize(path)
        precondition(!p.hasSuffix("/"), "seedObject expects an object key without trailing slash")
        lock.withLock {
            ensureParentPrefixesLocked(p)
            let identity = nodes[p]?.identity ?? UUID().uuidString
            nodes[p] = Node(kind: .regularFile, data: data, identity: identity)
        }
    }

    func seedDirectory(_ path: String) {
        var p = Self.normalize(path)
        if !p.hasSuffix("/") { p += "/" }
        guard p != "/" else { return }
        lock.withLock {
            ensureParentPrefixesLocked(p)
            if nodes[p] == nil {
                nodes[p] = Node(kind: .folder, data: nil)
            }
        }
    }

    /// Every stored key (objects and folder markers), sorted.
    func keys() -> [String] {
        lock.withLock { nodes.keys.sorted() }
    }

    func objectData(_ path: String) -> Data? {
        let p = Self.normalize(path)
        return lock.withLock { nodes[p]?.data }
    }

    func hasObject(_ path: String) -> Bool {
        let p = Self.normalize(path)
        return lock.withLock { !p.hasSuffix("/") && nodes[p] != nil }
    }

    /// True when the folder prefix (marker or any descendant key) exists.
    func hasPrefix(_ path: String) -> Bool {
        var p = Self.normalize(path)
        if !p.hasSuffix("/") { p += "/" }
        return lock.withLock { Self.prefixExistsLocked(p, nodes: nodes) }
    }

    /// Any key left behind by `AtomicBatchMover` staging.
    func stageLeftovers() -> [String] {
        keys().filter { $0.contains(".folio-stage-") }
    }

    func moveCalls() -> [(from: String, to: String)] {
        lock.withLock { recordedMoveCalls }
    }

    func setMoveError(_ provider: @escaping @Sendable (FileURI, FileURI) -> VFSError?) {
        lock.withLock { moveErrorProvider = provider }
    }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let path = Self.normalize(uri.path)
        let host = uri.host ?? ""
        var children: [FileItem] = []
        var failure: VFSError?

        lock.withLock {
            if !Self.isDirectoryPath(path) {
                if let node = nodes[path], !node.kind.isPhysicalDirectory {
                    failure = .notADirectory(uri)
                } else if nodes[path] == nil {
                    failure = .notFound(uri)
                }
            } else if path != "/" && !Self.prefixExistsLocked(path, nodes: nodes) {
                failure = .notFound(uri)
            }

            guard failure == nil, Self.isDirectoryPath(path) else { return }
            var seenFolders: Set<String> = []
            for key in nodes.keys {
                guard key != path, key.hasPrefix(path) else { continue }
                let suffix = String(key.dropFirst(path.count))
                if suffix.isEmpty { continue }
                if let slash = suffix.firstIndex(of: "/") {
                    let segment = String(suffix[..<slash])
                    let folderPath = path + segment + "/"
                    if seenFolders.insert(folderPath).inserted {
                        children.append(FileItem(
                            uri: FileURI.remote(scheme: .s3, host: host, path: folderPath),
                            name: segment,
                            kind: .folder,
                            fileIdentity: "s3-dir:\(folderPath)"
                        ))
                    }
                } else {
                    guard let node = nodes[key], !node.kind.isPhysicalDirectory else { continue }
                    children.append(FileItem(
                        uri: FileURI.remote(scheme: .s3, host: host, path: key),
                        name: suffix,
                        kind: node.kind,
                        size: Int64(node.data?.count ?? 0),
                        fileIdentity: "s3:\(node.identity)"
                    ))
                }
            }
        }

        if let failure {
            return AsyncThrowingStream { $0.finish(throwing: failure) }
        }
        let sorted = options.apply(to: children)
        return AsyncThrowingStream { continuation in
            if !sorted.isEmpty { continuation.yield(sorted) }
            continuation.finish()
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        let path = Self.normalize(uri.path)
        let host = uri.host ?? ""
        return try lock.withLock {
            if path == "/" {
                return FileItem(
                    uri: FileURI.remote(scheme: .s3, host: host, path: "/"),
                    name: "/",
                    kind: .folder,
                    fileIdentity: "s3-root"
                )
            }
            if Self.isDirectoryPath(path) {
                guard Self.prefixExistsLocked(path, nodes: nodes) else {
                    throw VFSError.notFound(uri)
                }
                let name = (String(path.dropLast()) as NSString).lastPathComponent
                return FileItem(
                    uri: FileURI.remote(scheme: .s3, host: host, path: path),
                    name: name,
                    kind: .folder,
                    fileIdentity: "s3-dir:\(path)"
                )
            }
            guard let node = nodes[path] else { throw VFSError.notFound(uri) }
            let name = (path as NSString).lastPathComponent
            return FileItem(
                uri: FileURI.remote(scheme: .s3, host: host, path: path),
                name: name,
                kind: node.kind,
                size: Int64(node.data?.count ?? 0),
                fileIdentity: "s3:\(node.identity)"
            )
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let path = Self.normalize(uri.path)
        let data: Data = try lock.withLock {
            guard !Self.isDirectoryPath(path), let node = nodes[path], let data = node.data else {
                throw VFSError.notFound(uri)
            }
            return data
        }
        return MemoryFileReadStream(data: data)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        S3MockWriteStream(provider: self, uri: uri)
    }

    func createDirectory(at uri: FileURI) async throws {
        var path = Self.normalize(uri.path)
        if path != "/" && !path.hasSuffix("/") { path += "/" }
        guard path != "/" else { return }
        lock.withLock {
            ensureParentPrefixesLocked(path)
            if nodes[path] == nil {
                nodes[path] = Node(kind: .folder, data: nil)
            }
        }
    }

    func commitWrite(uri: FileURI, data: Data) {
        let path = Self.normalize(uri.path)
        lock.withLock {
            if Self.isDirectoryPath(path) {
                guard path != "/" else { return }
                ensureParentPrefixesLocked(path)
                if nodes[path] == nil {
                    nodes[path] = Node(kind: .folder, data: nil)
                }
            } else {
                ensureParentPrefixesLocked(path)
                let identity = nodes[path]?.identity ?? UUID().uuidString
                nodes[path] = Node(kind: .regularFile, data: data, identity: identity)
            }
        }
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        let fromPath = Self.normalize(source.path)
        let toPath = Self.normalize(destination.path)
        let injected: VFSError? = lock.withLock {
            recordedMoveCalls.append((source.path, destination.path))
            return moveErrorProvider?(source, destination)
        }
        if let injected { throw injected }
        if let sourceHost = source.host, let destHost = destination.host,
           sourceHost.lowercased() != destHost.lowercased() {
            throw VFSError.unsupportedOperation("跨连接移动必须经由 VFSRouter")
        }

        try lock.withLock {
            if Self.isDirectoryPath(fromPath) {
                // Directory prefix move: move ONLY keys under the prefix (never a same-named object).
                let sourceKeys = nodes.keys.filter { $0.hasPrefix(fromPath) }
                guard !sourceKeys.isEmpty else { throw VFSError.notFound(source) }
                let destPrefix = toPath.hasSuffix("/") ? toPath : toPath + "/"
                if destPrefix == fromPath { throw VFSError.alreadyExists(destination) }
                if Self.prefixExistsLocked(destPrefix, nodes: nodes) {
                    throw VFSError.alreadyExists(destination)
                }
                let moved = sourceKeys.map { ($0, nodes[$0]!) }
                for key in sourceKeys { nodes.removeValue(forKey: key) }
                ensureParentPrefixesLocked(destPrefix)
                for (key, node) in moved {
                    let suffix = String(key.dropFirst(fromPath.count))
                    nodes[destPrefix + suffix] = node
                }
            } else {
                // Object move: exact key only; a same-named prefix `foo/` is untouched.
                guard let node = nodes[fromPath], !node.kind.isPhysicalDirectory else {
                    throw VFSError.notFound(source)
                }
                if nodes[toPath] != nil { throw VFSError.alreadyExists(destination) }
                nodes.removeValue(forKey: fromPath)
                ensureParentPrefixesLocked(toPath)
                nodes[toPath] = node
            }
        }
    }

    func trash(itemAt uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("S3 不支持废纸篓")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let path = Self.normalize(uri.path)
        try lock.withLock {
            if Self.isDirectoryPath(path) {
                let keys = nodes.keys.filter { $0.hasPrefix(path) }
                guard !keys.isEmpty else { throw VFSError.notFound(uri) }
                for key in keys { nodes.removeValue(forKey: key) }
            } else {
                guard nodes[path] != nil else { throw VFSError.notFound(uri) }
                nodes.removeValue(forKey: path)
            }
        }
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        var path = Self.normalize(uri.path)
        if path != "/" && !path.hasSuffix("/") { path += "/" }
        try lock.withLock {
            guard path != "/" else { throw VFSError.unsupportedOperation("无法删除根前缀") }
            let hasChildren = nodes.keys.contains { $0 != path && $0.hasPrefix(path) }
            if hasChildren {
                throw VFSError.ioError("目录「\(uri.displayPath)」非空，拒绝删除")
            }
            guard nodes[path] != nil else { throw VFSError.notFound(uri) }
            nodes.removeValue(forKey: path)
        }
    }
}

// MARK: - Metadata-Size-Override Wrapper for R2-04
//
// Wraps `AuditRemoteProvider` and overrides only the size reported by `metadata`, so the file's
// metadata length can disagree with the bytes the read stream declares / yields.

final class MetadataSizeOverrideProvider: FileSystemProvider, @unchecked Sendable {
    let inner: AuditRemoteProvider
    private let lock = NSLock()
    private var sizeOverrides: [String: Int64] = [:]

    var scheme: FileScheme { inner.scheme }
    var capabilities: ProviderCapabilities { inner.capabilities }

    init(inner: AuditRemoteProvider) {
        self.inner = inner
    }

    private static func key(_ uri: FileURI) -> String {
        "\(uri.host ?? "")|\(uri.path)"
    }

    func setSizeOverride(host: String, path: String, size: Int64) {
        lock.withLock { sizeOverrides["\(host)|\(path)"] = size }
    }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        inner.listDirectory(at: uri, options: options)
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        let item = try await inner.metadata(for: uri)
        let overrideSize = lock.withLock { sizeOverrides[Self.key(uri)] }
        if let overrideSize {
            return item.withSize(overrideSize)
        }
        return item
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        try await inner.openReadStream(at: uri)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        try await inner.openWriteStream(at: uri, expectedSize: expectedSize)
    }

    func createDirectory(at uri: FileURI) async throws {
        try await inner.createDirectory(at: uri)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        try await inner.move(from: source, to: destination)
    }

    func trash(itemAt uri: FileURI) async throws {
        try await inner.trash(itemAt: uri)
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        try await inner.deletePermanently(itemAt: uri)
    }
}

// MARK: - Identity-Stripping Wrapper for R2-03 / R3-06 Fallback Token
//
// Wraps `AuditRemoteProvider` and removes `FileItem.fileIdentity` from metadata, emulating remote
// providers that only expose kind/size/modifiedAt. Creation then records the metadata-derived
// version token (`meta:<kind>:<size>:<mtime>`) with WEAK strength (R3-06); undo refuses such
// records with `UndoError.unverifiableFileIdentity` instead of guessing from mutable metadata.

final class IdentityStrippingProvider: FileSystemProvider, @unchecked Sendable {
    let inner: AuditRemoteProvider

    var scheme: FileScheme { inner.scheme }
    var capabilities: ProviderCapabilities { inner.capabilities }

    init(inner: AuditRemoteProvider) {
        self.inner = inner
    }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        inner.listDirectory(at: uri, options: options)
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        let item = try await inner.metadata(for: uri)
        return FileItem(
            uri: item.uri,
            name: item.name,
            kind: item.kind,
            size: item.size,
            modifiedAt: item.modifiedAt,
            isSymlink: item.isSymlink,
            fileIdentity: nil
        )
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        try await inner.openReadStream(at: uri)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        try await inner.openWriteStream(at: uri, expectedSize: expectedSize)
    }

    func createDirectory(at uri: FileURI) async throws {
        try await inner.createDirectory(at: uri)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        try await inner.move(from: source, to: destination)
    }

    func trash(itemAt uri: FileURI) async throws {
        try await inner.trash(itemAt: uri)
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        try await inner.deletePermanently(itemAt: uri)
    }
}

// MARK: - R2 Undo / Atomic Tests

@Suite("R2UndoAtomicTests")
@MainActor
final class R2UndoAtomicTests {
    private let tempDir: URL
    private let snapshotBase: URL

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioR2UndoAtomic-\(UUID().uuidString)", isDirectory: true)
        self.tempDir = root
        self.snapshotBase = root.appendingPathComponent("undo-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Shared Helpers

    private func localURL(_ relative: String) -> URL {
        tempDir.appendingPathComponent(relative)
    }

    private func localURI(_ relative: String) -> FileURI {
        FileURI.fileURL(localURL(relative))
    }

    private func makeLocalRouter() -> VFSRouter {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return router
    }

    private func makeRemoteRouter() -> (VFSRouter, AuditRemoteProvider) {
        let provider = AuditRemoteProvider(scheme: .sftp)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        return (router, provider)
    }

    private func makeManager(router: VFSRouter) -> UndoTransactionManager {
        UndoTransactionManager(
            router: router,
            snapshotStore: UndoSnapshotStore(baseDirectory: snapshotBase)
        )
    }

    private func makeS3Router() -> (VFSRouter, S3SemanticMockProvider) {
        let provider = S3SemanticMockProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        return (router, provider)
    }

    private func s3URI(_ path: String) -> FileURI {
        FileURI.remote(scheme: .s3, host: "bucket", path: path)
    }

    private func mockURI(_ host: String, _ path: String) -> FileURI {
        FileURI.remote(scheme: .sftp, host: host, path: path)
    }

    private func snapshotFiles() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: snapshotBase.path) else { return [] }
        return names.sorted()
    }

    private func snapshotURL(for transaction: UndoTransaction?) -> URL? {
        let snapshotPath: String?
        switch transaction?.operation {
        case .createFileSnapshot(_, let path), .createFileSnapshotTracked(_, let path, _):
            snapshotPath = path
        default:
            snapshotPath = nil
        }
        guard let snapshotPath else { return nil }
        return UndoSnapshotStore(baseDirectory: snapshotBase).resolveURL(for: snapshotPath)
    }

    private func trackedIdentity(of transaction: UndoTransaction?) -> String? {
        switch transaction?.operation {
        case .createFileTracked(_, _, let identity), .createFileSnapshotTracked(_, _, let identity):
            return identity
        default:
            return nil
        }
    }

    private func expectUndoConflict(_ error: Error) -> String? {
        guard case TransferError.undoConflict(let message) = error else {
            Issue.record("Expected TransferError.undoConflict, got \(error)")
            return nil
        }
        return message
    }

    private func isAlreadyExistsError(_ error: Error) -> Bool {
        if case TransferError.destinationAlreadyExists = error { return true }
        if case VFSError.alreadyExists = error { return true }
        return false
    }

    @discardableResult
    private func writeLocal(_ relative: String, data: Data) throws -> FileURI {
        let url = localURL(relative)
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

    private func isLocalDirectory(_ relative: String) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: localURL(relative).path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    private func localData(_ relative: String) -> Data? {
        try? Data(contentsOf: localURL(relative))
    }

    // MARK: - R2-03: Local create-file identity

    @Test("R2-03: undo refuses to delete an unrelated file that replaced the created path")
    func localExternalReplacementRefusesUndo() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let target = localURI("atomic/created.txt")
        let targetURL = localURL("atomic/created.txt")

        try await manager.performCreateFile(at: target, contents: Data("CREATED".utf8))
        let creationIdentity = try #require(trackedIdentity(of: manager.undoStack.last))
        let identityAtCreation = try await router.probeItem(at: target)?.fileIdentity
        #expect(creationIdentity == identityAtCreation)
        if case .createFileTracked(let uri, let contents, let identity) = manager.undoStack.last?.operation {
            #expect(uri == target)
            #expect(contents == Data("CREATED".utf8))
            #expect(identity == creationIdentity)
        } else {
            Issue.record("Expected performCreateFile to record createFileTracked, got \(String(describing: manager.undoStack.last?.operation))")
        }

        // Prepare the unrelated file while the created file still exists so its inode is
        // guaranteed to differ from the created file's inode.
        let unrelatedURL = localURL("atomic/unrelated.tmp")
        try Data("UNRELATED-B".utf8).write(to: unrelatedURL)
        let unrelatedSHA = try UndoSnapshotStore.sha256Hex(ofFileAt: unrelatedURL)
        try FileManager.default.removeItem(at: targetURL)
        try FileManager.default.moveItem(at: unrelatedURL, to: targetURL)
        let probedUnrelatedIdentity = try await router.probeItem(at: target)?.fileIdentity
        let unrelatedIdentity = try #require(probedUnrelatedIdentity)
        #expect(unrelatedIdentity != creationIdentity)

        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when an unrelated file replaced the created file")
        } catch {
            let message = expectUndoConflict(error)
            #expect(message?.contains("身份") == true)
            #expect(message?.contains("替换") == true)
        }

        // The unrelated file is intact (same bytes, SHA and inode); no snapshot was taken.
        #expect(FileManager.default.fileExists(atPath: targetURL.path))
        #expect(try Data(contentsOf: targetURL) == Data("UNRELATED-B".utf8))
        #expect(try UndoSnapshotStore.sha256Hex(ofFileAt: targetURL) == unrelatedSHA)
        let identityAfterRefusal = try await router.probeItem(at: target)?.fileIdentity
        #expect(identityAfterRefusal == unrelatedIdentity)
        #expect(snapshotFiles().isEmpty)
        // Transaction restored onto the undo stack with its original identity untouched.
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(trackedIdentity(of: manager.undoStack.last) == creationIdentity)
    }

    @Test("R2-03: local in-place edits keep the identity and survive repeated undo/redo cycles")
    func localInPlaceEditUndoRedoSecondCycle() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let target = localURI("atomic/edit.txt")
        let targetURL = localURL("atomic/edit.txt")

        try await manager.performCreateFile(at: target, contents: Data("v1".utf8))
        let creationIdentity = try #require(trackedIdentity(of: manager.undoStack.last))

        // In-place write keeps the inode, so the identity is unchanged.
        let firstEdit = Data("v2-edited-in-place".utf8)
        try firstEdit.write(to: targetURL)
        let identityAfterEdit = try await router.probeItem(at: target)?.fileIdentity
        #expect(identityAfterEdit == creationIdentity)

        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        #expect(snapshotFiles().count == 1)
        let redoTx = try #require(manager.redoStack.last)
        #expect(trackedIdentity(of: redoTx) == creationIdentity)
        if case .createFileSnapshotTracked(_, let snapshotPath, let identity) = redoTx.operation {
            #expect(identity == creationIdentity)
            let snapshotURL = UndoSnapshotStore(baseDirectory: snapshotBase).resolveURL(for: snapshotPath)
            #expect(try UndoSnapshotStore.sha256Hex(ofFileAt: snapshotURL) == UndoSnapshotStore.sha256Hex(of: firstEdit))
        } else {
            Issue.record("Expected createFileSnapshotTracked after undo, got \(redoTx.operation)")
        }

        _ = try await manager.redo()
        #expect(try Data(contentsOf: targetURL) == firstEdit)
        #expect(snapshotFiles().isEmpty)
        let redoIdentity = try #require(trackedIdentity(of: manager.undoStack.last))
        let currentIdentity = try await router.probeItem(at: target)?.fileIdentity
        #expect(redoIdentity == currentIdentity)

        // Second cycle: edit in place again (same inode) and undo/redo.
        let secondEdit = Data("v3-second-cycle".utf8)
        try secondEdit.write(to: targetURL)
        let identityAfterSecondEdit = try await router.probeItem(at: target)?.fileIdentity
        #expect(identityAfterSecondEdit == currentIdentity)
        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        #expect(snapshotFiles().count == 1)
        _ = try await manager.redo()
        #expect(try Data(contentsOf: targetURL) == secondEdit)
        #expect(try UndoSnapshotStore.sha256Hex(ofFileAt: targetURL) == UndoSnapshotStore.sha256Hex(of: secondEdit))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-03: local redo race with a competing target keeps the competitor and retains the snapshot")
    func localRedoRaceWithCompetingFile() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let target = localURI("atomic/race.txt")
        let targetURL = localURL("atomic/race.txt")

        try await manager.performCreateFile(at: target, contents: Data("initial".utf8))
        let edited = Data("edited-before-undo".utf8)
        try edited.write(to: targetURL)

        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        #expect(snapshotFiles().count == 1)
        let snapshotBefore = snapshotFiles()

        // A competing file appears at the target before redo.
        let competing = Data("COMPETING-FILE".utf8)
        try competing.write(to: targetURL)
        let competingIdentity = try await router.probeItem(at: target)?.fileIdentity
        let competingSHA = try UndoSnapshotStore.sha256Hex(ofFileAt: targetURL)

        do {
            _ = try await manager.redo()
            Issue.record("Expected redo to refuse when the target path became occupied")
        } catch {
            #expect(isAlreadyExistsError(error))
        }

        // Competing file untouched (same bytes, SHA and inode); snapshot retained; redo stack kept.
        #expect(try Data(contentsOf: targetURL) == competing)
        #expect(try UndoSnapshotStore.sha256Hex(ofFileAt: targetURL) == competingSHA)
        let identityAfterRace = try await router.probeItem(at: target)?.fileIdentity
        #expect(identityAfterRace == competingIdentity)
        #expect(snapshotFiles() == snapshotBefore)
        #expect(manager.redoStack.count == 1)
        #expect(manager.undoStack.isEmpty)

        // Remove the competitor; redo succeeds from the retained snapshot.
        try FileManager.default.removeItem(at: targetURL)
        _ = try await manager.redo()
        #expect(try Data(contentsOf: targetURL) == edited)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        let restoredIdentity = try await router.probeItem(at: target)?.fileIdentity
        #expect(restoredIdentity != nil)
        #expect(trackedIdentity(of: manager.undoStack.last) == restoredIdentity)
    }

    @Test("R2-03: snapshot restore never deletes an existing target or a dangling symlink")
    func restoreLocalSnapshotNeverDeletesExistingTarget() async throws {
        let store = UndoSnapshotStore(baseDirectory: snapshotBase)
        try FileManager.default.createDirectory(at: snapshotBase, withIntermediateDirectories: true)
        let snapshotURL = store.resolveURL(for: "snap-race")
        try Data("SNAPSHOT-BYTES".utf8).write(to: snapshotURL)

        // Existing regular file target.
        let targetURI = localURI("store-race/target.txt")
        let targetURL = localURL("store-race/target.txt")
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("EXISTING-TARGET".utf8).write(to: targetURL)
        let existingSHA = try UndoSnapshotStore.sha256Hex(ofFileAt: targetURL)
        let attrsBefore = try FileManager.default.attributesOfItem(atPath: targetURL.path)
        let inodeBefore = attrsBefore[.systemFileNumber] as? NSNumber

        do {
            try await store.restoreLocalSnapshot(snapshotPath: "snap-race", to: targetURI)
            Issue.record("Expected destinationAlreadyExists when the target already exists")
        } catch {
            if case TransferError.destinationAlreadyExists = error {
                // Expected.
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(try Data(contentsOf: targetURL) == Data("EXISTING-TARGET".utf8))
        #expect(try UndoSnapshotStore.sha256Hex(ofFileAt: targetURL) == existingSHA)
        let attrsAfter = try FileManager.default.attributesOfItem(atPath: targetURL.path)
        #expect((attrsAfter[.systemFileNumber] as? NSNumber) == inodeBefore)
        #expect(store.snapshotExists(at: "snap-race"))
        #expect(try Data(contentsOf: snapshotURL) == Data("SNAPSHOT-BYTES".utf8))

        // Dangling symlink target: `fileExists` would say "absent", so lstat is required to protect it.
        let symlinkURI = localURI("store-race/link")
        let symlinkURL = localURL("store-race/link")
        try FileManager.default.createSymbolicLink(atPath: symlinkURL.path, withDestinationPath: "missing-target")
        do {
            try await store.restoreLocalSnapshot(snapshotPath: "snap-race", to: symlinkURI)
            Issue.record("Expected destinationAlreadyExists for a dangling symlink target")
        } catch {
            if case TransferError.destinationAlreadyExists = error {
                // Expected.
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        let symlinkAttrs = try FileManager.default.attributesOfItem(atPath: symlinkURL.path)
        #expect(symlinkAttrs[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: symlinkURL.path) == "missing-target")
        #expect(store.snapshotExists(at: "snap-race"))
        #expect(try Data(contentsOf: snapshotURL) == Data("SNAPSHOT-BYTES".utf8))
    }

    @Test("R2-03: legacy createFile transactions still undo and redo with legacy operation shapes")
    func legacyCreateFileTransactionsStillWork() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let target = localURI("legacy/note.txt")
        let targetURL = localURL("legacy/note.txt")
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("LEGACY-V1".utf8).write(to: targetURL)
        manager.record(.createFile(uri: target, contents: Data("LEGACY-V1".utf8)))

        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        let redoTx = try #require(manager.redoStack.last)
        if case .createFileSnapshot(_, let snapshotPath) = redoTx.operation {
            let snapshotURL = UndoSnapshotStore(baseDirectory: snapshotBase).resolveURL(for: snapshotPath)
            #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
        } else {
            Issue.record("Expected legacy createFileSnapshot after undo, got \(redoTx.operation)")
        }

        _ = try await manager.redo()
        #expect(try Data(contentsOf: targetURL) == Data("LEGACY-V1".utf8))
        let undoTx = try #require(manager.undoStack.last)
        if case .createFile(let uri, let contents) = undoTx.operation {
            #expect(uri == target)
            #expect(contents.isEmpty)
        } else {
            Issue.record("Expected legacy createFile after redo, got \(undoTx.operation)")
        }
        #expect(snapshotFiles().isEmpty)
    }

    @Test("R2-03: tracked create-file operations round-trip through Codable with legacy cases intact")
    func trackedCreateFileOperationsAreCodable() throws {
        let tracked = UndoOperation.createFileTracked(
            uri: localURI("codec/tracked.txt"),
            contents: Data("tracked-bytes".utf8),
            identity: "local:42:7"
        )
        let trackedSnapshot = UndoOperation.createFileSnapshotTracked(
            uri: localURI("codec/tracked-snapshot.txt"),
            snapshotPath: "snap-tracked",
            identity: "local:42:8"
        )
        let legacySnapshot = UndoOperation.createFileSnapshot(
            uri: localURI("codec/legacy-snapshot.txt"),
            snapshotPath: "snap-legacy"
        )
        let legacyRaw = UndoOperation.createFile(
            uri: localURI("codec/legacy.txt"),
            contents: Data("legacy-bytes".utf8)
        )
        let transactions = [
            UndoTransaction.createFileTracked(
                uri: localURI("codec/tracked.txt"),
                contents: Data("tracked-bytes".utf8),
                identity: "local:42:7"
            ),
            UndoTransaction.createFileSnapshotTracked(
                uri: localURI("codec/tracked-snapshot.txt"),
                snapshotPath: "snap-tracked",
                identity: "local:42:8"
            ),
            UndoTransaction(title: "legacy snapshot", operation: legacySnapshot),
            UndoTransaction(title: "legacy raw", operation: legacyRaw)
        ]
        let encoded = try JSONEncoder().encode(transactions)
        let decoded = try JSONDecoder().decode([UndoTransaction].self, from: encoded)
        #expect(decoded.count == 4)
        #expect(decoded[0].operation == tracked)
        #expect(decoded[1].operation == trackedSnapshot)
        #expect(decoded[2].operation == legacySnapshot)
        #expect(decoded[3].operation == legacyRaw)
        #expect(decoded[0].title == "新建文件「tracked.txt」")
        #expect(decoded[1].title == "新建文件「tracked-snapshot.txt」")
    }

    // MARK: - R2-03: Remote create-file identity

    @Test("R2-03: remote in-place edits undo/redo while an external replacement is refused")
    func remoteInPlaceEditUndoRedoAndReplacementRefused() async throws {
        let (router, remote) = makeRemoteRouter()
        remote.seedDirectory(host: "mock", path: "/docs")
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/note.md")

        try await manager.performCreateFile(at: note, contents: Data("initial".utf8))
        let creationIdentity = try #require(trackedIdentity(of: manager.undoStack.last))
        let identityAtCreation = try await router.probeItem(at: note)?.fileIdentity
        #expect(creationIdentity == identityAtCreation)

        // In-place edit preserves the mock node identity.
        let edit1 = AuditTestSupport.deterministicData(count: 300 * 1024, seed: 91)
        remote.seedFile(host: "mock", path: "/docs/note.md", data: edit1)
        let identityAfterEdit = try await router.probeItem(at: note)?.fileIdentity
        #expect(identityAfterEdit == creationIdentity)

        _ = try await manager.undo()
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(snapshotFiles().count == 1)
        let redoTx = try #require(manager.redoStack.last)
        #expect(trackedIdentity(of: redoTx) == creationIdentity)
        let storedSnapshotURL = try #require(snapshotURL(for: redoTx))
        #expect(try UndoSnapshotStore.sha256Hex(ofFileAt: storedSnapshotURL) == UndoSnapshotStore.sha256Hex(of: edit1))

        _ = try await manager.redo()
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == edit1)
        #expect(snapshotFiles().isEmpty)
        let probedRestoredIdentity = try await router.probeItem(at: note)?.fileIdentity
        let restoredIdentity = try #require(probedRestoredIdentity)
        #expect(trackedIdentity(of: manager.undoStack.last) == restoredIdentity)

        // Second in-place edit keeps the identity -> undo/redo works again.
        let edit2 = AuditTestSupport.deterministicData(count: 8 * 1024, seed: 93)
        remote.seedFile(host: "mock", path: "/docs/note.md", data: edit2)
        let identityAfterEdit2 = try await router.probeItem(at: note)?.fileIdentity
        #expect(identityAfterEdit2 == restoredIdentity)
        _ = try await manager.undo()
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        _ = try await manager.redo()
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == edit2)
        #expect(snapshotFiles().isEmpty)

        // External replacement at the same path (new identity) must be refused.
        let replacement = Data("REPLACEMENT-UNRELATED".utf8)
        remote.seedFile(host: "mock", path: "/docs/note.md", data: replacement, freshIdentity: true)
        let probedReplacementIdentity = try await router.probeItem(at: note)?.fileIdentity
        let replacementIdentity = try #require(probedReplacementIdentity)
        #expect(replacementIdentity != trackedIdentity(of: manager.undoStack.last))
        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict after the remote file was replaced")
        } catch {
            let message = expectUndoConflict(error)
            #expect(message?.contains("身份") == true)
            #expect(message?.contains("替换") == true)
        }
        #expect(remote.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == replacement)
        let identityAfterRefusal = try await router.probeItem(at: note)?.fileIdentity
        #expect(identityAfterRefusal == replacementIdentity)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R3-06: remote weak metadata-fallback identity refuses undo regardless of metadata changes")
    func remoteMetadataFallbackRefusesUndoAfterMetadataChange() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let provider = IdentityStrippingProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let manager = makeManager(router: router)

        // 1) A different-size file at the same path: a weak (metadata-derived) identity can never
        // prove the target is still the created file, so undo refuses with unverifiableFileIdentity
        // before snapshotting or deleting anything (R3-06).
        let a = mockURI("mock", "/docs/fallback-a.txt")
        try await manager.performCreateFile(at: a, contents: Data("123456".utf8))
        let identityA = try #require(trackedIdentity(of: manager.undoStack.last))
        #expect(identityA == "meta:regularFile:6:-")
        #expect(manager.undoStack.last?.createFileIdentityStrength == .weak)
        let replacement = Data("REPLACED-WITH-DIFFERENT-SIZE".utf8)
        inner.seedFile(host: "mock", path: "/docs/fallback-a.txt", data: replacement, freshIdentity: true)
        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoError.unverifiableFileIdentity for a weak metadata identity")
        } catch let error as UndoError {
            guard case .unverifiableFileIdentity(let uri, let reason) = error else {
                Issue.record("Unexpected UndoError: \(error)")
                return
            }
            #expect(uri == a)
            #expect(reason.contains("弱身份"))
            #expect(error.localizedDescription.contains("身份"))
            #expect(error.localizedDescription.contains("人工确认"))
        } catch {
            Issue.record("Expected UndoError.unverifiableFileIdentity, got \(error)")
        }
        #expect(inner.hasNode(host: "mock", path: "/docs/fallback-a.txt"))
        #expect(inner.fileData(host: "mock", path: "/docs/fallback-a.txt") == replacement)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(trackedIdentity(of: manager.undoStack.last) == identityA)

        // 2) Same size but a changed modifiedAt: still refused for the same reason (the weak token
        // is not proof of identity, even when the metadata did not change at all).
        let b = mockURI("mock", "/docs/fallback-b.txt")
        try await manager.performCreateFile(at: b, contents: Data("abcdef".utf8))
        let identityB = try #require(trackedIdentity(of: manager.undoStack.last))
        #expect(identityB == "meta:regularFile:6:-")
        #expect(manager.undoStack.last?.createFileIdentityStrength == .weak)
        let editedSameSize = Data("ABCDEF".utf8)
        inner.seedFile(
            host: "mock",
            path: "/docs/fallback-b.txt",
            data: editedSameSize,
            modifiedAt: Date(timeIntervalSince1970: 1000)
        )
        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoError.unverifiableFileIdentity for a weak metadata identity")
        } catch let error as UndoError {
            guard case .unverifiableFileIdentity(let uri, _) = error else {
                Issue.record("Unexpected UndoError: \(error)")
                return
            }
            #expect(uri == b)
        } catch {
            Issue.record("Expected UndoError.unverifiableFileIdentity, got \(error)")
        }
        #expect(inner.hasNode(host: "mock", path: "/docs/fallback-b.txt"))
        #expect(inner.fileData(host: "mock", path: "/docs/fallback-b.txt") == editedSameSize)
        #expect(snapshotFiles().isEmpty)
        // Both transactions remain on the undo stack in order; nothing moved to redo.
        #expect(manager.undoStack.count == 2)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R3-06: remote weak metadata-fallback identity refuses even a same-size in-place edit undo")
    func remoteMetadataFallbackRefusesSameSizeInPlaceEditUndo() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let provider = IdentityStrippingProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/fallback-edit.txt")

        try await manager.performCreateFile(at: note, contents: Data("111111".utf8))
        #expect(trackedIdentity(of: manager.undoStack.last) == "meta:regularFile:6:-")
        #expect(manager.undoStack.last?.createFileIdentityStrength == .weak)

        // Same-size edit that keeps size and (nil) mtime metadata unchanged, so the old R2 fallback
        // token would have been identical ("meta:regularFile:6:-"). R3-06 must still refuse: the
        // weak token cannot distinguish an in-place edit from a same-size external replacement.
        let edit1 = Data("222222".utf8)
        inner.seedFile(host: "mock", path: "/docs/fallback-edit.txt", data: edit1, modifiedAt: nil)
        let probedAfterEdit = try await router.probeItem(at: note)
        let identityAfterEdit = probedAfterEdit.flatMap {
            UndoTransactionManager.effectiveIdentity(for: $0, uri: note)
        }
        #expect(identityAfterEdit == "meta:regularFile:6:-")

        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoError.unverifiableFileIdentity for a same-size weak edit")
        } catch let error as UndoError {
            guard case .unverifiableFileIdentity(let uri, _) = error else {
                Issue.record("Unexpected UndoError: \(error)")
                return
            }
            #expect(uri == note)
            #expect(error.localizedDescription.contains("身份"))
            #expect(error.localizedDescription.contains("人工确认"))
        } catch {
            Issue.record("Expected UndoError.unverifiableFileIdentity, got \(error)")
        }

        // Nothing was snapshotted or deleted; the edit is intact and the transaction is restored.
        #expect(inner.hasNode(host: "mock", path: "/docs/fallback-edit.txt"))
        #expect(inner.fileData(host: "mock", path: "/docs/fallback-edit.txt") == edit1)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(trackedIdentity(of: manager.undoStack.last) == "meta:regularFile:6:-")
        #expect(manager.undoStack.last?.createFileIdentityStrength == .weak)
    }

    // MARK: - R2-04: Snapshot dual length validation

    @Test("R2-04: remote snapshot refuses conflicting metadata vs reader length and leaves the remote untouched")
    func remoteSnapshotDeclaredLengthConflictAbortsBeforeWriting() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let provider = MetadataSizeOverrideProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/note.bin")

        try await manager.performCreateFile(at: note, contents: Data("initial".utf8))
        let writersAfterCreate = inner.writeRecordCount()

        // In-place edit: 80 actual bytes; metadata now claims 100; the reader declares 80.
        let edited = AuditTestSupport.deterministicData(count: 80, seed: 101)
        inner.seedFile(host: "mock", path: "/docs/note.bin", data: edited)
        provider.setSizeOverride(host: "mock", path: "/docs/note.bin", size: 100)

        do {
            _ = try await manager.undo()
            Issue.record("Expected undo to abort when metadata size (100) conflicts with reader total (80)")
        } catch {
            #expect(error.localizedDescription.contains("不一致") || error.localizedDescription.contains("长度"))
        }

        // No remote list/delete/write happened; the remote file is untouched and no snapshot leaked.
        #expect(inner.hasNode(host: "mock", path: "/docs/note.bin"))
        #expect(inner.fileData(host: "mock", path: "/docs/note.bin") == edited)
        #expect(inner.writeRecordCount() == writersAfterCreate)
        #expect(inner.deleteCalls().isEmpty)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-04: remote snapshot aborts and removes a partial snapshot when actual bytes fall short")
    func remoteSnapshotActualLengthMismatchCleansPartialSnapshot() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let provider = MetadataSizeOverrideProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/note.bin")

        try await manager.performCreateFile(at: note, contents: Data("initial".utf8))

        // Metadata and reader BOTH declare 100 bytes, but the stream yields only 80: the post-loop
        // actual-length validation must fire and the partial snapshot must be removed.
        let actual = AuditTestSupport.deterministicData(count: 80, seed: 103)
        inner.seedFile(host: "mock", path: "/docs/note.bin", data: actual)
        provider.setSizeOverride(host: "mock", path: "/docs/note.bin", size: 100)
        inner.setReadConfig(host: "mock", path: "/docs/note.bin", AuditReadStream.Config(declaredTotalBytes: 100))

        do {
            _ = try await manager.undo()
            Issue.record("Expected undo to abort when only 80 of the declared 100 bytes arrived")
        } catch {
            #expect(error.localizedDescription.contains("长度") || error.localizedDescription.contains("不一致") || error.localizedDescription.contains("不完整"))
        }

        #expect(inner.hasNode(host: "mock", path: "/docs/note.bin"))
        #expect(inner.fileData(host: "mock", path: "/docs/note.bin") == actual)
        #expect(inner.deleteCalls().isEmpty)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)

        // Retrying after the transient size problem is fixed still preserves the edits.
        inner.setReadConfig(host: "mock", path: "/docs/note.bin", AuditReadStream.Config())
        provider.setSizeOverride(host: "mock", path: "/docs/note.bin", size: Int64(actual.count))
        _ = try await manager.undo()
        #expect(!inner.hasNode(host: "mock", path: "/docs/note.bin"))
        #expect(snapshotFiles().count == 1)
        _ = try await manager.redo()
        #expect(inner.fileData(host: "mock", path: "/docs/note.bin") == actual)
        #expect(snapshotFiles().isEmpty)
    }

    // MARK: - R2-08: S3 directory identity + rollback errors

    @Test("R2-08: S3 two-directory swap rename swaps content and survives undo/redo with no leftovers")
    func s3TwoDirectorySwapBatchRenameUndoRedo() async throws {
        let (router, provider) = makeS3Router()
        let manager = makeManager(router: router)
        provider.seedDirectory("/a/")
        provider.seedObject("/a/x.txt", data: Data("A-X".utf8))
        provider.seedDirectory("/b/")
        provider.seedObject("/b/y.txt", data: Data("B-Y".utf8))

        try await manager.performBatchRename(pairs: [
            RenamePair(from: s3URI("/a/"), to: s3URI("/b/")),
            RenamePair(from: s3URI("/b/"), to: s3URI("/a/"))
        ])

        #expect(provider.objectData("/b/x.txt") == Data("A-X".utf8))
        #expect(provider.objectData("/a/y.txt") == Data("B-Y".utf8))
        #expect(provider.objectData("/a/x.txt") == nil)
        #expect(provider.objectData("/b/y.txt") == nil)
        #expect(provider.keys() == ["/a/", "/a/y.txt", "/b/", "/b/x.txt"])
        #expect(provider.stageLeftovers().isEmpty)

        _ = try await manager.undo()
        #expect(provider.objectData("/a/x.txt") == Data("A-X".utf8))
        #expect(provider.objectData("/b/y.txt") == Data("B-Y".utf8))
        #expect(provider.keys() == ["/a/", "/a/x.txt", "/b/", "/b/y.txt"])
        #expect(provider.stageLeftovers().isEmpty)

        _ = try await manager.redo()
        #expect(provider.objectData("/b/x.txt") == Data("A-X".utf8))
        #expect(provider.objectData("/a/y.txt") == Data("B-Y".utf8))
        #expect(provider.keys() == ["/a/", "/a/y.txt", "/b/", "/b/x.txt"])
        #expect(provider.stageLeftovers().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-08: S3 object foo and prefix foo/ rename together without colliding")
    func s3SameNameObjectAndPrefixRenameTogether() async throws {
        let (router, provider) = makeS3Router()
        let manager = makeManager(router: router)
        provider.seedObject("/foo", data: Data("OBJECT-FOO".utf8))
        provider.seedDirectory("/foo/")
        provider.seedObject("/foo/inner.txt", data: Data("PREFIX-INNER".utf8))

        try await manager.performBatchRename(pairs: [
            RenamePair(from: s3URI("/foo"), to: s3URI("/bar")),
            RenamePair(from: s3URI("/foo/"), to: s3URI("/bar/"))
        ])

        #expect(provider.objectData("/bar") == Data("OBJECT-FOO".utf8))
        #expect(provider.objectData("/bar/inner.txt") == Data("PREFIX-INNER".utf8))
        #expect(!provider.hasObject("/foo"))
        #expect(!provider.hasPrefix("/foo/"))
        #expect(provider.keys() == ["/bar", "/bar/", "/bar/inner.txt"])
        #expect(provider.stageLeftovers().isEmpty)

        _ = try await manager.undo()
        #expect(provider.objectData("/foo") == Data("OBJECT-FOO".utf8))
        #expect(provider.objectData("/foo/inner.txt") == Data("PREFIX-INNER".utf8))
        #expect(provider.keys() == ["/foo", "/foo/", "/foo/inner.txt"])
        #expect(provider.stageLeftovers().isEmpty)

        _ = try await manager.redo()
        #expect(provider.objectData("/bar") == Data("OBJECT-FOO".utf8))
        #expect(provider.objectData("/bar/inner.txt") == Data("PREFIX-INNER".utf8))
        #expect(provider.keys() == ["/bar", "/bar/", "/bar/inner.txt"])
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R2-08: S3 single-object rename fast path leaves a same-named prefix untouched")
    func s3SingleObjectRenameLeavesSameNamePrefixAlone() async throws {
        let (router, provider) = makeS3Router()
        let manager = makeManager(router: router)
        provider.seedObject("/foo", data: Data("OBJECT-FOO".utf8))
        provider.seedDirectory("/foo/")
        provider.seedObject("/foo/inner.txt", data: Data("PREFIX-INNER".utf8))

        try await manager.performRename(from: s3URI("/foo"), to: s3URI("/bar"))
        #expect(provider.objectData("/bar") == Data("OBJECT-FOO".utf8))
        #expect(provider.objectData("/foo/inner.txt") == Data("PREFIX-INNER".utf8))
        #expect(!provider.hasObject("/foo"))
        #expect(provider.keys() == ["/bar", "/foo/", "/foo/inner.txt"])

        _ = try await manager.undo()
        #expect(provider.objectData("/foo") == Data("OBJECT-FOO".utf8))
        #expect(provider.objectData("/foo/inner.txt") == Data("PREFIX-INNER".utf8))
        #expect(provider.keys() == ["/foo", "/foo/", "/foo/inner.txt"])

        _ = try await manager.redo()
        #expect(provider.objectData("/bar") == Data("OBJECT-FOO".utf8))
        #expect(provider.objectData("/foo/inner.txt") == Data("PREFIX-INNER".utf8))
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R2-08: S3 directory move undo/redo works through the single-pair fast path")
    func s3DirectoryMoveUndoRedo() async throws {
        let (router, provider) = makeS3Router()
        let manager = makeManager(router: router)
        provider.seedDirectory("/src/")
        provider.seedObject("/src/a.txt", data: Data("A".utf8))
        provider.seedObject("/src/sub/b.txt", data: Data("B".utf8))

        try await manager.performMove(pairs: [RenamePair(from: s3URI("/src/"), to: s3URI("/dst/"))])
        #expect(provider.objectData("/dst/a.txt") == Data("A".utf8))
        #expect(provider.objectData("/dst/sub/b.txt") == Data("B".utf8))
        #expect(!provider.hasPrefix("/src/"))
        #expect(provider.stageLeftovers().isEmpty)

        _ = try await manager.undo()
        #expect(provider.objectData("/src/a.txt") == Data("A".utf8))
        #expect(provider.objectData("/src/sub/b.txt") == Data("B".utf8))
        #expect(!provider.hasPrefix("/dst/"))
        #expect(provider.stageLeftovers().isEmpty)

        _ = try await manager.redo()
        #expect(provider.objectData("/dst/a.txt") == Data("A".utf8))
        #expect(provider.objectData("/dst/sub/b.txt") == Data("B".utf8))
        #expect(!provider.hasPrefix("/src/"))

        // Nested directory move (same parent prefix).
        provider.seedDirectory("/docs/old/")
        provider.seedObject("/docs/old/file.txt", data: Data("NESTED".utf8))
        try await manager.performMove(pairs: [RenamePair(from: s3URI("/docs/old/"), to: s3URI("/docs/new/"))])
        #expect(provider.objectData("/docs/new/file.txt") == Data("NESTED".utf8))
        #expect(!provider.hasPrefix("/docs/old/"))
        _ = try await manager.undo()
        #expect(provider.objectData("/docs/old/file.txt") == Data("NESTED".utf8))
        #expect(!provider.hasPrefix("/docs/new/"))
        _ = try await manager.redo()
        #expect(provider.objectData("/docs/new/file.txt") == Data("NESTED".utf8))
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R2-08: S3 phase-1 failure rolls back fully and rethrows the original error")
    func s3Phase1FailureRollsBackAndRethrowsOriginal() async throws {
        let (router, provider) = makeS3Router()
        provider.seedDirectory("/a/")
        provider.seedObject("/a/a.txt", data: Data("AAA".utf8))
        provider.seedDirectory("/b/")
        provider.seedObject("/b/b.txt", data: Data("BBB".utf8))
        provider.setMoveError { from, to in
            if from.path == "/b/", to.path.contains(".folio-stage-") {
                return .remoteError("injected phase-1 failure")
            }
            return nil
        }
        do {
            try await AtomicBatchMover.execute(pairs: [
                RenamePair(from: s3URI("/a/"), to: s3URI("/c/")),
                RenamePair(from: s3URI("/b/"), to: s3URI("/d/"))
            ], router: router)
            Issue.record("Expected phase-1 staging failure")
        } catch {
            // Rollback succeeded: the original error is rethrown unchanged.
            #expect(!(error is AtomicBatchRollbackError))
            #expect(error.localizedDescription.contains("injected phase-1 failure"))
        }
        #expect(provider.objectData("/a/a.txt") == Data("AAA".utf8))
        #expect(provider.objectData("/b/b.txt") == Data("BBB".utf8))
        #expect(!provider.hasPrefix("/c/"))
        #expect(!provider.hasPrefix("/d/"))
        #expect(provider.stageLeftovers().isEmpty)
        #expect(provider.keys() == ["/a/", "/a/a.txt", "/b/", "/b/b.txt"])
    }

    @Test("R2-08: S3 phase-2 failure rolls back fully and rethrows the original error")
    func s3Phase2FailureRollsBackAndRethrowsOriginal() async throws {
        let (router, provider) = makeS3Router()
        provider.seedDirectory("/a/")
        provider.seedObject("/a/a.txt", data: Data("AAA".utf8))
        provider.seedDirectory("/b/")
        provider.seedObject("/b/b.txt", data: Data("BBB".utf8))
        provider.setMoveError { _, to in
            if to.path == "/d/" {
                return .remoteError("injected phase-2 failure")
            }
            return nil
        }
        do {
            try await AtomicBatchMover.execute(pairs: [
                RenamePair(from: s3URI("/a/"), to: s3URI("/c/")),
                RenamePair(from: s3URI("/b/"), to: s3URI("/d/"))
            ], router: router)
            Issue.record("Expected phase-2 finalize failure")
        } catch {
            #expect(!(error is AtomicBatchRollbackError))
            #expect(error.localizedDescription.contains("injected phase-2 failure"))
        }
        #expect(provider.objectData("/a/a.txt") == Data("AAA".utf8))
        #expect(provider.objectData("/b/b.txt") == Data("BBB".utf8))
        #expect(!provider.hasPrefix("/c/"))
        #expect(!provider.hasPrefix("/d/"))
        #expect(provider.stageLeftovers().isEmpty)
        #expect(provider.keys() == ["/a/", "/a/a.txt", "/b/", "/b/b.txt"])
    }

    @Test("R2-08: S3 phase-1 rollback failure surfaces AtomicBatchRollbackError with both failures")
    func s3Phase1RollbackFailureSurfacesCombinedError() async throws {
        let (router, provider) = makeS3Router()
        provider.seedDirectory("/a/")
        provider.seedObject("/a/a.txt", data: Data("AAA".utf8))
        provider.seedDirectory("/b/")
        provider.seedObject("/b/b.txt", data: Data("BBB".utf8))
        provider.setMoveError { from, to in
            if from.path == "/b/", to.path.contains(".folio-stage-") {
                return .remoteError("injected phase-1 failure")
            }
            if to.path == "/a/" {
                return .remoteError("injected phase-1 rollback failure")
            }
            return nil
        }
        do {
            try await AtomicBatchMover.execute(pairs: [
                RenamePair(from: s3URI("/a/"), to: s3URI("/c/")),
                RenamePair(from: s3URI("/b/"), to: s3URI("/d/"))
            ], router: router)
            Issue.record("Expected phase-1 failure with failed rollback")
        } catch let error as AtomicBatchRollbackError {
            #expect(error.originalDescription.contains("injected phase-1 failure"))
            #expect(error.rollbackFailures.count == 1)
            #expect(error.rollbackFailures.first?.contains("injected phase-1 rollback failure") == true)
            let description = try #require(error.errorDescription)
            #expect(description.contains("injected phase-1 failure"))
            #expect(description.contains("injected phase-1 rollback failure"))
            #expect(description.contains("回滚"))
        } catch {
            Issue.record("Expected AtomicBatchRollbackError, got \(error)")
        }
        // /b/ was never moved; /a/'s content is stranded at the staging prefix because rollback failed.
        #expect(provider.objectData("/b/b.txt") == Data("BBB".utf8))
        #expect(!provider.hasPrefix("/c/"))
        #expect(!provider.hasPrefix("/d/"))
        #expect(!provider.hasPrefix("/a/"))
        // The un-rolled-back staging prefix (marker + a.txt) is deliberately left in place.
        #expect(provider.stageLeftovers().contains { $0.hasSuffix("/a.txt") })
    }

    @Test("R2-08: S3 phase-2 rollback failure surfaces AtomicBatchRollbackError with both failures")
    func s3Phase2RollbackFailureSurfacesCombinedError() async throws {
        let (router, provider) = makeS3Router()
        provider.seedDirectory("/a/")
        provider.seedObject("/a/a.txt", data: Data("AAA".utf8))
        provider.seedDirectory("/b/")
        provider.seedObject("/b/b.txt", data: Data("BBB".utf8))
        provider.setMoveError { from, to in
            if to.path == "/d/" {
                return .remoteError("injected phase-2 failure")
            }
            if from.path == "/c/" {
                return .remoteError("injected phase-2 rollback failure")
            }
            return nil
        }
        do {
            try await AtomicBatchMover.execute(pairs: [
                RenamePair(from: s3URI("/a/"), to: s3URI("/c/")),
                RenamePair(from: s3URI("/b/"), to: s3URI("/d/"))
            ], router: router)
            Issue.record("Expected phase-2 failure with failed rollback")
        } catch let error as AtomicBatchRollbackError {
            #expect(error.originalDescription.contains("injected phase-2 failure"))
            // First rollback move (/c/ -> temp) failed, then the temp -> /a/ continuation also
            // failed because the temp no longer exists: both are reported, none swallowed.
            #expect(error.rollbackFailures.count == 2)
            #expect(error.rollbackFailures.contains { $0.contains("injected phase-2 rollback failure") })
            let description = try #require(error.errorDescription)
            #expect(description.contains("injected phase-2 failure"))
            #expect(description.contains("injected phase-2 rollback failure"))
            #expect(description.contains("回滚"))
        } catch {
            Issue.record("Expected AtomicBatchRollbackError, got \(error)")
        }
        // /b/ was restored; /a/'s content is stranded at /c/ because rollback of /c/ failed.
        #expect(provider.objectData("/b/b.txt") == Data("BBB".utf8))
        #expect(provider.objectData("/c/a.txt") == Data("AAA".utf8))
        #expect(!provider.hasPrefix("/a/"))
        #expect(!provider.hasPrefix("/d/"))
        #expect(provider.stageLeftovers().isEmpty)
    }

    // MARK: - R2-18: Removed empty source directories

    @Test("R2-18: undo recreates removed empty dirs and redo removes them again")
    func removedEmptyDirectoriesOnlyUndoRedo() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let folder = try makeLocalDir("empty-only/folder")
        try FileManager.default.removeItem(at: localURL("empty-only/folder"))
        #expect(!isLocalDirectory("empty-only/folder"))

        manager.record(.move(pairs: [], removedEmptyDirectories: [folder]))
        #expect(manager.undoStack.last?.title == "移动 1 个空文件夹")

        _ = try await manager.undo()
        #expect(isLocalDirectory("empty-only/folder"))
        #expect(manager.undoStack.isEmpty)
        #expect(manager.redoStack.count == 1)

        _ = try await manager.redo()
        #expect(!FileManager.default.fileExists(atPath: localURL("empty-only/folder").path))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-18: nested removed empty dirs are recreated parent-first and removed deepest-first")
    func nestedRemovedEmptyDirectoriesUndoRedo() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let outer = try makeLocalDir("nested-removed/outer")
        let inner = try makeLocalDir("nested-removed/outer/inner")
        try FileManager.default.removeItem(at: localURL("nested-removed/outer/inner"))
        try FileManager.default.removeItem(at: localURL("nested-removed/outer"))

        // Deliberately recorded child-first: the manager must order creation/removal itself.
        manager.record(.move(pairs: [], removedEmptyDirectories: [inner, outer]))

        _ = try await manager.undo()
        #expect(isLocalDirectory("nested-removed/outer"))
        #expect(isLocalDirectory("nested-removed/outer/inner"))

        _ = try await manager.redo()
        #expect(!FileManager.default.fileExists(atPath: localURL("nested-removed/outer").path))
        #expect(!FileManager.default.fileExists(atPath: localURL("nested-removed/outer/inner").path))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-18: mixed moved pairs and removed empty dirs restore both on undo and remove both on redo")
    func mixedPairsAndRemovedEmptyDirectoriesUndoRedo() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let srcFile = try writeLocal("merge/src/a.txt", data: Data("A".utf8))
        let srcEmpty = try makeLocalDir("merge/src/empty")
        let srcRoot = try makeLocalDir("merge/src")
        let dstDir = try makeLocalDir("merge/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: srcEmpty)
        try await router.removeEmptyDirectory(at: srcRoot)
        #expect(!FileManager.default.fileExists(atPath: srcRoot.path))
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [srcEmpty, srcRoot]))

        _ = try await manager.undo()
        #expect(localData("merge/src/a.txt") == Data("A".utf8))
        #expect(localData("merge/dst/a.txt") == nil)
        #expect(isLocalDirectory("merge/src"))
        #expect(isLocalDirectory("merge/src/empty"))
        #expect(manager.undoStack.isEmpty)
        #expect(manager.redoStack.count == 1)

        _ = try await manager.redo()
        #expect(localData("merge/dst/a.txt") == Data("A".utf8))
        #expect(!FileManager.default.fileExists(atPath: srcFile.path))
        #expect(!FileManager.default.fileExists(atPath: srcEmpty.path))
        #expect(!FileManager.default.fileExists(atPath: srcRoot.path))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-18: redo keeps a new file placed in a removed empty dir and removes the other empty dirs")
    func redoKeepsNewFileInsideRemovedEmptyDirectory() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let srcFile = try writeLocal("merge-new/src/a.txt", data: Data("A".utf8))
        let empty1 = try makeLocalDir("merge-new/src/empty1")
        let empty2 = try makeLocalDir("merge-new/src/empty2")
        let srcRoot = try makeLocalDir("merge-new/src")
        let dstDir = try makeLocalDir("merge-new/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: empty1)
        try await router.removeEmptyDirectory(at: empty2)
        try await router.removeEmptyDirectory(at: srcRoot)
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [empty1, empty2, srcRoot]))

        _ = try await manager.undo()
        #expect(localData("merge-new/src/a.txt") == Data("A".utf8))
        #expect(isLocalDirectory("merge-new/src/empty1"))
        #expect(isLocalDirectory("merge-new/src/empty2"))

        // New content appears in one of the recreated empty directories before redo.
        try writeLocal("merge-new/src/empty1/new.txt", data: Data("NEW-CONTENT".utf8))

        _ = try await manager.redo()
        // Files were moved; the non-empty dir (and its ancestor) is kept, the truly empty one removed.
        #expect(localData("merge-new/dst/a.txt") == Data("A".utf8))
        #expect(!FileManager.default.fileExists(atPath: srcFile.path))
        #expect(localData("merge-new/src/empty1/new.txt") == Data("NEW-CONTENT".utf8))
        #expect(isLocalDirectory("merge-new/src/empty1"))
        #expect(isLocalDirectory("merge-new/src"))
        #expect(!FileManager.default.fileExists(atPath: empty2.path))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-18: undo conflicts when a removed empty dir path is now occupied by a file")
    func undoConflictWhenRemovedDirectoryOccupiedByFile() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let srcFile = try writeLocal("merge-conflict/src/a.txt", data: Data("A".utf8))
        let srcEmpty = try makeLocalDir("merge-conflict/src/empty")
        let srcRoot = try makeLocalDir("merge-conflict/src")
        let dstDir = try makeLocalDir("merge-conflict/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: srcEmpty)
        try await router.removeEmptyDirectory(at: srcRoot)
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [srcEmpty, srcRoot]))

        // An unrelated file now occupies the removed empty dir's original path.
        try makeLocalDir("merge-conflict/src")
        try writeLocal("merge-conflict/src/empty", data: Data("BLOCKER".utf8))

        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when the removed empty dir path is occupied by a file")
        } catch {
            let message = expectUndoConflict(error)
            #expect(message?.contains("空文件夹") == true)
            #expect(message?.contains("已被文件占用") == true)
        }

        // Nothing was moved or deleted; the transaction is restored onto the undo stack.
        #expect(localData("merge-conflict/dst/a.txt") == Data("A".utf8))
        #expect(!FileManager.default.fileExists(atPath: srcFile.path))
        #expect(localData("merge-conflict/src/empty") == Data("BLOCKER".utf8))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)

        // Once the blocker is gone the same transaction can be undone successfully.
        try FileManager.default.removeItem(at: localURL("merge-conflict/src/empty"))
        _ = try await manager.undo()
        #expect(localData("merge-conflict/src/a.txt") == Data("A".utf8))
        #expect(!FileManager.default.fileExists(atPath: dstFile.path))
        #expect(isLocalDirectory("merge-conflict/src/empty"))
        #expect(manager.undoStack.isEmpty)
    }

    @Test("R2-18: redo conflicts before moving files when a removed empty dir path became a file")
    func redoConflictWhenRemovedDirectoryPathOccupiedByFile() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let srcFile = try writeLocal("redo-conflict/src/a.txt", data: Data("A".utf8))
        let empty1 = try makeLocalDir("redo-conflict/src/empty1")
        let empty2 = try makeLocalDir("redo-conflict/src/empty2")
        let srcRoot = try makeLocalDir("redo-conflict/src")
        let dstDir = try makeLocalDir("redo-conflict/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: empty1)
        try await router.removeEmptyDirectory(at: empty2)
        try await router.removeEmptyDirectory(at: srcRoot)
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [empty1, empty2, srcRoot]))

        _ = try await manager.undo()
        #expect(localData("redo-conflict/src/a.txt") == Data("A".utf8))
        #expect(isLocalDirectory("redo-conflict/src/empty2"))

        // Replace one recreated empty folder with a regular file before redo.
        try FileManager.default.removeItem(at: empty2.localFileURL!)
        try writeLocal("redo-conflict/src/empty2", data: Data("BLOCKER".utf8))

        do {
            _ = try await manager.redo()
            Issue.record("Expected redoConflict when a removed empty dir path is occupied by a file")
        } catch {
            let message = expectUndoConflict(error)
            #expect(message?.contains("已被文件占用") == true)
        }

        // Validation ran before the mover: the source file was not moved and nothing was removed.
        #expect(localData("redo-conflict/src/a.txt") == Data("A".utf8))
        #expect(!FileManager.default.fileExists(atPath: dstFile.path))
        #expect(localData("redo-conflict/src/empty2") == Data("BLOCKER".utf8))
        #expect(isLocalDirectory("redo-conflict/src/empty1"))
        #expect(manager.redoStack.count == 1)
        #expect(manager.undoStack.isEmpty)

        // Remove the blocker; redo now succeeds, removing the remaining empty dir.
        try FileManager.default.removeItem(at: localURL("redo-conflict/src/empty2"))
        _ = try await manager.redo()
        #expect(localData("redo-conflict/dst/a.txt") == Data("A".utf8))
        #expect(!FileManager.default.fileExists(atPath: srcFile.path))
        #expect(!FileManager.default.fileExists(atPath: empty1.path))
        #expect(!FileManager.default.fileExists(atPath: srcRoot.path))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R2-18: removedEmptyDirectories Codable stays compatible with old and new transactions")
    func removedEmptyDirectoriesCodableCompatibility() throws {
        // A transaction recorded without removed dirs omits the field entirely (old payload shape).
        let legacy = UndoTransaction(
            title: "旧移动",
            operation: .move(pairs: [RenamePair(from: localURI("a"), to: localURI("b"))])
        )
        let legacyData = try JSONEncoder().encode(legacy)
        #expect(!String(decoding: legacyData, as: UTF8.self).contains("removedEmptyDirectories"))
        let decodedLegacy = try JSONDecoder().decode(UndoTransaction.self, from: legacyData)
        #expect(decodedLegacy.removedEmptyDirectories.isEmpty)
        #expect(decodedLegacy.operation == legacy.operation)

        // An old payload that never had the key at all also decodes with [].
        var object = try #require(try JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        object.removeValue(forKey: "removedEmptyDirectories")
        let oldData = try JSONSerialization.data(withJSONObject: object)
        let decodedOld = try JSONDecoder().decode(UndoTransaction.self, from: oldData)
        #expect(decodedOld.removedEmptyDirectories.isEmpty)
        #expect(decodedOld.operation == legacy.operation)

        // New transactions with removed dirs round-trip the field.
        let dirs = [localURI("x/empty"), localURI("x")]
        let tx = UndoTransaction.move(pairs: [], removedEmptyDirectories: dirs)
        let data = try JSONEncoder().encode(tx)
        #expect(String(decoding: data, as: UTF8.self).contains("removedEmptyDirectories"))
        let decoded = try JSONDecoder().decode(UndoTransaction.self, from: data)
        #expect(decoded.id == tx.id)
        #expect(decoded.title == tx.title)
        #expect(decoded.operation == tx.operation)
        #expect(decoded.removedEmptyDirectories == dirs)
    }
}

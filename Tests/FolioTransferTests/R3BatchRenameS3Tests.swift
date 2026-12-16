import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - R3-10: S3 object/prefix collision identity for batch rename
//
// S3 has no real directories: `foo` (a regular object) and `foo/` (a virtual folder prefix) can
// coexist in the same bucket and are distinct siblings even though both display the name `foo`.
// Batch rename must therefore include the object-vs-prefix category in its collision identity while
// keeping every other provider's historical name-only identity (a file and a folder with the same
// name still collide on local/other file systems).
//
// These tests drive the real `BatchRenameEngine` + `AtomicBatchMover` + `UndoTransactionManager`
// against a stateful S3-semantics mock registered on an isolated `VFSRouter`:
//   * exact-key store: objects have no trailing slash, folder markers end in `/`;
//   * `move` handles objects and prefixes independently (a prefix move never touches a same-named
//     object, and an object move never touches a same-named prefix);
//   * `openWriteStream(exclusive:)` and `copy` reject an existing exact key.

// MARK: - Mock Write Stream

final class R3S3BatchRenameWriteStream: FileWriteStream, @unchecked Sendable {
    private let provider: R3S3BatchRenameMockProvider
    private let uri: FileURI
    private let exclusive: Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var state = 0 // 0 = open, 1 = committed, 2 = aborted

    init(provider: R3S3BatchRenameMockProvider, uri: FileURI, exclusive: Bool) {
        self.provider = provider
        self.uri = uri
        self.exclusive = exclusive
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
        // Exclusive writes re-check at commit (the provider rejected existing keys at open time too).
        try provider.commitWrite(uri: uri, data: payload, exclusive: exclusive)
    }

    func abort() async {
        lock.withLock {
            if state == 0 { state = 2 }
        }
    }
}

// MARK: - Stateful S3-Semantics Mock Provider

final class R3S3BatchRenameMockProvider: FileSystemProvider, @unchecked Sendable {
    struct Node {
        var kind: FileKind
        var data: Data?
        var identity: String
        var modifiedAt: Date
    }

    let scheme: FileScheme = .s3
    let capabilities: ProviderCapabilities = .remoteFull

    private let lock = NSLock()
    /// Exact S3 keys: objects have no trailing `/`, folder markers end in `/`. Root `/` is implicit.
    private var nodes: [String: Node] = [:]
    private var recordedMoves: [(from: String, to: String)] = []

    // MARK: Key Helpers

    /// Normalizes a path to a leading `/` with collapsed `//`, PRESERVING any trailing `/` so
    /// `foo` and `foo/` remain different keys.
    static func normalize(_ path: String) -> String {
        var p = path.isEmpty ? "/" : path
        if !p.hasPrefix("/") { p = "/" + p }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        return p
    }

    private static func isFolderPath(_ path: String) -> Bool {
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

    private func ensureParentMarkersLocked(_ path: String) {
        var dir = Self.parent(of: path)
        while dir != "/" {
            if nodes[dir] == nil {
                nodes[dir] = Node(kind: .folder, data: nil, identity: UUID().uuidString, modifiedAt: Date())
            }
            dir = Self.parent(of: dir)
        }
    }

    /// True when the folder prefix exists either as an explicit marker key or via any descendant.
    /// A same-named object `foo` is NOT a descendant of `foo/` and never makes the prefix exist.
    private static func prefixExistsLocked(_ path: String, nodes: [String: Node]) -> Bool {
        if nodes[path] != nil { return true }
        return nodes.keys.contains { $0.hasPrefix(path) }
    }

    // MARK: Seeding / Inspection

    /// Seeds a regular object at an exact key (no trailing slash).
    func seedObject(_ path: String, content: String) {
        let key = Self.normalize(path)
        precondition(!key.hasSuffix("/"), "seedObject expects an object key without a trailing slash")
        lock.withLock {
            ensureParentMarkersLocked(key)
            nodes[key] = Node(
                kind: .regularFile,
                data: Data(content.utf8),
                identity: UUID().uuidString,
                modifiedAt: Date()
            )
        }
    }

    /// Seeds an explicit folder marker key ending in `/` (plus any parent markers).
    func seedDirectory(_ path: String) {
        var key = Self.normalize(path)
        if !key.hasSuffix("/") { key += "/" }
        guard key != "/" else { return }
        lock.withLock {
            ensureParentMarkersLocked(key)
            if nodes[key] == nil {
                nodes[key] = Node(kind: .folder, data: nil, identity: UUID().uuidString, modifiedAt: Date())
            }
        }
    }

    /// Every stored key (objects and folder markers), sorted.
    func keys() -> [String] {
        lock.withLock { nodes.keys.sorted() }
    }

    func hasObject(_ path: String) -> Bool {
        let key = Self.normalize(path)
        return lock.withLock { !key.hasSuffix("/") && nodes[key] != nil }
    }

    func objectData(_ path: String) -> Data? {
        let key = Self.normalize(path)
        return lock.withLock { nodes[key]?.data }
    }

    /// True when the folder prefix exists (marker or any descendant key). A same-named object is
    /// not part of the prefix.
    func hasPrefix(_ path: String) -> Bool {
        var key = Self.normalize(path)
        if key != "/" && !key.hasSuffix("/") { key += "/" }
        return lock.withLock { Self.prefixExistsLocked(key, nodes: nodes) }
    }

    /// Any staging key left behind by `AtomicBatchMover` / `VFSRouter`.
    func leftoverKeys() -> [String] {
        keys().filter { $0.contains(".folio-stage-") || $0.contains(".folio-transfer-tmp-") }
    }

    func moveCalls() -> [(from: String, to: String)] {
        lock.withLock { recordedMoves }
    }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let path = Self.normalize(uri.path)
        let host = uri.host ?? ""
        var children: [FileItem] = []
        var failure: VFSError?

        lock.withLock {
            if !Self.isFolderPath(path) {
                if nodes[path] != nil, nodes[path]?.kind.isPhysicalDirectory == false {
                    failure = .notADirectory(uri)
                } else if nodes[path] == nil {
                    failure = .notFound(uri)
                }
            } else if path != "/" && !Self.prefixExistsLocked(path, nodes: nodes) {
                failure = .notFound(uri)
            }

            guard failure == nil, Self.isFolderPath(path) else { return }
            var seenFolders: Set<String> = []
            for key in nodes.keys.sorted() where key != path && key.hasPrefix(path) {
                let suffix = String(key.dropFirst(path.count))
                if suffix.isEmpty { continue }
                if let slash = suffix.firstIndex(of: "/") {
                    let segment = String(suffix[..<slash])
                    if segment.isEmpty { continue }
                    let folderPath = path + segment + "/"
                    if seenFolders.insert(folderPath).inserted {
                        children.append(FileItem(
                            uri: FileURI.remote(scheme: .s3, host: host, path: folderPath),
                            name: segment,
                            kind: .folder,
                            fileIdentity: "s3-dir:\(folderPath)",
                            fileIdentityStrength: .weak
                        ))
                    }
                } else {
                    guard let node = nodes[key], !node.kind.isPhysicalDirectory else { continue }
                    children.append(FileItem(
                        uri: FileURI.remote(scheme: .s3, host: host, path: key),
                        name: suffix,
                        kind: .regularFile,
                        size: Int64(node.data?.count ?? 0),
                        modifiedAt: node.modifiedAt,
                        fileIdentity: "s3:\(node.identity)",
                        fileIdentityStrength: .strong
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

    /// Exact-key metadata: `s3://bucket/foo` looks up the object `foo` only; `s3://bucket/foo/`
    /// looks up the prefix `foo/` (marker or descendants) only.
    func metadata(for uri: FileURI) async throws -> FileItem {
        let path = Self.normalize(uri.path)
        let host = uri.host ?? ""
        return try lock.withLock {
            if path == "/" {
                return FileItem(
                    uri: FileURI.remote(scheme: .s3, host: host, path: "/"),
                    name: "/",
                    kind: .folder,
                    fileIdentity: "s3-root",
                    fileIdentityStrength: .weak
                )
            }
            if Self.isFolderPath(path) {
                guard Self.prefixExistsLocked(path, nodes: nodes) else {
                    throw VFSError.notFound(uri)
                }
                let name = (String(path.dropLast()) as NSString).lastPathComponent
                return FileItem(
                    uri: FileURI.remote(scheme: .s3, host: host, path: path),
                    name: name,
                    kind: .folder,
                    fileIdentity: "s3-dir:\(path)",
                    fileIdentityStrength: .weak
                )
            }
            guard let node = nodes[path], !node.kind.isPhysicalDirectory else {
                throw VFSError.notFound(uri)
            }
            let name = (path as NSString).lastPathComponent
            return FileItem(
                uri: FileURI.remote(scheme: .s3, host: host, path: path),
                name: name,
                kind: .regularFile,
                size: Int64(node.data?.count ?? 0),
                modifiedAt: node.modifiedAt,
                fileIdentity: "s3:\(node.identity)",
                fileIdentityStrength: .strong
            )
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let path = Self.normalize(uri.path)
        let data: Data = try lock.withLock {
            guard !Self.isFolderPath(path), let node = nodes[path], let data = node.data else {
                throw VFSError.notFound(uri)
            }
            return data
        }
        return MemoryFileReadStream(data: data)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        try await openWriteStream(at: uri, expectedSize: expectedSize, exclusive: false)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream {
        let path = Self.normalize(uri.path)
        if exclusive {
            let exists = lock.withLock {
                Self.isFolderPath(path)
                    ? Self.prefixExistsLocked(path, nodes: nodes)
                    : nodes[path] != nil
            }
            if exists { throw VFSError.alreadyExists(uri) }
        }
        return R3S3BatchRenameWriteStream(provider: self, uri: uri, exclusive: exclusive)
    }

    /// Commits a buffered write to the exact key (folder marker when the path ends in `/`).
    func commitWrite(uri: FileURI, data: Data, exclusive: Bool) throws {
        let path = Self.normalize(uri.path)
        try lock.withLock {
            if Self.isFolderPath(path) {
                guard path != "/" else { return }
                if exclusive, Self.prefixExistsLocked(path, nodes: nodes) {
                    throw VFSError.alreadyExists(uri)
                }
                ensureParentMarkersLocked(path)
                if nodes[path] == nil {
                    nodes[path] = Node(kind: .folder, data: nil, identity: UUID().uuidString, modifiedAt: Date())
                }
            } else {
                if exclusive, nodes[path] != nil {
                    throw VFSError.alreadyExists(uri)
                }
                ensureParentMarkersLocked(path)
                nodes[path] = Node(
                    kind: .regularFile,
                    data: data,
                    identity: UUID().uuidString,
                    modifiedAt: Date()
                )
            }
        }
    }

    func createDirectory(at uri: FileURI) async throws {
        var path = Self.normalize(uri.path)
        guard path != "/" else { return }
        if !path.hasSuffix("/") { path += "/" }
        lock.withLock {
            ensureParentMarkersLocked(path)
            if nodes[path] == nil {
                nodes[path] = Node(kind: .folder, data: nil, identity: UUID().uuidString, modifiedAt: Date())
            }
        }
    }

    func createDirectoryExclusive(at uri: FileURI) async throws {
        var path = Self.normalize(uri.path)
        guard path != "/" else { return }
        if !path.hasSuffix("/") { path += "/" }
        let exists = lock.withLock { Self.prefixExistsLocked(path, nodes: nodes) }
        if exists { throw VFSError.alreadyExists(uri) }
        try await createDirectory(at: uri)
    }

    /// Native S3 move: objects move by exact key; folder prefixes move recursively by prefix.
    /// A prefix move never touches a same-named object, and an object move never touches a
    /// same-named prefix. Destination collisions (same category) are rejected.
    func move(from source: FileURI, to destination: FileURI) async throws {
        let fromPath = Self.normalize(source.path)
        let toPath = Self.normalize(destination.path)
        if let sourceHost = source.host, let destHost = destination.host,
           sourceHost.lowercased() != destHost.lowercased() {
            throw VFSError.unsupportedOperation("跨连接移动必须经由 VFSRouter")
        }

        try lock.withLock {
            guard fromPath != "/" else {
                throw VFSError.unsupportedOperation("不能移动对象存储根目录")
            }
            recordedMoves.append((fromPath, toPath))

            if Self.isFolderPath(fromPath) {
                // Folder prefix move: move ONLY keys under the prefix (never the object `foo`).
                let sourceKeys = nodes.keys.filter { $0.hasPrefix(fromPath) }
                guard !sourceKeys.isEmpty else { throw VFSError.notFound(source) }
                let destPrefix = toPath.hasSuffix("/") ? toPath : toPath + "/"
                if Self.prefixExistsLocked(destPrefix, nodes: nodes) {
                    throw VFSError.alreadyExists(destination)
                }
                let moved = sourceKeys.map { ($0, nodes[$0]!) }
                for key in sourceKeys { nodes.removeValue(forKey: key) }
                ensureParentMarkersLocked(destPrefix)
                for (key, node) in moved {
                    let suffix = String(key.dropFirst(fromPath.count))
                    nodes[destPrefix + suffix] = node
                }
            } else {
                // Object move: exact key only; a same-named prefix `foo/` is untouched.
                guard let node = nodes[fromPath], !node.kind.isPhysicalDirectory else {
                    throw VFSError.notFound(source)
                }
                var targetKey = toPath
                if targetKey.hasSuffix("/") {
                    let leaf = fromPath.split(separator: "/").last.map(String.init) ?? fromPath
                    targetKey += leaf
                }
                if nodes[targetKey] != nil { throw VFSError.alreadyExists(destination) }
                nodes.removeValue(forKey: fromPath)
                ensureParentMarkersLocked(targetKey)
                nodes[targetKey] = node
            }
        }
    }

    /// Exclusive S3 move: exact-key destination probe, so object `bar` does not collide with the
    /// prefix `bar/` and prefix `bar/` does not collide with object `bar`.
    func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        if try await probeItem(at: destination) != nil {
            throw VFSError.alreadyExists(destination)
        }
        try await move(from: source, to: destination)
    }

    /// Safe S3 copy: exact object copy or recursive prefix copy; never overwrites an existing key
    /// and never touches a same-named opposite-category sibling.
    func copy(from source: FileURI, to destination: FileURI) async throws {
        let fromPath = Self.normalize(source.path)
        let toPath = Self.normalize(destination.path)
        try lock.withLock {
            guard fromPath != "/" else {
                throw VFSError.unsupportedOperation("不能复制对象存储根目录")
            }
            if Self.isFolderPath(fromPath) {
                let sourceKeys = nodes.keys.filter { $0.hasPrefix(fromPath) }
                guard !sourceKeys.isEmpty else { throw VFSError.notFound(source) }
                let destPrefix = toPath.hasSuffix("/") ? toPath : toPath + "/"
                if Self.prefixExistsLocked(destPrefix, nodes: nodes) {
                    throw VFSError.alreadyExists(destination)
                }
                let copied = sourceKeys.map { ($0, nodes[$0]!) }
                ensureParentMarkersLocked(destPrefix)
                for (key, node) in copied {
                    let suffix = String(key.dropFirst(fromPath.count))
                    var copyNode = node
                    copyNode.identity = UUID().uuidString
                    nodes[destPrefix + suffix] = copyNode
                }
            } else {
                guard let node = nodes[fromPath], !node.kind.isPhysicalDirectory else {
                    throw VFSError.notFound(source)
                }
                var targetKey = toPath
                if targetKey.hasSuffix("/") {
                    let leaf = fromPath.split(separator: "/").last.map(String.init) ?? fromPath
                    targetKey += leaf
                }
                if nodes[targetKey] != nil { throw VFSError.alreadyExists(destination) }
                ensureParentMarkersLocked(targetKey)
                var copyNode = node
                copyNode.identity = UUID().uuidString
                nodes[targetKey] = copyNode
            }
        }
    }

    func trash(itemAt uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("S3 不支持废纸篓")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let path = Self.normalize(uri.path)
        try lock.withLock {
            guard path != "/" else {
                throw VFSError.unsupportedOperation("不能删除对象存储根目录")
            }
            if Self.isFolderPath(path) {
                // Folder delete only removes keys under the prefix; object `foo` stays.
                let keys = nodes.keys.filter { $0.hasPrefix(path) }
                guard !keys.isEmpty else { throw VFSError.notFound(uri) }
                for key in keys { nodes.removeValue(forKey: key) }
            } else {
                guard nodes[path] != nil, nodes[path]?.kind.isPhysicalDirectory == false else {
                    throw VFSError.notFound(uri)
                }
                nodes.removeValue(forKey: path)
            }
        }
    }

    /// Unlink semantics: removes exactly one object key; refuses a folder prefix.
    func removeNonDirectoryItem(at uri: FileURI) async throws {
        let path = Self.normalize(uri.path)
        try lock.withLock {
            guard path != "/", !path.hasSuffix("/") else {
                throw VFSError.ioError("拒绝以非递归方式删除对象存储目录：\(uri.displayPath)")
            }
            guard nodes[path] != nil else { throw VFSError.notFound(uri) }
            nodes.removeValue(forKey: path)
        }
    }

    /// `rmdir` for a prefix: refuses when any child object remains, and never touches object `foo`.
    func removeEmptyDirectory(at uri: FileURI) async throws {
        var path = Self.normalize(uri.path)
        try lock.withLock {
            guard path != "/" else {
                throw VFSError.unsupportedOperation("不能删除对象存储根目录")
            }
            if !path.hasSuffix("/") {
                if nodes[path] != nil { throw VFSError.notADirectory(uri) }
                path += "/"
            }
            let hasChildren = nodes.keys.contains { $0 != path && $0.hasPrefix(path) }
            if hasChildren { throw VFSError.ioError("目录「\(uri.displayPath)」非空，拒绝删除") }
            guard nodes[path] != nil else { throw VFSError.notFound(uri) }
            nodes.removeValue(forKey: path)
        }
    }
}

// MARK: - R3-10 Tests

@Suite("R3BatchRenameS3Tests")
struct R3BatchRenameS3Tests {
    private static let host = "folio-r3-bucket"

    private func makeRouter() -> (router: VFSRouter, provider: R3S3BatchRenameMockProvider) {
        let provider = R3S3BatchRenameMockProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        return (router, provider)
    }

    private func s3(_ path: String) -> FileURI {
        FileURI.remote(scheme: .s3, host: Self.host, path: path)
    }

    private func renameFooToBarSpec() -> BatchRenameSpec {
        BatchRenameSpec(scope: .baseNameOnly, findText: "foo", replaceText: "bar", caseSensitive: true)
    }

    private func assertNoLeftovers(_ provider: R3S3BatchRenameMockProvider) {
        let leftovers = provider.leftoverKeys()
        #expect(leftovers.isEmpty, "staging keys left behind: \(leftovers)")
    }

    // MARK: Full chain: object foo + prefix foo/ -> object bar + prefix bar/

    @Test("R3-10: S3 object foo and prefix foo/ rename to bar and bar/ through preview, disk check, execute, undo and redo")
    @MainActor
    func objectAndPrefixRenameFullChain() async throws {
        let (router, provider) = makeRouter()
        provider.seedObject("/foo", content: "object-foo")
        provider.seedDirectory("/foo/")
        provider.seedObject("/foo/child.txt", content: "child-data")
        provider.seedObject("/other.txt", content: "other")

        // Real delimiter-style listing yields both the object `foo` and the folder `foo/`.
        let rootItems = try await router.listAllItems(at: s3("/"))
        #expect(rootItems.count == 3)
        let fooItems = rootItems.filter { $0.name == "foo" }
        #expect(fooItems.count == 2)
        let objectItem = try #require(fooItems.first { !$0.uri.isS3DirectoryPrefix })
        let folderItem = try #require(fooItems.first { $0.uri.isS3DirectoryPrefix })
        #expect(objectItem.uri == s3("/foo"))
        #expect(folderItem.uri == s3("/foo/"))
        #expect(folderItem.isDirectory)
        #expect(folderItem.uri.isS3DirectoryPrefix)
        #expect(!objectItem.isDirectory)
        #expect(!objectItem.uri.isS3DirectoryPrefix)
        // Preserve the selection order: object first, then folder.
        let items = [objectItem, folderItem]

        // 1. Pure preview: no false duplicateTarget / existsOnDisk.
        let preview = BatchRenameEngine.preview(items: items, spec: renameFooToBarSpec())
        #expect(preview.regexValidationError == nil)
        #expect(preview.errorCount == 0)
        #expect(!preview.hasConflicts)
        #expect(preview.items.count == 2)
        for entry in preview.items {
            #expect(entry.status == .ready)
            #expect(entry.proposedName == "bar")
        }
        let proposedByOriginal = Dictionary(uniqueKeysWithValues: preview.items.map { ($0.originalURI, $0.proposedURI) })
        #expect(proposedByOriginal[s3("/foo")] == s3("/bar"))
        #expect(proposedByOriginal[s3("/foo/")] == s3("/bar/"))
        #expect(preview.canExecute)
        #expect(preview.changedCount == 2)

        // 2. Disk-checked preview: still zero false collisions.
        let diskPlan = await BatchRenameEngine.previewCheckingDisk(items: items, spec: renameFooToBarSpec(), router: router)
        #expect(diskPlan.errorCount == 0)
        #expect(!diskPlan.hasConflicts)
        #expect(diskPlan.items.allSatisfy { $0.status == .ready })
        #expect(diskPlan.canExecute)

        // 3. Execute moves the object and the prefix independently.
        let undoManager = UndoTransactionManager(router: router)
        let pairs = try await BatchRenameEngine.execute(plan: diskPlan, router: router, undoManager: undoManager)
        #expect(pairs.count == 2)
        #expect(Set(pairs.map(\.from)) == Set([s3("/foo"), s3("/foo/")]))
        #expect(Set(pairs.map(\.to)) == Set([s3("/bar"), s3("/bar/")]))

        #expect(provider.hasObject("/bar"))
        #expect(provider.objectData("/bar") == Data("object-foo".utf8))
        #expect(provider.hasObject("/bar/child.txt"))
        #expect(provider.objectData("/bar/child.txt") == Data("child-data".utf8))
        #expect(provider.hasPrefix("/bar/"))
        #expect(!provider.hasObject("/foo"))
        #expect(!provider.hasObject("/foo/child.txt"))
        #expect(!provider.hasPrefix("/foo/"))
        #expect(provider.hasObject("/other.txt"))
        #expect(provider.objectData("/other.txt") == Data("other".utf8))
        assertNoLeftovers(provider)
        #expect(undoManager.canUndo)

        // 4. Undo restores `foo` + `foo/` with its child, without touching `other.txt`.
        _ = try await undoManager.undo()
        #expect(provider.hasObject("/foo"))
        #expect(provider.objectData("/foo") == Data("object-foo".utf8))
        #expect(provider.hasObject("/foo/child.txt"))
        #expect(provider.objectData("/foo/child.txt") == Data("child-data".utf8))
        #expect(provider.hasPrefix("/foo/"))
        #expect(!provider.hasObject("/bar"))
        #expect(!provider.hasObject("/bar/child.txt"))
        #expect(!provider.hasPrefix("/bar/"))
        #expect(provider.hasObject("/other.txt"))
        assertNoLeftovers(provider)
        #expect(undoManager.canRedo)

        // 5. Redo re-applies the batch cleanly.
        _ = try await undoManager.redo()
        #expect(provider.hasObject("/bar"))
        #expect(provider.objectData("/bar") == Data("object-foo".utf8))
        #expect(provider.hasObject("/bar/child.txt"))
        #expect(provider.objectData("/bar/child.txt") == Data("child-data".utf8))
        #expect(!provider.hasObject("/foo"))
        #expect(!provider.hasPrefix("/foo/"))
        assertNoLeftovers(provider)
    }

    // MARK: Cross-category swap (object foo <-> folder bar/)

    @Test("R3-10: S3 cross-category swap (object foo <-> folder bar/) is allowed because targets are distinct categories")
    @MainActor
    func crossCategorySwapIsAllowed() async throws {
        let (router, provider) = makeRouter()
        provider.seedObject("/foo", content: "object-foo")
        provider.seedDirectory("/bar/")
        provider.seedObject("/bar/keep.txt", content: "keep")

        let rootItems = try await router.listAllItems(at: s3("/"))
        #expect(rootItems.count == 2)
        let folderBar = try #require(rootItems.first { $0.uri == s3("/bar/") })
        let objectFoo = try #require(rootItems.first { $0.uri == s3("/foo") })

        let swapRules: [BatchRenameRule] = [
            .regexReplace(pattern: "^foo$", template: "__TMP__", caseSensitive: true),
            .regexReplace(pattern: "^bar$", template: "foo", caseSensitive: true),
            .regexReplace(pattern: "^__TMP__$", template: "bar", caseSensitive: true)
        ]

        // Pure preview: object foo -> bar and folder bar/ -> foo/ do not collide even though each
        // target name matches the other item's current category.
        let preview = BatchRenameEngine.preview(items: [objectFoo, folderBar], rules: swapRules)
        #expect(preview.errorCount == 0)
        #expect(preview.items.map(\.status) == [.ready, .ready])
        #expect(preview.items[0].proposedName == "bar")
        #expect(preview.items[0].proposedURI == s3("/bar"))
        #expect(preview.items[1].proposedName == "foo")
        #expect(preview.items[1].proposedURI == s3("/foo/"))

        // Disk check: existing `bar/` must not block object `bar`, and existing object `foo` must
        // not block prefix `foo/`.
        let diskPlan = await BatchRenameEngine.previewCheckingDisk(items: [objectFoo, folderBar], rules: swapRules, router: router)
        #expect(diskPlan.errorCount == 0)
        #expect(diskPlan.items.map(\.status) == [.ready, .ready])
        #expect(diskPlan.canExecute)

        let undoManager = UndoTransactionManager(router: router)
        let pairs = try await BatchRenameEngine.execute(plan: diskPlan, router: router, undoManager: undoManager)
        #expect(pairs.count == 2)

        // Object foo became object bar; folder bar/ became folder foo/ with its child.
        #expect(provider.hasObject("/bar"))
        #expect(provider.objectData("/bar") == Data("object-foo".utf8))
        #expect(!provider.hasObject("/foo"))
        #expect(!provider.hasPrefix("/bar/"))
        #expect(provider.hasPrefix("/foo/"))
        #expect(provider.hasObject("/foo/keep.txt"))
        #expect(provider.objectData("/foo/keep.txt") == Data("keep".utf8))
        assertNoLeftovers(provider)

        // Undo swaps them back.
        _ = try await undoManager.undo()
        #expect(provider.hasObject("/foo"))
        #expect(provider.objectData("/foo") == Data("object-foo".utf8))
        #expect(provider.hasPrefix("/bar/"))
        #expect(provider.hasObject("/bar/keep.txt"))
        #expect(!provider.hasObject("/bar"))
        #expect(!provider.hasPrefix("/foo/"))
        assertNoLeftovers(provider)

        // Redo re-applies the cross-category swap.
        _ = try await undoManager.redo()
        #expect(provider.hasObject("/bar"))
        #expect(provider.hasPrefix("/foo/"))
        #expect(provider.hasObject("/foo/keep.txt"))
        assertNoLeftovers(provider)
    }

    // MARK: Rename onto a name occupied by the opposite category

    @Test("R3-10: renaming S3 object foo to bar is allowed when only folder bar/ exists")
    @MainActor
    func objectRenameAllowedWhenFolderBarExists() async throws {
        let (router, provider) = makeRouter()
        provider.seedDirectory("/bar/")
        provider.seedObject("/bar/keep.txt", content: "keep")
        provider.seedObject("/foo", content: "object-foo")

        let rootItems = try await router.listAllItems(at: s3("/"))
        let objectFoo = try #require(rootItems.first { $0.uri == s3("/foo") })

        let diskPlan = await BatchRenameEngine.previewCheckingDisk(items: [objectFoo], spec: renameFooToBarSpec(), router: router)
        #expect(diskPlan.errorCount == 0)
        #expect(diskPlan.items.first?.status == .ready)
        #expect(diskPlan.items.first?.proposedURI == s3("/bar"))

        let undoManager = UndoTransactionManager(router: router)
        let pairs = try await BatchRenameEngine.execute(plan: diskPlan, router: router, undoManager: undoManager)
        #expect(pairs.map(\.from) == [s3("/foo")])
        #expect(pairs.map(\.to) == [s3("/bar")])

        // Object `bar` and folder `bar/` coexist; the folder and its child are untouched.
        #expect(provider.hasObject("/bar"))
        #expect(provider.objectData("/bar") == Data("object-foo".utf8))
        #expect(provider.hasPrefix("/bar/"))
        #expect(provider.hasObject("/bar/keep.txt"))
        #expect(provider.objectData("/bar/keep.txt") == Data("keep".utf8))
        #expect(!provider.hasObject("/foo"))
        assertNoLeftovers(provider)

        _ = try await undoManager.undo()
        #expect(provider.hasObject("/foo"))
        #expect(!provider.hasObject("/bar"))
        #expect(provider.hasPrefix("/bar/"))
        #expect(provider.hasObject("/bar/keep.txt"))
        assertNoLeftovers(provider)
    }

    @Test("R3-10: renaming S3 folder foo/ to bar/ is allowed when only object bar exists")
    @MainActor
    func folderRenameAllowedWhenObjectBarExists() async throws {
        let (router, provider) = makeRouter()
        provider.seedObject("/bar", content: "object-bar")
        provider.seedDirectory("/foo/")
        provider.seedObject("/foo/child.txt", content: "child-data")

        let rootItems = try await router.listAllItems(at: s3("/"))
        let folderFoo = try #require(rootItems.first { $0.uri == s3("/foo/") })

        let diskPlan = await BatchRenameEngine.previewCheckingDisk(items: [folderFoo], spec: renameFooToBarSpec(), router: router)
        #expect(diskPlan.errorCount == 0)
        #expect(diskPlan.items.first?.status == .ready)
        #expect(diskPlan.items.first?.proposedURI == s3("/bar/"))

        let undoManager = UndoTransactionManager(router: router)
        let pairs = try await BatchRenameEngine.execute(plan: diskPlan, router: router, undoManager: undoManager)
        #expect(pairs.map(\.from) == [s3("/foo/")])
        #expect(pairs.map(\.to) == [s3("/bar/")])

        // Object `bar` is untouched while prefix `bar/` is created with the moved child.
        #expect(provider.hasObject("/bar"))
        #expect(provider.objectData("/bar") == Data("object-bar".utf8))
        #expect(provider.hasPrefix("/bar/"))
        #expect(provider.hasObject("/bar/child.txt"))
        #expect(provider.objectData("/bar/child.txt") == Data("child-data".utf8))
        #expect(!provider.hasPrefix("/foo/"))
        assertNoLeftovers(provider)

        _ = try await undoManager.undo()
        #expect(provider.hasPrefix("/foo/"))
        #expect(provider.hasObject("/foo/child.txt"))
        #expect(!provider.hasPrefix("/bar/"))
        #expect(provider.hasObject("/bar"))
        #expect(provider.objectData("/bar") == Data("object-bar".utf8))
        assertNoLeftovers(provider)
    }

    // MARK: Genuine same-category collisions are still flagged

    @Test("R3-10: two S3 objects targeting the same name still report duplicateTarget")
    func twoObjectsSameTargetStillCollide() async throws {
        let (router, provider) = makeRouter()
        provider.seedObject("/a.txt", content: "a")
        provider.seedObject("/b.txt", content: "b")
        let items = try await router.listAllItems(at: s3("/"))
        #expect(items.count == 2)

        let plan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(scope: .fullName, customTemplate: "same")
        )
        #expect(plan.hasConflicts)
        #expect(!plan.canExecute)
        #expect(plan.conflictCount == 2)
        for entry in plan.items {
            guard case .duplicateTarget = entry.status else {
                Issue.record("Expected duplicateTarget, got \(entry.status)")
                continue
            }
            #expect(entry.proposedURI == s3("/same"))
        }
    }

    @Test("R3-10: two S3 folders targeting the same name still report duplicateTarget")
    func twoFoldersSameTargetStillCollide() async throws {
        let (router, provider) = makeRouter()
        provider.seedDirectory("/alpha/")
        provider.seedObject("/alpha/a.txt", content: "a")
        provider.seedDirectory("/beta/")
        provider.seedObject("/beta/b.txt", content: "b")
        let items = try await router.listAllItems(at: s3("/"))
        #expect(items.count == 2)
        #expect(items.allSatisfy { $0.uri.isS3DirectoryPrefix })

        let plan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(scope: .fullName, customTemplate: "same")
        )
        #expect(plan.hasConflicts)
        #expect(plan.conflictCount == 2)
        for entry in plan.items {
            guard case .duplicateTarget = entry.status else {
                Issue.record("Expected duplicateTarget, got \(entry.status)")
                continue
            }
            #expect(entry.proposedURI == s3("/same/"))
        }
    }

    @Test("R3-10: object foo and folder foo/ with the same proposed name are not duplicates")
    func sameProposedNameAcrossS3CategoriesIsAllowed() async throws {
        let (router, provider) = makeRouter()
        provider.seedObject("/foo", content: "object-foo")
        provider.seedDirectory("/foo/")
        provider.seedObject("/foo/child.txt", content: "child")
        let rootItems = try await router.listAllItems(at: s3("/")).filter { $0.name == "foo" }
        #expect(rootItems.count == 2)
        let objectItem = try #require(rootItems.first { !$0.uri.isS3DirectoryPrefix })
        let folderItem = try #require(rootItems.first { $0.uri.isS3DirectoryPrefix })

        // Both items get the exact same proposed display name "same"; only the S3 category differs.
        let plan = BatchRenameEngine.preview(
            items: [objectItem, folderItem],
            spec: BatchRenameSpec(scope: .fullName, customTemplate: "same")
        )
        #expect(!plan.hasConflicts)
        #expect(plan.errorCount == 0)
        #expect(plan.items.map(\.proposedName) == ["same", "same"])
        #expect(plan.items[0].proposedURI == s3("/same"))
        #expect(plan.items[1].proposedURI == s3("/same/"))
        #expect(plan.items.map(\.status) == [.ready, .ready])
        #expect(plan.canExecute)
    }

    @Test("R3-10: S3 disk collisions are detected per category (object vs prefix)")
    func diskCollisionsRespectCategory() async throws {
        let (router, provider) = makeRouter()
        provider.seedObject("/foo", content: "foo")
        provider.seedObject("/bar", content: "existing-object-bar")
        provider.seedDirectory("/baz/")
        provider.seedObject("/baz/keep.txt", content: "keep")
        let rootItems = try await router.listAllItems(at: s3("/"))
        let objectFoo = try #require(rootItems.first { $0.uri == s3("/foo") })

        // Target `bar` is an existing object -> real collision.
        let objectCollision = await BatchRenameEngine.previewCheckingDisk(
            items: [objectFoo],
            spec: BatchRenameSpec(scope: .baseNameOnly, findText: "foo", replaceText: "bar", caseSensitive: true),
            router: router
        )
        #expect(objectCollision.items.first?.status == .existsOnDisk)
        #expect(objectCollision.conflictCount == 1)
        #expect(!objectCollision.canExecute)

        // Target `baz` exists only as a folder prefix -> object `baz` is free for S3.
        let crossCategory = await BatchRenameEngine.previewCheckingDisk(
            items: [objectFoo],
            spec: BatchRenameSpec(scope: .baseNameOnly, findText: "foo", replaceText: "baz", caseSensitive: true),
            router: router
        )
        #expect(crossCategory.items.first?.status == .ready)
        #expect(crossCategory.errorCount == 0)

        // A folder targeting an existing folder prefix is a real collision.
        let folderFoo = FileItem(
            uri: s3("/other-folder/"),
            name: "other-folder",
            kind: .folder,
            fileIdentity: "s3-dir:/other-folder/",
            fileIdentityStrength: .weak
        )
        provider.seedDirectory("/other-folder/")
        let folderCollision = await BatchRenameEngine.previewCheckingDisk(
            items: [folderFoo],
            spec: BatchRenameSpec(scope: .baseNameOnly, findText: "other-folder", replaceText: "baz", caseSensitive: true),
            router: router
        )
        #expect(folderCollision.items.first?.status == .existsOnDisk)
        #expect(folderCollision.conflictCount == 1)
    }

    // MARK: Non-S3 providers keep name-only identity

    @Test("R3-10: local file and folder with the same proposed name still collide")
    func localFileAndFolderStillCollide() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("R3BatchRenameLocal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fileItem = FileItem(
            uri: FileURI.fileURL(base.appendingPathComponent("a.txt")),
            name: "a.txt",
            kind: .regularFile,
            size: 10
        )
        let folderItem = FileItem(
            uri: FileURI.fileURL(base.appendingPathComponent("b")),
            name: "b",
            kind: .folder
        )

        let plan = BatchRenameEngine.preview(
            items: [fileItem, folderItem],
            spec: BatchRenameSpec(scope: .fullName, customTemplate: "same")
        )
        #expect(plan.hasConflicts)
        #expect(plan.conflictCount == 2)
        #expect(plan.items.allSatisfy {
            if case .duplicateTarget = $0.status { return true }
            return false
        })
    }

    @Test("R3-10: non-S3 remote file and folder with the same proposed name still collide")
    func nonS3RemoteFileAndFolderStillCollide() {
        let fileItem = FileItem(
            uri: FileURI.remote(scheme: .webdav, host: "nas", path: "/a.txt"),
            name: "a.txt",
            kind: .regularFile,
            size: 10
        )
        let folderItem = FileItem(
            uri: FileURI.remote(scheme: .webdav, host: "nas", path: "/b"),
            name: "b",
            kind: .folder
        )

        let plan = BatchRenameEngine.preview(
            items: [fileItem, folderItem],
            spec: BatchRenameSpec(scope: .fullName, customTemplate: "same")
        )
        #expect(plan.hasConflicts)
        #expect(plan.conflictCount == 2)
        #expect(plan.items.allSatisfy {
            if case .duplicateTarget = $0.status { return true }
            return false
        })
        // Both non-S3 destinations are plain paths (no S3 trailing-slash prefix identity).
        #expect(plan.items.map(\.proposedURI) == [
            FileURI.remote(scheme: .webdav, host: "nas", path: "/same"),
            FileURI.remote(scheme: .webdav, host: "nas", path: "/same")
        ])
    }
}

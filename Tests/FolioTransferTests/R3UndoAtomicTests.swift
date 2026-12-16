import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - Shared R3 Test Support
//
// R3-05 / R3-06 / R3-11 / R3-14 tests use deterministic wrappers and stateful mocks:
// - `R3LocalWrapperProvider` wraps `LocalFileProvider` and injects metadata / createDirectory /
//   removeEmptyDirectory / move failures plus a pre-create hook (for the exclusive-create race).
// - `R3RemoteWrapperProvider` wraps `AuditRemoteProvider` to force weak identities, force a
//   conditional-delete identity mismatch, record the expected identity passed to
//   `deletePermanentlyIfMatches`, and mutate the object after a probe (snapshot race).
// - `R3S3StatefulProvider` models an S3 bucket with exact object keys (trailing-slash markers) and
//   can throw `S3PrefixMovePartialError` with explicit copied/deleted sets.

/// One-shot async barrier used to make two `performCreateFile` calls race deterministically.
final class R3AsyncBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let threshold: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(threshold: Int) {
        self.threshold = threshold
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let toResume: [CheckedContinuation<Void, Never>]? = lock.withLock {
                waiters.append(continuation)
                guard waiters.count >= threshold else { return nil }
                let all = waiters
                waiters.removeAll()
                return all
            }
            if let toResume {
                for waiter in toResume { waiter.resume() }
            }
        }
    }
}

/// Local provider wrapper with deterministic failure injection (R3-05, R3-06, R3-14).
final class R3LocalWrapperProvider: FileSystemProvider, @unchecked Sendable {
    let inner: LocalFileProvider
    var scheme: FileScheme { .file }
    var capabilities: ProviderCapabilities { inner.capabilities }

    private let lock = NSLock()
    private var metadataErrorProvider: (@Sendable (FileURI) -> VFSError?)?
    private var createDirectoryErrorProvider: (@Sendable (FileURI) -> VFSError?)?
    private var removeEmptyDirectoryErrorProvider: (@Sendable (FileURI) -> VFSError?)?
    private var moveErrorProvider: (@Sendable (FileURI, FileURI) -> VFSError?)?
    private var beforeCreateFileExclusiveHook: (@Sendable () async -> Void)?
    private var recordedCreateDirectoryURIs: [FileURI] = []
    private var recordedRemoveEmptyDirectoryURIs: [FileURI] = []

    init(inner: LocalFileProvider = LocalFileProvider()) {
        self.inner = inner
    }

    // MARK: Failure Injection / Recording

    func setMetadataError(_ provider: (@Sendable (FileURI) -> VFSError?)?) {
        lock.withLock { metadataErrorProvider = provider }
    }

    func setCreateDirectoryError(_ provider: (@Sendable (FileURI) -> VFSError?)?) {
        lock.withLock { createDirectoryErrorProvider = provider }
    }

    func setRemoveEmptyDirectoryError(_ provider: (@Sendable (FileURI) -> VFSError?)?) {
        lock.withLock { removeEmptyDirectoryErrorProvider = provider }
    }

    func setMoveError(_ provider: (@Sendable (FileURI, FileURI) -> VFSError?)?) {
        lock.withLock { moveErrorProvider = provider }
    }

    func setBeforeCreateFileExclusive(_ hook: (@Sendable () async -> Void)?) {
        lock.withLock { beforeCreateFileExclusiveHook = hook }
    }

    func createDirectoryCalls() -> [FileURI] { lock.withLock { recordedCreateDirectoryURIs } }
    func removeEmptyDirectoryCalls() -> [FileURI] { lock.withLock { recordedRemoveEmptyDirectoryURIs } }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        inner.listDirectory(at: uri, options: options)
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        if let error = lock.withLock({ metadataErrorProvider?(uri) }) {
            throw error
        }
        return try await inner.metadata(for: uri)
    }

    func probeItem(at uri: FileURI) async throws -> FileItem? {
        do {
            return try await metadata(for: uri)
        } catch let error as VFSError {
            if case .notFound = error { return nil }
            throw error
        }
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
        let injected: VFSError? = lock.withLock {
            recordedCreateDirectoryURIs.append(uri)
            return createDirectoryErrorProvider?(uri)
        }
        if let injected { throw injected }
        try await inner.createDirectory(at: uri)
    }

    func createDirectoryExclusive(at uri: FileURI) async throws {
        let injected: VFSError? = lock.withLock {
            recordedCreateDirectoryURIs.append(uri)
            return createDirectoryErrorProvider?(uri)
        }
        if let injected { throw injected }
        try await inner.createDirectoryExclusive(at: uri)
    }

    func createFile(at uri: FileURI, contents: Data) async throws {
        try await inner.createFile(at: uri, contents: contents)
    }

    func createFileExclusive(at uri: FileURI, contents: Data) async throws {
        let hook = lock.withLock { beforeCreateFileExclusiveHook }
        await hook?()
        try await inner.createFileExclusive(at: uri, contents: contents)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        if let injected = lock.withLock({ moveErrorProvider?(source, destination) }) {
            throw injected
        }
        try await inner.move(from: source, to: destination)
    }

    func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        if let injected = lock.withLock({ moveErrorProvider?(source, destination) }) {
            throw injected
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
        let injected: VFSError? = lock.withLock {
            recordedRemoveEmptyDirectoryURIs.append(uri)
            return removeEmptyDirectoryErrorProvider?(uri)
        }
        if let injected { throw injected }
        try await inner.removeEmptyDirectory(at: uri)
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        try await inner.materializeToLocalTemp(uri: uri)
    }
}

/// Remote provider wrapper around `AuditRemoteProvider` for R3-06 tests.
///
/// Supports: forcing `.weak` identity strength on metadata, recording/forcing a conditional-delete
/// identity mismatch, and mutating the object after the next probe resolves (snapshot race).
final class R3RemoteWrapperProvider: FileSystemProvider, @unchecked Sendable {
    let inner: AuditRemoteProvider
    var scheme: FileScheme { inner.scheme }
    var capabilities: ProviderCapabilities { inner.capabilities }

    private let lock = NSLock()
    private var forceWeakIdentity = false
    private var forceIdentityMismatch = false
    private var afterProbeHook: (@Sendable (FileURI) async -> Void)?
    private var recordedDeleteIfMatches: [(path: String, identity: String)] = []

    init(inner: AuditRemoteProvider) {
        self.inner = inner
    }

    func setForceWeakIdentity(_ value: Bool) {
        lock.withLock { forceWeakIdentity = value }
    }

    func setForceIdentityMismatch(_ value: Bool) {
        lock.withLock { forceIdentityMismatch = value }
    }

    /// Arms a one-shot hook that runs AFTER the next `probeItem` resolves.
    func setNextProbeHook(_ hook: (@Sendable (FileURI) async -> Void)?) {
        lock.withLock { afterProbeHook = hook }
    }

    func deleteIfMatchesCalls() -> [(path: String, identity: String)] {
        lock.withLock { recordedDeleteIfMatches }
    }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        inner.listDirectory(at: uri, options: options)
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        let item = try await inner.metadata(for: uri)
        let weak = lock.withLock { forceWeakIdentity }
        guard weak, item.fileIdentity != nil else { return item }
        return Self.rebuild(item, strength: .weak)
    }

    /// Mirrors the bundled `AuditRemoteProvider.probeItem` but goes through this wrapper's
    /// `metadata` (so `forceWeakIdentity` applies) and runs the one-shot post-probe hook.
    func probeItem(at uri: FileURI) async throws -> FileItem? {
        let item: FileItem?
        do {
            item = try await metadata(for: uri)
        } catch let error as VFSError {
            if case .notFound = error {
                item = nil
            } else {
                throw error
            }
        } catch {
            throw error
        }
        let hook = lock.withLock { () -> (@Sendable (FileURI) async -> Void)? in
            let current = afterProbeHook
            afterProbeHook = nil
            return current
        }
        await hook?(uri)
        return item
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

    /// R3-06: records the expected token and optionally simulates a 412/identityMismatch response
    /// from a conditional delete (If-Match) implementation.
    func deletePermanentlyIfMatches(at uri: FileURI, expectedIdentity: String) async throws {
        let shouldFail: Bool = lock.withLock {
            recordedDeleteIfMatches.append((uri.path, expectedIdentity))
            return forceIdentityMismatch
        }
        if shouldFail {
            throw VFSError.identityMismatch(uri)
        }
        try await inner.deletePermanentlyIfMatches(at: uri, expectedIdentity: expectedIdentity)
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        try await inner.removeEmptyDirectory(at: uri)
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        try await inner.materializeToLocalTemp(uri: uri)
    }

    private static func rebuild(_ item: FileItem, strength: FileIdentityStrength?) -> FileItem {
        FileItem(
            uri: item.uri,
            name: item.name,
            kind: item.kind,
            size: item.size,
            createdAt: item.createdAt,
            modifiedAt: item.modifiedAt,
            contentTypeIdentifier: item.contentTypeIdentifier,
            typeDescription: item.typeDescription,
            isHidden: item.isHidden,
            isWritable: item.isWritable,
            isExecutable: item.isExecutable,
            isSymlink: item.isSymlink,
            symlinkTarget: item.symlinkTarget,
            posixPermissions: item.posixPermissions,
            ownerName: item.ownerName,
            groupName: item.groupName,
            tags: item.tags,
            customTagNames: item.customTagNames,
            iCloudStatus: item.iCloudStatus,
            gitStatus: item.gitStatus,
            childCount: item.childCount,
            fileIdentity: item.fileIdentity,
            fileIdentityStrength: strength
        )
    }
}

// MARK: - Stateful S3 Provider for R3-11
//
// S3 has no real directories: a key ending in `/` is a directory marker and a key without a
// trailing slash is an object. Directory prefixes also exist implicitly when descendant keys
// exist, so no parent markers are auto-created. Prefix moves copy every key under the source
// prefix (including markers) and then delete the source keys one by one; when a delete fails the
// provider throws `S3PrefixMovePartialError` with the exact copied/deleted sets, leaving the
// destination copies and any not-yet-deleted source keys in place for `AtomicBatchMover` to
// compensate.

final class R3S3ObjectWriteStream: FileWriteStream, @unchecked Sendable {
    private let provider: R3S3StatefulProvider
    private let uri: FileURI
    private let lock = NSLock()
    private var buffer = Data()
    private var state = 0 // 0 = open, 1 = committed, 2 = aborted

    init(provider: R3S3StatefulProvider, uri: FileURI) {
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

final class R3S3StatefulProvider: FileSystemProvider, @unchecked Sendable {
    struct Node {
        var kind: FileKind
        var data: Data?
    }

    /// Describes how a prefix/object move should fail during its source-deletion phase.
    struct PartialPlan: Sendable {
        /// The source key whose deletion fails; all preceding keys in delete order are deleted.
        let failAtSourceKey: String
        let underlyingDescription: String
        /// R4-01: the server actually executes DELETE for the failing key before the response is
        /// lost (simulates a lost DELETE response).
        var deleteFailingKeyBeforeThrowing: Bool = false
        /// R4-01: report the failing key as an uncertain result instead of a known deleted one.
        var uncertain: Bool = false
        /// R6-01: while the partial failure is reported, another client "updates" this destination
        /// key (mutating its content, which changes the stateful identity/version token).
        var mutateDestinationKey: String? = nil
        var mutateDestinationData: Data? = nil
    }

    let scheme: FileScheme = .s3
    let capabilities: ProviderCapabilities = .remoteFull

    private let lock = NSLock()
    private var nodes: [String: Node] = [:]
    private var partialPlanProvider: (@Sendable (_ source: FileURI, _ destination: FileURI, _ deleteOrder: [String]) -> PartialPlan?)?
    private var moveErrorProvider: (@Sendable (_ source: FileURI, _ destination: FileURI) -> VFSError?)?
    private var removeNonDirectoryErrorProvider: (@Sendable (_ uri: FileURI) -> VFSError?)?
    private var removeEmptyDirectoryErrorProvider: (@Sendable (_ uri: FileURI) -> VFSError?)?
    private var deleteMarkersFirst = false
    private var recordedMoveCalls: [(from: String, to: String)] = []

    // MARK: Key Helpers

    static func normalizeKey(_ path: String) -> String {
        var p = path.isEmpty ? "/" : path
        if !p.hasPrefix("/") { p = "/" + p }
        while p.contains("//") { p = p.replacingOccurrences(of: "//", with: "/") }
        return p
    }

    private static func depth(_ key: String) -> Int {
        key.split(separator: "/").count
    }

    private static func prefixExistsLocked(_ path: String, nodes: [String: Node]) -> Bool {
        nodes[path] != nil || nodes.keys.contains { $0.hasPrefix(path) }
    }

    private static func deleteOrder(for sourceKeys: [String], markersFirst: Bool) -> [String] {
        let markers = sourceKeys.filter { $0.hasSuffix("/") }.sorted { lhs, rhs in
            let lhsDepth = depth(lhs)
            let rhsDepth = depth(rhs)
            if lhsDepth != rhsDepth { return lhsDepth > rhsDepth }
            return lhs < rhs
        }
        let objects = sourceKeys.filter { !$0.hasSuffix("/") }.sorted()
        return markersFirst ? markers + objects : objects + markers
    }

    // MARK: Seeding / Inspection

    func seedObject(_ path: String, data: Data) {
        let key = Self.normalizeKey(path)
        precondition(!key.hasSuffix("/"), "seedObject expects an object key without trailing slash")
        lock.withLock { nodes[key] = Node(kind: .regularFile, data: data) }
    }

    func seedDirectory(_ path: String) {
        var key = Self.normalizeKey(path)
        if !key.hasSuffix("/") { key += "/" }
        guard key != "/" else { return }
        lock.withLock { nodes[key] = Node(kind: .folder, data: nil) }
    }

    func keys() -> [String] {
        lock.withLock { nodes.keys.sorted() }
    }

    func objectData(_ path: String) -> Data? {
        let key = Self.normalizeKey(path)
        return lock.withLock { nodes[key]?.data }
    }

    func nodeKind(_ path: String) -> FileKind? {
        let key = Self.normalizeKey(path)
        return lock.withLock { nodes[key]?.kind }
    }

    /// Any key left behind by `AtomicBatchMover` staging.
    func stageLeftovers() -> [String] {
        keys().filter { $0.contains(".folio-stage-") }
    }

    func hasPrefix(_ path: String) -> Bool {
        var key = Self.normalizeKey(path)
        if !key.hasSuffix("/") { key += "/" }
        return lock.withLock { Self.prefixExistsLocked(key, nodes: nodes) }
    }

    func moveCalls() -> [(from: String, to: String)] {
        lock.withLock { recordedMoveCalls }
    }

    // MARK: Failure Injection

    func setPartialPlan(_ provider: (@Sendable (_ source: FileURI, _ destination: FileURI, _ deleteOrder: [String]) -> PartialPlan?)?) {
        lock.withLock { partialPlanProvider = provider }
    }

    func setMoveError(_ provider: (@Sendable (FileURI, FileURI) -> VFSError?)?) {
        lock.withLock { moveErrorProvider = provider }
    }

    func setRemoveNonDirectoryError(_ provider: (@Sendable (FileURI) -> VFSError?)?) {
        lock.withLock { removeNonDirectoryErrorProvider = provider }
    }

    func setRemoveEmptyDirectoryError(_ provider: (@Sendable (FileURI) -> VFSError?)?) {
        lock.withLock { removeEmptyDirectoryErrorProvider = provider }
    }

    func setDeleteMarkersFirst(_ value: Bool) {
        lock.withLock { deleteMarkersFirst = value }
    }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let path = Self.normalizeKey(uri.path)
        let host = uri.host ?? "bucket"
        var children: [FileItem] = []
        var failure: VFSError?

        lock.withLock {
            if path == "/" {
                // Root always exists.
            } else if path.hasSuffix("/") {
                if !Self.prefixExistsLocked(path, nodes: nodes) {
                    failure = .notFound(uri)
                    return
                }
            } else {
                failure = .notADirectory(uri)
                return
            }
            var seenFolders: Set<String> = []
            for key in nodes.keys where key != path && key.hasPrefix(path) {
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
                } else if let node = nodes[key], node.kind != .folder {
                    children.append(FileItem(
                        uri: FileURI.remote(scheme: .s3, host: host, path: key),
                        name: suffix,
                        kind: node.kind,
                        size: Int64(node.data?.count ?? 0),
                        fileIdentity: "s3:\(key):\(node.data?.count ?? 0)"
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
        let path = Self.normalizeKey(uri.path)
        let host = uri.host ?? "bucket"
        return try lock.withLock {
            if path == "/" {
                return FileItem(
                    uri: FileURI.remote(scheme: .s3, host: host, path: "/"),
                    name: "/",
                    kind: .folder,
                    fileIdentity: "s3-root"
                )
            }
            if path.hasSuffix("/") {
                guard Self.prefixExistsLocked(path, nodes: nodes) else { throw VFSError.notFound(uri) }
                let name = (String(path.dropLast()) as NSString).lastPathComponent
                return FileItem(
                    uri: FileURI.remote(scheme: .s3, host: host, path: path),
                    name: name,
                    kind: .folder,
                    fileIdentity: "s3-dir:\(path)"
                )
            }
            guard let node = nodes[path], node.kind != .folder else { throw VFSError.notFound(uri) }
            let name = (path as NSString).lastPathComponent
            return FileItem(
                uri: FileURI.remote(scheme: .s3, host: host, path: path),
                name: name,
                kind: node.kind,
                size: Int64(node.data?.count ?? 0),
                fileIdentity: "s3:\(path):\(node.data?.count ?? 0)"
            )
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let path = Self.normalizeKey(uri.path)
        let data: Data = try lock.withLock {
            guard !path.hasSuffix("/"), let node = nodes[path], let data = node.data else {
                throw VFSError.notFound(uri)
            }
            return data
        }
        return MemoryFileReadStream(data: data)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        R3S3ObjectWriteStream(provider: self, uri: uri)
    }

    func commitWrite(uri: FileURI, data: Data) {
        let path = Self.normalizeKey(uri.path)
        lock.withLock {
            if path.hasSuffix("/") {
                guard path != "/" else { return }
                nodes[path] = Node(kind: .folder, data: nil)
            } else {
                nodes[path] = Node(kind: .regularFile, data: data)
            }
        }
    }

    func createDirectory(at uri: FileURI) async throws {
        var key = Self.normalizeKey(uri.path)
        if !key.hasSuffix("/") { key += "/" }
        guard key != "/" else { return }
        lock.withLock {
            if nodes[key] == nil {
                nodes[key] = Node(kind: .folder, data: nil)
            }
        }
    }

    /// Exclusive move: per-key destination conflict checks inside `move` already guarantee that no
    /// existing destination key is overwritten (including prefix moves where only the destination
    /// marker key is checked, matching S3 PUT semantics).
    func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        try await move(from: source, to: destination)
    }

    /// R6-01: exact-key source-version-constrained move. Unlike the prefix `move`, this treats
    /// the URI keys literally (including trailing-slash folder markers) and requires the current
    /// destination-copy identity to equal `expectedSourceIdentity`; otherwise `identityMismatch`
    /// is thrown and the updated object is left untouched.
    func moveExclusiveIfSourceMatches(
        from source: FileURI,
        to destination: FileURI,
        expectedSourceIdentity: String
    ) async throws {
        try performMoveExclusiveIfSourceMatches(
            from: source,
            to: destination,
            expectedSourceIdentity: expectedSourceIdentity
        )
    }

    private func performMoveExclusiveIfSourceMatches(
        from source: FileURI,
        to destination: FileURI,
        expectedSourceIdentity: String
    ) throws {
        let fromKey = Self.normalizeKey(source.path)
        let toKey = Self.normalizeKey(destination.path)
        lock.lock()
        defer { lock.unlock() }
        recordedMoveCalls.append((fromKey, toKey))
        if let injected = moveErrorProvider?(source, destination) {
            throw injected
        }
        guard let node = nodes[fromKey] else { throw VFSError.notFound(source) }
        let currentIdentity = Self.versionToken(forKey: fromKey, node: node)
        guard expectedSourceIdentity == currentIdentity else {
            throw VFSError.identityMismatch(source)
        }
        if nodes[toKey] != nil { throw VFSError.alreadyExists(destination) }
        nodes[toKey] = node
        nodes.removeValue(forKey: fromKey)
    }

    private static func versionToken(forKey key: String, node: Node) -> String {
        if node.kind == .folder { return "s3:\(key):0" }
        return "s3:\(key):\(node.data?.count ?? 0)"
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        try performMove(from: source, to: destination)
    }

    /// Synchronous lock-holding move implementation (NSLock is unavailable from async contexts).
    private func performMove(from source: FileURI, to destination: FileURI) throws {
        let fromKey = Self.normalizeKey(source.path)
        let toKey = Self.normalizeKey(destination.path)
        let sourceHost = (source.host ?? "").lowercased()
        let destHost = (destination.host ?? "").lowercased()
        let host = source.host ?? destination.host ?? "bucket"

        lock.lock()
        defer { lock.unlock() }
        recordedMoveCalls.append((fromKey, toKey))
        if let injected = moveErrorProvider?(source, destination) {
            throw injected
        }
        if !sourceHost.isEmpty, !destHost.isEmpty, sourceHost != destHost {
            throw VFSError.unsupportedOperation("跨连接移动必须经由 VFSRouter")
        }
        if fromKey.hasSuffix("/") {
            try movePrefixLocked(fromKey: fromKey, toKey: toKey, host: host, source: source, destination: destination)
        } else {
            try moveObjectLocked(fromKey: fromKey, toKey: toKey, host: host, source: source, destination: destination)
        }
    }

    /// Caller must hold `lock`.
    private func movePrefixLocked(
        fromKey: String,
        toKey: String,
        host: String,
        source: FileURI,
        destination: FileURI
    ) throws {
        let sourceKeys = nodes.keys.filter { $0.hasPrefix(fromKey) }.sorted()
        guard !sourceKeys.isEmpty else { throw VFSError.notFound(source) }
        let toPrefix = toKey.hasSuffix("/") ? toKey : toKey + "/"
        let mapping: [(source: String, destination: String)] = sourceKeys.map { key in
            (key, toPrefix + String(key.dropFirst(fromKey.count)))
        }
        for entry in mapping where nodes[entry.destination] != nil {
            throw VFSError.alreadyExists(destination)
        }

        // Copy phase: every key under the source prefix is copied to its destination counterpart.
        var copied: [S3ObjectMoveRecord] = []
        copied.reserveCapacity(mapping.count)
        for entry in mapping {
            nodes[entry.destination] = nodes[entry.source]
            let destinationToken: String? = nodes[entry.destination].map {
                Self.versionToken(forKey: entry.destination, node: $0)
            }
            copied.append(S3ObjectMoveRecord(
                source: FileURI.remote(scheme: .s3, host: host, path: entry.source),
                destination: FileURI.remote(scheme: .s3, host: host, path: entry.destination),
                destinationIdentityToken: destinationToken
            ))
        }

        // Delete phase: remove source keys in deterministic order; a planned failure throws a
        // partial error with the exact deleted set and leaves destination copies in place.
        let order = Self.deleteOrder(for: sourceKeys, markersFirst: deleteMarkersFirst)
        let plan = partialPlanProvider?(source, destination, order)
        var deleted: [FileURI] = []
        for key in order {
            if let plan, plan.failAtSourceKey == key {
                let failingURI = FileURI.remote(scheme: .s3, host: host, path: key)
                if plan.deleteFailingKeyBeforeThrowing {
                    nodes.removeValue(forKey: key)
                }
                if let mutateKey = plan.mutateDestinationKey, let mutateData = plan.mutateDestinationData {
                    nodes[mutateKey] = Node(kind: .regularFile, data: mutateData)
                }
                throw S3PrefixMovePartialError(
                    sourcePrefix: source,
                    destinationPrefix: FileURI.remote(scheme: .s3, host: host, path: toPrefix),
                    copiedObjects: copied,
                    deletedSourceObjects: deleted,
                    underlyingDescription: plan.underlyingDescription,
                    uncertainSourceObjects: plan.uncertain ? [failingURI] : []
                )
            }
            nodes.removeValue(forKey: key)
            deleted.append(FileURI.remote(scheme: .s3, host: host, path: key))
        }
    }

    /// Caller must hold `lock`.
    private func moveObjectLocked(
        fromKey: String,
        toKey: String,
        host: String,
        source: FileURI,
        destination: FileURI
    ) throws {
        guard let node = nodes[fromKey], node.kind != .folder else { throw VFSError.notFound(source) }
        if nodes[toKey] != nil { throw VFSError.alreadyExists(destination) }

        let record = S3ObjectMoveRecord(
            source: FileURI.remote(scheme: .s3, host: host, path: fromKey),
            destination: FileURI.remote(scheme: .s3, host: host, path: toKey),
            destinationIdentityToken: Self.versionToken(forKey: toKey, node: node)
        )
        let plan = partialPlanProvider?(source, destination, [fromKey])
        // Copy first.
        nodes[toKey] = node
        if let plan, plan.failAtSourceKey == fromKey {
            if plan.deleteFailingKeyBeforeThrowing {
                nodes.removeValue(forKey: fromKey)
            }
            throw S3PrefixMovePartialError(
                sourcePrefix: source,
                destinationPrefix: destination,
                copiedObjects: [record],
                deletedSourceObjects: [],
                underlyingDescription: plan.underlyingDescription,
                uncertainSourceObjects: plan.uncertain ? [record.source] : []
            )
        }
        nodes.removeValue(forKey: fromKey)
    }

    func copy(from source: FileURI, to destination: FileURI) async throws {
        let fromKey = Self.normalizeKey(source.path)
        let toKey = Self.normalizeKey(destination.path)
        try lock.withLock {
            guard !fromKey.hasSuffix("/"), let node = nodes[fromKey], node.kind != .folder else {
                throw VFSError.notFound(source)
            }
            if nodes[toKey] != nil { throw VFSError.alreadyExists(destination) }
            nodes[toKey] = node
        }
    }

    func trash(itemAt uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("S3 不支持废纸篓")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let path = Self.normalizeKey(uri.path)
        try lock.withLock {
            if path.hasSuffix("/") {
                let keys = nodes.keys.filter { $0.hasPrefix(path) }
                guard !keys.isEmpty else { throw VFSError.notFound(uri) }
                for key in keys { nodes.removeValue(forKey: key) }
            } else {
                guard nodes[path] != nil else { throw VFSError.notFound(uri) }
                nodes.removeValue(forKey: path)
            }
        }
    }

    func removeNonDirectoryItem(at uri: FileURI) async throws {
        let path = Self.normalizeKey(uri.path)
        try lock.withLock {
            if let injected = removeNonDirectoryErrorProvider?(uri) { throw injected }
            if path.hasSuffix("/") {
                throw VFSError.ioError("拒绝以非递归方式删除目录：\(uri.displayPath)")
            }
            guard let node = nodes[path], node.kind != .folder else { throw VFSError.notFound(uri) }
            nodes.removeValue(forKey: path)
        }
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        var path = Self.normalizeKey(uri.path)
        if path != "/" && !path.hasSuffix("/") { path += "/" }
        try lock.withLock {
            if let injected = removeEmptyDirectoryErrorProvider?(uri) { throw injected }
            guard path != "/" else { throw VFSError.unsupportedOperation("无法删除根前缀") }
            let descendants = nodes.keys.filter { $0.hasPrefix(path) && $0 != path }
            if !descendants.isEmpty {
                throw VFSError.ioError("目录「\(uri.displayPath)」非空，拒绝删除")
            }
            guard nodes[path] != nil else { throw VFSError.notFound(uri) }
            nodes.removeValue(forKey: path)
        }
    }
}

// MARK: - Outcomes

enum R3CreateRaceOutcome: Sendable {
    case success(Int)
    case transferredFailure(Int, TransferError)
    case otherFailure(Int, String)
}

// MARK: - R3 Undo / Atomic Tests

@Suite("R3UndoAtomicTests")
@MainActor
final class R3UndoAtomicTests {
    private let tempDir: URL
    private let snapshotBase: URL

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioR3UndoAtomic-\(UUID().uuidString)", isDirectory: true)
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

    private func makeManager(router: VFSRouter) -> UndoTransactionManager {
        UndoTransactionManager(
            router: router,
            snapshotStore: UndoSnapshotStore(baseDirectory: snapshotBase)
        )
    }

    private func makeR3S3Router() -> (VFSRouter, R3S3StatefulProvider) {
        let provider = R3S3StatefulProvider()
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

    private func expectUnverifiableIdentity(_ error: Error, expectedURI: FileURI) -> String? {
        guard case UndoError.unverifiableFileIdentity(let uri, let reason) = error else {
            Issue.record("Expected UndoError.unverifiableFileIdentity, got \(error)")
            return nil
        }
        #expect(uri == expectedURI)
        return reason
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

    private func localFileExists(_ relative: String) -> Bool {
        FileManager.default.fileExists(atPath: localURL(relative).path)
    }

    // MARK: - R3-05: Exclusive create (create file / create directory)

    @Test("R3-05: two racing performCreateFile calls on one URI let exactly one winner through and never truncate it")
    func concurrentCreateFileIsExclusive() async throws {
        let barrier = R3AsyncBarrier(threshold: 2)
        let provider = R3LocalWrapperProvider()
        provider.setBeforeCreateFileExclusive { await barrier.wait() }
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)
        let target = localURI("r3-05/race/created.txt")
        let payloads = [Data("WINNER-A".utf8), Data("WINNER-B".utf8)]

        let taskA = Task { @MainActor in
            await Self.runCreateRace(
                manager: manager,
                target: target,
                index: 0,
                payload: payloads[0]
            )
        }
        let taskB = Task { @MainActor in
            await Self.runCreateRace(
                manager: manager,
                target: target,
                index: 1,
                payload: payloads[1]
            )
        }
        let outcomes = [await taskA.value, await taskB.value]

        let successes = outcomes.compactMap { outcome -> Int? in
            if case .success(let index) = outcome { return index }
            return nil
        }
        let failures = outcomes.compactMap { outcome -> (Int, TransferError)? in
            if case .transferredFailure(let index, let error) = outcome { return (index, error) }
            return nil
        }
        let otherFailures = outcomes.compactMap { outcome -> String? in
            if case .otherFailure(_, let description) = outcome { return description }
            return nil
        }

        #expect(otherFailures.isEmpty)
        #expect(successes.count == 1)
        #expect(failures.count == 1)
        let winner = try #require(successes.first)
        let loser = try #require(failures.first)
        #expect(loser.0 != winner)
        #expect(loser.1 == TransferError.destinationAlreadyExists(target))
        // The winner's bytes are intact: the loser's exclusive create never truncated/overwrote it.
        #expect(localData("r3-05/race/created.txt") == payloads[winner])
        // Exactly the winner's transaction was recorded.
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        let recorded = try #require(manager.undoStack.last)
        if case .createFileTracked(let uri, let contents, _) = recorded.operation {
            #expect(uri == target)
            #expect(contents == payloads[winner])
        } else {
            Issue.record("Expected createFileTracked, got \(recorded.operation)")
        }
        #expect(recorded.createFileIdentityStrength == .strong)
    }

    private static func runCreateRace(
        manager: UndoTransactionManager,
        target: FileURI,
        index: Int,
        payload: Data
    ) async -> R3CreateRaceOutcome {
        do {
            try await manager.performCreateFile(at: target, contents: payload)
            return .success(index)
        } catch let error as TransferError {
            return .transferredFailure(index, error)
        } catch {
            return .otherFailure(index, "\(error)")
        }
    }

    @Test("R3-05: performCreateFile/performCreateDirectory map existing targets to destinationAlreadyExists without touching them")
    func exclusiveCreateMappingsDoNotTouchExistingTargets() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)

        // Existing file: createFileExclusive fails with alreadyExists (mapped), bytes untouched.
        let existingFile = try writeLocal("r3-05/existing.txt", data: Data("KEEP-ME".utf8))
        do {
            try await manager.performCreateFile(at: existingFile, contents: Data("CLOBBER".utf8))
            Issue.record("Expected destinationAlreadyExists for an existing file")
        } catch let error as TransferError {
            #expect(error == .destinationAlreadyExists(existingFile))
        } catch {
            Issue.record("Expected TransferError.destinationAlreadyExists, got \(error)")
        }
        #expect(localData("r3-05/existing.txt") == Data("KEEP-ME".utf8))
        #expect(manager.undoStack.isEmpty)

        // Existing directory: createDirectoryExclusive fails with alreadyExists (mapped).
        let existingDir = try makeLocalDir("r3-05/folder")
        do {
            try await manager.performCreateDirectory(at: existingDir)
            Issue.record("Expected destinationAlreadyExists for an existing directory")
        } catch let error as TransferError {
            #expect(error == .destinationAlreadyExists(existingDir))
        } catch {
            Issue.record("Expected TransferError.destinationAlreadyExists, got \(error)")
        }
        #expect(isLocalDirectory("r3-05/folder"))
        #expect(manager.undoStack.isEmpty)

        // Fresh directory: records createFolder; redo re-creates exclusively and refuses a competitor.
        let freshDir = localURI("r3-05/fresh")
        try await manager.performCreateDirectory(at: freshDir)
        #expect(isLocalDirectory("r3-05/fresh"))
        _ = try await manager.undo()
        #expect(!localFileExists("r3-05/fresh"))
        try writeLocal("r3-05/fresh", data: Data("COMPETITOR".utf8))
        do {
            _ = try await manager.redo()
            Issue.record("Expected destinationAlreadyExists when a competitor appeared before redo")
        } catch let error as TransferError {
            #expect(error == .destinationAlreadyExists(freshDir))
        } catch {
            Issue.record("Expected TransferError.destinationAlreadyExists, got \(error)")
        }
        #expect(localData("r3-05/fresh") == Data("COMPETITOR".utf8))
        #expect(manager.redoStack.count == 1)
        try FileManager.default.removeItem(at: localURL("r3-05/fresh"))
        _ = try await manager.redo()
        #expect(isLocalDirectory("r3-05/fresh"))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    // MARK: - R3-06: Identity strength, strong match, remote revalidate / conditional delete

    @Test("R3-06: a create whose post-create identity probe fails is recorded unknown and undo refuses")
    func createThenProbeFailureRecordsUnknownAndUndoRefuses() async throws {
        let provider = R3LocalWrapperProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)
        let target = localURI("r3-06/unknown.txt")

        // The probe failure is armed before creation: performCreateFile creates exclusively (no
        // pre-probe), then its post-create identity probe fails, so the tracked identity is
        // empty + `.unknown` instead of falling back to the legacy operation.
        provider.setMetadataError { _ in .remoteError("injected post-create probe failure") }
        try await manager.performCreateFile(at: target, contents: Data("CREATED".utf8))

        let transaction = try #require(manager.undoStack.last)
        #expect(transaction.createFileIdentityStrength == .unknown)
        if case .createFileTracked(let uri, let contents, let identity) = transaction.operation {
            #expect(uri == target)
            #expect(contents == Data("CREATED".utf8))
            #expect(identity.isEmpty)
        } else {
            Issue.record("Expected createFileTracked (never legacy), got \(transaction.operation)")
        }

        provider.setMetadataError(nil)
        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoError.unverifiableFileIdentity for an unknown identity")
        } catch {
            let reason = expectUnverifiableIdentity(error, expectedURI: target)
            #expect(reason?.contains("未能读取文件身份") == true)
            #expect(error.localizedDescription.contains("身份"))
            #expect(error.localizedDescription.contains("人工确认"))
        }

        // Target untouched, no snapshot, transaction restored.
        #expect(localData("r3-06/unknown.txt") == Data("CREATED".utf8))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(manager.undoStack.last?.createFileIdentityStrength == .unknown)
        #expect(trackedIdentity(of: manager.undoStack.last)?.isEmpty == true)
    }

    @Test("R3-06: weak remote identity refuses undo even for a same-size/same-mtime in-place edit")
    func weakRemoteIdentityRefusesSameSizeSameMtimeEdit() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let wrapper = R3RemoteWrapperProvider(inner: inner)
        wrapper.setForceWeakIdentity(true)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(wrapper)
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/weak.txt")

        try await manager.performCreateFile(at: note, contents: Data("111111".utf8))
        let creationToken = try #require(trackedIdentity(of: manager.undoStack.last))
        let transaction = try #require(manager.undoStack.last)
        #expect(transaction.createFileIdentityStrength == .weak)
        #expect(!creationToken.isEmpty)

        // Same-size, same-mtime in-place edit: the provider token is unchanged, but the recorded
        // strength is weak, so undo must still refuse instead of deleting.
        let edit = Data("222222".utf8)
        inner.seedFile(host: "mock", path: "/docs/weak.txt", data: edit, modifiedAt: nil)
        let probedAfterEdit = try await router.probeItem(at: note)
        #expect(probedAfterEdit?.fileIdentity == creationToken)
        #expect(probedAfterEdit?.effectiveIdentityStrength == .weak)
        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoError.unverifiableFileIdentity for a weak same-size edit")
        } catch {
            let reason = expectUnverifiableIdentity(error, expectedURI: note)
            #expect(reason?.contains("弱身份") == true)
            #expect(error.localizedDescription.contains("身份"))
            #expect(error.localizedDescription.contains("人工确认"))
        }
        #expect(inner.fileData(host: "mock", path: "/docs/weak.txt") == edit)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(trackedIdentity(of: manager.undoStack.last) == creationToken)
        #expect(manager.undoStack.last?.createFileIdentityStrength == .weak)

        // A fresh replacement with the same metadata is likewise refused as unverifiable.
        let replacement = Data("333333".utf8)
        inner.seedFile(host: "mock", path: "/docs/weak.txt", data: replacement, modifiedAt: nil, freshIdentity: true)
        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoError.unverifiableFileIdentity for a weak replacement")
        } catch {
            _ = expectUnverifiableIdentity(error, expectedURI: note)
        }
        #expect(inner.fileData(host: "mock", path: "/docs/weak.txt") == replacement)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R3-06: strong remote edit undo/redo passes the recorded token to the conditional delete")
    func strongRemoteUndoConditionalDeleteUsesExpectedIdentity() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let wrapper = R3RemoteWrapperProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(wrapper)
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/note.md")

        try await manager.performCreateFile(at: note, contents: Data("initial".utf8))
        let creationToken = try #require(trackedIdentity(of: manager.undoStack.last))
        #expect(manager.undoStack.last?.createFileIdentityStrength == .strong)
        let identityAtCreation = try await router.probeItem(at: note)?.fileIdentity
        #expect(creationToken == identityAtCreation)

        // In-place edit keeps the strong token.
        let edit1 = AuditTestSupport.deterministicData(count: 300 * 1024, seed: 211)
        inner.seedFile(host: "mock", path: "/docs/note.md", data: edit1)
        #expect(try await router.probeItem(at: note)?.fileIdentity == creationToken)

        _ = try await manager.undo()
        #expect(!inner.hasNode(host: "mock", path: "/docs/note.md"))
        let deleteCalls = wrapper.deleteIfMatchesCalls()
        #expect(deleteCalls.count == 1)
        #expect(deleteCalls.first?.path == "/docs/note.md")
        #expect(deleteCalls.first?.identity == creationToken)
        #expect(snapshotFiles().count == 1)
        let redoTx = try #require(manager.redoStack.last)
        #expect(trackedIdentity(of: redoTx) == creationToken)
        #expect(redoTx.createFileIdentityStrength == .strong)

        // Redo restores the snapshot and records the new strong identity.
        _ = try await manager.redo()
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == edit1)
        #expect(snapshotFiles().isEmpty)
        let restoredToken = try #require(trackedIdentity(of: manager.undoStack.last))
        let probedRestored = try await router.probeItem(at: note)?.fileIdentity
        #expect(restoredToken == probedRestored)
        #expect(!restoredToken.isEmpty)
        #expect(manager.undoStack.last?.createFileIdentityStrength == .strong)

        // Second undo passes the NEW token (not the stale creation token) to the conditional delete.
        _ = try await manager.undo()
        let secondCalls = wrapper.deleteIfMatchesCalls()
        #expect(secondCalls.count == 2)
        #expect(secondCalls.last?.identity == restoredToken)
        #expect(secondCalls.last?.identity != creationToken)
        #expect(!inner.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(snapshotFiles().count == 1)
    }

    @Test("R3-06: remote identity change during snapshot is refused, target intact, snapshot discarded")
    func remoteIdentityChangeDuringSnapshotRefusesAndDiscardsSnapshot() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let wrapper = R3RemoteWrapperProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(wrapper)
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/note.md")

        try await manager.performCreateFile(at: note, contents: Data("initial".utf8))
        let creationToken = try #require(trackedIdentity(of: manager.undoStack.last))
        let edited = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 213)
        inner.seedFile(host: "mock", path: "/docs/note.md", data: edited)

        // Arm a one-shot hook that fires after the initial undo probe resolves: the object is
        // replaced (same bytes, fresh identity) while the snapshot is taken. The post-snapshot
        // revalidation must notice the change and refuse the delete.
        wrapper.setNextProbeHook { _ in
            inner.seedFile(host: "mock", path: "/docs/note.md", data: edited, modifiedAt: nil, freshIdentity: true)
        }
        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when the remote identity changed during the snapshot")
        } catch {
            let message = expectUndoConflict(error)
            #expect(message?.contains("远程文件在快照期间发生变化") == true)
            #expect(message?.contains("已拒绝删除") == true)
        }

        let currentToken = try await router.probeItem(at: note)?.fileIdentity
        #expect(currentToken != nil)
        #expect(currentToken != creationToken)
        // Target intact, snapshot discarded, delete never attempted, transaction restored.
        #expect(inner.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == edited)
        #expect(wrapper.deleteIfMatchesCalls().isEmpty)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(trackedIdentity(of: manager.undoStack.last) == creationToken)
        #expect(manager.undoStack.last?.createFileIdentityStrength == .strong)
    }

    @Test("R3-06: conditional-delete identity mismatch (412) refuses, keeps the target, and discards the snapshot")
    func remoteConditionalDeleteIdentityMismatchRefuses() async throws {
        let inner = AuditRemoteProvider(scheme: .sftp)
        inner.seedDirectory(host: "mock", path: "/docs")
        let wrapper = R3RemoteWrapperProvider(inner: inner)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(wrapper)
        let manager = makeManager(router: router)
        let note = mockURI("mock", "/docs/note.md")

        try await manager.performCreateFile(at: note, contents: Data("initial".utf8))
        let creationToken = try #require(trackedIdentity(of: manager.undoStack.last))

        // The conditional delete failed atomically (e.g. If-Match 412) even though the re-probe
        // just before it matched: the target must be kept, the snapshot removed and the transaction
        // restored so it can be retried.
        wrapper.setForceIdentityMismatch(true)
        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when the conditional delete reports identityMismatch")
        } catch {
            let message = expectUndoConflict(error)
            #expect(message?.contains("身份") == true)
            #expect(message?.contains("变化") == true)
        }
        #expect(wrapper.deleteIfMatchesCalls().map(\.identity) == [creationToken])
        #expect(inner.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(inner.fileData(host: "mock", path: "/docs/note.md") == Data("initial".utf8))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(trackedIdentity(of: manager.undoStack.last) == creationToken)

        // Retry once the transient mismatch is cleared.
        wrapper.setForceIdentityMismatch(false)
        _ = try await manager.undo()
        #expect(wrapper.deleteIfMatchesCalls().map(\.identity) == [creationToken, creationToken])
        #expect(!inner.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(snapshotFiles().count == 1)
        #expect(manager.redoStack.count == 1)
    }

    @Test("R3-06: createFileIdentityStrength round-trips through Codable and legacy token prefixes stay conservative")
    func identityStrengthCodableAndLegacyPrefixFallback() async throws {
        // Explicit strength is encoded; nil strength is omitted (old payload shape).
        let tracked = UndoTransaction.createFileTracked(
            uri: localURI("r3-06/codec/a.txt"),
            contents: Data("A".utf8),
            identity: "local:1:2:3",
            strength: .strong
        )
        let encoded = try JSONEncoder().encode(tracked)
        #expect(String(decoding: encoded, as: UTF8.self).contains("createFileIdentityStrength"))
        let decoded = try JSONDecoder().decode(UndoTransaction.self, from: encoded)
        #expect(decoded.createFileIdentityStrength == .strong)
        #expect(decoded.operation == tracked.operation)

        let legacy = UndoTransaction.createFileTracked(
            uri: localURI("r3-06/codec/b.txt"),
            identity: "local:1:2:3"
        )
        let legacyData = try JSONEncoder().encode(legacy)
        #expect(!String(decoding: legacyData, as: UTF8.self).contains("createFileIdentityStrength"))
        #expect(try JSONDecoder().decode(UndoTransaction.self, from: legacyData).createFileIdentityStrength == nil)

        // An old payload without the key decodes with nil strength.
        var object = try #require(try JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
        object.removeValue(forKey: "createFileIdentityStrength")
        let oldData = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder().decode(UndoTransaction.self, from: oldData).createFileIdentityStrength == nil)

        // Legacy snapshot-tracked helper also accepts the strength parameter.
        let snapshot = UndoTransaction.createFileSnapshotTracked(
            uri: localURI("r3-06/codec/c.txt"),
            snapshotPath: "snap-c",
            identity: "local:1:2:4",
            strength: .weak
        )
        #expect(snapshot.createFileIdentityStrength == .weak)

        // Prefix fallback: a nil-strength tracked transaction with a `local:` token is treated as
        // strong, verified against the live local inode, and undone.
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let target = try writeLocal("r3-06/prefix-local.txt", data: Data("PREFIX-LOCAL".utf8))
        let localToken = try #require(try await router.probeItem(at: target)?.fileIdentity)
        #expect(localToken.hasPrefix("local:"))
        manager.record(UndoTransaction.createFileTracked(
            uri: target,
            contents: Data("PREFIX-LOCAL".utf8),
            identity: localToken
        ))
        #expect(manager.undoStack.last?.createFileIdentityStrength == nil)
        _ = try await manager.undo()
        #expect(!localFileExists("r3-06/prefix-local.txt"))
        #expect(snapshotFiles().count == 1)
        #expect(manager.redoStack.last?.createFileIdentityStrength == .strong)
        _ = try await manager.redo()
        #expect(localData("r3-06/prefix-local.txt") == Data("PREFIX-LOCAL".utf8))
        #expect(snapshotFiles().isEmpty)

        // ...while a nil-strength tracked transaction with a `meta:` token is treated as weak and
        // refused, regardless of the current file contents.
        let weakManager = makeManager(router: router)
        let weakTarget = try writeLocal("r3-06/prefix-meta.txt", data: Data("META".utf8))
        weakManager.record(UndoTransaction.createFileTracked(
            uri: weakTarget,
            contents: Data("META".utf8),
            identity: "meta:regularFile:4:-"
        ))
        do {
            _ = try await weakManager.undo()
            Issue.record("Expected UndoError.unverifiableFileIdentity for a meta: fallback token")
        } catch {
            let reason = expectUnverifiableIdentity(error, expectedURI: weakTarget)
            #expect(reason?.contains("弱身份") == true)
        }
        #expect(localData("r3-06/prefix-meta.txt") == Data("META".utf8))
        #expect(weakManager.undoStack.count == 1)
        #expect(weakManager.redoStack.isEmpty)
    }

    // MARK: - R3-11: S3 prefix move partial failure compensation in AtomicBatchMover

    @Test("R3-11: S3 fast-path prefix move partial failure restores deleted source objects and clears the destination")
    func s3FastPathPrefixPartialFailureCompensates() async throws {
        let (router, provider) = makeR3S3Router()
        provider.seedDirectory("/src/")
        provider.seedObject("/src/a.txt", data: Data("A".utf8))
        provider.seedObject("/src/sub/b.txt", data: Data("B".utf8))
        let before = provider.keys()

        // Fail while deleting the source marker: every object was copied AND deleted, so
        // compensation must move the destination copies back and then restore the marker.
        provider.setPartialPlan { source, destination, deleteOrder in
            guard source.path == "/src/", destination.path == "/dst/", deleteOrder.contains("/src/") else {
                return nil
            }
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: "/src/",
                underlyingDescription: "injected fast-path prefix delete failure"
            )
        }

        do {
            try await AtomicBatchMover.execute(
                pairs: [RenamePair(from: s3URI("/src/"), to: s3URI("/dst/"))],
                router: router
            )
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let error as S3PrefixMovePartialError {
            #expect(error.underlyingDescription == "injected fast-path prefix delete failure")
            #expect(error.deletedSourceObjects.count == 2)
            #expect(error.copiedObjects.count == 3)
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(error)")
        }

        #expect(provider.keys() == before)
        #expect(provider.objectData("/src/a.txt") == Data("A".utf8))
        #expect(provider.objectData("/src/sub/b.txt") == Data("B".utf8))
        #expect(!provider.hasPrefix("/dst/"))
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R3-11: S3 fast-path prefix move partial failure with a deleted marker restores the marker from its destination copy")
    func s3FastPathPrefixPartialFailureRestoresDeletedMarker() async throws {
        let (router, provider) = makeR3S3Router()
        provider.seedDirectory("/src/")
        provider.seedObject("/src/a.txt", data: Data("A".utf8))
        let before = provider.keys()

        // Delete markers first, then objects: the marker is deleted before the object delete fails.
        // Compensation removes the extra destination object and moves the destination marker back.
        provider.setDeleteMarkersFirst(true)
        provider.setPartialPlan { source, destination, deleteOrder in
            guard source.path == "/src/", destination.path == "/dst/", deleteOrder.first == "/src/" else {
                return nil
            }
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: "/src/a.txt",
                underlyingDescription: "injected marker-first delete failure"
            )
        }

        do {
            try await AtomicBatchMover.execute(
                pairs: [RenamePair(from: s3URI("/src/"), to: s3URI("/dst/"))],
                router: router
            )
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let error as S3PrefixMovePartialError {
            #expect(error.deletedSourceObjects == [s3URI("/src/")])
            #expect(error.underlyingDescription == "injected marker-first delete failure")
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(error)")
        }

        #expect(provider.keys() == before)
        #expect(provider.nodeKind("/src/") == .folder)
        #expect(provider.objectData("/src/a.txt") == Data("A".utf8))
        #expect(!provider.hasPrefix("/dst/"))
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R3-11: S3 object-move partial failure removes the extra destination copy and keeps the source")
    func s3ObjectMovePartialFailureRemovesExtraDestinationCopy() async throws {
        let (router, provider) = makeR3S3Router()
        provider.seedObject("/src.txt", data: Data("SRC".utf8))
        let before = provider.keys()

        provider.setPartialPlan { source, destination, deleteOrder in
            guard source.path == "/src.txt", destination.path == "/dst.txt", deleteOrder == ["/src.txt"] else {
                return nil
            }
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: "/src.txt",
                underlyingDescription: "injected object delete failure"
            )
        }

        do {
            try await AtomicBatchMover.execute(
                pairs: [RenamePair(from: s3URI("/src.txt"), to: s3URI("/dst.txt"))],
                router: router
            )
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let error as S3PrefixMovePartialError {
            #expect(error.deletedSourceObjects.isEmpty)
            #expect(error.copiedObjects == [S3ObjectMoveRecord(source: s3URI("/src.txt"), destination: s3URI("/dst.txt"))])
            #expect(error.underlyingDescription == "injected object delete failure")
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(error)")
        }

        #expect(provider.keys() == before)
        #expect(provider.objectData("/src.txt") == Data("SRC".utf8))
        #expect(provider.objectData("/dst.txt") == nil)
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R3-11: S3 phase-1 staging partial failure compensates the failed pair and rolls back staged pairs")
    func s3Phase1PartialFailureCompensates() async throws {
        let (router, provider) = makeR3S3Router()
        provider.seedDirectory("/a/")
        provider.seedObject("/a/a.txt", data: Data("AAA".utf8))
        provider.seedDirectory("/b/")
        provider.seedObject("/b/b.txt", data: Data("BBB".utf8))
        let before = provider.keys()

        provider.setPartialPlan { source, destination, deleteOrder in
            guard source.path == "/b/", destination.path.contains(".folio-stage-"), deleteOrder.contains("/b/") else {
                return nil
            }
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: "/b/",
                underlyingDescription: "injected phase-1 prefix delete failure"
            )
        }

        do {
            try await AtomicBatchMover.execute(pairs: [
                RenamePair(from: s3URI("/a/"), to: s3URI("/c/")),
                RenamePair(from: s3URI("/b/"), to: s3URI("/d/"))
            ], router: router)
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let error as S3PrefixMovePartialError {
            #expect(error.underlyingDescription == "injected phase-1 prefix delete failure")
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(error)")
        }

        #expect(provider.keys() == before)
        #expect(provider.objectData("/a/a.txt") == Data("AAA".utf8))
        #expect(provider.objectData("/b/b.txt") == Data("BBB".utf8))
        #expect(!provider.hasPrefix("/c/"))
        #expect(!provider.hasPrefix("/d/"))
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R3-11: S3 phase-2 finalize partial failure compensates the failed pair and rolls back finalized/staged pairs")
    func s3Phase2PartialFailureCompensates() async throws {
        let (router, provider) = makeR3S3Router()
        provider.seedDirectory("/a/")
        provider.seedObject("/a/a.txt", data: Data("AAA".utf8))
        provider.seedDirectory("/b/")
        provider.seedObject("/b/b.txt", data: Data("BBB".utf8))
        let before = provider.keys()

        provider.setPartialPlan { source, destination, deleteOrder in
            // Match only the finalize move of the second staged prefix into /d/.
            guard source.path.contains(".folio-stage-"), destination.path == "/d/", deleteOrder.contains(source.path) else {
                return nil
            }
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: source.path,
                underlyingDescription: "injected phase-2 prefix delete failure"
            )
        }

        do {
            try await AtomicBatchMover.execute(pairs: [
                RenamePair(from: s3URI("/a/"), to: s3URI("/c/")),
                RenamePair(from: s3URI("/b/"), to: s3URI("/d/"))
            ], router: router)
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let error as S3PrefixMovePartialError {
            #expect(error.underlyingDescription == "injected phase-2 prefix delete failure")
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(error)")
        }

        #expect(provider.keys() == before)
        #expect(provider.objectData("/a/a.txt") == Data("AAA".utf8))
        #expect(provider.objectData("/b/b.txt") == Data("BBB".utf8))
        #expect(!provider.hasPrefix("/c/"))
        #expect(!provider.hasPrefix("/d/"))
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R3-11: S3 success path is unaffected by partial-move compensation")
    func s3SuccessPathUnaffected() async throws {
        let (router, provider) = makeR3S3Router()
        provider.seedDirectory("/a/")
        provider.seedObject("/a/a.txt", data: Data("AAA".utf8))

        // Single fast-path prefix move.
        try await AtomicBatchMover.execute(
            pairs: [RenamePair(from: s3URI("/a/"), to: s3URI("/c/"))],
            router: router
        )
        #expect(provider.objectData("/c/a.txt") == Data("AAA".utf8))
        #expect(provider.nodeKind("/c/") == .folder)
        #expect(!provider.hasPrefix("/a/"))
        #expect(provider.stageLeftovers().isEmpty)

        // Two-pair two-phase batch move.
        provider.seedDirectory("/b/")
        provider.seedObject("/b/b.txt", data: Data("BBB".utf8))
        provider.seedDirectory("/x/")
        provider.seedObject("/x/x.txt", data: Data("XXX".utf8))
        try await AtomicBatchMover.execute(pairs: [
            RenamePair(from: s3URI("/b/"), to: s3URI("/d/")),
            RenamePair(from: s3URI("/x/"), to: s3URI("/y/"))
        ], router: router)
        #expect(provider.objectData("/d/b.txt") == Data("BBB".utf8))
        #expect(provider.objectData("/y/x.txt") == Data("XXX".utf8))
        #expect(!provider.hasPrefix("/b/"))
        #expect(!provider.hasPrefix("/x/"))
        #expect(provider.stageLeftovers().isEmpty)
    }

    @Test("R3-11: S3 partial-move compensation failure is surfaced as AtomicBatchRollbackError with both causes")
    func s3PartialMoveCompensationFailureWrapsRollbackError() async throws {
        let (router, provider) = makeR3S3Router()
        provider.seedDirectory("/src/")
        provider.seedObject("/src/a.txt", data: Data("A".utf8))

        provider.setPartialPlan { source, destination, deleteOrder in
            guard source.path == "/src/", destination.path == "/dst/", deleteOrder.contains("/src/") else {
                return nil
            }
            return R3S3StatefulProvider.PartialPlan(
                failAtSourceKey: "/src/",
                underlyingDescription: "injected fast-path prefix failure"
            )
        }
        // The compensating move of the deleted source object back from /dst/ fails as well.
        provider.setMoveError { from, to in
            if from.path == "/dst/a.txt", to.path == "/src/a.txt" {
                return .remoteError("injected compensation move failure")
            }
            return nil
        }

        do {
            try await AtomicBatchMover.execute(
                pairs: [RenamePair(from: s3URI("/src/"), to: s3URI("/dst/"))],
                router: router
            )
            Issue.record("Expected AtomicBatchRollbackError")
        } catch let error as AtomicBatchRollbackError {
            #expect(error.originalDescription.contains("injected fast-path prefix failure"))
            #expect(error.rollbackFailures.contains { $0.contains("injected compensation move failure") })
            let description = try #require(error.errorDescription)
            #expect(description.contains("injected fast-path prefix failure"))
            #expect(description.contains("injected compensation move failure"))
            #expect(description.contains("回滚"))
        } catch {
            Issue.record("Expected AtomicBatchRollbackError, got \(error)")
        }

        // Compensation failed: the deleted source object stays stranded at the destination copy and
        // the destination marker cannot be removed while it still holds that object.
        #expect(provider.objectData("/src/a.txt") == nil)
        #expect(provider.objectData("/dst/a.txt") == Data("A".utf8))
        #expect(provider.nodeKind("/src/") == .folder)
        #expect(provider.nodeKind("/dst/") == .folder)
        #expect(provider.stageLeftovers().isEmpty)
    }

    // MARK: - R3-14: Move undo/redo compensation and history consistency

    @Test("R3-14: undo move auto-compensates when recreating a removed empty directory fails")
    func undoMoveAutoCompensatesOnDirectoryCreateFailure() async throws {
        let provider = R3LocalWrapperProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)

        let srcFile = try writeLocal("r3-14/undo-comp/src/a.txt", data: Data("A".utf8))
        let srcRoot = try makeLocalDir("r3-14/undo-comp/src")
        let empty1 = try makeLocalDir("r3-14/undo-comp/src/empty1")
        let empty2 = try makeLocalDir("r3-14/undo-comp/src/empty2")
        let dstDir = try makeLocalDir("r3-14/undo-comp/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: empty1)
        try await router.removeEmptyDirectory(at: empty2)
        try await router.removeEmptyDirectory(at: srcRoot)
        #expect(!localFileExists("r3-14/undo-comp/src"))
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [srcRoot, empty1, empty2]))
        let original = try #require(manager.undoStack.last)

        // Fail forward: creating the 2nd removed empty directory fails during undo (the file pair
        // was already moved back and the first empty dir was already recreated).
        provider.setCreateDirectoryError { uri in
            uri == empty2 ? .remoteError("injected undo createDirectory failure") : nil
        }
        do {
            _ = try await manager.undo()
            Issue.record("Expected the injected createDirectory failure")
        } catch let error as UndoCompensationError {
            Issue.record("Expected compensation to succeed, got UndoCompensationError: \(error)")
        } catch {
            #expect(error.localizedDescription.contains("injected undo createDirectory failure"))
        }

        // Disk is exactly the pre-undo state: the file is back at the destination and every removed
        // directory (including the parent recreated by the moved-back file) is gone again.
        #expect(localData("r3-14/undo-comp/dst/a.txt") == Data("A".utf8))
        #expect(!localFileExists("r3-14/undo-comp/src/a.txt"))
        #expect(!localFileExists("r3-14/undo-comp/src"))
        #expect(!localFileExists("r3-14/undo-comp/src/empty1"))
        #expect(!localFileExists("r3-14/undo-comp/src/empty2"))
        // The full transaction is restored on the undo stack; nothing moved to redo.
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
        #expect(manager.undoStack.last?.id == original.id)
        #expect(manager.undoStack.last?.operation == original.operation)
        #expect(Set(manager.undoStack.last?.removedEmptyDirectories ?? []) == Set([srcRoot, empty1, empty2]))

        // Clearing the failure lets the same transaction be undone again.
        provider.setCreateDirectoryError(nil)
        _ = try await manager.undo()
        #expect(localData("r3-14/undo-comp/src/a.txt") == Data("A".utf8))
        #expect(!localFileExists("r3-14/undo-comp/dst/a.txt"))
        #expect(isLocalDirectory("r3-14/undo-comp/src"))
        #expect(isLocalDirectory("r3-14/undo-comp/src/empty1"))
        #expect(isLocalDirectory("r3-14/undo-comp/src/empty2"))
        #expect(manager.undoStack.isEmpty)
        #expect(manager.redoStack.count == 1)
    }

    @Test("R3-14: redo move auto-compensates when removing a recreated empty directory fails")
    func redoMoveAutoCompensatesOnDirectoryRemoveFailure() async throws {
        let provider = R3LocalWrapperProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)

        let srcFile = try writeLocal("r3-14/redo-comp/src/a.txt", data: Data("A".utf8))
        let srcRoot = try makeLocalDir("r3-14/redo-comp/src")
        let empty1 = try makeLocalDir("r3-14/redo-comp/src/empty1")
        let empty2 = try makeLocalDir("r3-14/redo-comp/src/empty2")
        let dstDir = try makeLocalDir("r3-14/redo-comp/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: empty1)
        try await router.removeEmptyDirectory(at: empty2)
        try await router.removeEmptyDirectory(at: srcRoot)
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [srcRoot, empty1, empty2]))

        // Undo succeeds first, leaving the files and recreated dirs at the source.
        _ = try await manager.undo()
        #expect(localData("r3-14/redo-comp/src/a.txt") == Data("A".utf8))
        #expect(isLocalDirectory("r3-14/redo-comp/src/empty1"))
        #expect(isLocalDirectory("r3-14/redo-comp/src/empty2"))
        let original = try #require(manager.redoStack.last)

        // Fail forward: the LAST directory in deepest-first order (the source root) fails rmdir.
        provider.setRemoveEmptyDirectoryError { uri in
            uri == srcRoot ? .remoteError("injected redo removeEmptyDirectory failure") : nil
        }
        do {
            _ = try await manager.redo()
            Issue.record("Expected the injected removeEmptyDirectory failure")
        } catch let error as UndoCompensationError {
            Issue.record("Expected compensation to succeed, got UndoCompensationError: \(error)")
        } catch {
            #expect(error.localizedDescription.contains("injected redo removeEmptyDirectory failure"))
        }

        // Compensation recreated the two removed empty dirs and moved the file back. The disk is
        // exactly the post-undo state again.
        #expect(localData("r3-14/redo-comp/src/a.txt") == Data("A".utf8))
        #expect(!localFileExists("r3-14/redo-comp/dst/a.txt"))
        #expect(isLocalDirectory("r3-14/redo-comp/src"))
        #expect(isLocalDirectory("r3-14/redo-comp/src/empty1"))
        #expect(isLocalDirectory("r3-14/redo-comp/src/empty2"))
        #expect(manager.redoStack.count == 1)
        #expect(manager.undoStack.isEmpty)
        #expect(manager.redoStack.last?.id == original.id)
        #expect(manager.redoStack.last?.operation == original.operation)

        // Clearing the failure lets redo complete.
        provider.setRemoveEmptyDirectoryError(nil)
        _ = try await manager.redo()
        #expect(localData("r3-14/redo-comp/dst/a.txt") == Data("A".utf8))
        #expect(!localFileExists("r3-14/redo-comp/src"))
        #expect(!localFileExists("r3-14/redo-comp/src/empty1"))
        #expect(!localFileExists("r3-14/redo-comp/src/empty2"))
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("R3-14: undo compensation failure surfaces UndoCompensationError with only the remaining work")
    func undoCompensationFailureSurfacesRemainingTransaction() async throws {
        let provider = R3LocalWrapperProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)

        let srcFile = try writeLocal("r3-14/undo-fail/src/a.txt", data: Data("A".utf8))
        let srcRoot = try makeLocalDir("r3-14/undo-fail/src")
        let empty1 = try makeLocalDir("r3-14/undo-fail/src/empty1")
        let empty2 = try makeLocalDir("r3-14/undo-fail/src/empty2")
        let dstDir = try makeLocalDir("r3-14/undo-fail/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: empty1)
        try await router.removeEmptyDirectory(at: empty2)
        try await router.removeEmptyDirectory(at: srcRoot)
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [srcRoot, empty1, empty2]))
        let original = try #require(manager.undoStack.last)

        // Forward failure: creating empty2 fails after the pair moved back and empty1 was created.
        provider.setCreateDirectoryError { uri in
            uri == empty2 ? .remoteError("injected undo createDirectory failure") : nil
        }
        // Compensation failure: moving the already-restored file back to its destination fails.
        // (The source parent still holds the file, so its directory removal also fails as non-empty.)
        provider.setMoveError { from, to in
            (from == srcFile && to == dstFile) ? .remoteError("injected compensation move failure") : nil
        }

        var capturedError: UndoCompensationError?
        do {
            _ = try await manager.undo()
            Issue.record("Expected UndoCompensationError")
        } catch let error as UndoCompensationError {
            capturedError = error
        } catch {
            Issue.record("Expected UndoCompensationError, got \(error)")
        }
        let compensationError = try #require(capturedError)
        #expect(compensationError.underlyingDescription.contains("injected undo createDirectory failure"))
        #expect(compensationError.compensationFailures.contains { $0.contains("injected compensation move failure") })
        #expect(compensationError.compensationFailures.contains { $0.contains("移除本次撤销新建的空文件夹") && $0.contains("非空") })

        // The remaining transaction matches reality: the file is already back at its source (so the
        // pair needs no further undo), while both empty dirs are still missing.
        let remaining = try #require(compensationError.remainingTransaction)
        #expect(remaining.id != original.id)
        if case .move(let pairs) = remaining.operation {
            #expect(pairs.isEmpty)
        } else {
            Issue.record("Expected a remaining .move transaction, got \(remaining.operation)")
        }
        #expect(remaining.removedEmptyDirectories == [empty1, empty2])
        #expect(remaining.operation != original.operation)

        #expect(localData("r3-14/undo-fail/src/a.txt") == Data("A".utf8))
        #expect(!localFileExists("r3-14/undo-fail/dst/a.txt"))
        #expect(isLocalDirectory("r3-14/undo-fail/src"))
        #expect(!localFileExists("r3-14/undo-fail/src/empty1"))
        #expect(!localFileExists("r3-14/undo-fail/src/empty2"))

        // Only the remaining transaction is on the undo stack; the stale full transaction is gone.
        #expect(manager.undoStack.count == 1)
        #expect(manager.undoStack.last?.id == remaining.id)
        #expect(manager.undoStack.last?.operation == remaining.operation)
        #expect(manager.undoStack.last?.removedEmptyDirectories == [empty1, empty2])
        #expect(manager.redoStack.isEmpty)

        // Retrying after the failures are cleared completes only the remaining work.
        provider.setCreateDirectoryError(nil)
        provider.setMoveError(nil)
        _ = try await manager.undo()
        #expect(localData("r3-14/undo-fail/src/a.txt") == Data("A".utf8))
        #expect(isLocalDirectory("r3-14/undo-fail/src/empty1"))
        #expect(isLocalDirectory("r3-14/undo-fail/src/empty2"))
        #expect(manager.undoStack.isEmpty)
        #expect(manager.redoStack.count == 1)
        #expect(manager.redoStack.last?.id == remaining.id)
    }

    @Test("R3-14: redo compensation failure surfaces UndoCompensationError with only the remaining redo work")
    func redoCompensationFailureSurfacesRemainingTransaction() async throws {
        let provider = R3LocalWrapperProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let manager = makeManager(router: router)

        let srcFile = try writeLocal("r3-14/redo-fail/src/a.txt", data: Data("A".utf8))
        let srcRoot = try makeLocalDir("r3-14/redo-fail/src")
        let empty1 = try makeLocalDir("r3-14/redo-fail/src/empty1")
        let empty2 = try makeLocalDir("r3-14/redo-fail/src/empty2")
        let dstDir = try makeLocalDir("r3-14/redo-fail/dst")
        let dstFile = dstDir.appendingPathComponent("a.txt")
        let pair = RenamePair(from: srcFile, to: dstFile)

        try await AtomicBatchMover.execute(pairs: [pair], router: router)
        try await router.removeEmptyDirectory(at: empty1)
        try await router.removeEmptyDirectory(at: empty2)
        try await router.removeEmptyDirectory(at: srcRoot)
        manager.record(.move(pairs: [pair], removedEmptyDirectories: [srcRoot, empty1, empty2]))
        _ = try await manager.undo()
        let original = try #require(manager.redoStack.last)

        // Forward failure: removing the last dir (the source root) fails during redo.
        provider.setRemoveEmptyDirectoryError { uri in
            uri == srcRoot ? .remoteError("injected redo removeEmptyDirectory failure") : nil
        }
        // Compensation failure: recreating the first removed empty dir fails; empty2 is recreated
        // and the pair is moved back.
        provider.setCreateDirectoryError { uri in
            uri == empty1 ? .remoteError("injected compensation createDirectory failure") : nil
        }

        var capturedError: UndoCompensationError?
        do {
            _ = try await manager.redo()
            Issue.record("Expected UndoCompensationError")
        } catch let error as UndoCompensationError {
            capturedError = error
        } catch {
            Issue.record("Expected UndoCompensationError, got \(error)")
        }
        let compensationError = try #require(capturedError)
        #expect(compensationError.underlyingDescription.contains("injected redo removeEmptyDirectory failure"))
        #expect(compensationError.compensationFailures.contains { $0.contains("injected compensation createDirectory failure") })

        // Remaining redo work from live probes: the pair still sits at its source (src exists,
        // dst absent), empty2 was recreated empty, and the source root (src) currently holds that
        // file but will become empty once the remaining pair moves out — so both must be in the
        // remaining transaction for a retry to reach the exact post-redo state (R3-14).
        let remaining = try #require(compensationError.remainingTransaction)
        #expect(remaining.id != original.id)
        if case .move(let pairs) = remaining.operation {
            #expect(pairs == [pair])
        } else {
            Issue.record("Expected a remaining .move transaction, got \(remaining.operation)")
        }
        #expect(remaining.removedEmptyDirectories == [srcRoot, empty2])

        #expect(localData("r3-14/redo-fail/src/a.txt") == Data("A".utf8))
        #expect(!localFileExists("r3-14/redo-fail/dst/a.txt"))
        #expect(!localFileExists("r3-14/redo-fail/src/empty1"))
        #expect(isLocalDirectory("r3-14/redo-fail/src/empty2"))
        #expect(manager.redoStack.count == 1)
        #expect(manager.redoStack.last?.id == remaining.id)
        #expect(manager.redoStack.last?.operation == remaining.operation)
        #expect(manager.redoStack.last?.removedEmptyDirectories == [srcRoot, empty2])
        #expect(manager.undoStack.isEmpty)

        // Retrying after the failures are cleared completes only the remaining work and reaches
        // the exact post-redo state (no leftover source root or empty directories).
        provider.setRemoveEmptyDirectoryError(nil)
        provider.setCreateDirectoryError(nil)
        _ = try await manager.redo()
        #expect(localData("r3-14/redo-fail/dst/a.txt") == Data("A".utf8))
        #expect(!localFileExists("r3-14/redo-fail/src/a.txt"))
        #expect(!isLocalDirectory("r3-14/redo-fail/src"))
        #expect(!isLocalDirectory("r3-14/redo-fail/src/empty1"))
        #expect(!isLocalDirectory("r3-14/redo-fail/src/empty2"))
        #expect(manager.redoStack.isEmpty)
        #expect(manager.undoStack.count == 1)
    }
}

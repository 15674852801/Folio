import AppKit
import CryptoKit
import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - Shared Audit Support (TransferSafetyAuditTests + UndoSnapshotAuditTests)
//
// `AuditRemoteProvider` models a remote protocol with independent per-host stores so two host
// values ("bookmark-a" / "bookmark-b") behave like two same-protocol bookmarks on independent
// servers. It records every stream/delete/move call and supports deterministic failure injection
// (open errors, mid-chunk read/write failures, slow streams, commit failures, probe/list errors,
// verification-listing failures) so audit regression tests never depend on timing or the network.

final class AuditReadStream: FileReadStream, @unchecked Sendable {
    struct Config: Sendable {
        var declaredTotalBytes: Int64?
        var throwAfterBytes: Int?
        var error: VFSError?
        var delayNanoseconds: UInt64 = 0
        /// When set, only this many leading bytes are actually yielded to the reader, while
        /// `totalBytes` still reports the full declared/untrimmed length (R2-04 short-read tests).
        var yieldLimit: Int? = nil
    }

    private let data: Data
    private let config: Config
    private let lock = NSLock()
    private var offset = 0
    private var closeCount = 0
    private let fullByteCount: Int

    var totalBytes: Int64? { config.declaredTotalBytes ?? Int64(fullByteCount) }
    var closeCalls: Int { lock.withLock { closeCount } }

    init(data: Data, config: Config) {
        self.fullByteCount = data.count
        if let yieldLimit = config.yieldLimit {
            self.data = Data(data.prefix(max(0, yieldLimit)))
        } else {
            self.data = data
        }
        self.config = config
    }

    func read(maxLength: Int) async throws -> Data {
        try Task.checkCancellation()
        if config.delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: config.delayNanoseconds)
        }
        try Task.checkCancellation()
        return try lock.withLock {
            if let failAfter = config.throwAfterBytes, offset >= failAfter {
                throw config.error ?? VFSError.ioError("injected read failure")
            }
            guard offset < data.count else { return Data() }
            var end = min(offset + maxLength, data.count)
            if let failAfter = config.throwAfterBytes {
                end = min(end, failAfter)
                if end <= offset {
                    throw config.error ?? VFSError.ioError("injected read failure")
                }
            }
            let chunk = data.subdata(in: offset..<end)
            offset = end
            return chunk
        }
    }

    func close() async throws {
        lock.withLock {
            closeCount += 1
            offset = data.count
        }
    }
}

final class AuditWriteStream: FileWriteStream, @unchecked Sendable {
    struct Config: Sendable {
        var writeFailureAtChunk: Int?
        var error: VFSError?
        var delayNanoseconds: UInt64 = 0
        /// R3-04: injected commit failure on `close()` (models a writer-close commit race).
        var closeError: VFSError?
        /// R3-04: runs inside `close()` before the commit, e.g. to install a competing object at the
        /// staging path so the failed close must not delete it.
        var beforeClose: (@Sendable () -> Void)?
    }

    private enum State {
        case open
        case committed
        case aborted
    }

    let host: String
    let path: String
    private let config: Config
    private weak var provider: AuditRemoteProvider?
    private let lock = NSLock()
    private var buffer = Data()
    private var writtenChunks = 0
    private var state: State = .open
    private var closeCount = 0
    private var abortCount = 0
    private var writeAttempts = 0

    var closeCalls: Int { lock.withLock { closeCount } }
    var abortCalls: Int { lock.withLock { abortCount } }
    var writeCalls: Int { lock.withLock { writeAttempts } }
    var committed: Bool { lock.withLock { if case .committed = state { return true }; return false } }

    init(host: String, path: String, config: Config, provider: AuditRemoteProvider) {
        self.host = host
        self.path = path
        self.config = config
        self.provider = provider
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        if config.delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: config.delayNanoseconds)
        }
        try Task.checkCancellation()
        let nextChunk: Int = lock.withLock {
            writeAttempts += 1
            return writtenChunks + 1
        }
        if let failAt = config.writeFailureAtChunk, nextChunk >= failAt {
            throw config.error ?? VFSError.remoteError("injected write failure")
        }
        lock.withLock {
            writtenChunks = nextChunk
            buffer.append(data)
        }
    }

    func close() async throws {
        let dataToCommit: Data? = lock.withLock {
            closeCount += 1
            guard state == .open else { return nil }
            return buffer
        }
        guard let dataToCommit else { return }
        config.beforeClose?()
        if let closeError = config.closeError {
            // Leave the stream open so a following `abort()` still applies and `committed` stays false.
            throw closeError
        }
        lock.withLock {
            if case .open = state {
                state = .committed
            }
        }
        provider?.commitWrite(host: host, path: path, data: dataToCommit)
    }

    func abort() async {
        lock.withLock {
            abortCount += 1
            if case .open = state {
                state = .aborted
            }
        }
    }
}

final class AuditRemoteProvider: FileSystemProvider, @unchecked Sendable {
    struct Node {
        var kind: FileKind
        var data: Data?
        var posixPermissions: Int?
        var modifiedAt: Date?
        var symlinkTarget: String?
        /// Stable identity/version token used by create-file undo to distinguish an in-place edit
        /// from an external delete-and-replace (R2-03).
        var identity: String = UUID().uuidString
    }

    struct WriteRecord {
        let label: String
        let stream: AuditWriteStream
    }

    let scheme: FileScheme
    let capabilities: ProviderCapabilities

    private let lock = NSLock()
    private var nodes: [String: Node] = [:]
    private var listCallCounts: [String: Int] = [:]
    private var openedReadLabels: [String] = []
    private var recordedWrites: [WriteRecord] = []
    private var recordedReadStreams: [String: AuditReadStream] = [:]
    private var recordedCreateDirectories: [String] = []
    private var recordedDeletes: [String] = []
    private var recordedRecursiveDirDeletes: [String] = []
    private var recordedRemoveEmptyDirectories: [String] = []
    private var recordedMoveCalls: [(from: String, to: String)] = []
    private var recordedTrashCalls: [String] = []
    private var recordedSymlinkCalls: [(label: String, target: String)] = []

    // Failure injection (all protected by `lock`).
    private var openReadErrors: [String: VFSError] = [:]
    private var removeEmptyDirectoryUnsupported = false
    private var readConfigs: [String: AuditReadStream.Config] = [:]
    private var writeConfigs: [String: AuditWriteStream.Config] = [:]
    private var readConfigProvider: (@Sendable (_ host: String, _ path: String) -> AuditReadStream.Config?)?
    private var writeConfigProvider: (@Sendable (_ host: String, _ path: String) -> AuditWriteStream.Config?)?
    private var metadataErrorsOnce: [String: VFSError] = [:]
    private var moveErrorProvider: (@Sendable (FileURI, FileURI) -> VFSError?)?
    private var listErrorProvider: (@Sendable (_ host: String, _ path: String, _ callIndex: Int, _ childCount: Int) -> VFSError?)?
    private var afterDeleteHook: (@Sendable (_ host: String, _ path: String) -> Void)?
    private var afterProbeHook: (@Sendable (_ host: String, _ path: String) async -> Void)?
    private var beforeOpenWriteHook: (@Sendable (_ host: String, _ path: String) async -> Void)?
    private var beforeCreateDirectoryExclusiveHook: (@Sendable (_ host: String, _ path: String) async -> Void)?
    private var beforeMoveHook: (@Sendable (_ from: FileURI, _ to: FileURI) async -> Void)?
    private var deleteErrorProvider: (@Sendable (_ host: String, _ path: String) -> VFSError?)?

    init(scheme: FileScheme = .webdav, capabilities: ProviderCapabilities = .remoteFull) {
        self.scheme = scheme
        self.capabilities = capabilities
    }

    // MARK: Key Normalization

    static func normalizePath(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path.hasPrefix("/") ? path : "/\(path)"
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func label(host: String, path: String) -> String {
        "\(host.lowercased())|\(normalizePath(path))"
    }

    private static func label(_ uri: FileURI) -> String {
        label(host: uri.host ?? "", path: uri.path)
    }

    // MARK: Seeding / Inspection

    func seedFile(
        host: String,
        path: String,
        data: Data,
        kind: FileKind = .regularFile,
        posixPermissions: Int? = nil,
        modifiedAt: Date? = nil,
        freshIdentity: Bool = false
    ) {
        let normalized = Self.normalizePath(path)
        lock.withLock {
            ensureParentsLocked(host: host, path: normalized)
            let key = Self.label(host: host, path: normalized)
            let existingIdentity = freshIdentity ? nil : nodes[key]?.identity
            nodes[key] = Node(
                kind: kind,
                data: data,
                posixPermissions: posixPermissions,
                modifiedAt: modifiedAt,
                identity: existingIdentity ?? UUID().uuidString
            )
        }
    }

    func seedDirectory(
        host: String,
        path: String,
        kind: FileKind = .folder,
        posixPermissions: Int? = nil,
        modifiedAt: Date? = nil,
        freshIdentity: Bool = false
    ) {
        let normalized = Self.normalizePath(path)
        guard normalized != "/" else { return }
        lock.withLock {
            ensureParentsLocked(host: host, path: normalized)
            let key = Self.label(host: host, path: normalized)
            let existingIdentity = freshIdentity ? nil : nodes[key]?.identity
            nodes[key] = Node(
                kind: kind,
                posixPermissions: posixPermissions,
                modifiedAt: modifiedAt,
                identity: existingIdentity ?? UUID().uuidString
            )
        }
    }

    /// Seeds a symbolic-link node (kind `.symlink`, no data) pointing at `target`.
    func seedSymlink(host: String, path: String, target: String) {
        let normalized = Self.normalizePath(path)
        lock.withLock {
            ensureParentsLocked(host: host, path: normalized)
            let key = Self.label(host: host, path: normalized)
            nodes[key] = Node(kind: .symlink, data: nil, symlinkTarget: target)
        }
    }

    func fileData(host: String, path: String) -> Data? {
        lock.withLock { nodes[Self.label(host: host, path: path)]?.data }
    }

    func hasNode(host: String, path: String) -> Bool {
        let normalized = Self.normalizePath(path)
        if normalized == "/" { return true }
        return lock.withLock { nodes[Self.label(host: host, path: normalized)] != nil }
    }

    func hasDirectory(host: String, path: String) -> Bool {
        let normalized = Self.normalizePath(path)
        if normalized == "/" { return true }
        return lock.withLock { nodes[Self.label(host: host, path: normalized)]?.kind.isPhysicalDirectory == true }
    }

    func nodeKind(host: String, path: String) -> FileKind? {
        lock.withLock { nodes[Self.label(host: host, path: path)]?.kind }
    }

    func symlinkTarget(host: String, path: String) -> String? {
        lock.withLock { nodes[Self.label(host: host, path: path)]?.symlinkTarget }
    }

    /// Snapshot of a subtree: `"/"` marks the root directory, `"rel/"` marks a directory,
    /// `"rel"` maps to file bytes. `nil`/empty means the subtree does not exist.
    func subtreeSnapshot(host: String, path: String) -> [String: Data] {
        let normalized = Self.normalizePath(path)
        let prefix = "\(host.lowercased())|"
        return lock.withLock {
            var result: [String: Data] = [:]
            for (key, node) in nodes where key.hasPrefix(prefix) {
                let nodePath = String(key.dropFirst(prefix.count))
                if nodePath == normalized {
                    if node.kind.isPhysicalDirectory {
                        result["/"] = Data()
                    } else {
                        result[""] = node.data ?? Data()
                    }
                } else if normalized == "/" || nodePath.hasPrefix(normalized + "/") {
                    let rel = normalized == "/" ? String(nodePath.dropFirst()) : String(nodePath.dropFirst(normalized.count + 1))
                    if node.kind.isPhysicalDirectory {
                        result["\(rel)/"] = Data()
                    } else {
                        result[rel] = node.data ?? Data()
                    }
                }
            }
            return result
        }
    }

    func nodeLabels(containing fragment: String) -> [String] {
        lock.withLock { nodes.keys.filter { $0.contains(fragment) }.sorted() }
    }

    func readStreamLabels() -> [String] { lock.withLock { openedReadLabels } }
    func readStream(host: String, path: String) -> AuditReadStream? {
        lock.withLock { recordedReadStreams[Self.label(host: host, path: path)] }
    }
    func writeStreams(forPathContaining fragment: String) -> [AuditWriteStream] {
        lock.withLock { recordedWrites.filter { $0.label.contains(fragment) }.map(\.stream) }
    }
    func allWriteStreams() -> [AuditWriteStream] { lock.withLock { recordedWrites.map(\.stream) } }
    func writeRecordCount() -> Int { lock.withLock { recordedWrites.count } }
    func createDirectoryCalls() -> [String] { lock.withLock { recordedCreateDirectories } }
    func deleteCalls() -> [String] { lock.withLock { recordedDeletes } }
    func recursiveDirectoryDeleteCalls() -> [String] { lock.withLock { recordedRecursiveDirDeletes } }
    func removeEmptyDirectoryCalls() -> [String] { lock.withLock { recordedRemoveEmptyDirectories } }
    func moveCalls() -> [(from: String, to: String)] { lock.withLock { recordedMoveCalls } }
    func trashCalls() -> [String] { lock.withLock { recordedTrashCalls } }
    func symlinkCalls() -> [(label: String, target: String)] { lock.withLock { recordedSymlinkCalls } }

    // MARK: Failure Injection Setup

    func failOpenRead(host: String, path: String, error: VFSError = .remoteError("injected open failure")) {
        lock.withLock { openReadErrors[Self.label(host: host, path: path)] = error }
    }

    func clearOpenReadFailure(host: String, path: String) {
        _ = lock.withLock { openReadErrors.removeValue(forKey: Self.label(host: host, path: path)) }
    }

    func setReadConfig(host: String, path: String, _ config: AuditReadStream.Config) {
        lock.withLock { readConfigs[Self.label(host: host, path: path)] = config }
    }

    func setWriteConfig(host: String, path: String, _ config: AuditWriteStream.Config) {
        lock.withLock { writeConfigs[Self.label(host: host, path: path)] = config }
    }

    func setReadConfigProvider(_ provider: @escaping @Sendable (_ host: String, _ path: String) -> AuditReadStream.Config?) {
        lock.withLock { readConfigProvider = provider }
    }

    func setWriteConfigProvider(_ provider: @escaping @Sendable (_ host: String, _ path: String) -> AuditWriteStream.Config?) {
        lock.withLock { writeConfigProvider = provider }
    }

    func failNextMetadata(host: String, path: String, error: VFSError = .remoteError("probe timeout")) {
        lock.withLock { metadataErrorsOnce[Self.label(host: host, path: path)] = error }
    }

    /// Simulates a backend without atomic empty-directory removal (WebDAV, R3-02).
    func setRemoveEmptyDirectoryUnsupported(_ unsupported: Bool) {
        lock.withLock { removeEmptyDirectoryUnsupported = unsupported }
    }

    func setMoveError(_ provider: @escaping @Sendable (FileURI, FileURI) -> VFSError?) {
        lock.withLock { moveErrorProvider = provider }
    }

    func setListError(
        _ provider: @escaping @Sendable (_ host: String, _ path: String, _ callIndex: Int, _ childCount: Int) -> VFSError?
    ) {
        lock.withLock { listErrorProvider = provider }
    }

    func setAfterDeleteHook(_ hook: @escaping @Sendable (_ host: String, _ path: String) -> Void) {
        lock.withLock { afterDeleteHook = hook }
    }

    /// Runs after `probeItem` resolves (both when an item exists and when it is positively absent).
    func setAfterProbeHook(_ hook: @escaping @Sendable (_ host: String, _ path: String) async -> Void) {
        lock.withLock { afterProbeHook = hook }
    }

    /// Runs immediately before a write stream is handed out (R2-02 race injection).
    func setBeforeOpenWriteHook(_ hook: @escaping @Sendable (_ host: String, _ path: String) async -> Void) {
        lock.withLock { beforeOpenWriteHook = hook }
    }

    /// Runs immediately before an exclusive directory creation (R3-04 / R3-07 race injection).
    func setBeforeCreateDirectoryExclusiveHook(
        _ hook: @escaping @Sendable (_ host: String, _ path: String) async -> Void
    ) {
        lock.withLock { beforeCreateDirectoryExclusiveHook = hook }
    }

    /// Runs immediately before a same-connection move executes (R2-02 race injection).
    func setBeforeMoveHook(_ hook: @escaping @Sendable (_ from: FileURI, _ to: FileURI) async -> Void) {
        lock.withLock { beforeMoveHook = hook }
    }

    /// Fails `deletePermanently` for matching paths without removing the node (R2-01 cleanup tests).
    func setDeleteError(_ provider: @escaping @Sendable (_ host: String, _ path: String) -> VFSError?) {
        lock.withLock { deleteErrorProvider = provider }
    }

    // MARK: Internal State Helpers

    private func ensureParentsLocked(host: String, path: String) {
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty && parent != "/" {
            let key = Self.label(host: host, path: parent)
            if nodes[key] == nil {
                nodes[key] = Node(kind: .folder, data: nil)
            }
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    func commitWrite(host: String, path: String, data: Data) {
        let normalized = Self.normalizePath(path)
        lock.withLock {
            ensureParentsLocked(host: host, path: normalized)
            let key = Self.label(host: host, path: normalized)
            let existingIdentity = nodes[key]?.identity
            nodes[key] = Node(
                kind: .regularFile,
                data: data,
                identity: existingIdentity ?? UUID().uuidString
            )
        }
    }

    /// Installs a competing object at `path` with a fresh identity (R3-04 staging race tests).
    func injectCompetingObject(
        host: String,
        path: String,
        kind: FileKind = .regularFile,
        data: Data? = nil,
        symlinkTarget: String? = nil
    ) {
        let normalized = Self.normalizePath(path)
        lock.withLock {
            ensureParentsLocked(host: host, path: normalized)
            let key = Self.label(host: host, path: normalized)
            nodes[key] = Node(
                kind: kind,
                data: data,
                symlinkTarget: symlinkTarget,
                identity: UUID().uuidString
            )
        }
    }

    /// Removes the node at `path` and every descendant (test setup for replacement races).
    func removeSubtree(host: String, path: String) {
        let normalized = Self.normalizePath(path)
        let key = Self.label(host: host, path: normalized)
        let prefix = key + "/"
        lock.withLock {
            let doomed = nodes.keys.filter { $0 == key || $0.hasPrefix(prefix) }
            for nodeKey in doomed {
                nodes.removeValue(forKey: nodeKey)
            }
        }
    }

    private static func makeItem(uri: FileURI, host: String, path: String, node: Node) -> FileItem {
        let name = path == "/" ? "/" : (path as NSString).lastPathComponent
        let isSymlink = node.kind == .symlink
        let size: Int64? = node.kind.isPhysicalDirectory ? nil : Int64(node.data?.count ?? 0)
        return FileItem(
            uri: FileURI.remote(scheme: uri.scheme, host: host, path: path),
            name: name,
            kind: node.kind,
            size: size,
            modifiedAt: node.modifiedAt,
            isWritable: true,
            isExecutable: ((node.posixPermissions ?? 0) & 0o111) != 0,
            isSymlink: isSymlink,
            symlinkTarget: node.symlinkTarget,
            posixPermissions: node.posixPermissions,
            fileIdentity: node.identity
        )
    }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let host = uri.host ?? ""
        let dir = Self.normalizePath(uri.path)
        let key = Self.label(host: host, path: dir)

        var callIndex = 0
        var children: [FileItem] = []
        var missing = false
        var notDirectory = false
        var sortOptions = options

        lock.withLock {
            callIndex = (listCallCounts[key] ?? 0) + 1
            listCallCounts[key] = callIndex
            if dir != "/" {
                if let node = nodes[key] {
                    if !node.kind.isPhysicalDirectory { notDirectory = true }
                } else {
                    missing = true
                }
            }
            if !missing && !notDirectory {
                let prefix = "\(host.lowercased())|"
                for (nodeKey, node) in nodes where nodeKey.hasPrefix(prefix) {
                    let nodePath = String(nodeKey.dropFirst(prefix.count))
                    let parent = (nodePath as NSString).deletingLastPathComponent
                    if parent == dir {
                        children.append(Self.makeItem(uri: uri, host: host, path: nodePath, node: node))
                    }
                }
            }
            sortOptions = options
        }

        if missing {
            return AsyncThrowingStream { $0.finish(throwing: VFSError.notFound(uri)) }
        }
        if notDirectory {
            return AsyncThrowingStream { $0.finish(throwing: VFSError.notADirectory(uri)) }
        }

        let errorProvider = lock.withLock { listErrorProvider }
        if let errorProvider, let error = errorProvider(host, dir, callIndex, children.count) {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }

        let sorted = sortOptions.apply(to: children)
        return AsyncThrowingStream { continuation in
            if !sorted.isEmpty { continuation.yield(sorted) }
            continuation.finish()
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let key = Self.label(host: host, path: path)

        let injected: VFSError? = lock.withLock { metadataErrorsOnce.removeValue(forKey: key) }
        if let injected { throw injected }

        return try lock.withLock {
            if path == "/" {
                return FileItem(uri: uri, name: "/", kind: .folder)
            }
            guard let node = nodes[key] else { throw VFSError.notFound(uri) }
            return Self.makeItem(uri: uri, host: host, path: path, node: node)
        }
    }

    func probeItem(at uri: FileURI) async throws -> FileItem? {
        let result: FileItem?
        do {
            result = try await metadata(for: uri)
        } catch let error as VFSError {
            if case .notFound = error {
                result = nil
            } else {
                throw error
            }
        }
        let hook = lock.withLock { afterProbeHook }
        await hook?(uri.host ?? "", Self.normalizePath(uri.path))
        return result
    }

    func exists(at uri: FileURI) async -> Bool {
        (try? await probeItem(at: uri)) != nil
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let key = Self.label(host: host, path: path)
        lock.withLock { openedReadLabels.append(key) }

        if let error = lock.withLock({ openReadErrors[key] }) {
            throw error
        }
        let data: Data = try lock.withLock {
            guard let node = nodes[key], !node.kind.isPhysicalDirectory, let data = node.data else {
                throw VFSError.notFound(uri)
            }
            return data
        }
        let (configs, provider): (AuditReadStream.Config?, (@Sendable (String, String) -> AuditReadStream.Config?)?) = lock.withLock {
            (readConfigs[key], readConfigProvider)
        }
        let config = configs ?? provider?(host, path) ?? AuditReadStream.Config()
        let stream = AuditReadStream(data: data, config: config)
        lock.withLock { recordedReadStreams[key] = stream }
        return stream
    }

    private func makeWriteStream(host: String, path: String) -> any FileWriteStream {
        let key = Self.label(host: host, path: path)
        let (configs, provider): (AuditWriteStream.Config?, (@Sendable (String, String) -> AuditWriteStream.Config?)?) = lock.withLock {
            (writeConfigs[key], writeConfigProvider)
        }
        let config = configs ?? provider?(host, path) ?? AuditWriteStream.Config()
        let stream = AuditWriteStream(host: host, path: path, config: config, provider: self)
        // Internal staging ownership markers are bookkeeping, not user-file writes; keep them out
        // of write-count assertions (R4-04).
        if !path.contains(".folio-stage-owner-") {
            lock.withLock { recordedWrites.append(WriteRecord(label: key, stream: stream)) }
        }
        return stream
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let hook = lock.withLock { beforeOpenWriteHook }
        await hook?(host, path)
        return makeWriteStream(host: host, path: path)
    }

    /// Exclusive open (R3-03 / R3-04 / R3-07): refuses to overwrite an object that exists at the
    /// target after any race hook has run, with `alreadyExists`.
    ///
    /// Uses the throwing three-state `probeItem` so an injected metadata error still aborts the
    /// open before any writer is handed out (R2 Item 7 coverage stays valid under R3-05).
    func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let hook = lock.withLock { beforeOpenWriteHook }
        await hook?(host, path)
        if exclusive, try await probeItem(at: uri) != nil {
            throw VFSError.alreadyExists(uri)
        }
        return makeWriteStream(host: host, path: path)
    }

    func createDirectoryExclusive(at uri: FileURI) async throws {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let hook = lock.withLock { beforeCreateDirectoryExclusiveHook }
        await hook?(host, path)
        if try await probeItem(at: uri) != nil {
            throw VFSError.alreadyExists(uri)
        }
        try await createDirectory(at: uri)
    }

    func createDirectory(at uri: FileURI) async throws {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        lock.withLock {
            recordedCreateDirectories.append(Self.label(host: host, path: path))
            ensureParentsLocked(host: host, path: path)
            let key = Self.label(host: host, path: path)
            if nodes[key] == nil {
                nodes[key] = Node(kind: .folder, data: nil)
            }
        }
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        let sourceHost = source.host ?? ""
        let destHost = destination.host ?? ""
        let sourcePath = Self.normalizePath(source.path)
        let destPath = Self.normalizePath(destination.path)
        let sourceLabel = Self.label(host: sourceHost, path: sourcePath)
        let destLabel = Self.label(host: destHost, path: destPath)

        let (moveError, hook): (VFSError?, (@Sendable (FileURI, FileURI) async -> Void)?) = lock.withLock {
            recordedMoveCalls.append((sourceLabel, destLabel))
            return (moveErrorProvider?(source, destination), beforeMoveHook)
        }
        await hook?(source, destination)
        if let moveError { throw moveError }

        guard sourceHost.lowercased() == destHost.lowercased() else {
            throw VFSError.unsupportedOperation("跨连接移动必须经由 VFSRouter 的复制后删除路径")
        }

        try lock.withLock {
            guard let rootNode = nodes[sourceLabel] else { throw VFSError.notFound(source) }
            if nodes[destLabel] != nil || destLabel == sourceLabel {
                throw VFSError.alreadyExists(destination)
            }
            var moved: [(path: String, node: Node)] = []
            let prefix = sourcePath + "/"
            let hostPrefix = "\(sourceHost.lowercased())|"
            for (key, node) in nodes where key.hasPrefix(hostPrefix) {
                let nodePath = String(key.dropFirst(hostPrefix.count))
                if nodePath == sourcePath || nodePath.hasPrefix(prefix) {
                    moved.append((nodePath, node))
                }
            }
            if moved.isEmpty { moved.append((sourcePath, rootNode)) }
            for (path, _) in moved {
                nodes.removeValue(forKey: Self.label(host: sourceHost, path: path))
            }
            ensureParentsLocked(host: destHost, path: destPath)
            for (path, node) in moved {
                let suffix = path == sourcePath ? "" : String(path.dropFirst(sourcePath.count))
                nodes[Self.label(host: destHost, path: destPath + suffix)] = node
            }
        }
    }

    func copy(from source: FileURI, to destination: FileURI) async throws {
        guard source.isSameRemoteConnection(as: destination) else {
            throw VFSError.unsupportedOperation("跨连接复制必须经由 VFSRouter")
        }
        let sourceKey = Self.label(source)
        let data: Data = try lock.withLock {
            guard let node = nodes[sourceKey], !node.kind.isPhysicalDirectory, let data = node.data else {
                throw VFSError.notFound(source)
            }
            return data
        }
        commitWrite(host: destination.host ?? "", path: destination.path, data: data)
    }

    func createSymbolicLink(at uri: FileURI, target: String) async throws {
        guard capabilities.contains(.symlinks) else {
            throw VFSError.unsupportedOperation("mock provider does not support recreating symlinks")
        }
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let key = Self.label(host: host, path: path)
        try lock.withLock {
            if nodes[key] != nil { throw VFSError.alreadyExists(uri) }
            ensureParentsLocked(host: host, path: path)
            nodes[key] = Node(kind: .symlink, data: nil, symlinkTarget: target)
            recordedSymlinkCalls.append((key, target))
        }
    }

    func trash(itemAt uri: FileURI) async throws {
        let label = Self.label(uri)
        lock.withLock { recordedTrashCalls.append(label) }
        throw VFSError.unsupportedOperation("远程文件系统不支持移至废纸篓")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let key = Self.label(host: host, path: path)
        let injected: VFSError? = lock.withLock {
            recordedDeletes.append(key)
            return deleteErrorProvider?(host, path)
        }
        if let injected { throw injected }

        let hook = lock.withLock { () -> (@Sendable (String, String) -> Void)? in
            if let node = nodes[key], node.kind.isPhysicalDirectory {
                recordedRecursiveDirDeletes.append(key)
                let prefix = "\(host.lowercased())|\(path)/"
                for childKey in nodes.keys where childKey.hasPrefix(prefix) {
                    nodes.removeValue(forKey: childKey)
                }
            }
            nodes.removeValue(forKey: key)
            return afterDeleteHook
        }
        hook?(host, path)
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        let host = uri.host ?? ""
        let path = Self.normalizePath(uri.path)
        let key = Self.label(host: host, path: path)
        let unsupported = lock.withLock { removeEmptyDirectoryUnsupported }
        if unsupported {
            throw VFSError.unsupportedOperation("WebDAV 服务端不支持原子空目录删除，已保留空目录以防止并发误删")
        }
        try lock.withLock {
            recordedRemoveEmptyDirectories.append(key)
            if path != "/" {
                guard let node = nodes[key], node.kind.isPhysicalDirectory else {
                    throw VFSError.notFound(uri)
                }
            }
            let prefix = "\(host.lowercased())|\(path == "/" ? "/" : path + "/")"
            let hasChildren = nodes.keys.contains { $0.hasPrefix(prefix) && $0 != key }
            if hasChildren {
                throw VFSError.ioError("目录「\(uri.displayPath)」非空，拒绝删除")
            }
            if path != "/" { nodes.removeValue(forKey: key) }
        }
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        throw VFSError.unsupportedOperation("mock provider does not materialize temp files")
    }
}

/// Wraps `LocalFileProvider` for the `.file` scheme and injects deterministic failures/races/hooks
/// so local-target commit failures, cleanup failures, cross-volume cancellation and symlink/attr
/// behavior can be exercised without touching permissions or relying on timing.
final class FaultInjectingLocalProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme = .file
    private let inner = LocalFileProvider()
    private let lock = NSLock()
    private var moveErrorProvider: (@Sendable (FileURI, FileURI) -> VFSError?)?
    private var recordedMoveCalls: [(from: String, to: String)] = []
    private var afterProbeHook: (@Sendable (_ uri: FileURI, _ item: FileItem?) async -> Void)?
    private var beforeOpenWriteHook: (@Sendable (_ uri: FileURI) async -> Void)?
    private var beforeCopyHook: (@Sendable (_ source: FileURI, _ destination: FileURI) async -> Void)?
    private var beforeMoveHook: (@Sendable (_ source: FileURI, _ destination: FileURI) async -> Void)?
    private var deleteErrorProvider: (@Sendable (_ uri: FileURI) -> VFSError?)?
    private var afterDeleteHook: (@Sendable (_ uri: FileURI) -> Void)?
    private var afterRemoveEmptyDirectoryHook: (@Sendable (_ uri: FileURI) -> Void)?
    private var readDelayNanoseconds: UInt64 = 0
    private var beforeCreateDirectoryExclusiveHook: (@Sendable (_ uri: FileURI) async -> Void)?
    private var itemOverrideProvider: (@Sendable (_ item: FileItem) -> FileItem?)?
    private var recordedDeleteCalls: [String] = []

    var capabilities: ProviderCapabilities { inner.capabilities }

    func setMoveError(_ provider: @escaping @Sendable (FileURI, FileURI) -> VFSError?) {
        lock.withLock { moveErrorProvider = provider }
    }

    /// Runs after `probeItem` resolves (both when an item exists and when it is positively absent).
    func setAfterProbeHook(_ hook: @escaping @Sendable (_ uri: FileURI, _ item: FileItem?) async -> Void) {
        lock.withLock { afterProbeHook = hook }
    }

    /// Runs immediately before a write stream is handed out (R2-02 race injection).
    func setBeforeOpenWriteHook(_ hook: @escaping @Sendable (_ uri: FileURI) async -> Void) {
        lock.withLock { beforeOpenWriteHook = hook }
    }

    /// Runs immediately before a provider copy executes (R2-02 / R2-12 injection).
    func setBeforeCopyHook(_ hook: @escaping @Sendable (_ source: FileURI, _ destination: FileURI) async -> Void) {
        lock.withLock { beforeCopyHook = hook }
    }

    /// Runs immediately before a provider move executes (R2-02 race injection).
    func setBeforeMoveHook(_ hook: @escaping @Sendable (_ source: FileURI, _ destination: FileURI) async -> Void) {
        lock.withLock { beforeMoveHook = hook }
    }

    /// Fails `deletePermanently` for matching items without deleting them (R2-01 cleanup tests).
    func setDeleteError(_ provider: @escaping @Sendable (_ uri: FileURI) -> VFSError?) {
        lock.withLock { deleteErrorProvider = provider }
    }

    /// Runs after a successful `deletePermanently` (R2-01 new-source-child injection).
    func setAfterDeleteHook(_ hook: @escaping @Sendable (_ uri: FileURI) -> Void) {
        lock.withLock { afterDeleteHook = hook }
    }

    /// Runs after a successful `removeEmptyDirectory` (R2-01 new-source-child injection).
    func setAfterRemoveEmptyDirectoryHook(_ hook: @escaping @Sendable (_ uri: FileURI) -> Void) {
        lock.withLock { afterRemoveEmptyDirectoryHook = hook }
    }

    /// Delays every `read` chunk of streams opened for this provider (deterministic mid-copy
    /// cancellation for large local cross-volume transfers; R2-12).
    func setReadDelay(nanoseconds: UInt64) {
        lock.withLock { readDelayNanoseconds = nanoseconds }
    }

    /// Runs immediately before an exclusive directory creation (R3-04 / R3-07 race injection).
    func setBeforeCreateDirectoryExclusiveHook(_ hook: @escaping @Sendable (_ uri: FileURI) async -> Void) {
        lock.withLock { beforeCreateDirectoryExclusiveHook = hook }
    }

    /// Rewrites metadata/listing/probe items (R3-13: simulate a provider whose symlink metadata
    /// lacks target information without changing the on-disk link).
    func setItemOverride(_ provider: @escaping @Sendable (_ item: FileItem) -> FileItem?) {
        lock.withLock { itemOverrideProvider = provider }
    }

    func moveCalls() -> [(from: String, to: String)] {
        lock.withLock { recordedMoveCalls }
    }

    /// Full paths passed to `deletePermanently` (R3-01: proves skipped source members are never
    /// deleted, recursively or otherwise).
    func deleteCalls() -> [String] {
        lock.withLock { recordedDeleteCalls }
    }

    private func applyItemOverride(_ item: FileItem) -> FileItem {
        let hook = lock.withLock { itemOverrideProvider }
        return hook?(item) ?? item
    }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let stream = inner.listDirectory(at: uri, options: options)
        let hook = lock.withLock { itemOverrideProvider }
        guard let hook else { return stream }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await batch in stream {
                        continuation.yield(batch.map { hook($0) ?? $0 })
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        applyItemOverride(try await inner.metadata(for: uri))
    }

    func probeItem(at uri: FileURI) async throws -> FileItem? {
        let item = try await inner.probeItem(at: uri).map { applyItemOverride($0) }
        let hook = lock.withLock { afterProbeHook }
        await hook?(uri, item)
        return item
    }

    func exists(at uri: FileURI) async -> Bool {
        await inner.exists(at: uri)
    }

    func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent> {
        inner.watchDirectory(at: uri)
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let stream = try await inner.openReadStream(at: uri)
        let delay = lock.withLock { readDelayNanoseconds }
        if delay > 0 {
            return DelayedLocalReadStream(inner: stream, delayNanoseconds: delay)
        }
        return stream
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        let hook = lock.withLock { beforeOpenWriteHook }
        await hook?(uri)
        return try await inner.openWriteStream(at: uri, expectedSize: expectedSize)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream {
        let hook = lock.withLock { beforeOpenWriteHook }
        await hook?(uri)
        return try await inner.openWriteStream(at: uri, expectedSize: expectedSize, exclusive: exclusive)
    }

    func createDirectory(at uri: FileURI) async throws {
        try await inner.createDirectory(at: uri)
    }

    func createDirectoryExclusive(at uri: FileURI) async throws {
        let hook = lock.withLock { beforeCreateDirectoryExclusiveHook }
        await hook?(uri)
        try await inner.createDirectoryExclusive(at: uri)
    }

    func createFile(at uri: FileURI, contents: Data) async throws {
        try await inner.createFile(at: uri, contents: contents)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        let (error, hook): (VFSError?, (@Sendable (FileURI, FileURI) async -> Void)?) = lock.withLock {
            recordedMoveCalls.append((source.lastPathComponent, destination.lastPathComponent))
            return (moveErrorProvider?(source, destination), beforeMoveHook)
        }
        await hook?(source, destination)
        if let error { throw error }
        try await inner.move(from: source, to: destination)
    }

    func copy(from source: FileURI, to destination: FileURI) async throws {
        let hook = lock.withLock { beforeCopyHook }
        await hook?(source, destination)
        try await inner.copy(from: source, to: destination)
    }

    func trash(itemAt uri: FileURI) async throws {
        try await inner.trash(itemAt: uri)
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        lock.withLock { recordedDeleteCalls.append(uri.localFileURL?.path ?? uri.rawValue) }
        let injected = lock.withLock { deleteErrorProvider?(uri) }
        if let injected { throw injected }
        try await inner.deletePermanently(itemAt: uri)
        let hook = lock.withLock { afterDeleteHook }
        hook?(uri)
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        try await inner.removeEmptyDirectory(at: uri)
        let hook = lock.withLock { afterRemoveEmptyDirectoryHook }
        hook?(uri)
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        try await inner.materializeToLocalTemp(uri: uri)
    }
}

/// Delays each read chunk so a large local transfer can be cancelled deterministically mid-copy.
final class DelayedLocalReadStream: FileReadStream, @unchecked Sendable {
    private let inner: any FileReadStream
    private let delayNanoseconds: UInt64

    init(inner: any FileReadStream, delayNanoseconds: UInt64) {
        self.inner = inner
        self.delayNanoseconds = delayNanoseconds
    }

    var totalBytes: Int64? { inner.totalBytes }

    func read(maxLength: Int) async throws -> Data {
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return try await inner.read(maxLength: maxLength)
    }

    func close() async throws {
        try await inner.close()
    }
}

// MARK: - Shared Audit Test Helpers

enum AuditTestSupport {
    static func deterministicData(count: Int, seed: UInt8 = 0x2A) -> Data {
        let blockSize = min(max(count, 1), 64 * 1024)
        var block = Data(count: blockSize)
        block.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in 0..<blockSize {
                bytes[index] = UInt8((index &* 31 &+ Int(seed)) & 0xFF)
            }
        }
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            data.append(contentsOf: block.prefix(min(blockSize, count - data.count)))
        }
        return data
    }

    static func sha256Hex(_ data: Data) -> String {
        UndoSnapshotStore.sha256Hex(of: data)
    }

    static func sha256Hex(of url: URL) throws -> String {
        try UndoSnapshotStore.sha256Hex(ofFileAt: url)
    }

    /// Returns a copy of `item` with a replaced `symlinkTarget` (R3-13 nil-target simulation).
    static func item(_ item: FileItem, replacingSymlinkTarget target: String?) -> FileItem {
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
            symlinkTarget: target,
            posixPermissions: item.posixPermissions,
            ownerName: item.ownerName,
            groupName: item.groupName,
            tags: item.tags,
            customTagNames: item.customTagNames,
            iCloudStatus: item.iCloudStatus,
            gitStatus: item.gitStatus,
            childCount: item.childCount,
            fileIdentity: item.fileIdentity,
            fileIdentityStrength: item.fileIdentityStrength
        )
    }
}
// MARK: - TransferSafetyAudit

@Suite("TransferSafetyAudit")
@MainActor
final class TransferSafetyAuditTests {
    private let tempDir: URL
    private let snapshotBase: URL

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioTransferSafetyAudit-\(UUID().uuidString)", isDirectory: true)
        self.tempDir = root
        self.snapshotBase = root.appendingPathComponent("undo-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Local Fixture Helpers

    private func localURL(_ relative: String) -> URL {
        tempDir.appendingPathComponent(relative)
    }

    private func localURI(_ relative: String) -> FileURI {
        FileURI.fileURL(localURL(relative))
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

    /// Snapshot of a local tree: `"/"` marks a directory root, `"rel/"` marks a directory,
    /// `"rel"` maps to file bytes, `"rel@"` maps to a symlink target. Empty when missing.
    private func localTree(_ relative: String) -> [String: Data] {
        let root = localURL(relative)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { return [:] }
        if !isDir.boolValue {
            return ["" : (try? Data(contentsOf: root)) ?? Data()]
        }
        var result: [String: Data] = ["/": Data()]
        func walk(_ url: URL, _ prefix: String) {
            let children = (try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
                options: []
            )) ?? []
            for child in children {
                let rel = prefix.isEmpty ? child.lastPathComponent : "\(prefix)/\(child.lastPathComponent)"
                let values = try? child.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values?.isSymbolicLink == true {
                    let target = (try? fm.destinationOfSymbolicLink(atPath: child.path)) ?? ""
                    result["\(rel)@"] = Data(target.utf8)
                } else if values?.isDirectory == true {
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

    private func localFileTree(_ relative: String) -> [String: Data] {
        localTree(relative).filter { !$0.key.hasSuffix("/") && !$0.key.hasSuffix("@") }
    }

    private func localLeftovers(_ relative: String) -> [String] {
        let root = localURL(relative)
        let fm = FileManager.default
        var result: [String] = []
        func walk(_ url: URL, _ prefix: String) {
            let children = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
            for name in children {
                let rel = prefix.isEmpty ? name : "\(prefix)/\(name)"
                if name.hasPrefix(".folio-transfer-") || name.hasPrefix(".folio-stage-") {
                    result.append(rel)
                }
                let childURL = url.appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: childURL.path, isDirectory: &isDir), isDir.boolValue {
                    walk(childURL, rel)
                }
            }
        }
        if fm.fileExists(atPath: root.path) { walk(root, "") }
        return result.sorted()
    }

    private func posixMode(at relative: String) -> Int? {
        let url = localURL(relative)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.posixPermissions] as? NSNumber)?.intValue
    }

    private func modificationDate(at relative: String) -> Date? {
        let url = localURL(relative)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attrs?[.modificationDate] as? Date
    }

    private func localData(_ relative: String) -> Data? {
        try? Data(contentsOf: localURL(relative))
    }

    private func snapshotFiles() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: snapshotBase.path) else { return [] }
        return names.sorted()
    }

    // MARK: Router / Harness Helpers

    private func makeRouter() -> (VFSRouter, AuditRemoteProvider) {
        let provider = AuditRemoteProvider(scheme: .webdav)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        return (router, provider)
    }

    private func makeRouter(localProvider: FaultInjectingLocalProvider) -> VFSRouter {
        let router = VFSRouter(registerDefaults: false)
        router.register(localProvider)
        return router
    }

    private func makeHarness(
        router: VFSRouter,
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
            chunkSize: 8 * 1024
        )
        return (engine, resolver, undo, cutboard, pb)
    }

    private func mockURI(_ host: String, _ path: String) -> FileURI {
        FileURI.remote(scheme: .webdav, host: host, path: path)
    }

    private func seedMockFolder(_ provider: AuditRemoteProvider, host: String, path: String, files: [String: Data]) {
        provider.seedDirectory(host: host, path: path)
        for (relative, data) in files {
            provider.seedFile(host: host, path: "\(path)/\(relative)", data: data)
        }
    }

    // MARK: Wait Helpers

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
        await waitUntil {
            let snapshot = await engine.actor.currentSnapshot()
            guard let job = snapshot.activeJobs.first(where: { $0.id == id }) else { return false }
            return job.completedBytes >= minimumBytes
        }
    }

    // MARK: - Item 2: Conflict `.replace` must stage + verify before touching the old target

    @Test("Item 2: file replace source-open failure leaves old target and source intact")
    func fileReplaceSourceOpenFailureLeavesOldTargetAndSourceIntact() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-REPORT".utf8)
        let newData = Data("NEW-REPORT".utf8)
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.txt", data: newData)
        remote.failOpenRead(host: "src", path: "/docs/report.txt", error: .remoteError("injected open failure"))

        let dstDir = try makeLocalDir("replace-open/dst")
        _ = try writeLocal("replace-open/dst/report.txt", data: oldData)

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = mockURI("src", "/docs/report.txt")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(localData("replace-open/dst/report.txt") == oldData)
        #expect(localTree("replace-open/dst") == ["/": Data(), "report.txt": oldData])
        #expect(localLeftovers("replace-open").isEmpty)
        #expect(remote.fileData(host: "src", path: "/docs/report.txt") == newData)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: file replace mid-chunk write failure aborts staging and keeps old target/source")
    func fileReplaceMidChunkWriteFailureAbortsAndRestoresOldTarget() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-BINARY".utf8)
        let newData = AuditTestSupport.deterministicData(count: 24 * 1024, seed: 3)
        let source = try writeLocal("replace-write/src/report.bin", data: newData)
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.seedFile(host: "dst", path: "/docs/report.bin", data: oldData)
        remote.setWriteConfigProvider { _, path in
            guard path.contains(".folio-transfer-tmp-") else { return nil }
            return AuditWriteStream.Config(writeFailureAtChunk: 2, error: .remoteError("injected write failure"))
        }

        let dstDir = mockURI("dst", "/docs")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(remote.fileData(host: "dst", path: "/docs/report.bin") == oldData)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/docs") == [
            "/": Data(),
            "report.bin": oldData
        ])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        let tempWriters = remote.writeStreams(forPathContaining: ".folio-transfer-tmp-")
        #expect(tempWriters.count == 1)
        #expect(tempWriters.first?.abortCalls == 1)
        #expect(tempWriters.first?.closeCalls == 0)
        #expect(tempWriters.first?.committed == false)
        #expect(localData("replace-write/src/report.bin") == newData)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: file replace commit failure restores the old target and keeps the source")
    func fileReplaceCommitFailureRestoresOldTargetAndKeepsSource() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-COMMIT".utf8)
        let newData = AuditTestSupport.deterministicData(count: 20 * 1024, seed: 5)
        let source = try writeLocal("replace-commit/src/report.bin", data: newData)
        remote.seedDirectory(host: "dst", path: "/docs")
        remote.seedFile(host: "dst", path: "/docs/report.bin", data: oldData)
        remote.setMoveError { from, _ in
            if from.lastPathComponent.contains(".folio-transfer-tmp-") {
                return .remoteError("injected commit failure")
            }
            return nil
        }

        let dstDir = mockURI("dst", "/docs")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(remote.fileData(host: "dst", path: "/docs/report.bin") == oldData)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/docs") == [
            "/": Data(),
            "report.bin": oldData
        ])
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        // Staging completed (close once, never aborted), then the commit rename failed.
        let tempWriters = remote.writeStreams(forPathContaining: ".folio-transfer-tmp-")
        #expect(tempWriters.count == 1)
        #expect(tempWriters.first?.closeCalls == 1)
        #expect(tempWriters.first?.abortCalls == 0)
        #expect(localData("replace-commit/src/report.bin") == newData)
        #expect(FileManager.default.fileExists(atPath: localURL("replace-commit/src/report.bin").path))
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: file replace cancellation mid-transfer leaves the old target and source intact")
    func fileReplaceCancelMidTransferLeavesOldTargetAndSourceIntact() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-CANCEL".utf8)
        let payload = AuditTestSupport.deterministicData(count: 64 * 1024, seed: 7)
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.bin", data: payload)
        remote.setReadConfig(
            host: "src",
            path: "/docs/report.bin",
            AuditReadStream.Config(delayNanoseconds: 25_000_000)
        )

        let dstDir = try makeLocalDir("replace-cancel/dst")
        _ = try writeLocal("replace-cancel/dst/report.bin", data: oldData)

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = mockURI("src", "/docs/report.bin")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 8 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        #expect(localData("replace-cancel/dst/report.bin") == oldData)
        #expect(localTree("replace-cancel/dst") == ["/": Data(), "report.bin": oldData])
        #expect(localLeftovers("replace-cancel").isEmpty)
        #expect(remote.fileData(host: "src", path: "/docs/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: local-target file replace commit failure restores the old target")
    func fileReplaceLocalTargetCommitFailureRestoresOldTarget() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let oldData = Data("OLD-LOCAL-COMMIT".utf8)
        let newData = AuditTestSupport.deterministicData(count: 20 * 1024, seed: 9)
        let source = try writeLocal("replace-local-commit/src/report.bin", data: newData)
        _ = try writeLocal("replace-local-commit/dst/report.bin", data: oldData)
        let dstDir = localURI("replace-local-commit/dst")
        localProvider.setMoveError { from, _ in
            if from.lastPathComponent.hasPrefix(".folio-transfer-tmp-") {
                return .remoteError("injected local commit failure")
            }
            return nil
        }

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(localData("replace-local-commit/dst/report.bin") == oldData)
        #expect(localTree("replace-local-commit/dst") == ["/": Data(), "report.bin": oldData])
        #expect(localLeftovers("replace-local-commit").isEmpty)
        #expect(localData("replace-local-commit/src/report.bin") == newData)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: local same-volume move replace commit failure restores old target and keeps source")
    func fileReplaceLocalSameVolumeMoveCommitFailureRestoresOldTargetAndKeepsSource() async throws {
        let localProvider = FaultInjectingLocalProvider()
        let router = makeRouter(localProvider: localProvider)
        let oldData = Data("OLD-LOCAL-MOVE".utf8)
        let newData = AuditTestSupport.deterministicData(count: 16 * 1024, seed: 10)
        let source = try writeLocal("replace-local-move/src/report.bin", data: newData)
        _ = try writeLocal("replace-local-move/dst/report.bin", data: oldData)
        let dstDir = localURI("replace-local-move/dst")
        // The backup-swap renames the old target away first, then fails the source -> target rename.
        localProvider.setMoveError { from, _ in
            if from == source {
                return .remoteError("injected local move commit failure")
            }
            return nil
        }

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(localData("replace-local-move/dst/report.bin") == oldData)
        #expect(localTree("replace-local-move/dst") == ["/": Data(), "report.bin": oldData])
        #expect(localLeftovers("replace-local-move").isEmpty)
        #expect(localData("replace-local-move/src/report.bin") == newData)
        // The old target was renamed away to the backup, then restored after the failure.
        #expect(localProvider.moveCalls().contains { $0.from == "report.bin" && $0.to.hasPrefix(".folio-transfer-bak-") })
        #expect(localProvider.moveCalls().contains { $0.from.hasPrefix(".folio-transfer-bak-") && $0.to == "report.bin" })
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: folder replace source-open failure leaves the old tree and source intact")
    func folderReplaceSourceOpenFailureLeavesOldTreeAndSourceIntact() async throws {
        let (router, remote) = makeRouter()
        let oldTree: [String: Data] = [
            "/": Data(),
            "old.txt": Data("OLD-FILE".utf8),
            "nested/": Data(),
            "nested/old2.bin": Data("OLD-NESTED".utf8)
        ]
        let newTree: [String: Data] = [
            "a.txt": Data("NEW-A".utf8),
            "b.txt": Data("NEW-B".utf8)
        ]
        seedMockFolder(remote, host: "src", path: "/srcFolder", files: newTree)
        remote.failOpenRead(host: "src", path: "/srcFolder/a.txt", error: .remoteError("injected open failure"))

        let dstDir = try makeLocalDir("replace-folder-open/dst")
        _ = try writeLocal("replace-folder-open/dst/srcFolder/old.txt", data: oldTree["old.txt"]!)
        _ = try writeLocal("replace-folder-open/dst/srcFolder/nested/old2.bin", data: oldTree["nested/old2.bin"]!)
        let oldSnapshot = localTree("replace-folder-open/dst")

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = mockURI("src", "/srcFolder")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(localTree("replace-folder-open/dst") == oldSnapshot)
        #expect(localLeftovers("replace-folder-open").isEmpty)
        #expect(remote.subtreeSnapshot(host: "src", path: "/srcFolder") == [
            "/": Data(),
            "a.txt": Data("NEW-A".utf8),
            "b.txt": Data("NEW-B".utf8)
        ])
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: folder replace write failure aborts staging and keeps old tree/source")
    func folderReplaceWriteFailureLeavesOldTreeAndSourceIntact() async throws {
        let (router, remote) = makeRouter()
        let oldTree: [String: Data] = [
            "/": Data(),
            "old.txt": Data("OLD-FILE".utf8),
            "nested/": Data(),
            "nested/old2.bin": Data("OLD-NESTED".utf8)
        ]
        let newData = AuditTestSupport.deterministicData(count: 24 * 1024, seed: 11)
        _ = try writeLocal("replace-folder-write/src/srcFolder/small.txt", data: Data("SMALL".utf8))
        _ = try writeLocal("replace-folder-write/src/srcFolder/nested/big.bin", data: newData)
        let sourceSnapshot = localTree("replace-folder-write/src")

        remote.seedDirectory(host: "dst", path: "/srcFolder")
        remote.seedFile(host: "dst", path: "/srcFolder/old.txt", data: oldTree["old.txt"]!)
        remote.seedFile(host: "dst", path: "/srcFolder/nested/old2.bin", data: oldTree["nested/old2.bin"]!)
        remote.setWriteConfigProvider { _, path in
            guard path.contains(".folio-transfer-tmp-"), path.hasSuffix("/big.bin") else { return nil }
            return AuditWriteStream.Config(writeFailureAtChunk: 2, error: .remoteError("injected write failure"))
        }

        let dstDir = mockURI("dst", "/")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = localURI("replace-folder-write/src/srcFolder")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/srcFolder") == oldTree)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        let tempWriters = remote.writeStreams(forPathContaining: ".folio-transfer-tmp-")
        #expect(tempWriters.count == 1)
        #expect(tempWriters.first?.abortCalls == 1)
        #expect(tempWriters.first?.closeCalls == 0)
        #expect(tempWriters.first?.committed == false)
        #expect(localTree("replace-folder-write/src") == sourceSnapshot)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: folder replace commit failure restores the old tree and keeps the source")
    func folderReplaceCommitFailureRestoresOldTreeAndKeepsSource() async throws {
        let (router, remote) = makeRouter()
        let oldTree: [String: Data] = [
            "/": Data(),
            "old.txt": Data("OLD-FILE".utf8),
            "nested/": Data(),
            "nested/old2.bin": Data("OLD-NESTED".utf8)
        ]
        _ = try writeLocal("replace-folder-commit/src/srcFolder/new.txt", data: Data("NEW".utf8))
        _ = try writeLocal("replace-folder-commit/src/srcFolder/nested/new2.bin", data: AuditTestSupport.deterministicData(count: 12 * 1024, seed: 13))
        let sourceSnapshot = localTree("replace-folder-commit/src")

        remote.seedDirectory(host: "dst", path: "/srcFolder")
        remote.seedFile(host: "dst", path: "/srcFolder/old.txt", data: oldTree["old.txt"]!)
        remote.seedFile(host: "dst", path: "/srcFolder/nested/old2.bin", data: oldTree["nested/old2.bin"]!)
        remote.setMoveError { from, _ in
            if from.lastPathComponent.contains(".folio-transfer-tmp-") {
                return .remoteError("injected folder commit failure")
            }
            return nil
        }

        let dstDir = mockURI("dst", "/")
        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = localURI("replace-folder-commit/src/srcFolder")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(remote.subtreeSnapshot(host: "dst", path: "/srcFolder") == oldTree)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(localTree("replace-folder-commit/src") == sourceSnapshot)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: folder replace cancellation mid-transfer leaves old tree and source intact")
    func folderReplaceCancelMidTransferLeavesOldTreeAndSourceIntact() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-DIR-FILE".utf8)
        let slowPayload = AuditTestSupport.deterministicData(count: 64 * 1024, seed: 15)
        seedMockFolder(remote, host: "src", path: "/srcFolder", files: [
            "note.txt": Data("NOTE".utf8),
            "slow.bin": slowPayload
        ])
        remote.setReadConfig(
            host: "src",
            path: "/srcFolder/slow.bin",
            AuditReadStream.Config(delayNanoseconds: 25_000_000)
        )
        remote.setReadConfig(
            host: "src",
            path: "/srcFolder/note.txt",
            AuditReadStream.Config()
        )

        let dstDir = try makeLocalDir("replace-folder-cancel/dst")
        _ = try writeLocal("replace-folder-cancel/dst/srcFolder/old.txt", data: oldData)
        _ = try writeLocal("replace-folder-cancel/dst/srcFolder/nested/old2.bin", data: Data("OLD-NESTED".utf8))
        let oldSnapshot = localTree("replace-folder-cancel/dst")

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = mockURI("src", "/srcFolder")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: dstDir,
            conflictPolicy: .replace
        ))
        let sawProgress = await waitForProgress(engine, jobID, minimumBytes: 8 * 1024)
        #expect(sawProgress)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        #expect(localTree("replace-folder-cancel/dst") == oldSnapshot)
        #expect(localLeftovers("replace-folder-cancel").isEmpty)
        #expect(remote.subtreeSnapshot(host: "src", path: "/srcFolder") == [
            "/": Data(),
            "note.txt": Data("NOTE".utf8),
            "slow.bin": slowPayload
        ])
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 2: mergeFolder fallback on a non-folder item uses safe replace")
    func mergeFolderFallbackOnFileUsesSafeReplace() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-MERGE-FALLBACK".utf8)
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.txt", data: Data("NEW".utf8))
        remote.failOpenRead(host: "src", path: "/docs/report.txt", error: .remoteError("injected open failure"))

        let dstDir = try makeLocalDir("replace-merge-fallback/dst")
        _ = try writeLocal("replace-merge-fallback/dst/report.txt", data: oldData)

        let (engine, _, undo, _, pb) = makeHarness(router: router) { _ in
            ConflictDecision(resolution: .mergeFolder)
        }
        defer { pb.releaseGlobally() }

        let source = mockURI("src", "/docs/report.txt")
        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [source], destinationDirectory: dstDir))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(localData("replace-merge-fallback/dst/report.txt") == oldData)
        #expect(localTree("replace-merge-fallback/dst") == ["/": Data(), "report.txt": oldData])
        #expect(remote.fileData(host: "src", path: "/docs/report.txt") == Data("NEW".utf8))
        #expect(undo.undoStack.isEmpty)
    }

    // MARK: - Item 3: enumeration failures must never delete the source directory

    @Test("Item 3: directory move verification listing failure preserves source and records moved children")
    func directoryMoveVerificationListingFailureKeepsSourceAndRecordsMovedChildren() async throws {
        let (router, remote) = makeRouter()
        let aData = Data("AAA".utf8)
        let bData = Data("BBB".utf8)
        let lateData = Data("LATE-CHILD".utf8)
        seedMockFolder(remote, host: "src", path: "/src", files: ["a.txt": aData, "b.txt": bData])
        remote.seedDirectory(host: "dst", path: "/dst")
        // A new child appears while children are being moved; the verification listing (3rd call:
        // 1st = pre-scan, 2nd = enumerate children) then throws.
        remote.setAfterDeleteHook { [remote] host, path in
            if host == "src", path == "/src/a.txt" {
                remote.seedFile(host: "src", path: "/src/late.txt", data: lateData)
            }
        }
        remote.setListError { host, path, callIndex, _ in
            if host == "src", path == "/src", callIndex >= 3 {
                return .remoteError("injected verification listing failure")
            }
            return nil
        }

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let sourceDir = mockURI("src", "/src")
        cutboard.cut([sourceDir])
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceDir],
            destinationDirectory: mockURI("dst", "/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // Source directory and its remaining children are intact; no recursive delete / rmdir ran.
        #expect(remote.hasDirectory(host: "src", path: "/src"))
        #expect(remote.fileData(host: "src", path: "/src/late.txt") == lateData)
        #expect(remote.hasNode(host: "src", path: "/src/a.txt") == false)
        #expect(remote.hasNode(host: "src", path: "/src/b.txt") == false)
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(remote.removeEmptyDirectoryCalls().isEmpty)
        // Moved children landed at the destination and were recorded for undo.
        #expect(remote.fileData(host: "dst", path: "/dst/src/a.txt") == aData)
        #expect(remote.fileData(host: "dst", path: "/dst/src/b.txt") == bData)
        #expect(undo.undoStack.count == 1)
        #expect(!cutboard.isCut(sourceDir))

        _ = try await undo.undo()
        #expect(remote.fileData(host: "src", path: "/src/a.txt") == aData)
        #expect(remote.fileData(host: "src", path: "/src/b.txt") == bData)
        #expect(remote.fileData(host: "src", path: "/src/late.txt") == lateData)
        #expect(remote.hasNode(host: "dst", path: "/dst/src/a.txt") == false)
        #expect(remote.hasNode(host: "dst", path: "/dst/src/b.txt") == false)
        #expect(remote.nodeLabels(containing: ".folio-stage-").isEmpty)
    }

    @Test("Item 3: new child appearing during a move keeps the source folder and records moved children")
    func directoryMoveNewChildAppearingKeepsSourceFolderAndRecordsMovedChildren() async throws {
        let (router, remote) = makeRouter()
        let aData = Data("AAA".utf8)
        let bData = Data("BBB".utf8)
        let lateData = Data("LATE".utf8)
        seedMockFolder(remote, host: "src", path: "/src", files: ["a.txt": aData, "b.txt": bData])
        remote.seedDirectory(host: "dst", path: "/dst")
        remote.setAfterDeleteHook { [remote] host, path in
            if host == "src", path == "/src/a.txt" {
                remote.seedFile(host: "src", path: "/src/late.txt", data: lateData)
            }
        }

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let sourceDir = mockURI("src", "/src")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [sourceDir],
            destinationDirectory: mockURI("dst", "/dst")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        // The folder was not marked as whole-moved: the new child keeps the source directory alive.
        #expect(remote.hasDirectory(host: "src", path: "/src"))
        #expect(remote.fileData(host: "src", path: "/src/late.txt") == lateData)
        #expect(remote.hasNode(host: "src", path: "/src/a.txt") == false)
        #expect(remote.deleteCalls().contains("src|/src") == false)
        #expect(remote.removeEmptyDirectoryCalls().isEmpty)
        #expect(remote.fileData(host: "dst", path: "/dst/src/a.txt") == aData)
        #expect(remote.fileData(host: "dst", path: "/dst/src/b.txt") == bData)
        #expect(remote.hasNode(host: "dst", path: "/dst/src/late.txt") == false)
        #expect(undo.undoStack.count == 1)

        _ = try await undo.undo()
        #expect(remote.fileData(host: "src", path: "/src/a.txt") == aData)
        #expect(remote.fileData(host: "src", path: "/src/b.txt") == bData)
        #expect(remote.fileData(host: "src", path: "/src/late.txt") == lateData)
        #expect(remote.hasNode(host: "dst", path: "/dst/src/a.txt") == false)
        #expect(remote.hasNode(host: "dst", path: "/dst/src/b.txt") == false)
    }

    @Test("Item 3: skipped child keeps source folder and only moved children are recorded")
    func skippedChildKeepsSourceFolderAndRecordsOnlyMovedChildren() async throws {
        let (router, _) = makeRouter()
        let keepData = Data("SRC-KEEP".utf8)
        let movedData = Data("SRC-MOVED".utf8)
        let dstKeepData = Data("DST-KEEP".utf8)
        _ = try writeLocal("dir-skip/srcA/keep.txt", data: keepData)
        _ = try writeLocal("dir-skip/srcA/move.txt", data: movedData)
        _ = try writeLocal("dir-skip/dst/srcA/keep.txt", data: dstKeepData)
        let dstDir = localURI("dir-skip/dst")
        let srcDir = localURI("dir-skip/srcA")

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router) { prompt in
            if prompt.isFolderConflict {
                return ConflictDecision(resolution: .mergeFolder)
            }
            if prompt.fileName == "keep.txt" {
                return ConflictDecision(resolution: .skip)
            }
            return ConflictDecision(resolution: .replace)
        }
        defer { pb.releaseGlobally() }

        cutboard.cut([srcDir])
        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [srcDir], destinationDirectory: dstDir))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        // Skipped child + source folder remain; moved child is at destination.
        #expect(localData("dir-skip/srcA/keep.txt") == keepData)
        #expect(localData("dir-skip/srcA/move.txt") == nil)
        #expect(localData("dir-skip/dst/srcA/keep.txt") == dstKeepData)
        #expect(localData("dir-skip/dst/srcA/move.txt") == movedData)
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(pairs == [RenamePair(from: srcDir.appendingPathComponent("move.txt"), to: dstDir.appendingPathComponent("srcA/move.txt"))])
        } else {
            Issue.record("Expected a move transaction with only the moved child pair")
        }
        // Cutboard entry for the source folder is consumed because a child actually moved.
        #expect(!cutboard.isCut(srcDir))

        _ = try await undo.undo()
        #expect(localData("dir-skip/srcA/move.txt") == movedData)
        #expect(localData("dir-skip/srcA/keep.txt") == keepData)
        #expect(localData("dir-skip/dst/srcA/keep.txt") == dstKeepData)
        #expect(localData("dir-skip/dst/srcA/move.txt") == nil)
    }

    @Test("Item 3: merge verification listing failure preserves source and records moved children")
    func mergeMoveVerificationListingFailurePreservesSourceAndRecordsMovedChildren() async throws {
        let (router, remote) = makeRouter()
        let aData = Data("A".utf8)
        let bData = Data("B".utf8)
        let dstOnly = Data("DST-ONLY".utf8)
        seedMockFolder(remote, host: "src", path: "/src", files: ["a.txt": aData, "b.txt": bData])
        _ = try writeLocal("merge-list-failure/dst/src/onlyDst.txt", data: dstOnly)
        remote.setListError { host, path, _, childCount in
            if host == "src", path == "/src", childCount == 0 {
                return .remoteError("injected merge verification listing failure")
            }
            return nil
        }

        let (engine, _, undo, _, pb) = makeHarness(router: router) { _ in
            ConflictDecision(resolution: .mergeFolder)
        }
        defer { pb.releaseGlobally() }

        let sourceDir = mockURI("src", "/src")
        let dstDir = localURI("merge-list-failure/dst")
        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [sourceDir], destinationDirectory: dstDir))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // Source folder stays (empty), never recursively deleted.
        #expect(remote.hasDirectory(host: "src", path: "/src"))
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(remote.removeEmptyDirectoryCalls().isEmpty)
        // Actually moved children are at the destination.
        #expect(localData("merge-list-failure/dst/src/a.txt") == aData)
        #expect(localData("merge-list-failure/dst/src/b.txt") == bData)
        #expect(localData("merge-list-failure/dst/src/onlyDst.txt") == dstOnly)
        #expect(undo.undoStack.count == 1)

        _ = try await undo.undo()
        #expect(remote.fileData(host: "src", path: "/src/a.txt") == aData)
        #expect(remote.fileData(host: "src", path: "/src/b.txt") == bData)
        #expect(localData("merge-list-failure/dst/src/a.txt") == nil)
        #expect(localData("merge-list-failure/dst/src/b.txt") == nil)
        #expect(localData("merge-list-failure/dst/src/onlyDst.txt") == dstOnly)
    }

    // MARK: - Item 5: same-protocol different bookmarks route through the right connection

    @Test("Item 5: cross-bookmark move, undo and redo stay on the right connection")
    func crossBookmarkMoveUndoRedoRoutesThroughCorrectConnection() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 20 * 1024, seed: 21)
        remote.seedDirectory(host: "bookmark-a", path: "/docs")
        remote.seedFile(host: "bookmark-a", path: "/docs/report.txt", data: payload)
        remote.seedDirectory(host: "bookmark-b", path: "/docs")

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = mockURI("bookmark-a", "/docs/report.txt")
        let destinationDir = mockURI("bookmark-b", "/docs")
        let expectedDestination = mockURI("bookmark-b", "/docs/report.txt")
        cutboard.cut([source])

        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [source], destinationDirectory: destinationDir))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        #expect(remote.fileData(host: "bookmark-b", path: "/docs/report.txt") == payload)
        #expect(!remote.hasNode(host: "bookmark-a", path: "/docs/report.txt"))
        // The engine must never call RemoteFileProvider.move across two different bookmark hosts.
        for call in remote.moveCalls() {
            let fromHost = call.from.components(separatedBy: "|").first
            let toHost = call.to.components(separatedBy: "|").first
            #expect(fromHost == toHost)
        }
        #expect(undo.undoStack.count == 1)
        #expect(!cutboard.isCut(source))

        // Undo returns the bytes to bookmark A and removes them from bookmark B.
        _ = try await undo.undo()
        #expect(remote.fileData(host: "bookmark-a", path: "/docs/report.txt") == payload)
        #expect(!remote.hasNode(host: "bookmark-b", path: "/docs/report.txt"))

        // Redo sends them back to bookmark B and removes them from A.
        _ = try await undo.redo()
        #expect(remote.fileData(host: "bookmark-b", path: "/docs/report.txt") == payload)
        #expect(!remote.hasNode(host: "bookmark-a", path: "/docs/report.txt"))
        #expect(expectedDestination.lastPathComponent == "report.txt")
    }

    @Test("Item 5: VFSRouter.move across hosts copies, verifies and then deletes the source")
    func vfsRouterMoveAcrossHostsCopiesVerifiesThenDeletes() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 40 * 1024, seed: 23)
        remote.seedDirectory(host: "bookmark-a", path: "/docs")
        remote.seedFile(host: "bookmark-a", path: "/docs/big.bin", data: payload)
        remote.seedDirectory(host: "bookmark-b", path: "/docs")

        try await router.move(
            from: mockURI("bookmark-a", "/docs/big.bin"),
            to: mockURI("bookmark-b", "/docs/big.bin")
        )

        #expect(remote.fileData(host: "bookmark-b", path: "/docs/big.bin") == payload)
        #expect(!remote.hasNode(host: "bookmark-a", path: "/docs/big.bin"))
        // The staged copy is committed with a same-host exclusive move on bookmark B; no move ever
        // crosses from bookmark A to bookmark B.
        #expect(!remote.moveCalls().isEmpty)
        #expect(remote.moveCalls().allSatisfy { $0.from.hasPrefix("bookmark-b|") && $0.to.hasPrefix("bookmark-b|") })
        let writers = remote.writeStreams(forPathContaining: "bookmark-b|/docs/big.bin")
        #expect(writers.count == 1)
        #expect(writers.first?.closeCalls == 1)
        #expect(writers.first?.abortCalls == 0)
        #expect(writers.first?.committed == true)
    }

    @Test("Item 5: VFSRouter.move mid-copy failure leaves the source intact and no partial destination")
    func vfsRouterMoveAcrossHostsMidCopyFailureLeavesSourceAndNoPartialDestination() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 64 * 1024, seed: 25)
        remote.seedDirectory(host: "bookmark-a", path: "/docs")
        remote.seedFile(host: "bookmark-a", path: "/docs/fail.bin", data: payload)
        remote.seedDirectory(host: "bookmark-b", path: "/docs")
        remote.setReadConfig(
            host: "bookmark-a",
            path: "/docs/fail.bin",
            AuditReadStream.Config(throwAfterBytes: 300, error: .remoteError("injected mid-copy read failure"))
        )

        do {
            try await router.move(
                from: mockURI("bookmark-a", "/docs/fail.bin"),
                to: mockURI("bookmark-b", "/docs/fail.bin")
            )
            Issue.record("Expected the cross-connection move to fail mid-copy")
        } catch {
            // Expected.
        }

        // Source intact, no partial destination, writer aborted (never closed).
        #expect(remote.fileData(host: "bookmark-a", path: "/docs/fail.bin") == payload)
        #expect(!remote.hasNode(host: "bookmark-b", path: "/docs/fail.bin"))
        let writers = remote.writeStreams(forPathContaining: "bookmark-b|/docs/fail.bin")
        #expect(writers.count == 1)
        #expect(writers.first?.abortCalls == 1)
        #expect(writers.first?.closeCalls == 0)
        #expect(writers.first?.committed == false)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
    }

    @Test("Item 5: cross-bookmark directory move undo restores the whole tree recursively")
    func directoryMoveAcrossBookmarksAndUndoRestoresRecursively() async throws {
        let (router, remote) = makeRouter()
        let aData = Data("TOP".utf8)
        let bData = AuditTestSupport.deterministicData(count: 18 * 1024, seed: 27)
        remote.seedDirectory(host: "bookmark-a", path: "/project/sub")
        remote.seedFile(host: "bookmark-a", path: "/project/a.txt", data: aData)
        remote.seedFile(host: "bookmark-a", path: "/project/sub/b.bin", data: bData)
        remote.seedDirectory(host: "bookmark-b", path: "/dst")

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let sourceDir = mockURI("bookmark-a", "/project")
        let destinationDir = mockURI("bookmark-b", "/dst")
        cutboard.cut([sourceDir])
        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [sourceDir], destinationDirectory: destinationDir))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        #expect(remote.fileData(host: "bookmark-b", path: "/dst/project/a.txt") == aData)
        #expect(remote.fileData(host: "bookmark-b", path: "/dst/project/sub/b.bin") == bData)
        #expect(!remote.hasNode(host: "bookmark-a", path: "/project"))
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(pairs == [RenamePair(from: sourceDir, to: mockURI("bookmark-b", "/dst/project"))])
        } else {
            Issue.record("Expected one whole-directory move pair")
        }
        // The folder was removed with rmdir semantics, never a recursive source delete.
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)
        #expect(!cutboard.isCut(sourceDir))

        // Undo recursively copies the tree back to bookmark A and removes it from B.
        _ = try await undo.undo()
        #expect(remote.fileData(host: "bookmark-a", path: "/project/a.txt") == aData)
        #expect(remote.fileData(host: "bookmark-a", path: "/project/sub/b.bin") == bData)
        #expect(!remote.hasNode(host: "bookmark-b", path: "/dst/project"))

        // Redo moves the tree back to bookmark B.
        _ = try await undo.redo()
        #expect(remote.fileData(host: "bookmark-b", path: "/dst/project/a.txt") == aData)
        #expect(remote.fileData(host: "bookmark-b", path: "/dst/project/sub/b.bin") == bData)
        #expect(!remote.hasNode(host: "bookmark-a", path: "/project"))
    }

    @Test("Item 5: AtomicBatchMover probe errors abort the whole batch before moving anything")
    func atomicBatchMoverProbeErrorsAbortBeforeMoving() async throws {
        // Source probe error.
        let (router, remote) = makeRouter()
        remote.seedDirectory(host: "a", path: "/dir")
        remote.seedFile(host: "a", path: "/dir/x.txt", data: Data("X".utf8))
        remote.failNextMetadata(host: "a", path: "/dir/x.txt", error: .remoteError("probe timeout"))
        do {
            try await AtomicBatchMover.execute(
                pairs: [RenamePair(from: mockURI("a", "/dir/x.txt"), to: mockURI("a", "/dir/z.txt"))],
                router: router
            )
            Issue.record("Expected the batch to abort on a throwing source probe")
        } catch {
            // Expected.
        }
        #expect(remote.moveCalls().isEmpty)
        #expect(remote.fileData(host: "a", path: "/dir/x.txt") == Data("X".utf8))
        #expect(!remote.hasNode(host: "a", path: "/dir/z.txt"))

        // Destination probe error (must not be misread as "destination free").
        let (router2, remote2) = makeRouter()
        remote2.seedDirectory(host: "a", path: "/dir")
        remote2.seedFile(host: "a", path: "/dir/x.txt", data: Data("X".utf8))
        remote2.seedFile(host: "a", path: "/dir/z.txt", data: Data("EXISTING".utf8))
        remote2.failNextMetadata(host: "a", path: "/dir/z.txt", error: .permissionDenied(mockURI("a", "/dir/z.txt")))
        do {
            try await AtomicBatchMover.execute(
                pairs: [RenamePair(from: mockURI("a", "/dir/x.txt"), to: mockURI("a", "/dir/z.txt"))],
                router: router2
            )
            Issue.record("Expected the batch to abort on a throwing destination probe")
        } catch {
            // Expected.
        }
        #expect(remote2.moveCalls().isEmpty)
        #expect(remote2.fileData(host: "a", path: "/dir/x.txt") == Data("X".utf8))
        #expect(remote2.fileData(host: "a", path: "/dir/z.txt") == Data("EXISTING".utf8))
    }

    @Test("Item 5: AtomicBatchMover partial failure rolls the batch back")
    func atomicBatchMoverPartialFailureRollsBack() async throws {
        let pairs = [
            RenamePair(from: mockURI("a", "/dir/a.txt"), to: mockURI("a", "/dir/x.txt")),
            RenamePair(from: mockURI("a", "/dir/b.txt"), to: mockURI("a", "/dir/y.txt"))
        ]

        // Phase 1 failure: staging the second source fails.
        do {
            let (router, remote) = makeRouter()
            remote.seedDirectory(host: "a", path: "/dir")
            remote.seedFile(host: "a", path: "/dir/a.txt", data: Data("A".utf8))
            remote.seedFile(host: "a", path: "/dir/b.txt", data: Data("B".utf8))
            remote.setMoveError { from, to in
                if from.path == "/dir/b.txt", to.lastPathComponent.hasPrefix(".folio-stage-") {
                    return .remoteError("injected phase-1 failure")
                }
                return nil
            }
            do {
                try await AtomicBatchMover.execute(pairs: pairs, router: router)
                Issue.record("Expected phase-1 staging failure")
            } catch {
                // Expected.
            }
            #expect(remote.fileData(host: "a", path: "/dir/a.txt") == Data("A".utf8))
            #expect(remote.fileData(host: "a", path: "/dir/b.txt") == Data("B".utf8))
            #expect(!remote.hasNode(host: "a", path: "/dir/x.txt"))
            #expect(!remote.hasNode(host: "a", path: "/dir/y.txt"))
            #expect(remote.nodeLabels(containing: ".folio-stage-").isEmpty)
        }

        // Phase 2 failure: finalizing the second destination fails.
        do {
            let (router, remote) = makeRouter()
            remote.seedDirectory(host: "a", path: "/dir")
            remote.seedFile(host: "a", path: "/dir/a.txt", data: Data("A".utf8))
            remote.seedFile(host: "a", path: "/dir/b.txt", data: Data("B".utf8))
            remote.setMoveError { _, to in
                if to.path == "/dir/y.txt" {
                    return .remoteError("injected phase-2 failure")
                }
                return nil
            }
            do {
                try await AtomicBatchMover.execute(pairs: pairs, router: router)
                Issue.record("Expected phase-2 finalize failure")
            } catch {
                // Expected.
            }
            #expect(remote.fileData(host: "a", path: "/dir/a.txt") == Data("A".utf8))
            #expect(remote.fileData(host: "a", path: "/dir/b.txt") == Data("B".utf8))
            #expect(!remote.hasNode(host: "a", path: "/dir/x.txt"))
            #expect(!remote.hasNode(host: "a", path: "/dir/y.txt"))
            #expect(remote.nodeLabels(containing: ".folio-stage-").isEmpty)
        }
    }

    // MARK: - Item 7: throwing three-state probes on write paths

    @Test("Item 7: destination probe error aborts before opening a write stream and never overwrites")
    func destinationProbeErrorAbortsBeforeOpeningWriteStream() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-TARGET".utf8)
        let newData = Data("NEW-SOURCE".utf8)
        remote.seedDirectory(host: "mock-target", path: "/docs")
        remote.seedFile(host: "mock-target", path: "/docs/report.txt", data: oldData)
        remote.failNextMetadata(host: "mock-target", path: "/docs/report.txt", error: .remoteError("probe timeout"))
        let source = try writeLocal("probe-dest/src/report.txt", data: newData)

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: mockURI("mock-target", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(remote.writeRecordCount() == 0)
        #expect(remote.fileData(host: "mock-target", path: "/docs/report.txt") == oldData)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 7: probe returning nil only for notFound lets writes proceed")
    func destinationProbeNotFoundOnlyAllowsWrite() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 16 * 1024, seed: 31)
        remote.seedDirectory(host: "mock-target", path: "/docs")
        let source = try writeLocal("probe-notfound/src/report.bin", data: payload)

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: mockURI("mock-target", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        #expect(remote.fileData(host: "mock-target", path: "/docs/report.bin") == payload)
        let writers = remote.writeStreams(forPathContaining: "mock-target|/docs/report.bin")
        #expect(writers.count == 1)
        #expect(writers.first?.closeCalls == 1)
        #expect(writers.first?.abortCalls == 0)
    }

    @Test("Item 7: keep-both name search aborts on a throwing probe and never overwrites")
    func keepBothNameProbeErrorAbortsWithoutWrite() async throws {
        let (router, remote) = makeRouter()
        let oldData = Data("OLD-PHOTO".utf8)
        let existingSecond = Data("EXISTING-PHOTO-2".utf8)
        remote.seedDirectory(host: "mock-target", path: "/photos")
        remote.seedFile(host: "mock-target", path: "/photos/photo.png", data: oldData)
        remote.seedFile(host: "mock-target", path: "/photos/photo 2.png", data: existingSecond)
        // The first keep-both candidate's probe throws; it must not be treated as "name is free".
        remote.failNextMetadata(
            host: "mock-target",
            path: "/photos/photo 2.png",
            error: .remoteError("keep-both probe timeout")
        )
        let source = try writeLocal("probe-keepboth/src/photo.png", data: Data("NEW-PHOTO".utf8))

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: mockURI("mock-target", "/photos"),
            conflictPolicy: .keepBoth
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(remote.writeRecordCount() == 0)
        #expect(remote.fileData(host: "mock-target", path: "/photos/photo.png") == oldData)
        #expect(remote.fileData(host: "mock-target", path: "/photos/photo 2.png") == existingSecond)
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 7: destination-directory probe error fails before creating anything")
    func destinationDirectoryProbeErrorFailsBeforeCreateDirectory() async throws {
        let (router, remote) = makeRouter()
        remote.seedDirectory(host: "mock-target", path: "/")
        remote.failNextMetadata(
            host: "mock-target",
            path: "/missing",
            error: .permissionDenied(mockURI("mock-target", "/missing"))
        )
        let source = try writeLocal("probe-destdir/src/report.txt", data: Data("PAYLOAD".utf8))

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [source],
            destinationDirectory: mockURI("mock-target", "/missing")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        #expect(remote.createDirectoryCalls().isEmpty)
        #expect(remote.writeRecordCount() == 0)
        #expect(!remote.hasNode(host: "mock-target", path: "/missing"))
    }

    @Test("Item 7: source probe errors and not-found fail the job before touching the destination")
    func sourceProbeErrorsFailBeforeWriting() async throws {
        let (router, remote) = makeRouter()
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/report.txt", data: Data("SOURCE".utf8))
        remote.failNextMetadata(host: "src", path: "/docs/report.txt", error: .remoteError("probe timeout"))
        let dstDir = try makeLocalDir("probe-source/dst")

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let timeoutJobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [mockURI("src", "/docs/report.txt")],
            destinationDirectory: dstDir
        ))
        let timeoutJob = await waitForJob(engine, timeoutJobID)
        #expect(failureMessage(timeoutJob?.status) != nil)
        #expect(localTree("probe-source/dst") == ["/": Data()])

        let missingJobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [mockURI("src", "/docs/nope.txt")],
            destinationDirectory: dstDir
        ))
        let missingJob = await waitForJob(engine, missingJobID)
        let message = failureMessage(missingJob?.status)
        #expect(message?.contains("找不到源文件") == true)
        #expect(localTree("probe-source/dst") == ["/": Data()])
    }

    @Test("Item 7: create-file/create-folder and their undo paths use throwing probes")
    func createOperationsAndUndoUseThrowingProbes() async throws {
        let (router, remote) = makeRouter()
        remote.seedDirectory(host: "mock", path: "/docs")
        let undo = UndoTransactionManager(
            router: router,
            snapshotStore: UndoSnapshotStore(baseDirectory: snapshotBase)
        )
        let note = mockURI("mock", "/docs/note.md")
        let folder = mockURI("mock", "/docs/newdir")

        // Throwing probe on create-file: no write stream opened, nothing created.
        remote.failNextMetadata(host: "mock", path: "/docs/note.md", error: .remoteError("probe timeout"))
        do {
            try await undo.performCreateFile(at: note, contents: Data("N".utf8))
            Issue.record("Expected performCreateFile to abort on a throwing probe")
        } catch {
            // Expected.
        }
        #expect(remote.writeRecordCount() == 0)
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(undo.undoStack.isEmpty)

        // Throwing probe on create-directory: createDirectory never called.
        remote.failNextMetadata(
            host: "mock",
            path: "/docs/newdir",
            error: .permissionDenied(folder)
        )
        do {
            try await undo.performCreateDirectory(at: folder)
            Issue.record("Expected performCreateDirectory to abort on a throwing probe")
        } catch {
            // Expected.
        }
        #expect(remote.createDirectoryCalls().isEmpty)
        #expect(!remote.hasNode(host: "mock", path: "/docs/newdir"))
        #expect(undo.undoStack.isEmpty)

        // Normal create still works (notFound -> probe nil).
        try await undo.performCreateFile(at: note, contents: Data("N".utf8))
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == Data("N".utf8))
        #expect(undo.undoStack.count == 1)

        // Existing destination is refused without opening a write stream.
        let writesBefore = remote.writeRecordCount()
        do {
            try await undo.performCreateFile(at: note, contents: Data("OTHER".utf8))
            Issue.record("Expected destinationAlreadyExists")
        } catch let error as TransferError {
            if case .destinationAlreadyExists = error {} else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(remote.writeRecordCount() == writesBefore)
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == Data("N".utf8))

        try await undo.performCreateDirectory(at: folder)
        #expect(remote.hasDirectory(host: "mock", path: "/docs/newdir"))
        #expect(undo.undoStack.count == 2)

        // Undo create-folder with a throwing probe leaves the folder untouched.
        remote.failNextMetadata(host: "mock", path: "/docs/newdir", error: .remoteError("probe timeout"))
        do {
            _ = try await undo.undo()
            Issue.record("Expected undo to abort on a throwing probe")
        } catch {
            // Expected.
        }
        #expect(remote.hasDirectory(host: "mock", path: "/docs/newdir"))
        #expect(undo.undoStack.count == 2)
    }

    // MARK: - Item 8: streamed byte counts must be verified; errors abort, never commit

    @Test("Item 8: declared-length conflict is rejected before any writer opens and never commits the file")
    func streamLengthMismatchAbortsAndNeverCommits() async throws {
        let (router, remote) = makeRouter()
        let shortData = Data("SHORT".utf8)
        remote.seedDirectory(host: "src", path: "/docs")
        remote.seedFile(host: "src", path: "/docs/big.bin", data: shortData)
        remote.setReadConfig(
            host: "src",
            path: "/docs/big.bin",
            AuditReadStream.Config(declaredTotalBytes: 1000)
        )
        remote.seedDirectory(host: "dst", path: "/docs")

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let source = mockURI("src", "/docs/big.bin")
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // R2-04: source metadata (5 bytes) and the reader's declared total (1000 bytes) conflict,
        // so the transfer is rejected BEFORE any writer is opened: no staging target is created,
        // the writer never commits, and the source stays intact.
        #expect(remote.writeRecordCount() == 0)
        #expect(remote.writeStreams(forPathContaining: "dst|/docs/big.bin").isEmpty)
        #expect(!remote.hasNode(host: "dst", path: "/docs/big.bin"))
        #expect(remote.nodeLabels(containing: ".folio-transfer-").isEmpty)
        #expect(remote.fileData(host: "src", path: "/docs/big.bin") == shortData)
        #expect(remote.readStream(host: "src", path: "/docs/big.bin")?.closeCalls == 1)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 8: writer failure on the second chunk aborts (never closes) and preserves the source")
    func streamWriteFailureAbortsNeverClosesAndPreservesSource() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 24 * 1024, seed: 33)
        let source = try writeLocal("stream-write-fail/src/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")
        // Non-replace transfers stage at `"<targetName>.folio-transfer-tmp-<token>"` (R2-02), so the
        // failure is configured against the staging path rather than the final target.
        remote.setWriteConfigProvider { _, path in
            guard path.contains("report.bin.folio-transfer-tmp-") else { return nil }
            return AuditWriteStream.Config(writeFailureAtChunk: 2, error: .remoteError("injected write failure"))
        }

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        let writers = remote.writeStreams(forPathContaining: "dst|/docs/report.bin")
        #expect(writers.count == 1)
        #expect(writers.first?.closeCalls == 0)
        #expect(writers.first?.abortCalls == 1)
        #expect(writers.first?.committed == false)
        #expect(remote.writeStreams(forPathContaining: "dst|/docs").count == 1)
        #expect(!remote.hasNode(host: "dst", path: "/docs/report.bin"))
        #expect(localData("stream-write-fail/src/report.bin") == payload)
        #expect(undo.undoStack.isEmpty)
    }

    @Test("Item 8: successful streamed move closes exactly once and deletes the source afterwards")
    func streamCopySuccessClosesExactlyOnce() async throws {
        let (router, remote) = makeRouter()
        let payload = AuditTestSupport.deterministicData(count: 40 * 1024, seed: 35)
        let source = try writeLocal("stream-success/src/report.bin", data: payload)
        remote.seedDirectory(host: "dst", path: "/docs")

        let (engine, _, undo, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [source],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        let writers = remote.writeStreams(forPathContaining: "dst|/docs/report.bin")
        #expect(writers.count == 1)
        #expect(writers.first?.closeCalls == 1)
        #expect(writers.first?.abortCalls == 0)
        #expect(writers.first?.committed == true)
        #expect(remote.fileData(host: "dst", path: "/docs/report.bin") == payload)
        #expect(localData("stream-success/src/report.bin") == nil)
        #expect(undo.undoStack.count == 1)
    }

    // MARK: - Item 10: duplicating a folder in the same directory

    @Test("Item 10: duplicating an empty folder in place creates Folder 2, Folder 3, ...")
    func duplicateEmptyFolderInSameDirectoryUsesKeepBothNames() async throws {
        let (router, _) = makeRouter()
        let folder = try makeLocalDir("dup-empty/Folder")
        let parent = folder.deletingLastPathComponent

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let firstID = try #require(engine.enqueueDuplicate(sources: [folder]).first)
        let firstJob = await waitForJob(engine, firstID)
        #expect(firstJob?.status == .completed)
        #expect(FileManager.default.fileExists(atPath: localURL("dup-empty/Folder 2").path))

        let secondID = try #require(engine.enqueueDuplicate(sources: [folder]).first)
        let secondJob = await waitForJob(engine, secondID)
        #expect(secondJob?.status == .completed)
        #expect(FileManager.default.fileExists(atPath: localURL("dup-empty/Folder 2").path))
        #expect(FileManager.default.fileExists(atPath: localURL("dup-empty/Folder 3").path))
        #expect(FileManager.default.fileExists(atPath: localURL("dup-empty/Folder/Folder 2").path) == false)
        #expect(parent.lastPathComponent == "dup-empty")
    }

    @Test("Item 10: duplicating a nested folder copies its whole tree without recursing into the copy")
    func duplicateNestedFolderCopiesCompleteTreeWithoutRecursion() async throws {
        let (router, _) = makeRouter()
        _ = try writeLocal("dup-nested/Folder/root.txt", data: Data("ROOT".utf8))
        _ = try writeLocal("dup-nested/Folder/sub/deep/file.txt", data: Data("DEEP".utf8))
        _ = try writeLocal("dup-nested/Folder/sub/other.bin", data: AuditTestSupport.deterministicData(count: 12 * 1024, seed: 41))
        let folder = localURI("dup-nested/Folder")
        let originalTree = localTree("dup-nested/Folder")

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let firstID = try #require(engine.enqueueDuplicate(sources: [folder]).first)
        let firstJob = await waitForJob(engine, firstID)
        #expect(firstJob?.status == .completed)
        #expect(localTree("dup-nested/Folder 2") == originalTree)

        let secondID = try #require(engine.enqueueDuplicate(sources: [folder]).first)
        let secondJob = await waitForJob(engine, secondID)
        #expect(secondJob?.status == .completed)
        #expect(localTree("dup-nested/Folder 2") == originalTree)
        #expect(localTree("dup-nested/Folder 3") == originalTree)
        #expect(localTree("dup-nested/Folder") == originalTree)
        // No duplicate was copied inside the source folder or inside itself.
        #expect(localTree("dup-nested/Folder/Folder 2").isEmpty)
        #expect(localTree("dup-nested/Folder 2/Folder 2").isEmpty)
        #expect(localTree("dup-nested/Folder 3/Folder 2").isEmpty)
        #expect(localLeftovers("dup-nested").isEmpty)
    }

    @Test("Item 10: copying/moving a folder into itself or its own subdirectory is rejected")
    func copyOrMoveFolderIntoOwnSubdirectoryOrItselfIsRejected() async throws {
        let (router, _) = makeRouter()
        _ = try writeLocal("dup-self/A/child.txt", data: Data("CHILD".utf8))
        let folder = localURI("dup-self/A")
        let originalTree = localTree("dup-self/A")

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let subDir = folder.appendingPathComponent("sub")

        // Copy A into A/sub (destination parent is a descendant of A): rejected before creating sub.
        let copyIntoSubID = try #require(await engine.enqueueAsync(kind: .copy, sources: [folder], destinationDirectory: subDir))
        let copyIntoSubJob = await waitForJob(engine, copyIntoSubID)
        #expect(
            failureMessage(copyIntoSubJob?.status)
                == TransferError.cannotMoveIntoSelf(
                    source: folder,
                    destination: subDir.appendingPathComponent("A", isDirectory: true)
                ).localizedDescription
        )
        #expect(!FileManager.default.fileExists(atPath: localURL("dup-self/A/sub").path))
        #expect(localTree("dup-self/A") == originalTree)

        // Copy A into A itself (destination parent == source): rejected.
        let copyIntoSelfID = try #require(await engine.enqueueAsync(kind: .copy, sources: [folder], destinationDirectory: folder))
        let copyIntoSelfJob = await waitForJob(engine, copyIntoSelfID)
        #expect(
            failureMessage(copyIntoSelfJob?.status)
                == TransferError.cannotMoveIntoSelf(
                    source: folder,
                    destination: folder.appendingPathComponent("A", isDirectory: true)
                ).localizedDescription
        )
        #expect(!FileManager.default.fileExists(atPath: localURL("dup-self/A/A").path))
        #expect(localTree("dup-self/A") == originalTree)

        // Move A into A/sub: also rejected, source untouched.
        let moveIntoSubID = try #require(await engine.enqueueAsync(kind: .move, sources: [folder], destinationDirectory: subDir))
        let moveIntoSubJob = await waitForJob(engine, moveIntoSubID)
        #expect(failureMessage(moveIntoSubJob?.status) != nil)
        #expect(!FileManager.default.fileExists(atPath: localURL("dup-self/A/sub").path))
        #expect(localTree("dup-self/A") == originalTree)
    }

    // MARK: - Item 11: bundles, packages, symlinks and attributes

    @Test("Item 11: local app bundle, package, symlink and attributes survive copy and move")
    func localBundleSymlinkAndAttributesSurviveCopyAndMove() async throws {
        let (router, _) = makeRouter()
        let fixedDate = Date(timeIntervalSince1970: 1_600_000_000)
        let script = Data("#!/bin/sh\necho demo\n".utf8)

        _ = try writeLocal("bundle-local/src/Demo.app/Contents/MacOS/Demo", data: script)
        _ = try writeLocal("bundle-local/src/Demo.app/Contents/Info.plist", data: Data("<plist>demo</plist>".utf8))
        _ = try writeLocal("bundle-local/src/Demo.app/Contents/Resources/icon.bin", data: Data("ICON".utf8))
        _ = try writeLocal("bundle-local/src/Thing.bundle/Contents/Info.plist", data: Data("<plist>bundle</plist>".utf8))

        let exeURL = localURL("bundle-local/src/Demo.app/Contents/MacOS/Demo")
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o755), .modificationDate: fixedDate], ofItemAtPath: exeURL.path)
        let appURL = localURL("bundle-local/src/Demo.app")
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o750), .modificationDate: fixedDate], ofItemAtPath: appURL.path)

        let linkURL = localURL("bundle-local/src/link")
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "Demo.app/Contents/MacOS/Demo")

        // Foundation detection: app/package are physical directories; symlink kind wins.
        let localProvider = LocalFileProvider()
        let appMeta = try await localProvider.metadata(for: localURI("bundle-local/src/Demo.app"))
        let bundleMeta = try await localProvider.metadata(for: localURI("bundle-local/src/Thing.bundle"))
        let linkMeta = try await localProvider.metadata(for: localURI("bundle-local/src/link"))
        #expect(appMeta.isPhysicalDirectory)
        #expect(appMeta.isPackage)
        #expect(bundleMeta.isPhysicalDirectory)
        #expect(linkMeta.kind == .symlink)
        #expect(linkMeta.isSymlink)

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        let dstDir = try makeLocalDir("bundle-local/copy-dst")
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [
                localURI("bundle-local/src/Demo.app"),
                localURI("bundle-local/src/Thing.bundle"),
                localURI("bundle-local/src/link")
            ],
            destinationDirectory: dstDir
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(copyJob?.status == .completed)

        #expect(localData("bundle-local/copy-dst/Demo.app/Contents/MacOS/Demo") == script)
        #expect(localData("bundle-local/copy-dst/Demo.app/Contents/Info.plist") == Data("<plist>demo</plist>".utf8))
        #expect(localData("bundle-local/copy-dst/Demo.app/Contents/Resources/icon.bin") == Data("ICON".utf8))
        #expect(localData("bundle-local/copy-dst/Thing.bundle/Contents/Info.plist") == Data("<plist>bundle</plist>".utf8))
        #expect(posixMode(at: "bundle-local/copy-dst/Demo.app/Contents/MacOS/Demo").map { $0 & 0o777 } == 0o755)
        #expect(posixMode(at: "bundle-local/copy-dst/Demo.app").map { $0 & 0o777 } == 0o750)
        let copiedExecDate = modificationDate(at: "bundle-local/copy-dst/Demo.app/Contents/MacOS/Demo")
        #expect(copiedExecDate != nil && abs(copiedExecDate!.timeIntervalSince(fixedDate)) < 1.0)
        let copiedAppDate = modificationDate(at: "bundle-local/copy-dst/Demo.app")
        #expect(copiedAppDate != nil && abs(copiedAppDate!.timeIntervalSince(fixedDate)) < 1.0)

        // Symlink is recreated as a symlink pointing at the same relative target (not followed).
        let copiedLink = localURL("bundle-local/copy-dst/link")
        let linkAttrs = try FileManager.default.attributesOfItem(atPath: copiedLink.path)
        #expect(linkAttrs[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: copiedLink.path) == "Demo.app/Contents/MacOS/Demo")

        // Move the copied bundle + symlink + package into another directory (local O(1) rename).
        let moveDst = try makeLocalDir("bundle-local/move-dst")
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [
                localURI("bundle-local/copy-dst/Demo.app"),
                localURI("bundle-local/copy-dst/Thing.bundle"),
                localURI("bundle-local/copy-dst/link")
            ],
            destinationDirectory: moveDst
        ))
        let moveJob = await waitForJob(engine, moveID)
        #expect(moveJob?.status == .completed)

        #expect(localData("bundle-local/move-dst/Demo.app/Contents/MacOS/Demo") == script)
        #expect(localData("bundle-local/move-dst/Thing.bundle/Contents/Info.plist") == Data("<plist>bundle</plist>".utf8))
        #expect(posixMode(at: "bundle-local/move-dst/Demo.app/Contents/MacOS/Demo").map { $0 & 0o777 } == 0o755)
        let movedLink = localURL("bundle-local/move-dst/link")
        let movedLinkAttrs = try FileManager.default.attributesOfItem(atPath: movedLink.path)
        #expect(movedLinkAttrs[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: movedLink.path) == "Demo.app/Contents/MacOS/Demo")
        #expect(!FileManager.default.fileExists(atPath: localURL("bundle-local/copy-dst/Demo.app").path))
        #expect(!FileManager.default.fileExists(atPath: localURL("bundle-local/copy-dst/link").path))
    }

    @Test("Item 11: mock application/package kinds and executable modes survive streamed transfers to local")
    func mockBundleKindsAndExecutableModesSurviveStreamedTransfers() async throws {
        let (router, remote) = makeRouter()
        let fixedDate = Date(timeIntervalSince1970: 1_650_000_000)
        let script = Data("#!/bin/sh\necho streamed\n".utf8)
        let plist = Data("<plist>app</plist>".utf8)
        let resource = AuditTestSupport.deterministicData(count: 14 * 1024, seed: 43)

        remote.seedDirectory(
            host: "mac",
            path: "/Apps/Demo.app",
            kind: .application,
            posixPermissions: 0o750,
            modifiedAt: fixedDate
        )
        remote.seedDirectory(host: "mac", path: "/Apps/Demo.app/Contents")
        remote.seedDirectory(host: "mac", path: "/Apps/Demo.app/Contents/MacOS")
        remote.seedDirectory(host: "mac", path: "/Apps/Demo.app/Contents/Resources")
        remote.seedFile(
            host: "mac",
            path: "/Apps/Demo.app/Contents/MacOS/Demo",
            data: script,
            posixPermissions: 0o755,
            modifiedAt: fixedDate
        )
        remote.seedFile(host: "mac", path: "/Apps/Demo.app/Contents/Info.plist", data: plist)
        remote.seedFile(host: "mac", path: "/Apps/Demo.app/Contents/Resources/icon.bin", data: resource)

        remote.seedDirectory(host: "mac", path: "/Libs/Thing.bundle", kind: .package, posixPermissions: 0o755)
        remote.seedDirectory(host: "mac", path: "/Libs/Thing.bundle/Contents")
        remote.seedFile(host: "mac", path: "/Libs/Thing.bundle/Contents/Info.plist", data: Data("<plist>bundle</plist>".utf8))

        remote.seedDirectory(host: "mac", path: "/scripts")
        remote.seedFile(
            host: "mac",
            path: "/scripts/run.sh",
            data: script,
            posixPermissions: 0o755,
            modifiedAt: fixedDate
        )

        let (engine, _, _, _, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        // Copy a mock `.application` bundle to a local directory through the streamed engine path.
        let copyDst = try makeLocalDir("bundle-stream/copy")
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [mockURI("mac", "/Apps/Demo.app")],
            destinationDirectory: copyDst
        ))
        let copyJob = await waitForJob(engine, copyID)
        #expect(copyJob?.status == .completed)
        #expect(localData("bundle-stream/copy/Demo.app/Contents/MacOS/Demo") == script)
        #expect(localData("bundle-stream/copy/Demo.app/Contents/Info.plist") == plist)
        #expect(localData("bundle-stream/copy/Demo.app/Contents/Resources/icon.bin") == resource)
        #expect(posixMode(at: "bundle-stream/copy/Demo.app/Contents/MacOS/Demo").map { $0 & 0o777 } == 0o755)
        #expect(posixMode(at: "bundle-stream/copy/Demo.app").map { $0 & 0o777 } == 0o750)
        let copiedAppDate = modificationDate(at: "bundle-stream/copy/Demo.app")
        #expect(copiedAppDate != nil && abs(copiedAppDate!.timeIntervalSince(fixedDate)) < 1.0)
        let copiedExeDate = modificationDate(at: "bundle-stream/copy/Demo.app/Contents/MacOS/Demo")
        #expect(copiedExeDate != nil && abs(copiedExeDate!.timeIntervalSince(fixedDate)) < 1.0)

        // Move the mock `.application` bundle (recursive directory move) to another local dir.
        let moveAppDst = try makeLocalDir("bundle-stream/move-app")
        let moveAppID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [mockURI("mac", "/Apps/Demo.app")],
            destinationDirectory: moveAppDst
        ))
        let moveAppJob = await waitForJob(engine, moveAppID)
        #expect(moveAppJob?.status == .completed)
        #expect(localData("bundle-stream/move-app/Demo.app/Contents/MacOS/Demo") == script)
        #expect(localData("bundle-stream/move-app/Demo.app/Contents/Resources/icon.bin") == resource)
        #expect(posixMode(at: "bundle-stream/move-app/Demo.app").map { $0 & 0o777 } == 0o750)
        #expect(!remote.hasNode(host: "mac", path: "/Apps/Demo.app"))
        #expect(remote.recursiveDirectoryDeleteCalls().isEmpty)

        // Move a mock `.package` bundle to local.
        let moveBundleDst = try makeLocalDir("bundle-stream/move-bundle")
        let moveBundleID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [mockURI("mac", "/Libs/Thing.bundle")],
            destinationDirectory: moveBundleDst
        ))
        let moveBundleJob = await waitForJob(engine, moveBundleID)
        #expect(moveBundleJob?.status == .completed)
        #expect(localData("bundle-stream/move-bundle/Thing.bundle/Contents/Info.plist") == Data("<plist>bundle</plist>".utf8))
        #expect(!remote.hasNode(host: "mac", path: "/Libs/Thing.bundle"))

        // Move an executable script: streamed write must preserve mode 0o755 and mtime.
        let moveScriptDst = try makeLocalDir("bundle-stream/move-script")
        let moveScriptID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [mockURI("mac", "/scripts/run.sh")],
            destinationDirectory: moveScriptDst
        ))
        let moveScriptJob = await waitForJob(engine, moveScriptID)
        #expect(moveScriptJob?.status == .completed)
        #expect(localData("bundle-stream/move-script/run.sh") == script)
        #expect(posixMode(at: "bundle-stream/move-script/run.sh").map { $0 & 0o777 } == 0o755)
        let scriptDate = modificationDate(at: "bundle-stream/move-script/run.sh")
        #expect(scriptDate != nil && abs(scriptDate!.timeIntervalSince(fixedDate)) < 1.0)
        #expect(!remote.hasNode(host: "mac", path: "/scripts/run.sh"))
    }

    // MARK: - Item 12: merge-move and partial multi-source moves record undo + consume cut state

    @Test("Item 12: merge-move records only moved children, undo restores them, cutboard consumed")
    func mergeMoveRecordsOnlyMovedChildrenAndConsumesCutboard() async throws {
        let (router, _) = makeRouter()
        _ = try writeLocal("merge-move/src/folder/shared.txt", data: Data("SRC-SHARED".utf8))
        _ = try writeLocal("merge-move/src/folder/moved.txt", data: Data("MOVED".utf8))
        _ = try writeLocal("merge-move/src/folder/onlySrc.txt", data: Data("ONLY-SRC".utf8))
        _ = try writeLocal("merge-move/src/folder/sub/inner.txt", data: Data("INNER-SRC".utf8))
        _ = try writeLocal("merge-move/src/folder/sub/extra.txt", data: Data("EXTRA".utf8))
        _ = try writeLocal("merge-move/dst/folder/shared.txt", data: Data("DST-SHARED".utf8))
        _ = try writeLocal("merge-move/dst/folder/onlyDst.txt", data: Data("ONLY-DST".utf8))
        _ = try writeLocal("merge-move/dst/folder/sub/inner.txt", data: Data("INNER-DST".utf8))
        let unrelated = try writeLocal("merge-move/unrelated.txt", data: Data("UNRELATED".utf8))

        let srcFolder = localURI("merge-move/src/folder")
        let dstDir = localURI("merge-move/dst")

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router) { prompt in
            if prompt.isFolderConflict { return ConflictDecision(resolution: .mergeFolder) }
            if prompt.fileName == "shared.txt" || prompt.fileName == "inner.txt" {
                return ConflictDecision(resolution: .skip)
            }
            return ConflictDecision(resolution: .replace)
        }
        defer { pb.releaseGlobally() }

        cutboard.cut([srcFolder, unrelated])
        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [srcFolder], destinationDirectory: dstDir))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        // Skipped children + source folder remain; moved children left the source.
        #expect(localData("merge-move/src/folder/shared.txt") == Data("SRC-SHARED".utf8))
        #expect(localData("merge-move/src/folder/sub/inner.txt") == Data("INNER-SRC".utf8))
        #expect(localData("merge-move/src/folder/moved.txt") == nil)
        #expect(localData("merge-move/src/folder/onlySrc.txt") == nil)
        #expect(localData("merge-move/src/folder/sub/extra.txt") == nil)
        // Destination keeps its originals and receives only the non-conflicting children.
        #expect(localData("merge-move/dst/folder/shared.txt") == Data("DST-SHARED".utf8))
        #expect(localData("merge-move/dst/folder/onlyDst.txt") == Data("ONLY-DST".utf8))
        #expect(localData("merge-move/dst/folder/sub/inner.txt") == Data("INNER-DST".utf8))
        #expect(localData("merge-move/dst/folder/moved.txt") == Data("MOVED".utf8))
        #expect(localData("merge-move/dst/folder/onlySrc.txt") == Data("ONLY-SRC".utf8))
        #expect(localData("merge-move/dst/folder/sub/extra.txt") == Data("EXTRA".utf8))

        // Undo records are child pairs only (never the pre-existing destination folder pair).
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            let expected: Set<RenamePair> = [
                RenamePair(
                    from: localURI("merge-move/src/folder/moved.txt"),
                    to: localURI("merge-move/dst/folder/moved.txt")
                ),
                RenamePair(
                    from: localURI("merge-move/src/folder/onlySrc.txt"),
                    to: localURI("merge-move/dst/folder/onlySrc.txt")
                ),
                RenamePair(
                    from: localURI("merge-move/src/folder/sub/extra.txt"),
                    to: localURI("merge-move/dst/folder/sub/extra.txt")
                )
            ]
            #expect(Set(pairs) == expected)
            #expect(pairs.count == 3)
        } else {
            Issue.record("Expected a move transaction with the merged child pairs")
        }

        // Cutboard: the moved source folder entry is consumed; unrelated cut entry stays.
        #expect(!cutboard.isCut(srcFolder))
        #expect(cutboard.isCut(unrelated))

        // Undo restores every moved child to its source; skipped items stay where they were.
        _ = try await undo.undo()
        #expect(localData("merge-move/src/folder/moved.txt") == Data("MOVED".utf8))
        #expect(localData("merge-move/src/folder/onlySrc.txt") == Data("ONLY-SRC".utf8))
        #expect(localData("merge-move/src/folder/sub/extra.txt") == Data("EXTRA".utf8))
        #expect(localData("merge-move/src/folder/shared.txt") == Data("SRC-SHARED".utf8))
        #expect(localData("merge-move/src/folder/sub/inner.txt") == Data("INNER-SRC".utf8))
        #expect(localData("merge-move/dst/folder/moved.txt") == nil)
        #expect(localData("merge-move/dst/folder/onlySrc.txt") == nil)
        #expect(localData("merge-move/dst/folder/sub/extra.txt") == nil)
        #expect(localData("merge-move/dst/folder/shared.txt") == Data("DST-SHARED".utf8))
        #expect(localData("merge-move/dst/folder/sub/inner.txt") == Data("INNER-DST".utf8))
        #expect(localData("merge-move/dst/folder/onlyDst.txt") == Data("ONLY-DST".utf8))
    }

    @Test("Item 12: merge that empties the source removes the folder and records child pairs")
    func mergeMoveThatEmptiesSourceRecordsChildPairs() async throws {
        let (router, _) = makeRouter()
        let aData = Data("A-DATA".utf8)
        let bData = Data("B-DATA".utf8)
        let dstOnly = Data("DST-ONLY".utf8)
        _ = try writeLocal("merge-all/src/folder/a.txt", data: aData)
        _ = try writeLocal("merge-all/src/folder/b.txt", data: bData)
        _ = try writeLocal("merge-all/dst/folder/onlyDst.txt", data: dstOnly)
        let srcFolder = localURI("merge-all/src/folder")
        let dstDir = localURI("merge-all/dst")

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router) { prompt in
            if prompt.isFolderConflict { return ConflictDecision(resolution: .mergeFolder) }
            return ConflictDecision(resolution: .replace)
        }
        defer { pb.releaseGlobally() }

        cutboard.cut([srcFolder])
        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [srcFolder], destinationDirectory: dstDir))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        // Every child moved out, so the source folder itself was removed with rmdir semantics.
        #expect(!FileManager.default.fileExists(atPath: localURL("merge-all/src/folder").path))
        #expect(localData("merge-all/dst/folder/a.txt") == aData)
        #expect(localData("merge-all/dst/folder/b.txt") == bData)
        #expect(localData("merge-all/dst/folder/onlyDst.txt") == dstOnly)

        // Merge undo records are child pairs, never a (sourceFolder -> existing destFolder) pair.
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(Set(pairs) == [
                RenamePair(
                    from: localURI("merge-all/src/folder/a.txt"),
                    to: localURI("merge-all/dst/folder/a.txt")
                ),
                RenamePair(
                    from: localURI("merge-all/src/folder/b.txt"),
                    to: localURI("merge-all/dst/folder/b.txt")
                )
            ])
            #expect(pairs.count == 2)
        } else {
            Issue.record("Expected a move transaction with child pairs")
        }
        #expect(!cutboard.isCut(srcFolder))

        _ = try await undo.undo()
        #expect(localData("merge-all/src/folder/a.txt") == aData)
        #expect(localData("merge-all/src/folder/b.txt") == bData)
        #expect(localData("merge-all/dst/folder/a.txt") == nil)
        #expect(localData("merge-all/dst/folder/b.txt") == nil)
        #expect(localData("merge-all/dst/folder/onlyDst.txt") == dstOnly)
    }

    @Test("Item 12: multi-source move with a skipped item records and consumes only the moved items")
    func multiSourceMoveSkippedItemRecordsOnlyMoved() async throws {
        let (router, _) = makeRouter()
        let aData = Data("A".utf8)
        let bData = Data("B-NEW".utf8)
        let bOldData = Data("B-OLD".utf8)
        let cData = Data("C".utf8)
        let a = try writeLocal("multi-skip/src/a.txt", data: aData)
        let b = try writeLocal("multi-skip/src/b.txt", data: bData)
        let c = try writeLocal("multi-skip/src/c.txt", data: cData)
        _ = try writeLocal("multi-skip/dst/b.txt", data: bOldData)
        let dstDir = localURI("multi-skip/dst")

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router) { prompt in
            if prompt.fileName == "b.txt" { return ConflictDecision(resolution: .skip) }
            return ConflictDecision(resolution: .replace)
        }
        defer { pb.releaseGlobally() }

        cutboard.cut([a, b, c])
        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [a, b, c], destinationDirectory: dstDir))
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .completed)
        #expect(localData("multi-skip/src/a.txt") == nil)
        #expect(localData("multi-skip/src/b.txt") == bData)
        #expect(localData("multi-skip/src/c.txt") == nil)
        #expect(localData("multi-skip/dst/a.txt") == aData)
        #expect(localData("multi-skip/dst/b.txt") == bOldData)
        #expect(localData("multi-skip/dst/c.txt") == cData)

        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(Set(pairs) == [
                RenamePair(from: a, to: localURI("multi-skip/dst/a.txt")),
                RenamePair(from: c, to: localURI("multi-skip/dst/c.txt"))
            ])
        } else {
            Issue.record("Expected a move transaction with the two moved items")
        }
        #expect(!cutboard.isCut(a))
        #expect(cutboard.isCut(b))
        #expect(!cutboard.isCut(c))

        _ = try await undo.undo()
        #expect(localData("multi-skip/src/a.txt") == aData)
        #expect(localData("multi-skip/src/b.txt") == bData)
        #expect(localData("multi-skip/src/c.txt") == cData)
        #expect(localData("multi-skip/dst/a.txt") == nil)
        #expect(localData("multi-skip/dst/c.txt") == nil)
        #expect(localData("multi-skip/dst/b.txt") == bOldData)
        #expect(cutboard.isCut(b))
    }

    @Test("Item 12: multi-source move partial failure records and consumes the moved items")
    func multiSourceMovePartialFailureRecordsMovedAndConsumesCut() async throws {
        let (router, remote) = makeRouter()
        let aData = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 51)
        let bData = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 53)
        let cData = AuditTestSupport.deterministicData(count: 12 * 1024, seed: 55)
        let a = try writeLocal("multi-fail/src/a.bin", data: aData)
        let b = try writeLocal("multi-fail/src/b.bin", data: bData)
        let c = try writeLocal("multi-fail/src/c.bin", data: cData)
        remote.seedDirectory(host: "dst", path: "/docs")
        // The failed third item now streams into `c.bin.folio-transfer-tmp-<token>` (R2-02).
        remote.setWriteConfigProvider { _, path in
            guard path.contains("c.bin.folio-transfer-tmp-") else { return nil }
            return AuditWriteStream.Config(writeFailureAtChunk: 1, error: .remoteError("injected c write failure"))
        }

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        cutboard.cut([a, b, c])
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [a, b, c],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let job = await waitForJob(engine, jobID)

        #expect(failureMessage(job?.status) != nil)
        // First two items moved; third stayed at the source.
        #expect(localData("multi-fail/src/a.bin") == nil)
        #expect(localData("multi-fail/src/b.bin") == nil)
        #expect(localData("multi-fail/src/c.bin") == cData)
        #expect(remote.fileData(host: "dst", path: "/docs/a.bin") == aData)
        #expect(remote.fileData(host: "dst", path: "/docs/b.bin") == bData)
        #expect(!remote.hasNode(host: "dst", path: "/docs/c.bin"))

        // Undo records + cutboard consumption cover only the two items that actually moved.
        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(Set(pairs) == [
                RenamePair(from: a, to: mockURI("dst", "/docs/a.bin")),
                RenamePair(from: b, to: mockURI("dst", "/docs/b.bin"))
            ])
        } else {
            Issue.record("Expected a move transaction with the two moved items")
        }
        #expect(!cutboard.isCut(a))
        #expect(!cutboard.isCut(b))
        #expect(cutboard.isCut(c))

        // Undo restores the first two items; the failed third is untouched.
        _ = try await undo.undo()
        #expect(localData("multi-fail/src/a.bin") == aData)
        #expect(localData("multi-fail/src/b.bin") == bData)
        #expect(localData("multi-fail/src/c.bin") == cData)
        #expect(!remote.hasNode(host: "dst", path: "/docs/a.bin"))
        #expect(!remote.hasNode(host: "dst", path: "/docs/b.bin"))
        #expect(cutboard.isCut(c))
    }

    @Test("Item 12: cancelling after the first item records and consumes the moved item")
    func cancelAfterFirstItemRecordsMovedAndConsumesCut() async throws {
        let (router, remote) = makeRouter()
        let aData = AuditTestSupport.deterministicData(count: 4 * 1024, seed: 61)
        let bData = AuditTestSupport.deterministicData(count: 64 * 1024, seed: 63)
        let a = try writeLocal("multi-cancel/src/a.bin", data: aData)
        let b = try writeLocal("multi-cancel/src/b.bin", data: bData)
        remote.seedDirectory(host: "dst", path: "/docs")
        // The slow second item streams into `b.bin.folio-transfer-tmp-<token>` (R2-02).
        remote.setWriteConfigProvider { _, path in
            guard path.contains("b.bin.folio-transfer-tmp-") else { return nil }
            return AuditWriteStream.Config(delayNanoseconds: 25_000_000)
        }

        let (engine, _, undo, cutboard, pb) = makeHarness(router: router)
        defer { pb.releaseGlobally() }

        cutboard.cut([a, b])
        let jobID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [a, b],
            destinationDirectory: mockURI("dst", "/docs")
        ))
        let bWriteStarted = await waitUntil(timeout: 10.0) {
            remote.writeStreams(forPathContaining: "dst|/docs/b.bin").contains { $0.writeCalls >= 1 }
        }
        #expect(bWriteStarted)
        await engine.actor.cancel(jobID: jobID)
        let job = await waitForJob(engine, jobID)

        #expect(job?.status == .cancelled)
        // First item fully moved + recorded; second stayed at source and was not committed.
        #expect(localData("multi-cancel/src/a.bin") == nil)
        #expect(localData("multi-cancel/src/b.bin") == bData)
        #expect(remote.fileData(host: "dst", path: "/docs/a.bin") == aData)
        #expect(!remote.hasNode(host: "dst", path: "/docs/b.bin"))
        let bWriters = remote.writeStreams(forPathContaining: "dst|/docs/b.bin")
        #expect(bWriters.count == 1)
        #expect(bWriters.first?.closeCalls == 0)
        #expect((bWriters.first?.abortCalls ?? 0) >= 1)
        #expect(bWriters.first?.committed == false)

        #expect(undo.undoStack.count == 1)
        if case .move(let pairs)? = undo.undoStack.last?.operation {
            #expect(pairs == [RenamePair(from: a, to: mockURI("dst", "/docs/a.bin"))])
        } else {
            Issue.record("Expected a move transaction with the first item")
        }
        #expect(!cutboard.isCut(a))
        #expect(cutboard.isCut(b))

        _ = try await undo.undo()
        #expect(localData("multi-cancel/src/a.bin") == aData)
        #expect(localData("multi-cancel/src/b.bin") == bData)
        #expect(!remote.hasNode(host: "dst", path: "/docs/a.bin"))
        #expect(cutboard.isCut(b))
    }
}

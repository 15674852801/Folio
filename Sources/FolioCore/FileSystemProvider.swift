import Foundation

// MARK: - Provider Capabilities

public struct ProviderCapabilities: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let read = ProviderCapabilities(rawValue: 1 << 0)
    public static let write = ProviderCapabilities(rawValue: 1 << 1)
    public static let rename = ProviderCapabilities(rawValue: 1 << 2)
    public static let move = ProviderCapabilities(rawValue: 1 << 3)
    public static let trash = ProviderCapabilities(rawValue: 1 << 4)
    public static let deletePermanently = ProviderCapabilities(rawValue: 1 << 5)
    public static let watch = ProviderCapabilities(rawValue: 1 << 6)
    public static let randomAccess = ProviderCapabilities(rawValue: 1 << 7)
    public static let tags = ProviderCapabilities(rawValue: 1 << 8)
    public static let permissions = ProviderCapabilities(rawValue: 1 << 9)
    public static let createDirectory = ProviderCapabilities(rawValue: 1 << 10)
    public static let checksum = ProviderCapabilities(rawValue: 1 << 11)
    /// The provider can faithfully recreate symbolic links (as links, not followed content).
    public static let symlinks = ProviderCapabilities(rawValue: 1 << 12)

    public static let localFull: ProviderCapabilities = [
        .read, .write, .rename, .move, .trash, .deletePermanently,
        .watch, .randomAccess, .tags, .permissions, .createDirectory, .checksum, .symlinks
    ]

    public static let readOnlyArchive: ProviderCapabilities = [.read]

    public static let remoteFull: ProviderCapabilities = [
        .read, .write, .rename, .move, .deletePermanently, .createDirectory
    ]
}

// MARK: - Listing & Sorting Options

public enum SortField: String, Codable, Sendable, CaseIterable, Identifiable {
    case name
    case modifiedDate
    case createdDate
    case size
    case kind

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .name: return "名称"
        case .modifiedDate: return "修改日期"
        case .createdDate: return "创建日期"
        case .size: return "大小"
        case .kind: return "类型"
        }
    }
}

public struct ListOptions: Sendable, Hashable, Codable {
    public var includeHidden: Bool
    public var foldersFirst: Bool
    public var sortBy: SortField
    public var ascending: Bool
    public var batchSize: Int
    public var filterQuery: String?

    public init(
        includeHidden: Bool = false,
        foldersFirst: Bool = true,
        sortBy: SortField = .name,
        ascending: Bool = true,
        batchSize: Int = 250,
        filterQuery: String? = nil
    ) {
        self.includeHidden = includeHidden
        self.foldersFirst = foldersFirst
        self.sortBy = sortBy
        self.ascending = ascending
        self.batchSize = max(1, batchSize)
        self.filterQuery = filterQuery
    }

    public static let `default` = ListOptions()

    /// Applies hidden filter, optional query filter, Folders-First grouping, and Finder-style natural sorting.
    public func apply(to items: [FileItem]) -> [FileItem] {
        var filtered = items
        if !includeHidden {
            filtered = filtered.filter { !$0.isHidden }
        }
        if let q = filterQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            let lowerQ = q.lowercased()
            filtered = filtered.filter { $0.name.lowercased().contains(lowerQ) }
        }
        return sort(filtered)
    }

    public func sort(_ items: [FileItem]) -> [FileItem] {
        items.sorted { lhs, rhs in
            if foldersFirst && lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            let cmp: ComparisonResult
            switch sortBy {
            case .name:
                cmp = lhs.name.localizedStandardCompare(rhs.name)
            case .modifiedDate:
                let d1 = lhs.modifiedAt ?? .distantPast
                let d2 = rhs.modifiedAt ?? .distantPast
                cmp = d1 == d2 ? lhs.name.localizedStandardCompare(rhs.name) : (d1 < d2 ? .orderedAscending : .orderedDescending)
            case .createdDate:
                let d1 = lhs.createdAt ?? .distantPast
                let d2 = rhs.createdAt ?? .distantPast
                cmp = d1 == d2 ? lhs.name.localizedStandardCompare(rhs.name) : (d1 < d2 ? .orderedAscending : .orderedDescending)
            case .size:
                let s1 = lhs.size ?? -1
                let s2 = rhs.size ?? -1
                cmp = s1 == s2 ? lhs.name.localizedStandardCompare(rhs.name) : (s1 < s2 ? .orderedAscending : .orderedDescending)
            case .kind:
                let kCmp = lhs.typeDescription.localizedStandardCompare(rhs.typeDescription)
                cmp = kCmp == .orderedSame ? lhs.name.localizedStandardCompare(rhs.name) : kCmp
            }
            return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
    }
}

// MARK: - File System Events

public enum FileSystemEvent: Sendable, Hashable {
    case created(FileURI)
    case modified(FileURI)
    case deleted(FileURI)
    case renamed(from: FileURI, to: FileURI)
    case directoryReloadNeeded(FileURI)
}

// MARK: - VFS Error

public enum VFSError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedScheme(String)
    case notFound(FileURI)
    case alreadyExists(FileURI)
    case permissionDenied(FileURI)
    case readOnlyProvider(String)
    case invalidURI(String)
    case cancelled
    case notADirectory(FileURI)
    case notImplemented(String)
    case ioError(String)
    case remoteError(String)
    case archiveError(String)
    case authenticationRequired(String)
    case unsupportedOperation(String)
    /// The current object at the path no longer has the expected strong identity/version; the
    /// caller must not delete/overwrite it (R3-06).
    case identityMismatch(FileURI)

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme(let scheme): return "不支持的文件系统协议：\(scheme)"
        case .notFound(let uri): return "找不到项目：\(uri.displayPath)"
        case .alreadyExists(let uri): return "目标位置已存在同名项目：\(uri.displayPath)"
        case .permissionDenied(let uri): return "没有访问权限：\(uri.displayPath)"
        case .readOnlyProvider(let msg): return "只读文件系统不支持此操作：\(msg)"
        case .invalidURI(let raw): return "无效的路径 URI：\(raw)"
        case .cancelled: return "操作已取消"
        case .notADirectory(let uri): return "不是文件夹：\(uri.displayPath)"
        case .notImplemented(let feature): return "暂未支持：\(feature)"
        case .ioError(let msg): return "文件读写错误：\(msg)"
        case .remoteError(let msg): return "远程连接错误：\(msg)"
        case .archiveError(let msg): return "压缩包读取错误：\(msg)"
        case .authenticationRequired(let msg): return "需要认证凭据：\(msg)"
        case .unsupportedOperation(let msg): return "当前文件系统不支持此操作：\(msg)"
        case .identityMismatch(let uri): return "目标身份或版本已变化，已保留当前对象：\(uri.displayPath)"
        }
    }
}

// MARK: - Streaming I/O Abstractions

public protocol FileReadStream: Sendable {
    /// Expected total byte count if known upfront.
    var totalBytes: Int64? { get }
    /// Reads up to `maxLength` bytes. Returns empty `Data` upon EOF.
    func read(maxLength: Int) async throws -> Data
    func close() async throws
}

public protocol FileWriteStream: Sendable {
    func write(_ data: Data) async throws
    /// Commits the written bytes. Only `close()` may publish a transfer; error paths must call `abort()`.
    func close() async throws
    /// Abandons the transfer, discarding any staged bytes. Implementations MUST NOT trigger an
    /// upload / commit from `abort()`.
    func abort() async
}

public extension FileWriteStream {
    /// Conservative default for third-party / test stream implementations that predate `abort()`:
    /// do nothing instead of forwarding to `close()` so an error path can never accidentally commit
    /// a partial upload. Production streams override this to release handles and staged temp files.
    func abort() async {}
}

/// Thread-safe local file read stream backed by `FileHandle`.
public final class LocalFileReadStream: FileReadStream, @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var isClosed = false
    public let totalBytes: Int64?

    public init(url: URL) throws {
        self.handle = try FileHandle(forReadingFrom: url)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        self.totalBytes = (attrs?[.size] as? NSNumber)?.int64Value
    }

    public func read(maxLength: Int) async throws -> Data {
        try Task.checkCancellation()
        return try lock.withLock {
            guard !isClosed else { return Data() }
            return try handle.read(upToCount: maxLength) ?? Data()
        }
    }

    public func close() async throws {
        try lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            try handle.close()
        }
    }

    deinit {
        if !isClosed {
            try? handle.close()
        }
    }
}

/// Thread-safe local file write stream backed by `FileHandle`.
/// Uses a single POSIX `open(O_WRONLY | O_CREAT | O_TRUNC)` and best-effort `fsync` on close so
/// mounted cloud / WebDAV / macFUSE volumes (e.g. 115Mac, CloudDrive2, rclone) do not fail on
/// redundant `ftruncate(0)` / `fsync` syscalls or emit spurious 0-byte placeholder uploads.
public final class LocalFileWriteStream: FileWriteStream, @unchecked Sendable {
    private let handle: FileHandle
    private let fileURL: URL
    private let lock = NSLock()
    private var isClosed = false
    /// Identity of the exact regular file this stream created/opened (captured via `fstat` right
    /// after `open`). `abort()` may unlink ONLY this inode, never a replacement at the same path
    /// (R4-04).
    private let createdDevice: UInt64?
    private let createdInode: UInt64?
    private let createdBirthSeconds: Int64?
    private let createdIsRegular: Bool

    public convenience init(url: URL) throws {
        try self.init(url: url, exclusive: false)
    }

    /// - Parameter exclusive: when true, uses `O_CREAT | O_EXCL` so an existing target is never
    ///   truncated/overwritten (R2-02). Fails with `VFSError.alreadyExists` if the path exists.
    public init(url: URL, exclusive: Bool) throws {
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let flags = exclusive ? (O_WRONLY | O_CREAT | O_EXCL) : (O_WRONLY | O_CREAT | O_TRUNC)
        let fd = Darwin.open(url.path, flags, 0o644)
        guard fd >= 0 else {
            let err = errno
            if exclusive && err == EEXIST {
                throw VFSError.alreadyExists(FileURI.fileURL(url))
            }
            if err == EACCES || err == EPERM || err == EROFS {
                throw VFSError.permissionDenied(FileURI.fileURL(url))
            }
            let reason = String(cString: strerror(err))
            throw VFSError.ioError("无法写入文件「\(url.lastPathComponent)」：\(reason)")
        }
        // Capture the created inode BEFORE any write/rename race: `abort()` must never delete a
        // different file or a directory that replaced this path.
        var createdStat = stat()
        if Darwin.fstat(fd, &createdStat) == 0 {
            self.createdDevice = UInt64(createdStat.st_dev)
            self.createdInode = UInt64(createdStat.st_ino)
            self.createdBirthSeconds = Int64(createdStat.st_birthtimespec.tv_sec)
            self.createdIsRegular = (createdStat.st_mode & S_IFMT) == S_IFREG
        } else {
            self.createdDevice = nil
            self.createdInode = nil
            self.createdBirthSeconds = nil
            self.createdIsRegular = false
        }
        self.handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.fileURL = url
    }

    public func write(_ data: Data) async throws {
        try Task.checkCancellation()
        guard !data.isEmpty else { return }
        try lock.withLock {
            guard !isClosed else { throw VFSError.ioError("Write stream already closed") }
            try handle.write(contentsOf: data)
        }
    }

    public func close() async throws {
        try lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            // Best-effort fsync: WebDAV / FUSE / virtual cloud mounts often return ENOTSUP/EINVAL
            // on fsync(2) even though close(2) flushes and commits cleanly.
            try? handle.synchronize()
            try handle.close()
        }
    }

    public func abort() async {
        let shouldRemove: Bool = lock.withLock {
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        guard shouldRemove else { return }
        // Never `fsync` here: the bytes are discarded and must not be pushed to cloud/FUSE mounts.
        try? handle.close()
        // R4-04: only unlink the exact regular file this stream created. If the path was replaced
        // by another file or a directory, leave the replacement completely untouched.
        guard createdIsRegular,
              let createdDevice,
              let createdInode,
              let createdBirthSeconds else { return }
        var current = stat()
        guard Darwin.lstat(fileURL.path, &current) == 0 else { return }
        guard (current.st_mode & S_IFMT) == S_IFREG else { return }
        guard UInt64(current.st_dev) == createdDevice,
              UInt64(current.st_ino) == createdInode,
              Int64(current.st_birthtimespec.tv_sec) == createdBirthSeconds else {
            return
        }
        _ = Darwin.unlink(fileURL.path)
    }

    deinit {
        if !isClosed {
            try? handle.close()
        }
    }
}

/// In-memory `FileReadStream` useful for buffered remote/archive reads and testing.
public final class MemoryFileReadStream: FileReadStream, @unchecked Sendable {
    private let data: Data
    private let lock = NSLock()
    private var offset: Int = 0
    public var totalBytes: Int64? { Int64(data.count) }

    public init(data: Data) {
        self.data = data
    }

    public func read(maxLength: Int) async throws -> Data {
        try Task.checkCancellation()
        return lock.withLock {
            guard offset < data.count else { return Data() }
            let end = min(offset + maxLength, data.count)
            let chunk = data.subdata(in: offset..<end)
            offset = end
            return chunk
        }
    }

    public func close() async throws {
        lock.withLock {
            offset = data.count
        }
    }
}

/// Buffers streamed writes to a temporary file and invokes `onCommit(tempURL)` upon `close()`.
public final class TempFileWriteStream: FileWriteStream, @unchecked Sendable {
    private let tempURL: URL
    private let inner: LocalFileWriteStream
    private let onCommit: @Sendable (URL) async throws -> Void
    private let lock = NSLock()
    private enum State {
        case open
        case committed
        case aborted
    }
    private var state: State = .open

    public init(filenameHint: String = UUID().uuidString, onCommit: @escaping @Sendable (URL) async throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FolioUploads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = filenameHint.replacingOccurrences(of: "/", with: "_")
        self.tempURL = dir.appendingPathComponent("\(UUID().uuidString)-\(safeName)")
        self.inner = try LocalFileWriteStream(url: self.tempURL)
        self.onCommit = onCommit
    }

    public func write(_ data: Data) async throws {
        try await inner.write(data)
    }

    public func close() async throws {
        let shouldCommit: Bool = lock.withLock {
            guard state == .open else { return false }
            state = .committed
            return true
        }
        guard shouldCommit else { return }
        try await inner.close()
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await onCommit(tempURL)
    }

    /// Discards the staged upload: closes the local temp handle and removes the temp file.
    /// Deliberately NEVER invokes `onCommit`, so a partial/interrupted transfer can never be uploaded.
    public func abort() async {
        let shouldAbort: Bool = lock.withLock {
            guard state == .open else { return false }
            state = .aborted
            return true
        }
        guard shouldAbort else { return }
        try? await inner.close()
        try? FileManager.default.removeItem(at: tempURL)
    }

    deinit {
        // Defensive: a stream dropped without close/abort must not leave debris behind.
        if state == .open {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }
}

/// Read stream backed by a one-shot temporary local file that is removed as soon as the stream is
/// closed (or deallocated). Used for SFTP downloads and remote streaming downloads so the temp
/// directory never accumulates stale copies.
public final class AutoDeletingLocalFileReadStream: FileReadStream, @unchecked Sendable {
    private let inner: LocalFileReadStream
    private let fileURL: URL
    private let lock = NSLock()
    private var cleanedUp = false

    public var totalBytes: Int64? { inner.totalBytes }

    public init(url: URL) throws {
        self.fileURL = url
        self.inner = try LocalFileReadStream(url: url)
    }

    public func read(maxLength: Int) async throws -> Data {
        try await inner.read(maxLength: maxLength)
    }

    public func close() async throws {
        try? await inner.close()
        cleanup()
    }

    private func cleanup() {
        let shouldRemove: Bool = lock.withLock {
            guard !cleanedUp else { return false }
            cleanedUp = true
            return true
        }
        guard shouldRemove else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    deinit {
        cleanup()
    }
}

// MARK: - Preview Cache (bounded LRU for materialized remote/archive preview files)

/// Bounded, LRU-evicting cache directory for files materialized for Quick Look / preview.
///
/// One-shot transfer temp files live under a different directory and are auto-deleted by
/// `AutoDeletingLocalFileReadStream`; this cache only governs preview copies that must outlive a
/// single read so Quick Look can open them.
public final class PreviewCacheManager: @unchecked Sendable {
    public static let shared = PreviewCacheManager()

    public let rootDirectory: URL
    public let maxFileCount: Int
    public let maxTotalBytes: Int64
    private let lock = NSLock()
    private var lastAccess: [String: Date] = [:]

    public init(
        rootDirectory: URL? = nil,
        maxFileCount: Int = 200,
        maxTotalBytes: Int64 = 512 * 1024 * 1024
    ) {
        self.rootDirectory = rootDirectory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("FolioPreviewCache", isDirectory: true)
        self.maxFileCount = max(1, maxFileCount)
        self.maxTotalBytes = max(1, maxTotalBytes)
    }

    /// Records a freshly materialized preview file and evicts least-recently-used entries.
    public func registerFile(at url: URL, now: Date = Date()) {
        lock.withLock {
            lastAccess[url.standardizedFileURL.path] = now
        }
        evict(keeping: url)
    }

    /// Marks an existing cached file as recently used without writing it.
    public func touch(_ url: URL, now: Date = Date()) {
        lock.withLock {
            lastAccess[url.standardizedFileURL.path] = now
        }
    }

    /// Enumerates cached files under `rootDirectory` and removes the oldest ones until both the
    /// file-count and total-byte budgets are satisfied. `keeping` is never evicted.
    public func evict(keeping: URL? = nil, now: Date = Date()) {
        let fm = FileManager.default
        let keepPath = keeping?.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let enumerator = fm.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )
        var candidates: [(url: URL, size: Int64, date: Date)] = []
        while let url = enumerator?.nextObject() as? URL {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            let accessDate = lock.withLock { lastAccess[path] }
                ?? values.contentModificationDate
                ?? .distantPast
            candidates.append((url: url, size: Int64(values.fileSize ?? 0), date: accessDate))
        }

        var totalBytes = candidates.reduce(Int64(0)) { $0 + $1.size }
        var count = candidates.count
        let ordered = candidates.sorted { $0.date < $1.date }
        var removedPaths: [String] = []
        for entry in ordered {
            if count <= maxFileCount && totalBytes <= maxTotalBytes { break }
            if entry.url.standardizedFileURL.path == keepPath { continue }
            if (try? fm.removeItem(at: entry.url)) != nil {
                count -= 1
                totalBytes -= entry.size
                removedPaths.append(entry.url.standardizedFileURL.path)
            }
        }
        if !removedPaths.isEmpty {
            lock.withLock {
                for path in removedPaths { lastAccess.removeValue(forKey: path) }
            }
        }
    }

    /// Removes every cached file (used on remote disconnect / tests).
    public func removeAll() {
        try? FileManager.default.removeItem(at: rootDirectory)
        lock.withLock { lastAccess.removeAll() }
    }
}

// MARK: - FileSystemProvider Protocol

public protocol FileSystemProvider: Sendable {
    var scheme: FileScheme { get }
    var capabilities: ProviderCapabilities { get }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error>
    func metadata(for uri: FileURI) async throws -> FileItem
    /// Three-state existence probe: returns the item when present, `nil` only when the provider
    /// positively confirms `VFSError.notFound`. Timeouts, auth failures, malformed remote
    /// responses and every other error are rethrown so write paths never mistake a failed query
    /// for "destination does not exist" and overwrite an existing item.
    func probeItem(at uri: FileURI) async throws -> FileItem?
    func exists(at uri: FileURI) async -> Bool
    func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent>

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream
    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream
    /// Opens a write stream. When `exclusive` is true, the provider must not overwrite an existing
    /// target: it throws `VFSError.alreadyExists(uri)` instead (local uses `O_EXCL`, remote checks
    /// before publishing/committing).
    func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream

    func createDirectory(at uri: FileURI) async throws
    /// Creates a new directory only if the target does not exist (fails with
    /// `VFSError.alreadyExists` when it already does, never reusing a competing directory).
    func createDirectoryExclusive(at uri: FileURI) async throws
    func createFile(at uri: FileURI, contents: Data) async throws
    /// Creates a new file only when no object exists at `uri`: never truncates/overwrites a
    /// concurrently created file (local `O_CREAT | O_EXCL`; remote conditional create). (R3-05)
    func createFileExclusive(at uri: FileURI, contents: Data) async throws
    func move(from source: FileURI, to destination: FileURI) async throws
    /// Moves/renames `source` to `destination` only when `destination` does not exist; never
    /// overwrites a racing target (local uses `renamex_np(RENAME_EXCL)`).
    func moveExclusive(from source: FileURI, to destination: FileURI) async throws
    /// Moves `source` to `destination` only when `destination` does not exist AND `source` still
    /// has the exact strong `expectedSourceIdentity` version. Used by S3 compensation to restore a
    /// deleted source from a destination copy without ever moving a version another client updated
    /// (R6-01). Providers without native conditional copy/delete fall back to a metadata identity
    /// check followed by `moveExclusive`.
    func moveExclusiveIfSourceMatches(
        from source: FileURI,
        to destination: FileURI,
        expectedSourceIdentity: String
    ) async throws
    /// Recreates a symbolic link at `uri` pointing at `target` (as a link, never following it).
    /// Providers without `.symlinks` capability throw `VFSError.unsupportedOperation`.
    func createSymbolicLink(at uri: FileURI, target: String) async throws
    func copy(from source: FileURI, to destination: FileURI) async throws
    func trash(itemAt uri: FileURI) async throws
    func deletePermanently(itemAt uri: FileURI) async throws
    /// Deletes a single regular file or symbolic link. MUST refuse directories (never recursive):
    /// local providers use POSIX `unlink(2)` (R3-01).
    func removeNonDirectoryItem(at uri: FileURI) async throws
    /// Deletes `uri` only when the current object still has the expected strong identity/version.
    /// Providers with conditional deletes (WebDAV/S3 `If-Match`) use them; others re-probe first.
    func deletePermanentlyIfMatches(at uri: FileURI, expectedIdentity: String) async throws
    /// Deletes `uri` only when it is confirmed to be an empty directory (`rmdir` semantics).
    /// Implementations must refuse non-empty directories without removing their children.
    func removeEmptyDirectory(at uri: FileURI) async throws

    /// Returns a readable local URL (direct for `file://`, cached temp copy for archive/remote).
    func materializeToLocalTemp(uri: FileURI) async throws -> URL
}

public extension FileSystemProvider {
    func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream {
        if exclusive, try await probeItem(at: uri) != nil {
            throw VFSError.alreadyExists(uri)
        }
        return try await openWriteStream(at: uri, expectedSize: expectedSize)
    }

    func createDirectoryExclusive(at uri: FileURI) async throws {
        if try await probeItem(at: uri) != nil {
            throw VFSError.alreadyExists(uri)
        }
        try await createDirectory(at: uri)
    }

    func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        if try await probeItem(at: destination) != nil {
            throw VFSError.alreadyExists(destination)
        }
        try await move(from: source, to: destination)
    }

    /// Default R6-01 fallback: require a non-empty expected strong identity, verify the source is
    /// still that exact strong version, then perform an exclusive move. S3 overrides this with
    /// native conditional CopyObject (`x-amz-copy-source-if-match`) + conditional DELETE.
    func moveExclusiveIfSourceMatches(
        from source: FileURI,
        to destination: FileURI,
        expectedSourceIdentity: String
    ) async throws {
        guard !expectedSourceIdentity.isEmpty else {
            throw VFSError.unsupportedOperation(
                "带源版本约束的移动缺少强源身份令牌，已拒绝执行：\(source.displayPath)"
            )
        }
        let current = try await metadata(for: source)
        guard current.effectiveIdentityStrength == .strong,
              current.fileIdentity == expectedSourceIdentity else {
            throw VFSError.identityMismatch(source)
        }
        try await moveExclusive(from: source, to: destination)
    }

    func createSymbolicLink(at uri: FileURI, target: String) async throws {
        // Default supports local file URLs (including wrappers around LocalFileProvider); remote
        // providers must override and advertise `.symlinks`.
        if let url = uri.localFileURL {
            var st = stat()
            if Darwin.lstat(url.path, &st) == 0 {
                throw VFSError.alreadyExists(uri)
            }
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
            return
        }
        throw VFSError.unsupportedOperation("目标文件系统不支持重建符号链接：\(uri.displayPath)")
    }

    func probeItem(at uri: FileURI) async throws -> FileItem? {
        do {
            return try await metadata(for: uri)
        } catch let error as VFSError {
            if case .notFound = error { return nil }
            throw error
        }
    }

    func exists(at uri: FileURI) async -> Bool {
        (try? await probeItem(at: uri)) != nil
    }

    func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent> {
        AsyncStream { continuation in
            continuation.finish()
        }
    }

    func createFile(at uri: FileURI, contents: Data = Data()) async throws {
        let stream = try await openWriteStream(at: uri, expectedSize: Int64(contents.count))
        if !contents.isEmpty {
            try await stream.write(contents)
        }
        try await stream.close()
    }

    func createFileExclusive(at uri: FileURI, contents: Data) async throws {
        do {
            let stream = try await openWriteStream(at: uri, expectedSize: Int64(contents.count), exclusive: true)
            do {
                if !contents.isEmpty {
                    try await stream.write(contents)
                }
                try await stream.close()
            } catch {
                await stream.abort()
                throw error
            }
        } catch let error as VFSError {
            // Compatibility fallback for legacy/mock providers that only implement `createFile`:
            // still re-probe right before creating so an existing target is never truncated.
            // Real providers whose protocol has no atomic exclusive create (RemoteFileProvider's
            // SFTP path, R3-03) MUST surface `unsupportedOperation` instead of silently falling
            // back to an overwrite-capable upload.
            if case .unsupportedOperation = error {
                if self is RemoteFileProvider {
                    throw error
                }
                if try await probeItem(at: uri) != nil {
                    throw VFSError.alreadyExists(uri)
                }
                try await createFile(at: uri, contents: contents)
                return
            }
            if case .notImplemented = error {
                if try await probeItem(at: uri) != nil {
                    throw VFSError.alreadyExists(uri)
                }
                try await createFile(at: uri, contents: contents)
                return
            }
            throw error
        }
    }

    func removeNonDirectoryItem(at uri: FileURI) async throws {
        guard let current = try await probeItem(at: uri) else {
            throw VFSError.notFound(uri)
        }
        if current.isPhysicalDirectory {
            throw VFSError.ioError("拒绝以非递归方式删除目录：\(uri.displayPath)")
        }
        try await deletePermanently(itemAt: uri)
    }

    func deletePermanentlyIfMatches(at uri: FileURI, expectedIdentity: String) async throws {
        guard let current = try await probeItem(at: uri) else {
            // Already gone: nothing to delete and nothing to protect.
            return
        }
        guard current.effectiveIdentityStrength == .strong, current.fileIdentity == expectedIdentity else {
            throw VFSError.identityMismatch(uri)
        }
        try await deletePermanently(itemAt: uri)
    }

    func copy(from source: FileURI, to destination: FileURI) async throws {
        let reader = try await openReadStream(at: source)
        let writer = try await openWriteStream(at: destination, expectedSize: reader.totalBytes)
        let expectedSize = reader.totalBytes
        var written: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                try await writer.write(chunk)
                written += Int64(chunk.count)
            }
            if let expectedSize, written != expectedSize {
                try? await reader.close()
                await writer.abort()
                throw VFSError.ioError("复制数据不完整：预期 \(expectedSize) 字节，实际 \(written) 字节")
            }
            try await writer.close()
            try await reader.close()
        } catch {
            try? await reader.close()
            await writer.abort()
            throw error
        }
    }

    /// Conservative fallback for providers that do not implement a native `rmdir`: enumerate the
    /// directory first and refuse to delete if even one child exists, then delete the (now
    /// confirmed empty) directory. Native providers override this to use true `rmdir` semantics.
    func removeEmptyDirectory(at uri: FileURI) async throws {
        var childCount = 0
        for try await batch in listDirectory(at: uri, options: ListOptions(includeHidden: true)) {
            childCount += batch.count
            if childCount > 0 {
                throw VFSError.ioError("目录「\(uri.displayPath)」非空，拒绝删除")
            }
        }
        try await deletePermanently(itemAt: uri)
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        if let local = uri.localFileURL {
            return local
        }
        let baseCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioPreviewCache", isDirectory: true)
        let cacheDir: URL
        if uri.isRemote, let host = uri.host, !host.isEmpty {
            let safeHost = host.replacingOccurrences(of: "/", with: "_")
            cacheDir = baseCacheDir.appendingPathComponent(safeHost, isDirectory: true)
        } else {
            cacheDir = baseCacheDir
        }
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let hash = String(abs(uri.rawValue.hashValue))
        let safeName = uri.lastPathComponent.isEmpty ? "item" : uri.lastPathComponent
        let dest = cacheDir.appendingPathComponent("\(hash)-\(safeName)")
        let reader = try await openReadStream(at: uri)
        let writer = try LocalFileWriteStream(url: dest)
        let expectedSize = reader.totalBytes
        var written: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                try await writer.write(chunk)
                written += Int64(chunk.count)
            }
            if let expectedSize, written != expectedSize {
                try? await reader.close()
                await writer.abort()
                throw VFSError.ioError("预览文件不完整：预期 \(expectedSize) 字节，实际 \(written) 字节")
            }
            try await writer.close()
            try await reader.close()
            PreviewCacheManager.shared.registerFile(at: dest)
            return dest
        } catch {
            try? await reader.close()
            await writer.abort()
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }
}

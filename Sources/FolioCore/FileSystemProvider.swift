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

    public static let localFull: ProviderCapabilities = [
        .read, .write, .rename, .move, .trash, .deletePermanently,
        .watch, .randomAccess, .tags, .permissions, .createDirectory, .checksum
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
    func close() async throws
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
    private let lock = NSLock()
    private var isClosed = false

    public init(url: URL) throws {
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            let err = errno
            if err == EACCES || err == EPERM || err == EROFS {
                throw VFSError.permissionDenied(FileURI.fileURL(url))
            }
            let reason = String(cString: strerror(err))
            throw VFSError.ioError("无法写入文件「\(url.lastPathComponent)」：\(reason)")
        }
        self.handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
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
    private var committed = false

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
            if committed { return false }
            committed = true
            return true
        }
        guard shouldCommit else { return }
        try await inner.close()
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await onCommit(tempURL)
    }
}

// MARK: - FileSystemProvider Protocol

public protocol FileSystemProvider: Sendable {
    var scheme: FileScheme { get }
    var capabilities: ProviderCapabilities { get }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error>
    func metadata(for uri: FileURI) async throws -> FileItem
    func exists(at uri: FileURI) async -> Bool
    func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent>

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream
    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream

    func createDirectory(at uri: FileURI) async throws
    func createFile(at uri: FileURI, contents: Data) async throws
    func move(from source: FileURI, to destination: FileURI) async throws
    func copy(from source: FileURI, to destination: FileURI) async throws
    func trash(itemAt uri: FileURI) async throws
    func deletePermanently(itemAt uri: FileURI) async throws

    /// Returns a readable local URL (direct for `file://`, cached temp copy for archive/remote).
    func materializeToLocalTemp(uri: FileURI) async throws -> URL
}

public extension FileSystemProvider {
    func exists(at uri: FileURI) async -> Bool {
        (try? await metadata(for: uri)) != nil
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

    func copy(from source: FileURI, to destination: FileURI) async throws {
        let reader = try await openReadStream(at: source)
        let writer = try await openWriteStream(at: destination, expectedSize: reader.totalBytes)
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                try await writer.write(chunk)
            }
            try await writer.close()
            try await reader.close()
        } catch {
            try? await reader.close()
            throw error
        }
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
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                try await writer.write(chunk)
            }
            try await writer.close()
            try await reader.close()
            return dest
        } catch {
            try? await reader.close()
            try? FileManager.default.removeItem(at: dest)
            throw error
        }
    }
}

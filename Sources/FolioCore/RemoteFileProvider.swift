import Foundation
import AppKit
import CryptoKit

// MARK: - Remote File System Provider (SFTP / WebDAV / S3-OSS / SMB)

public final class RemoteFileProvider: FileSystemProvider, @unchecked Sendable {
    /// Test seam for SFTP command execution: receives the resolved bookmark and the batch script
    /// lines that would be written to `/usr/bin/sftp -b -`, returning stdout on success or
    /// throwing to simulate a failed command. Production leaves this `nil` and spawns
    /// `/usr/bin/sftp`, so tests can exercise SFTP failure/success handling without a server.
    public typealias SFTPBatchExecutor = @Sendable (_ bookmark: RemoteBookmark, _ commands: [String]) async throws -> String

    public let scheme: FileScheme
    public let capabilities: ProviderCapabilities = .remoteFull
    private let bookmarkStore: RemoteBookmarkStore
    private let sessionConfiguration: URLSessionConfiguration?
    private let secretResolver: (@Sendable (RemoteBookmark) -> String?)?
    private let signingDateProvider: @Sendable () -> Date
    private let sftpBatchExecutor: SFTPBatchExecutor?
    /// Directory holding SMB mount points. Production uses `/Volumes`; tests inject a temporary
    /// directory so SMB runtime mapping/metadata/cleanup can be exercised without touching real
    /// system mounts or triggering an automatic `smb://` mount attempt.
    private let smbVolumesDirectory: URL
    private let sessionLock = NSLock()
    private var sessionsByBookmarkID: [UUID: URLSession] = [:]

    /// `sessionConfiguration` / `secretResolver` / `signingDateProvider` are test seams: the default
    /// production provider uses an ephemeral `URLSession` per bookmark, reads secrets from the
    /// keychain-backed `RemoteBookmarkStore`, and signs S3 requests with the current time.
    /// `sftpBatchExecutor` is a test seam for SFTP: when set it replaces `/usr/bin/sftp` execution
    /// for every SFTP operation (list, download, upload, mkdir, move, delete).
    public init(
        scheme: FileScheme,
        bookmarkStore: RemoteBookmarkStore = .shared,
        sessionConfiguration: URLSessionConfiguration? = nil,
        secretResolver: (@Sendable (RemoteBookmark) -> String?)? = nil,
        signingDateProvider: @escaping @Sendable () -> Date = { Date() },
        sftpBatchExecutor: SFTPBatchExecutor? = nil,
        smbVolumesDirectory: URL = URL(fileURLWithPath: "/Volumes")
    ) {
        self.scheme = scheme
        self.bookmarkStore = bookmarkStore
        self.sessionConfiguration = sessionConfiguration
        self.secretResolver = secretResolver
        self.signingDateProvider = signingDateProvider
        self.sftpBatchExecutor = sftpBatchExecutor
        self.smbVolumesDirectory = smbVolumesDirectory
    }

    /// Resolves a bookmark secret through the injected test resolver when present, otherwise the
    /// keychain-backed bookmark store.
    private func secret(for bookmark: RemoteBookmark) -> String? {
        if let secretResolver {
            return secretResolver(bookmark)
        }
        return bookmarkStore.secret(for: bookmark)
    }

    private func urlSession(for bookmark: RemoteBookmark) -> URLSession {
        sessionLock.withLock {
            if let existing = sessionsByBookmarkID[bookmark.id] {
                return existing
            }
            let config: URLSessionConfiguration
            if let supplied = sessionConfiguration {
                config = (supplied.copy() as? URLSessionConfiguration) ?? supplied
            } else {
                config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 30
                config.timeoutIntervalForResource = 300
                config.httpMaximumConnectionsPerHost = 4
            }
            let created = URLSession(configuration: config)
            sessionsByBookmarkID[bookmark.id] = created
            return created
        }
    }

    // MARK: - Network Helpers

    /// Maps transport failures to `VFSError.remoteError` while keeping task cancellation a
    /// `CancellationError` so paginated loops and transfers can terminate promptly.
    private func mapNetworkError(_ error: Error) -> Error {
        if error is CancellationError { return CancellationError() }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return CancellationError() }
            return VFSError.remoteError("网络请求失败：\(urlError.localizedDescription)")
        }
        return error
    }

    private func performData(for request: URLRequest, bookmark: RemoteBookmark) async throws -> (Data, URLResponse) {
        do {
            return try await urlSession(for: bookmark).data(for: request)
        } catch {
            throw mapNetworkError(error)
        }
    }

    private func performDownload(for request: URLRequest, bookmark: RemoteBookmark) async throws -> (URL, URLResponse) {
        do {
            return try await urlSession(for: bookmark).download(for: request)
        } catch {
            throw mapNetworkError(error)
        }
    }

    private func performUpload(for request: URLRequest, fromFile fileURL: URL, bookmark: RemoteBookmark) async throws -> (Data, URLResponse) {
        do {
            return try await urlSession(for: bookmark).upload(for: request, fromFile: fileURL)
        } catch {
            throw mapNetworkError(error)
        }
    }

    /// Per-bookmark directory holding streamed one-shot downloads (WebDAV / S3). Every file placed
    /// here is owned by an `AutoDeletingLocalFileReadStream` and removed on close/deinit.
    private static let remoteTempDirectoryName = "FolioRemoteTemp"

    private func remoteTempDirectory(for bookmark: RemoteBookmark) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.remoteTempDirectoryName, isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Streams an HTTP response body to a provider-managed temp file and validates the status
    /// before exposing the file. When the response declares a `Content-Length` and is not
    /// content-encoded (so the on-the-wire and on-disk sizes must agree), the materialized file
    /// size is verified too (R2-04); a mismatch removes the temp file and throws. On any failure
    /// the downloaded temp file is removed.
    private func downloadToTemp(
        bookmark: RemoteBookmark,
        request: URLRequest,
        uri: FileURI,
        allowed: Set<Int>
    ) async throws -> URL {
        let (downloadedURL, response) = try await performDownload(for: request, bookmark: bookmark)
        do {
            try validateHTTP(response, allowed: allowed, uri: uri)
        } catch {
            try? FileManager.default.removeItem(at: downloadedURL)
            throw error
        }
        let directory: URL
        do {
            directory = try remoteTempDirectory(for: bookmark)
        } catch {
            try? FileManager.default.removeItem(at: downloadedURL)
            throw error
        }
        let destination = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        do {
            try FileManager.default.moveItem(at: downloadedURL, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: downloadedURL)
            throw error
        }
        if let expectedLength = Self.expectedContentLength(from: response),
           !Self.hasContentEncoding(response) {
            let actualLength: Int64
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
                actualLength = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw VFSError.ioError("下载内容长度校验失败：无法读取已下载文件大小（预期 \(expectedLength) 字节）")
            }
            guard actualLength == expectedLength else {
                try? FileManager.default.removeItem(at: destination)
                throw VFSError.ioError("下载内容长度与 Content-Length 不一致：预期 \(expectedLength) 字节，实际 \(actualLength) 字节")
            }
        }
        return destination
    }

    /// Expected body length from an HTTP response, preferring the explicit `Content-Length` header
    /// and falling back to `expectedContentLength` when it is known. Returns `nil` when the server
    /// did not advertise a length (e.g. chunked transfer encoding).
    private static func expectedContentLength(from response: URLResponse) -> Int64? {
        if let http = response as? HTTPURLResponse {
            if let raw = http.value(forHTTPHeaderField: "Content-Length")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               let parsed = Int64(raw), parsed >= 0 {
                return parsed
            }
        }
        let expected = response.expectedContentLength
        return expected >= 0 ? expected : nil
    }

    /// True when the response body is transformed (e.g. `gzip`, `br`) so its on-disk size is
    /// expected to differ from the declared `Content-Length`.
    private static func hasContentEncoding(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        guard let raw = http.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty else { return false }
        let normalized = raw.lowercased()
        return normalized != "identity"
    }

    /// Returns true if an active per-bookmark `URLSession` is currently retained in memory.
    public func hasActiveSession(for bookmarkID: UUID) -> Bool {
        sessionLock.withLock { sessionsByBookmarkID[bookmarkID] != nil }
    }

    /// Returns the local `<volumes>/<shareName>` mount URL if an SMB bookmark is currently mounted.
    /// `volumesDirectory` defaults to `/Volumes`; tests may pass a temporary directory.
    public static func mountedSMBVolumeURL(
        for bookmark: RemoteBookmark,
        volumesDirectory: URL = URL(fileURLWithPath: "/Volumes")
    ) -> URL? {
        guard bookmark.protocolType == .smb else { return nil }
        guard let candidateMount = smbMountedURL(
            for: bookmark,
            remotePath: "/",
            volumesDirectory: volumesDirectory
        ) else { return nil }
        return FileManager.default.fileExists(atPath: candidateMount.path) ? candidateMount : nil
    }

    /// Tears down pooled TCP/TLS sessions, cancels in-flight HTTP tasks, unmounts SMB shares,
    /// and purges temporary download/preview caches for `bookmark` to release OS & memory resources.
    public func disconnect(bookmark: RemoteBookmark) async {
        // 1. Invalidate & cancel dedicated URLSession (closes idle keep-alive sockets & drops caches).
        let removedSession: URLSession? = sessionLock.withLock {
            sessionsByBookmarkID.removeValue(forKey: bookmark.id)
        }
        removedSession?.invalidateAndCancel()

        // 2. Unmount macOS NetFS SMB volume if mounted.
        if scheme == .smb, let mountedURL = Self.mountedSMBVolumeURL(
            for: bookmark,
            volumesDirectory: smbVolumesDirectory
        ) {
            try? await VolumeManager.eject(volumeURI: FileURI.fileURL(mountedURL))
        }

        // 3. Purge per-bookmark temporary SFTP & QuickLook preview caches.
        let fm = FileManager.default
        let sftpCache = fm.temporaryDirectory
            .appendingPathComponent("FolioSFTPCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        try? fm.removeItem(at: sftpCache)

        let previewCache = fm.temporaryDirectory
            .appendingPathComponent("FolioPreviewCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        try? fm.removeItem(at: previewCache)

        let remoteTemp = fm.temporaryDirectory
            .appendingPathComponent(Self.remoteTempDirectoryName, isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        try? fm.removeItem(at: remoteTemp)
    }

    // MARK: - FileSystemProvider

    public func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let bookmark = try self.resolveBookmark(for: uri)
                    let items: [FileItem]
                    switch self.scheme {
                    case .sftp:
                        items = try await self.sftpListDirectory(bookmark: bookmark, uri: uri)
                    case .webdav:
                        items = try await self.webdavListDirectory(bookmark: bookmark, uri: uri)
                    case .s3:
                        items = try await self.s3ListDirectory(bookmark: bookmark, uri: uri)
                    case .smb:
                        items = try await self.smbListDirectory(bookmark: bookmark, uri: uri, options: options)
                    default:
                        throw VFSError.unsupportedScheme(self.scheme.rawValue)
                    }
                    let processed = options.apply(to: items)
                    var idx = 0
                    while idx < processed.count {
                        if Task.isCancelled {
                            continuation.finish()
                            return
                        }
                        let end = min(idx + options.batchSize, processed.count)
                        continuation.yield(Array(processed[idx..<end]))
                        idx = end
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func metadata(for uri: FileURI) async throws -> FileItem {
        let bookmark = try resolveBookmark(for: uri)
        if uri.path == "/" {
            return FileItem(
                uri: uri,
                name: bookmark.name,
                kind: .folder,
                typeDescription: bookmark.protocolType.displayName,
                isWritable: true,
                fileIdentityStrength: .unknown
            )
        }
        if scheme == .smb {
            // R2-09: never swallow mount errors and never fabricate an item from a missing path.
            // A missing mount surfaces as `remoteError`; a genuinely absent file maps to
            // `notFound(originalURI)`; permission failures surface as `permissionDenied` so
            // `probeItem` returns `nil` ONLY for confirmed absence.
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            let localURI = FileURI.fileURL(mountedURL)
            do {
                let localItem = try await LocalFileProvider().metadata(for: localURI)
                return remapItem(localItem, to: uri)
            } catch let error as VFSError {
                switch error {
                case .notFound:
                    throw VFSError.notFound(uri)
                case .permissionDenied:
                    throw VFSError.permissionDenied(uri)
                default:
                    throw error
                }
            }
        }
        // Compare against a canonicalized remote URI (S3 keeps its trailing `/` so an object `foo`
        // and a prefix `foo/` can never match each other).
        let targetURI = canonicalURI(uri)
        let parent = targetURI.deletingLastPathComponent
        var all: [FileItem] = []
        do {
            for try await batch in listDirectory(at: parent, options: ListOptions(includeHidden: true)) {
                all.append(contentsOf: batch)
            }
        } catch let error as VFSError {
            // A missing parent means the target cannot exist either; report `notFound` for the
            // requested URI (not its parent) so callers/probeItem see a consistent answer.
            if case .notFound = error {
                throw VFSError.notFound(uri)
            }
            throw error
        }
        if let found = all.first(where: { $0.uri == targetURI }) {
            return found
        }
        throw VFSError.notFound(uri)
    }

    /// Normalizes a remote URI for identity comparisons without discarding S3's trailing `/`.
    private func canonicalURI(_ uri: FileURI) -> FileURI {
        guard uri.isRemote, let host = uri.host, !host.isEmpty else { return uri }
        return FileURI.remote(scheme: uri.scheme, host: host, path: uri.path)
    }

    public func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let bookmark = try resolveBookmark(for: uri)
        switch scheme {
        case .sftp:
            let tempFile = try await sftpDownloadToTemp(bookmark: bookmark, uri: uri)
            return try autoDeletingReadStream(tempFile: tempFile)
        case .webdav:
            let tempFile = try await webdavDownloadToTemp(bookmark: bookmark, uri: uri)
            return try autoDeletingReadStream(tempFile: tempFile)
        case .s3:
            let tempFile = try await s3DownloadToTemp(bookmark: bookmark, uri: uri)
            return try autoDeletingReadStream(tempFile: tempFile)
        case .smb:
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            return try LocalFileReadStream(url: mountedURL)
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    /// Opens a one-shot temp file as an auto-deleting read stream, removing the temp file if the
    /// stream cannot be opened (so a failed open never leaves debris behind).
    private func autoDeletingReadStream(tempFile: URL) throws -> any FileReadStream {
        do {
            return try AutoDeletingLocalFileReadStream(url: tempFile)
        } catch {
            try? FileManager.default.removeItem(at: tempFile)
            throw error
        }
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        try await openWriteStream(at: uri, expectedSize: expectedSize, exclusive: false)
    }

    /// Opens a write stream; when `exclusive` is true the target must not exist. The check is made
    /// before opening and, for staged HTTP uploads, re-checked immediately before publishing so a
    /// racing target is never overwritten (SMB relies on `O_EXCL` in `LocalFileWriteStream`).
    public func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream {
        // R3-03: `sftp put` unconditionally overwrites an existing target; there is no atomic
        // exclusive create over the batch SFTP protocol, so refuse before any request/upload.
        if exclusive, scheme == .sftp {
            throw VFSError.unsupportedOperation("SFTP 无法原子保证独占写入（put 会覆盖已有目标），已拒绝独占写入以避免覆盖已有文件。")
        }
        let bookmark = try resolveBookmark(for: uri)
        if scheme == .smb {
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            do {
                return try LocalFileWriteStream(url: mountedURL, exclusive: exclusive)
            } catch let error as VFSError {
                switch error {
                case .alreadyExists:
                    throw VFSError.alreadyExists(uri)
                case .permissionDenied:
                    throw VFSError.permissionDenied(uri)
                default:
                    throw error
                }
            }
        }
        if exclusive, try await probeItem(at: uri) != nil {
            throw VFSError.alreadyExists(uri)
        }
        return try TempFileWriteStream(filenameHint: uri.lastPathComponent) { [self] tempURL in
            if exclusive, try await self.probeItem(at: uri) != nil {
                throw VFSError.alreadyExists(uri)
            }
            switch self.scheme {
            case .sftp:
                try await self.sftpUpload(bookmark: bookmark, localFile: tempURL, remoteURI: uri)
            case .webdav:
                try await self.webdavUpload(bookmark: bookmark, fileURL: tempURL, remoteURI: uri, exclusive: exclusive)
            case .s3:
                try await self.s3PutObject(bookmark: bookmark, fileURL: tempURL, remoteURI: uri, exclusive: exclusive)
            default:
                throw VFSError.unsupportedScheme(self.scheme.rawValue)
            }
        }
    }

    public func createDirectory(at uri: FileURI) async throws {
        let bookmark = try resolveBookmark(for: uri)
        switch scheme {
        case .sftp:
            try await sftpBatchCommand(bookmark: bookmark, commands: ["mkdir \(quoteSFTP(uri.path))"])
        case .webdav:
            try await webdavSimpleRequest(bookmark: bookmark, uri: uri, method: "MKCOL")
        case .s3:
            try await s3CreateFolder(bookmark: bookmark, uri: uri)
        case .smb:
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            try FileManager.default.createDirectory(at: mountedURL, withIntermediateDirectories: true)
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    /// Truly exclusive directory creation (R4-05): SMB uses atomic `mkdir(2)`; S3 uses a folder
    /// marker PUT with signed `If-None-Match: *` plus a pre-check that rejects an existing prefix
    /// with children; WebDAV issues a direct `MKCOL` and maps 405/409/412 to `alreadyExists`;
    /// SFTP rejects when the target already exists and maps an atomic `mkdir` failure. A racing
    /// same-name directory is reported as `VFSError.alreadyExists(uri)` and never adopted as ours.
    public func createDirectoryExclusive(at uri: FileURI) async throws {
        let bookmark = try resolveBookmark(for: uri)
        switch scheme {
        case .sftp:
            if try await probeItem(at: uri) != nil {
                throw VFSError.alreadyExists(uri)
            }
            do {
                try await sftpBatchCommand(bookmark: bookmark, commands: ["mkdir \(quoteSFTP(uri.path))"])
            } catch {
                let message = error.localizedDescription
                if message.localizedCaseInsensitiveContains("exist")
                    || (message.contains("mkdir") && message.localizedCaseInsensitiveContains("failure")) {
                    throw VFSError.alreadyExists(uri)
                }
                throw error
            }
        case .webdav:
            try await webdavCreateDirectoryExclusive(bookmark: bookmark, uri: uri)
        case .s3:
            try await s3CreateFolderExclusive(bookmark: bookmark, uri: uri)
        case .smb:
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            let parent = mountedURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            if Darwin.mkdir(mountedURL.path, 0o755) != 0 {
                let err = errno
                if err == EEXIST { throw VFSError.alreadyExists(uri) }
                if err == EACCES || err == EPERM || err == EROFS { throw VFSError.permissionDenied(uri) }
                throw VFSError.ioError("无法创建远程文件夹「\(uri.lastPathComponent)」：\(String(cString: strerror(err)))")
            }
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    public func move(from source: FileURI, to destination: FileURI) async throws {
        // R4-06: SFTP cannot atomically commit a destructive move or accept the exclusive write
        // required by undo, so refuse before touching the source; use copy + confirm + delete.
        if scheme == .sftp {
            throw VFSError.unsupportedOperation(SafeMovePolicy.sftpUnsupportedMessage)
        }
        // Only a native move on the very same remote connection is allowed here. Moving between
        // two different servers (or two bookmarks of the same protocol) is handled by
        // `VFSRouter.move` as a length-verified streaming copy followed by a source delete.
        guard source.isRemote, destination.isRemote,
              source.scheme == scheme, destination.scheme == scheme,
              source.isSameRemoteConnection(as: destination) else {
            throw VFSError.unsupportedOperation("不支持在不同远程连接之间直接移动，请先复制到目标位置再删除源文件。")
        }
        let bookmark = try resolveBookmark(for: source)
        switch scheme {
        case .sftp:
            guard source.path != "/" else {
                throw VFSError.unsupportedOperation("不能移动远程根目录。")
            }
            try await sftpBatchCommand(bookmark: bookmark, commands: [
                "rename \(quoteSFTP(source.path)) \(quoteSFTP(destination.path))"
            ])
        case .webdav:
            guard source.path != "/" else {
                throw VFSError.unsupportedOperation("不能移动远程根目录。")
            }
            // `destination.path` is mapped through the source bookmark only, after the
            // same-connection check above proved both URIs address this exact server.
            let destURL = try webdavURL(bookmark: bookmark, path: destination.path)
            try await webdavSimpleRequest(
                bookmark: bookmark,
                uri: source,
                method: "MOVE",
                extraHeaders: ["Destination": destURL.absoluteString, "Overwrite": "T"]
            )
        case .s3:
            try await s3Move(bookmark: bookmark, from: source, to: destination)
        case .smb:
            guard source.path != "/" else {
                throw VFSError.unsupportedOperation("不能移动 SMB 共享根目录。")
            }
            let srcURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: source.path)
            let dstURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: destination.path)
            try FileManager.default.moveItem(at: srcURL, to: dstURL)
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    /// Exclusive move: never overwrites an existing destination. Same-connection only (cross-
    /// connection moves are staged by `VFSRouter`). Probes the destination first; WebDAV uses
    /// `Overwrite: F` so the server itself rejects a concurrent target (`412`/`409` mapped to
    /// `alreadyExists`) instead of silently replacing it (R2-02).
    public func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        // R4-06: refuse destructive SFTP moves before probing or changing anything.
        if scheme == .sftp {
            throw VFSError.unsupportedOperation(SafeMovePolicy.sftpUnsupportedMessage)
        }
        guard source.isRemote, destination.isRemote,
              source.scheme == scheme, destination.scheme == scheme,
              source.isSameRemoteConnection(as: destination) else {
            throw VFSError.unsupportedOperation("不支持在不同远程连接之间直接移动，请先复制到目标位置再删除源文件。")
        }
        // R3-03: SFTP has no atomic no-clobber commit (`rename` replaces an existing target and a
        // pre-check cannot close the race), so refuse before any probe/request.
        if scheme == .sftp {
            throw VFSError.unsupportedOperation("SFTP 无法保证原子不覆盖提交，已拒绝独占移动；请先确认目标不存在后使用普通移动。")
        }
        if try await probeItem(at: destination) != nil {
            throw VFSError.alreadyExists(destination)
        }
        let bookmark = try resolveBookmark(for: source)
        switch scheme {
        case .webdav:
            guard source.path != "/" else {
                throw VFSError.unsupportedOperation("不能移动远程根目录。")
            }
            let destURL = try webdavURL(bookmark: bookmark, path: destination.path)
            try await webdavSimpleRequest(
                bookmark: bookmark,
                uri: source,
                method: "MOVE",
                extraHeaders: ["Destination": destURL.absoluteString, "Overwrite": "F"],
                conflictURI: destination
            )
        case .s3:
            // R3-03: every server-side copy of an exclusive S3 move carries `If-None-Match: *`,
            // so a racing target makes the server reject the copy instead of overwriting it.
            try await s3Move(bookmark: bookmark, from: source, to: destination, exclusive: true)
        case .smb:
            do {
                try await move(from: source, to: destination)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                throw VFSError.alreadyExists(destination)
            }
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    /// R6-01: source-version-constrained exclusive move. S3 sends `x-amz-copy-source-if-match`
    /// + `If-None-Match: *` on CopyObject and `If-Match` on the source DELETE; non-S3 providers
    /// fall back to a strong metadata identity check followed by `moveExclusive`.
    public func moveExclusiveIfSourceMatches(
        from source: FileURI,
        to destination: FileURI,
        expectedSourceIdentity: String
    ) async throws {
        if scheme == .s3 {
            try await s3MoveExclusiveIfSourceMatches(
                from: source,
                to: destination,
                expectedSourceIdentity: expectedSourceIdentity
            )
            return
        }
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

    private func s3MoveExclusiveIfSourceMatches(
        from source: FileURI,
        to destination: FileURI,
        expectedSourceIdentity: String
    ) async throws {
        guard source.isRemote, destination.isRemote,
              source.scheme == .s3, destination.scheme == .s3,
              source.isSameRemoteConnection(as: destination) else {
            throw VFSError.unsupportedOperation("带源版本约束的 S3 移动要求同一 S3 连接内的对象。")
        }
        guard let expectedETag = Self.s3ETagFromIdentityToken(expectedSourceIdentity) else {
            throw VFSError.unsupportedOperation(
                "S3 带源版本约束的移动缺少强源 ETag，已拒绝执行：\(source.displayPath)"
            )
        }
        let sourceKey = s3Key(from: source)
        let destinationKey = s3Key(from: destination)
        guard !sourceKey.isEmpty, !destinationKey.isEmpty else {
            throw VFSError.unsupportedOperation("不能移动对象存储根目录。")
        }
        if sourceKey == destinationKey { return }
        let bookmark = try resolveBookmark(for: source)
        // Copy the exact key (including an S3 folder marker key ending in "/") only if the source
        // is still the expected strong version, and never overwrite the destination.
        _ = try await s3CopyObject(
            bookmark: bookmark,
            sourceKey: sourceKey,
            destinationKey: destinationKey,
            notFoundURI: source,
            exclusive: true,
            conflictURI: destination,
            copySourceIfMatch: expectedETag
        )
        do {
            try await s3DeleteKeyIfMatches(
                bookmark: bookmark,
                key: sourceKey,
                expectedETag: expectedETag,
                notFoundURI: source,
                mismatchURI: source
            )
        } catch let error as VFSError {
            if case .notFound = error {
                // The source is already gone; the destination copy holds the data.
                return
            }
            throw error
        }
    }

    public func trash(itemAt uri: FileURI) async throws {
        // Remote file systems have no OS Trash. Never silently fall back to a permanent delete:
        // the caller (`TrashCoordinator` / workspace) must confirm permanent deletion explicitly.
        // This throws before resolving a bookmark or opening a session, so it performs zero
        // network requests and zero deletions.
        throw VFSError.unsupportedOperation("远程文件系统不支持移至废纸篓，请使用永久删除（删除后无法恢复）。")
    }

    public func deletePermanently(itemAt uri: FileURI) async throws {
        let bookmark = try resolveBookmark(for: uri)
        switch scheme {
        case .sftp:
            // Try rm first, then rmdir if directory.
            do {
                try await sftpBatchCommand(bookmark: bookmark, commands: ["rm \(quoteSFTP(uri.path))"])
            } catch {
                try await sftpBatchCommand(bookmark: bookmark, commands: ["rmdir \(quoteSFTP(uri.path))"])
            }
        case .webdav:
            try await webdavSimpleRequest(bookmark: bookmark, uri: uri, method: "DELETE")
        case .s3:
            try await s3Delete(bookmark: bookmark, uri: uri)
        case .smb:
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            try FileManager.default.removeItem(at: mountedURL)
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    /// Conditional delete (R3-06): WebDAV and S3 use the server's own atomic precondition
    /// (`If-Match`) so a concurrent replacement is never deleted; SFTP/SMB re-probe and compare
    /// the strong identity token (SMB's local token is strong, SFTP's is weak and therefore
    /// cannot authorise a conditional delete).
    public func deletePermanentlyIfMatches(at uri: FileURI, expectedIdentity: String) async throws {
        let bookmark = try resolveBookmark(for: uri)
        switch scheme {
        case .webdav:
            guard let etag = Self.webdavConditionalETag(from: expectedIdentity) else {
                try await probeThenDeleteIfMatches(at: uri, expectedIdentity: expectedIdentity)
                return
            }
            let ifMatch = Self.quotedETag(etag)
            do {
                try await webdavSimpleRequest(
                    bookmark: bookmark,
                    uri: uri,
                    method: "DELETE",
                    extraHeaders: ["If-Match": ifMatch],
                    identityMismatchURI: uri
                )
            } catch let error as VFSError {
                // The object vanished between the caller's verification and the conditional
                // DELETE: there is nothing left to protect or remove.
                if case .notFound = error { return }
                throw error
            }
        case .s3:
            let key = s3Key(from: uri)
            guard let etag = Self.s3ConditionalETag(from: expectedIdentity),
                  !key.isEmpty, !key.hasSuffix("/") else {
                try await probeThenDeleteIfMatches(at: uri, expectedIdentity: expectedIdentity)
                return
            }
            let ifMatch = Self.quotedETag(etag)
            do {
                try await s3DeleteKey(
                    bookmark: bookmark,
                    key: key,
                    notFoundURI: uri,
                    extraHeaders: ["If-Match": ifMatch],
                    identityMismatchURI: uri
                )
            } catch let error as VFSError {
                if case .notFound = error { return }
                throw error
            }
        default:
            try await probeThenDeleteIfMatches(at: uri, expectedIdentity: expectedIdentity)
        }
    }

    /// Default conditional-delete semantics: probe, require the current object to still carry a
    /// strong identity equal to `expectedIdentity`, then delete. A missing object is already gone;
    /// a weak/unknown or changed object is preserved and reported as `identityMismatch`.
    private func probeThenDeleteIfMatches(at uri: FileURI, expectedIdentity: String) async throws {
        guard let current = try await probeItem(at: uri) else {
            return
        }
        guard current.effectiveIdentityStrength == .strong, current.fileIdentity == expectedIdentity else {
            throw VFSError.identityMismatch(uri)
        }
        try await deletePermanently(itemAt: uri)
    }

    /// Quotes an ETag for use in an `If-Match` header unless the server already supplied it in
    /// quoted form (`"etag"`). The identity tokens store WebDAV/S3 ETags verbatim.
    private static func quotedETag(_ etag: String) -> String {
        var value = etag.trimmingCharacters(in: .whitespacesAndNewlines)
        // `If-Match` uses strong comparison; a weak validator prefix is never sent.
        if value.hasPrefix("W/") {
            value = String(value.dropFirst(2))
        }
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            return value
        }
        return "\"\(value)\""
    }

    /// Extracts the ETag from a WebDAV identity token. Fallback identities (`webdav:<mtime>:<size>`)
    /// and foreign tokens are not ETag-based and return `nil` so the caller probes instead.
    private static func webdavConditionalETag(from expectedIdentity: String) -> String? {
        let prefix = "webdav:"
        guard expectedIdentity.hasPrefix(prefix) else { return nil }
        let suffix = String(expectedIdentity.dropFirst(prefix.count))
        guard !suffix.isEmpty else { return nil }
        if RemoteWeakIdentityRule.isFallbackTimestampAndSize(suffix[...]) {
            return nil
        }
        return suffix
    }

    /// Extracts the (unquoted) ETag from an S3 identity token. Fallback identities
    /// (`s3:<mtime>:<size>`) and foreign tokens return `nil` so the caller probes instead.
    private static func s3ConditionalETag(from expectedIdentity: String) -> String? {
        let prefix = "s3:"
        guard expectedIdentity.hasPrefix(prefix) else { return nil }
        let suffix = String(expectedIdentity.dropFirst(prefix.count))
        guard !suffix.isEmpty else { return nil }
        if RemoteWeakIdentityRule.isFallbackTimestampAndSize(suffix[...]) {
            return nil
        }
        var value = suffix
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return value.isEmpty ? nil : value
    }

    /// Deletes `uri` only when it is confirmed to be an empty directory (R2-01). Remote providers
    /// must never fall back to a recursive delete after a non-empty race: SFTP uses `rmdir`,
    /// WebDAV refuses outright (R3-02: a PROPFIND-then-DELETE check cannot be made atomic, so the
    /// empty directory is preserved to protect concurrently added children), S3 only removes the
    /// exact folder marker key, and SMB maps to the mounted volume and uses POSIX `rmdir`.
    public func removeEmptyDirectory(at uri: FileURI) async throws {
        let bookmark = try resolveBookmark(for: uri)
        switch scheme {
        case .sftp:
            guard uri.path != "/" else {
                throw VFSError.unsupportedOperation("不能删除远程根目录。")
            }
            // `rmdir` only: never fall back to `rm` or `deletePermanently` when the server reports
            // the directory as non-empty.
            try await sftpBatchCommand(bookmark: bookmark, commands: ["rmdir \(quoteSFTP(uri.path))"])
        case .webdav:
            guard uri.path != "/" else {
                throw VFSError.unsupportedOperation("不能删除远程根目录。")
            }
            // R3-02: WebDAV has no atomic empty-directory removal. A depth-1 PROPFIND followed by
            // an unconditional DELETE would race with a child created after the probe and delete
            // it. Refuse BEFORE any PROPFIND/DELETE; `SourceTreeCleaner` treats
            // `unsupportedOperation` as a skipped directory and preserves the directory and any
            // new members.
            throw VFSError.unsupportedOperation("WebDAV 服务端不支持原子空目录删除，已保留空目录以防止并发误删")
        case .s3:
            try await s3RemoveEmptyDirectory(bookmark: bookmark, uri: uri)
        case .smb:
            guard uri.path != "/" else {
                throw VFSError.unsupportedOperation("不能删除 SMB 共享根目录。")
            }
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            let localURI = FileURI.fileURL(mountedURL)
            do {
                try await LocalFileProvider().removeEmptyDirectory(at: localURI)
            } catch let error as VFSError {
                switch error {
                case .notFound:
                    throw VFSError.notFound(uri)
                case .permissionDenied:
                    throw VFSError.permissionDenied(uri)
                case .notADirectory:
                    throw VFSError.notADirectory(uri)
                default:
                    throw error
                }
            }
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    // MARK: - Bookmark Resolution

    private func resolveBookmark(for uri: FileURI) throws -> RemoteBookmark {
        guard let host = uri.host, !host.isEmpty else {
            throw VFSError.invalidURI(uri.rawValue)
        }
        if let found = bookmarkStore.bookmark(forHost: host) {
            return found
        }
        // Fallback: synthesize transient bookmark from host string if user typed raw sftp://user@host/path.
        let parts = host.split(separator: "@", maxSplits: 1)
        let (user, hostPort): (String, String) = parts.count == 2
            ? (String(parts[0]), String(parts[1]))
            : ("", host)
        let hp = hostPort.split(separator: ":", maxSplits: 1)
        let cleanHost = String(hp[0])
        let port = hp.count == 2 ? Int(hp[1]) : nil
        let proto = RemoteProtocol(rawValue: scheme.rawValue) ?? .sftp
        return RemoteBookmark(
            name: cleanHost,
            protocolType: proto,
            host: cleanHost,
            port: port,
            username: user,
            basePath: "/"
        )
    }

    // MARK: - SFTP Implementation (/usr/bin/sftp & ssh)

    private func sftpArgs(
        for bookmark: RemoteBookmark,
        hasSecret: Bool,
        forcePasswordOnly: Bool = false
    ) -> [String] {
        // IMPORTANT: `-o BatchMode=...` MUST appear BEFORE `-b -`, because OpenSSH `sftp -b`
        // appends `-obatchmode yes` when spawning `ssh`, and OpenSSH uses first-option-wins.
        var args = [
            "-o", hasSecret ? "BatchMode=no" : "BatchMode=yes",
            "-o", "ConnectTimeout=15",
            "-o", "StrictHostKeyChecking=accept-new",
            "-P", "\(bookmark.effectivePort)"
        ]
        if hasSecret {
            args += ["-o", "NumberOfPasswordPrompts=1"]
        }
        if forcePasswordOnly {
            args += ["-o", "PubkeyAuthentication=no"]
        } else if let keyPath = bookmark.sshKeyPath, !keyPath.isEmpty {
            let expanded = (keyPath as NSString).expandingTildeInPath
            args += ["-i", expanded, "-o", "IdentitiesOnly=yes"]
        }
        let target = bookmark.username.isEmpty ? bookmark.host : "\(bookmark.username)@\(bookmark.host)"
        args += ["-b", "-", target]
        return args
    }

    private func quoteSFTP(_ path: String) -> String {
        let escaped = path.replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Creates a short-lived private `0700` directory containing a `0600` secret file and a `0700`
    /// `SSH_ASKPASS` helper script so credentials never appear in process arguments or environment.
    private func createAskpassContext(secret: String) throws -> (dir: URL, scriptPath: String, secretFilePath: String) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("folio-askpass-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let secretURL = dir.appendingPathComponent("secret")
        let secretData = Data(secret.utf8)
        guard fm.createFile(atPath: secretURL.path, contents: secretData, attributes: [.posixPermissions: 0o600]) else {
            try? fm.removeItem(at: dir)
            throw VFSError.ioError("无法创建临时 SSH 凭据文件")
        }

        let scriptURL = dir.appendingPathComponent("askpass.sh")
        let scriptContent = """
        #!/bin/sh
        case "$1" in
          *"(yes/no"*|*"continue connecting"*)
            printf 'no\\n'
            exit 1
            ;;
          *)
            cat -- "$FOLIO_ASKPASS_FILE"
            printf '\\n'
            ;;
        esac
        """
        guard fm.createFile(atPath: scriptURL.path, contents: Data(scriptContent.utf8), attributes: [.posixPermissions: 0o700]) else {
            try? fm.removeItem(at: dir)
            throw VFSError.ioError("无法创建临时 SSH_ASKPASS 辅助脚本")
        }

        return (dir, scriptURL.path, secretURL.path)
    }

    private func cleanupAskpassContext(dir: URL, secretFilePath: String) {
        // Best-effort overwrite before unlinking
        if let attrs = try? FileManager.default.attributesOfItem(atPath: secretFilePath),
           let size = attrs[.size] as? Int, size > 0 {
            try? Data(repeating: 0, count: size).write(to: URL(fileURLWithPath: secretFilePath), options: [])
        }
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    private func sftpBatchCommand(bookmark: RemoteBookmark, commands: [String]) async throws -> String {
        // Test seam: simulate SFTP command output/failure without spawning `/usr/bin/sftp`.
        if let sftpBatchExecutor {
            return try await sftpBatchExecutor(bookmark, commands)
        }

        let script = commands.joined(separator: "\n") + "\n"
        let secret = secret(for: bookmark)
        let hasSecret = (secret?.isEmpty == false)

        var askpassContext: (dir: URL, scriptPath: String, secretFilePath: String)?
        var env: [String: String]?
        if let secret, !secret.isEmpty {
            let ctx = try createAskpassContext(secret: secret)
            askpassContext = ctx
            env = [
                "SSH_ASKPASS": ctx.scriptPath,
                "SSH_ASKPASS_REQUIRE": "force",
                "DISPLAY": ":0",
                "FOLIO_ASKPASS_FILE": ctx.secretFilePath
            ]
        }
        defer {
            if let ctx = askpassContext {
                cleanupAskpassContext(dir: ctx.dir, secretFilePath: ctx.secretFilePath)
            }
        }

        var res = try await SubprocessRunner.run(
            executable: "/usr/bin/sftp",
            arguments: sftpArgs(for: bookmark, hasSecret: hasSecret),
            environment: env,
            stdinData: Data(script.utf8),
            timeout: 45
        )

        // If the user has many local SSH keys in ~/.ssh or ssh-agent and did not specify an explicit
        // sshKeyPath, OpenSSH may exhaust server MaxAuthTries before trying password auth.
        // Retry once with PubkeyAuthentication=no when a password is provided.
        let hasExplicitKey = !(bookmark.sshKeyPath?.isEmpty ?? true)
        if res.terminationStatus != 0,
           hasSecret,
           !hasExplicitKey,
           res.stderrString.localizedCaseInsensitiveContains("Too many authentication failures") {
            res = try await SubprocessRunner.run(
                executable: "/usr/bin/sftp",
                arguments: sftpArgs(for: bookmark, hasSecret: true, forcePasswordOnly: true),
                environment: env,
                stdinData: Data(script.utf8),
                timeout: 45
            )
        }

        guard res.terminationStatus == 0 else {
            let err = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VFSError.remoteError(Self.formatSFTPError(err, hasSecret: hasSecret, hasKeyPath: hasExplicitKey))
        }
        return res.stdoutString
    }

    private static func formatSFTPError(_ rawError: String, hasSecret: Bool, hasKeyPath: Bool) -> String {
        if rawError.isEmpty {
            return hasSecret
                ? "SFTP 连接失败，请检查服务器地址、端口及凭据。"
                : "SFTP 命令执行失败（请填写密码，或确认本机 SSH 密钥免密配置）"
        }
        if rawError.localizedCaseInsensitiveContains("UNPROTECTED PRIVATE KEY FILE") {
            return "SSH 私钥文件权限过于宽松，请在终端执行 chmod 600 <私钥路径> 后重试。\n\n原始信息：\(rawError)"
        }
        if rawError.localizedCaseInsensitiveContains("Permission denied") {
            if !hasSecret && !hasKeyPath {
                return "SSH 权限被拒绝（Permission denied）：当前未填写密码且本机免密密钥未通过验证。请在连接设置中填写密码或指定有效的 SSH 私钥。\n\n原始信息：\(rawError)"
            }
            if hasSecret {
                return "SSH 权限被拒绝（Permission denied）：请确认用户名、密码/私钥口令是否正确，以及服务器是否开启了密码或密钥登录。\n\n原始信息：\(rawError)"
            }
        }
        return rawError
    }

    private func sftpListDirectory(bookmark: RemoteBookmark, uri: FileURI) async throws -> [FileItem] {
        let output = try await sftpBatchCommand(bookmark: bookmark, commands: [
            "ls -la \(quoteSFTP(uri.path))"
        ])
        return Self.parseUnixLongListing(output, parentURI: uri)
    }

    private func sftpDownloadToTemp(bookmark: RemoteBookmark, uri: FileURI) async throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("FolioSFTPCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let localURL = dir.appendingPathComponent("\(UUID().uuidString)-\(uri.lastPathComponent)")
        do {
            _ = try await sftpBatchCommand(bookmark: bookmark, commands: [
                "get \(quoteSFTP(uri.path)) \(quoteSFTP(localURL.path))"
            ])
        } catch {
            // `sftp get` may have written a partial local file before failing; remove it so the
            // per-bookmark temp directory never holds a truncated "download".
            try? fm.removeItem(at: localURL)
            throw error
        }
        // A zero-exit `get` that produced no local file is still a failed download: throw a clear
        // error instead of handing a missing path to `AutoDeletingLocalFileReadStream`.
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: localURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            try? fm.removeItem(at: localURL)
            throw VFSError.remoteError("SFTP 下载失败：未生成临时文件（\(uri.lastPathComponent)）")
        }
        return localURL
    }

    private func sftpUpload(bookmark: RemoteBookmark, localFile: URL, remoteURI: FileURI) async throws {
        _ = try await sftpBatchCommand(bookmark: bookmark, commands: [
            "put \(quoteSFTP(localFile.path)) \(quoteSFTP(remoteURI.path))"
        ])
    }

    /// Parses `sftp ls -la` / `ls -l` output into file items.
    ///
    /// The 8 fixed metadata columns (permissions, links, owner, group, size, month, day,
    /// time/year) are consumed first; the remainder of the line is the file name with only the
    /// single separating space and the line terminator removed. File names that begin or end with
    /// spaces are therefore preserved exactly (`" a.txt"`, `"a.txt "`). For symlinks the last
    /// `" -> target"` suffix is split off from the right: the left side is the name and the right
    /// side is captured verbatim as `symlinkTarget` (R2-13). `fileIdentity` is always non-nil and
    /// derived from the raw date/time tokens plus the size column (R2-03).
    static func parseUnixLongListing(_ output: String, parentURI: FileURI) -> [FileItem] {
        var items: [FileItem] = []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let first = line.first, ["-", "d", "l"].contains(first) else { continue }
            var idx = line.startIndex
            var tokens: [String] = []
            var tokenStart: String.Index?
            while idx < line.endIndex && tokens.count < 8 {
                if line[idx].isWhitespace {
                    if let s = tokenStart {
                        tokens.append(String(line[s..<idx]))
                        tokenStart = nil
                    }
                } else if tokenStart == nil {
                    tokenStart = idx
                }
                idx = line.index(after: idx)
            }
            guard tokens.count == 8, idx < line.endIndex else { continue }
            // `idx` sits immediately after the single whitespace that terminated the 8th column,
            // which is the separator between the time/year column and the name. Do NOT skip any
            // further whitespace: leading spaces may be part of the name.
            var name = String(line[idx...])
            if name.hasSuffix("\r") { name.removeLast() }
            var symlinkTarget: String?
            if first == "l", let arrow = name.range(of: " -> ", options: .backwards) {
                let target = String(name[arrow.upperBound...])
                symlinkTarget = target.isEmpty ? nil : target
                name = String(name[..<arrow.lowerBound])
            }
            if name == "." || name == ".." || name.isEmpty { continue }

            let isDir = first == "d"
            let size = Int64(tokens[4]) ?? 0
            let childURI = parentURI.appendingPathComponent(name, isDirectory: isDir)
            let kind: FileKind = isDir ? .folder : (first == "l" ? .symlink : (FileURI.isArchiveFilename(name) ? .archive : .regularFile))
            // R3-13: parse the POSIX mode column (`-rwxr-xr-x`, `drwxr-xr-x`, `lrwxrwxrwx`,
            // including setuid/setgid/sticky `s`/`S`/`t`/`T`) so SFTP sources keep their
            // permissions and executable bit when copied.
            let posixPermissions = Self.parsePOSIXMode(tokens[0])
            let isExecutable = ((posixPermissions ?? 0) & 0o111) != 0

            let dateStr = "\(tokens[5]) \(tokens[6]) \(tokens[7])"
            let date: Date?
            if tokens[7].contains(":") {
                let y = Calendar(identifier: .gregorian).component(.year, from: Date())
                formatter.dateFormat = "MMM d HH:mm yyyy"
                date = formatter.date(from: "\(dateStr) \(y)")
            } else {
                formatter.dateFormat = "MMM d yyyy"
                date = formatter.date(from: dateStr)
            }
            // Stable identity/version token: the raw date tokens + size change whenever the file
            // is modified, so undo can detect external replacement (R2-03).
            let identity = "sftp:\(tokens[5]) \(tokens[6]) \(tokens[7]):\(size)"

            items.append(FileItem(
                uri: childURI,
                name: name,
                kind: kind,
                size: isDir ? nil : size,
                modifiedAt: date,
                typeDescription: isDir ? "远程文件夹" : "SFTP 文件",
                isHidden: name.hasPrefix("."),
                isWritable: true,
                isExecutable: isExecutable,
                isSymlink: first == "l",
                symlinkTarget: symlinkTarget,
                posixPermissions: posixPermissions,
                fileIdentity: identity,
                fileIdentityStrength: .weak
            ))
        }
        return items
    }

    /// Parses the 10-character POSIX mode column of `ls -l` into a numeric mode including
    /// setuid (`s`/`S`), setgid (`s`/`S`) and sticky (`t`/`T`) bits (R3-13).
    ///
    /// Returns `nil` when the column is too short to be a POSIX mode; trailing ACL markers
    /// (`@`, `+`) after the 10 mode characters are ignored.
    static func parsePOSIXMode(_ raw: String) -> Int? {
        let chars = Array(raw)
        guard chars.count >= 10 else { return nil }
        let permissionBits: [Int] = [
            0o400, 0o200, 0o100,
            0o040, 0o020, 0o010,
            0o004, 0o002, 0o001
        ]
        var mode = 0
        for index in 0..<9 {
            let ch = chars[index + 1]
            let bit = permissionBits[index]
            switch ch {
            case "r", "w", "x":
                mode |= bit
            case "s":
                // setuid (owner exec slot) / setgid (group exec slot) with execute allowed.
                mode |= bit
                mode |= index == 2 ? 0o4000 : 0o2000
            case "S":
                // setuid/setgid without execute.
                mode |= index == 2 ? 0o4000 : 0o2000
            case "t":
                // sticky (other exec slot) with execute allowed.
                mode |= bit
                mode |= 0o1000
            case "T":
                // sticky without execute.
                mode |= 0o1000
            default:
                break
            }
        }
        return mode
    }

    // MARK: - WebDAV Implementation (URLSession PROPFIND / GET / PUT / MKCOL / MOVE / DELETE)

    private func webdavURL(bookmark: RemoteBookmark, path: String) throws -> URL {
        let proto = bookmark.useTLS ? "https" : "http"
        let portPart: String
        if (bookmark.useTLS && bookmark.effectivePort == 443) || (!bookmark.useTLS && bookmark.effectivePort == 80) {
            portPart = ""
        } else {
            portPart = ":\(bookmark.effectivePort)"
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "/")
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        let urlString = "\(proto)://\(bookmark.host)\(portPart)\(encodedPath)"
        guard let url = URL(string: urlString) else {
            throw VFSError.invalidURI(urlString)
        }
        return url
    }

    private func applyWebDAVAuth(to request: inout URLRequest, bookmark: RemoteBookmark) {
        let secret = secret(for: bookmark) ?? ""
        if !bookmark.username.isEmpty || !secret.isEmpty {
            let token = Data("\(bookmark.username):\(secret)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    private func webdavListDirectory(bookmark: RemoteBookmark, uri: FileURI) async throws -> [FileItem] {
        var dirPath = uri.path
        if !dirPath.hasSuffix("/") { dirPath += "/" }
        let url = try webdavURL(bookmark: bookmark, path: dirPath)
        var req = URLRequest(url: url)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:resourcetype/>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:getcontenttype/>
            <D:getetag/>
          </D:prop>
        </D:propfind>
        """.utf8)
        applyWebDAVAuth(to: &req, bookmark: bookmark)

        let (data, response) = try await performData(for: req, bookmark: bookmark)
        try validateHTTP(response, allowed: [200, 207], uri: uri)
        return try WebDAVResponseParser.parse(data: data, parentURI: uri)
    }

    private func webdavDownloadToTemp(bookmark: RemoteBookmark, uri: FileURI) async throws -> URL {
        let url = try webdavURL(bookmark: bookmark, path: uri.path)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyWebDAVAuth(to: &req, bookmark: bookmark)
        return try await downloadToTemp(bookmark: bookmark, request: req, uri: uri, allowed: [200])
    }

    private func webdavUpload(
        bookmark: RemoteBookmark,
        fileURL: URL,
        remoteURI: FileURI,
        exclusive: Bool = false
    ) async throws {
        let url = try webdavURL(bookmark: bookmark, path: remoteURI.path)
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        // R3-03: the conditional header is the actual guarantee — if a target appears after the
        // pre-upload probe, the server rejects the PUT with 412/409 instead of overwriting it.
        if exclusive {
            req.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
        applyWebDAVAuth(to: &req, bookmark: bookmark)
        // Stream the staged temp file directly from disk instead of loading the whole payload
        // into memory.
        let (data, response) = try await performUpload(for: req, fromFile: fileURL, bookmark: bookmark)
        if exclusive, let status = (response as? HTTPURLResponse)?.statusCode,
           status == 412 || status == 409 {
            throw VFSError.alreadyExists(remoteURI)
        }
        try validateHTTP(response, allowed: [200, 201, 204, 207], uri: remoteURI)
        if (response as? HTTPURLResponse)?.statusCode == 207 {
            try validateWebDAVMultiStatus(data: data, uri: remoteURI)
        }
    }

    /// R4-05: direct atomic WebDAV `MKCOL`. No probe-then-create: the server's own response is
    /// authoritative, and 405 (already exists), 409 and 412 all map to `alreadyExists` so a racing
    /// same-name collection is never adopted as ours.
    private func webdavCreateDirectoryExclusive(bookmark: RemoteBookmark, uri: FileURI) async throws {
        let url = try webdavURL(bookmark: bookmark, path: uri.path)
        var req = URLRequest(url: url)
        req.httpMethod = "MKCOL"
        applyWebDAVAuth(to: &req, bookmark: bookmark)
        let (data, response) = try await performData(for: req, bookmark: bookmark)
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.remoteError("服务器返回了无效响应")
        }
        switch http.statusCode {
        case 200, 201, 204:
            return
        case 405, 409, 412:
            throw VFSError.alreadyExists(uri)
        case 401, 403:
            throw VFSError.authenticationRequired("HTTP \(http.statusCode) 认证失败或无权限")
        case 404:
            throw VFSError.notFound(uri)
        case 207:
            try validateWebDAVMultiStatus(data: data, uri: uri)
            return
        default:
            try validateHTTP(response, allowed: [200, 201, 204], uri: uri)
        }
    }

    /// Sends a simple WebDAV mutation. `conflictURI` maps HTTP 412/409 to
    /// `VFSError.alreadyExists` (exclusive writes/moves, R3-03); `identityMismatchURI` maps them
    /// to `VFSError.identityMismatch` (conditional `If-Match` deletes, R3-06).
    private func webdavSimpleRequest(
        bookmark: RemoteBookmark,
        uri: FileURI,
        method: String,
        extraHeaders: [String: String] = [:],
        conflictURI: FileURI? = nil,
        identityMismatchURI: FileURI? = nil
    ) async throws {
        let url = try webdavURL(bookmark: bookmark, path: uri.path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        applyWebDAVAuth(to: &req, bookmark: bookmark)
        let (data, response) = try await performData(for: req, bookmark: bookmark)
        if let status = (response as? HTTPURLResponse)?.statusCode,
           status == 412 || status == 409 {
            if let conflictURI {
                throw VFSError.alreadyExists(conflictURI)
            }
            if let identityMismatchURI {
                throw VFSError.identityMismatch(identityMismatchURI)
            }
        }
        try validateHTTP(response, allowed: [200, 201, 204, 207], uri: uri)
        if (response as? HTTPURLResponse)?.statusCode == 207 {
            try validateWebDAVMultiStatus(data: data, uri: uri)
        }
    }

    /// Validates a `207 Multi-Status` body returned by a *mutation* request (PUT / MOVE / DELETE /
    /// MKCOL; PROPFIND has its own `WebDAVResponseParser`). R2-07: the operation only succeeds
    /// when the body contains at least one `<response>`; R3-09: every response must carry at
    /// least one valid strict HTTP status (top-level `<status>` or nested `<propstat><status>`),
    /// every `<propstat>` must contain a valid status, no `<status>` may be unparsable, and every
    /// collected status must be in the 2xx range. Invalid responses fail with the offending
    /// hrefs, reasons and codes so no caller can commit a partial mutation.
    private func validateWebDAVMultiStatus(data: Data, uri: FileURI) throws {
        let entries = try WebDAVMultiStatusParser.parse(data: data)
        guard !entries.isEmpty else {
            throw VFSError.remoteError("WebDAV 批量操作未返回任何有效响应（\(uri.displayPath)）")
        }
        var failures: [String] = []
        var hasAny2xx = false
        for entry in entries {
            let href = entry.href.isEmpty ? "(未知路径)" : entry.href
            let statuses = entry.collectedStatuses
            if statuses.contains(where: { (200..<300).contains($0) }) {
                hasAny2xx = true
            }
            if entry.hasUnparsableStatus {
                failures.append("\(href) 返回无法解析的 HTTP 状态码")
            } else if entry.hasMissingPropstatStatus {
                // R3-09: e.g. two propstats where one carries 200 and the other has no status.
                failures.append("\(href) 缺少 HTTP 状态码（存在没有有效状态码的 propstat）")
            } else if statuses.isEmpty {
                failures.append("\(href) 缺少 HTTP 状态码")
            }
            let nonSuccess = statuses.filter { !(200..<300).contains($0) }
            if !nonSuccess.isEmpty {
                let codes = nonSuccess.map(String.init).joined(separator: "/")
                failures.append("\(href) 返回 HTTP \(codes)")
            }
        }
        if failures.isEmpty && !hasAny2xx {
            failures.append("没有任何 2xx 成功状态")
        }
        guard failures.isEmpty else {
            throw VFSError.remoteError("WebDAV 批量操作部分失败（\(uri.displayPath)）：\(failures.joined(separator: "；"))")
        }
    }

    // MARK: - S3 / Aliyun OSS / Cloudflare R2 (URLSession + AWS SigV4 via CryptoKit)

    private func s3BaseURL(bookmark: RemoteBookmark) throws -> URL {
        let bucket = bookmark.bucket?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let custom = bookmark.endpointURL?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let trimmed = custom.hasSuffix("/") ? String(custom.dropLast()) : custom
            let full = bucket.isEmpty ? trimmed : "\(trimmed)/\(bucket)"
            guard let url = URL(string: full) else { throw VFSError.invalidURI(full) }
            return url
        }
        let region = bookmark.region ?? "us-east-1"
        let schemeStr = bookmark.useTLS ? "https" : "http"
        let host = bucket.isEmpty
            ? bookmark.host
            : (bookmark.host.contains("amazonaws.com") || bookmark.host.isEmpty
                ? "\(bucket).s3.\(region).amazonaws.com"
                : "\(bucket).\(bookmark.host)")
        guard let url = URL(string: "\(schemeStr)://\(host)") else {
            throw VFSError.invalidURI(host)
        }
        return url
    }

    /// Object key for a URI: `uri.path` with its leading `/` removed, PRESERVING any trailing `/`.
    ///
    /// `s3://bucket/foo` (object `foo`) -> `"foo"`; `s3://bucket/foo/` (prefix) -> `"foo/"`;
    /// bucket root `s3://bucket/` -> `""`. Never trims the trailing slash, which is what keeps an
    /// object and a same-named folder prefix distinct everywhere.
    private func s3Key(from uri: FileURI) -> String {
        let path = uri.path
        return path.hasPrefix("/") ? String(path.dropFirst()) : path
    }

    /// Folder prefix (`foo/`) for a destination URI. The S3 root maps to `""`.
    private func s3FolderPrefix(from uri: FileURI) -> String {
        let key = s3Key(from: uri)
        if key.isEmpty { return "" }
        return key.hasSuffix("/") ? key : key + "/"
    }

    /// Percent-encodes each segment of an S3 key while preserving `/` separators. Spaces become
    /// `%20` (e.g. `"foo/bar baz"` -> `"foo/bar%20baz"`), which is required for the
    /// `x-amz-copy-source` header.
    static func encodeS3KeyPath(_ key: String) -> String {
        key.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: AWSSigV4Signer.s3Allowed) ?? String($0) }
            .joined(separator: "/")
    }

    private func s3SignedRequest(
        bookmark: RemoteBookmark,
        method: String,
        objectKey: String,
        queryItems: [URLQueryItem] = [],
        body: Data = Data(),
        payloadHash: String? = nil,
        extraHeaders: [String: String] = [:]
    ) throws -> URLRequest {
        let base = try s3BaseURL(bookmark: bookmark)
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let encodedKey = Self.encodeS3KeyPath(objectKey)
        components.percentEncodedPath = objectKey.isEmpty ? (basePath.isEmpty ? "/" : basePath) : "\(basePath)/\(encodedKey)"
        if !queryItems.isEmpty {
            // Encode query names/values ourselves with the same RFC 3986 character set used by the
            // signer so the wire query (e.g. `continuation-token=a%2Bb%3D`) and the canonical query
            // always agree.
            components.percentEncodedQuery = queryItems.map { item in
                let name = item.name.addingPercentEncoding(withAllowedCharacters: AWSSigV4Signer.s3Allowed) ?? item.name
                let value = (item.value ?? "").addingPercentEncoding(withAllowedCharacters: AWSSigV4Signer.s3Allowed) ?? ""
                return "\(name)=\(value)"
            }.joined(separator: "&")
        }
        guard let finalURL = components.url else {
            throw VFSError.invalidURI("Invalid S3 URL for key \(objectKey)")
        }
        var request = URLRequest(url: finalURL)
        request.httpMethod = method
        // When a precomputed payload hash is supplied the body is streamed later by
        // `upload(for:fromFile:)`; do not copy the payload into `httpBody`.
        request.httpBody = (payloadHash == nil && !body.isEmpty) ? body : nil
        for (k, v) in extraHeaders {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let accessKey = bookmark.username
        let secretKey = secret(for: bookmark) ?? ""
        if !accessKey.isEmpty && !secretKey.isEmpty {
            let date = signingDateProvider()
            if let payloadHash {
                AWSSigV4Signer.sign(
                    request: &request,
                    accessKey: accessKey,
                    secretKey: secretKey,
                    region: bookmark.region ?? "us-east-1",
                    service: "s3",
                    payloadHash: payloadHash,
                    date: date
                )
            } else {
                AWSSigV4Signer.sign(
                    request: &request,
                    accessKey: accessKey,
                    secretKey: secretKey,
                    region: bookmark.region ?? "us-east-1",
                    service: "s3",
                    payload: body,
                    date: date
                )
            }
        }
        return request
    }

    // MARK: S3 Paginated Listing

    /// Defensive upper bound for `ListObjectsV2` pagination. A well-behaved bucket needs far
    /// fewer pages; hitting this limit means the server is not advancing the continuation token.
    private static let s3MaxListPages = 10_000

    private func s3ListRequest(
        bookmark: RemoteBookmark,
        prefix: String,
        delimiter: String?,
        continuationToken: String?
    ) throws -> URLRequest {
        var query = [URLQueryItem(name: "list-type", value: "2")]
        if let delimiter {
            query.append(URLQueryItem(name: "delimiter", value: delimiter))
        }
        if !prefix.isEmpty {
            query.append(URLQueryItem(name: "prefix", value: prefix))
        }
        if let continuationToken, !continuationToken.isEmpty {
            query.append(URLQueryItem(name: "continuation-token", value: continuationToken))
        }
        return try s3SignedRequest(bookmark: bookmark, method: "GET", objectKey: "", queryItems: query)
    }

    /// Walks every `ListObjectsV2` page for `prefix`, following `NextContinuationToken` until
    /// `IsTruncated` is false (or no token is supplied). Cancellation is checked before each page,
    /// repeated tokens throw instead of looping forever, and malformed XML throws `remoteError`.
    private func s3ListAllPages(
        bookmark: RemoteBookmark,
        uri: FileURI,
        prefix: String,
        delimiter: String?
    ) async throws -> [S3ListPage] {
        var pages: [S3ListPage] = []
        var continuationToken: String?
        var seenTokens = Set<String>()
        var pageCount = 0
        while true {
            try Task.checkCancellation()
            pageCount += 1
            if pageCount > Self.s3MaxListPages {
                throw VFSError.remoteError("对象存储列表分页数量超过安全上限（\(Self.s3MaxListPages) 页），已中止。")
            }
            let request = try s3ListRequest(
                bookmark: bookmark,
                prefix: prefix,
                delimiter: delimiter,
                continuationToken: continuationToken
            )
            let (data, response) = try await performData(for: request, bookmark: bookmark)
            try Task.checkCancellation()
            try validateHTTP(response, allowed: [200], uri: uri)
            let page = try S3ListResponseParser.parse(data: data)
            pages.append(page)
            guard page.isTruncated else {
                break
            }
            // R2-06: a truncated page promises more data, so a missing/empty continuation token
            // means the response is incomplete. Never silently return a partial listing.
            guard let nextToken = page.nextContinuationToken, !nextToken.isEmpty else {
                throw VFSError.remoteError("对象存储列表分页不完整：IsTruncated=true 但缺少 NextContinuationToken")
            }
            if nextToken == continuationToken || seenTokens.contains(nextToken) {
                throw VFSError.remoteError("对象存储列表分页令牌重复（\(nextToken)），已中止以避免无限循环。")
            }
            seenTokens.insert(nextToken)
            continuationToken = nextToken
        }
        return pages
    }

    /// Extracts a single-level directory name from a `CommonPrefixes` relative entry. Removes one
    /// trailing `/` (the delimiter) and never trims whitespace, so folders such as `" dir "` keep
    /// their exact names. A malformed prefix carrying text after the delimiter is truncated at the
    /// first `/` to stay a single path component.
    static func s3DirectoryName(from relative: String) -> String {
        var name = relative
        if name.hasSuffix("/") { name.removeLast() }
        if let slash = name.firstIndex(of: "/") {
            name = String(name[..<slash])
        }
        return name
    }

    private func s3ListDirectory(bookmark: RemoteBookmark, uri: FileURI) async throws -> [FileItem] {
        let key = s3Key(from: uri)
        var prefix = key
        if !prefix.isEmpty && !prefix.hasSuffix("/") {
            prefix += "/"
        }
        let pages = try await s3ListAllPages(bookmark: bookmark, uri: uri, prefix: prefix, delimiter: "/")
        var items: [FileItem] = []
        var seenURIs = Set<String>()
        for page in pages {
            for object in page.objects {
                guard object.key.hasPrefix(prefix) else { continue }
                let relative = String(object.key.dropFirst(prefix.count))
                guard !relative.isEmpty, !relative.hasSuffix("/"), !relative.contains("/") else { continue }
                let childURI = uri.appendingPathComponent(relative, isDirectory: false)
                guard seenURIs.insert(childURI.rawValue).inserted else { continue }
                let kind: FileKind = FileURI.isArchiveFilename(relative) ? .archive : .regularFile
                // R2-03 identity: prefer the ETag; otherwise fall back to last-modified + size.
                let identity: String
                let identityStrength: FileIdentityStrength
                if let etag = object.etag, !etag.isEmpty {
                    identity = "s3:\(etag)"
                    identityStrength = .strong
                } else {
                    let mtime = object.modifiedAt.map { String($0.timeIntervalSince1970) } ?? "-1"
                    identity = "s3:\(mtime):\(object.size)"
                    identityStrength = .weak
                }
                items.append(FileItem(
                    uri: childURI,
                    name: relative,
                    kind: kind,
                    size: object.size,
                    modifiedAt: object.modifiedAt,
                    typeDescription: "对象存储文件",
                    isHidden: relative.hasPrefix("."),
                    isWritable: true,
                    fileIdentity: identity,
                    fileIdentityStrength: identityStrength
                ))
            }
            for commonPrefix in page.commonPrefixes {
                guard commonPrefix.hasPrefix(prefix) else { continue }
                let relative = Self.s3DirectoryName(from: String(commonPrefix.dropFirst(prefix.count)))
                guard !relative.isEmpty else { continue }
                let childURI = uri.appendingPathComponent(relative, isDirectory: true)
                guard seenURIs.insert(childURI.rawValue).inserted else { continue }
                items.append(FileItem(
                    uri: childURI,
                    name: relative,
                    kind: .folder,
                    typeDescription: "对象存储目录",
                    isHidden: relative.hasPrefix("."),
                    isWritable: true,
                    fileIdentityStrength: .unknown
                ))
            }
        }
        return items
    }

    /// Recursive (delimiter-less) listing of every object key under `prefix`, following pagination.
    /// Used by folder delete and folder move so they only ever touch keys under the prefix.
    private func s3ListAllObjects(bookmark: RemoteBookmark, prefix: String, uri: FileURI) async throws -> [S3ListedObject] {
        let pages = try await s3ListAllPages(bookmark: bookmark, uri: uri, prefix: prefix, delimiter: nil)
        var objects: [S3ListedObject] = []
        var seen = Set<String>()
        for page in pages {
            for object in page.objects {
                if !prefix.isEmpty && !object.key.hasPrefix(prefix) { continue }
                if seen.insert(object.key).inserted {
                    objects.append(object)
                }
            }
        }
        return objects
    }

    private func s3ListAllKeys(bookmark: RemoteBookmark, prefix: String, uri: FileURI) async throws -> [String] {
        try await s3ListAllObjects(bookmark: bookmark, prefix: prefix, uri: uri).map(\.key)
    }

    // MARK: S3 Object I/O

    private func s3DownloadToTemp(bookmark: RemoteBookmark, uri: FileURI) async throws -> URL {
        let key = s3Key(from: uri)
        guard !key.isEmpty, !key.hasSuffix("/") else {
            throw VFSError.unsupportedOperation("不能直接读取对象存储目录，请指定具体对象键。")
        }
        let request = try s3SignedRequest(bookmark: bookmark, method: "GET", objectKey: key)
        return try await downloadToTemp(bookmark: bookmark, request: request, uri: uri, allowed: [200])
    }

    private func s3PutObject(
        bookmark: RemoteBookmark,
        fileURL: URL,
        remoteURI: FileURI,
        exclusive: Bool = false
    ) async throws {
        let key = s3Key(from: remoteURI)
        guard !key.isEmpty else {
            throw VFSError.unsupportedOperation("不能向对象存储根目录写入文件，请指定对象键。")
        }
        // Incremental SHA-256 over the staged temp file: never load the whole payload into memory.
        let payloadHash = try AWSSigV4Signer.sha256HexOfFile(at: fileURL)
        // R3-03: pass the conditional header through `extraHeaders` so `s3SignedRequest` includes
        // it in the SigV4 canonical/signed headers; the server enforces no-overwrite atomically.
        let extraHeaders = exclusive ? ["If-None-Match": "*"] : [:]
        let request = try s3SignedRequest(
            bookmark: bookmark,
            method: "PUT",
            objectKey: key,
            payloadHash: payloadHash,
            extraHeaders: extraHeaders
        )
        let (_, response) = try await performUpload(for: request, fromFile: fileURL, bookmark: bookmark)
        if exclusive, let status = (response as? HTTPURLResponse)?.statusCode,
           status == 412 || status == 409 {
            throw VFSError.alreadyExists(remoteURI)
        }
        try validateHTTP(response, allowed: [200, 201, 204], uri: remoteURI)
    }

    private func s3CreateFolder(bookmark: RemoteBookmark, uri: FileURI) async throws {
        let key = s3Key(from: uri)
        guard !key.isEmpty else { return } // bucket root already exists
        // Exactly one trailing `/` for the folder marker: `foo` / `foo/` -> `foo/`.
        let base = key.hasSuffix("/") ? String(key.dropLast()) : key
        let folderKey = base + "/"
        let request = try s3SignedRequest(bookmark: bookmark, method: "PUT", objectKey: folderKey, body: Data())
        let (_, response) = try await performData(for: request, bookmark: bookmark)
        try validateHTTP(response, allowed: [200, 201, 204], uri: uri)
    }

    /// R4-05: truly exclusive S3 folder creation. A pre-probe rejects an existing folder marker or
    /// a prefix that already has child objects; the final marker PUT carries signed
    /// `If-None-Match: *` so a marker created after the probe makes the server return 412/409
    /// (`alreadyExists`) instead of adopting someone else's directory.
    private func s3CreateFolderExclusive(bookmark: RemoteBookmark, uri: FileURI) async throws {
        let key = s3Key(from: uri)
        guard !key.isEmpty else {
            throw VFSError.alreadyExists(uri)
        }
        if try await probeItem(at: uri) != nil {
            throw VFSError.alreadyExists(uri)
        }
        let base = key.hasSuffix("/") ? String(key.dropLast()) : key
        let folderKey = base + "/"
        let request = try s3SignedRequest(
            bookmark: bookmark,
            method: "PUT",
            objectKey: folderKey,
            body: Data(),
            extraHeaders: ["If-None-Match": "*"]
        )
        let (_, response) = try await performData(for: request, bookmark: bookmark)
        if let status = (response as? HTTPURLResponse)?.statusCode, status == 412 || status == 409 {
            throw VFSError.alreadyExists(uri)
        }
        try validateHTTP(response, allowed: [200, 201, 204], uri: uri)
    }

    /// Server-side copy of one exact object key to another exact key. The `x-amz-copy-source`
    /// header is percent-encoded per key segment and includes the bucket when configured.
    private func s3CopyObject(
        bookmark: RemoteBookmark,
        sourceKey: String,
        destinationKey: String,
        notFoundURI: FileURI,
        exclusive: Bool = false,
        conflictURI: FileURI? = nil,
        copySourceIfMatch: String? = nil,
        targetProbeURI: FileURI? = nil
    ) async throws -> S3CopyObjectResult {
        let bucket = bookmark.bucket?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let encodedSourceKey = Self.encodeS3KeyPath(sourceKey)
        let copySource = bucket.isEmpty ? "/\(encodedSourceKey)" : "/\(bucket)/\(encodedSourceKey)"
        // R3-03: `If-None-Match: *` and R6-02: `x-amz-copy-source-if-match` are added before
        // signing so both participate in SigV4.
        var headers = ["x-amz-copy-source": copySource]
        if exclusive {
            headers["If-None-Match"] = "*"
        }
        if let copySourceIfMatch {
            let normalized = Self.s3NormalizedETag(copySourceIfMatch) ?? copySourceIfMatch
            headers["x-amz-copy-source-if-match"] = "\"\(normalized)\""
        }
        let request = try s3SignedRequest(
            bookmark: bookmark,
            method: "PUT",
            objectKey: destinationKey,
            extraHeaders: headers
        )
        let (data, response) = try await performData(for: request, bookmark: bookmark)
        if let status = (response as? HTTPURLResponse)?.statusCode, status == 412 || status == 409 {
            // Disambiguate target-exists (exclusive race) from source-version mismatch. When an
            // exclusive target currently exists, report alreadyExists (preserves R3-03 semantics);
            // otherwise a copy-source-if-match failure means the source changed (R6-02).
            if exclusive {
                // R7-02: probe the exact destination object currently being copied, not a whole
                // destination directory prefix (which may already contain earlier siblings copied
                // by this task and would misclassify a source-version 412 as alreadyExists). The
                // folder/caller-facing URI is still used for the alreadyExists display path.
                let probeTarget = targetProbeURI ?? conflictURI ?? notFoundURI
                let targetExists: Bool
                do {
                    targetExists = try await probeItem(at: probeTarget) != nil
                } catch {
                    targetExists = false
                }
                if targetExists { throw VFSError.alreadyExists(conflictURI ?? notFoundURI) }
            }
            if copySourceIfMatch != nil { throw VFSError.identityMismatch(notFoundURI) }
            if exclusive { throw VFSError.alreadyExists(conflictURI ?? notFoundURI) }
        }
        try validateHTTP(response, allowed: [200], uri: notFoundURI)
        // S3 CopyObject can report a failure inside an HTTP 200 `<Error>` body, so the body must be
        // strictly validated as a `<CopyObjectResult>` document before the caller may delete the
        // source key (R2-06). The parser throws `VFSError.remoteError` for any `<Error>` node,
        // unexpected/missing root, malformed XML or empty body.
        return try S3CopyObjectResultParser.parse(data: data)
    }

    /// Extracts a strong S3 ETag from an identity token (`s3:<etag>`). Fallback weak tokens of the
    /// form `s3:<seconds>:<size>` and missing/empty tokens return `nil` (R6-02).
    private static func s3ETagFromIdentityToken(_ token: String?) -> String? {
        guard let token, token.hasPrefix("s3:") else { return nil }
        let suffix = String(token.dropFirst(3))
        if RemoteWeakIdentityRule.isFallbackTimestampAndSize(suffix[...]) {
            return nil
        }
        return s3NormalizedETag(suffix)
    }

    /// Independent source strong ETag via `HEAD` (R6-02). 404 throws notFound; unsupported HEAD
    /// (e.g. 405/501) or a 2xx without ETag returns nil / throws so the caller can fall back to
    /// `metadata` or refuse the move.
    private func s3HeadObjectETag(
        bookmark: RemoteBookmark,
        key: String,
        uri: FileURI
    ) async throws -> String? {
        let request = try s3SignedRequest(
            bookmark: bookmark,
            method: "HEAD",
            objectKey: key,
            extraHeaders: [:]
        )
        let (_, response) = try await performData(for: request, bookmark: bookmark)
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 404 {
            throw VFSError.notFound(uri)
        }
        try validateHTTP(response, allowed: [200], uri: uri)
        return Self.s3NormalizedETag(http.value(forHTTPHeaderField: "ETag"))
    }

    /// Resolves the source object's independent strong ETag: HEAD first, then a metadata/list
    /// fallback for backends/handlers that do not implement HEAD. Never uses a CopyObject target
    /// ETag (R6-02).
    private func s3ResolveSourceETag(
        bookmark: RemoteBookmark,
        key: String,
        uri: FileURI
    ) async throws -> String? {
        do {
            if let etag = try await s3HeadObjectETag(bookmark: bookmark, key: key, uri: uri) {
                return etag
            }
        } catch let error as VFSError {
            switch error {
            case .notFound, .authenticationRequired, .permissionDenied:
                throw error
            default:
                break
            }
        }
        if let meta = try? await metadata(for: uri),
           meta.effectiveIdentityStrength == .strong,
           let token = meta.fileIdentity,
           let etag = Self.s3ETagFromIdentityToken(token) {
            return etag
        }
        return nil
    }

    /// Normalizes an S3 ETag (CopyObject/List response) by trimming whitespace and surrounding
    /// double quotes. `nil`/empty means no usable strong version token.
    private static func s3NormalizedETag(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if value.hasPrefix("\"") { value.removeFirst() }
        if value.hasSuffix("\"") { value.removeLast() }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// S3 conditional delete: sends a SigV4-signed `If-Match` with the expected ETag and maps
    /// 412/409 to `identityMismatch` so callers preserve a source modified after copy (R5-02).
    private func s3DeleteKeyIfMatches(
        bookmark: RemoteBookmark,
        key: String,
        expectedETag: String,
        notFoundURI: FileURI,
        mismatchURI: FileURI
    ) async throws {
        try await s3DeleteKey(
            bookmark: bookmark,
            key: key,
            notFoundURI: notFoundURI,
            extraHeaders: ["If-Match": "\"\(expectedETag)\""],
            identityMismatchURI: mismatchURI
        )
    }

    private func s3DeleteKey(
        bookmark: RemoteBookmark,
        key: String,
        notFoundURI: FileURI,
        extraHeaders: [String: String] = [:],
        identityMismatchURI: FileURI? = nil
    ) async throws {
        let request = try s3SignedRequest(
            bookmark: bookmark,
            method: "DELETE",
            objectKey: key,
            extraHeaders: extraHeaders
        )
        let (_, response) = try await performData(for: request, bookmark: bookmark)
        if let identityMismatchURI, let status = (response as? HTTPURLResponse)?.statusCode,
           status == 412 || status == 409 {
            throw VFSError.identityMismatch(identityMismatchURI)
        }
        try validateHTTP(response, allowed: [200, 204], uri: notFoundURI)
    }

    /// Deletes exactly one exact object key (no trailing slash), never a same-named prefix.
    private func s3Delete(bookmark: RemoteBookmark, uri: FileURI) async throws {
        let key = s3Key(from: uri)
        guard !key.isEmpty else {
            throw VFSError.unsupportedOperation("不能删除对象存储根目录。")
        }
        if key.hasSuffix("/") {
            // Folder prefix: list every key under `foo/` recursively (no delimiter) and delete
            // those keys plus the `foo/` marker. The plain object `foo` is never in this set.
            let listedKeys = try await s3ListAllKeys(bookmark: bookmark, prefix: key, uri: uri)
            var deleteKeys = Set(listedKeys.filter { $0.hasPrefix(key) })
            deleteKeys.insert(key)
            for deleteKey in Self.s3DeletionOrder(deleteKeys, marker: key) {
                try Task.checkCancellation()
                try await s3DeleteKey(bookmark: bookmark, key: deleteKey, notFoundURI: uri)
            }
        } else {
            try await s3DeleteKey(bookmark: bookmark, key: key, notFoundURI: uri)
        }
    }

    /// `rmdir` for an S3 folder prefix (R2-01). Lists every key under the prefix without a
    /// delimiter; any key other than the exact `<prefix>/` folder marker means the directory is
    /// not empty and nothing is deleted. When only the marker remains, only that exact key is
    /// removed — the same-named object `foo` (without `/`) is never touched.
    private func s3RemoveEmptyDirectory(bookmark: RemoteBookmark, uri: FileURI) async throws {
        let key = s3Key(from: uri)
        guard !key.isEmpty else {
            throw VFSError.unsupportedOperation("不能删除对象存储根目录。")
        }
        let prefix: String
        if key.hasSuffix("/") {
            prefix = key
        } else {
            // A non-slash path addresses the object `foo`. Only proceed when metadata confirms it
            // is a folder; a regular object (same-named `foo`) is never removed by `rmdir`.
            let meta = try await metadata(for: uri)
            guard meta.kind.isDirectoryLike else {
                throw VFSError.notADirectory(uri)
            }
            prefix = key + "/"
        }
        let listedKeys = try await s3ListAllKeys(bookmark: bookmark, prefix: prefix, uri: uri)
        let nonMarkerKeys = listedKeys.filter { $0 != prefix }
        guard nonMarkerKeys.isEmpty else {
            throw VFSError.ioError("目录非空")
        }
        guard listedKeys.contains(prefix) else {
            // No folder marker object exists: there is no directory to remove.
            throw VFSError.notFound(uri)
        }
        try await s3DeleteKey(bookmark: bookmark, key: prefix, notFoundURI: uri)
    }

    /// Sorts keys so nested children are removed before the folder marker.
    private static func s3DeletionOrder(_ keys: Set<String>, marker: String) -> [String] {
        keys.sorted { lhs, rhs in
            if lhs == marker { return false }
            if rhs == marker { return true }
            return lhs < rhs
        }
    }

    /// Moves an S3 object or folder prefix. `exclusive` adds `If-None-Match: *` to every
    /// server-side copy so an existing destination is never overwritten (R3-03).
    ///
    /// A failure after objects were already copied (or after source deletes began) is reported as
    /// a structured `S3PrefixMovePartialError` (R3-11): the provider never silently rolls back
    /// committed destination copies during the delete phase, and during the copy phase it rolls
    /// back only what it copied and reports any rollback leftovers.
    private func s3Move(
        bookmark: RemoteBookmark,
        from source: FileURI,
        to destination: FileURI,
        exclusive: Bool = false
    ) async throws {
        let sourceKey = s3Key(from: source)
        guard !sourceKey.isEmpty else {
            throw VFSError.unsupportedOperation("不能移动对象存储根目录。")
        }
        if sourceKey.hasSuffix("/") {
            try await s3MovePrefix(
                bookmark: bookmark,
                sourcePrefix: sourceKey,
                destination: destination,
                sourceURI: source,
                exclusive: exclusive
            )
            return
        }
        // Object move: server-side copy of the exact key, then delete the exact key.
        var destinationKey = s3Key(from: destination)
        guard !destinationKey.isEmpty else {
            throw VFSError.unsupportedOperation("不能将对象移动到对象存储根目录。")
        }
        if destinationKey.hasSuffix("/") {
            let leaf = sourceKey.split(separator: "/").last.map(String.init) ?? sourceKey
            destinationKey += leaf
        }
        if destinationKey == sourceKey { return }
        let sourceHost = source.host ?? destination.host ?? ""
        let destinationHost = destination.host ?? source.host ?? ""
        let sourceRecordURI = FileURI.remote(scheme: .s3, host: sourceHost, path: "/" + sourceKey)
        let destinationRecordURI = FileURI.remote(scheme: .s3, host: destinationHost, path: "/" + destinationKey)
        // R6-02: independently resolve the source object's strong ETag BEFORE CopyObject (HEAD,
        // with metadata fallback). Never use the CopyObject target ETag as the source version.
        let resolvedSourceETag = try await s3ResolveSourceETag(
            bookmark: bookmark,
            key: sourceKey,
            uri: source
        )
        guard let sourceETag = resolvedSourceETag else {
            throw S3PrefixMovePartialError(
                sourcePrefix: source,
                destinationPrefix: destination,
                copiedObjects: [],
                deletedSourceObjects: [],
                underlyingDescription: "无法获取源对象「\(sourceKey)」的强 ETag，已拒绝移动并保留源对象"
            )
        }
        // Copy with `x-amz-copy-source-if-match: <sourceETag>` so a source changed before/during
        // the server-side copy is rejected (412 -> identityMismatch) instead of copying an
        // unexpected version. CopyObject's returned ETag describes the DESTINATION copy only.
        let copyResult = try await s3CopyObject(
            bookmark: bookmark,
            sourceKey: sourceKey,
            destinationKey: destinationKey,
            notFoundURI: source,
            exclusive: exclusive,
            conflictURI: destinationRecordURI,
            copySourceIfMatch: sourceETag
        )
        let copiedETag = Self.s3NormalizedETag(copyResult.etag)
        let record = S3ObjectMoveRecord(
            source: sourceRecordURI,
            destination: destinationRecordURI,
            destinationIdentityToken: copiedETag.map { "s3:\($0)" }
        )
        // R5-02/R6-02: source DELETE is constrained by the independent source ETag. A 412 means
        // another client changed the source after the copy; the new source is preserved.
        do {
            try await s3DeleteKeyIfMatches(
                bookmark: bookmark,
                key: sourceKey,
                expectedETag: sourceETag,
                notFoundURI: source,
                mismatchURI: sourceRecordURI
            )
        } catch {
            // R4-01/R5-02: distinguish a definite rejection (source still exists, including 412
            // version-change) from an unknown DELETE result (server may already have deleted it).
            let kind = error.remoteMutationFailureKind
            if case .confirmedAbsent = kind {
                // The source is confirmed gone and the destination copy exists: the move completed.
                return
            }
            let uncertain: [FileURI] = (kind == .uncertain) ? [sourceRecordURI] : []
            let description: String
            if let vfs = error as? VFSError, case .identityMismatch = vfs {
                description = "源对象在复制后被其他客户端修改（If-Match 412），已保留新版源对象，移动未完成"
            } else {
                description = Self.describePartialError(error)
            }
            throw S3PrefixMovePartialError(
                sourcePrefix: source,
                destinationPrefix: destination,
                copiedObjects: [record],
                deletedSourceObjects: [],
                underlyingDescription: description,
                uncertainSourceObjects: uncertain,
                sourceVersions: [sourceRecordURI: S3ExpectedSourceVersion(size: nil, strongIdentity: "s3:\(sourceETag)", modifiedAt: nil)]
            )
        }
    }

    /// Folder move: recursively copy every object under `foo/` to `bar/` preserving relative keys,
    /// then delete only the keys under the old prefix. A same-named object `foo` is never touched.
    ///
    /// Partial failures are reported as `S3PrefixMovePartialError` (R3-11):
    /// - Copy phase: roll back every destination object copied so far. If the rollback fully
    ///   succeeds the original error is rethrown; leftover destination copies are reported in
    ///   `copiedObjects` with `deletedSourceObjects: []` and the source untouched.
    /// - Delete phase: source keys already deleted are listed in `deletedSourceObjects`, every
    ///   copied object in `copiedObjects`, and destination copies are NOT rolled back (the
    ///   caller compensates from the structured report).
    private func s3MovePrefix(
        bookmark: RemoteBookmark,
        sourcePrefix: String,
        destination: FileURI,
        sourceURI: FileURI,
        exclusive: Bool = false
    ) async throws {
        let destinationPrefix = s3FolderPrefix(from: destination)
        guard !destinationPrefix.isEmpty else {
            throw VFSError.unsupportedOperation("不能将对象存储目录移动到根目录。")
        }
        if destinationPrefix == sourcePrefix { return }
        let sourceHost = sourceURI.host ?? destination.host ?? ""
        let destinationHost = destination.host ?? sourceURI.host ?? ""
        let sourceErrorURI = FileURI.remote(scheme: .s3, host: sourceHost, path: "/" + sourcePrefix)
        let destinationErrorURI = FileURI.remote(scheme: .s3, host: destinationHost, path: "/" + destinationPrefix)
        let listedObjects = try await s3ListAllObjects(bookmark: bookmark, prefix: sourcePrefix, uri: sourceURI)
        let sourceKeys = listedObjects.map(\.key)
        var listedETags: [String: String] = [:]
        for object in listedObjects where object.key.hasPrefix(sourcePrefix) {
            if let etag = Self.s3NormalizedETag(object.etag) {
                listedETags[object.key] = etag
            }
        }
        // R6-02: resolve an independent strong SOURCE ETag for every listed object before any
        // copy. Prefer the list ETag; when missing, issue HEAD (metadata fallback inside
        // `s3ResolveSourceETag`). NEVER fall back to a CopyObject target ETag. If any source ETag
        // cannot be obtained, preserve all sources and report before copying anything.
        var sourceETags = listedETags
        for object in listedObjects where object.key.hasPrefix(sourcePrefix) && sourceETags[object.key] == nil {
            let sourceRecordURI = FileURI.remote(scheme: .s3, host: sourceHost, path: "/" + object.key)
            do {
                guard let etag = try await s3ResolveSourceETag(
                    bookmark: bookmark,
                    key: object.key,
                    uri: sourceRecordURI
                ) else {
                    throw S3PrefixMovePartialError(
                        sourcePrefix: sourceErrorURI,
                        destinationPrefix: destinationErrorURI,
                        copiedObjects: [],
                        deletedSourceObjects: [],
                        underlyingDescription: "无法获取源对象「\(object.key)」的强 ETag，已拒绝移动并保留全部源对象"
                    )
                }
                sourceETags[object.key] = etag
            } catch let partial as S3PrefixMovePartialError {
                throw partial
            } catch let vfs as VFSError {
                if case .notFound = vfs { throw vfs }
                throw S3PrefixMovePartialError(
                    sourcePrefix: sourceErrorURI,
                    destinationPrefix: destinationErrorURI,
                    copiedObjects: [],
                    deletedSourceObjects: [],
                    underlyingDescription: "无法获取源对象「\(object.key)」的强 ETag（\(vfs.localizedDescription)），已保留全部源对象"
                )
            } catch {
                throw S3PrefixMovePartialError(
                    sourcePrefix: sourceErrorURI,
                    destinationPrefix: destinationErrorURI,
                    copiedObjects: [],
                    deletedSourceObjects: [],
                    underlyingDescription: "无法获取源对象「\(object.key)」的强 ETag（\(error.localizedDescription)），已保留全部源对象"
                )
            }
        }
        var sourceVersions: [FileURI: S3ExpectedSourceVersion] = [:]
        for object in listedObjects where object.key.hasPrefix(sourcePrefix) {
            let sourceRecordURI = FileURI.remote(scheme: .s3, host: sourceHost, path: "/" + object.key)
            sourceVersions[sourceRecordURI] = S3ExpectedSourceVersion(
                size: object.size,
                strongIdentity: sourceETags[object.key].map { "s3:\($0)" },
                modifiedAt: object.modifiedAt
            )
        }
        var copiedRecords: [S3ObjectMoveRecord] = []
        do {
            for key in sourceKeys where key.hasPrefix(sourcePrefix) {
                try Task.checkCancellation()
                guard let sourceETag = sourceETags[key] else {
                    throw S3PrefixMovePartialError(
                        sourcePrefix: sourceErrorURI,
                        destinationPrefix: destinationErrorURI,
                        copiedObjects: copiedRecords,
                        deletedSourceObjects: [],
                        underlyingDescription: "源对象「\(key)」缺少独立的强 ETag，已保留源对象"
                    )
                }
                let relative = String(key.dropFirst(sourcePrefix.count))
                let destinationKey = destinationPrefix + relative
                let destinationRecordURI = FileURI.remote(scheme: .s3, host: destinationHost, path: "/" + destinationKey)
                // Constrain CopyObject to the source version resolved before the copy; a source
                // modified before/during copy returns 412 -> identityMismatch. The CopyObject
                // result ETag describes the DESTINATION copy only (R6-02).
                let copyResult = try await s3CopyObject(
                    bookmark: bookmark,
                    sourceKey: key,
                    destinationKey: destinationKey,
                    notFoundURI: sourceURI,
                    exclusive: exclusive,
                    // A racing target under the destination prefix is reported against the folder
                    // the caller asked to move to (consistent with the pre-copy probe), while 412
                    // classification probes this exact member destination object (R7-02).
                    conflictURI: destinationErrorURI,
                    copySourceIfMatch: sourceETag,
                    targetProbeURI: destinationRecordURI
                )
                let copiedETag = Self.s3NormalizedETag(copyResult.etag)
                let sourceRecordURI = FileURI.remote(scheme: .s3, host: sourceHost, path: "/" + key)
                copiedRecords.append(S3ObjectMoveRecord(
                    source: sourceRecordURI,
                    destination: destinationRecordURI,
                    destinationIdentityToken: copiedETag.map { "s3:\($0)" }
                ))
            }
        } catch {
            // Roll back anything copied so far; the source prefix is left untouched. Track
            // destination copies that could not be removed so the caller can finish the cleanup.
            var remainingCopied: [S3ObjectMoveRecord] = []
            for record in copiedRecords {
                // R5-01 rule B: rollback may only remove a destination copy it can prove is still
                // the version this task copied. Without a strong target token, leave it for the
                // caller to report instead of blind-deleting by path.
                guard let destinationToken = record.destinationIdentityToken, destinationToken.hasPrefix("s3:") else {
                    remainingCopied.append(record)
                    continue
                }
                let expectedETag = String(destinationToken.dropFirst(3))
                do {
                    try await s3DeleteKeyIfMatches(
                        bookmark: bookmark,
                        key: s3Key(from: record.destination),
                        expectedETag: expectedETag,
                        notFoundURI: destinationErrorURI,
                        mismatchURI: record.destination
                    )
                } catch let rollbackError as VFSError {
                    if case .notFound = rollbackError { continue }
                    remainingCopied.append(record)
                } catch {
                    remainingCopied.append(record)
                }
            }
            if remainingCopied.isEmpty {
                throw error
            }
            throw S3PrefixMovePartialError(
                sourcePrefix: sourceErrorURI,
                destinationPrefix: destinationErrorURI,
                copiedObjects: remainingCopied,
                deletedSourceObjects: [],
                underlyingDescription: Self.describePartialError(error)
            )
        }
        let listedKeySet = Set(sourceKeys.filter { $0.hasPrefix(sourcePrefix) })
        var deleteKeys = listedKeySet
        deleteKeys.insert(sourcePrefix)
        var deletedSource: [FileURI] = []
        for deleteKey in Self.s3DeletionOrder(deleteKeys, marker: sourcePrefix) {
            // A folder marker that was not present in the source listing does not exist as an
            // object; never send an unconditional DELETE for an object we did not list/copy (R5-02).
            if deleteKey == sourcePrefix, !listedKeySet.contains(deleteKey) {
                continue
            }
            let deleteURI = FileURI.remote(scheme: .s3, host: sourceHost, path: "/" + deleteKey)
            if Task.isCancelled {
                // Cancellation before DELETE is sent: the source is definitely still present.
                throw S3PrefixMovePartialError(
                    sourcePrefix: sourceErrorURI,
                    destinationPrefix: destinationErrorURI,
                    copiedObjects: copiedRecords,
                    deletedSourceObjects: deletedSource,
                    underlyingDescription: "操作已取消",
                    sourceVersions: sourceVersions
                )
            }
            // R5-02/R6-02: no independent strong source ETag -> never issue an unconditional
            // DELETE (and never substitute a CopyObject target ETag).
            guard let expectedETag = sourceETags[deleteKey] else {
                throw S3PrefixMovePartialError(
                    sourcePrefix: sourceErrorURI,
                    destinationPrefix: destinationErrorURI,
                    copiedObjects: copiedRecords,
                    deletedSourceObjects: deletedSource,
                    underlyingDescription: "源对象「\(deleteKey)」缺少强 ETag，已拒绝无条件删除并保留源对象",
                    sourceVersions: sourceVersions
                )
            }
            do {
                try await s3DeleteKeyIfMatches(
                    bookmark: bookmark,
                    key: deleteKey,
                    expectedETag: expectedETag,
                    notFoundURI: sourceURI,
                    mismatchURI: deleteURI
                )
                deletedSource.append(deleteURI)
            } catch {
                // R4-01: only a definite server rejection (4xx/412) means the source still exists.
                // Network/timeout/5xx/ambiguous results are "uncertain": the server may already
                // have deleted the source, so the destination copy must NOT be blindly removed.
                let kind = error.remoteMutationFailureKind
                if case .confirmedAbsent = kind {
                    // 404 means the source key is confirmed absent; continue deleting the rest.
                    deletedSource.append(deleteURI)
                    continue
                }
                let uncertain: [FileURI] = (kind == .uncertain) ? [deleteURI] : []
                let description: String
                if let vfs = error as? VFSError, case .identityMismatch = vfs {
                    description = "源对象在复制后被其他客户端修改（If-Match 412），已保留新版源对象，移动未完成"
                } else {
                    description = Self.describePartialError(error)
                }
                throw S3PrefixMovePartialError(
                    sourcePrefix: sourceErrorURI,
                    destinationPrefix: destinationErrorURI,
                    copiedObjects: copiedRecords,
                    deletedSourceObjects: deletedSource,
                    underlyingDescription: description,
                    uncertainSourceObjects: uncertain,
                    sourceVersions: sourceVersions
                )
            }
        }
    }

    /// Human-readable description of an underlying error for structured partial-failure reports.
    private static func describePartialError(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription, !description.isEmpty {
            return description
        }
        if error is CancellationError {
            return "操作已取消"
        }
        return error.localizedDescription
    }

    // MARK: - SMB macOS Volume Integration

    /// Maps a share-relative SMB path to its local `<volumes>/<share>/<path>` mount URL using the
    /// bookmark's normalized share/base path helpers (`smbShareName`, `smbRelativeBasePath`).
    ///
    /// R2-05: runtime mapping NEVER strips a leading share-name segment. A VFS path is always
    /// relative to the share root, so `/` maps to `<volumes>/<share>`, `/Public/report.txt` maps to
    /// `<volumes>/<share>/Public/report.txt` (a legitimate subfolder literally named like the
    /// share), and `/media/x` maps to `<volumes>/<share>/media/x`. Legacy bookmarks whose basePath
    /// embedded the share are migrated once by `RemoteBookmarkStore` (`normalizedForStorage`); the
    /// model's `smbMountedURL(remotePath:volumesDirectory:)` maps the raw path without stripping.
    static func smbMountedURL(
        for bookmark: RemoteBookmark,
        remotePath: String,
        volumesDirectory: URL = URL(fileURLWithPath: "/Volumes")
    ) -> URL? {
        guard bookmark.protocolType == .smb else { return nil }
        return bookmark.smbMountedURL(remotePath: remotePath, volumesDirectory: volumesDirectory)
    }

    /// True when `directory` is the real macOS `/Volumes` mount root. Only then may a missing
    /// candidate mount trigger an automatic `smb://` mount; injected test/custom directories must
    /// never launch a real mount attempt or wait for one.
    private static func isSystemVolumesDirectory(_ directory: URL) -> Bool {
        directory.standardizedFileURL.path == URL(fileURLWithPath: "/Volumes").standardizedFileURL.path
    }

    private func resolveMountedSMBURL(bookmark: RemoteBookmark, remotePath: String) async throws -> URL {
        let volumesDirectory = smbVolumesDirectory
        guard let shareName = bookmark.smbShareName, !shareName.isEmpty,
              let candidateMount = Self.smbMountedURL(for: bookmark, remotePath: "/", volumesDirectory: volumesDirectory),
              let targetURL = Self.smbMountedURL(for: bookmark, remotePath: remotePath, volumesDirectory: volumesDirectory) else {
            throw VFSError.remoteError("SMB 共享名称无效或未配置共享名，无法定位 /Volumes 下的挂载点")
        }
        if !FileManager.default.fileExists(atPath: candidateMount.path),
           Self.isSystemVolumesDirectory(volumesDirectory) {
            // Attempt automatic mount via macOS mount_smbfs if credentials exist, or NSWorkspace smb:// open.
            let password = secret(for: bookmark) ?? ""
            let userPart: String
            if !bookmark.username.isEmpty {
                let u = bookmark.username.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? bookmark.username
                let p = password.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? password
                userPart = password.isEmpty ? "\(u)@" : "\(u):\(p)@"
            } else {
                userPart = ""
            }
            let encodedShare = shareName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? shareName
            if let smbURL = URL(string: "smb://\(userPart)\(bookmark.host)/\(encodedShare)") {
                _ = await MainActor.run {
                    NSWorkspace.shared.open(smbURL)
                }
                // Wait briefly for macOS NetFS mount to appear.
                for _ in 0..<20 {
                    if FileManager.default.fileExists(atPath: candidateMount.path) { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
        }

        guard FileManager.default.fileExists(atPath: candidateMount.path) else {
            throw VFSError.remoteError("SMB 共享挂载点「\(candidateMount.path)」尚未挂载，请确认服务器可达并已完成系统挂载授权")
        }
        return targetURL
    }

    private func smbListDirectory(bookmark: RemoteBookmark, uri: FileURI, options: ListOptions) async throws -> [FileItem] {
        let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
        let localProvider = LocalFileProvider()
        var results: [FileItem] = []
        for try await batch in localProvider.listDirectory(at: FileURI.fileURL(mountedURL), options: options) {
            for item in batch {
                let remappedURI = uri.appendingPathComponent(item.name, isDirectory: item.isDirectory)
                results.append(remapItem(item, to: remappedURI))
            }
        }
        return results
    }

    private func remapItem(_ item: FileItem, to uri: FileURI) -> FileItem {
        FileItem(
            uri: uri,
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
            fileIdentityStrength: item.fileIdentityStrength
        )
    }

    /// Validates an HTTP response against the accepted status codes for `uri`.
    ///
    /// 401/403 surface as `VFSError.authenticationRequired`, 404 as `VFSError.notFound(uri)` so
    /// `probeItem` can return `nil` ONLY for genuine absence, and everything else (5xx, unexpected
    /// 2xx/3xx, timeouts mapped earlier) surfaces as `VFSError.remoteError`.
    private func validateHTTP(_ response: URLResponse, allowed: Set<Int>, uri: FileURI) throws {
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.remoteError("服务器返回了无效响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VFSError.authenticationRequired("HTTP \(http.statusCode) 认证失败或无权限")
        }
        if http.statusCode == 404 {
            throw VFSError.notFound(uri)
        }
        guard allowed.contains(http.statusCode) else {
            throw VFSError.remoteError("远端服务返回错误状态码：HTTP \(http.statusCode)（\(uri.displayPath)）")
        }
    }
}

// MARK: - AWS Signature V4 Signer (Pure CryptoKit)

enum AWSSigV4Signer {
    static let s3Allowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    static func sign(
        request: inout URLRequest,
        accessKey: String,
        secretKey: String,
        region: String,
        service: String,
        payload: Data,
        date: Date = Date()
    ) {
        sign(
            request: &request,
            accessKey: accessKey,
            secretKey: secretKey,
            region: region,
            service: service,
            payloadHash: sha256Hex(payload),
            date: date
        )
    }

    /// Signs a request whose payload is streamed from disk: the caller supplies the hex SHA-256 of
    /// the file body (see `sha256HexOfFile(at:)`) so the payload never has to be loaded into memory.
    static func sign(
        request: inout URLRequest,
        accessKey: String,
        secretKey: String,
        region: String,
        service: String,
        payloadHash: String,
        date: Date = Date()
    ) {
        guard let url = request.url, let host = url.host else { return }
        let hostHeader = url.port.map { "\(host):\($0)" } ?? host

        let isoFormatter = DateFormatter()
        isoFormatter.locale = Locale(identifier: "en_US_POSIX")
        isoFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        isoFormatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = isoFormatter.string(from: date)
        let dateStamp = String(amzDate.prefix(8))

        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        let allHeaders = (request.allHTTPHeaderFields ?? [:]).reduce(into: [String: String]()) { acc, pair in
            acc[pair.key.lowercased()] = pair.value.trimmingCharacters(in: .whitespaces)
        }
        let sortedHeaderKeys = allHeaders.keys.sorted()
        let canonicalHeaders = sortedHeaderKeys.map { "\($0):\(allHeaders[$0]!)\n" }.joined()
        let signedHeaders = sortedHeaderKeys.joined(separator: ";")

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let canonicalURI = (comps?.percentEncodedPath.isEmpty == false) ? comps!.percentEncodedPath : "/"
        let canonicalQuery = (comps?.queryItems ?? [])
            .sorted { $0.name < $1.name }
            .map { item in
                let k = item.name.addingPercentEncoding(withAllowedCharacters: s3Allowed) ?? item.name
                let v = (item.value ?? "").addingPercentEncoding(withAllowedCharacters: s3Allowed) ?? ""
                return "\(k)=\(v)"
            }
            .joined(separator: "&")

        let method = request.httpMethod ?? "GET"
        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQuery,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8))
        ].joined(separator: "\n")

        let kDate = hmacSHA256(key: Data("AWS4\(secretKey)".utf8), message: Data(dateStamp.utf8))
        let kRegion = hmacSHA256(key: kDate, message: Data(region.utf8))
        let kService = hmacSHA256(key: kRegion, message: Data(service.utf8))
        let kSigning = hmacSHA256(key: kService, message: Data("aws4_request".utf8))
        let signature = hmacSHA256(key: kSigning, message: Data(stringToSign.utf8))
            .map { String(format: "%02x", $0) }.joined()

        let authHeader = "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
    }

    /// Computes the hex SHA-256 of a file by streaming it in fixed-size chunks (never loads the
    /// whole file into memory). Used for streamed S3 uploads and testable directly.
    static func sha256HexOfFile(at url: URL, chunkSize: Int = 1024 * 1024) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let effectiveChunkSize = max(1, chunkSize)
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: effectiveChunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmacSHA256(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }
}

// MARK: - XML Parsers for WebDAV PROPFIND & S3 ListObjectsV2

/// Parses a WebDAV `207 Multi-Status` PROPFIND body into child `FileItem`s.
///
/// `parse(data:parentURI:)` is `throws`: truncated or invalid XML surfaces as
/// `VFSError.remoteError` instead of silently returning zero children.
final class WebDAVResponseParser: NSObject, XMLParserDelegate {
    private let parentURI: FileURI
    private var items: [FileItem] = []

    private var inResponse = false
    private var buffer = ""
    private var href = ""
    private var isCollection = false
    private var contentLength: Int64?
    private var lastModified: Date?
    private var etag: String?

    private let rfc1123Formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    private init(parentURI: FileURI) {
        self.parentURI = parentURI
    }

    static func parse(data: Data, parentURI: FileURI) throws -> [FileItem] {
        let delegate = WebDAVResponseParser(parentURI: parentURI)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil else {
            let reason = parser.parserError?.localizedDescription ?? "XML 格式无效"
            throw VFSError.remoteError("WebDAV PROPFIND 响应 XML 解析失败：\(reason)")
        }
        return delegate.items
    }

    private func localName(_ element: String) -> String {
        if let colon = element.lastIndex(of: ":") {
            return String(element[element.index(after: colon)...]).lowercased()
        }
        return element.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        buffer = ""
        if name == "response" {
            inResponse = true
            href = ""
            isCollection = false
            contentLength = nil
            lastModified = nil
            etag = nil
        } else if name == "collection" && inResponse {
            isCollection = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if inResponse {
            switch name {
            case "href":
                // Multi-propstat responses may repeat `href`; keep the first non-empty value.
                if href.isEmpty { href = text }
            case "getcontentlength":
                // A 404 propstat often echoes requested properties as empty elements; never let it
                // erase a value already read from a 200 propstat.
                if let parsed = Int64(text) { contentLength = parsed }
            case "getlastmodified":
                if let parsed = rfc1123Formatter.date(from: text) { lastModified = parsed }
            case "getetag":
                if !text.isEmpty { etag = text }
            case "response":
                finalizeResponse()
                inResponse = false
            default:
                break
            }
        }
        buffer = ""
    }

    private func finalizeResponse() {
        let rawPath: String
        if let url = URL(string: href), url.scheme != nil {
            rawPath = url.path
        } else {
            rawPath = href.removingPercentEncoding ?? href
        }
        var cleanPath = rawPath
        while cleanPath.count > 1 && cleanPath.hasSuffix("/") { cleanPath.removeLast() }
        var parentClean = parentURI.path
        while parentClean.count > 1 && parentClean.hasSuffix("/") { parentClean.removeLast() }
        if cleanPath == parentClean || cleanPath.isEmpty { return }

        let name = (cleanPath as NSString).lastPathComponent
        guard !name.isEmpty else { return }
        let childURI = parentURI.appendingPathComponent(name, isDirectory: isCollection)
        let kind: FileKind = isCollection ? .folder : (FileURI.isArchiveFilename(name) ? .archive : .regularFile)
        // R2-03 identity: prefer the strong/weak ETag the server returned; otherwise fall back to
        // last-modified + size. `nil` only when the server supplied none of them.
        let identity: String?
        let identityStrength: FileIdentityStrength
        if let etag, !etag.isEmpty {
            identity = "webdav:\(etag)"
            identityStrength = .strong
        } else if lastModified != nil || contentLength != nil {
            let mtime = lastModified.map { String($0.timeIntervalSince1970) } ?? "-1"
            let size = contentLength.map(String.init) ?? "-1"
            identity = "webdav:\(mtime):\(size)"
            identityStrength = .weak
        } else {
            identity = nil
            identityStrength = .unknown
        }

        items.append(FileItem(
            uri: childURI,
            name: name,
            kind: kind,
            size: isCollection ? nil : contentLength,
            modifiedAt: lastModified,
            typeDescription: isCollection ? "WebDAV 文件夹" : "WebDAV 文件",
            isHidden: name.hasPrefix("."),
            isWritable: true,
            fileIdentity: identity,
            fileIdentityStrength: identityStrength
        ))
    }
}

// MARK: WebDAV Multi-Status (207) write/delete/move validation

/// One top-level `<response>` from a WebDAV `207 Multi-Status` body: its `<href>`, its top-level
/// `<status>` (when strictly parseable), every nested `<propstat><status>` (when strictly
/// parseable; `nil` for an unparsable status element), whether any `<status>` element existed but
/// could not be parsed as an HTTP status, and whether any `<propstat>` block ended without a valid
/// HTTP status (`hasMissingPropstatStatus`).
///
/// Mutation operations (PUT / MOVE / DELETE / MKCOL) require every response to carry at least one
/// valid status, every propstat block to carry a valid status, no unparsable status, and every
/// collected status to be 2xx (R2-07 / R3-09). PROPFIND uses `WebDAVResponseParser` instead.
struct WebDAVMultiStatusEntry: Sendable, Equatable {
    let href: String
    let topLevelStatus: Int?
    let propstatStatuses: [Int?]
    let hasUnparsableStatus: Bool
    /// True when at least one `<propstat>` block in this response had no valid HTTP status (either
    /// no `<status>` element at all, or only an unparsable one). R3-09: such a response is invalid
    /// even when another propstat or the top-level status reports 2xx.
    let hasMissingPropstatStatus: Bool

    init(
        href: String,
        topLevelStatus: Int?,
        propstatStatuses: [Int?],
        hasUnparsableStatus: Bool,
        hasMissingPropstatStatus: Bool = false
    ) {
        self.href = href
        self.topLevelStatus = topLevelStatus
        self.propstatStatuses = propstatStatuses
        self.hasUnparsableStatus = hasUnparsableStatus
        self.hasMissingPropstatStatus = hasMissingPropstatStatus
    }

    /// All parseable HTTP status codes collected for this response, in document order.
    var collectedStatuses: [Int] {
        var statuses: [Int] = []
        if let topLevelStatus { statuses.append(topLevelStatus) }
        statuses.append(contentsOf: propstatStatuses.compactMap { $0 })
        return statuses
    }
}

/// Parses every top-level `<response>` of a WebDAV `207 Multi-Status` response, collecting BOTH
/// its top-level `<status>` and all nested `<propstat><status>` entries. Unlike a PROPFIND item
/// parser, this never skips a response that lacks a top-level status: such responses are surfaced
/// so the mutation validator can reject them.
///
/// R3-09: statuses are parsed strictly (`HTTP/<version> <1xx-5xx> [reason]`) so arbitrary text
/// containing three digits (e.g. `operation 200 completed`) can never be mistaken for a success
/// code, and every `<propstat>` block is inspected at `</propstat>` so a missing nested status is
/// reported instead of being silently ignored.
final class WebDAVMultiStatusParser: NSObject, XMLParserDelegate {
    private var entries: [WebDAVMultiStatusEntry] = []
    private var inResponse = false
    private var propstatDepth = 0
    private var currentHref = ""
    private var topLevelStatuses: [Int?] = []
    private var propstatStatuses: [Int?] = []
    private var hasUnparsableStatus = false
    private var hasMissingPropstatStatus = false
    private var currentPropstatHadValidStatus = false
    private var buffer = ""

    static func parse(data: Data) throws -> [WebDAVMultiStatusEntry] {
        guard !data.isEmpty else {
            throw VFSError.remoteError("WebDAV Multi-Status 响应解析失败：响应体为空")
        }
        let delegate = WebDAVMultiStatusParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil else {
            let reason = parser.parserError?.localizedDescription ?? "XML 格式无效"
            throw VFSError.remoteError("WebDAV Multi-Status 响应解析失败：\(reason)")
        }
        return delegate.entries
    }

    private func localName(_ element: String) -> String {
        if let colon = element.lastIndex(of: ":") {
            return String(element[element.index(after: colon)...]).lowercased()
        }
        return element.lowercased()
    }

    /// Strict HTTP status pattern (R3-09): the whole `<status>` text must be an HTTP status line
    /// `HTTP/<version> <1xx–5xx>[ <reason>]`; arbitrary 3-digit substrings are rejected.
    private static let statusPattern = try! NSRegularExpression(
        pattern: #"^\s*HTTP/\d+(?:\.\d+)?\s+([1-5]\d{2})(?:\s+.*)?$"#
    )

    /// Extracts the numeric HTTP status from a `<status>` such as `HTTP/1.1 423 Locked`. Returns
    /// `nil` for anything that is not a full, strictly formatted HTTP status line.
    static func statusCode(from text: String) -> Int? {
        let fullRange = NSRange(text.startIndex..., in: text)
        guard let match = statusPattern.firstMatch(in: text, options: [], range: fullRange),
              match.range == fullRange,
              let codeRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[codeRange])
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        buffer = ""
        switch name {
        case "response":
            inResponse = true
            propstatDepth = 0
            currentHref = ""
            topLevelStatuses = []
            propstatStatuses = []
            hasUnparsableStatus = false
            hasMissingPropstatStatus = false
            currentPropstatHadValidStatus = false
        case "propstat":
            if inResponse {
                propstatDepth += 1
                currentPropstatHadValidStatus = false
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if inResponse {
            switch name {
            case "href" where propstatDepth == 0:
                if currentHref.isEmpty { currentHref = text }
            case "status":
                let parsed = Self.statusCode(from: text)
                if parsed == nil { hasUnparsableStatus = true }
                if propstatDepth > 0 {
                    propstatStatuses.append(parsed)
                    if parsed != nil { currentPropstatHadValidStatus = true }
                } else {
                    topLevelStatuses.append(parsed)
                }
            case "propstat":
                // R3-09: leaving a propstat without any valid status marks the response as
                // missing a status, even if another propstat/top-level status is 2xx.
                if propstatDepth > 0 && !currentPropstatHadValidStatus {
                    hasMissingPropstatStatus = true
                }
                propstatDepth = max(0, propstatDepth - 1)
            case "response":
                // Non-standard extra top-level `<status>` elements are validated alongside the
                // propstat statuses so no reported failure can be hidden.
                var nested = propstatStatuses
                if topLevelStatuses.count > 1 {
                    nested.append(contentsOf: topLevelStatuses.dropFirst())
                }
                entries.append(WebDAVMultiStatusEntry(
                    href: currentHref,
                    topLevelStatus: topLevelStatuses.first ?? nil,
                    propstatStatuses: nested,
                    hasUnparsableStatus: hasUnparsableStatus,
                    hasMissingPropstatStatus: hasMissingPropstatStatus
                ))
                inResponse = false
                propstatDepth = 0
                currentPropstatHadValidStatus = false
            default:
                break
            }
        }
        buffer = ""
    }
}

// MARK: - S3 CopyObject result validation

/// Validated `CopyObject` response body. Only produced for a well-formed `<CopyObjectResult>`.
struct S3CopyObjectResult: Sendable, Equatable {
    let etag: String?
}

/// Strictly validates an S3 `CopyObject` HTTP 200 body (R2-06).
///
/// A `200 OK` from S3 does not guarantee the server-side copy succeeded: failures can be reported
/// as an `<Error>` document in the body. The response is accepted only when it is well-formed XML
/// whose root element's local name is exactly `CopyObjectResult` and which contains no `Error`
/// element at any depth. Empty bodies, non-XML, unexpected roots and `<Error>` nodes throw
/// `VFSError.remoteError("对象复制失败：…")`, so callers never delete the source key on failure.
final class S3CopyObjectResultParser: NSObject, XMLParserDelegate {
    private var rootLocalName: String?
    private var sawRoot = false
    private var elementStack: [String] = []
    private var sawError = false
    private var errorCode: String?
    private var errorMessage: String?
    private var etag: String?
    private var buffer = ""

    static func parse(data: Data) throws -> S3CopyObjectResult {
        guard !data.isEmpty else {
            throw VFSError.remoteError("对象复制失败：响应体为空")
        }
        let delegate = S3CopyObjectResultParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil else {
            let reason = parser.parserError?.localizedDescription ?? "XML 格式无效"
            throw VFSError.remoteError("对象复制失败：响应 XML 解析失败（\(reason)）")
        }
        if delegate.sawError {
            var parts: [String] = []
            if let code = delegate.errorCode, !code.isEmpty { parts.append("Code=\(code)") }
            if let message = delegate.errorMessage, !message.isEmpty { parts.append("Message=\(message)") }
            let detail = parts.isEmpty ? "" : "（\(parts.joined(separator: "，"))）"
            throw VFSError.remoteError("对象复制失败：服务器返回 <Error>\(detail)")
        }
        guard let root = delegate.rootLocalName, root == "CopyObjectResult" else {
            let actual = delegate.rootLocalName ?? "(无)"
            throw VFSError.remoteError("对象复制失败：意外的响应根元素（\(actual)），预期 CopyObjectResult")
        }
        return S3CopyObjectResult(etag: delegate.etag)
    }

    private func localName(_ element: String) -> String {
        if let colon = element.lastIndex(of: ":") {
            return String(element[element.index(after: colon)...])
        }
        return element
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        buffer = ""
        if !sawRoot {
            sawRoot = true
            rootLocalName = name
        }
        if name == "Error" {
            sawError = true
        }
        elementStack.append(name)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        // A self-closing `<Error/>` never receives characters; detect it here too.
        if name == "Error" {
            sawError = true
        }
        if elementStack.contains("Error") {
            switch name {
            case "Code":
                errorCode = text
            case "Message":
                errorMessage = text
            default:
                break
            }
        }
        // Capture the top-level `<ETag>` of a `<CopyObjectResult>` (local name only; no trimming
        // beyond surrounding whitespace).
        if name == "ETag", elementStack.count == 2, let root = rootLocalName, root == "CopyObjectResult" {
            etag = text.isEmpty ? nil : text
        }
        if !elementStack.isEmpty { elementStack.removeLast() }
        buffer = ""
    }
}

// MARK: - S3 ListObjectsV2 page model & parser

/// One `<Contents>` object from a `ListObjectsV2` page. `key` is the exact object key (no trimming).
/// `etag` is the server's ETag with surrounding whitespace and outer double quotes removed (R2-03).
struct S3ListedObject: Sendable, Equatable {
    let key: String
    let size: Int64
    let modifiedAt: Date?
    let etag: String?

    init(key: String, size: Int64, modifiedAt: Date?, etag: String? = nil) {
        self.key = key
        self.size = size
        self.modifiedAt = modifiedAt
        self.etag = etag
    }
}

/// One parsed `ListObjectsV2` page including pagination fields.
struct S3ListPage: Sendable {
    var objects: [S3ListedObject] = []
    var commonPrefixes: [String] = []
    var isTruncated: Bool = false
    var nextContinuationToken: String?
}

/// Parses one `ListObjectsV2` page, including `IsTruncated` / `NextContinuationToken`.
///
/// `Key` and `Prefix` text is kept verbatim (no whitespace trimming) so names such as `" a.txt"`,
/// `"a.txt "` and `" dir "` round-trip exactly. Malformed/truncated XML throws `VFSError.remoteError`.
final class S3ListResponseParser: NSObject, XMLParserDelegate {
    private var objects: [S3ListedObject] = []
    private var commonPrefixes: [String] = []
    private var isTruncated = false
    private var nextContinuationToken: String?

    private var inContents = false
    private var inCommonPrefixes = false
    private var buffer = ""
    private var currentKey = ""
    private var currentSize: Int64 = 0
    private var currentModified: Date?
    private var currentETag: String?

    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private let isoBasicFormatter = ISO8601DateFormatter()

    private override init() {
        super.init()
    }

    static func parse(data: Data) throws -> S3ListPage {
        let delegate = S3ListResponseParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil else {
            let reason = parser.parserError?.localizedDescription ?? "XML 格式无效"
            throw VFSError.remoteError("S3 列表响应 XML 解析失败：\(reason)")
        }
        return S3ListPage(
            objects: delegate.objects,
            commonPrefixes: delegate.commonPrefixes,
            isTruncated: delegate.isTruncated,
            nextContinuationToken: delegate.nextContinuationToken
        )
    }

    private func localName(_ element: String) -> String {
        if let colon = element.lastIndex(of: ":") {
            return String(element[element.index(after: colon)...])
        }
        return element
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        buffer = ""
        switch name {
        case "Contents":
            inContents = true
            currentKey = ""
            currentSize = 0
            currentModified = nil
            currentETag = nil
        case "CommonPrefixes":
            inCommonPrefixes = true
            currentKey = ""
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)
        if inContents {
            switch name {
            case "Key":
                // Exact key text: never trim whitespace from S3 object keys.
                currentKey = buffer
            case "Size":
                currentSize = Int64(buffer.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            case "LastModified":
                let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                currentModified = isoFormatter.date(from: text) ?? isoBasicFormatter.date(from: text)
            case "ETag":
                currentETag = Self.normalizedETag(buffer)
            case "Contents":
                inContents = false
                if !currentKey.isEmpty {
                    objects.append(S3ListedObject(
                        key: currentKey,
                        size: currentSize,
                        modifiedAt: currentModified,
                        etag: currentETag
                    ))
                }
            default:
                break
            }
            buffer = ""
            return
        }
        if inCommonPrefixes {
            switch name {
            case "Prefix":
                // Exact prefix text: never trim whitespace from S3 folder prefixes.
                currentKey = buffer
            case "CommonPrefixes":
                inCommonPrefixes = false
                if !currentKey.isEmpty {
                    commonPrefixes.append(currentKey)
                }
            default:
                break
            }
            buffer = ""
            return
        }
        switch name {
        case "IsTruncated":
            isTruncated = buffer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        case "NextContinuationToken":
            let token = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            nextContinuationToken = token.isEmpty ? nil : token
        default:
            break
        }
        buffer = ""
    }

    /// Normalizes an S3 `<ETag>` value: trims surrounding whitespace and strips one pair of outer
    /// double quotes, returning `nil` when nothing remains. Identity strings stay consistent
    /// whether a server echoes the ETag quoted (`"abc"`) or bare (`abc`).
    static func normalizedETag(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return value.isEmpty ? nil : value
    }
}

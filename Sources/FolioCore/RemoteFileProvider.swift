import Foundation
import AppKit
import CryptoKit

// MARK: - Remote File System Provider (SFTP / WebDAV / S3-OSS / SMB)

public final class RemoteFileProvider: FileSystemProvider, @unchecked Sendable {
    public let scheme: FileScheme
    public let capabilities: ProviderCapabilities = .remoteFull
    private let bookmarkStore: RemoteBookmarkStore
    private let sessionLock = NSLock()
    private var sessionsByBookmarkID: [UUID: URLSession] = [:]

    public init(scheme: FileScheme, bookmarkStore: RemoteBookmarkStore = .shared) {
        self.scheme = scheme
        self.bookmarkStore = bookmarkStore
    }

    private func urlSession(for bookmark: RemoteBookmark) -> URLSession {
        sessionLock.withLock {
            if let existing = sessionsByBookmarkID[bookmark.id] {
                return existing
            }
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            config.httpMaximumConnectionsPerHost = 4
            let created = URLSession(configuration: config)
            sessionsByBookmarkID[bookmark.id] = created
            return created
        }
    }

    /// Returns true if an active per-bookmark `URLSession` is currently retained in memory.
    public func hasActiveSession(for bookmarkID: UUID) -> Bool {
        sessionLock.withLock { sessionsByBookmarkID[bookmarkID] != nil }
    }

    /// Returns the local `/Volumes/<shareName>` mount URL if an SMB bookmark is currently mounted.
    public static func mountedSMBVolumeURL(for bookmark: RemoteBookmark) -> URL? {
        guard bookmark.protocolType == .smb else { return nil }
        let shareName = bookmark.shareName?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            ?? bookmark.basePath.split(separator: "/").first.map(String.init)
            ?? bookmark.name
        guard !shareName.isEmpty else { return nil }
        let candidateMount = URL(fileURLWithPath: "/Volumes").appendingPathComponent(shareName)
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
        if scheme == .smb, let mountedURL = Self.mountedSMBVolumeURL(for: bookmark) {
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
                isWritable: true
            )
        }
        if scheme == .smb, let mountedURL = try? await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path) {
            if let localItem = LocalFileProvider.buildFileItem(from: mountedURL) {
                return remapItem(localItem, to: uri)
            }
            throw VFSError.notFound(uri)
        }
        let parent = uri.deletingLastPathComponent
        var all: [FileItem] = []
        for try await batch in listDirectory(at: parent, options: ListOptions(includeHidden: true)) {
            all.append(contentsOf: batch)
        }
        if let found = all.first(where: { $0.uri == uri || $0.name == uri.lastPathComponent }) {
            return found
        }
        throw VFSError.notFound(uri)
    }

    public func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let bookmark = try resolveBookmark(for: uri)
        switch scheme {
        case .sftp:
            let tempFile = try await sftpDownloadToTemp(bookmark: bookmark, uri: uri)
            return try LocalFileReadStream(url: tempFile)
        case .webdav:
            let data = try await webdavDownload(bookmark: bookmark, uri: uri)
            return MemoryFileReadStream(data: data)
        case .s3:
            let data = try await s3GetObject(bookmark: bookmark, uri: uri)
            return MemoryFileReadStream(data: data)
        case .smb:
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            return try LocalFileReadStream(url: mountedURL)
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        let bookmark = try resolveBookmark(for: uri)
        if scheme == .smb {
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            return try LocalFileWriteStream(url: mountedURL)
        }
        return try TempFileWriteStream(filenameHint: uri.lastPathComponent) { [self] tempURL in
            switch self.scheme {
            case .sftp:
                try await self.sftpUpload(bookmark: bookmark, localFile: tempURL, remoteURI: uri)
            case .webdav:
                let data = try Data(contentsOf: tempURL)
                try await self.webdavUpload(bookmark: bookmark, data: data, remoteURI: uri)
            case .s3:
                let data = try Data(contentsOf: tempURL)
                try await self.s3PutObject(bookmark: bookmark, data: data, remoteURI: uri)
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

    public func move(from source: FileURI, to destination: FileURI) async throws {
        let bookmark = try resolveBookmark(for: source)
        switch scheme {
        case .sftp:
            try await sftpBatchCommand(bookmark: bookmark, commands: [
                "rename \(quoteSFTP(source.path)) \(quoteSFTP(destination.path))"
            ])
        case .webdav:
            let destURL = try webdavURL(bookmark: bookmark, path: destination.path)
            try await webdavSimpleRequest(
                bookmark: bookmark,
                uri: source,
                method: "MOVE",
                extraHeaders: ["Destination": destURL.absoluteString, "Overwrite": "T"]
            )
        case .s3:
            try await s3CopyObject(bookmark: bookmark, from: source, to: destination)
            try await s3DeleteObject(bookmark: bookmark, uri: source)
        case .smb:
            let srcURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: source.path)
            let dstURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: destination.path)
            try FileManager.default.moveItem(at: srcURL, to: dstURL)
        default:
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
    }

    public func trash(itemAt uri: FileURI) async throws {
        try await deletePermanently(itemAt: uri)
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
            try await s3DeleteObject(bookmark: bookmark, uri: uri)
        case .smb:
            let mountedURL = try await resolveMountedSMBURL(bookmark: bookmark, remotePath: uri.path)
            try FileManager.default.removeItem(at: mountedURL)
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
        let script = commands.joined(separator: "\n") + "\n"
        let secret = bookmarkStore.secret(for: bookmark)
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
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioSFTPCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let localURL = dir.appendingPathComponent("\(UUID().uuidString)-\(uri.lastPathComponent)")
        _ = try await sftpBatchCommand(bookmark: bookmark, commands: [
            "get \(quoteSFTP(uri.path)) \(quoteSFTP(localURL.path))"
        ])
        return localURL
    }

    private func sftpUpload(bookmark: RemoteBookmark, localFile: URL, remoteURI: FileURI) async throws {
        _ = try await sftpBatchCommand(bookmark: bookmark, commands: [
            "put \(quoteSFTP(localFile.path)) \(quoteSFTP(remoteURI.path))"
        ])
    }

    private static func parseUnixLongListing(_ output: String, parentURI: FileURI) -> [FileItem] {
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
            while idx < line.endIndex && line[idx].isWhitespace {
                idx = line.index(after: idx)
            }
            guard tokens.count == 8, idx < line.endIndex else { continue }
            var name = String(line[idx...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if first == "l", let arrow = name.range(of: " -> ") {
                name = String(name[..<arrow.lowerBound])
            }
            if name == "." || name == ".." || name.isEmpty { continue }

            let isDir = first == "d"
            let size = Int64(tokens[4]) ?? 0
            let childURI = parentURI.appendingPathComponent(name, isDirectory: isDir)
            let kind: FileKind = isDir ? .folder : (first == "l" ? .symlink : (FileURI.isArchiveFilename(name) ? .archive : .regularFile))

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

            items.append(FileItem(
                uri: childURI,
                name: name,
                kind: kind,
                size: isDir ? nil : size,
                modifiedAt: date,
                typeDescription: isDir ? "远程文件夹" : "SFTP 文件",
                isHidden: name.hasPrefix("."),
                isWritable: true,
                isSymlink: first == "l"
            ))
        }
        return items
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
        let secret = bookmarkStore.secret(for: bookmark) ?? ""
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
          </D:prop>
        </D:propfind>
        """.utf8)
        applyWebDAVAuth(to: &req, bookmark: bookmark)

        let (data, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200, 207])
        return WebDAVResponseParser.parse(data: data, parentURI: uri)
    }

    private func webdavDownload(bookmark: RemoteBookmark, uri: FileURI) async throws -> Data {
        let url = try webdavURL(bookmark: bookmark, path: uri.path)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        applyWebDAVAuth(to: &req, bookmark: bookmark)
        let (data, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200])
        return data
    }

    private func webdavUpload(bookmark: RemoteBookmark, data: Data, remoteURI: FileURI) async throws {
        let url = try webdavURL(bookmark: bookmark, path: remoteURI.path)
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        applyWebDAVAuth(to: &req, bookmark: bookmark)
        let (_, response) = try await urlSession(for: bookmark).upload(for: req, from: data)
        try validateHTTP(response, allowed: [200, 201, 204])
    }

    private func webdavSimpleRequest(
        bookmark: RemoteBookmark,
        uri: FileURI,
        method: String,
        extraHeaders: [String: String] = [:]
    ) async throws {
        let url = try webdavURL(bookmark: bookmark, path: uri.path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        applyWebDAVAuth(to: &req, bookmark: bookmark)
        let (_, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200, 201, 204, 207])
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

    private func s3Key(from uri: FileURI) -> String {
        uri.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func s3SignedRequest(
        bookmark: RemoteBookmark,
        method: String,
        objectKey: String,
        queryItems: [URLQueryItem] = [],
        body: Data = Data(),
        extraHeaders: [String: String] = [:]
    ) throws -> URLRequest {
        let base = try s3BaseURL(bookmark: bookmark)
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        let encodedKey = objectKey
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: AWSSigV4Signer.s3Allowed) ?? String($0) }
            .joined(separator: "/")
        components.percentEncodedPath = objectKey.isEmpty ? (basePath.isEmpty ? "/" : basePath) : "\(basePath)/\(encodedKey)"
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let finalURL = components.url else {
            throw VFSError.invalidURI("Invalid S3 URL for key \(objectKey)")
        }
        var request = URLRequest(url: finalURL)
        request.httpMethod = method
        request.httpBody = body.isEmpty ? nil : body
        for (k, v) in extraHeaders {
            request.setValue(v, forHTTPHeaderField: k)
        }
        let accessKey = bookmark.username
        let secretKey = bookmarkStore.secret(for: bookmark) ?? ""
        if !accessKey.isEmpty && !secretKey.isEmpty {
            AWSSigV4Signer.sign(
                request: &request,
                accessKey: accessKey,
                secretKey: secretKey,
                region: bookmark.region ?? "us-east-1",
                service: "s3",
                payload: body
            )
        }
        return request
    }

    private func s3ListDirectory(bookmark: RemoteBookmark, uri: FileURI) async throws -> [FileItem] {
        var prefix = s3Key(from: uri)
        if !prefix.isEmpty && !prefix.hasSuffix("/") {
            prefix += "/"
        }
        var query = [
            URLQueryItem(name: "delimiter", value: "/"),
            URLQueryItem(name: "list-type", value: "2")
        ]
        if !prefix.isEmpty {
            query.append(URLQueryItem(name: "prefix", value: prefix))
        }
        let req = try s3SignedRequest(bookmark: bookmark, method: "GET", objectKey: "", queryItems: query)
        let (data, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200])
        return S3ListResponseParser.parse(data: data, parentURI: uri, prefix: prefix)
    }

    private func s3GetObject(bookmark: RemoteBookmark, uri: FileURI) async throws -> Data {
        let req = try s3SignedRequest(bookmark: bookmark, method: "GET", objectKey: s3Key(from: uri))
        let (data, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200])
        return data
    }

    private func s3PutObject(bookmark: RemoteBookmark, data: Data, remoteURI: FileURI) async throws {
        let req = try s3SignedRequest(bookmark: bookmark, method: "PUT", objectKey: s3Key(from: remoteURI), body: data)
        let (_, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200, 201, 204])
    }

    private func s3CreateFolder(bookmark: RemoteBookmark, uri: FileURI) async throws {
        let key = s3Key(from: uri) + "/"
        let req = try s3SignedRequest(bookmark: bookmark, method: "PUT", objectKey: key, body: Data())
        let (_, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200, 201, 204])
    }

    private func s3CopyObject(bookmark: RemoteBookmark, from source: FileURI, to destination: FileURI) async throws {
        let bucket = bookmark.bucket ?? ""
        let srcKey = s3Key(from: source)
        let copySource = bucket.isEmpty ? "/\(srcKey)" : "/\(bucket)/\(srcKey)"
        let encodedCopy = copySource.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? copySource
        let req = try s3SignedRequest(
            bookmark: bookmark,
            method: "PUT",
            objectKey: s3Key(from: destination),
            extraHeaders: ["x-amz-copy-source": encodedCopy]
        )
        let (_, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200])
    }

    private func s3DeleteObject(bookmark: RemoteBookmark, uri: FileURI) async throws {
        let req = try s3SignedRequest(bookmark: bookmark, method: "DELETE", objectKey: s3Key(from: uri))
        let (_, response) = try await urlSession(for: bookmark).data(for: req)
        try validateHTTP(response, allowed: [200, 204])
    }

    // MARK: - SMB macOS Volume Integration

    private func resolveMountedSMBURL(bookmark: RemoteBookmark, remotePath: String) async throws -> URL {
        let shareName = bookmark.shareName?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            ?? bookmark.basePath.split(separator: "/").first.map(String.init)
            ?? bookmark.name

        let candidateMount = URL(fileURLWithPath: "/Volumes").appendingPathComponent(shareName)
        if !FileManager.default.fileExists(atPath: candidateMount.path) {
            // Attempt automatic mount via macOS mount_smbfs if credentials exist, or NSWorkspace smb:// open.
            let password = bookmarkStore.secret(for: bookmark) ?? ""
            let userPart: String
            if !bookmark.username.isEmpty {
                let u = bookmark.username.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? bookmark.username
                let p = password.addingPercentEncoding(withAllowedCharacters: .urlPasswordAllowed) ?? password
                userPart = password.isEmpty ? "\(u)@" : "\(u):\(p)@"
            } else {
                userPart = ""
            }
            if let smbURL = URL(string: "smb://\(userPart)\(bookmark.host)/\(shareName)") {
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
            throw VFSError.remoteError("SMB 共享 /Volumes/\(shareName) 尚未挂载，请确认服务器可达并已完成系统挂载授权")
        }

        let cleanRel = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return cleanRel.isEmpty ? candidateMount : candidateMount.appendingPathComponent(cleanRel)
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
            gitStatus: item.gitStatus
        )
    }

    private func validateHTTP(_ response: URLResponse, allowed: Set<Int>) throws {
        guard let http = response as? HTTPURLResponse else {
            throw VFSError.remoteError("服务器返回了无效响应")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VFSError.authenticationRequired("HTTP \(http.statusCode) 认证失败或无权限")
        }
        if http.statusCode == 404 {
            throw VFSError.remoteError("远端路径不存在 (HTTP 404)")
        }
        guard allowed.contains(http.statusCode) else {
            throw VFSError.remoteError("远端服务返回错误状态码：HTTP \(http.statusCode)")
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
        guard let url = request.url, let host = url.host else { return }
        let hostHeader = url.port.map { "\(host):\($0)" } ?? host

        let isoFormatter = DateFormatter()
        isoFormatter.locale = Locale(identifier: "en_US_POSIX")
        isoFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        isoFormatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = isoFormatter.string(from: date)
        let dateStamp = String(amzDate.prefix(8))

        let payloadHash = sha256Hex(payload)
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

private final class WebDAVResponseParser: NSObject, XMLParserDelegate {
    private let parentURI: FileURI
    private var items: [FileItem] = []

    private var inResponse = false
    private var currentElement = ""
    private var buffer = ""
    private var href = ""
    private var isCollection = false
    private var contentLength: Int64?
    private var lastModified: Date?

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

    static func parse(data: Data, parentURI: FileURI) -> [FileItem] {
        let delegate = WebDAVResponseParser(parentURI: parentURI)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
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
        currentElement = name
        buffer = ""
        if name == "response" {
            inResponse = true
            href = ""
            isCollection = false
            contentLength = nil
            lastModified = nil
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
                href = text
            case "getcontentlength":
                contentLength = Int64(text)
            case "getlastmodified":
                lastModified = rfc1123Formatter.date(from: text)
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

        items.append(FileItem(
            uri: childURI,
            name: name,
            kind: kind,
            size: isCollection ? nil : contentLength,
            modifiedAt: lastModified,
            typeDescription: isCollection ? "WebDAV 文件夹" : "WebDAV 文件",
            isHidden: name.hasPrefix("."),
            isWritable: true
        ))
    }
}

private final class S3ListResponseParser: NSObject, XMLParserDelegate {
    private let parentURI: FileURI
    private let prefix: String
    private var items: [FileItem] = []

    private var inContents = false
    private var inCommonPrefixes = false
    private var buffer = ""
    private var currentKey = ""
    private var currentSize: Int64 = 0
    private var currentModified: Date?

    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private let isoBasicFormatter = ISO8601DateFormatter()

    private init(parentURI: FileURI, prefix: String) {
        self.parentURI = parentURI
        self.prefix = prefix
    }

    static func parse(data: Data, parentURI: FileURI, prefix: String) -> [FileItem] {
        let delegate = S3ListResponseParser(parentURI: parentURI, prefix: prefix)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.items
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        buffer = ""
        if elementName == "Contents" {
            inContents = true
            currentKey = ""
            currentSize = 0
            currentModified = nil
        } else if elementName == "CommonPrefixes" {
            inCommonPrefixes = true
            currentKey = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if inContents {
            switch elementName {
            case "Key": currentKey = text
            case "Size": currentSize = Int64(text) ?? 0
            case "LastModified":
                currentModified = isoFormatter.date(from: text)
                    ?? isoBasicFormatter.date(from: text)
            case "Contents":
                inContents = false
                if currentKey != prefix && !currentKey.hasSuffix("/") {
                    let relative = currentKey.hasPrefix(prefix) ? String(currentKey.dropFirst(prefix.count)) : currentKey
                    if !relative.isEmpty && !relative.contains("/") {
                        let kind: FileKind = FileURI.isArchiveFilename(relative) ? .archive : .regularFile
                        items.append(FileItem(
                            uri: parentURI.appendingPathComponent(relative, isDirectory: false),
                            name: relative,
                            kind: kind,
                            size: currentSize,
                            modifiedAt: currentModified,
                            typeDescription: "对象存储文件",
                            isHidden: relative.hasPrefix("."),
                            isWritable: true
                        ))
                    }
                }
            default: break
            }
        } else if inCommonPrefixes {
            if elementName == "Prefix" {
                currentKey = text
            } else if elementName == "CommonPrefixes" {
                inCommonPrefixes = false
                var relative = currentKey.hasPrefix(prefix) ? String(currentKey.dropFirst(prefix.count)) : currentKey
                relative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !relative.isEmpty {
                    items.append(FileItem(
                        uri: parentURI.appendingPathComponent(relative, isDirectory: true),
                        name: relative,
                        kind: .folder,
                        typeDescription: "对象存储目录",
                        isHidden: relative.hasPrefix("."),
                        isWritable: true
                    ))
                }
            }
        }
        buffer = ""
    }
}

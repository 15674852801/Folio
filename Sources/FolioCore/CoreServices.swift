import Foundation
import CryptoKit
import os
import Security
import UniformTypeIdentifiers

// MARK: - LocalFileProvider (Real macOS File System Provider)

/// Local macOS file system provider with URLResourceKey prefetching, FSEvents watching,
/// native Finder color tags, and iCloud Drive status support.
public final class LocalFileProvider: FileSystemProvider, @unchecked Sendable {
    public let scheme: FileScheme = .file
    public let capabilities: ProviderCapabilities = .localFull

    /// Instance-level test seam (never process-global): invoked immediately before the file
    /// `copyItem` fast path with the task's unique temp URL, so tests can install a competing
    /// object at that path and exercise the safe retry path (R4-04). Production leaves this `nil`.
    public var beforeCopyItemTestHook: (@Sendable (_ sourceURL: URL, _ tempURL: URL) async -> Void)?

    public init() {}

    static let prefetchedKeys: [URLResourceKey] = [
        .nameKey,
        .isDirectoryKey,
        .isRegularFileKey,
        .isSymbolicLinkKey,
        .isAliasFileKey,
        .isApplicationKey,
        .isPackageKey,
        .isVolumeKey,
        .isHiddenKey,
        .isWritableKey,
        .isExecutableKey,
        .fileSizeKey,
        .creationDateKey,
        .contentModificationDateKey,
        .contentTypeKey,
        .localizedTypeDescriptionKey,
        .tagNamesKey,
        .isUbiquitousItemKey,
        .ubiquitousItemDownloadingStatusKey,
        .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemIsUploadingKey
    ]

    public func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                guard let dirURL = uri.localFileURL else {
                    continuation.finish(throwing: VFSError.invalidURI(uri.rawValue))
                    return
                }
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) else {
                    continuation.finish(throwing: VFSError.notFound(uri))
                    return
                }
                guard isDir.boolValue else {
                    continuation.finish(throwing: VFSError.notADirectory(uri))
                    return
                }

                let enumOptions: FileManager.DirectoryEnumerationOptions = options.includeHidden ? [] : [.skipsHiddenFiles]
                do {
                    let urls = try fm.contentsOfDirectory(
                        at: dirURL,
                        includingPropertiesForKeys: Self.prefetchedKeys,
                        options: enumOptions
                    )
                    var batch: [FileItem] = []
                    batch.reserveCapacity(min(options.batchSize, urls.count))
                    let query = options.filterQuery?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

                    for itemURL in urls {
                        if Task.isCancelled {
                            continuation.finish()
                            return
                        }
                        if let item = Self.buildFileItem(from: itemURL) {
                            if let q = query, !q.isEmpty, !item.name.lowercased().contains(q) {
                                continue
                            }
                            batch.append(item)
                            if batch.count >= options.batchSize {
                                continuation.yield(batch)
                                batch.removeAll(keepingCapacity: true)
                            }
                        }
                    }
                    if !batch.isEmpty {
                        continuation.yield(batch)
                    }
                    continuation.finish()
                } catch {
                    let nsErr = error as NSError
                    if nsErr.code == NSFileReadNoPermissionError {
                        continuation.finish(throwing: VFSError.permissionDenied(uri))
                    } else {
                        continuation.finish(throwing: VFSError.ioError(error.localizedDescription))
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func metadata(for uri: FileURI) async throws -> FileItem {
        guard let url = uri.localFileURL else {
            throw VFSError.invalidURI(uri.rawValue)
        }
        // Use `lstat` rather than `fileExists(atPath:)`: the latter follows symlinks and would
        // report a dangling symlink as missing, even though the link itself exists and must be
        // copied/moved/deleted as a link.
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw Self.lstatError(for: uri, code: errno)
        }
        guard let item = Self.buildFileItem(from: url) else {
            throw VFSError.ioError("Unable to read metadata for \(url.path)")
        }
        return item
    }

    /// Maps a failed `lstat` to the precise three-state contract (R2-09): only `ENOENT`/`ENOTDIR`
    /// mean "not found"; permission, I/O, stale-handle and other system errors are surfaced so a
    /// failed probe can never be mistaken for "destination does not exist".
    private static func lstatError(for uri: FileURI, code: Int32) -> VFSError {
        switch code {
        case ENOENT, ENOTDIR:
            return VFSError.notFound(uri)
        case EACCES, EPERM:
            return VFSError.permissionDenied(uri)
        default:
            return VFSError.ioError("无法读取项目信息「\(uri.lastPathComponent)」：\(String(cString: strerror(code)))")
        }
    }

    public func exists(at uri: FileURI) async -> Bool {
        guard let url = uri.localFileURL else { return false }
        var st = stat()
        return Darwin.lstat(url.path, &st) == 0
    }

    public func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent> {
        DirectoryWatcher.watch(uri: uri)
    }

    public func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        guard FileManager.default.fileExists(atPath: url.path) else { throw VFSError.notFound(uri) }
        return try LocalFileReadStream(url: url)
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        return try LocalFileWriteStream(url: url)
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64?, exclusive: Bool) async throws -> any FileWriteStream {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        return try LocalFileWriteStream(url: url, exclusive: exclusive)
    }

    public func createDirectory(at uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return
        }
        let parent = url.deletingLastPathComponent()
        let parentExists = FileManager.default.fileExists(atPath: parent.path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: !parentExists)
    }

    /// Exclusive directory creation: never reuses an already-existing directory (R2-02).
    public func createDirectoryExclusive(at uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0 {
            throw VFSError.alreadyExists(uri)
        }
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        if Darwin.mkdir(url.path, 0o755) != 0 {
            let err = errno
            if err == EEXIST {
                throw VFSError.alreadyExists(uri)
            }
            if err == EACCES || err == EPERM {
                throw VFSError.permissionDenied(uri)
            }
            throw VFSError.ioError("无法创建文件夹「\(url.lastPathComponent)」：\(String(cString: strerror(err)))")
        }
    }

    /// Atomic non-overwriting move (`RENAME_EXCL` same-device; `linkat` + `unlink` fallback for
    /// files/symlinks; staged exclusive commit cross-volume). Directories never degrade to
    /// `FileManager.moveItem`; an unsupported exclusive primitive surfaces an explicit error
    /// (R3-03).
    public func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        try await move(from: source, to: destination)
    }

    public func createSymbolicLink(at uri: FileURI, target: String) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0 {
            throw VFSError.alreadyExists(uri)
        }
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }

    public func move(from source: FileURI, to destination: FileURI) async throws {
        guard let src = source.localFileURL, let dst = destination.localFileURL else {
            throw VFSError.invalidURI("\(source.rawValue) -> \(destination.rawValue)")
        }
        var srcStat = stat()
        guard Darwin.lstat(src.path, &srcStat) == 0 else {
            throw Self.lstatError(for: source, code: errno)
        }
        var dstStat = stat()
        if Darwin.lstat(dst.path, &dstStat) == 0 {
            throw VFSError.alreadyExists(destination)
        }
        let sourceIsDirectory = (srcStat.st_mode & S_IFMT) == S_IFDIR

        if Self.isSameDevice(src, dst.deletingLastPathComponent()) {
            // Exclusive atomic rename. R3-03: when RENAME_EXCL is unavailable, files/symlinks use
            // link(2)+unlink(2); directories are refused (never degrade to lstat + plain rename).
            switch ExclusiveRename.rename(source: src, destination: dst) {
            case .renamed:
                return
            case .destinationExists:
                throw VFSError.alreadyExists(destination)
            case .unsupported:
                if sourceIsDirectory {
                    throw VFSError.unsupportedOperation(
                        "当前卷不支持原子独占目录提交（RENAME_EXCL），已拒绝降级为非原子移动：\(destination.displayPath)"
                    )
                }
                throw VFSError.unsupportedOperation(
                    "当前文件系统不支持原子独占文件提交（RENAME_EXCL 与 link 回退均不可用）：\(destination.displayPath)"
                )
            }
        }

        // Cross-volume: stage a verified copy (exclusive create at every level), commit with the
        // exclusive rename primitive, then clean up only the copied source members. The committed
        // destination is never removed if source cleanup fails (R2-01 / R3-07).
        let parent = dst.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let staging = parent.appendingPathComponent(
            "\(dst.lastPathComponent).folio-transfer-tmp-\(UUID().uuidString.prefix(8))"
        )
        let ownership = StagingOwnership(uri: FileURI.fileURL(staging))
        let router = VFSRouter(registerDefaults: false)
        router.register(self)
        var committed = false
        do {
            let manifest = try await Self.streamCopyLocalWithManifest(from: src, to: staging, ownership: ownership)
            switch ExclusiveRename.rename(source: staging, destination: dst) {
            case .renamed:
                committed = true
            case .destinationExists:
                throw VFSError.alreadyExists(destination)
            case .unsupported:
                if sourceIsDirectory {
                    throw VFSError.unsupportedOperation(
                        "目标卷不支持原子独占目录提交（RENAME_EXCL），已保留源并清理暂存：\(destination.displayPath)"
                    )
                }
                throw VFSError.unsupportedOperation(
                    "目标卷不支持原子独占文件提交（RENAME_EXCL 与 link 回退均不可用）：\(destination.displayPath)"
                )
            }
            let report = await SourceTreeCleaner.cleanup(
                sourceRoot: FileURI.fileURL(src),
                manifest: manifest,
                router: router
            )
            if !report.isComplete {
                throw VFSError.ioError("目标已完整提交，但源位置未能完全清理：\(report.summary)")
            }
            return
        } catch {
            // Once the exclusive commit succeeded, the destination is final: never clean up a
            // (now absent) staging path or a racing object that may have taken its name. Source
            // cleanup failures must only surface the error, never roll back the committed target.
            if !committed {
                await ownership.cleanup(router: router)
            }
            throw error
        }
    }

    public func copy(from source: FileURI, to destination: FileURI) async throws {
        guard let src = source.localFileURL, let dst = destination.localFileURL else {
            throw VFSError.invalidURI("\(source.rawValue) -> \(destination.rawValue)")
        }
        var srcStat = stat()
        guard Darwin.lstat(src.path, &srcStat) == 0 else {
            throw Self.lstatError(for: source, code: errno)
        }
        var dstStat = stat()
        if Darwin.lstat(dst.path, &dstStat) == 0 {
            throw VFSError.alreadyExists(destination)
        }
        let parent = dst.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let temp = parent.appendingPathComponent(
            "\(dst.lastPathComponent).folio-copy-tmp-\(UUID().uuidString.prefix(8))"
        )
        let ownership = StagingOwnership(uri: FileURI.fileURL(temp))
        let router = VFSRouter(registerDefaults: false)
        router.register(self)
        let sourceIsDirectory = (srcStat.st_mode & S_IFMT) == S_IFDIR
        // The path we will actually commit + the ownership that proves it is ours. They differ only
        // when the `copyItem` fast path fails and we retry into a fresh unique temp path.
        var commitTemp = temp
        var commitOwnership = ownership
        do {
            if sourceIsDirectory {
                // Directories are copied member-by-member with exclusive creation at every level so
                // a case-folded name collision (`Foo/a` + `foo/b`, `A.txt` + `a.txt`) aborts safely
                // instead of silently merging/truncating (R3-07).
                _ = try await Self.streamCopyLocalWithManifest(from: src, to: temp, ownership: ownership)
            } else {
                do {
                    if let hook = beforeCopyItemTestHook {
                        await hook(src, temp)
                    }
                    try FileManager.default.copyItem(at: src, to: temp)
                    ownership.markCreated(identity: CopiedMemberIdentity.captureLocal(url: temp))
                } catch {
                    // R4-04: NEVER blindly remove `temp` here — `copyItem` may have failed because a
                    // competing object already occupies that path. Leave it untouched and retry the
                    // copy into a brand-new unique temp path using exclusive streaming creation.
                    let retryTemp = parent.appendingPathComponent(
                        "\(dst.lastPathComponent).folio-copy-tmp-\(UUID().uuidString.prefix(8))"
                    )
                    let retryOwnership = StagingOwnership(uri: FileURI.fileURL(retryTemp))
                    _ = try await Self.streamCopyLocalWithManifest(
                        from: src,
                        to: retryTemp,
                        ownership: retryOwnership
                    )
                    commitTemp = retryTemp
                    commitOwnership = retryOwnership
                }
            }
            switch ExclusiveRename.rename(source: commitTemp, destination: dst) {
            case .renamed:
                return
            case .destinationExists:
                throw VFSError.alreadyExists(destination)
            case .unsupported:
                if sourceIsDirectory {
                    throw VFSError.unsupportedOperation(
                        "目标卷不支持原子独占目录提交（RENAME_EXCL），已清理暂存并保留源：\(destination.displayPath)"
                    )
                }
                throw VFSError.unsupportedOperation(
                    "目标卷不支持原子独占文件提交（RENAME_EXCL 与 link 回退均不可用）：\(destination.displayPath)"
                )
            }
        } catch {
            await commitOwnership.cleanup(router: router)
            throw error
        }
    }

    public func trash(itemAt uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { throw VFSError.notFound(uri) }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    public func deletePermanently(itemAt uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw VFSError.notFound(uri)
        }
        // A symlink is unlinked itself, never its target (even a dangling one).
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        do {
            try FileManager.default.removeItem(at: url)
        } catch let originalError {
            if isDir {
                do {
                    try Self.removeDirectoryBottomUp(at: url)
                    return
                } catch {
                    throw originalError
                }
            }
            throw originalError
        }
    }

    /// POSIX `unlink(2)` for a single file or symlink; refuses directories (never recursive, R3-01).
    public func removeNonDirectoryItem(at uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw Self.lstatError(for: uri, code: errno)
        }
        let kind = CopiedMemberIdentity.kind(forMode: st.st_mode)
        guard kind != .directory else {
            throw VFSError.ioError("拒绝以非递归方式删除目录：\(uri.displayPath)")
        }
        if Darwin.unlink(url.path) != 0 {
            let err = errno
            if err == ENOENT { throw VFSError.notFound(uri) }
            if err == EACCES || err == EPERM { throw VFSError.permissionDenied(uri) }
            throw VFSError.ioError("无法删除项目「\(url.lastPathComponent)」：\(String(cString: strerror(err)))")
        }
    }

    /// Local conditional delete: verifies the full strong identity (`dev:ino:birthtime`) with
    /// `lstat` and then unlinks the exact file/symlink (never a directory). (R3-06)
    public func deletePermanentlyIfMatches(at uri: FileURI, expectedIdentity: String) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return }
            throw Self.lstatError(for: uri, code: errno)
        }
        let kind = CopiedMemberIdentity.kind(forMode: st.st_mode)
        guard kind != .directory else { throw VFSError.identityMismatch(uri) }
        let currentToken = "local:\(st.st_dev):\(st.st_ino):\(st.st_birthtimespec.tv_sec)"
        guard currentToken == expectedIdentity else {
            throw VFSError.identityMismatch(uri)
        }
        if Darwin.unlink(url.path) != 0 {
            let err = errno
            if err == ENOENT { return }
            if err == EACCES || err == EPERM { throw VFSError.permissionDenied(uri) }
            throw VFSError.ioError("无法删除项目「\(url.lastPathComponent)」：\(String(cString: strerror(err)))")
        }
    }

    /// POSIX `rmdir` semantics: succeeds only for an empty real directory. Never recurses and
    /// never follows a symbolic link.
    public func removeEmptyDirectory(at uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw VFSError.notFound(uri)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw VFSError.notADirectory(uri)
        }
        if Darwin.rmdir(url.path) != 0 {
            let err = errno
            if err == ENOTEMPTY || err == EEXIST {
                throw VFSError.ioError("目录「\(url.lastPathComponent)」非空，拒绝删除")
            }
            if err == EACCES || err == EPERM {
                throw VFSError.permissionDenied(uri)
            }
            if err == ENOENT {
                throw VFSError.notFound(uri)
            }
            throw VFSError.ioError("无法删除目录「\(url.lastPathComponent)」：\(String(cString: strerror(err)))")
        }
    }

    private static func isSameDevice(_ a: URL, _ b: URL) -> Bool {
        var sa = stat()
        var sb = stat()
        guard Darwin.lstat(a.path, &sa) == 0,
              Darwin.lstat(b.resolvingSymlinksInPath().path, &sb) == 0 else {
            return false
        }
        return sa.st_dev == sb.st_dev
    }

    private static func createLocalDirectoryExclusive(at url: URL) throws {
        if Darwin.mkdir(url.path, 0o755) != 0 {
            let err = errno
            if err == EEXIST { throw VFSError.alreadyExists(FileURI.fileURL(url)) }
            if err == EACCES || err == EPERM { throw VFSError.permissionDenied(FileURI.fileURL(url)) }
            throw VFSError.ioError("无法创建目录「\(url.lastPathComponent)」：\(String(cString: strerror(err)))")
        }
    }

    private static func createLocalSymlinkExclusive(at url: URL, target: String) throws {
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0 {
            throw VFSError.alreadyExists(FileURI.fileURL(url))
        }
        do {
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        } catch {
            if Darwin.lstat(url.path, &st) == 0 {
                throw VFSError.alreadyExists(FileURI.fileURL(url))
            }
            throw VFSError.ioError("无法创建符号链接「\(url.lastPathComponent)」：\(error.localizedDescription)")
        }
    }

    /// Recursively copies a local tree with **exclusive creation at every level** and returns the
    /// exact manifest of copied members, so a cross-volume move can clean up only those source
    /// members afterwards (R2-01). Preserves symlinks as links, POSIX mode bits and mtimes.
    /// manifest (including per-member source identity/version for R3-01). Case-folded collisions
    /// (`Foo`/`foo`, `A.txt`/`a.txt`) fail with `alreadyExists` instead of merging/truncating
    /// (R3-07). Root ownership is recorded as soon as this task creates the staging root (R3-04).
    @discardableResult
    private static func streamCopyLocalWithManifest(
        from src: URL,
        to dst: URL,
        ownership: StagingOwnership? = nil
    ) async throws -> CopiedTreeManifest {
        try Task.checkCancellation()
        let fm = FileManager.default

        var st = stat()
        guard Darwin.lstat(src.path, &st) == 0 else {
            throw VFSError.notFound(FileURI.fileURL(src))
        }
        let sourceKind = CopiedMemberIdentity.kind(forMode: st.st_mode)

        if sourceKind == .symlink {
            let target = try fm.destinationOfSymbolicLink(atPath: src.path)
            let identity = CopiedMemberIdentity.captureLocal(url: src, linkTarget: target)
            try createLocalSymlinkExclusive(at: dst, target: target)
            ownership?.markCreated(identity: CopiedMemberIdentity.captureLocal(url: dst))
            return CopiedTreeManifest.singleFile(identity: identity)
        }

        if sourceKind == .directory {
            let rootIdentity = CopiedMemberIdentity.captureLocal(url: src)
            try createLocalDirectoryExclusive(at: dst)
            ownership?.markCreated(identity: CopiedMemberIdentity.captureLocal(url: dst))
            let children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
            var childManifests: [(name: String, manifest: CopiedTreeManifest)] = []
            for child in children {
                try Task.checkCancellation()
                let manifest = try await streamCopyLocalWithManifest(
                    from: child,
                    to: dst.appendingPathComponent(child.lastPathComponent)
                )
                childManifests.append((child.lastPathComponent, manifest))
            }
            // Preserve the source directory's permissions and modification date once its children
            // are in place (including bundles such as `.app` trees).
            try applyAttributesPreservingMetadata(from: src, to: dst)
            ownership?.refreshLocalIdentityAfterMetadataApply()
            return CopiedTreeManifest.directory(children: childManifests, rootIdentity: rootIdentity)
        }

        // Regular file: capture identity BEFORE reading so a post-copy replacement is detected.
        let rootIdentity = CopiedMemberIdentity.captureLocal(url: src)
        let reader = try LocalFileReadStream(url: src)
        let writer = try LocalFileWriteStream(url: dst, exclusive: true)
        ownership?.markCreated(identity: CopiedMemberIdentity.captureLocal(url: dst))
        let sourceSize = Int64(st.st_size)
        let readerTotal = reader.totalBytes
        try CopyLengthValidator.validateDeclaredSizes(sourceSize: sourceSize, readerTotal: readerTotal)
        var written: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                try await writer.write(chunk)
                written += Int64(chunk.count)
            }
            try CopyLengthValidator.validate(actual: written, sourceSize: sourceSize, readerTotal: readerTotal)
            try await writer.close()
            try await reader.close()
            try applyAttributesPreservingMetadata(from: src, to: dst)
            ownership?.refreshLocalIdentityAfterMetadataApply()
            return CopiedTreeManifest.singleFile(identity: rootIdentity)
        } catch {
            try? await reader.close()
            await writer.abort()
            throw error
        }
    }

    /// Copies POSIX mode bits (notably the executable `0o111` bits) and modification date from the
    /// source to the destination. Failures are surfaced (R2-13) instead of silently dropping
    /// execute bits.
    static func applyAttributesPreservingMetadata(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        var attrs: [FileAttributeKey: Any] = [:]
        if let srcAttrs = try? fm.attributesOfItem(atPath: src.path) {
            if let mode = (srcAttrs[.posixPermissions] as? NSNumber)?.intValue {
                attrs[.posixPermissions] = NSNumber(value: mode & 0o7777)
            }
            if let modified = srcAttrs[.modificationDate] as? Date {
                attrs[.modificationDate] = modified
            }
        }
        guard !attrs.isEmpty else { return }
        do {
            try fm.setAttributes(attrs, ofItemAtPath: dst.path)
        } catch {
            throw VFSError.ioError("无法保留权限/修改时间「\(dst.lastPathComponent)」：\(error.localizedDescription)")
        }
    }

    private static func removeDirectoryBottomUp(at directoryURL: URL) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
        for child in children {
            let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isDirectory == true && vals?.isSymbolicLink != true {
                try removeDirectoryBottomUp(at: child)
            } else {
                try fm.removeItem(at: child)
            }
        }
        try fm.removeItem(at: directoryURL)
    }

    public func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        return url
    }

    public static func buildFileItem(from url: URL) -> FileItem? {
        let keys = Set(prefetchedKeys)
        let values = try? url.resourceValues(forKeys: keys)
        let name = values?.name ?? url.lastPathComponent
        let isVolume = values?.isVolume ?? false
        let isApplication = values?.isApplication ?? false
        let isPackage = values?.isPackage ?? false
        let isDirectory = values?.isDirectory ?? false
        let isSymlink = values?.isSymbolicLink ?? false
        let isAlias = values?.isAliasFile ?? false

        let kind: FileKind
        if isVolume {
            kind = .volume
        } else if isSymlink {
            kind = .symlink
        } else if isApplication {
            kind = .application
        } else if isPackage {
            kind = .package
        } else if isDirectory {
            kind = .folder
        } else if isAlias {
            kind = .alias
        } else if FileURI.isArchiveFilename(name) {
            kind = .archive
        } else {
            kind = .regularFile
        }

        let rawTags = values?.tagNames ?? []
        var colorTags: [TagColor] = []
        var customTags: [String] = []
        for rawTag in rawTags {
            if let color = TagColor(finderTagName: rawTag) {
                if !colorTags.contains(color) { colorTags.append(color) }
            } else {
                customTags.append(rawTag)
            }
        }

        let iCloud: ICloudStatus = {
            guard values?.isUbiquitousItem == true else { return .notApplicable }
            if values?.ubiquitousItemIsDownloading == true { return .downloading }
            if values?.ubiquitousItemIsUploading == true { return .uploading }
            switch values?.ubiquitousItemDownloadingStatus {
            case .current, .downloaded: return .current
            case .notDownloaded: return .notDownloaded
            default: return .current
            }
        }()

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let posix = (attrs?[.posixPermissions] as? NSNumber)?.intValue
        let owner = attrs?[.ownerAccountName] as? String
        let group = attrs?[.groupOwnerAccountName] as? String
        let symlinkTarget = isSymlink ? (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) : nil
        // Local identity token: device + inode. In-place edits keep the inode; an external
        // delete-and-replace (or atomic-save replacement) changes it, which undo uses to refuse
        // deleting an unrelated file (R2-03).
        var identityStat = stat()
        let fileIdentity: String? = Darwin.lstat(url.path, &identityStat) == 0
            ? "local:\(identityStat.st_dev):\(identityStat.st_ino):\(identityStat.st_birthtimespec.tv_sec)"
            : nil

        let size: Int64? = kind.isPhysicalDirectory ? nil : values?.fileSize.map(Int64.init)
        let typeDesc = values?.localizedTypeDescription ?? kind.localizedDescription

        return FileItem(
            uri: FileURI.fileURL(url),
            name: name,
            kind: kind,
            size: size,
            createdAt: values?.creationDate,
            modifiedAt: values?.contentModificationDate,
            contentTypeIdentifier: values?.contentType?.identifier,
            typeDescription: typeDesc,
            isHidden: values?.isHidden ?? name.hasPrefix("."),
            isWritable: values?.isWritable ?? true,
            isExecutable: values?.isExecutable ?? false,
            isSymlink: isSymlink,
            symlinkTarget: symlinkTarget,
            posixPermissions: posix,
            ownerName: owner,
            groupName: group,
            tags: colorTags,
            customTagNames: customTags,
            iCloudStatus: iCloud,
            fileIdentity: fileIdentity,
            fileIdentityStrength: .strong
        )
    }
}

// MARK: - Keychain & Remote Bookmarks Store

public struct KeychainCredentialStore: Sendable {
    public static let shared = KeychainCredentialStore()
    public let service: String

    public init(service: String = "com.folio.filemanager.remote") {
        self.service = service
    }

    public func saveSecret(_ secret: String, for account: String) throws {
        let data = Data(secret.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var addQuery = query
        addQuery[kSecValueData as String] = data
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw VFSError.remoteError("Keychain save failed with status \(status)")
        }
    }

    public func loadSecret(for account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func deleteSecret(for account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

public final class RemoteBookmarkStore: @unchecked Sendable {
    public static let shared = RemoteBookmarkStore()

    private let lock = NSLock()
    private let storageURL: URL
    private let keychain: KeychainCredentialStore
    private var bookmarks: [RemoteBookmark] = []

    public init(storageURL: URL? = nil, keychain: KeychainCredentialStore = .shared) {
        if let custom = storageURL {
            self.storageURL = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.storageURL = appSupport
                .appendingPathComponent("Folio", isDirectory: true)
                .appendingPathComponent("remote-bookmarks.json")
        }
        self.keychain = keychain
        let raw = Self.loadFromDisk(url: self.storageURL)
        // Migrate legacy SMB bookmarks once at load time: `basePath` may still repeat the share
        // name (`/Public/media`). Runtime path mapping must never strip share-name segments, so
        // the migration lives here (and in `upsert`) instead (R2-05).
        let normalized = raw.map { $0.normalizedForStorage() }
        self.bookmarks = normalized
        if normalized != raw {
            try? Self.saveToDisk(normalized, url: self.storageURL)
        }
    }

    public func allBookmarks() -> [RemoteBookmark] {
        lock.withLock { bookmarks }
    }

    public func bookmark(id: UUID) -> RemoteBookmark? {
        lock.withLock { bookmarks.first { $0.id == id } }
    }

    public func bookmark(forHost host: String) -> RemoteBookmark? {
        lock.withLock {
            if let uuid = UUID(uuidString: host), let found = bookmarks.first(where: { $0.id == uuid }) {
                return found
            }
            return bookmarks.first { $0.host == host || $0.name == host }
        }
    }

    public func upsert(_ bookmark: RemoteBookmark, secret: String? = nil) throws {
        let normalizedBookmark = bookmark.normalizedForStorage()
        try lock.withLock {
            if let idx = bookmarks.firstIndex(where: { $0.id == normalizedBookmark.id }) {
                bookmarks[idx] = normalizedBookmark
            } else {
                bookmarks.append(normalizedBookmark)
            }
            try Self.saveToDisk(bookmarks, url: storageURL)
        }
        if let secret {
            if secret.isEmpty {
                keychain.deleteSecret(for: bookmark.keychainAccount)
            } else {
                try keychain.saveSecret(secret, for: bookmark.keychainAccount)
            }
        }
    }

    public func remove(id: UUID) throws {
        let removed: RemoteBookmark? = try lock.withLock {
            guard let idx = bookmarks.firstIndex(where: { $0.id == id }) else { return nil }
            let item = bookmarks.remove(at: idx)
            try Self.saveToDisk(bookmarks, url: storageURL)
            return item
        }
        if let removed {
            keychain.deleteSecret(for: removed.keychainAccount)
        }
    }

    public func secret(for bookmark: RemoteBookmark) -> String? {
        keychain.loadSecret(for: bookmark.keychainAccount)
    }

    private static func loadFromDisk(url: URL) -> [RemoteBookmark] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([RemoteBookmark].self, from: data)) ?? []
    }

    private static func saveToDisk(_ items: [RemoteBookmark], url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(items)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Core Auxiliary Services Contracts

public struct FuzzySearchMatch: Sendable, Hashable {
    public let item: FileItem
    public let score: Int
    public let matchedIndices: [Int]

    public init(item: FileItem, score: Int, matchedIndices: [Int]) {
        self.item = item
        self.score = score
        self.matchedIndices = matchedIndices
    }
}

public enum SearchService {
    public static func fuzzyFilter(items: [FileItem], query: String) -> [FuzzySearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return items.map { FuzzySearchMatch(item: $0, score: 0, matchedIndices: []) }
        }
        let needle = Array(trimmed.lowercased())
        var matches: [FuzzySearchMatch] = []
        for item in items {
            let haystack = Array(item.name.lowercased())
            if let (score, indices) = fuzzyScore(needle: needle, haystack: haystack) {
                matches.append(FuzzySearchMatch(item: item, score: score, matchedIndices: indices))
            }
        }
        return matches.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.item.name.localizedStandardCompare(rhs.item.name) == .orderedAscending
        }
    }

    private static func fuzzyScore(needle: [Character], haystack: [Character]) -> (Int, [Int])? {
        var matched: [Int] = []
        matched.reserveCapacity(needle.count)
        var hIdx = 0
        var score = 0
        var prevMatch = -2

        for ch in needle {
            var found = false
            while hIdx < haystack.count {
                if haystack[hIdx] == ch {
                    matched.append(hIdx)
                    score += 10
                    if hIdx == prevMatch + 1 { score += 15 }
                    if hIdx == 0 { score += 20 }
                    else if ["_", "-", ".", " ", "/"].contains(haystack[hIdx - 1]) { score += 12 }
                    prevMatch = hIdx
                    hIdx += 1
                    found = true
                    break
                }
                hIdx += 1
            }
            if !found { return nil }
        }
        score -= max(0, haystack.count - needle.count)
        return (score, matched)
    }

    public static func spotlightSearch(query: String, scope: FileURI? = nil, limit: Int = 200) -> AsyncStream<[FileItem]> {
        SpotlightSearchRunner.search(query: query, scope: scope, limit: limit)
    }
}

public enum FinderTagManager {
    public static func tags(for uri: FileURI) -> [TagColor] {
        guard let url = uri.localFileURL else { return [] }
        let names = (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
        return names.compactMap { TagColor(finderTagName: $0) }
    }

    public static func setTags(_ tags: [TagColor], for uri: FileURI) throws {
        guard var url = uri.localFileURL else { throw VFSError.readOnlyProvider("Tags only supported for local files") }
        let existing = (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
        let preservedCustom = existing.filter { TagColor(finderTagName: $0) == nil }
        let updatedNames = preservedCustom + tags.map(\.finderTagName)
        if #available(macOS 26.0, *) {
            var values = URLResourceValues()
            values.tagNames = updatedNames
            try url.setResourceValues(values)
        } else {
            try (url as NSURL).setResourceValue(updatedNames, forKey: .tagNamesKey)
        }
    }

    @discardableResult
    public static func toggleTag(_ tag: TagColor, for uri: FileURI) throws -> [TagColor] {
        var current = tags(for: uri)
        if let idx = current.firstIndex(of: tag) {
            current.remove(at: idx)
        } else {
            current.append(tag)
        }
        try setTags(current, for: uri)
        return current
    }
}

public enum VolumeManager {
    public static func mountedVolumes() -> [MountedVolume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsLocalKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }
        return urls.compactMap { url in
            let vals = try? url.resourceValues(forKeys: Set(keys))
            let name = vals?.volumeName ?? url.lastPathComponent
            let isInternal = vals?.volumeIsInternal ?? (url.path == "/")
            let isRemovable = vals?.volumeIsRemovable ?? false
            let isEjectable = vals?.volumeIsEjectable ?? false
            let isLocal = vals?.volumeIsLocal ?? true
            let total = vals?.volumeTotalCapacity.map(Int64.init)
            let avail = vals?.volumeAvailableCapacityForImportantUsage ?? vals?.volumeAvailableCapacity.map(Int64.init)
            return MountedVolume(
                id: url.path,
                name: name.isEmpty ? "Macintosh HD" : name,
                uri: FileURI.fileURL(url),
                isInternal: isInternal,
                isRemovable: isRemovable,
                isEjectable: isEjectable,
                isNetworkVolume: !isLocal,
                totalCapacity: total,
                availableCapacity: avail
            )
        }
    }

    public static func eject(volumeURI: FileURI) async throws {
        guard let url = volumeURI.localFileURL else { throw VFSError.invalidURI(volumeURI.rawValue) }
        try await VolumeEjectBridge.eject(url: url)
    }

    public static func observeVolumeChanges() -> AsyncStream<[MountedVolume]> {
        VolumeEjectBridge.observe()
    }

    /// Returns `true` if macOS exposes a Trash directory for the volume hosting `uri`.
    /// Mounted WebDAV / FUSE / virtual cloud drives (such as 115Mac, rclone, CloudDrive2)
    /// and remote VFS schemes return `false`.
    public static func supportsTrash(for uri: FileURI) -> Bool {
        guard let url = uri.localFileURL else { return false }
        let probeURL: URL = FileManager.default.fileExists(atPath: url.path)
            ? url
            : url.deletingLastPathComponent()
        return (try? FileManager.default.url(
            for: .trashDirectory,
            in: .userDomainMask,
            appropriateFor: probeURL,
            create: false
        )) != nil
    }

    /// Returns the human-readable volume name hosting a local `FileURI` (e.g. `"115Mac"` or `"Macintosh HD"`).
    public static func volumeName(for uri: FileURI) -> String? {
        guard let url = uri.localFileURL else { return nil }
        if let name = try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName, !name.isEmpty {
            return name
        }
        let path = uri.path
        if path.hasPrefix("/Volumes/") {
            let remainder = path.dropFirst("/Volumes/".count)
            if let firstSeg = remainder.split(separator: "/").first, !firstSeg.isEmpty {
                return String(firstSeg)
            }
        }
        return nil
    }
}

public enum ICloudManager {
    public static func iCloudDriveURI() -> FileURI? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return FileURI.file(path)
    }

    public static func status(for uri: FileURI) -> ICloudStatus {
        guard let url = uri.localFileURL,
              let values = try? url.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemIsUploadingKey
              ]),
              values.isUbiquitousItem == true else {
            return .notApplicable
        }
        if values.ubiquitousItemIsDownloading == true { return .downloading }
        if values.ubiquitousItemIsUploading == true { return .uploading }
        switch values.ubiquitousItemDownloadingStatus {
        case .notDownloaded: return .notDownloaded
        case .current, .downloaded: return .current
        default: return .current
        }
    }

    public static func startDownloading(uri: FileURI) throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
    }

    public static func evictLocalCopy(uri: FileURI) throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        try FileManager.default.evictUbiquitousItem(at: url)
    }
}

// MARK: - System Cloud Drive Auto-Discovery & Custom Cloud Drive Persistence

public enum CloudDriveManager {
    /// Standard macOS File Provider cloud storage directory (`~/Library/CloudStorage`).
    public static func cloudStorageDirectoryURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory.appendingPathComponent("Library/CloudStorage", isDirectory: true)
    }

    /// Discovers installed system cloud drives:
    /// 1. iCloud Drive (`~/Library/Mobile Documents/com~apple~CloudDocs`)
    /// 2. macOS File Provider mounts inside `~/Library/CloudStorage/*` (Google Drive, OneDrive, Dropbox, Box, pCloud, etc.)
    /// 3. Classic desktop sync folders (`~/Google Drive`, `~/Dropbox`, `~/OneDrive`, `~/Box`, `~/Nutstore Files`, `~/坚果云`)
    public static func discoverSystemCloudDrives(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        excludingIDs: Set<String> = []
    ) -> [CloudDriveItem] {
        let fm = FileManager.default
        var results: [CloudDriveItem] = []
        var seenCanonicalPaths: Set<String> = []
        var detectedKindsInCloudStorage: Set<CloudDriveKind> = []

        // 1. iCloud Drive
        let iCloudURL = homeDirectory
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isICloudDir: ObjCBool = false
        if fm.fileExists(atPath: iCloudURL.path, isDirectory: &isICloudDir), isICloudDir.boolValue {
            let canonical = iCloudURL.resolvingSymlinksInPath().standardizedFileURL.path
            seenCanonicalPaths.insert(canonical)
            results.append(CloudDriveItem(
                id: "system:icloud",
                name: "iCloud Drive",
                uri: FileURI.fileURL(iCloudURL),
                kind: .iCloud,
                source: .iCloud,
                symbolName: "icloud.fill"
            ))
        }

        // 2. macOS File Provider CloudStorage (`~/Library/CloudStorage/*`)
        struct ParsedEntry {
            let url: URL
            let rawName: String
            let kind: CloudDriveKind
            let baseName: String
            let account: String?
        }

        var cloudEntries: [ParsedEntry] = []
        let cloudStorageURL = cloudStorageDirectoryURL(homeDirectory: homeDirectory)
        if let children = try? fm.contentsOfDirectory(
            at: cloudStorageURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) {
            for child in children {
                let rawName = child.lastPathComponent
                if rawName.hasPrefix(".") { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                let canonical = child.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenCanonicalPaths.insert(canonical).inserted else { continue }

                let parsed = parseCloudStorageFolderName(rawName)
                if parsed.kind != .custom {
                    detectedKindsInCloudStorage.insert(parsed.kind)
                }
                cloudEntries.append(ParsedEntry(
                    url: child,
                    rawName: rawName,
                    kind: parsed.kind,
                    baseName: parsed.baseName,
                    account: parsed.account
                ))
            }
        }

        let baseNameCounts = Dictionary(grouping: cloudEntries, by: \.baseName).mapValues(\.count)
        var detectedCloudItems: [CloudDriveItem] = cloudEntries.map { entry in
            let displayName: String
            if let account = entry.account, !account.isEmpty {
                let isDuplicateBase = (baseNameCounts[entry.baseName] ?? 0) > 1
                if isDuplicateBase {
                    displayName = "\(entry.baseName) (\(account))"
                } else if entry.kind == .oneDrive && account.lowercased() != "personal" {
                    displayName = "\(entry.baseName) - \(account)"
                } else {
                    displayName = entry.baseName
                }
            } else {
                displayName = entry.baseName
            }

            return CloudDriveItem(
                id: "system:cloudstorage:\(entry.rawName)",
                name: displayName,
                uri: FileURI.fileURL(entry.url),
                kind: entry.kind,
                source: .systemDetected,
                symbolName: entry.kind.defaultSymbolName,
                subtitle: entry.account
            )
        }

        // 3. Classic desktop sync folder fallback (skip if same canonical path or same provider already detected)
        let classicCandidates: [(relativePath: String, kind: CloudDriveKind, title: String)] = [
            ("Google Drive", .googleDrive, "Google Drive"),
            ("Dropbox", .dropbox, "Dropbox"),
            ("OneDrive", .oneDrive, "OneDrive"),
            ("Box", .box, "Box"),
            ("Box Sync", .box, "Box Sync"),
            ("pCloud Drive", .pCloud, "pCloud"),
            ("Nutstore Files", .jianguoyun, "坚果云"),
            ("坚果云", .jianguoyun, "坚果云")
        ]
        for candidate in classicCandidates {
            if detectedKindsInCloudStorage.contains(candidate.kind) { continue }
            let candidateURL = homeDirectory.appendingPathComponent(candidate.relativePath, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidateURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let canonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard seenCanonicalPaths.insert(canonical).inserted else { continue }
            detectedKindsInCloudStorage.insert(candidate.kind)
            detectedCloudItems.append(CloudDriveItem(
                id: "system:classic:\(candidate.relativePath)",
                name: candidate.title,
                uri: FileURI.fileURL(candidateURL),
                kind: candidate.kind,
                source: .systemDetected,
                symbolName: candidate.kind.defaultSymbolName
            ))
        }

        detectedCloudItems.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        results.append(contentsOf: detectedCloudItems)
        if excludingIDs.isEmpty {
            return results
        }
        return results.filter { !excludingIDs.contains($0.id) }
    }

    /// Infers a `CloudDriveKind` from a display name or folder name.
    public static func inferCloudDriveKind(from name: String) -> CloudDriveKind {
        parseCloudStorageFolderName(name).kind
    }

    /// Parses macOS `~/Library/CloudStorage` directory names (e.g. `GoogleDrive-alice@gmail.com`,
    /// `OneDrive-Personal`, `Box-Box`, `Dropbox`, `Nutstore-...`) into structured provider info.
    public static func parseCloudStorageFolderName(
        _ rawName: String
    ) -> (kind: CloudDriveKind, baseName: String, account: String?) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        func splitSuffix(after prefix: String) -> String? {
            guard lower.hasPrefix(prefix) else { return nil }
            let remainder = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "-_ ()"))
            return remainder.isEmpty ? nil : remainder
        }

        if lower.hasPrefix("googledrive") || lower.hasPrefix("google drive") {
            let suffix = splitSuffix(after: "googledrive") ?? splitSuffix(after: "google drive")
            return (.googleDrive, "Google Drive", suffix)
        }
        if lower.hasPrefix("onedrive") {
            let suffix = splitSuffix(after: "onedrive")
            return (.oneDrive, "OneDrive", suffix)
        }
        if lower.hasPrefix("dropbox") {
            let suffix = splitSuffix(after: "dropbox")
            return (.dropbox, "Dropbox", suffix)
        }
        if lower == "box" || lower.hasPrefix("box-") || lower.hasPrefix("box ") {
            let suffix = splitSuffix(after: "box")
            let cleaned = (suffix?.lowercased() == "box") ? nil : suffix
            return (.box, "Box", cleaned)
        }
        if lower.hasPrefix("pcloud") {
            let suffix = splitSuffix(after: "pcloud drive") ?? splitSuffix(after: "pcloud")
            return (.pCloud, "pCloud", suffix)
        }
        if lower.hasPrefix("nutstore") || trimmed.hasPrefix("坚果云") {
            let suffix = splitSuffix(after: "nutstore") ?? splitSuffix(after: "坚果云")
            return (.jianguoyun, "坚果云", suffix)
        }
        if lower.hasPrefix("baidunetdisk") || lower.hasPrefix("baidu") || trimmed.hasPrefix("百度网盘") {
            let suffix = splitSuffix(after: "baidunetdisk") ?? splitSuffix(after: "百度网盘")
            return (.baiduNetdisk, "百度网盘", suffix)
        }
        if lower.hasPrefix("aliyun") || lower.hasPrefix("alidrive") || trimmed.hasPrefix("阿里云盘") {
            let suffix = splitSuffix(after: "aliyundrive") ?? splitSuffix(after: "aliyun") ?? splitSuffix(after: "阿里云盘")
            return (.aliyunDrive, "阿里云盘", suffix)
        }
        if lower.hasPrefix("115") {
            let suffix = splitSuffix(after: "115网盘") ?? splitSuffix(after: "115mac") ?? splitSuffix(after: "115")
            return (.cloud115, "115网盘", suffix)
        }
        if lower.hasPrefix("quark") || trimmed.hasPrefix("夸克") {
            let suffix = splitSuffix(after: "quark") ?? splitSuffix(after: "夸克网盘") ?? splitSuffix(after: "夸克")
            return (.quark, "夸克网盘", suffix)
        }
        if lower.hasPrefix("icloud") {
            return (.iCloud, "iCloud Drive", nil)
        }
        if lower.hasPrefix("protondrive") {
            let suffix = splitSuffix(after: "protondrive")
            return (.custom, "Proton Drive", suffix)
        }

        // Generic provider inside ~/Library/CloudStorage (e.g. Nextcloud, SynologyDrive, MEGA)
        if let dashIdx = trimmed.firstIndex(of: "-") {
            let prefix = String(trimmed[..<dashIdx]).trimmingCharacters(in: .whitespaces)
            let suffix = String(trimmed[trimmed.index(after: dashIdx)...]).trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty && !suffix.isEmpty {
                return (.custom, prefix, suffix)
            }
        }
        return (.custom, trimmed, nil)
    }

    /// Watches `~/Library/CloudStorage` for newly added or removed macOS File Provider cloud drives.
    public static func observeCloudStorageChanges(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AsyncStream<[CloudDriveItem]> {
        let cloudDir = cloudStorageDirectoryURL(homeDirectory: homeDirectory)
        return AsyncStream { continuation in
            continuation.yield(discoverSystemCloudDrives(homeDirectory: homeDirectory))
            guard FileManager.default.fileExists(atPath: cloudDir.path) else {
                continuation.finish()
                return
            }
            let watchStream = DirectoryWatcher.watch(uri: FileURI.fileURL(cloudDir))
            let task = Task {
                for await _ in watchStream {
                    if Task.isCancelled { break }
                    continuation.yield(discoverSystemCloudDrives(homeDirectory: homeDirectory))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

public final class CustomCloudDriveStore: @unchecked Sendable {
    public static let shared = CustomCloudDriveStore()

    private let lock = NSLock()
    private let storageURL: URL
    private var drives: [CloudDriveItem] = []

    public init(storageURL: URL? = nil) {
        if let custom = storageURL {
            self.storageURL = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.storageURL = appSupport
                .appendingPathComponent("Folio", isDirectory: true)
                .appendingPathComponent("cloud-drives.json")
        }
        self.drives = Self.loadFromDisk(url: self.storageURL)
    }

    public func allDrives() -> [CloudDriveItem] {
        lock.withLock { drives }
    }

    public func drive(id: String) -> CloudDriveItem? {
        lock.withLock { drives.first { $0.id == id } }
    }

    public func upsert(_ drive: CloudDriveItem) throws {
        var normalized = drive
        normalized.source = .custom
        try lock.withLock {
            if let idx = drives.firstIndex(where: { $0.id == normalized.id }) {
                drives[idx] = normalized
            } else {
                drives.append(normalized)
            }
            try Self.saveToDisk(drives, url: storageURL)
        }
    }

    public func remove(id: String) throws {
        try lock.withLock {
            guard let idx = drives.firstIndex(where: { $0.id == id }) else { return }
            drives.remove(at: idx)
            try Self.saveToDisk(drives, url: storageURL)
        }
    }

    private static func loadFromDisk(url: URL) -> [CloudDriveItem] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CloudDriveItem].self, from: data)) ?? []
    }

    private static func saveToDisk(_ items: [CloudDriveItem], url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(items)
        try data.write(to: url, options: .atomic)
    }
}

/// Persists IDs of auto-detected system cloud drives (e.g. OneDrive, iCloud) that the user chose to hide from the sidebar.
public final class HiddenSystemCloudDriveStore: @unchecked Sendable {
    public static let shared = HiddenSystemCloudDriveStore()

    private let lock = NSLock()
    private let storageURL: URL
    private var hiddenSet: Set<String> = []

    public init(storageURL: URL? = nil) {
        if let custom = storageURL {
            self.storageURL = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.storageURL = appSupport
                .appendingPathComponent("Folio", isDirectory: true)
                .appendingPathComponent("hidden-cloud-drives.json")
        }
        self.hiddenSet = Self.loadFromDisk(url: self.storageURL)
    }

    public func hiddenIDs() -> Set<String> {
        lock.withLock { hiddenSet }
    }

    public func isHidden(id: String) -> Bool {
        lock.withLock { hiddenSet.contains(id) }
    }

    public func hide(id: String) throws {
        try lock.withLock {
            if hiddenSet.insert(id).inserted {
                try Self.saveToDisk(hiddenSet, url: storageURL)
            }
        }
    }

    public func unhide(id: String) throws {
        try lock.withLock {
            if hiddenSet.remove(id) != nil {
                try Self.saveToDisk(hiddenSet, url: storageURL)
            }
        }
    }

    public func clearAll() throws {
        try lock.withLock {
            guard !hiddenSet.isEmpty else { return }
            hiddenSet.removeAll()
            try Self.saveToDisk(hiddenSet, url: storageURL)
        }
    }

    private static func loadFromDisk(url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(list)
    }

    private static func saveToDisk(_ ids: Set<String>, url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Array(ids).sorted())
        try data.write(to: url, options: .atomic)
    }
}

/// Caches recursive directory sizes with directory-mtime validation, an explicit invalidation
/// version, ancestor-aware invalidation, and a per-URI compute generation.
///
/// Every cache entry records:
/// - the directory's own modification timestamp observed at computation time,
/// - the invalidation version of that directory at computation time, and
/// - the per-URI compute generation that produced it.
///
/// A directory's mtime changes whenever entries are added, removed, or renamed directly inside
/// it, so a cache hit recomputes (and `cachedSize` reports `nil`) as soon as that happens. Changes
/// that do not touch a directory's own mtime — a file growing in place, or entries changing
/// inside a nested subdirectory — are covered by explicit invalidation:
/// `invalidate(uri:)` drops the URI and all of its ancestors and records a new
/// `invalidationVersion` for them, so ancestor folder sizes are recomputed on the next read.
/// Unrelated directories keep their cached entries and stay fresh.
///
/// `size(for:forceRefresh:)` / `cachedSize(for:forceRefresh:)` accept `forceRefresh: true` to
/// bypass the cache and recompute even when the mtime and version still look fresh (used by the
/// Inspector when the pane's refresh epoch or a same-URI content fingerprint changes).
///
/// Each computation on a URI starts a new monotonic compute generation. A computation may write
/// the cache only if it is still the URI's latest generation, its invalidation version is still
/// current, and the directory mtime was stable; a late-returning older request can therefore
/// never overwrite the result of a newer `forceRefresh`. `cachedSize(forceRefresh: true)` and
/// `clearCache()` also supersede older in-flight computations.
///
/// Cache entries whose recorded version or compute generation no longer matches are rejected, for
/// example a computation that was in flight while its URI (or an ancestor) was invalidated.
public actor FolderSizeCalculator {
    public static let shared = FolderSizeCalculator()

    /// Exact directory modification stamp captured from `stat(2)`.
    private struct DirectoryStamp: Equatable, Sendable {
        let seconds: Int64
        let nanoseconds: Int64
    }

    private struct CacheEntry {
        let size: Int64
        /// Directory mtime observed when `size` was computed. `nil` when the URI was not a
        /// directory at computation time; such entries are never considered fresh.
        let directoryStamp: DirectoryStamp?
        /// Per-URI invalidation version this entry was computed under. The entry is fresh only
        /// while its URI's current version still matches.
        let version: UInt64
        /// Per-URI compute generation that produced this entry. The entry is fresh only while it
        /// is still the URI's latest compute generation.
        let computeGeneration: UInt64
        let timestamp: Date
    }

    private var cache: [FileURI: CacheEntry] = [:]
    private var lruOrder: [FileURI] = []
    /// Last invalidation version recorded for a URI while it has a cached entry or an in-flight
    /// computation. Unrelated URIs are absent (version 0), which keeps their entries fresh across
    /// invalidations of other paths.
    private var uriVersions: [FileURI: UInt64] = [:]
    /// Number of concurrent `size(for:)` computations per URI. Used to reject computations that
    /// were in flight when their URI was invalidated, and to prune bookkeeping safely.
    private var inFlight: [FileURI: Int] = [:]
    /// Set by `clearCache()`; makes every entry and in-flight computation from before the clear
    /// stale without per-URI bookkeeping.
    private var cacheGeneration: UInt64 = 0
    /// Latest compute generation issued for each URI that has a cached entry or an in-flight
    /// computation. A computation may write the cache only while it is still this latest value.
    private var latestComputeGeneration: [FileURI: UInt64] = [:]
    /// Global monotonic counter backing `latestComputeGeneration`.
    private var computeGenerationCounter: UInt64 = 0
    /// Bumped by `clearCache()`; computations issued at or before this counter are rejected even
    /// if their per-URI entry was already pruned.
    private var computeEpoch: UInt64 = 0
    private let maxEntries: Int

    private let enumerationHookLock = OSAllocatedUnfairLock<(@Sendable (FileURI) async -> Void)?>(initialState: nil)

    /// Instance-level test hook invoked after a computation has enumerated the directory (its
    /// total is computed) and before it writes the cache or returns. `nil` in production.
    ///
    /// Guarded by a lock (not actor-isolated) so tests can install it without an actor hop. It is
    /// per-instance — never process-global state — so parallel tests stay isolated, and it does
    /// not alter cache decisions.
    nonisolated public var enumerationHook: (@Sendable (FileURI) async -> Void)? {
        get { enumerationHookLock.withLock { $0 } }
        set { enumerationHookLock.withLock { $0 = newValue } }
    }

    /// Monotonic counter bumped by `invalidate(uri:)`, `invalidateAffectedDirectories(for:)` and
    /// `clearCache()`. Read it to detect whether a recomputation is warranted.
    public private(set) var invalidationVersion: UInt64 = 0

    public init(maxEntries: Int = 512) {
        self.maxEntries = max(1, maxEntries)
    }

    /// Number of cached directory sizes (diagnostics / tests).
    public var cachedEntryCount: Int { cache.count }

    /// Number of `size(for:)` computations currently in flight (diagnostics / tests).
    public var inFlightCount: Int { inFlight.values.reduce(0, +) }

    /// Number of URIs currently tracked by the per-URI compute-generation map (diagnostics /
    /// tests; stays bounded by cached entries plus in-flight computations).
    public var trackedComputeGenerationCount: Int { latestComputeGeneration.count }

    /// Returns the cached size while the directory's own mtime, invalidation version and compute
    /// generation still match the values recorded at computation time.
    ///
    /// With `forceRefresh: true` the cached entry is bypassed and evicted, the URI's compute
    /// generation advances so any older in-flight computation cannot write later, and `nil` is
    /// returned so the caller recomputes (`size(for:forceRefresh: true)`). A stale entry is
    /// always evicted and reported as `nil` instead of serving a stale size.
    public func cachedSize(for uri: FileURI, forceRefresh: Bool = false) -> Int64? {
        if forceRefresh {
            removeEntry(uri)
            _ = issueComputeGeneration(for: uri)
            pruneBookkeepingIfUnused(uri)
            return nil
        }
        guard let entry = cache[uri] else { return nil }
        guard isFresh(entry, for: uri) else {
            removeEntry(uri)
            pruneBookkeepingIfUnused(uri)
            return nil
        }
        touchLRU(uri)
        return entry.size
    }

    /// Drops the cached size for `uri` **and all of its ancestors**, so a nested change forces
    /// ancestor folder sizes to be recomputed. For example, invalidating
    /// `file:///a/b/c/file.txt` drops `/a/b/c`, `/a/b`, `/a`, and `/`.
    ///
    /// Bumps `invalidationVersion` and records the new version for the affected URIs only;
    /// unrelated directories remain cached and fresh. In-flight computations for the affected
    /// URIs are rejected when they finish.
    public func invalidate(uri: FileURI) {
        invalidationVersion &+= 1
        invalidateChain(of: uri, version: invalidationVersion)
    }

    /// Convenience for mutation batches: invalidates every affected directory for each URI (the
    /// URI itself plus all of its ancestors) with a single `invalidationVersion` bump.
    public func invalidateAffectedDirectories(for uris: [FileURI]) {
        invalidationVersion &+= 1
        let version = invalidationVersion
        for uri in uris {
            invalidateChain(of: uri, version: version)
        }
    }

    /// Drops every cached size. Bumps `invalidationVersion`, starts a new cache generation and a
    /// new compute epoch so computations that were in flight before the clear cannot repopulate
    /// the cache with pre-clear results.
    public func clearCache() {
        invalidationVersion &+= 1
        cacheGeneration = invalidationVersion
        cache.removeAll()
        lruOrder.removeAll()
        uriVersions.removeAll()
        computeGenerationCounter &+= 1
        computeEpoch = computeGenerationCounter
        latestComputeGeneration.removeAll()
    }

    /// Computes (or returns a fresh cached) recursive size for `uri`.
    ///
    /// With `forceRefresh: true` any existing entry is evicted and the size is recomputed even
    /// when the mtime/version still look fresh.
    public func size(for uri: FileURI, forceRefresh: Bool = false) async throws -> Int64 {
        if forceRefresh {
            removeEntry(uri)
        } else if let entry = cache[uri] {
            if isFresh(entry, for: uri) {
                touchLRU(uri)
                return entry.size
            }
            removeEntry(uri)
        }

        guard let url = uri.localFileURL else {
            pruneBookkeepingIfUnused(uri)
            throw VFSError.invalidURI(uri.rawValue)
        }

        // Capture the invalidation version and issue this computation's per-URI generation before
        // the first suspension. Only the URI's latest generation may write the cache, so a
        // late-returning older request cannot overwrite a newer computation's result.
        let versionAtStart = currentVersion(for: uri)
        let requestGeneration = issueComputeGeneration(for: uri)
        inFlight[uri, default: 0] += 1
        defer { endInFlight(uri) }

        // Capture the directory mtime before enumerating. If it changes while we walk the tree,
        // the observed total may be inconsistent, so the result is returned but not cached.
        let stampBefore = Self.directoryStamp(for: url)
        let total = try await Task.detached(priority: .utility) { () -> Int64 in
            var sum: Int64 = 0
            let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
            guard let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: keys,
                options: [],
                errorHandler: { _, _ in true }
            ) else {
                return 0
            }
            while let obj = enumerator.nextObject() as? URL {
                try Task.checkCancellation()
                let vals = try? obj.resourceValues(forKeys: Set(keys))
                if vals?.isRegularFile == true {
                    sum += Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
                }
            }
            return sum
        }.value

        // Instance-level test hook: runs after enumeration (the total is computed) and before the
        // cache write, letting tests deterministically order two concurrent computations.
        if let hook = enumerationHook {
            await hook(uri)
        }

        // Only cache when the directory did not change during enumeration, is still a directory,
        // was not invalidated while computing, and this request is still the URI's latest compute
        // generation (a newer forceRefresh / cachedSize(forceRefresh:) / clearCache supersedes it).
        if let stampBefore,
           stampBefore == Self.directoryStamp(for: url),
           currentVersion(for: uri) == versionAtStart,
           isLatestComputeGeneration(requestGeneration, for: uri) {
            storeLRU(
                uri: uri,
                size: total,
                directoryStamp: stampBefore,
                version: versionAtStart,
                computeGeneration: requestGeneration
            )
        }
        return total
    }

    // MARK: - Cache Internals

    private func isFresh(_ entry: CacheEntry, for uri: FileURI) -> Bool {
        guard entry.version == currentVersion(for: uri) else { return false }
        guard let latest = latestComputeGeneration[uri], latest == entry.computeGeneration else {
            return false
        }
        guard let stored = entry.directoryStamp else { return false }
        guard let current = Self.directoryStamp(for: uri) else { return false }
        return current == stored
    }

    /// Current invalidation version for `uri`: the last invalidation recorded for it (or an
    /// ancestor), or the cache generation after a `clearCache()`.
    private func currentVersion(for uri: FileURI) -> UInt64 {
        max(uriVersions[uri] ?? 0, cacheGeneration)
    }

    /// Starts a new monotonic compute generation for `uri` and records it as the latest. Returns
    /// the generation the caller must still hold when it attempts to write the cache.
    private func issueComputeGeneration(for uri: FileURI) -> UInt64 {
        computeGenerationCounter &+= 1
        latestComputeGeneration[uri] = computeGenerationCounter
        return computeGenerationCounter
    }

    /// True only for a computation that is still the URI's latest generation and was started
    /// after the most recent `clearCache()`.
    private func isLatestComputeGeneration(_ generation: UInt64, for uri: FileURI) -> Bool {
        generation > computeEpoch && latestComputeGeneration[uri] == generation
    }

    private func invalidateChain(of uri: FileURI, version: UInt64) {
        var current = uri
        var visited: Set<FileURI> = []
        while visited.insert(current).inserted {
            removeEntry(current)
            uriVersions[current] = version
            pruneBookkeepingIfUnused(current)
            let parent = current.deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
    }

    /// Drops per-URI version and compute-generation bookkeeping once the URI has neither a cached
    /// entry nor an in-flight computation. Keeps both maps bounded while preserving rejection of
    /// in-flight computations.
    private func pruneBookkeepingIfUnused(_ uri: FileURI) {
        guard cache[uri] == nil, inFlight[uri] == nil else { return }
        uriVersions.removeValue(forKey: uri)
        latestComputeGeneration.removeValue(forKey: uri)
    }

    private func endInFlight(_ uri: FileURI) {
        if let count = inFlight[uri] {
            if count <= 1 {
                inFlight.removeValue(forKey: uri)
            } else {
                inFlight[uri] = count - 1
            }
        }
        pruneBookkeepingIfUnused(uri)
    }

    private static func directoryStamp(for uri: FileURI) -> DirectoryStamp? {
        guard let url = uri.localFileURL else { return nil }
        return directoryStamp(for: url)
    }

    private static func directoryStamp(for url: URL) -> DirectoryStamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return DirectoryStamp(
            seconds: Int64(info.st_mtimespec.tv_sec),
            nanoseconds: Int64(info.st_mtimespec.tv_nsec)
        )
    }

    private func removeEntry(_ uri: FileURI) {
        cache.removeValue(forKey: uri)
        lruOrder.removeAll { $0 == uri }
    }

    private func touchLRU(_ uri: FileURI) {
        lruOrder.removeAll { $0 == uri }
        lruOrder.append(uri)
    }

    private func storeLRU(
        uri: FileURI,
        size: Int64,
        directoryStamp: DirectoryStamp,
        version: UInt64,
        computeGeneration: UInt64
    ) {
        cache[uri] = CacheEntry(
            size: size,
            directoryStamp: directoryStamp,
            version: version,
            computeGeneration: computeGeneration,
            timestamp: Date()
        )
        touchLRU(uri)
        while lruOrder.count > maxEntries {
            let oldest = lruOrder.removeFirst()
            cache.removeValue(forKey: oldest)
            pruneBookkeepingIfUnused(oldest)
        }
    }
}

public actor GitStatusActor {
    public static let shared = GitStatusActor()
    private var cache: [FileURI: (summary: GitRepoSummary, fetchedAt: Date)] = [:]

    public init() {}

    public func invalidate(directoryURI: FileURI) {
        cache.removeValue(forKey: directoryURI)
    }

    public func clearCache() {
        cache.removeAll()
    }

    public func repoSummary(for directoryURI: FileURI, forceRefresh: Bool = false) async -> GitRepoSummary? {
        if !forceRefresh, let cached = cache[directoryURI], Date().timeIntervalSince(cached.fetchedAt) < 2.0 {
            return cached.summary
        }
        guard let url = directoryURI.localFileURL else { return nil }
        guard let summary = await GitStatusProbe.probe(at: url) else { return nil }
        cache[directoryURI] = (summary, Date())
        return summary
    }
}

public enum FileHashCalculator {
    public static func sha256(for uri: FileURI, router: VFSRouter = .shared) async throws -> String {
        let reader = try await router.openReadStream(at: uri)
        var hasher = SHA256()
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            try await reader.close()
        } catch {
            try? await reader.close()
            throw error
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func md5(for uri: FileURI, router: VFSRouter = .shared) async throws -> String {
        let reader = try await router.openReadStream(at: uri)
        var hasher = Insecure.MD5()
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            try await reader.close()
        } catch {
            try? await reader.close()
            throw error
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

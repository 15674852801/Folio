import Foundation

/// Central Virtual File System router dispatching operations by `FileURI.scheme`.
public final class VFSRouter: @unchecked Sendable {
    public static let shared = VFSRouter(registerDefaults: true)

    private let lock = NSLock()
    private var providers: [FileScheme: any FileSystemProvider] = [:]

    public init(registerDefaults: Bool = true) {
        if registerDefaults {
            let local = LocalFileProvider()
            let archive = ArchiveFileProvider()
            let store = RemoteBookmarkStore.shared
            register(local)
            register(archive)
            register(RemoteFileProvider(scheme: .sftp, bookmarkStore: store))
            register(RemoteFileProvider(scheme: .webdav, bookmarkStore: store))
            register(RemoteFileProvider(scheme: .s3, bookmarkStore: store))
            register(RemoteFileProvider(scheme: .smb, bookmarkStore: store))
        }
    }

    public func register(_ provider: any FileSystemProvider) {
        lock.withLock {
            providers[provider.scheme] = provider
        }
    }

    public func provider(for scheme: FileScheme) throws -> any FileSystemProvider {
        guard let provider = lock.withLock({ providers[scheme] }) else {
            throw VFSError.unsupportedScheme(scheme.rawValue)
        }
        return provider
    }

    public func provider(for uri: FileURI) throws -> any FileSystemProvider {
        try provider(for: uri.scheme)
    }

    public func capabilities(for uri: FileURI) -> ProviderCapabilities {
        (try? provider(for: uri).capabilities) ?? []
    }

    // MARK: - Unified Forwarding API

    public func listDirectory(at uri: FileURI, options: ListOptions = .default) -> AsyncThrowingStream<[FileItem], Error> {
        do {
            let p = try provider(for: uri)
            return p.listDirectory(at: uri, options: options)
        } catch {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: error)
            }
        }
    }

    public func listAllItems(at uri: FileURI, options: ListOptions = .default) async throws -> [FileItem] {
        try Task.checkCancellation()
        var collected: [FileItem] = []
        for try await batch in listDirectory(at: uri, options: options) {
            try Task.checkCancellation()
            collected.append(contentsOf: batch)
        }
        try Task.checkCancellation()
        return options.sort(collected)
    }

    public func metadata(for uri: FileURI) async throws -> FileItem {
        try await provider(for: uri).metadata(for: uri)
    }

    /// Three-state existence probe. Returns `nil` only when the target provider positively
    /// reports not-found; transport, auth, timeout and parse failures are rethrown.
    public func probeItem(at uri: FileURI) async throws -> FileItem? {
        try await provider(for: uri).probeItem(at: uri)
    }

    public func exists(at uri: FileURI) async -> Bool {
        guard let p = try? provider(for: uri) else { return false }
        return await p.exists(at: uri)
    }

    public func watchDirectory(at uri: FileURI) -> AsyncStream<FileSystemEvent> {
        guard let p = try? provider(for: uri) else {
            return AsyncStream { $0.finish() }
        }
        return p.watchDirectory(at: uri)
    }

    public func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        try await provider(for: uri).openReadStream(at: uri)
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64? = nil) async throws -> any FileWriteStream {
        try await provider(for: uri).openWriteStream(at: uri, expectedSize: expectedSize)
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64? = nil, exclusive: Bool) async throws -> any FileWriteStream {
        try await provider(for: uri).openWriteStream(at: uri, expectedSize: expectedSize, exclusive: exclusive)
    }

    public func createDirectory(at uri: FileURI) async throws {
        try await provider(for: uri).createDirectory(at: uri)
    }

    public func createDirectoryExclusive(at uri: FileURI) async throws {
        try await provider(for: uri).createDirectoryExclusive(at: uri)
    }

    public func createFile(at uri: FileURI, contents: Data = Data()) async throws {
        try await provider(for: uri).createFile(at: uri, contents: contents)
    }

    public func createFileExclusive(at uri: FileURI, contents: Data) async throws {
        try await provider(for: uri).createFileExclusive(at: uri, contents: contents)
    }

    public func move(from source: FileURI, to destination: FileURI) async throws {
        // R4-06: real SFTP cannot atomically commit a destructive move or write back an undo, so
        // refuse before deleting anything; use copy + confirm + delete instead.
        try SafeMovePolicy.ensureSafeMove(from: source, to: destination)
        // Local file moves (including cross-volume fallback) are handled natively by LocalFileProvider.
        if source.isLocal && destination.isLocal {
            try await provider(for: source).move(from: source, to: destination)
            return
        }
        // Remote same-connection moves use the provider's native exclusive rename/MOVE.
        if source.isRemote && destination.isRemote && source.isSameRemoteConnection(as: destination) {
            try await provider(for: source).moveExclusive(from: source, to: destination)
            return
        }
        // Cross-connection (same protocol, different bookmark) and cross-scheme moves: stage a
        // verified copy on the destination, commit it exclusively, then clean up ONLY the copied
        // source members (R2-01/R2-02).
        try await crossConnectionMove(from: source, to: destination)
    }

    /// Exclusive move: never overwrites an existing destination. Local uses `RENAME_EXCL`; remote
    /// same-connection moves probe + native exclusive rename; cross-connection moves commit via an
    /// exclusive staging rename.
    public func moveExclusive(from source: FileURI, to destination: FileURI) async throws {
        // R4-06: reject destructive moves involving SFTP before any exclusive/staged operation.
        try SafeMovePolicy.ensureSafeMove(from: source, to: destination)
        // Local exclusive moves go straight through the provider's `RENAME_EXCL` primitive so a
        // racing target can never be replaced in the window between a check and a rename.
        if source.isLocal && destination.isLocal {
            try await provider(for: source).moveExclusive(from: source, to: destination)
            return
        }
        try await move(from: source, to: destination)
    }

    /// R6-01: source-version-constrained exclusive move. Rejects SFTP destructive moves and
    /// delegates to the provider's native conditional primitive (S3: copy-source-if-match +
    /// If-Match DELETE; others: strong identity check + moveExclusive).
    public func moveExclusiveIfSourceMatches(
        from source: FileURI,
        to destination: FileURI,
        expectedSourceIdentity: String
    ) async throws {
        try SafeMovePolicy.ensureSafeMove(from: source, to: destination)
        try await provider(for: source).moveExclusiveIfSourceMatches(
            from: source,
            to: destination,
            expectedSourceIdentity: expectedSourceIdentity
        )
    }

    public func copy(from source: FileURI, to destination: FileURI) async throws {
        if source.isLocal && destination.isLocal {
            try await provider(for: source).copy(from: source, to: destination)
            return
        }
        // Non-local copies stage into a task-owned sibling, verify, then commit exclusively so a
        // racing target is never overwritten and failure cleanup only removes our staging tree.
        _ = try await copyTreeStaged(from: source, to: destination)
    }

    public func createSymbolicLink(at uri: FileURI, target: String) async throws {
        try await provider(for: uri).createSymbolicLink(at: uri, target: target)
    }

    // MARK: - Staged Cross-Connection Copy / Move (R2-01 / R2-02 / R2-04 / R2-13)

    private static func stagingURI(for destination: FileURI, isDirectory: Bool) -> FileURI {
        let parent = destination.deletingLastPathComponent
        let token = String(UUID().uuidString.prefix(8))
        // Keep the original name as a prefix so diagnostics/tests that match on the target name
        // still identify the staged transfer; the ".folio-transfer-tmp-" token marks it as ours.
        let name = "\(destination.lastPathComponent).folio-transfer-tmp-\(token)"
        return parent.appendingPathComponent(name, isDirectory: isDirectory || destination.isS3DirectoryPrefix)
    }

    private func ensureParentDirectoryExists(for uri: FileURI) async throws {
        let parent = uri.deletingLastPathComponent
        if let parentItem = try await probeItem(at: parent) {
            guard parentItem.isPhysicalDirectory else {
                throw VFSError.notADirectory(parent)
            }
        } else {
            try await createDirectory(at: parent)
        }
    }

    /// Stages a verified recursive copy at a sibling of `destination`, then commits it with an
    /// exclusive move. Returns the manifest of copied source members.
    ///
    /// Only objects actually created by this task are cleaned up on failure (StagingOwnership,
    /// R3-04); `alreadyExists` at staging creation or a racing commit never deletes the competing
    /// object.
    private func copyTreeStaged(from source: FileURI, to destination: FileURI) async throws -> CopiedTreeManifest {
        let srcMeta = try await metadata(for: source)
        try await ensureParentDirectoryExists(for: destination)
        let staging = Self.stagingURI(for: destination, isDirectory: srcMeta.isPhysicalDirectory)
        let ownership = StagingOwnership(uri: staging)
        do {
            let manifest = try await copyTree(from: source, to: staging, sourceMeta: srcMeta, ownership: ownership)
            try await commitStagedExclusive(staging: staging, destination: destination, ownership: ownership)
            return manifest
        } catch {
            await ownership.cleanup(router: self)
            throw error
        }
    }

    private func commitStagedExclusive(
        staging: FileURI,
        destination: FileURI,
        ownership: StagingOwnership
    ) async throws {
        // Staging is a sibling of the destination, so this is always a same-connection move.
        // R4-04: prove the staging root is still ours before committing it; otherwise a replaced
        // directory/file could be published at the destination.
        guard await ownership.verifyOwnership(router: self) else {
            throw VFSError.ioError("暂存对象已不属于当前任务或已被替换，已拒绝提交：\(staging.displayPath)")
        }
        do {
            try await provider(for: destination).moveExclusive(from: staging, to: destination)
        } catch let partial as S3PrefixMovePartialError {
            // R3-11: restore the staging tree from the copied destination objects and remove the
            // extra destination copies; the caller's ownership cleanup then removes the restored
            // staging tree, leaving the original source untouched and the target absent.
            let failures = await S3PartialMoveCompensator.compensate(partial, router: self)
            if failures.isEmpty { throw partial }
            throw VFSError.ioError(
                "对象存储目录提交部分失败且自动补偿未完全成功：\(partial.localizedDescription)；\(failures.joined(separator: "；"))"
            )
        }
        // The commit succeeded. Remove the remote staging directory's in-tree ownership marker from
        // the committed destination before any source cleanup (R4-04).
        guard await ownership.finishCommit(router: self, target: destination) else {
            throw VFSError.ioError("目标已提交但无法移除暂存归属标记，请检查目标目录：\(destination.displayPath)")
        }
    }

    private func crossConnectionMove(from source: FileURI, to destination: FileURI) async throws {
        let srcMeta = try await metadata(for: source)
        try await ensureParentDirectoryExists(for: destination)
        let staging = Self.stagingURI(for: destination, isDirectory: srcMeta.isPhysicalDirectory)
        let ownership = StagingOwnership(uri: staging)
        let manifest: CopiedTreeManifest
        do {
            manifest = try await copyTree(from: source, to: staging, sourceMeta: srcMeta, ownership: ownership)
            try await commitStagedExclusive(staging: staging, destination: destination, ownership: ownership)
        } catch {
            await ownership.cleanup(router: self)
            throw error
        }
        // Destination is committed. Clean up only the exact copied source members whose identity is
        // still unchanged; the committed destination is never removed if source cleanup fails.
        let report = await SourceTreeCleaner.cleanup(sourceRoot: source, manifest: manifest, router: self)
        if !report.isComplete {
            throw VFSError.ioError("目标已完整提交，但源位置未能完全清理：\(report.summary)")
        }
    }

    /// Recursive verified copy that records exactly which members were copied (with per-member
    /// source identity, R3-01). Every directory and file is created exclusively at every level
    /// (R3-07). Symlinks are recreated as links only when the target advertises `.symlinks` and the
    /// link target is known; a symlink with no target is refused rather than byte-copied (R3-14).
    private func copyTree(
        from source: FileURI,
        to destination: FileURI,
        sourceMeta: FileItem?,
        ownership: StagingOwnership?
    ) async throws -> CopiedTreeManifest {
        let meta: FileItem
        if let sourceMeta {
            meta = sourceMeta
        } else {
            meta = try await metadata(for: source)
        }
        let isStagingRoot = ownership?.uri == destination
        let rootOwnership = isStagingRoot ? ownership : nil
        let rootIdentity = CopiedMemberIdentity.capture(item: meta)
        if meta.isSymbolicLink {
            guard let target = meta.symlinkTarget, !target.isEmpty else {
                throw VFSError.unsupportedOperation(
                    "符号链接缺少可验证的目标信息，已拒绝复制「\(source.displayPath)」以免退化为字节复制而破坏链接"
                )
            }
            guard capabilities(for: destination).contains(.symlinks) else {
                throw VFSError.unsupportedOperation(
                    "目标文件系统不支持重建符号链接，已拒绝复制「\(source.displayPath)」以免破坏链接或丢失指向"
                )
            }
            try await createSymbolicLink(at: destination, target: target)
            if let rootOwnership {
                if destination.isLocal {
                    rootOwnership.markCreated(identity: CopiedMemberIdentity.captureLocalForStaging(uri: destination))
                } else if let stagedMeta = try? await probeItem(at: destination) {
                    rootOwnership.markCreated(identity: CopiedMemberIdentity.capture(item: stagedMeta))
                }
            }
            return CopiedTreeManifest.singleFile(identity: rootIdentity)
        }
        if meta.isPhysicalDirectory {
            // Exclusive creation at every level: a case-folded collision must abort, never merge.
            try await createDirectoryExclusive(at: destination)
            if let rootOwnership {
                if destination.isLocal {
                    rootOwnership.markCreated(identity: CopiedMemberIdentity.captureLocalForStaging(uri: destination))
                } else {
                    // R5-05: remote staging directories are proven by a unique in-tree ownership
                    // marker; failure aborts immediately before any member is copied.
                    try await rootOwnership.writeOwnershipMarker(router: self)
                }
            }
            let children = try await listAllItems(at: source, options: ListOptions(includeHidden: true))
            var childManifests: [(name: String, manifest: CopiedTreeManifest)] = []
            for child in children {
                try Task.checkCancellation()
                let childDest = destination.appendingPathComponent(child.name, isDirectory: child.isPhysicalDirectory)
                let manifest = try await copyTree(from: child.uri, to: childDest, sourceMeta: child, ownership: nil)
                childManifests.append((child.name, manifest))
            }
            try LocalAttributePreserver.apply(from: meta, to: destination)
            rootOwnership?.refreshLocalIdentityAfterMetadataApply()
            return CopiedTreeManifest.directory(children: childManifests, rootIdentity: rootIdentity)
        }
        return try await copyFileStreaming(
            from: source,
            to: destination,
            sourceMeta: meta,
            identity: rootIdentity,
            ownership: rootOwnership
        )
    }

    private func copyFileStreaming(
        from source: FileURI,
        to destination: FileURI,
        sourceMeta: FileItem,
        identity: CopiedMemberIdentity,
        ownership: StagingOwnership?
    ) async throws -> CopiedTreeManifest {
        let reader = try await openReadStream(at: source)
        let readerTotal = reader.totalBytes
        try CopyLengthValidator.validateDeclaredSizes(sourceSize: sourceMeta.size, readerTotal: readerTotal)
        let writer: any FileWriteStream
        do {
            writer = try await openWriteStream(
                at: destination,
                expectedSize: sourceMeta.size ?? readerTotal,
                exclusive: true
            )
        } catch {
            try? await reader.close()
            throw error
        }
        // A local exclusive stream created the destination at open; record ownership immediately.
        if destination.isLocal {
            ownership?.markCreated(identity: CopiedMemberIdentity.captureLocalForStaging(uri: destination))
        }
        var written: Int64 = 0
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                try await writer.write(chunk)
                written += Int64(chunk.count)
            }
            try CopyLengthValidator.validate(actual: written, sourceSize: sourceMeta.size, readerTotal: readerTotal)
            try await writer.close()
            try? await reader.close()
        } catch {
            try? await reader.close()
            await writer.abort()
            // Never delete the destination here: for remote providers a failed close may mean a
            // competing target won the race (R3-04). Local streams clean their own file on abort;
            // outer StagingOwnership cleanup handles owned staging trees.
            throw error
        }
        if !destination.isLocal {
            // Remote target only exists after a successful close. Only claim ownership when the
            // identity probe succeeds; an unverifiable staging object must not be claimed/deleted.
            if let stagedItem = try? await probeItem(at: destination) {
                ownership?.markCreated(identity: CopiedMemberIdentity.capture(item: stagedItem))
            }
        }
        try LocalAttributePreserver.apply(from: sourceMeta, to: destination)
        ownership?.refreshLocalIdentityAfterMetadataApply()
        return CopiedTreeManifest.singleFile(identity: identity)
    }

    /// Deletes a directory only when it is confirmed to be empty (`rmdir` semantics).
    public func removeEmptyDirectory(at uri: FileURI) async throws {
        try await provider(for: uri).removeEmptyDirectory(at: uri)
    }

    public func removeNonDirectoryItem(at uri: FileURI) async throws {
        try await provider(for: uri).removeNonDirectoryItem(at: uri)
    }

    public func deletePermanentlyIfMatches(at uri: FileURI, expectedIdentity: String) async throws {
        try await provider(for: uri).deletePermanentlyIfMatches(at: uri, expectedIdentity: expectedIdentity)
    }

    /// True when the target filesystem exposes a usable Trash for `uri`: provider capability
    /// `.trash` plus, for local volumes, a real macOS Trash directory on that volume.
    public func supportsTrash(for uri: FileURI) -> Bool {
        guard capabilities(for: uri).contains(.trash) else { return false }
        if uri.isLocal {
            return VolumeManager.supportsTrash(for: uri)
        }
        return true
    }

    /// True when every item can be moved/cut: the source provider must advertise `.move`.
    /// Read-only archives and other non-movable sources return `false`.
    public func canCut(uris: [FileURI]) -> Bool {
        guard !uris.isEmpty else { return false }
        // R4-06: real SFTP moves cannot be committed/undone safely, so SFTP items are never
        // cuttable (drag/drop degrades to copy). Other providers keep the `.move` capability rule.
        return uris.allSatisfy { uri in
            guard capabilities(for: uri).contains(.move) else { return false }
            if let remote = try? provider(for: uri) as? RemoteFileProvider, remote.scheme == .sftp {
                return false
            }
            return uri.scheme != .sftp
        }
    }

    public func trash(itemAt uri: FileURI) async throws {
        try await provider(for: uri).trash(itemAt: uri)
    }

    public func deletePermanently(itemAt uri: FileURI) async throws {
        try await provider(for: uri).deletePermanently(itemAt: uri)
    }

    public func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        try await provider(for: uri).materializeToLocalTemp(uri: uri)
    }

    // MARK: - Archive Filename Encoding Override

    /// Returns the manual filename-encoding override currently selected for the archive behind
    /// `uri`. Non-archive URIs have no archive encoding and always report `.auto`.
    public func archiveEncodingOverride(for uri: FileURI) -> ArchiveFilenameEncodingOverride {
        guard uri.isArchive, let hostPath = uri.archiveHostPath else { return .auto }
        if let archive = archiveFileProvider() {
            return archive.encodingOverride(forArchivePath: hostPath)
        }
        return ArchiveEncodingRegistry.shared.override(forArchivePath: hostPath)
    }

    /// Selects a manual filename-encoding override for the archive behind `uri`.
    ///
    /// The override is stored in the shared `ArchiveEncodingRegistry` (keyed by the canonical host
    /// path), so every provider, browser pane and `ArchiveUtility.extract` call observes it, and
    /// the provider's cached index is invalidated so the next listing rebuilds immediately with
    /// the chosen codec. Non-archive URIs are a no-op.
    public func setArchiveEncodingOverride(_ override: ArchiveFilenameEncodingOverride, for uri: FileURI) {
        guard uri.isArchive, let hostPath = uri.archiveHostPath else { return }
        if let archive = archiveFileProvider() {
            archive.setEncodingOverride(override, forArchivePath: hostPath)
        } else {
            ArchiveEncodingRegistry.shared.setOverride(override, forArchivePath: hostPath)
        }
    }

    private func archiveFileProvider() -> ArchiveFileProvider? {
        lock.withLock { providers[.archive] as? ArchiveFileProvider }
    }

    /// Tears down network sessions, unmounts SMB shares, and clears temp caches for a remote bookmark.
    public func disconnectRemote(bookmark: RemoteBookmark) async {
        if let remoteProvider = (try? provider(for: bookmark.protocolType.fileScheme)) as? RemoteFileProvider {
            await remoteProvider.disconnect(bookmark: bookmark)
        }
    }

    /// Returns true if both URIs are local files residing on the same macOS volume (supports O(1) atomic rename).
    /// Falls back to POSIX `st_dev` comparison when `volumeIdentifierKey` is unavailable (e.g. FUSE / WebDAV mounts).
    public func isSameVolume(source: FileURI, destination: FileURI) -> Bool {
        guard let srcURL = source.localFileURL, let dstURL = destination.localFileURL else {
            // Remote: only the exact same connection (scheme + bookmark/host identity) shares a
            // file system. Two bookmarks for the same protocol are independent servers/accounts.
            return source.isSameRemoteConnection(as: destination)
        }
        let dstParent = dstURL.deletingLastPathComponent()
        if let srcVol = try? srcURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject,
           let dstVol = try? dstParent.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject {
            return srcVol.isEqual(dstVol)
        }
        var srcStat = stat()
        var dstStat = stat()
        if Darwin.lstat(srcURL.path, &srcStat) == 0 &&
           Darwin.lstat(dstParent.resolvingSymlinksInPath().path, &dstStat) == 0 {
            return srcStat.st_dev == dstStat.st_dev
        }
        return false
    }
}

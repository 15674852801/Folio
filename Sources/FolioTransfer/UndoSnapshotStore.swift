import CryptoKit
import FolioCore
import Foundation

/// Managed on-disk store for the restorable snapshots taken when undoing a "create file"
/// transaction.
///
/// The audit fix requires that undoing a created file never loses later edits, regardless of
/// file size or provider. Instead of buffering up to 20 MiB in memory, the current version of the
/// file is moved (same volume) or stream-copied + verified (cross volume / remote) into this
/// store, and redo restores it from disk.
///
/// All public methods are safe to call from any task. `snapshotPath` values stored inside
/// `UndoOperation.createFileSnapshot` are file names relative to `baseDirectory`, so the store can
/// be pointed at a temporary directory in tests while persisted transactions stay portable.
public final class UndoSnapshotStore: @unchecked Sendable {
    public static let shared = UndoSnapshotStore()

    /// Directory holding all snapshots (`~/Library/Application Support/Folio/UndoSnapshots` by default).
    public let baseDirectory: URL

    private let fileManager: FileManager
    private let chunkSize = 256 * 1024

    /// Instance-level test seams (never process-global): invoked before the original file is
    /// quarantined, after the quarantine copy has been verified but before the final version
    /// recheck/unlink. Tests use them to replace `currentURL` (R4-03) or append through a
    /// still-open handle to the quarantined inode (R5-03). Production leaves them `nil`.
    public var beforeQuarantineTestHook: (@Sendable (_ currentURL: URL) async -> Void)?
    public var duringSnapshotCopyTestHook: (@Sendable (_ currentURL: URL, _ quarantineURL: URL) async -> Void)?
    /// R5-03 alias: runs after snapshot copy+SHA verification and before the final size/mtime
    /// recheck and unlink. Same timing as `duringSnapshotCopyTestHook` (which runs first).
    public var beforeQuarantineUnlinkTestHook: (@Sendable (_ currentURL: URL, _ quarantineURL: URL) async -> Void)?

    /// - Parameter baseDirectory: injectable root for tests; defaults to
    ///   `Application Support/Folio/UndoSnapshots`.
    public init(baseDirectory: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = (try? fileManager.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.baseDirectory = appSupport
                .appendingPathComponent("Folio", isDirectory: true)
                .appendingPathComponent("UndoSnapshots", isDirectory: true)
        }
    }

    // MARK: - Paths & Lifecycle

    /// Resolves a stored snapshot path (relative file name, or an absolute path for legacy data).
    public func resolveURL(for snapshotPath: String) -> URL {
        if snapshotPath.hasPrefix("/") {
            return URL(fileURLWithPath: snapshotPath)
        }
        return baseDirectory.appendingPathComponent((snapshotPath as NSString).lastPathComponent)
    }

    public func snapshotExists(at snapshotPath: String) -> Bool {
        fileManager.fileExists(atPath: resolveURL(for: snapshotPath).path)
    }

    /// Removes a snapshot file. Idempotent; safe to call on already-discarded paths.
    public func discardSnapshot(at snapshotPath: String) {
        let url = resolveURL(for: snapshotPath)
        try? fileManager.removeItem(at: url)
    }

    /// Removes every snapshot under `baseDirectory` (used by `clearHistory` and tests).
    public func removeAllSnapshots() {
        try? fileManager.removeItem(at: baseDirectory)
    }

    private func makeSnapshotPath(for uri: FileURI) throws -> String {
        try ensureBaseDirectory()
        let rawName = uri.lastPathComponent.isEmpty ? "item" : uri.lastPathComponent
        let safeScalars = rawName.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" || scalar == "_" {
                return Character(scalar)
            }
            return "_"
        }
        let safeName = String(safeScalars.prefix(64))
        return "\(UUID().uuidString)-\(safeName)"
    }

    private func ensureBaseDirectory() throws {
        if !fileManager.fileExists(atPath: baseDirectory.path) {
            try fileManager.createDirectory(
                at: baseDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
    }

    // MARK: - Local Snapshots

    /// Snapshots the CURRENT local file at `currentURL` into the store and removes it from its
    /// original location only once a verified snapshot exists.
    ///
    /// R4-03 safety:
    /// - Every path first verifies `currentURL` is a regular file (`S_IFREG`) matching the expected
    ///   strong local identity token (when supplied). A replacement file or directory is refused
    ///   before anything is touched.
    /// - Same-volume: an exclusive atomic rename moves the exact verified file into the snapshot
    ///   store (then the moved object's identity is re-checked; a racing replacement is moved back).
    /// - Cross-volume (and same-volume when `RENAME_EXCL` + link fallback are unavailable): the
    ///   original is first exclusively quarantined to a unique hidden sibling on its own volume,
    ///   the quarantined inode is re-verified, then it is streamed with SHA-256 verification into
    ///   the snapshot. On copy failure the quarantined file is exclusively moved back. Only after
    ///   the snapshot is verified is the quarantine path unlinked — `currentURL` itself is NEVER
    ///   removed with a recursive `FileManager.removeItem`.
    ///
    /// - Returns: the snapshot path to store in `UndoOperation.createFileSnapshot`.
    public func snapshotLocalFile(
        currentURL: URL,
        uri: FileURI,
        expectedIdentityToken: String? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        let snapshotPath = try makeSnapshotPath(for: uri)
        let snapshotURL = resolveURL(for: snapshotPath)

        // 1. Verify the object to snapshot BEFORE touching anything: must be a regular file and, if
        // an expected identity token was supplied, the exact same inode identity.
        let initial = try inspectRegularFileForSnapshot(
            at: currentURL,
            expectedIdentityToken: expectedIdentityToken,
            uri: uri
        )
        let originalSize = initial.size
        let attributes = captureAttributes(of: currentURL)

        // 2. Same-volume fast path: an exclusive atomic rename into the snapshot store. This never
        // has a copy window; still re-verify the moved inode and move it back on a racing mismatch.
        if Self.sameDevice(currentURL, baseDirectory) {
            switch ExclusiveRename.rename(source: currentURL, destination: snapshotURL) {
            case .renamed:
                var movedStat = stat()
                let movedIsRegular = Darwin.lstat(snapshotURL.path, &movedStat) == 0
                    && (movedStat.st_mode & S_IFMT) == S_IFREG
                let movedToken = movedIsRegular ? Self.localIdentityToken(movedStat) : nil
                if movedIsRegular, movedToken == initial.token {
                    guard let movedSize = try? fileSize(at: snapshotURL), movedSize == originalSize else {
                        // Put the exact original back; never remove a replacement.
                        _ = ExclusiveRename.rename(source: snapshotURL, destination: currentURL)
                        throw VFSError.ioError("创建撤销快照后大小校验失败：\(uri.displayPath)")
                    }
                    apply(attributes, to: snapshotURL)
                    return snapshotPath
                }
                // A racing replacement was moved instead of the verified original: put it back
                // exclusively and abort; never delete it.
                _ = ExclusiveRename.rename(source: snapshotURL, destination: currentURL)
                throw TransferError.undoConflict("文件在创建撤销快照期间被替换，已恢复并中止：\(uri.displayPath)")
            case .destinationExists:
                throw TransferError.undoConflict("撤销快照目标已存在，已中止：\(uri.displayPath)")
            case .unsupported:
                // No exclusive same-volume commit; use the quarantine + verified copy path below.
                break
            }
        }

        // 3. Quarantine the verified original on its own volume (exclusive rename). A racing
        // replacement before/at quarantine is detected by the post-quarantine identity check and
        // moved back exclusively; it is never deleted.
        if let hook = beforeQuarantineTestHook {
            await hook(currentURL)
        }
        let quarantineURL = currentURL.deletingLastPathComponent()
            .appendingPathComponent(".folio-undo-quarantine-\(UUID().uuidString.prefix(8))")
        switch ExclusiveRename.rename(source: currentURL, destination: quarantineURL) {
        case .renamed:
            break
        case .destinationExists:
            throw TransferError.undoConflict("隔离撤销快照源文件时目标已存在，已中止：\(uri.displayPath)")
        case .unsupported:
            throw VFSError.unsupportedOperation(
                "当前卷不支持原子隔离撤销快照源文件（RENAME_EXCL 与 link 回退均不可用），未创建快照且源文件未改动：\(uri.displayPath)"
            )
        }

        var quarantineStat = stat()
        let quarantineIsRegular = Darwin.lstat(quarantineURL.path, &quarantineStat) == 0
            && (quarantineStat.st_mode & S_IFMT) == S_IFREG
        let quarantineToken = quarantineIsRegular ? Self.localIdentityToken(quarantineStat) : nil
        guard quarantineIsRegular, quarantineToken == initial.token else {
            // A competing object was quarantined instead of the verified original: move it back
            // exclusively (never overwrite a newer object) and abort without deleting anything.
            _ = ExclusiveRename.rename(source: quarantineURL, destination: currentURL)
            throw TransferError.undoConflict("文件在隔离期间被替换，已恢复并中止撤销快照：\(uri.displayPath)")
        }

        // 4. Capture the complete content version of the quarantined file before reading it.
        // R5-03: an already-open writer handle can still append to this inode after the rename, so
        // the post-copy recheck must include size and precise mtime, not only dev/ino/birthtime.
        guard let preReadIdentity = CopiedMemberIdentity.captureLocal(url: quarantineURL),
              preReadIdentity.kind == .file,
              preReadIdentity.versionToken == initial.token,
              let preReadSize = preReadIdentity.size else {
            let restoreError = Self.restoreQuarantinedFile(from: quarantineURL, to: currentURL)
            if let restoreError {
                throw VFSError.ioError(
                    "隔离文件身份无法复核（\(restoreError.localizedDescription)），原文件仍保留在隔离位置：\(quarantineURL.path)"
                )
            }
            throw TransferError.undoConflict("隔离文件身份无法复核，已还原原文件并中止撤销快照：\(uri.displayPath)")
        }

        // 5. Stream the quarantined file into the snapshot and verify SHA-256 + size. If the copy
        // fails, move the quarantined original back exclusively to its original path.
        do {
            let quarantineSize = preReadSize
            let quarantineHash = try Self.sha256Hex(ofFileAt: quarantineURL)
            try await streamCopyWithHash(
                from: quarantineURL,
                to: snapshotURL,
                expectedSize: quarantineSize,
                expectedSHA256: quarantineHash,
                attributes: attributes
            )
        } catch {
            let restoreError = Self.restoreQuarantinedFile(
                from: quarantineURL,
                to: currentURL
            )
            if let restoreError {
                throw VFSError.ioError(
                    "创建撤销快照失败（\(error.localizedDescription)），且隔离文件无法独占移回原位置（\(restoreError.localizedDescription)）；原文件仍保留在隔离位置：\(quarantineURL.path)"
                )
            }
            throw error
        }

        // 6. Test seams run AFTER snapshot copy + SHA-256 verification and BEFORE the final
        // version recheck/unlink, so hooks can simulate a still-open writer appending new bytes.
        if let hook = duringSnapshotCopyTestHook {
            await hook(currentURL, quarantineURL)
        }
        if let hook = beforeQuarantineUnlinkTestHook {
            await hook(currentURL, quarantineURL)
        }

        // 7. Final recheck before unlink: regular file, same dev/ino/birth, same exact size and
        // same precise mtime, and the size must equal the copied bytes. If an open handle appended
        // during/after the snapshot copy, the snapshot is stale: discard it, move the quarantine
        // file back to `currentURL` when free (retaining the appended data), or keep the quarantine
        // file and report its full path when `currentURL` is occupied. NEVER unlink it.
        let postCopyIdentity = CopiedMemberIdentity.captureLocal(url: quarantineURL)
        let sameLocalIdentity: Bool = {
            guard let post = postCopyIdentity else { return false }
            return post.kind == .file
                && post.localDevice == preReadIdentity.localDevice
                && post.localInode == preReadIdentity.localInode
                && post.localBirthSeconds == preReadIdentity.localBirthSeconds
        }()
        let contentVersionUnchanged: Bool = {
            guard sameLocalIdentity, let post = postCopyIdentity else { return false }
            return post.size == preReadSize
                && post.size == preReadIdentity.size
                && post.mtimeSeconds == preReadIdentity.mtimeSeconds
                && post.mtimeNanoseconds == preReadIdentity.mtimeNanoseconds
        }()
        if contentVersionUnchanged {
            // Content version is identical to what the snapshot contains; safe to unlink below.
        } else if sameLocalIdentity {
            // R5-03: the same inode was appended/modified through an already-open writer handle
            // during or after snapshot copy. The snapshot is stale: discard it, then restore the
            // quarantine file (with the appended data) to currentURL when free; otherwise retain
            // the quarantine file and report its full path. NEVER unlink it.
            try? fileManager.removeItem(at: snapshotURL)
            let restoreError = Self.restoreQuarantinedFile(from: quarantineURL, to: currentURL)
            if let restoreError {
                throw TransferError.undoConflict(
                    "隔离文件在快照复制期间被追加或修改，过期快照已清理；无法独占移回原位置（\(restoreError.localizedDescription)），隔离文件已保留且包含新增数据：\(quarantineURL.path)"
                )
            }
            throw TransferError.undoConflict(
                "隔离文件在快照复制期间被追加或修改，过期快照已清理，包含最新内容的原文件已独占移回原位置：\(uri.displayPath)"
            )
        } else {
            // The quarantine path no longer holds the verified pre-read inode (it was replaced or
            // removed while the snapshot was being written). The snapshot still holds the complete
            // original bytes, so keep BOTH the snapshot and whatever now sits at the quarantine
            // path; never unlink either.
            throw TransferError.undoConflict(
                "隔离文件在快照复制期间被替换或消失，已保留完整快照「\(snapshotPath)」与隔离位置对象：\(quarantineURL.path)"
            )
        }

        // 8. Snapshot verified and content version unchanged. Only the quarantine path may be
        // unlinked, and only after the strict recheck above. `currentURL` is never touched here (it
        // may already hold a concurrently created replacement).
        if Darwin.unlink(quarantineURL.path) != 0 {
            // Unlink failed: restore the quarantined original to its original location when that
            // path is still free; discard the now-redundant snapshot and surface the failure.
            let unlinkErr = String(cString: strerror(errno))
            if Self.restoreQuarantinedFile(from: quarantineURL, to: currentURL) == nil {
                try? fileManager.removeItem(at: snapshotURL)
                throw VFSError.ioError("无法移除隔离的原始文件，已还原源文件：\(unlinkErr)")
            }
            throw VFSError.ioError(
                "无法移除隔离的原始文件（\(unlinkErr)），已保留快照「\(snapshotPath)」与原隔离文件：\(quarantineURL.path)"
            )
        }
        return snapshotPath
    }

    /// Verifies that `url` is a regular file and (when supplied) carries the exact expected local
    /// strong identity token (`local:<dev>:<ino>:<birthtime>`). Throws `undoConflict` without
    /// modifying anything when the path holds a directory, symlink, or different inode.
    private func inspectRegularFileForSnapshot(
        at url: URL,
        expectedIdentityToken: String?,
        uri: FileURI
    ) throws -> (token: String, size: Int64) {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw VFSError.notFound(uri)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw TransferError.undoConflict("目标已不是普通文件（可能是目录或符号链接），已拒绝创建撤销快照：\(uri.displayPath)")
        }
        let token = Self.localIdentityToken(st)
        if let expectedIdentityToken, token != expectedIdentityToken {
            throw TransferError.undoConflict("文件身份已变化，已拒绝创建撤销快照：\(uri.displayPath)")
        }
        return (token, Int64(st.st_size))
    }

    private static func localIdentityToken(_ st: stat) -> String {
        "local:\(st.st_dev):\(st.st_ino):\(st.st_birthtimespec.tv_sec)"
    }

    /// Exclusively moves a quarantined original back to `originalURL`. Never overwrites a newer
    /// object: returns an error instead of moving when the destination is occupied.
    private static func restoreQuarantinedFile(from quarantineURL: URL, to originalURL: URL) -> Error? {
        var st = stat()
        if Darwin.lstat(originalURL.path, &st) == 0 {
            return VFSError.alreadyExists(FileURI.fileURL(originalURL))
        }
        switch ExclusiveRename.rename(source: quarantineURL, destination: originalURL) {
        case .renamed:
            return nil
        case .destinationExists:
            return VFSError.alreadyExists(FileURI.fileURL(originalURL))
        case .unsupported:
            return VFSError.unsupportedOperation(
                "当前卷不支持原子移回隔离文件（RENAME_EXCL 与 link 回退均不可用）：\(originalURL.path)"
            )
        }
    }

    /// Restores a local snapshot back to `uri` for redo.
    ///
    /// Never removes an existing or racing target (R2-03): an existing target aborts with
    /// `TransferError.destinationAlreadyExists` BEFORE the snapshot is touched. Same-volume restore
    /// uses an exclusive atomic rename (`RENAME_EXCL`); cross-volume restore streams into a
    /// task-owned sibling temp of the target, verifies size + SHA-256, then commits with an
    /// exclusive rename. On any failure only that temp is removed: the snapshot is kept so redo can
    /// be retried and any target left untouched. The snapshot is discarded only after success.
    public func restoreLocalSnapshot(snapshotPath: String, to uri: FileURI) async throws {
        try Task.checkCancellation()
        let snapshotURL = resolveURL(for: snapshotPath)
        guard fileManager.fileExists(atPath: snapshotURL.path) else {
            throw TransferError.undoConflict("找不到撤销快照文件，无法重做：\(uri.displayPath)")
        }
        guard let targetURL = uri.localFileURL else {
            throw VFSError.invalidURI(uri.rawValue)
        }
        // A snapshot must be a regular file. A directory (or other non-file snapshot) can never be
        // restored through the exclusive commit primitives, so refuse instead of degrading to a
        // non-atomic move (R3-03); the snapshot and any target stay untouched.
        var snapshotStat = stat()
        if Darwin.lstat(snapshotURL.path, &snapshotStat) == 0,
           (snapshotStat.st_mode & S_IFMT) == S_IFDIR {
            throw VFSError.unsupportedOperation(
                "撤销快照不是普通文件（目录），已拒绝降级恢复并保留快照与目标：\(uri.displayPath)"
            )
        }
        // lstat (not fileExists) so even a dangling symlink at the target counts as occupied.
        var targetStat = stat()
        if Darwin.lstat(targetURL.path, &targetStat) == 0 {
            throw TransferError.destinationAlreadyExists(uri)
        }
        let snapshotSize = try fileSize(at: snapshotURL)
        let snapshotHash = try Self.sha256Hex(ofFileAt: snapshotURL)
        let snapshotAttributes = captureAttributes(of: snapshotURL)

        let targetParent = targetURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: targetParent.path) {
            try fileManager.createDirectory(at: targetParent, withIntermediateDirectories: true)
        }

        if Self.sameDevice(snapshotURL, targetParent) {
            switch ExclusiveRename.rename(source: snapshotURL, destination: targetURL) {
            case .renamed:
                // Rename succeeded: the snapshot became the target itself.
                guard let restoredSize = try? fileSize(at: targetURL), restoredSize == snapshotSize else {
                    throw VFSError.ioError("恢复撤销快照后大小校验失败：\(uri.displayPath)")
                }
                apply(snapshotAttributes, to: targetURL)
                return
            case .destinationExists:
                // A racing target appeared: keep the snapshot and leave the target untouched.
                throw TransferError.destinationAlreadyExists(uri)
            case .unsupported:
                // R3-03: no silent `lstat + moveItem` degradation. The snapshot (and any target)
                // must stay exactly as it was. `ExclusiveRename` already tried `linkat + unlink`
                // for this regular file; `.unsupported` means no safe exclusive commit exists.
                throw VFSError.unsupportedOperation(
                    "当前卷不支持原子独占快照恢复（RENAME_EXCL 与 link 回退均不可用），已保留快照并保持目标不变：\(uri.displayPath)"
                )
            }
        }

        // Cross-volume: stream into a task-owned sibling temp, verify, then commit exclusively.
        let tempURL = targetParent.appendingPathComponent(
            ".\(targetURL.lastPathComponent).folio-restore-tmp-\(UUID().uuidString.prefix(8))"
        )
        do {
            try await streamCopyWithHash(
                from: snapshotURL,
                to: tempURL,
                expectedSize: snapshotSize,
                expectedSHA256: snapshotHash,
                attributes: snapshotAttributes
            )
            switch ExclusiveRename.rename(source: tempURL, destination: targetURL) {
            case .renamed:
                break
            case .destinationExists:
                try? fileManager.removeItem(at: tempURL)
                throw TransferError.destinationAlreadyExists(uri)
            case .unsupported:
                // R3-03: remove only our own temp; keep the snapshot and any target untouched.
                // Never fall back to a non-atomic `moveItem`.
                try? fileManager.removeItem(at: tempURL)
                throw VFSError.unsupportedOperation(
                    "目标卷不支持原子独占快照恢复（RENAME_EXCL 与 link 回退均不可用），已清理暂存并保留快照与目标：\(uri.displayPath)"
                )
            }
        } catch {
            // Remove ONLY our temp; keep the snapshot and any target untouched.
            try? fileManager.removeItem(at: tempURL)
            throw error
        }
        // Only discard the snapshot after a verified restore.
        try? fileManager.removeItem(at: snapshotURL)
    }

    // MARK: - Remote Snapshots

    /// Streams the CURRENT remote file behind `uri` into a local snapshot file and verifies the
    /// byte count / SHA-256. The remote file is never mutated here; on any failure the partial
    /// snapshot is removed and the error is rethrown so the caller leaves the remote file intact.
    public func snapshotRemoteFile(
        uri: FileURI,
        expectedSize: Int64?,
        router: VFSRouter
    ) async throws -> String {
        try Task.checkCancellation()
        let snapshotPath = try makeSnapshotPath(for: uri)
        let snapshotURL = resolveURL(for: snapshotPath)

        let reader = try await router.openReadStream(at: uri)
        let readerTotal = reader.totalBytes
        // R2-04: reject conflicting / truncated sources BEFORE writing a single byte.
        do {
            try CopyLengthValidator.validateDeclaredSizes(sourceSize: expectedSize, readerTotal: readerTotal)
        } catch {
            try? await reader.close()
            throw error
        }
        let writer: LocalFileWriteStream
        do {
            writer = try LocalFileWriteStream(url: snapshotURL)
        } catch {
            try? await reader.close()
            throw error
        }

        var written: Int64 = 0
        var hasher = SHA256()

        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: chunkSize)
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                try await writer.write(chunk)
                written += Int64(chunk.count)
            }
            // R2-04: validate against BOTH the metadata size and the reader's declared total.
            try CopyLengthValidator.validate(actual: written, sourceSize: expectedSize, readerTotal: readerTotal)
            try await writer.close()
            try? await reader.close()
        } catch {
            try? await reader.close()
            await writer.abort()
            try? fileManager.removeItem(at: snapshotURL)
            throw error
        }

        let readHash = Self.hex(hasher.finalize())
        do {
            let snapshotSize = try fileSize(at: snapshotURL)
            let snapshotHash = try Self.sha256Hex(ofFileAt: snapshotURL)
            guard snapshotSize == written, snapshotHash == readHash else {
                try? fileManager.removeItem(at: snapshotURL)
                throw VFSError.ioError("远程文件快照校验失败：\(uri.displayPath)")
            }
        } catch {
            try? fileManager.removeItem(at: snapshotURL)
            throw error
        }
        return snapshotPath
    }

    /// Streams a local snapshot back to the remote target for redo with a length/hash-verified
    /// write. The snapshot is discarded only after `writer.close()` committed; on failure the
    /// snapshot is kept and the error rethrown (the writer is aborted, never closed).
    public func restoreRemoteSnapshot(
        snapshotPath: String,
        to uri: FileURI,
        router: VFSRouter
    ) async throws {
        try Task.checkCancellation()
        let snapshotURL = resolveURL(for: snapshotPath)
        guard fileManager.fileExists(atPath: snapshotURL.path) else {
            throw TransferError.undoConflict("找不到撤销快照文件，无法重做：\(uri.displayPath)")
        }
        let snapshotSize = try fileSize(at: snapshotURL)
        let snapshotHash = try Self.sha256Hex(ofFileAt: snapshotURL)

        let reader: LocalFileReadStream
        do {
            reader = try LocalFileReadStream(url: snapshotURL)
        } catch {
            throw error
        }
        let writer: any FileWriteStream
        do {
            // Exclusive: a racing item created at the target between the redo probe and this write
            // must never be overwritten (R2-03).
            writer = try await router.openWriteStream(at: uri, expectedSize: snapshotSize, exclusive: true)
        } catch {
            try? await reader.close()
            throw error
        }

        var written: Int64 = 0
        var hasher = SHA256()
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: chunkSize)
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                try await writer.write(chunk)
                written += Int64(chunk.count)
            }
            guard written == snapshotSize else {
                try? await reader.close()
                await writer.abort()
                throw VFSError.ioError("恢复远程文件不完整：预期 \(snapshotSize) 字节，实际 \(written) 字节")
            }
            guard Self.hex(hasher.finalize()) == snapshotHash else {
                try? await reader.close()
                await writer.abort()
                throw VFSError.ioError("撤销快照文件校验失败：\(uri.displayPath)")
            }
            try await writer.close()
            try? await reader.close()
        } catch {
            try? await reader.close()
            await writer.abort()
            throw error // keep the snapshot for a retry
        }

        // Restore committed: the snapshot is no longer needed.
        try? fileManager.removeItem(at: snapshotURL)
    }

    // MARK: - Hashing

    public static func sha256Hex(of data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw VFSError.ioError("无法读取文件以计算校验和「\(url.lastPathComponent)」：\(error.localizedDescription)")
        }
        var hasher = SHA256()
        do {
            while true {
                let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            try? handle.close()
        } catch {
            try? handle.close()
            throw VFSError.ioError("读取文件校验和失败「\(url.lastPathComponent)」：\(error.localizedDescription)")
        }
        return hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Local Verification Helpers

    /// Stream-copies `source` to `destination`, verifies size + SHA-256 on disk, and applies
    /// `attributes` only after verification. On any error the partial destination is removed and
    /// `source` is never touched.
    private func streamCopyWithHash(
        from source: URL,
        to destination: URL,
        expectedSize: Int64?,
        expectedSHA256: String?,
        attributes: [FileAttributeKey: Any]
    ) async throws {
        let reader: LocalFileReadStream
        do {
            reader = try LocalFileReadStream(url: source)
        } catch {
            throw error
        }
        let writer: LocalFileWriteStream
        do {
            writer = try LocalFileWriteStream(url: destination)
        } catch {
            try? await reader.close()
            throw error
        }

        var written: Int64 = 0
        var hasher = SHA256()
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: chunkSize)
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
                try await writer.write(chunk)
                written += Int64(chunk.count)
            }
            if let expectedSize, written != expectedSize {
                try? await reader.close()
                await writer.abort()
                throw VFSError.ioError("文件数据不完整：预期 \(expectedSize) 字节，实际 \(written) 字节")
            }
            let readHash = Self.hex(hasher.finalize())
            if let expectedSHA256, readHash != expectedSHA256 {
                try? await reader.close()
                await writer.abort()
                throw VFSError.ioError("文件校验和不匹配：\(source.lastPathComponent)")
            }
            try await writer.close()
            try? await reader.close()
        } catch {
            try? await reader.close()
            await writer.abort()
            try? fileManager.removeItem(at: destination)
            throw error
        }

        // Verify what actually landed on disk before trusting the copy.
        let readHash = Self.hex(hasher.finalize())
        do {
            let diskSize = try fileSize(at: destination)
            let diskHash = try Self.sha256Hex(ofFileAt: destination)
            let expectedDiskSize = expectedSize ?? written
            guard diskSize == expectedDiskSize, diskHash == readHash else {
                try? fileManager.removeItem(at: destination)
                throw VFSError.ioError("写入文件校验失败：\(destination.lastPathComponent)")
            }
        } catch {
            try? fileManager.removeItem(at: destination)
            throw error
        }
        apply(attributes, to: destination)
    }

    private func fileSize(at url: URL) throws -> Int64 {
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            throw VFSError.ioError("无法读取文件大小「\(url.lastPathComponent)」：\(error.localizedDescription)")
        }
        guard let size = (attrs[.size] as? NSNumber)?.int64Value else {
            throw VFSError.ioError("无法确定文件大小「\(url.lastPathComponent)」")
        }
        return size
    }

    private func captureAttributes(of url: URL) -> [FileAttributeKey: Any] {
        var result: [FileAttributeKey: Any] = [:]
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path) else { return result }
        if let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue {
            result[.posixPermissions] = NSNumber(value: mode & 0o7777)
        }
        if let modified = attrs[.modificationDate] as? Date {
            result[.modificationDate] = modified
        }
        return result
    }

    private func apply(_ attributes: [FileAttributeKey: Any], to url: URL) {
        guard !attributes.isEmpty else { return }
        try? fileManager.setAttributes(attributes, ofItemAtPath: url.path)
    }

    private static func sameDevice(_ lhs: URL, _ rhs: URL) -> Bool {
        var lhsStat = stat()
        var rhsStat = stat()
        guard Darwin.lstat(lhs.path, &lhsStat) == 0,
              Darwin.lstat(rhs.path, &rhsStat) == 0 else {
            return false
        }
        return lhsStat.st_dev == rhsStat.st_dev
    }
}

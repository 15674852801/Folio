import Foundation

// MARK: - Destructive Move Safety Policy (R4-06 / R5-06)

/// Policy for rejecting destructive moves that cannot be committed or undone safely.
public enum SafeMovePolicy {
    public static let sftpUnsupportedMessage =
        "SFTP 协议不支持原子独占提交，无法安全执行移动及撤销；请改用复制，确认后再删除源文件"

    /// Explicit, task-scoped marker for the few non-destructive internal commits (staging sibling ->
    /// final target, or old target -> backup sibling during replace). Only internal engine/router
    /// code sets this via `$isInternalStagingCommit.withValue(true)`; it is NEVER inferred from a
    /// filename. User-facing entries and the undo layer never run inside this scope and always
    /// reject SFTP destructive moves, regardless of file names.
    @TaskLocal public static var isInternalStagingCommit: Bool = false

    /// Throws when a destructive move involves SFTP unless the caller is an explicit internal
    /// staging/backup commit scope. Real SFTP can neither atomically no-clobber commit nor accept
    /// the exclusive write-back required by undo.
    public static func ensureSafeMove(from source: FileURI, to destination: FileURI) throws {
        guard involvesSFTP(source) || involvesSFTP(destination) else { return }
        if isInternalStagingCommit { return }
        throw VFSError.unsupportedOperation(sftpUnsupportedMessage)
    }

    public static func involvesSFTP(_ uri: FileURI) -> Bool {
        uri.scheme == .sftp
    }

    /// User-level destructive move safety: any move touching SFTP is rejected, unconditionally,
    /// with no filename or internal-scope exemption.
    public static func isDestructiveMoveSafe(from source: FileURI, to destination: FileURI) -> Bool {
        !involvesSFTP(source) && !involvesSFTP(destination)
    }
}

// MARK: - Copied-Tree Manifest, Member Identity & Safe Source Cleanup (R2-01 / R3-01 / R3-06)

/// Physical kind of a copied source member.
public enum CopiedMemberKind: String, Codable, Sendable, Hashable {
    case file
    case symlink
    case directory
}

/// Snapshot of the identity and version of a source member at the moment it was copied.
///
/// Cleanup only removes a source member when the current object at that path still has the exact
/// same kind + identity + version. If an external process replaced/edited the source after the
/// copy, the member is preserved and reported as skipped (R3-01).
public struct CopiedMemberIdentity: Sendable, Hashable, Codable {
    public let kind: CopiedMemberKind
    /// Local filesystem identity captured via `lstat`.
    public let localDevice: UInt64?
    public let localInode: UInt64?
    public let localBirthSeconds: Int64?
    public let size: Int64?
    public let mtimeSeconds: Int64?
    public let mtimeNanoseconds: Int64?
    /// Provider identity token (`FileItem.fileIdentity`) for local or remote items.
    public let versionToken: String?
    public let identityStrength: FileIdentityStrength
    /// Remote fallback version info (size + mtime).
    public let remoteModifiedAt: Date?
    /// Symlink target captured at copy time.
    public let linkTarget: String?

    public init(
        kind: CopiedMemberKind,
        localDevice: UInt64? = nil,
        localInode: UInt64? = nil,
        localBirthSeconds: Int64? = nil,
        size: Int64? = nil,
        mtimeSeconds: Int64? = nil,
        mtimeNanoseconds: Int64? = nil,
        versionToken: String? = nil,
        identityStrength: FileIdentityStrength = .unknown,
        remoteModifiedAt: Date? = nil,
        linkTarget: String? = nil
    ) {
        self.kind = kind
        self.localDevice = localDevice
        self.localInode = localInode
        self.localBirthSeconds = localBirthSeconds
        self.size = size
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
        self.versionToken = versionToken
        self.identityStrength = identityStrength
        self.remoteModifiedAt = remoteModifiedAt
        self.linkTarget = linkTarget
    }

    public static func kind(forMode mode: mode_t) -> CopiedMemberKind {
        switch mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFLNK: return .symlink
        default: return .file
        }
    }

    /// Captures a local member's identity via `lstat` (never follows symlinks).
    public static func captureLocal(url: URL, linkTarget: String? = nil) -> CopiedMemberIdentity? {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return nil }
        let kind = kind(forMode: st.st_mode)
        let resolvedLink: String?
        if kind == .symlink {
            resolvedLink = linkTarget ?? (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path))
        } else {
            resolvedLink = nil
        }
        let birth = Int64(st.st_birthtimespec.tv_sec)
        return CopiedMemberIdentity(
            kind: kind,
            localDevice: UInt64(st.st_dev),
            localInode: UInt64(st.st_ino),
            localBirthSeconds: birth,
            size: kind == .directory ? nil : Int64(st.st_size),
            mtimeSeconds: Int64(st.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int64(st.st_mtimespec.tv_nsec),
            versionToken: "local:\(st.st_dev):\(st.st_ino):\(birth)",
            identityStrength: .strong,
            linkTarget: resolvedLink
        )
    }

    /// Captures the identity of a local staging object for ownership verification (nil for remote).
    public static func captureLocalForStaging(uri: FileURI) -> CopiedMemberIdentity? {
        guard let url = uri.localFileURL else { return nil }
        return captureLocal(url: url)
    }

    /// Captures identity from a provider metadata snapshot (remote items, or local items without
    /// direct filesystem access). Local items prefer `lstat` when a local URL is available.
    public static func capture(item: FileItem, linkTargetOverride: String? = nil) -> CopiedMemberIdentity {
        if let url = item.uri.localFileURL {
            let linkTarget = linkTargetOverride ?? item.symlinkTarget
            if let local = captureLocal(url: url, linkTarget: linkTarget) {
                return local
            }
        }
        let kind: CopiedMemberKind
        if item.isSymbolicLink {
            kind = .symlink
        } else if item.isPhysicalDirectory {
            kind = .directory
        } else {
            kind = .file
        }
        // For mounted-local tokens (SMB) also keep a precise mtime representation (sec + nsec)
        // derived from the metadata snapshot so content edits with unchanged dev/ino/birthtime are
        // detected during source cleanup (R4-02).
        var mtimeSeconds: Int64?
        var mtimeNanoseconds: Int64?
        if let modified = item.modifiedAt {
            let interval = modified.timeIntervalSince1970
            let whole = floor(interval)
            mtimeSeconds = Int64(whole)
            mtimeNanoseconds = Int64(((interval - whole) * 1_000_000_000).rounded())
        }
        return CopiedMemberIdentity(
            kind: kind,
            size: kind == .directory ? nil : item.size,
            mtimeSeconds: mtimeSeconds,
            mtimeNanoseconds: mtimeNanoseconds,
            versionToken: item.fileIdentity,
            identityStrength: item.effectiveIdentityStrength,
            remoteModifiedAt: item.modifiedAt,
            linkTarget: kind == .symlink ? (linkTargetOverride ?? item.symlinkTarget) : nil
        )
    }

    /// Verifies that the current local object still matches this captured identity.
    public func matchesLocal(stat current: stat, currentLinkTarget: String?) -> (matches: Bool, reason: String?) {
        let currentKind = Self.kind(forMode: current.st_mode)
        guard currentKind == kind else {
            return (false, "类型已变化（复制时为 \(kind.rawValue)，当前为 \(currentKind.rawValue)）")
        }
        if let localDevice, let localInode {
            guard UInt64(current.st_dev) == localDevice, UInt64(current.st_ino) == localInode else {
                return (false, "文件身份（dev/inode）已变化，可能已被外部替换")
            }
        } else if kind != .directory {
            return (false, "缺少本地文件身份信息，无法确认是否为同一文件")
        }
        if let localBirthSeconds, kind != .directory {
            guard Int64(current.st_birthtimespec.tv_sec) == localBirthSeconds else {
                return (false, "文件创建时间已变化，可能已被外部替换")
            }
        }
        switch kind {
        case .directory:
            return (true, nil)
        case .file:
            if let size, Int64(current.st_size) != size {
                return (false, "文件大小已变化（复制时 \(size) 字节，当前 \(current.st_size) 字节）")
            }
            if let mtimeSeconds, let mtimeNanoseconds {
                if Int64(current.st_mtimespec.tv_sec) != mtimeSeconds
                    || Int64(current.st_mtimespec.tv_nsec) != mtimeNanoseconds {
                    return (false, "文件修改时间已变化，可能已被外部编辑或替换")
                }
            } else if mtimeSeconds != nil {
                return (false, "缺少精确修改时间，无法确认文件版本")
            }
            return (true, nil)
        case .symlink:
            if let linkTarget {
                guard currentLinkTarget == linkTarget else {
                    return (false, "符号链接目标已变化")
                }
            }
            return (true, nil)
        }
    }

    /// Verifies that a current provider item still matches this captured identity.
    /// Strong tokens must match strictly; weak metadata tokens (`size` + `mtime`) are compared
    /// conservatively, and "unknown" can never verify a match.
    public func matchesRemote(item current: FileItem) -> (matches: Bool, reason: String?) {
        let currentKind: CopiedMemberKind
        if current.isSymbolicLink {
            currentKind = .symlink
        } else if current.isPhysicalDirectory {
            currentKind = .directory
        } else {
            currentKind = .file
        }
        guard currentKind == kind else {
            return (false, "类型已变化（复制时为 \(kind.rawValue)，当前为 \(currentKind.rawValue)）")
        }
        if kind == .directory {
            // Remote directories have no reliable version; only a strong token (when provided)
            // is enforced, otherwise type equality is the best available check.
            if identityStrength == .strong, let versionToken {
                guard current.effectiveIdentityStrength == .strong, current.fileIdentity == versionToken else {
                    return (false, "目录身份/版本已变化")
                }
            }
            return (true, nil)
        }
        if identityStrength == .strong, let versionToken {
            guard current.effectiveIdentityStrength == .strong, current.fileIdentity == versionToken else {
                return (false, "强身份/版本已变化，可能已被外部替换")
            }
            // R4-02: object identity is not content identity. A strong token can stay identical
            // while the content changes (notably SMB's mounted-local dev/ino/birthtime token after
            // an in-place edit). Always compare the recorded size, and for mounted-local tokens also
            // the recorded modification time (sec/nsec precision).
            if let size {
                guard current.size == size else {
                    return (false, "文件大小已变化（复制时 \(size) 字节，当前 \(current.size.map(String.init) ?? "未知") 字节）")
                }
            }
            if versionToken.hasPrefix("local:") {
                if let remoteModifiedAt {
                    guard let currentModified = current.modifiedAt, currentModified == remoteModifiedAt else {
                        return (false, "文件修改时间已变化，可能已被外部编辑或替换")
                    }
                } else if let mtimeSeconds, let mtimeNanoseconds {
                    guard let currentModified = current.modifiedAt else {
                        return (false, "缺少当前文件修改时间，无法确认内容版本")
                    }
                    let interval = currentModified.timeIntervalSince1970
                    let whole = floor(interval)
                    let currentSeconds = Int64(whole)
                    let currentNanoseconds = Int64(((interval - whole) * 1_000_000_000).rounded())
                    guard currentSeconds == mtimeSeconds, currentNanoseconds == mtimeNanoseconds else {
                        return (false, "文件修改时间已变化，可能已被外部编辑或替换")
                    }
                }
            }
            if kind == .symlink, let linkTarget {
                guard current.symlinkTarget == linkTarget else {
                    return (false, "远程符号链接目标已变化")
                }
            }
            return (true, nil)
        }
        // Weak or unknown metadata: never trust a bare token; require size + mtime to match and
        // require at least one of them to have been recorded.
        guard size != nil || remoteModifiedAt != nil || versionToken != nil else {
            return (false, "缺少可验证的远程版本信息")
        }
        if let versionToken {
            guard current.fileIdentity == versionToken else {
                return (false, "远程版本标识已变化")
            }
        }
        if let size {
            guard current.size == size else {
                return (false, "远程文件大小已变化（复制时 \(size) 字节，当前 \(current.size.map(String.init) ?? "未知") 字节）")
            }
        }
        if let remoteModifiedAt {
            guard current.modifiedAt == remoteModifiedAt else {
                return (false, "远程文件修改时间已变化")
            }
        }
        if kind == .symlink, let linkTarget {
            guard current.symlinkTarget == linkTarget else {
                return (false, "远程符号链接目标已变化")
            }
        }
        return (true, nil)
    }
}

/// One member (file, symlink or directory) that was actually copied and verified while staging a
/// directory transfer. Relative paths are POSIX paths relative to the copied tree root.
public struct CopiedTreeMember: Sendable, Hashable, Codable {
    public let relativePath: String
    public let isDirectory: Bool
    /// Identity/version of the source member at copy time (R3-01). A member without identity is
    /// never deleted by the cleaner.
    public let identity: CopiedMemberIdentity?

    public init(relativePath: String, isDirectory: Bool, identity: CopiedMemberIdentity? = nil) {
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.identity = identity
    }

    public var kind: CopiedMemberKind { identity?.kind ?? (isDirectory ? .directory : .file) }
}

/// Records exactly which source members were copied so a move can later clean up ONLY those
/// members from the source tree, after re-verifying each member's identity/type/version.
public struct CopiedTreeManifest: Sendable, Hashable, Codable {
    /// False when the root itself is a single file or symlink (no child members).
    public var rootIsDirectory: Bool
    /// Identity/version of the root (single file, symlink or directory) at copy time.
    public var rootIdentity: CopiedMemberIdentity?
    public var members: [CopiedTreeMember]

    public init(
        rootIsDirectory: Bool = false,
        rootIdentity: CopiedMemberIdentity? = nil,
        members: [CopiedTreeMember] = []
    ) {
        self.rootIsDirectory = rootIsDirectory
        self.rootIdentity = rootIdentity
        self.members = members
    }

    public static let singleFile = CopiedTreeManifest(rootIsDirectory: false, rootIdentity: nil, members: [])

    public static func singleFile(identity: CopiedMemberIdentity?) -> CopiedTreeManifest {
        CopiedTreeManifest(rootIsDirectory: false, rootIdentity: identity, members: [])
    }

    public var fileMembers: [CopiedTreeMember] { members.filter { !$0.isDirectory } }
    public var directoryMembers: [CopiedTreeMember] { members.filter { $0.isDirectory } }

    /// Builds a manifest for a directory from its direct children's manifests.
    public static func directory(
        children: [(name: String, manifest: CopiedTreeManifest)],
        rootIdentity: CopiedMemberIdentity? = nil
    ) -> CopiedTreeManifest {
        var members: [CopiedTreeMember] = []
        for child in children {
            let childIdentity = child.manifest.rootIdentity
            let isDir = child.manifest.rootIsDirectory
            members.append(CopiedTreeMember(relativePath: child.name, isDirectory: isDir, identity: childIdentity))
            for descendant in child.manifest.members {
                members.append(CopiedTreeMember(
                    relativePath: "\(child.name)/\(descendant.relativePath)",
                    isDirectory: descendant.isDirectory,
                    identity: descendant.identity
                ))
            }
        }
        return CopiedTreeManifest(rootIsDirectory: true, rootIdentity: rootIdentity, members: members)
    }
}

public struct SourceCleanupFailure: Sendable, Equatable {
    public let relativePath: String
    public let message: String

    public init(relativePath: String, message: String) {
        self.relativePath = relativePath
        self.message = message
    }
}

/// A source member that was intentionally preserved (identity/type/version changed, new content
/// appeared, or the backend cannot safely remove an empty directory). Reported as partial
/// completion with a human-readable reason (R3-01 / R3-02).
public struct SourceCleanupSkip: Sendable, Equatable {
    public let relativePath: String
    public let reason: String

    public init(relativePath: String, reason: String) {
        self.relativePath = relativePath
        self.reason = reason
    }
}

/// Outcome of cleaning up the source of a move after the destination was committed.
///
/// Invariant: the destination is already complete and must NEVER be removed because source cleanup
/// reported failures, skipped members or newly appeared source members.
public struct SourceCleanupReport: Sendable {
    public let sourceRoot: FileURI
    public let rootWasDirectory: Bool
    public var rootRemoved: Bool
    public var removedMembers: [CopiedTreeMember]
    /// Directories that could not be removed because new content appeared inside them.
    public var keptNonEmptyDirectories: [String]
    public var failures: [SourceCleanupFailure]
    /// Members preserved because the source changed after the copy, or because the backend cannot
    /// safely perform an atomic empty-directory removal (e.g., WebDAV, R3-02).
    public var skippedMembers: [SourceCleanupSkip]

    public init(sourceRoot: FileURI, rootWasDirectory: Bool) {
        self.sourceRoot = sourceRoot
        self.rootWasDirectory = rootWasDirectory
        self.rootRemoved = false
        self.removedMembers = []
        self.keptNonEmptyDirectories = []
        self.failures = []
        self.skippedMembers = []
    }

    /// True when the whole source item was removed.
    public var isComplete: Bool { rootRemoved && failures.isEmpty && skippedMembers.isEmpty }

    public var hasFailures: Bool { !failures.isEmpty }

    /// True when the copied members were removed but the source container stayed because content
    /// changed/appeared or the backend cannot safely remove it.
    public var onlyNewContentRemains: Bool { !isComplete && !hasFailures }

    /// File/symlink members that were actually removed from the source (for undo pair mapping).
    public var removedFileMembers: [CopiedTreeMember] {
        removedMembers.filter { !$0.isDirectory }
    }

    public var summary: String {
        var parts: [String] = []
        if rootRemoved {
            parts.append("源项目已移除")
        } else if onlyNewContentRemains {
            parts.append("目标已完整提交，但源位置仍有保留项（新增内容或无法验证身份），源项目已保留")
        } else {
            parts.append("目标已完整提交，但清理源位置时出现 \(failures.count) 项失败，源位置已保留（每个文件至少仍有一份完整副本）")
        }
        if !keptNonEmptyDirectories.isEmpty {
            let dirs = keptNonEmptyDirectories.map { $0.isEmpty ? "(根目录)" : $0 }.joined(separator: "、")
            parts.append("保留的非空源目录：\(dirs)")
        }
        if !skippedMembers.isEmpty {
            let detail = skippedMembers.prefix(5).map { "\($0.relativePath.isEmpty ? "(根)" : $0.relativePath)：\($0.reason)" }.joined(separator: "；")
            parts.append("已保留的源项目：\(detail)")
        }
        if !failures.isEmpty {
            let detail = failures.prefix(5).map { "\($0.relativePath.isEmpty ? "(根)" : $0.relativePath)：\($0.message)" }.joined(separator: "；")
            parts.append("失败明细：\(detail)")
        }
        return parts.joined(separator: "；")
    }
}

/// Cleans up the source of a committed move using the exact copy manifest.
///
/// - Before removing any file/symlink, the current object is re-probed and its type, identity and
///   version are compared with the copy-time snapshot. Changed members are preserved and reported
///   as skipped (R3-01).
/// - Files/symlinks are removed with `router.removeNonDirectoryItem` (POSIX `unlink`, never a
///   recursive directory delete).
/// - Directories are removed with `router.removeEmptyDirectory` (`rmdir` semantics) after
///   confirming they are empty; new content keeps the directory. Backends that cannot guarantee an
///   atomic empty-directory removal (WebDAV, R3-02) are treated as skipped, never as recursive
///   delete.
public enum SourceTreeCleaner {
    private enum VerifyOutcome {
        case matches
        case notFound
        case changed(String)
        case failed(String)
    }

    private enum DirectoryOutcome {
        case removed
        case keptNonEmpty
        case unsupported(String)
        case failed(String)
    }

    public static func cleanup(
        sourceRoot: FileURI,
        manifest: CopiedTreeManifest,
        router: VFSRouter
    ) async -> SourceCleanupReport {
        var report = SourceCleanupReport(sourceRoot: sourceRoot, rootWasDirectory: manifest.rootIsDirectory)
        // Backward compatibility: manifests built before R3 carry no identities at all. They still
        // get the old type-checked cleanup (never recursive for files/symlinks, rmdir-only for
        // directories) so existing callers/tests keep working. Any manifest that carries identity
        // information (all R3 producers do) enforces strict identity verification for every member;
        // in a mixed manifest, members without an identity are preserved.
        let legacyManifest = manifest.rootIdentity == nil && manifest.members.allSatisfy { $0.identity == nil }

        if !manifest.rootIsDirectory {
            switch await verifyMember(
                identity: manifest.rootIdentity,
                expectedDirectory: false,
                legacy: legacyManifest,
                uri: sourceRoot,
                router: router
            ) {
            case .notFound:
                report.rootRemoved = true
            case .changed(let reason):
                report.skippedMembers.append(SourceCleanupSkip(relativePath: "", reason: reason))
            case .failed(let message):
                report.failures.append(SourceCleanupFailure(relativePath: "", message: message))
            case .matches:
                switch await removeVerifiedNonDirectory(
                    identity: manifest.rootIdentity,
                    uri: sourceRoot,
                    router: router
                ) {
                case .removed:
                    report.rootRemoved = true
                case .skipped(let reason):
                    report.skippedMembers.append(SourceCleanupSkip(relativePath: "", reason: reason))
                case .failed(let message):
                    report.failures.append(SourceCleanupFailure(relativePath: "", message: message))
                }
            }
            return report
        }

        // Root directory identity check first: if the root was replaced, bail out completely so
        // members of the new directory can never be touched.
        switch await verifyMember(
            identity: manifest.rootIdentity,
            expectedDirectory: true,
            legacy: legacyManifest,
            uri: sourceRoot,
            router: router
        ) {
        case .notFound:
            report.rootRemoved = true
            return report
        case .changed(let reason):
            report.skippedMembers.append(SourceCleanupSkip(relativePath: "", reason: reason))
            return report
        case .failed(let message):
            report.failures.append(SourceCleanupFailure(relativePath: "", message: message))
            return report
        case .matches:
            break
        }

        // 1. Remove only copied file/symlink members whose identity is unchanged.
        let files = manifest.fileMembers.sorted { depth($0.relativePath) > depth($1.relativePath) }
        for member in files {
            let memberURI = sourceRoot.appendingPathComponent(member.relativePath, isDirectory: false)
            switch await verifyMember(
                identity: member.identity,
                expectedDirectory: false,
                legacy: legacyManifest,
                uri: memberURI,
                router: router
            ) {
            case .notFound:
                report.removedMembers.append(member)
            case .changed(let reason):
                report.skippedMembers.append(SourceCleanupSkip(relativePath: member.relativePath, reason: reason))
            case .failed(let message):
                report.failures.append(SourceCleanupFailure(relativePath: member.relativePath, message: message))
            case .matches:
                switch await removeVerifiedNonDirectory(
                    identity: member.identity,
                    uri: memberURI,
                    router: router
                ) {
                case .removed:
                    report.removedMembers.append(member)
                case .skipped(let reason):
                    report.skippedMembers.append(SourceCleanupSkip(relativePath: member.relativePath, reason: reason))
                case .failed(let message):
                    report.failures.append(SourceCleanupFailure(relativePath: member.relativePath, message: message))
                }
            }
        }

        // 2. Remove copied subdirectories bottom-up, only when empty and still the same directory.
        let directories = manifest.directoryMembers.sorted { depth($0.relativePath) > depth($1.relativePath) }
        for member in directories {
            let dirURI = sourceRoot.appendingPathComponent(member.relativePath, isDirectory: true)
            switch await verifyMember(
                identity: member.identity,
                expectedDirectory: true,
                legacy: legacyManifest,
                uri: dirURI,
                router: router
            ) {
            case .notFound:
                report.removedMembers.append(member)
            case .changed(let reason):
                report.skippedMembers.append(SourceCleanupSkip(relativePath: member.relativePath, reason: reason))
            case .failed(let message):
                report.failures.append(SourceCleanupFailure(relativePath: member.relativePath, message: message))
            case .matches:
                switch await cleanEmptyDirectory(at: dirURI, relativePath: member.relativePath, router: router) {
                case .removed:
                    report.removedMembers.append(member)
                case .keptNonEmpty:
                    report.keptNonEmptyDirectories.append(member.relativePath)
                    report.skippedMembers.append(SourceCleanupSkip(relativePath: member.relativePath, reason: "目录内出现新增内容，已保留"))
                case .unsupported(let message):
                    report.skippedMembers.append(SourceCleanupSkip(relativePath: member.relativePath, reason: message))
                case .failed(let message):
                    report.failures.append(SourceCleanupFailure(relativePath: member.relativePath, message: message))
                }
            }
        }

        // 3. Remove the source root only if it is still the same directory and now empty.
        switch await cleanEmptyDirectory(at: sourceRoot, relativePath: "", router: router) {
        case .removed:
            report.rootRemoved = true
        case .keptNonEmpty:
            report.keptNonEmptyDirectories.append("")
            report.skippedMembers.append(SourceCleanupSkip(relativePath: "", reason: "源目录内出现新增内容，已保留"))
        case .unsupported(let message):
            report.skippedMembers.append(SourceCleanupSkip(relativePath: "", reason: message))
        case .failed(let message):
            report.failures.append(SourceCleanupFailure(relativePath: "", message: message))
        }

        return report
    }

    private enum RemovalOutcome {
        case removed
        case skipped(String)
        case failed(String)
    }

    /// Removes a source file/symlink that already passed `verifyMember`.
    ///
    /// For remote members with a strong content-version token (WebDAV/S3 ETag, provider identity),
    /// the provider's atomic conditional delete (`If-Match` / re-probe+compare) is preferred so a
    /// concurrent remote edit cannot be deleted. `.identityMismatch` preserves the source and is
    /// reported as skipped; a provider that cannot support conditional delete degrades to the
    /// already-verified non-recursive removal. SMB's mounted-local `local:` token is object identity,
    /// not content identity: it stays protected by the strict size+mtime verification above and is
    /// then removed non-recursively. (R4-02)
    private static func removeVerifiedNonDirectory(
        identity: CopiedMemberIdentity?,
        uri: FileURI,
        router: VFSRouter
    ) async -> RemovalOutcome {
        let token = identity?.versionToken
        let strongRemoteToken: String?
        if uri.isRemote,
           let identity,
           identity.identityStrength == .strong,
           let token,
           !token.isEmpty,
           !token.hasPrefix("local:") {
            strongRemoteToken = token
        } else {
            strongRemoteToken = nil
        }

        if let strongRemoteToken {
            do {
                try await router.deletePermanentlyIfMatches(at: uri, expectedIdentity: strongRemoteToken)
                return .removed
            } catch let error as VFSError {
                switch error {
                case .notFound:
                    return .removed
                case .identityMismatch:
                    return .skipped("身份/版本在删除前发生变化，已保留该源文件")
                case .unsupportedOperation:
                    // Provider cannot express conditional delete; it was already verified, so use
                    // the non-recursive removal path (still never a recursive directory delete).
                    break
                default:
                    return .failed(error.localizedDescription)
                }
            } catch {
                return .failed(error.localizedDescription)
            }
        }

        do {
            try await router.removeNonDirectoryItem(at: uri)
            return .removed
        } catch let error as VFSError {
            if case .notFound = error { return .removed }
            return .failed(error.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func verifyMember(
        identity: CopiedMemberIdentity?,
        expectedDirectory: Bool,
        legacy: Bool,
        uri: FileURI,
        router: VFSRouter
    ) async -> VerifyOutcome {
        guard let identity else {
            if legacy {
                // Old manifest: verify only that the current kind still matches the recorded
                // file/directory category; no identity token exists to compare.
                if let localURL = uri.localFileURL {
                    var st = stat()
                    guard Darwin.lstat(localURL.path, &st) == 0 else {
                        if errno == ENOENT || errno == ENOTDIR { return .notFound }
                        return .failed(String(cString: strerror(errno)))
                    }
                    let currentIsDirectory = (st.st_mode & S_IFMT) == S_IFDIR
                    if currentIsDirectory != expectedDirectory {
                        return .changed("类型已变化（清单记录为\(expectedDirectory ? "目录" : "文件")，当前为\(currentIsDirectory ? "目录" : "文件")），已保留")
                    }
                    return .matches
                }
                do {
                    guard let current = try await router.probeItem(at: uri) else { return .notFound }
                    if current.isPhysicalDirectory != expectedDirectory {
                        return .changed("类型已变化，已保留")
                    }
                    return .matches
                } catch let error as VFSError {
                    if case .notFound = error { return .notFound }
                    return .failed(error.localizedDescription)
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
            return .changed("缺少复制时的源成员身份，无法确认当前对象未被替换，已保留")
        }
        if let localURL = uri.localFileURL {
            var st = stat()
            guard Darwin.lstat(localURL.path, &st) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { return .notFound }
                return .failed(String(cString: strerror(errno)))
            }
            let currentKind = CopiedMemberIdentity.kind(forMode: st.st_mode)
            let linkTarget: String? = currentKind == .symlink
                ? (try? FileManager.default.destinationOfSymbolicLink(atPath: localURL.path))
                : nil
            let result = identity.matchesLocal(stat: st, currentLinkTarget: linkTarget)
            return result.matches ? .matches : .changed(result.reason ?? "源成员身份已变化")
        }
        do {
            guard let current = try await router.probeItem(at: uri) else {
                return .notFound
            }
            let result = identity.matchesRemote(item: current)
            return result.matches ? .matches : .changed(result.reason ?? "源成员身份/版本已变化")
        } catch let error as VFSError {
            if case .notFound = error { return .notFound }
            return .failed(error.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func cleanEmptyDirectory(
        at uri: FileURI,
        relativePath: String,
        router: VFSRouter
    ) async -> DirectoryOutcome {
        // Pre-check emptiness with a throwing listing so a directory that already has new content
        // is kept WITHOUT even attempting an rmdir.
        do {
            let children = try await router.listAllItems(at: uri, options: ListOptions(includeHidden: true))
            if !children.isEmpty {
                return .keptNonEmpty
            }
        } catch let error as VFSError {
            if case .notFound = error { return .removed }
            return .failed(error.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }

        do {
            try await router.removeEmptyDirectory(at: uri)
            return .removed
        } catch let error as VFSError {
            if case .notFound = error { return .removed }
            if case .unsupportedOperation(let message) = error {
                // Backends without an atomic empty-directory removal (e.g., WebDAV, R3-02) must
                // never fall back to an unconditional recursive DELETE: keep the directory.
                return .unsupported(message)
            }
            // A child that appeared between the listing and rmdir: keep the directory.
            if let children = try? await router.listAllItems(at: uri, options: ListOptions(includeHidden: true)),
               !children.isEmpty {
                return .keptNonEmpty
            }
            return .failed(error.localizedDescription)
        } catch {
            if let children = try? await router.listAllItems(at: uri, options: ListOptions(includeHidden: true)),
               !children.isEmpty {
                return .keptNonEmpty
            }
            return .failed(error.localizedDescription)
        }
    }

    private static func depth(_ relativePath: String) -> Int {
        relativePath.isEmpty ? 0 : relativePath.split(separator: "/").count
    }
}

// MARK: - Staging Ownership (R3-04)

/// Tracks whether a staging object was actually created by this task, and its identity, so failure
/// cleanup never deletes a competing object that merely shares the staging path.
public final class StagingOwnership: @unchecked Sendable {
    public let uri: FileURI
    private let lock = NSLock()
    private var created = false
    private var identity: CopiedMemberIdentity?
    /// For remote staging directories: an in-tree ownership marker created by this task. Cleanup
    /// and pre-commit verification require the marker token to still be present in the directory,
    /// so a replaced/competing remote directory is never recursively deleted (R4-04).
    private var markerName: String?
    private var markerToken: String?

    public init(uri: FileURI) {
        self.uri = uri
    }

    /// Marks the staging root as created by this task. Idempotent; the first captured identity is
    /// kept (a later capture of a growing local file must not lose the inode identity).
    public func markCreated(identity: CopiedMemberIdentity?) {
        lock.withLock {
            if !created {
                created = true
                self.identity = identity
            } else if self.identity == nil {
                self.identity = identity
            }
        }
    }

    /// Re-captures the local staging root's identity after this task itself applied metadata
    /// (notably `modificationDate`): on APFS setting an older mtime also changes birthtime, so the
    /// originally captured birthtime would no longer match our own file/directory. Safe only when
    /// dev/ino/kind still match the previously recorded identity; a replaced object stays rejected.
    public func refreshLocalIdentityAfterMetadataApply() {
        guard let url = uri.localFileURL else { return }
        lock.withLock {
            guard created, let previous = identity else { return }
            guard let fresh = CopiedMemberIdentity.captureLocal(url: url) else { return }
            guard fresh.kind == previous.kind else { return }
            if let dev = previous.localDevice, let ino = previous.localInode {
                guard fresh.localDevice == dev, fresh.localInode == ino else { return }
            }
            self.identity = fresh
        }
    }

    /// Creates the unique in-tree ownership marker for a remote staging directory (R4-04/R5-05).
    /// Throws when the marker cannot be created exclusively: callers MUST abort immediately and
    /// must not upload/copy any member files into an unverifiable staging directory. If the
    /// staging directory is still an empty shell created by this task, a non-recursive
    /// `removeEmptyDirectory` is attempted; a non-empty/competitor directory is never touched.
    public func writeOwnershipMarker(router: VFSRouter) async throws {
        guard uri.isRemote else {
            throw VFSError.ioError("只有远程暂存目录需要所有权标记：\(uri.displayPath)")
        }
        let name = ".folio-stage-owner-\(UUID().uuidString.lowercased())"
        let token = UUID().uuidString
        let markerURI = uri.appendingPathComponent(name, isDirectory: false)
        let data = Data(token.utf8)
        do {
            let writer = try await router.openWriteStream(
                at: markerURI,
                expectedSize: Int64(data.count),
                exclusive: true
            )
            do {
                try await writer.write(data)
                try await writer.close()
            } catch {
                await writer.abort()
                throw error
            }
        } catch {
            // Only remove the empty shell we just created (rmdir semantics). If a competitor or
            // partially written marker occupies it, rmdir refuses and we leave it untouched.
            try? await router.removeEmptyDirectory(at: uri)
            throw VFSError.ioError(
                "无法创建远程暂存目录的所有权标记，已中止传输且未复制任何成员：\(uri.displayPath)（\(error.localizedDescription)）"
            )
        }
        lock.withLock {
            created = true
            markerName = name
            markerToken = token
            if identity == nil {
                identity = CopiedMemberIdentity(
                    kind: .directory,
                    identityStrength: .unknown
                )
            }
        }
    }

    /// Backwards-compatible wrapper; prefer `writeOwnershipMarker` so failures are surfaced.
    @discardableResult
    public func markRemoteDirectoryCreated(router: VFSRouter) async -> Bool {
        do {
            try await writeOwnershipMarker(router: router)
            return true
        } catch {
            return false
        }
    }

    public var wasCreatedByUs: Bool {
        lock.withLock { created }
    }

    public var createdIdentity: CopiedMemberIdentity? {
        lock.withLock { identity }
    }

    /// Name of the in-tree ownership marker for remote staging directories (used by callers that
    /// need diagnostics); `nil` for local staging and remote files.
    public var ownershipMarkerName: String? {
        lock.withLock { markerName }
    }

    /// Verifies that the staging root is still the exact object this task created before a commit.
    /// - Local: regular/dir kind + dev/ino/birthtime (and for local files, still the recorded kind).
    /// - Remote directory: the in-tree ownership marker token must still be present.
    /// - Remote file/symlink: recorded strong identity (or weak token + kind) must still match.
    public func verifyOwnership(router: VFSRouter) async -> Bool {
        let state = lock.withLock { (self.created, self.identity, self.markerName, self.markerToken) }
        guard state.0 else { return false }
        let (_, recorded, markerName, markerToken) = state

        if let localURL = uri.localFileURL {
            guard let recorded else { return false }
            var st = stat()
            guard Darwin.lstat(localURL.path, &st) == 0 else { return false }
            let kind = CopiedMemberIdentity.kind(forMode: st.st_mode)
            guard kind == recorded.kind else { return false }
            if let dev = recorded.localDevice, let ino = recorded.localInode {
                guard UInt64(st.st_dev) == dev, UInt64(st.st_ino) == ino else { return false }
            } else {
                return false
            }
            if let birth = recorded.localBirthSeconds {
                guard Int64(st.st_birthtimespec.tv_sec) == birth else { return false }
            }
            return true
        }

        guard let current = try? await router.probeItem(at: uri) else { return false }
        let currentKind: CopiedMemberKind = current.isSymbolicLink ? .symlink : (current.isPhysicalDirectory ? .directory : .file)

        if let markerName, let markerToken {
            guard currentKind == .directory else { return false }
            let markerURI = uri.appendingPathComponent(markerName, isDirectory: false)
            guard await Self.verifyOwnershipMarker(
                at: markerURI,
                expectedToken: markerToken,
                router: router
            ) else { return false }
            return true
        }

        // Remote directory without a marker cannot be proven ours.
        if currentKind == .directory { return false }
        guard let recorded else { return false }
        guard currentKind == recorded.kind else { return false }
        if recorded.identityStrength == .strong, let token = recorded.versionToken {
            guard current.effectiveIdentityStrength == .strong, current.fileIdentity == token else { return false }
            if let size = recorded.size, current.size != size { return false }
            return true
        }
        if let token = recorded.versionToken {
            guard current.fileIdentity == token else { return false }
            if let size = recorded.size, current.size != size { return false }
            return true
        }
        // Legacy/mock remote providers without an identity token: verify kind + recorded size.
        if let size = recorded.size, current.size != size { return false }
        return true
    }

    /// Removes the in-tree ownership marker from the committed target directory (R4-04). Must be
    /// called immediately after an exclusive commit succeeds and before source cleanup. Only
    /// touches the marker belonging to this ownership instance; returns `false` if it could not be
    /// verified/removed.
    @discardableResult
    public func finishCommit(router: VFSRouter, target: FileURI) async -> Bool {
        let (markerName, markerToken) = lock.withLock { (self.markerName, self.markerToken) }
        guard let markerName, let markerToken else { return true }
        let markerURI = target.appendingPathComponent(markerName, isDirectory: false)
        guard await Self.verifyOwnershipMarker(
            at: markerURI,
            expectedToken: markerToken,
            router: router
        ) else { return false }
        do {
            try await router.removeNonDirectoryItem(at: markerURI)
        } catch {
            return false
        }
        lock.withLock {
            self.markerName = nil
            self.markerToken = nil
        }
        return true
    }

    /// Strictly verifies the in-tree ownership marker (R5-05): only a successful read stream,
    /// complete read to EOF, valid UTF-8 decoding and an exact token match prove ownership. Any
    /// read error (timeout/network/permission), empty/oversized data, invalid UTF-8 or mismatched
    /// token returns `false`, blocking both commit and recursive cleanup.
    private static func verifyOwnershipMarker(
        at markerURI: FileURI,
        expectedToken: String,
        router: VFSRouter
    ) async -> Bool {
        guard let actual = await readOwnershipMarker(at: markerURI, router: router) else {
            return false
        }
        return actual == expectedToken
    }

    /// Reads the complete marker object. Returns `nil` on open/read/close failure, oversized data
    /// or invalid UTF-8; never falls back to "marker exists so it must be ours".
    private static func readOwnershipMarker(at uri: FileURI, router: VFSRouter) async -> String? {
        do {
            let reader = try await router.openReadStream(at: uri)
            var data = Data()
            do {
                while true {
                    let chunk = try await reader.read(maxLength: 256)
                    if chunk.isEmpty { break }
                    data.append(chunk)
                    if data.count > 4096 {
                        try? await reader.close()
                        return nil
                    }
                }
                try await reader.close()
            } catch {
                try? await reader.close()
                return nil
            }
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return nil }
            return text
        } catch {
            return nil
        }
    }

    /// Removes the staging object only when it was created by this task and still matches the
    /// recorded identity/marker. Never touches a competing object or an unverifiable remote
    /// directory.
    @discardableResult
    public func cleanup(router: VFSRouter) async -> Bool {
        let state = lock.withLock { (self.created, self.identity, self.markerName, self.markerToken) }
        let (owned, recorded, markerName, markerToken) = state
        guard owned else { return false }

        // Verify the current object still matches what we created (kind + identity, ignoring size
        // and mtime because a staged file may have grown since it was created/opened).
        if let localURL = uri.localFileURL {
            guard let recorded else { return false }
            var st = stat()
            guard Darwin.lstat(localURL.path, &st) == 0 else { return false }
            let currentKind = CopiedMemberIdentity.kind(forMode: st.st_mode)
            guard currentKind == recorded.kind else { return false }
            if let dev = recorded.localDevice, let ino = recorded.localInode {
                guard UInt64(st.st_dev) == dev, UInt64(st.st_ino) == ino else { return false }
            } else {
                return false
            }
            if let birth = recorded.localBirthSeconds {
                guard Int64(st.st_birthtimespec.tv_sec) == birth else { return false }
            }
        } else {
            do {
                guard let current = try await router.probeItem(at: uri) else { return false }
                let currentKind: CopiedMemberKind = current.isSymbolicLink ? .symlink : (current.isPhysicalDirectory ? .directory : .file)
                if let markerName, let markerToken {
                    // Remote staging directory: the in-tree marker is the proof of ownership.
                    guard currentKind == .directory else { return false }
                    let markerURI = uri.appendingPathComponent(markerName, isDirectory: false)
                    guard await Self.verifyOwnershipMarker(
                        at: markerURI,
                        expectedToken: markerToken,
                        router: router
                    ) else { return false }
                } else if currentKind == .directory {
                    // Remote directory without a marker cannot be proven ours: never recursively
                    // delete it (R4-04).
                    return false
                } else {
                    guard let recorded else { return false }
                    guard currentKind == recorded.kind else { return false }
                    if recorded.identityStrength == .strong, let token = recorded.versionToken {
                        guard current.effectiveIdentityStrength == .strong, current.fileIdentity == token else { return false }
                        if let size = recorded.size, current.size != size { return false }
                    } else if let token = recorded.versionToken {
                        guard current.fileIdentity == token else { return false }
                        if let size = recorded.size, current.size != size { return false }
                    } else {
                        // Legacy/mock remote provider without identity: kind + size only.
                        if let size = recorded.size, current.size != size { return false }
                    }
                }
            } catch {
                return false
            }
        }

        do {
            let currentItem = try await router.probeItem(at: uri)
            guard let currentItem else { return false }
            if currentItem.isPhysicalDirectory {
                try await router.deletePermanently(itemAt: uri)
            } else {
                try await router.removeNonDirectoryItem(at: uri)
            }
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Dual Length Validation (R2-04)

public enum CopyLengthValidator {
    /// Validates copied byte counts against BOTH the source metadata size and the reader's declared
    /// total size. If both are known and disagree, the transfer is rejected as truncated/conflicting
    /// before anything is committed or deleted.
    public static func validate(actual: Int64, sourceSize: Int64?, readerTotal: Int64?) throws {
        if let sourceSize, let readerTotal, sourceSize != readerTotal {
            throw VFSError.ioError(
                "源元数据长度（\(sourceSize) 字节）与读取流声明长度（\(readerTotal) 字节）不一致，已中止以避免提交或删除不完整数据"
            )
        }
        if let sourceSize, actual != sourceSize {
            throw VFSError.ioError("复制数据长度与源元数据不一致：预期 \(sourceSize) 字节，实际 \(actual) 字节")
        }
        if let readerTotal, actual != readerTotal {
            throw VFSError.ioError("复制数据长度与读取流声明不一致：预期 \(readerTotal) 字节，实际 \(actual) 字节")
        }
    }

    /// Throws when both known values already disagree, before a writer is even opened.
    public static func validateDeclaredSizes(sourceSize: Int64?, readerTotal: Int64?) throws {
        if let sourceSize, let readerTotal, sourceSize != readerTotal {
            throw VFSError.ioError(
                "源元数据长度（\(sourceSize) 字节）与读取流声明长度（\(readerTotal) 字节）不一致，已中止以避免提交或删除不完整数据"
            )
        }
    }
}

// MARK: - Strict Local Attribute Preservation (R2-13)

public enum LocalAttributePreserver {
    /// Applies the source's POSIX mode bits (including execute bits) and modification date to a
    /// local target. Unlike the old best-effort behavior, a failure is surfaced as an error so a
    /// copy/move cannot silently lose executable attributes.
    public static func apply(from sourceMeta: FileItem, to target: FileURI) throws {
        guard target.isLocal, !sourceMeta.isSymbolicLink, let targetURL = target.localFileURL else { return }
        var attrs: [FileAttributeKey: Any] = [:]
        if let mode = sourceMeta.posixPermissions {
            attrs[.posixPermissions] = NSNumber(value: mode & 0o7777)
        }
        if let modified = sourceMeta.modifiedAt {
            attrs[.modificationDate] = modified
        }
        guard !attrs.isEmpty else { return }
        do {
            try FileManager.default.setAttributes(attrs, ofItemAtPath: targetURL.path)
        } catch {
            throw VFSError.ioError(
                "无法保留文件权限/修改时间「\(targetURL.lastPathComponent)」：\(error.localizedDescription)"
            )
        }
    }
}

// MARK: - Exclusive Atomic Rename (local, RENAME_EXCL + link/unlink fallback, R3-03)

public enum ExclusiveRename {
    public enum Outcome: Sendable {
        case renamed
        case destinationExists
        case unsupported
    }

    public typealias RenameExclusiveFunction = @Sendable (_ source: String, _ destination: String, _ flags: UInt32) -> (result: Int32, errorCode: Int32)

    /// Convenience test seam matching the raw `renamex_np` calling convention: return `0` on
    /// success or `-1` after setting `errno` (e.g., `errno = ENOTSUP`).
    public typealias RenameExclusiveErrorCodeFunction = @Sendable (_ source: String, _ destination: String, _ flags: UInt32) -> Int32

    /// Test seam: when set in the current structured-concurrency task context, used instead of
    /// `renamex_np` (e.g., to simulate `ENOTSUP` and exercise the `linkat` fallback). Production
    /// leaves this `nil`.
    ///
    /// `@TaskLocal` (not process-global mutable state) keeps concurrent tests isolated: only tasks
    /// spawned inside `$renameExclusiveOverride.withValue { ... }` observe the override (R3-03).
    @TaskLocal public static var renameExclusiveOverride: RenameExclusiveFunction?

    private static func defaultRenameExclusive(_ source: String, _ destination: String, _ flags: UInt32) -> (result: Int32, errorCode: Int32) {
        let result = Darwin.renamex_np(source, destination, flags)
        return (result, result == 0 ? 0 : errno)
    }

    /// Atomically renames `source` to `destination` only if `destination` does not exist.
    ///
    /// - Primary: `renamex_np(..., RENAME_EXCL)`.
    /// - Fallback when the volume reports `ENOTSUP`/`ENOSYS`/`EOPNOTSUPP`:
    ///   * regular files and symlinks: POSIX `link(2)` + `unlink(2)`. `link` atomically fails with
    ///     `EEXIST` when the destination exists, so a racing target is never overwritten;
    ///   * directories: returns `.unsupported` — callers must surface a clear error instead of
    ///     ever degrading to a `lstat` + plain `rename` (which could overwrite a racing target).
    /// Test seam overload for closures that follow the raw `renamex_np` convention (returning
    /// `0`/`-1` and setting `errno` on failure).
    public static func rename(
        source: URL,
        destination: URL,
        renameExclusive: @escaping RenameExclusiveErrorCodeFunction
    ) -> Outcome {
        rename(source: source, destination: destination, renameExclusive: { src, dst, flags in
            let result = renameExclusive(src, dst, flags)
            return (result, result == 0 ? 0 : errno)
        })
    }

    public static func rename(
        source: URL,
        destination: URL,
        renameExclusive: RenameExclusiveFunction? = nil
    ) -> Outcome {
        let operation = renameExclusive ?? renameExclusiveOverride ?? defaultRenameExclusive
        let (result, code) = operation(source.path, destination.path, UInt32(RENAME_EXCL))
        if result == 0 { return .renamed }
        if code == EEXIST || code == ENOTEMPTY { return .destinationExists }

        guard code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS || code == EINVAL else {
            return .unsupported
        }

        var sourceStat = stat()
        guard Darwin.lstat(source.path, &sourceStat) == 0 else { return .unsupported }
        let kind = CopiedMemberIdentity.kind(forMode: sourceStat.st_mode)
        if kind == .directory {
            // Never fall back to lstat + rename for directories.
            return .unsupported
        }

        // Files and symlinks: hard-link + unlink. `linkat(..., flags: 0)` fails atomically with
        // EEXIST when the destination exists (strict no-overwrite commit) and links a symlink
        // itself rather than following it (unlike `link(2)` on macOS).
        if Darwin.linkat(AT_FDCWD, source.path, AT_FDCWD, destination.path, 0) != 0 {
            let linkErr = errno
            if linkErr == EEXIST { return .destinationExists }
            return .unsupported
        }
        // Verify the link we created has the expected kind (defends against a volume whose `link`
        // follows symlinks: we must never turn a symlink move into a hard link to its target).
        var destStat = stat()
        if Darwin.lstat(destination.path, &destStat) != 0
            || CopiedMemberIdentity.kind(forMode: destStat.st_mode) != kind {
            _ = Darwin.unlink(destination.path)
            return .unsupported
        }
        if Darwin.unlink(source.path) != 0 {
            // Source unlink failed: remove the link we just created and report unsupported. The
            // source remains intact and the destination is untouched.
            _ = Darwin.unlink(destination.path)
            return .unsupported
        }
        return .renamed
    }
}

// MARK: - Remote Mutation Result Classification (R4-01)

/// How a remote mutation failure should be interpreted for data-safety decisions.
public enum RemoteMutationFailureKind: Sendable, Equatable {
    /// The server explicitly reported the target is absent (HTTP 404 / `.notFound`).
    case confirmedAbsent
    /// The server explicitly rejected the request and did NOT execute it (HTTP 400/401/403/405/
    /// 409/412, `.identityMismatch`, `.authenticationRequired`, `.unsupportedOperation`, ...).
    case definiteRejection
    /// Transport failure, timeout, cancellation, 5xx, or an ambiguous partial/multi-status response:
    /// the server may or may not have executed the mutation. Never assume the source is intact.
    case uncertain
}

public extension Error {
    /// Classifies a remote mutation failure conservatively. Only a clear HTTP 4xx rejection or a
    /// structured precondition failure counts as "definitely not deleted"; everything ambiguous is
    /// `.uncertain` so callers keep the last remaining copy.
    var remoteMutationFailureKind: RemoteMutationFailureKind {
        if self is CancellationError { return .uncertain }
        if self is URLError { return .uncertain }
        let nsError = self as NSError
        if nsError.domain == NSURLErrorDomain { return .uncertain }
        guard let vfs = self as? VFSError else { return .uncertain }
        switch vfs {
        case .notFound:
            return .confirmedAbsent
        case .identityMismatch, .authenticationRequired, .permissionDenied, .alreadyExists,
             .unsupportedOperation, .readOnlyProvider:
            return .definiteRejection
        case .remoteError(let message):
            return Self.classifyRemoteErrorMessage(message)
        default:
            return .uncertain
        }
    }

    private static func classifyRemoteErrorMessage(_ message: String) -> RemoteMutationFailureKind {
        // A 207 Multi-Status partial failure (or unparsable body) may have executed some/all
        // sub-operations; never treat it as a clean rejection.
        if message.contains("部分失败") || message.contains("Multi-Status") || message.contains("未返回任何有效响应") {
            return .uncertain
        }
        if let status = Self.httpStatus(in: message) {
            if status == 404 { return .confirmedAbsent }
            if status == 408 { return .uncertain }
            if (400...499).contains(status) { return .definiteRejection }
            return .uncertain
        }
        // Network/timeouts and unknown errors are ambiguous; the server may have executed DELETE
        // before the response was lost.
        if message.contains("网络请求失败") || message.localizedCaseInsensitiveContains("timeout")
            || message.localizedCaseInsensitiveContains("timed out") || message.contains("超时")
            || message.contains("连接中断") || message.contains("连接重置") {
            return .uncertain
        }
        return .uncertain
    }

    private static func httpStatus(in message: String) -> Int? {
        guard let range = message.range(of: "HTTP ") else { return nil }
        var digits = ""
        for ch in message[range.upperBound...] {
            if ch.isNumber {
                digits.append(ch)
                if digits.count == 3 { break }
            } else {
                break
            }
        }
        guard digits.count == 3, let status = Int(digits), (100...599).contains(status) else { return nil }
        return status
    }
}

// MARK: - S3 Prefix Move Partial Failure (R3-11 / R4-01)

/// One object copied during an S3 prefix/object move (`source` object key -> `destination` object
/// key), including the strong version token (ETag) returned by the server's `CopyObject` response
/// for the destination copy. Compensation may only delete that destination copy conditionally on
/// this token (R5-01).
public struct S3ObjectMoveRecord: Sendable, Hashable, Codable {
    public let source: FileURI
    public let destination: FileURI
    /// Strong identity token of the destination copy we created (`s3:<etag>`), when the server
    /// returned one. `nil` means the target copy cannot be safely deleted/verified.
    public let destinationIdentityToken: String?

    public init(source: FileURI, destination: FileURI, destinationIdentityToken: String? = nil) {
        self.source = source
        self.destination = destination
        self.destinationIdentityToken = destinationIdentityToken
    }

    // Equality/hash deliberately compare the move endpoints only: pre-R5 tests and callers build
    // expected records without server version tokens. Token correctness is verified directly by
    // compensation before any destination delete.
    public static func == (lhs: S3ObjectMoveRecord, rhs: S3ObjectMoveRecord) -> Bool {
        lhs.source == rhs.source && lhs.destination == rhs.destination
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(source)
        hasher.combine(destination)
    }
}

/// Content version of a source object captured when the S3 move copied it. Used when a source
/// DELETE result is uncertain: only a source that can be proven to still be this exact version may
/// have its destination copy removed.
public struct S3ExpectedSourceVersion: Sendable, Hashable {
    public let size: Int64?
    /// Strong identity token captured at copy time (e.g. `s3:<etag>`).
    public let strongIdentity: String?
    public let modifiedAt: Date?

    public init(size: Int64?, strongIdentity: String?, modifiedAt: Date?) {
        self.size = size
        self.strongIdentity = strongIdentity
        self.modifiedAt = modifiedAt
    }

    public func matches(_ item: FileItem) -> (matches: Bool, reason: String?) {
        if item.isSymbolicLink || item.isPhysicalDirectory {
            return (false, "源对象类型已变化")
        }
        if let strongIdentity {
            guard item.effectiveIdentityStrength == .strong, item.fileIdentity == strongIdentity else {
                return (false, "源对象身份/版本已变化")
            }
            if let size, item.size != size {
                return (false, "源对象大小已变化")
            }
            return (true, nil)
        }
        guard size != nil || modifiedAt != nil else {
            return (false, "缺少可核验的源版本信息")
        }
        if let size {
            guard item.size == size else { return (false, "源对象大小已变化") }
        }
        if let modifiedAt {
            guard item.modifiedAt == modifiedAt else { return (false, "源对象修改时间已变化") }
        }
        return (true, nil)
    }
}

/// Shared compensation for a partial S3 prefix/object move (R3-11 / R4-01).
///
/// - `deletedSourceObjects`: known deleted → move the destination copy back to the source.
/// - `uncertainSourceObjects`: DELETE result unknown → NEVER blindly delete the destination copy.
///   Re-probe the source first:
///   * source confirmed absent → move the destination copy back (restore the source);
///   * source confirmed present with matching content version → the destination copy is an extra
///     duplicate and may be removed;
///   * source present but changed, or probe failed → keep the destination copy and report the
///     pending restore location so at least one complete copy always survives.
/// - other copied objects: source still intact (definite rejection / copy phase) → remove the extra
///   destination copy.
public enum S3PartialMoveCompensator {
    /// Strong S3 destination version token: `s3:<etag>` with a non-empty ETag that is not the
    /// weak `s3:<seconds>:<size>` fallback shape.
    static func isStrongDestinationToken(_ token: String?) -> Bool {
        guard let token, token.hasPrefix("s3:") else { return false }
        let suffix = String(token.dropFirst(3))
        if RemoteWeakIdentityRule.isFallbackTimestampAndSize(suffix[...]) {
            return false
        }
        return !suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Returns human-readable descriptions of every compensation step that failed or was left
    /// pending; an empty array means the disk was fully restored for the failed move.
    public static func compensate(
        _ partial: S3PrefixMovePartialError,
        router: VFSRouter
    ) async -> [String] {
        var failures: [String] = []
        let deletedSources = Set(partial.deletedSourceObjects)
        let uncertainSources = Set(partial.uncertainSourceObjects)
        let nonDirectoryRecords = partial.copiedObjects.filter { !$0.destination.isS3DirectoryPrefix }
        let directoryRecords = partial.copiedObjects.filter { $0.destination.isS3DirectoryPrefix }

        func describe(_ from: FileURI, _ to: FileURI, _ error: Error) -> String {
            "\(from.displayPath) → \(to.displayPath)：\(error.localizedDescription)"
        }

        /// Rule B (R5-01): removing an extra destination copy is only allowed when we can prove the
        /// target is still the exact version this task copied (strong destination token). Never
        /// blind-delete a target that another client may have updated.
        func removeExtraDestination(_ record: S3ObjectMoveRecord, isDirectoryMarker: Bool) async {
            if isDirectoryMarker {
                // A folder marker carries no user data; remove it only after its children are gone.
                do {
                    try await router.removeEmptyDirectory(at: record.destination)
                } catch {
                    failures.append("移除多余的目标目录标记「\(record.destination.displayPath)」失败：\(error.localizedDescription)")
                }
                return
            }
            guard let token = record.destinationIdentityToken, !token.isEmpty else {
                failures.append("缺少目标对象强版本令牌，拒绝盲删目标副本，待手动清理：\(record.destination.displayPath)")
                return
            }
            do {
                try await router.deletePermanentlyIfMatches(
                    at: record.destination,
                    expectedIdentity: token
                )
            } catch let error as VFSError {
                switch error {
                case .notFound:
                    return
                case .identityMismatch:
                    failures.append("目标对象已被其他客户端修改，保留更新后的目标副本：\(record.destination.displayPath)")
                case .unsupportedOperation:
                    failures.append("后端不支持条件删除，拒绝盲删目标副本，待手动清理：\(record.destination.displayPath)")
                default:
                    failures.append("条件删除多余目标对象「\(record.destination.displayPath)」失败：\(error.localizedDescription)")
                }
            } catch {
                failures.append("条件删除多余目标对象「\(record.destination.displayPath)」失败：\(error.localizedDescription)")
            }
        }

        /// R6-01: restoring a deleted source from its destination copy is only allowed when the
        /// destination still has the exact strong version token this task copied. If the target
        /// was updated by another client, NEVER move it back into the source/staging path (the
        /// outer ownership cleanup would then delete the new content): keep the updated target in
        /// place and report the incomplete compensation.
        func restoreFromDestination(_ record: S3ObjectMoveRecord) async {
            guard Self.isStrongDestinationToken(record.destinationIdentityToken) else {
                failures.append("缺少目标强版本令牌，无法安全恢复源对象，已保留目标副本待人工处理（源「\(record.source.displayPath)」← 目标「\(record.destination.displayPath)」）")
                return
            }
            do {
                try await router.moveExclusiveIfSourceMatches(
                    from: record.destination,
                    to: record.source,
                    expectedSourceIdentity: record.destinationIdentityToken ?? ""
                )
            } catch let error as VFSError {
                switch error {
                case .identityMismatch:
                    failures.append("恢复源对象失败：目标版本已变化（可能已被其他客户端更新），已保留目标（保留更新后的目标，未搬回源/暂存位置；源「\(record.source.displayPath)」← 目标「\(record.destination.displayPath)」）")
                case .alreadyExists:
                    failures.append("恢复源对象失败：源路径已被占用，已保留目标副本（源「\(record.source.displayPath)」← 目标「\(record.destination.displayPath)」）")
                case .notFound:
                    failures.append("恢复源对象失败：目标副本已不存在，无法恢复源对象（源「\(record.source.displayPath)」← 目标「\(record.destination.displayPath)」）")
                default:
                    failures.append("从目标副本恢复源对象失败（目标副本已保留）「\(record.source.displayPath)」←「\(record.destination.displayPath)」：\(error.localizedDescription)")
                }
            } catch {
                failures.append("从目标副本恢复源对象失败（目标副本已保留）「\(record.source.displayPath)」←「\(record.destination.displayPath)」：\(error.localizedDescription)")
            }
        }

        /// Rule A (R5-01): when DELETE's result is unknown, the server may still complete a queued
        /// delete of the source. If the source is visible (or the probe fails), deleting the target
        /// copy could lose the last complete copy after that delayed delete lands. Keep the target
        /// and report the pending restore location.
        func keepDestinationPending(_ record: S3ObjectMoveRecord, reason: String) {
            failures.append("源删除结果未知，保留目标副本以防延迟删除生效（源「\(record.source.displayPath)」← 目标「\(record.destination.displayPath)」）：\(reason)")
        }

        for record in nonDirectoryRecords {
            if deletedSources.contains(record.source) {
                await restoreFromDestination(record)
                continue
            }
            if uncertainSources.contains(record.source) {
                let sourceState: Result<FileItem?, Error>
                do {
                    sourceState = .success(try await router.probeItem(at: record.source))
                } catch {
                    sourceState = .failure(error)
                }
                switch sourceState {
                case .failure(let error):
                    keepDestinationPending(record, reason: "重新探测源对象失败：\(error.localizedDescription)")
                case .success(nil):
                    // Source confirmed gone: the target copy is the only copy, restore it.
                    await restoreFromDestination(record)
                case .success(let item?):
                    // Source still visible: a delayed DELETE may still be in flight, so NEVER
                    // delete the target copy. Keep it and report the pending location.
                    let detail: String
                    if let expected = partial.sourceVersions[record.source] {
                        let result = expected.matches(item)
                        detail = result.matches
                            ? "源对象当前仍存在且与复制时版本一致，但 DELETE 结果未知"
                            : (result.reason ?? "源对象当前仍存在但版本已变化")
                    } else {
                        detail = "源对象当前仍存在"
                    }
                    keepDestinationPending(record, reason: detail)
                }
                continue
            }
            // Definite rejection / DELETE not attempted: source is confirmed intact; remove the
            // extra destination copy only after verifying it is our exact copied version.
            await removeExtraDestination(record, isDirectoryMarker: false)
        }

        for record in directoryRecords {
            if deletedSources.contains(record.source) {
                await restoreFromDestination(record)
                continue
            }
            if uncertainSources.contains(record.source) {
                do {
                    if try await router.probeItem(at: record.source) != nil {
                        keepDestinationPending(record, reason: "源目录标记仍存在，但 DELETE 结果未知")
                    } else {
                        await restoreFromDestination(record)
                    }
                } catch {
                    keepDestinationPending(record, reason: "重新探测源目录标记失败：\(error.localizedDescription)")
                }
                continue
            }
            await removeExtraDestination(record, isDirectoryMarker: true)
        }
        return failures
    }
}

/// Structured partial-failure report for an S3 prefix/object move that copied objects and then
/// failed while deleting source objects. Carries enough information for `AtomicBatchMover` to
/// restore deleted source objects from their destination copies and remove the remaining copies.
public struct S3PrefixMovePartialError: Error, LocalizedError, Sendable {
    public let sourcePrefix: FileURI
    public let destinationPrefix: FileURI
    /// Every object that was successfully copied (source key -> destination key).
    public let copiedObjects: [S3ObjectMoveRecord]
    /// Source objects with a confirmed successful DELETE response (known gone).
    public let deletedSourceObjects: [FileURI]
    /// Source objects whose DELETE result is unknown (network timeout/cancellation/5xx/ambiguous).
    /// The destination copy MUST NOT be blindly removed for these; re-probe the source first.
    public let uncertainSourceObjects: [FileURI]
    /// Copy-time content versions for source objects, used to verify an uncertain source.
    public let sourceVersions: [FileURI: S3ExpectedSourceVersion]
    public let underlyingDescription: String

    public init(
        sourcePrefix: FileURI,
        destinationPrefix: FileURI,
        copiedObjects: [S3ObjectMoveRecord],
        deletedSourceObjects: [FileURI],
        underlyingDescription: String,
        uncertainSourceObjects: [FileURI] = [],
        sourceVersions: [FileURI: S3ExpectedSourceVersion] = [:]
    ) {
        self.sourcePrefix = sourcePrefix
        self.destinationPrefix = destinationPrefix
        self.copiedObjects = copiedObjects
        self.deletedSourceObjects = deletedSourceObjects
        self.underlyingDescription = underlyingDescription
        self.uncertainSourceObjects = uncertainSourceObjects
        self.sourceVersions = sourceVersions
    }

    public var errorDescription: String? {
        var parts = "对象存储目录移动部分失败：已复制 \(copiedObjects.count) 个对象、已删除 \(deletedSourceObjects.count) 个源对象"
        if !uncertainSourceObjects.isEmpty {
            parts += "、\(uncertainSourceObjects.count) 个源对象删除结果未知"
        }
        return parts + "；\(underlyingDescription)"
    }
}

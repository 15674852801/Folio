import Foundation

/// Shared recognition of weak fallback remote content-version tokens.
///
/// Remote providers without an ETag/strong identity emit `webdav:<mtime>:<size>` or
/// `s3:<mtime>:<size>`, where `<mtime>` is a `timeIntervalSince1970` value (often with a decimal
/// fraction, e.g. `1704164645.0`, or `-1` when unknown) and `<size>` is an integer (`-1` when
/// unknown). Any code that decides whether a token is a strong ETag must use this rule; parsing
/// the timestamp with `Int64` would miss decimal timestamps and misclassify them as strong (R7-01).
enum RemoteWeakIdentityRule {
    static func isFallbackTimestampAndSize(_ suffix: Substring) -> Bool {
        let parts = suffix.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        guard let timestamp = Double(parts[0]), timestamp.isFinite else { return false }
        return Int64(parts[1]) != nil
    }
}


// MARK: - macOS Finder Color Tags

public enum TagColor: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case red
    case orange
    case yellow
    case green
    case blue
    case purple
    case gray

    public var id: String { rawValue }

    /// Standard Finder tag string written to `URLResourceValues.tagNames`.
    public var finderTagName: String {
        switch self {
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .gray: return "Gray"
        }
    }

    public var localizedName: String {
        switch self {
        case .red: return "红色"
        case .orange: return "橙色"
        case .yellow: return "黄色"
        case .green: return "绿色"
        case .blue: return "蓝色"
        case .purple: return "紫色"
        case .gray: return "灰色"
        }
    }

    /// Maps English or Simplified Chinese macOS Finder tag names to `TagColor`.
    public init?(finderTagName: String) {
        let lower = finderTagName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "red", "红色": self = .red
        case "orange", "橙色": self = .orange
        case "yellow", "黄色": self = .yellow
        case "green", "绿色": self = .green
        case "blue", "蓝色": self = .blue
        case "purple", "紫色": self = .purple
        case "gray", "grey", "灰色": self = .gray
        default: return nil
        }
    }
}

// MARK: - Git Status

public enum GitFileStatus: String, Codable, Sendable, Hashable {
    case clean
    case modified
    case added
    case deleted
    case renamed
    case copied
    case untracked
    case ignored
    case conflict

    public var shortCode: String {
        switch self {
        case .clean: return ""
        case .modified: return "M"
        case .added: return "A"
        case .deleted: return "D"
        case .renamed: return "R"
        case .copied: return "C"
        case .untracked: return "?"
        case .ignored: return "!"
        case .conflict: return "U"
        }
    }

    public var localizedLabel: String {
        switch self {
        case .clean: return "无变更"
        case .modified: return "已修改"
        case .added: return "已暂存新增"
        case .deleted: return "已删除"
        case .renamed: return "已重命名"
        case .copied: return "已复制"
        case .untracked: return "未跟踪"
        case .ignored: return "已忽略"
        case .conflict: return "合并冲突"
        }
    }
}

public struct GitRepoSummary: Sendable, Hashable, Codable {
    public let rootURI: FileURI
    public let branch: String
    public let ahead: Int
    public let behind: Int
    public let changedCount: Int
    public let isDegradedLargeRepo: Bool
    /// Keyed by standardized absolute POSIX path.
    public let fileStatuses: [String: GitFileStatus]

    public var isDirty: Bool { changedCount > 0 }

    public init(
        rootURI: FileURI,
        branch: String,
        ahead: Int = 0,
        behind: Int = 0,
        changedCount: Int = 0,
        isDegradedLargeRepo: Bool = false,
        fileStatuses: [String: GitFileStatus] = [:]
    ) {
        self.rootURI = rootURI
        self.branch = branch
        self.ahead = ahead
        self.behind = behind
        self.changedCount = changedCount
        self.isDegradedLargeRepo = isDegradedLargeRepo
        self.fileStatuses = fileStatuses
    }

    public func status(for uri: FileURI) -> GitFileStatus? {
        guard uri.isLocal else { return nil }
        return fileStatuses[uri.path]
    }
}

// MARK: - iCloud Status

public enum ICloudStatus: String, Codable, Sendable, Hashable {
    case notApplicable
    case current
    case notDownloaded
    case downloading
    case uploading
    case error

    public var localizedLabel: String {
        switch self {
        case .notApplicable: return ""
        case .current: return "已同步到本地"
        case .notDownloaded: return "仅在 iCloud"
        case .downloading: return "正在下载"
        case .uploading: return "正在上传"
        case .error: return "同步异常"
        }
    }
}

// MARK: - FileKind & FileItem

public enum FileKind: String, Codable, Sendable, Hashable {
    case folder
    case regularFile
    case symlink
    case archive
    case application
    case package
    case volume
    case alias
    case unknown

    public var isDirectoryLike: Bool {
        switch self {
        case .folder, .volume:
            return true
        default:
            return false
        }
    }

    /// Physical on-disk container semantics used by transfer/copy engines. Application bundles
    /// (`.app`) and packages (`.bundle`, `.rtfd`, …) are directories on disk even though the
    /// browser presents them as a single openable item.
    public var isPhysicalDirectory: Bool {
        switch self {
        case .folder, .volume, .application, .package:
            return true
        default:
            return false
        }
    }

    public var isBrowsableContainer: Bool {
        switch self {
        case .folder, .volume, .archive:
            return true
        default:
            return false
        }
    }

    public var localizedDescription: String {
        switch self {
        case .folder: return "文件夹"
        case .regularFile: return "文稿"
        case .symlink: return "符号链接"
        case .archive: return "压缩包"
        case .application: return "应用程序"
        case .package: return "软件包"
        case .volume: return "宗卷"
        case .alias: return "替身"
        case .unknown: return "文件"
        }
    }
}

/// Reliability classification for a `FileItem.fileIdentity` token (R3-06).
/// - `strong`: a stable identity/version that proves the object is the same instance/version
///   (local `dev:ino:birthtime`, remote ETag/version ID, stable provider identity).
/// - `weak`: only metadata-derived info (`size + mtime`); a same-size/same-time replacement cannot
///   be distinguished from an in-place edit, so it must never authorize automatic deletion.
/// - `unknown`: no identity could be obtained.
public enum FileIdentityStrength: String, Codable, Sendable, Hashable {
    case strong
    case weak
    case unknown
}

public struct FileItem: Identifiable, Hashable, Codable, Sendable {
    public let uri: FileURI
    public var id: FileURI { uri }

    public let name: String
    public let kind: FileKind
    public let size: Int64?
    public let createdAt: Date?
    public let modifiedAt: Date?
    public let contentTypeIdentifier: String?
    public let typeDescription: String
    public let isHidden: Bool
    public let isWritable: Bool
    public let isExecutable: Bool
    public let isSymlink: Bool
    public let symlinkTarget: String?
    public let posixPermissions: Int?
    public let ownerName: String?
    public let groupName: String?
    public let tags: [TagColor]
    public let customTagNames: [String]
    public let iCloudStatus: ICloudStatus
    public let gitStatus: GitFileStatus?
    public let childCount: Int?
    /// Stable identity/version token for change detection. Local files use `(st_dev, st_ino)`;
    /// remote providers use the strongest token available (ETag / mtime+size / stable ID).
    /// `nil` means the provider cannot supply a reliable identity.
    public let fileIdentity: String?
    /// Optional explicit classification of `fileIdentity`. When `nil`, a present token defaults to
    /// `.strong` and a missing token to `.unknown` (see `effectiveIdentityStrength`).
    public let fileIdentityStrength: FileIdentityStrength?

    public init(
        uri: FileURI,
        name: String,
        kind: FileKind,
        size: Int64? = nil,
        createdAt: Date? = nil,
        modifiedAt: Date? = nil,
        contentTypeIdentifier: String? = nil,
        typeDescription: String? = nil,
        isHidden: Bool = false,
        isWritable: Bool = true,
        isExecutable: Bool = false,
        isSymlink: Bool = false,
        symlinkTarget: String? = nil,
        posixPermissions: Int? = nil,
        ownerName: String? = nil,
        groupName: String? = nil,
        tags: [TagColor] = [],
        customTagNames: [String] = [],
        iCloudStatus: ICloudStatus = .notApplicable,
        gitStatus: GitFileStatus? = nil,
        childCount: Int? = nil,
        fileIdentity: String? = nil,
        fileIdentityStrength: FileIdentityStrength? = nil
    ) {
        self.uri = uri
        self.name = name
        self.kind = kind
        self.size = size
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.contentTypeIdentifier = contentTypeIdentifier
        self.typeDescription = typeDescription ?? kind.localizedDescription
        self.isHidden = isHidden
        self.isWritable = isWritable
        self.isExecutable = isExecutable
        self.isSymlink = isSymlink
        self.symlinkTarget = symlinkTarget
        self.posixPermissions = posixPermissions
        self.ownerName = ownerName
        self.groupName = groupName
        self.tags = tags
        self.customTagNames = customTagNames
        self.iCloudStatus = iCloudStatus
        self.gitStatus = gitStatus
        self.childCount = childCount
        self.fileIdentity = fileIdentity
        self.fileIdentityStrength = fileIdentityStrength
    }

    /// Effective identity strength: explicit classification wins. Otherwise infer from the legacy
    /// token shape so mocks/providers written before R3 still get conservative treatment:
    /// - `meta:<kind>:<size>:<mtime>` and `sftp:<date>:<size>` are metadata-only → `.weak`;
    /// - `webdav:` / `s3:` tokens whose suffix is `<mtime>:<size>` are fallback metadata → `.weak`;
    /// - other tokens (local `dev:ino:birth`, provider UUIDs, ETags) → `.strong`;
    /// - no token → `.unknown`.
    public var effectiveIdentityStrength: FileIdentityStrength {
        if let fileIdentityStrength { return fileIdentityStrength }
        guard let token = fileIdentity, !token.isEmpty else { return .unknown }
        if token.hasPrefix("meta:") || token.hasPrefix("sftp:") {
            return .weak
        }
        if token.hasPrefix("webdav:") || token.hasPrefix("s3:") {
            let suffix = token.dropFirst(token.hasPrefix("webdav:") ? 7 : 3)
            if RemoteWeakIdentityRule.isFallbackTimestampAndSize(suffix) {
                return .weak
            }
        }
        return .strong
    }

    /// Browser / presentation semantics: whether the item is navigable as a folder in the UI.
    public var isBrowsableFolder: Bool { kind.isDirectoryLike }
    public var isDirectory: Bool { isBrowsableFolder }
    /// True when the item is a symbolic link, whether the provider set `isSymlink` or only the
    /// `.symlink` kind. Copy/move code must never treat it as a regular file (R3-14).
    public var isSymbolicLink: Bool { isSymlink || kind == .symlink }
    /// Physical storage semantics: true for folders, volumes, application bundles and packages.
    /// Transfer engines use this to recurse into `.app` / `.bundle` trees instead of streaming
    /// them as a single regular file.
    public var isPhysicalDirectory: Bool { kind.isPhysicalDirectory }
    /// True for macOS application bundles and packages that are physically directories.
    public var isPackage: Bool { kind == .application || kind == .package }
    public var isArchive: Bool { kind == .archive }

    /// Filename stem without extension (for regular files/archives); full name for folders or hidden dotfiles without secondary extension.
    public var baseName: String {
        if isDirectory { return name }
        if name.hasPrefix(".") && !name.dropFirst().contains(".") {
            return name
        }
        let ext = (name as NSString).pathExtension
        if ext.isEmpty { return name }
        return (name as NSString).deletingPathExtension
    }

    /// Extension without leading dot (empty for folders or extensionless files).
    public var fileExtension: String {
        if isDirectory { return "" }
        if name.hasPrefix(".") && !name.dropFirst().contains(".") {
            return ""
        }
        return (name as NSString).pathExtension
    }

    public var formattedPermissions: String {
        guard let mode = posixPermissions else { return "—" }
        let prefix: String
        if isSymlink {
            prefix = "l"
        } else if isPhysicalDirectory {
            prefix = "d"
        } else {
            prefix = "-"
        }
        let bits = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x")
        ]
        var str = prefix
        for (mask, ch) in bits {
            str += (mode & mask) != 0 ? ch : "-"
        }
        return str
    }

    public var formattedSize: String {
        guard let bytes = size else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    public func withSize(_ newSize: Int64?) -> FileItem {
        FileItem(
            uri: uri, name: name, kind: kind, size: newSize,
            createdAt: createdAt, modifiedAt: modifiedAt,
            contentTypeIdentifier: contentTypeIdentifier, typeDescription: typeDescription,
            isHidden: isHidden, isWritable: isWritable, isExecutable: isExecutable,
            isSymlink: isSymlink, symlinkTarget: symlinkTarget,
            posixPermissions: posixPermissions, ownerName: ownerName, groupName: groupName,
            tags: tags, customTagNames: customTagNames,
            iCloudStatus: iCloudStatus, gitStatus: gitStatus, childCount: childCount,
            fileIdentity: fileIdentity, fileIdentityStrength: fileIdentityStrength
        )
    }

    public func withGitStatus(_ status: GitFileStatus?) -> FileItem {
        FileItem(
            uri: uri, name: name, kind: kind, size: size,
            createdAt: createdAt, modifiedAt: modifiedAt,
            contentTypeIdentifier: contentTypeIdentifier, typeDescription: typeDescription,
            isHidden: isHidden, isWritable: isWritable, isExecutable: isExecutable,
            isSymlink: isSymlink, symlinkTarget: symlinkTarget,
            posixPermissions: posixPermissions, ownerName: ownerName, groupName: groupName,
            tags: tags, customTagNames: customTagNames,
            iCloudStatus: iCloudStatus, gitStatus: status, childCount: childCount,
            fileIdentity: fileIdentity, fileIdentityStrength: fileIdentityStrength
        )
    }

    public func withTags(_ newTags: [TagColor]) -> FileItem {
        FileItem(
            uri: uri, name: name, kind: kind, size: size,
            createdAt: createdAt, modifiedAt: modifiedAt,
            contentTypeIdentifier: contentTypeIdentifier, typeDescription: typeDescription,
            isHidden: isHidden, isWritable: isWritable, isExecutable: isExecutable,
            isSymlink: isSymlink, symlinkTarget: symlinkTarget,
            posixPermissions: posixPermissions, ownerName: ownerName, groupName: groupName,
            tags: newTags, customTagNames: customTagNames,
            iCloudStatus: iCloudStatus, gitStatus: gitStatus, childCount: childCount,
            fileIdentity: fileIdentity, fileIdentityStrength: fileIdentityStrength
        )
    }
}

// MARK: - Volumes & Remote Bookmarks

public struct MountedVolume: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let uri: FileURI
    public let isInternal: Bool
    public let isRemovable: Bool
    public let isEjectable: Bool
    public let isNetworkVolume: Bool
    public let totalCapacity: Int64?
    public let availableCapacity: Int64?

    public var isExternal: Bool { !isInternal && !isNetworkVolume }

    public var formattedAvailableSpace: String? {
        guard let avail = availableCapacity else { return nil }
        // Virtual / FUSE / WebDAV cloud mounts often report 0/0 capacity; avoid misleading "0 KB".
        if avail <= 0 && (totalCapacity == nil || totalCapacity == 0) {
            return nil
        }
        return ByteCountFormatter.string(fromByteCount: avail, countStyle: .file)
    }

    public init(
        id: String,
        name: String,
        uri: FileURI,
        isInternal: Bool,
        isRemovable: Bool,
        isEjectable: Bool,
        isNetworkVolume: Bool = false,
        totalCapacity: Int64? = nil,
        availableCapacity: Int64? = nil
    ) {
        self.id = id
        self.name = name
        self.uri = uri
        self.isInternal = isInternal
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.isNetworkVolume = isNetworkVolume
        self.totalCapacity = totalCapacity
        self.availableCapacity = availableCapacity
    }
}

// MARK: - Cloud Drives (System Auto-Detected & Custom User Cloud Spaces)

public enum CloudDriveKind: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case iCloud
    case googleDrive
    case oneDrive
    case dropbox
    case box
    case pCloud
    case jianguoyun
    case baiduNetdisk
    case aliyunDrive
    case cloud115
    case quark
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .iCloud: return "iCloud Drive"
        case .googleDrive: return "Google Drive"
        case .oneDrive: return "OneDrive"
        case .dropbox: return "Dropbox"
        case .box: return "Box"
        case .pCloud: return "pCloud"
        case .jianguoyun: return "坚果云"
        case .baiduNetdisk: return "百度网盘"
        case .aliyunDrive: return "阿里云盘"
        case .cloud115: return "115网盘"
        case .quark: return "夸克网盘"
        case .custom: return "自定义云盘"
        }
    }

    public var defaultSymbolName: String {
        switch self {
        case .iCloud: return "icloud.fill"
        case .googleDrive: return "cloud.fill"
        case .oneDrive: return "cloud.fill"
        case .dropbox: return "shippingbox.fill"
        case .box: return "cube.box.fill"
        case .pCloud: return "cloud.fill"
        case .jianguoyun: return "cloud.fill"
        case .baiduNetdisk: return "cloud.fill"
        case .aliyunDrive: return "cloud.fill"
        case .cloud115: return "externaldrive.connected.to.line.below.fill"
        case .quark: return "cloud.fill"
        case .custom: return "cloud.fill"
        }
    }
}

public enum CloudDriveSource: String, Codable, Sendable, Hashable {
    case iCloud
    case systemDetected
    case custom
}

public struct CloudDriveItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var uri: FileURI
    public var kind: CloudDriveKind
    public var source: CloudDriveSource
    public var symbolName: String
    public var subtitle: String?

    public init(
        id: String = UUID().uuidString,
        name: String,
        uri: FileURI,
        kind: CloudDriveKind = .custom,
        source: CloudDriveSource = .custom,
        symbolName: String? = nil,
        subtitle: String? = nil
    ) {
        self.id = id
        self.name = name
        self.uri = uri
        self.kind = kind
        self.source = source
        self.symbolName = symbolName ?? kind.defaultSymbolName
        self.subtitle = subtitle
    }

    /// True when the underlying local directory or mount point currently exists.
    public var isAvailable: Bool {
        guard let url = uri.localFileURL else { return true }
        return FileManager.default.fileExists(atPath: url.path)
    }
}

public enum RemoteProtocol: String, Codable, Sendable, CaseIterable, Identifiable {
    case sftp
    case webdav
    case s3
    case smb

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sftp: return "SFTP (SSH)"
        case .webdav: return "WebDAV"
        case .s3: return "S3 / 阿里云 OSS / R2"
        case .smb: return "SMB 文件共享"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .sftp: return 22
        case .webdav: return 443
        case .s3: return 443
        case .smb: return 445
        }
    }

    public var fileScheme: FileScheme {
        switch self {
        case .sftp: return .sftp
        case .webdav: return .webdav
        case .s3: return .s3
        case .smb: return .smb
        }
    }
}

public struct RemoteBookmark: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var protocolType: RemoteProtocol
    public var host: String
    public var port: Int?
    public var username: String
    public var basePath: String
    public var useTLS: Bool
    public var bucket: String?
    public var region: String?
    public var endpointURL: String?
    public var sshKeyPath: String?
    public var shareName: String?

    public init(
        id: UUID = UUID(),
        name: String,
        protocolType: RemoteProtocol,
        host: String,
        port: Int? = nil,
        username: String = "",
        basePath: String = "/",
        useTLS: Bool = true,
        bucket: String? = nil,
        region: String? = nil,
        endpointURL: String? = nil,
        sshKeyPath: String? = nil,
        shareName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.protocolType = protocolType
        self.host = host
        self.port = port
        self.username = username
        // SMB bookmarks: `basePath` is always stored relative to the share root, while the share
        // itself lives in `shareName`. Normalize once here (R3-08): only a bookmark without an
        // explicit share infers the share from the first basePath segment and strips it once; an
        // explicit share never strips the basePath, so a legitimate share-named subfolder survives.
        if protocolType == .smb {
            let normalized = RemoteBookmark.normalizeSMB(shareName: shareName, basePath: basePath)
            self.shareName = normalized.shareName
            self.basePath = normalized.basePath
        } else {
            self.basePath = basePath.isEmpty ? "/" : basePath
            self.shareName = shareName
        }
        self.useTLS = useTLS
        self.bucket = bucket
        self.region = region
        self.endpointURL = endpointURL
        self.sshKeyPath = sshKeyPath
    }

    // MARK: - SMB Share / Base Path Normalization

    /// Splits a possibly legacy SMB bookmark into `(shareName, basePath)` (R3-08 idempotent).
    ///
    /// - Explicit share name (non-empty): `basePath` is kept verbatim (normalized for leading
    ///   slash only). Its first segment is NEVER stripped, so `/Public/media` under share `Public`
    ///   remains the legitimate `/Public/media` subfolder.
    /// - No explicit share: the first segment of `basePath` is inferred as the share and removed
    ///   exactly once: `/Public/media` → `("Public", "/media")`, `/Public` → `("Public", "/")`,
    ///   `/Public/Public/reports` → `("Public", "/Public/reports")`; `/` → `(nil, "/")`.
    /// - Repeated calls / save-load cycles are a fixed point.
    public static func normalizeSMB(shareName: String?, basePath: String) -> (shareName: String?, basePath: String) {
        func segments(_ path: String) -> [String] {
            path.split(separator: "/").map(String.init)
        }
        let baseSegments = segments(basePath)
        let explicit = shareName?.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        // R3-08 idempotence: only a legacy bookmark WITHOUT an explicit share name needs the
        // one-time first-segment inference/strip (`/Public/Public/reports` -> share `Public`,
        // base `/Public/reports`). Once `shareName` is non-empty (explicitly supplied or already
        // migrated), the base path is authoritative and its first segment is NEVER stripped —
        // otherwise a legitimate share-named subfolder would be lost on every reload/save.
        if let explicit, !explicit.isEmpty {
            let relative = baseSegments.isEmpty ? "/" : "/" + baseSegments.joined(separator: "/")
            return (explicit, relative)
        }
        var working = baseSegments
        let inferred = working.first
        if inferred != nil {
            working.removeFirst()
        }
        let relative = working.isEmpty ? "/" : "/" + working.joined(separator: "/")
        return (inferred, relative)
    }

    /// Share name used for SMB bookmarks, normalizing legacy persisted values.
    public var smbShareName: String? {
        guard protocolType == .smb else { return shareName }
        return RemoteBookmark.normalizeSMB(shareName: shareName, basePath: basePath).shareName
    }

    /// Share-relative root path for SMB bookmarks, normalizing legacy persisted values.
    public var smbRelativeBasePath: String {
        guard protocolType == .smb else { return basePath }
        return RemoteBookmark.normalizeSMB(shareName: shareName, basePath: basePath).basePath
    }

    /// Returns a copy whose persisted SMB fields are normalized once (called by
    /// `RemoteBookmarkStore` on load/save so runtime VFS paths never need to strip share prefixes).
    public func normalizedForStorage() -> RemoteBookmark {
        guard protocolType == .smb else { return self }
        var copy = self
        let normalized = RemoteBookmark.normalizeSMB(shareName: shareName, basePath: basePath)
        copy.shareName = normalized.shareName
        copy.basePath = normalized.basePath
        return copy
    }

    /// Maps a bookmark-relative SMB path to its local `/Volumes/<share>/<path>` mount URL.
    /// Handles legacy bookmarks where `basePath` still contains a duplicated share prefix.
    public func smbMountedURL(
        remotePath: String,
        volumesDirectory: URL = URL(fileURLWithPath: "/Volumes")
    ) -> URL? {
        guard protocolType == .smb, let share = smbShareName, !share.isEmpty else { return nil }
        let mount = volumesDirectory.appendingPathComponent(share)
        // `remotePath` is always share-relative (the VFS root maps to `/Volumes/<share>`); the
        // legacy duplicate share prefix is stripped from `basePath` by `smbRelativeBasePath`.
        let relative = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return relative.isEmpty ? mount : mount.appendingPathComponent(relative)
    }

    public var effectivePort: Int {
        port ?? (protocolType == .webdav ? (useTLS ? 443 : 80) : protocolType.defaultPort)
    }

    /// Root VFS URI addressed by this bookmark's stable UUID.
    public var rootURI: FileURI {
        let effectiveBasePath = protocolType == .smb ? smbRelativeBasePath : basePath
        return FileURI.remote(scheme: protocolType.fileScheme, host: id.uuidString, path: effectiveBasePath)
    }

    /// Keychain account identifier for storing password or secret access key.
    public var keychainAccount: String {
        "folio.remote.\(id.uuidString)"
    }
}

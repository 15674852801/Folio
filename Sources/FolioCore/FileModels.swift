import Foundation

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
        childCount: Int? = nil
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
    }

    public var isDirectory: Bool { kind.isDirectoryLike }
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
        } else if isDirectory {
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
            iCloudStatus: iCloudStatus, gitStatus: gitStatus, childCount: childCount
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
            iCloudStatus: iCloudStatus, gitStatus: status, childCount: childCount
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
            iCloudStatus: iCloudStatus, gitStatus: gitStatus, childCount: childCount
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
        self.basePath = basePath.isEmpty ? "/" : basePath
        self.useTLS = useTLS
        self.bucket = bucket
        self.region = region
        self.endpointURL = endpointURL
        self.sshKeyPath = sshKeyPath
        self.shareName = shareName
    }

    public var effectivePort: Int {
        port ?? (protocolType == .webdav ? (useTLS ? 443 : 80) : protocolType.defaultPort)
    }

    /// Root VFS URI addressed by this bookmark's stable UUID.
    public var rootURI: FileURI {
        FileURI.remote(scheme: protocolType.fileScheme, host: id.uuidString, path: basePath)
    }

    /// Keychain account identifier for storing password or secret access key.
    public var keychainAccount: String {
        "folio.remote.\(id.uuidString)"
    }
}

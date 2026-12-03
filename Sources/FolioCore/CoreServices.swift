import Foundation
import CryptoKit
import Security
import UniformTypeIdentifiers

// MARK: - LocalFileProvider (Real macOS File System Provider)

/// Local macOS file system provider with URLResourceKey prefetching, FSEvents watching,
/// native Finder color tags, and iCloud Drive status support.
public final class LocalFileProvider: FileSystemProvider, @unchecked Sendable {
    public let scheme: FileScheme = .file
    public let capabilities: ProviderCapabilities = .localFull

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
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw VFSError.notFound(uri)
        }
        guard let item = Self.buildFileItem(from: url) else {
            throw VFSError.ioError("Unable to read metadata for \(url.path)")
        }
        return item
    }

    public func exists(at uri: FileURI) async -> Bool {
        guard let url = uri.localFileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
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

    public func move(from source: FileURI, to destination: FileURI) async throws {
        guard let src = source.localFileURL, let dst = destination.localFileURL else {
            throw VFSError.invalidURI("\(source.rawValue) -> \(destination.rawValue)")
        }
        guard FileManager.default.fileExists(atPath: src.path) else {
            throw VFSError.notFound(source)
        }
        let dstExistedBefore = FileManager.default.fileExists(atPath: dst.path)
        do {
            try FileManager.default.moveItem(at: src, to: dst)
        } catch let originalError {
            guard !dstExistedBefore else { throw originalError }

            let sameDev = Self.isSameDevice(src, dst.deletingLastPathComponent())
            if sameDev {
                // Mounted FUSE / WebDAV / cloud volumes occasionally fail Foundation move preflight
                // checks even when POSIX rename(2) succeeds cleanly.
                if Darwin.rename(src.path, dst.path) == 0 {
                    return
                }
                let renameErr = errno
                guard renameErr == EXDEV || renameErr == ENOTSUP || renameErr == EOPNOTSUPP else {
                    throw originalError
                }
            }

            // Cross-volume or metadata-restricted mount (e.g. local disk <-> 115Mac / WebDAV / FUSE):
            // fall back to pure data-stream copy (skipping unsupported xattrs/ACLs) + source removal.
            var copiedCleanly = false
            do {
                try await Self.streamCopyLocal(from: src, to: dst)
                copiedCleanly = true
                try await deletePermanently(itemAt: source)
            } catch {
                if !copiedCleanly {
                    try? FileManager.default.removeItem(at: dst)
                }
                throw originalError
            }
        }
    }

    public func copy(from source: FileURI, to destination: FileURI) async throws {
        guard let src = source.localFileURL, let dst = destination.localFileURL else {
            throw VFSError.invalidURI("\(source.rawValue) -> \(destination.rawValue)")
        }
        guard FileManager.default.fileExists(atPath: src.path) else {
            throw VFSError.notFound(source)
        }
        let dstExistedBefore = FileManager.default.fileExists(atPath: dst.path)
        do {
            try FileManager.default.copyItem(at: src, to: dst)
        } catch let originalError {
            guard !dstExistedBefore else { throw originalError }
            // Mounted cloud / WebDAV / FUSE / exFAT volumes often reject macOS xattrs, ACLs, or
            // Finder flags copied by `FileManager.copyItem`. Retry with pure data-stream copy.
            try? FileManager.default.removeItem(at: dst)
            do {
                try await Self.streamCopyLocal(from: src, to: dst)
            } catch {
                try? FileManager.default.removeItem(at: dst)
                throw originalError
            }
        }
    }

    public func trash(itemAt uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        guard FileManager.default.fileExists(atPath: url.path) else { throw VFSError.notFound(uri) }
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    public func deletePermanently(itemAt uri: FileURI) async throws {
        guard let url = uri.localFileURL else { throw VFSError.invalidURI(uri.rawValue) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw VFSError.notFound(uri)
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch let originalError {
            if isDir.boolValue {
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

    private static func isSameDevice(_ a: URL, _ b: URL) -> Bool {
        var sa = stat()
        var sb = stat()
        guard Darwin.lstat(a.path, &sa) == 0,
              Darwin.lstat(b.resolvingSymlinksInPath().path, &sb) == 0 else {
            return false
        }
        return sa.st_dev == sb.st_dev
    }

    private static func streamCopyLocal(from src: URL, to dst: URL) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default

        var st = stat()
        if Darwin.lstat(src.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            if let target = try? fm.destinationOfSymbolicLink(atPath: src.path) {
                try fm.createSymbolicLink(atPath: dst.path, withDestinationPath: target)
                return
            }
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: src.path, isDirectory: &isDir) else {
            throw VFSError.notFound(FileURI.fileURL(src))
        }

        if isDir.boolValue {
            let parentExists = fm.fileExists(atPath: dst.deletingLastPathComponent().path)
            try fm.createDirectory(at: dst, withIntermediateDirectories: !parentExists)
            let children = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
            for child in children {
                try await streamCopyLocal(from: child, to: dst.appendingPathComponent(child.lastPathComponent))
            }
        } else {
            let reader = try LocalFileReadStream(url: src)
            let writer = try LocalFileWriteStream(url: dst)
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
                try? await writer.close()
                throw error
            }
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
        } else if isApplication {
            kind = .application
        } else if isPackage {
            kind = .package
        } else if isDirectory {
            kind = .folder
        } else if isSymlink {
            kind = .symlink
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

        let size: Int64? = kind.isDirectoryLike ? nil : values?.fileSize.map(Int64.init)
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
            iCloudStatus: iCloud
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
        self.bookmarks = Self.loadFromDisk(url: self.storageURL)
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
        try lock.withLock {
            if let idx = bookmarks.firstIndex(where: { $0.id == bookmark.id }) {
                bookmarks[idx] = bookmark
            } else {
                bookmarks.append(bookmark)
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

public actor FolderSizeCalculator {
    public static let shared = FolderSizeCalculator()

    private struct CacheEntry {
        let size: Int64
        let timestamp: Date
    }

    private var cache: [FileURI: CacheEntry] = [:]
    private var lruOrder: [FileURI] = []
    private let maxEntries: Int

    public init(maxEntries: Int = 512) {
        self.maxEntries = maxEntries
    }

    public func cachedSize(for uri: FileURI) -> Int64? {
        cache[uri]?.size
    }

    public func invalidate(uri: FileURI) {
        cache.removeValue(forKey: uri)
        lruOrder.removeAll { $0 == uri }
    }

    public func clearCache() {
        cache.removeAll()
        lruOrder.removeAll()
    }

    public func size(for uri: FileURI) async throws -> Int64 {
        if let entry = cache[uri] {
            touchLRU(uri)
            return entry.size
        }
        guard let url = uri.localFileURL else {
            throw VFSError.invalidURI(uri.rawValue)
        }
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

        storeLRU(uri: uri, size: total)
        return total
    }

    private func touchLRU(_ uri: FileURI) {
        lruOrder.removeAll { $0 == uri }
        lruOrder.append(uri)
    }

    private func storeLRU(uri: FileURI, size: Int64) {
        cache[uri] = CacheEntry(size: size, timestamp: Date())
        touchLRU(uri)
        while lruOrder.count > maxEntries {
            let oldest = lruOrder.removeFirst()
            cache.removeValue(forKey: oldest)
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


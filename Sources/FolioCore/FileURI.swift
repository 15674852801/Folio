import Foundation

/// Unified URI scheme across all Folio Virtual File System providers.
public enum FileScheme: String, Codable, Sendable, CaseIterable, Hashable {
    case file
    case archive
    case sftp
    case webdav
    case s3
    case smb

    public var isRemote: Bool {
        switch self {
        case .sftp, .webdav, .s3, .smb:
            return true
        case .file, .archive:
            return false
        }
    }

    public var displayBadge: String? {
        switch self {
        case .file: return nil
        case .archive: return "ZIP"
        case .sftp: return "SFTP"
        case .webdav: return "WebDAV"
        case .s3: return "S3"
        case .smb: return "SMB"
        }
    }
}

/// A single navigable segment in the breadcrumb bar.
public struct BreadcrumbComponent: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let uri: FileURI
    public let isArchiveBoundary: Bool

    public init(title: String, uri: FileURI, isArchiveBoundary: Bool = false) {
        self.id = uri.rawValue
        self.title = title
        self.uri = uri
        self.isArchiveBoundary = isArchiveBoundary
    }
}

/// A single full-path segment rendered in the native Finder-style Path Bar (never middle-truncated).
public struct FinderPathSegment: Identifiable, Hashable, Sendable {
    public enum Role: String, Hashable, Sendable {
        case rootVolume
        case externalVolume
        case folder
        case archiveBoundary
        case remoteHost
        case file
    }

    public let id: String
    public let title: String
    public let uri: FileURI
    public let role: Role

    public var isNavigableContainer: Bool {
        role != .file
    }

    public init(id: String? = nil, title: String, uri: FileURI, role: Role) {
        self.id = id ?? "\(role.rawValue)-\(uri.rawValue)"
        self.title = title
        self.uri = uri
        self.role = role
    }
}

/// Unified identifier for local files, archive entries, and remote VFS locations.
///
/// Formats:
/// - Local: `file:///Users/alice/Projects/filework`
/// - Archive: `archive:///Users/alice/demo.zip!/src/main.swift` (root is `archive:///Users/alice/demo.zip!/`)
/// - Remote: `sftp://<bookmark-id-or-host>/var/log/nginx.log`, `webdav://...`, `s3://...`, `smb://...`
public struct FileURI: Hashable, Codable, Sendable, CustomStringConvertible, Identifiable {
    public let rawValue: String

    public var id: String { rawValue }
    public var description: String { rawValue }

    /// Supported archive filename extensions for virtual browsing.
    public static let supportedArchiveExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz", "7z", "jar", "war", "cpio", "iso"
    ]

    public static func isArchiveFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tar.bz2") || lower.hasSuffix(".tar.xz") {
            return true
        }
        let ext = (lower as NSString).pathExtension
        return supportedArchiveExtensions.contains(ext)
    }

    public init(rawValue: String) {
        self.rawValue = FileURI.normalizeRawValue(rawValue)
    }

    public init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            self = FileURI.file(trimmed)
            return
        }
        if trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            self = FileURI.file(expanded)
            return
        }
        guard trimmed.contains("://") else { return nil }
        self.init(rawValue: trimmed)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    // MARK: - Factory Helpers

    public static func file(_ posixPath: String) -> FileURI {
        let expanded = posixPath.hasPrefix("~")
            ? (posixPath as NSString).expandingTildeInPath
            : posixPath
        let clean = normalizePOSIXPath(expanded)
        let url = URL(fileURLWithPath: clean)
        return FileURI(rawValue: url.absoluteString)
    }

    public static func fileURL(_ url: URL) -> FileURI {
        let clean = normalizePOSIXPath(url.standardizedFileURL.path)
        return FileURI(rawValue: URL(fileURLWithPath: clean).absoluteString)
    }

    public static func archive(filePath: String, innerPath: String = "") -> FileURI {
        let cleanHost = normalizePOSIXPath(filePath)
        let encodedHost = encodeArchivePathPreservingSlashes(cleanHost)
        let cleanInner = normalizeInnerPath(innerPath)
        let encodedInner = encodeArchivePathPreservingSlashes(cleanInner)
        return FileURI(rawValue: "archive://\(encodedHost)!/\(encodedInner)")
    }

    public static func remote(scheme: FileScheme, host: String, path: String = "/") -> FileURI {
        // S3 has no real directories: a folder is a virtual prefix ending in `/`, while a plain
        // object key of the same name has no trailing slash. Keep the trailing slash in the raw
        // identity so `foo` (object) and `foo/` (prefix) can never normalize to the same URI.
        let cleanPath = normalizePOSIXPath(path, preserveTrailingSlash: scheme == .s3)
        let encodedPath = encodePathPreservingSlashes(cleanPath)
        let cleanHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return FileURI(rawValue: "\(scheme.rawValue)://\(cleanHost)\(encodedPath)")
    }

    public static var homeDirectory: FileURI {
        FileURI.file(FileManager.default.homeDirectoryForCurrentUser.path)
    }

    public static var rootDirectory: FileURI {
        FileURI.file("/")
    }

    // MARK: - Parsed Properties

    public var schemeString: String {
        guard let idx = rawValue.range(of: "://")?.lowerBound else {
            return FileScheme.file.rawValue
        }
        return String(rawValue[..<idx]).lowercased()
    }

    public var scheme: FileScheme {
        FileScheme(rawValue: schemeString) ?? .file
    }

    public var isLocal: Bool { scheme == .file }
    public var isArchive: Bool { scheme == .archive }
    public var isRemote: Bool { scheme.isRemote }

    /// S3 has no real directories: a URI whose path ends in `/` denotes a virtual prefix.
    public var isS3DirectoryPrefix: Bool {
        scheme == .s3 && path != "/" && path.hasSuffix("/")
    }

    /// Generic directory-identity helper for URI-only operations (currently S3 prefixes).
    public var isDirectoryURI: Bool { isS3DirectoryPrefix }

    /// True when both URIs address the same remote connection (same scheme and normalized
    /// host/bookmark identity). Two bookmarks for the same protocol with different UUIDs or hosts
    /// are different file systems and must never be treated as a same-volume rename.
    public func isSameRemoteConnection(as other: FileURI) -> Bool {
        guard isRemote, other.isRemote, scheme == other.scheme else { return false }
        guard let lhs = host?.lowercased(), let rhs = other.host?.lowercased(), !lhs.isEmpty else {
            return false
        }
        return lhs == rhs
    }

    public var url: URL? {
        URL(string: rawValue)
    }

    /// Returns a local file `URL` if and only if this URI uses the `file://` scheme.
    public var localFileURL: URL? {
        guard scheme == .file else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// For `archive:///path/to/foo.zip!/dir/file.txt`, returns `/path/to/foo.zip`.
    public var archiveHostPath: String? {
        guard let components = archiveEncodedComponents else { return nil }
        return components.host.removingPercentEncoding ?? components.host
    }

    /// For `archive:///path/to/foo.zip!/dir/file.txt`, returns `dir/file.txt` (or `""` for archive root).
    public var archiveInnerPath: String? {
        guard let components = archiveEncodedComponents else { return nil }
        let decoded = components.inner.removingPercentEncoding ?? components.inner
        return Self.normalizeInnerPath(decoded)
    }

    /// Splits the raw `archive://` URI into its encoded host archive path and encoded inner path.
    ///
    /// New URIs encode literal `!` characters in both the host and inner paths as `%21`, so the
    /// `!/` delimiter is unambiguous. For backward compatibility with URIs written before that
    /// encoding existed (which could contain literal `!`), prefer the first `!/` whose host prefix
    /// ends in a supported archive filename, falling back to the first `!/` occurrence.
    private var archiveEncodedComponents: (host: String, inner: String)? {
        guard scheme == .archive else { return nil }
        let afterScheme = String(rawValue.dropFirst("archive://".count))
        var firstDelimiter: Range<String.Index>?
        var searchStart = afterScheme.startIndex
        while searchStart < afterScheme.endIndex,
              let delimiter = afterScheme.range(of: "!/", range: searchStart..<afterScheme.endIndex) {
            if firstDelimiter == nil {
                firstDelimiter = delimiter
            }
            let encodedHost = String(afterScheme[..<delimiter.lowerBound])
            let decodedHost = encodedHost.removingPercentEncoding ?? encodedHost
            if Self.isArchiveFilename((decodedHost as NSString).lastPathComponent) {
                return (encodedHost, String(afterScheme[delimiter.upperBound...]))
            }
            searchStart = delimiter.upperBound
        }
        if let firstDelimiter {
            return (
                String(afterScheme[..<firstDelimiter.lowerBound]),
                String(afterScheme[firstDelimiter.upperBound...])
            )
        }
        return (afterScheme, "")
    }

    /// For remote schemes (`sftp://host/path`), returns `host` (typically the bookmark UUID or hostname).
    public var host: String? {
        guard isRemote else { return nil }
        let prefix = "\(schemeString)://"
        guard rawValue.hasPrefix(prefix) else { return nil }
        let remainder = rawValue.dropFirst(prefix.count)
        if let slashIdx = remainder.firstIndex(of: "/") {
            let h = String(remainder[..<slashIdx])
            return h.removingPercentEncoding ?? h
        }
        let h = String(remainder)
        return h.isEmpty ? nil : (h.removingPercentEncoding ?? h)
    }

    /// Decoded path component:
    /// - `file://`: POSIX path (e.g. `/Users/alice/docs`)
    /// - `archive://`: `/` + innerPath (e.g. `/src/main.swift` or `/`)
    /// - remote: remote POSIX path (e.g. `/var/log`)
    public var path: String {
        switch scheme {
        case .file:
            if let u = URL(string: rawValue), u.isFileURL {
                return Self.normalizePOSIXPath(u.path)
            }
            let stripped = rawValue.hasPrefix("file://")
                ? String(rawValue.dropFirst("file://".count))
                : rawValue
            return Self.normalizePOSIXPath(stripped.removingPercentEncoding ?? stripped)
        case .archive:
            let inner = archiveInnerPath ?? ""
            return inner.isEmpty ? "/" : "/\(inner)"
        case .sftp, .webdav, .s3, .smb:
            let prefix = "\(schemeString)://"
            guard rawValue.hasPrefix(prefix) else { return "/" }
            let remainder = rawValue.dropFirst(prefix.count)
            guard let slashIdx = remainder.firstIndex(of: "/") else { return "/" }
            let encoded = String(remainder[slashIdx...])
            return Self.normalizePOSIXPath(
                encoded.removingPercentEncoding ?? encoded,
                preserveTrailingSlash: scheme == .s3
            )
        }
    }

    public var lastPathComponent: String {
        switch scheme {
        case .archive:
            if let inner = archiveInnerPath, !inner.isEmpty {
                return (inner as NSString).lastPathComponent
            }
            if let hostPath = archiveHostPath {
                return (hostPath as NSString).lastPathComponent
            }
            return "/"
        default:
            let p = path
            if p == "/" { return "/" }
            return (p as NSString).lastPathComponent
        }
    }

    public var pathExtension: String {
        let name = lastPathComponent
        guard name != "/" else { return "" }
        return (name as NSString).pathExtension
    }

    /// Returns the parent directory URI.
    /// At an archive root (`archive:///a/b.zip!/`), returns the folder containing `b.zip` (`file:///a`).
    public var deletingLastPathComponent: FileURI {
        switch scheme {
        case .file:
            let p = path
            if p == "/" { return self }
            let parent = (p as NSString).deletingLastPathComponent
            return FileURI.file(parent.isEmpty ? "/" : parent)
        case .archive:
            let hostPath = archiveHostPath ?? "/"
            let inner = archiveInnerPath ?? ""
            if inner.isEmpty {
                let parentDir = (hostPath as NSString).deletingLastPathComponent
                return FileURI.file(parentDir.isEmpty ? "/" : parentDir)
            }
            let parentInner = (inner as NSString).deletingLastPathComponent
            return FileURI.archive(filePath: hostPath, innerPath: parentInner == "." ? "" : parentInner)
        case .sftp, .webdav, .s3, .smb:
            let h = host ?? ""
            let p = path
            if p == "/" { return self }
            let parent = (p as NSString).deletingLastPathComponent
            if scheme == .s3, parent != "/", !parent.isEmpty {
                // The parent of an S3 object or prefix is always a directory prefix.
                return FileURI.remote(scheme: scheme, host: h, path: parent + "/")
            }
            return FileURI.remote(scheme: scheme, host: h, path: parent.isEmpty ? "/" : parent)
        }
    }

    public func appendingPathComponent(_ component: String, isDirectory: Bool = false) -> FileURI {
        let trimmed = component.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return self }
        switch scheme {
        case .file:
            let base = path == "/" ? "" : path
            return FileURI.file("\(base)/\(trimmed)")
        case .archive:
            let hostPath = archiveHostPath ?? "/"
            let inner = archiveInnerPath ?? ""
            let nextInner = inner.isEmpty ? trimmed : "\(inner)/\(trimmed)"
            return FileURI.archive(filePath: hostPath, innerPath: nextInner)
        case .sftp, .webdav, .s3, .smb:
            let h = host ?? ""
            if scheme == .s3 {
                let base = path == "/" ? "" : (path.hasSuffix("/") ? String(path.dropLast()) : path)
                let joined = "\(base)/\(trimmed)"
                return FileURI.remote(scheme: scheme, host: h, path: isDirectory ? joined + "/" : joined)
            }
            let base = path == "/" ? "" : path
            return FileURI.remote(scheme: scheme, host: h, path: "\(base)/\(trimmed)")
        }
    }

    /// Human-readable path for address bar, Inspector, and Copy Absolute Path.
    public var displayPath: String {
        switch scheme {
        case .file:
            return path
        case .archive:
            let hostPath = archiveHostPath ?? ""
            let inner = archiveInnerPath ?? ""
            return inner.isEmpty ? "\(hostPath)!/" : "\(hostPath)!/\(inner)"
        case .sftp, .webdav, .s3, .smb:
            let h = host ?? ""
            return "\(schemeString)://\(h)\(path)"
        }
    }

    /// POSIX single-quoted shell-escaped path safe for zsh/bash.
    public var shellEscapedPath: String {
        let raw = isLocal ? path : displayPath
        if raw.isEmpty { return "''" }
        let safeCharset = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-:@+=,"))
        if raw.unicodeScalars.allSatisfy({ safeCharset.contains($0) }) {
            return raw
        }
        let escaped = raw.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Structured breadcrumb components for navigation bar rendering.
    public var breadcrumbs: [BreadcrumbComponent] {
        switch scheme {
        case .file:
            let p = path
            var result: [BreadcrumbComponent] = [
                BreadcrumbComponent(title: "/", uri: .rootDirectory)
            ]
            if p == "/" { return result }
            let parts = p.split(separator: "/").map(String.init)
            var current = ""
            for part in parts {
                current += "/\(part)"
                result.append(BreadcrumbComponent(title: part, uri: .file(current)))
            }
            return result

        case .archive:
            let hostPath = archiveHostPath ?? "/"
            var result = FileURI.file(hostPath).breadcrumbs
            if let last = result.popLast() {
                result.append(BreadcrumbComponent(
                    title: last.title,
                    uri: FileURI.archive(filePath: hostPath, innerPath: ""),
                    isArchiveBoundary: true
                ))
            }
            let inner = archiveInnerPath ?? ""
            if !inner.isEmpty {
                let parts = inner.split(separator: "/").map(String.init)
                var accum = ""
                for part in parts {
                    accum = accum.isEmpty ? part : "\(accum)/\(part)"
                    result.append(BreadcrumbComponent(
                        title: part,
                        uri: FileURI.archive(filePath: hostPath, innerPath: accum)
                    ))
                }
            }
            return result

        case .sftp, .webdav, .s3, .smb:
            let h = host ?? "remote"
            var result: [BreadcrumbComponent] = [
                BreadcrumbComponent(
                    title: h,
                    uri: FileURI.remote(scheme: scheme, host: h, path: "/")
                )
            ]
            let p = path
            if p == "/" { return result }
            let parts = p.split(separator: "/").map(String.init)
            var current = ""
            let isDirectoryPath = scheme == .s3 && p.hasSuffix("/")
            for (index, part) in parts.enumerated() {
                current += "/\(part)"
                let isLast = index == parts.count - 1
                let isDirectoryComponent = !isLast || isDirectoryPath
                result.append(BreadcrumbComponent(
                    title: part,
                    uri: FileURI.remote(scheme: scheme, host: h, path: isDirectoryComponent ? current + "/" : current)
                ))
            }
            return result
        }
    }

    /// Builds complete Finder-style path segments with zero middle omission:
    /// - External volumes (`/Volumes/<Name>/…`) start directly at `<Name>` (unless viewing `/Volumes` itself).
    /// - System volume paths (`/Users/<user>/…`, `/Applications/…`) expand completely from the root volume (`Macintosh HD › …`).
    /// - Archive & remote paths preserve every component without omission.
    /// - When a single item is selected inside the current directory (or an expanded subtree), its segment is appended at the tail.
    public func finderPathSegments(
        selectedURI: FileURI? = nil,
        selectedIsDirectory: Bool = true,
        rootVolumeName: String? = nil,
        localizedDirectoryName: ((String) -> String?)? = nil,
        remoteHostDisplayName: ((String) -> String?)? = nil
    ) -> [FinderPathSegment] {
        let effectiveURI: FileURI
        let hasTrailingFile: Bool
        if let selectedURI, selectedURI != self {
            effectiveURI = selectedURI
            hasTrailingFile = !selectedIsDirectory
        } else {
            effectiveURI = self
            hasTrailingFile = false
        }

        let raw = effectiveURI.breadcrumbs
        guard !raw.isEmpty else { return [] }

        let resolvedRootName: String = {
            if let rootVolumeName, !rootVolumeName.isEmpty {
                return rootVolumeName
            }
            let name = FileManager.default.displayName(atPath: "/")
            return name.isEmpty ? "Macintosh HD" : name
        }()

        func displayTitle(for component: BreadcrumbComponent, isFileLeaf: Bool) -> String {
            guard !isFileLeaf, !component.isArchiveBoundary, let localPath = component.uri.localFileURL?.path else {
                return component.title
            }
            if let localizedDirectoryName,
               let localized = localizedDirectoryName(localPath),
               !localized.isEmpty {
                return localized
            }
            return component.title
        }

        switch effectiveURI.scheme {
        case .file:
            let viewingVolumesRoot = (self.isLocal && self.path == "/Volumes")
            let isExternalVolume = !viewingVolumesRoot
                && raw.count >= 3
                && raw[0].title == "/"
                && raw[1].title == "Volumes"

            let startIndex = isExternalVolume ? 2 : 0
            var segments: [FinderPathSegment] = []
            segments.reserveCapacity(raw.count - startIndex)

            for idx in startIndex..<raw.count {
                let comp = raw[idx]
                let isTail = (idx == raw.count - 1)
                let isFile = isTail && hasTrailingFile

                if idx == startIndex {
                    if isExternalVolume {
                        segments.append(FinderPathSegment(
                            title: displayTitle(for: comp, isFileLeaf: false),
                            uri: comp.uri,
                            role: .externalVolume
                        ))
                    } else if comp.title == "/" {
                        segments.append(FinderPathSegment(
                            title: resolvedRootName,
                            uri: comp.uri,
                            role: .rootVolume
                        ))
                    } else {
                        segments.append(FinderPathSegment(
                            title: displayTitle(for: comp, isFileLeaf: isFile),
                            uri: comp.uri,
                            role: isFile ? .file : .folder
                        ))
                    }
                } else {
                    segments.append(FinderPathSegment(
                        title: displayTitle(for: comp, isFileLeaf: isFile),
                        uri: comp.uri,
                        role: isFile ? .file : .folder
                    ))
                }
            }
            return segments

        case .archive:
            let isExternalHost = raw.count >= 3
                && raw[0].title == "/"
                && raw[1].title == "Volumes"
            let startIndex = isExternalHost ? 2 : 0
            var segments: [FinderPathSegment] = []
            segments.reserveCapacity(raw.count - startIndex)

            for idx in startIndex..<raw.count {
                let comp = raw[idx]
                let isTail = (idx == raw.count - 1)
                let isFile = isTail && hasTrailingFile && !comp.isArchiveBoundary

                if idx == startIndex {
                    if comp.isArchiveBoundary {
                        segments.append(FinderPathSegment(
                            title: comp.title,
                            uri: comp.uri,
                            role: .archiveBoundary
                        ))
                    } else if isExternalHost {
                        segments.append(FinderPathSegment(
                            title: displayTitle(for: comp, isFileLeaf: false),
                            uri: comp.uri,
                            role: .externalVolume
                        ))
                    } else if comp.title == "/" {
                        segments.append(FinderPathSegment(
                            title: resolvedRootName,
                            uri: comp.uri,
                            role: .rootVolume
                        ))
                    } else {
                        segments.append(FinderPathSegment(
                            title: comp.title,
                            uri: comp.uri,
                            role: comp.isArchiveBoundary ? .archiveBoundary : .folder
                        ))
                    }
                } else if comp.isArchiveBoundary {
                    segments.append(FinderPathSegment(
                        title: comp.title,
                        uri: comp.uri,
                        role: .archiveBoundary
                    ))
                } else {
                    segments.append(FinderPathSegment(
                        title: displayTitle(for: comp, isFileLeaf: isFile),
                        uri: comp.uri,
                        role: isFile ? .file : .folder
                    ))
                }
            }
            return segments

        case .sftp, .webdav, .s3, .smb:
            var segments: [FinderPathSegment] = []
            segments.reserveCapacity(raw.count)
            for (idx, comp) in raw.enumerated() {
                let isTail = (idx == raw.count - 1)
                let isFile = isTail && hasTrailingFile
                if idx == 0 {
                    let hostTitle = remoteHostDisplayName?(comp.title) ?? comp.title
                    segments.append(FinderPathSegment(
                        title: hostTitle.isEmpty ? comp.title : hostTitle,
                        uri: comp.uri,
                        role: .remoteHost
                    ))
                } else {
                    segments.append(FinderPathSegment(
                        title: comp.title,
                        uri: comp.uri,
                        role: isFile ? .file : .folder
                    ))
                }
            }
            return segments
        }
    }

    // MARK: - Normalization Helpers

    private static func normalizePOSIXPath(_ path: String, preserveTrailingSlash: Bool = false) -> String {
        if path.isEmpty { return "/" }
        var p = path
        if !p.hasPrefix("/") { p = "/\(p)" }
        let hadTrailingSlash = p.count > 1 && p.hasSuffix("/")
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        if preserveTrailingSlash, hadTrailingSlash, p != "/" {
            p += "/"
        }
        return p
    }

    private static func normalizeInnerPath(_ inner: String) -> String {
        var trimmed = inner.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed == "." { trimmed = "" }
        while trimmed.hasPrefix("./") {
            trimmed = String(trimmed.dropFirst(2))
        }
        return trimmed
    }

    private static func encodePathPreservingSlashes(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "/")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }

    /// Like `encodePathPreservingSlashes`, but also escapes `!` so the `!/` delimiter between an
    /// archive's host path and its inner entry path stays unambiguous.
    private static func encodeArchivePathPreservingSlashes(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "/")
        allowed.remove(charactersIn: "!")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }

    private static func normalizeRawValue(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("file://") && trimmed.count > "file:///".count && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}

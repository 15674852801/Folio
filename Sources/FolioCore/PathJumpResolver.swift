import Foundation

public struct CleanedPathInput: Equatable, Sendable {
    public let raw: String
    public let cleaned: String
    public let cleaningNotes: [String]

    public init(raw: String, cleaned: String, cleaningNotes: [String]) {
        self.raw = raw
        self.cleaned = cleaned
        self.cleaningNotes = cleaningNotes
    }
}

public enum PathJumpTargetKind: Equatable, Sendable {
    case directory
    case file
    case remote
    case notFound
}

public struct PathJumpResolution: Equatable, Sendable {
    public let input: CleanedPathInput
    public let kind: PathJumpTargetKind
    public let targetURI: FileURI?
    public let destinationDirectoryURI: FileURI?
    public let highlightItemURI: FileURI?
    public let requiresShowingHiddenFiles: Bool
    public let displayName: String

    public init(
        input: CleanedPathInput,
        kind: PathJumpTargetKind,
        targetURI: FileURI?,
        destinationDirectoryURI: FileURI?,
        highlightItemURI: FileURI?,
        requiresShowingHiddenFiles: Bool,
        displayName: String
    ) {
        self.input = input
        self.kind = kind
        self.targetURI = targetURI
        self.destinationDirectoryURI = destinationDirectoryURI
        self.highlightItemURI = highlightItemURI
        self.requiresShowingHiddenFiles = requiresShowingHiddenFiles
        self.displayName = displayName
    }
}

public struct PathCompletionCandidate: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let uri: FileURI
    public let isDirectory: Bool
    public let isHidden: Bool

    public init(name: String, path: String, uri: FileURI, isDirectory: Bool, isHidden: Bool) {
        self.id = uri.rawValue
        self.name = name
        self.path = path
        self.uri = uri
        self.isDirectory = isDirectory
        self.isHidden = isHidden
    }
}

public enum PathJumpResolver {
    private static let supportedSchemePrefixes: [String] = [
        "file://",
        "sftp://",
        "webdav://",
        "s3://",
        "smb://",
        "archive://"
    ]

    private static let shellEscapablePunctuation: Set<Character> = [
        " ", "(", ")", "[", "]", "'", "\"", "&", ";", "#", "$", ",", "\\",
        "!", "?", "*", "{", "}", "<", ">", "|", "`", "~", "^", "=", ":"
    ]

    // MARK: - Public API

    public static func looksLikePath(_ raw: String, allowRelative: Bool = false) -> Bool {
        guard !raw.isEmpty, !containsNewline(raw) else { return false }

        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }

        let unquoted = stripMatchingOuterQuotes(trimmed).value
        guard !unquoted.isEmpty else { return false }

        if unquoted.hasPrefix("/") {
            return true
        }

        if unquoted == "~" || unquoted.hasPrefix("~/") {
            return true
        }
        if unquoted.hasPrefix("~") && (unquoted as NSString).expandingTildeInPath.hasPrefix("/") {
            return true
        }

        let lower = unquoted.lowercased()
        for prefix in supportedSchemePrefixes {
            if lower.hasPrefix(prefix), unquoted.count > prefix.count {
                return true
            }
        }

        if allowRelative {
            if unquoted == "." || unquoted == ".." || unquoted.hasPrefix("./") || unquoted.hasPrefix("../") {
                return true
            }
        }

        return false
    }

    public static func cleanInput(_ raw: String, baseDirectoryURI: FileURI? = nil) -> CleanedPathInput {
        var notes: [String] = []
        func recordNote(_ note: String) {
            if !notes.contains(note) {
                notes.append(note)
            }
        }

        var current = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else {
            return CleanedPathInput(raw: raw, cleaned: "", cleaningNotes: [])
        }

        // 1. Strip matching outer single or double quotes.
        let quoteResult = stripMatchingOuterQuotes(current)
        if quoteResult.didStripQuotes {
            current = quoteResult.value
            recordNote("已去除引号")
            if quoteResult.didUnescapeSingleQuote {
                recordNote("已还原转义字符")
            }
        }

        guard !current.isEmpty else {
            return CleanedPathInput(raw: raw, cleaned: "", cleaningNotes: notes)
        }

        // 2. Decode file:// URLs into POSIX paths.
        if current.lowercased().hasPrefix("file://") {
            if let decoded = decodeFileURLToPOSIXPath(current) {
                current = decoded
                recordNote("已解码 file://")
            }
        }

        // Normalize scheme casing for known VFS schemes (sftp://, webdav://, s3://, smb://, archive://).
        if let schemeInfo = parseSupportedScheme(current) {
            current = schemeInfo.normalized
            current = normalizeSlashesPreservingScheme(current)
            return CleanedPathInput(raw: raw, cleaned: current, cleaningNotes: notes)
        }

        // 2b. A human-readable archive display path (`/path/archive.zip!/inner`) whose host archive
        //     really exists is already decoded: its backslashes, spaces, `?`, `!` etc. are literal
        //     filename characters, not shell escapes. Preserve it verbatim (Go-To-Path seeds the
        //     field with `FileURI.displayPath`, and hosts may legitimately contain `\` and `?`).
        if current.contains("!/"), let host = archiveDisplayPathHost(current), localItemExists(host) {
            return CleanedPathInput(raw: raw, cleaned: current, cleaningNotes: notes)
        }

        // 3. Unescape POSIX shell backslash escapes when appropriate.
        if current.contains("\\") {
            let verbatimPreview = previewLocalPath(current, baseDirectoryURI: baseDirectoryURI)
            let verbatimExists = verbatimPreview.map(localItemExists) ?? false

            if !verbatimExists {
                let punctUnescaped = unescapeShellBackslashes(current, onlyPunctuation: true)
                if punctUnescaped != current {
                    current = punctUnescaped
                    recordNote("已还原转义字符")
                } else {
                    let fullUnescaped = unescapeShellBackslashes(current, onlyPunctuation: false)
                    if fullUnescaped != current,
                       let candidatePath = previewLocalPath(fullUnescaped, baseDirectoryURI: baseDirectoryURI),
                       localItemExists(candidatePath) {
                        current = fullUnescaped
                        recordNote("已还原转义字符")
                    }
                }
            }
        }

        // 4. Expand leading ~ or ~/...
        if current.hasPrefix("~") {
            let expanded = (current as NSString).expandingTildeInPath
            if expanded != current {
                current = expanded
                recordNote("已展开 ~")
            }
        }

        // 5. Resolve relative paths (./..., ../..., ., ..) against local baseDirectoryURI.
        if isRelativePathToken(current),
           let base = baseDirectoryURI,
           base.isLocal,
           let basePath = base.localFileURL?.path {
            let combined = basePath == "/" ? "/\(current)" : "\(basePath)/\(current)"
            current = URL(fileURLWithPath: combined).standardized.path
            recordNote("已解析相对路径")
        }

        // 6. Collapse duplicate slashes & strip trailing slash (preserving "/" and the archive
        //    display root form `/path/archive.zip!/`, unless a real local `…!` / `…!/` path exists).
        if current.hasSuffix("!/"),
           !localItemExists(current),
           !localItemExists(String(current.dropLast())) {
            current = normalizeLocalSlashes(String(current.dropLast(2))) + "!/"
        } else {
            current = normalizeLocalSlashes(current)
        }

        // 7. Editor :line or :line:col suffix stripping when the verbatim local path does not exist.
        if current.hasPrefix("/"), !localItemExists(current) {
            if let stripped = stripExistingEditorLineSuffix(from: current) {
                current = normalizeLocalSlashes(stripped)
                recordNote("已剥离行号")
            }
        }

        return CleanedPathInput(raw: raw, cleaned: current, cleaningNotes: notes)
    }

    public static func resolve(_ raw: String, baseDirectoryURI: FileURI? = nil) -> PathJumpResolution {
        let cleanedInput = cleanInput(raw, baseDirectoryURI: baseDirectoryURI)
        let cleaned = cleanedInput.cleaned

        guard !cleaned.isEmpty, !containsNewline(cleaned) else {
            return PathJumpResolution(
                input: cleanedInput,
                kind: .notFound,
                targetURI: nil,
                destinationDirectoryURI: nil,
                highlightItemURI: nil,
                requiresShowingHiddenFiles: false,
                displayName: cleaned
            )
        }

        // Handle explicit VFS schemes first.
        if let schemeInfo = parseSupportedScheme(cleaned) {
            switch schemeInfo.scheme {
            case .sftp, .webdav, .s3, .smb:
                let uri = FileURI(rawValue: schemeInfo.normalized)
                guard let host = uri.host, !host.isEmpty else {
                    return PathJumpResolution(
                        input: cleanedInput,
                        kind: .notFound,
                        targetURI: nil,
                        destinationDirectoryURI: nil,
                        highlightItemURI: nil,
                        requiresShowingHiddenFiles: false,
                        displayName: cleaned
                    )
                }
                let displayName = uri.path == "/" ? host : uri.lastPathComponent
                return PathJumpResolution(
                    input: cleanedInput,
                    kind: .remote,
                    targetURI: uri,
                    destinationDirectoryURI: uri,
                    highlightItemURI: nil,
                    requiresShowingHiddenFiles: false,
                    displayName: displayName
                )

            case .archive:
                // Never enter archives on path jump — always resolve the host archive as a local file.
                let archiveURI = FileURI(rawValue: schemeInfo.normalized)
                guard let rawHostPath = archiveURI.archiveHostPath, !rawHostPath.isEmpty else {
                    return PathJumpResolution(
                        input: cleanedInput,
                        kind: .notFound,
                        targetURI: nil,
                        destinationDirectoryURI: nil,
                        highlightItemURI: nil,
                        requiresShowingHiddenFiles: false,
                        displayName: cleaned
                    )
                }
                let normalizedHostPath = normalizeLocalSlashes(rawHostPath)
                guard normalizedHostPath.hasPrefix("/") else {
                    return PathJumpResolution(
                        input: cleanedInput,
                        kind: .notFound,
                        targetURI: nil,
                        destinationDirectoryURI: nil,
                        highlightItemURI: nil,
                        requiresShowingHiddenFiles: false,
                        displayName: normalizedHostPath
                    )
                }
                return resolveLocalPath(normalizedHostPath, input: cleanedInput, forceFileIfExists: true)

            case .file:
                // Already converted to POSIX path in cleanInput, unless malformed.
                return PathJumpResolution(
                    input: cleanedInput,
                    kind: .notFound,
                    targetURI: nil,
                    destinationDirectoryURI: nil,
                    highlightItemURI: nil,
                    requiresShowingHiddenFiles: false,
                    displayName: cleaned
                )
            }
        }

        // Human-readable archive display paths (`/path/demo.zip!/inner`) resolve the host archive
        // as a local file, matching the explicit `archive://` URI semantics above.
        if let hostPath = archiveDisplayPathHost(cleaned) {
            return resolveLocalPath(normalizeLocalSlashes(hostPath), input: cleanedInput, forceFileIfExists: true)
        }

        // Reject unsupported schemes (e.g. http://, https://) and non-absolute strings.
        guard cleaned.hasPrefix("/") else {
            return PathJumpResolution(
                input: cleanedInput,
                kind: .notFound,
                targetURI: nil,
                destinationDirectoryURI: nil,
                highlightItemURI: nil,
                requiresShowingHiddenFiles: false,
                displayName: cleaned
            )
        }

        return resolveLocalPath(cleaned, input: cleanedInput, forceFileIfExists: false)
    }

    public static func resolveClipboardCandidate(
        _ clipboardText: String?,
        currentDirectoryURI: FileURI
    ) -> PathJumpResolution? {
        guard let text = clipboardText,
              !text.isEmpty,
              text.count <= 2048,
              !containsNewline(text) else {
            return nil
        }

        guard looksLikePath(text, allowRelative: false) else {
            return nil
        }

        let resolution = resolve(text, baseDirectoryURI: currentDirectoryURI)
        switch resolution.kind {
        case .notFound:
            return nil
        case .directory:
            if resolution.destinationDirectoryURI == currentDirectoryURI {
                return nil
            }
            return resolution
        case .file, .remote:
            return resolution
        }
    }

    /// - Parameter isCancelled: Injectable cancellation signal (defaults to `Task.isCancelled`).
    ///   Checked before/after directory enumeration, on every child entry, and before sorting so an
    ///   off-main suggestion request can stop early when it is superseded or cancelled.
    public static func completions(
        for raw: String,
        baseDirectoryURI: FileURI? = nil,
        includeHidden: Bool = false,
        limit: Int = 20,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) -> [PathCompletionCandidate] {
        guard !isCancelled(), limit > 0, !raw.isEmpty else { return [] }

        let cleanedInput = cleanInput(raw, baseDirectoryURI: baseDirectoryURI)
        let cleaned = cleanedInput.cleaned
        guard cleaned.hasPrefix("/"), !containsNewline(cleaned) else { return [] }

        let wantsChildren = hasTrailingSlashInRawInput(raw)
        let searchDirectory: String
        let filterQuery: String

        if wantsChildren {
            guard isNavigableLocalDirectory(cleaned) else { return [] }
            searchDirectory = cleaned
            filterQuery = ""
        } else if cleaned == "/" {
            searchDirectory = "/"
            filterQuery = ""
        } else {
            let parent = (cleaned as NSString).deletingLastPathComponent
            searchDirectory = parent.isEmpty ? "/" : normalizeLocalSlashes(parent)
            filterQuery = (cleaned as NSString).lastPathComponent
        }

        guard isNavigableLocalDirectory(searchDirectory) else { return [] }

        let effectiveIncludeHidden = includeHidden || filterQuery.hasPrefix(".")
        let searchURL = URL(fileURLWithPath: searchDirectory, isDirectory: true)
        // Resolve directory symlinks for enumeration so FileManager does not fail with ENOTDIR on macOS,
        // while keeping `searchDirectory` as the prefix for returned candidate paths.
        let enumerationURL = searchURL.resolvingSymlinksInPath()
        let resourceKeys: [URLResourceKey] = [
            .isDirectoryKey,
            .isPackageKey,
            .isApplicationKey,
            .isSymbolicLinkKey,
            .isHiddenKey
        ]
        let enumerationOptions: FileManager.DirectoryEnumerationOptions = effectiveIncludeHidden ? [] : [.skipsHiddenFiles]

        guard let childURLs = try? FileManager.default.contentsOfDirectory(
            at: enumerationURL,
            includingPropertiesForKeys: resourceKeys,
            options: enumerationOptions
        ) else {
            return []
        }
        guard !isCancelled() else { return [] }

        let lowerQuery = filterQuery.lowercased()

        struct RankedCandidate {
            let candidate: PathCompletionCandidate
            let matchRank: Int
            let exactCaseMatch: Bool
        }

        var ranked: [RankedCandidate] = []
        ranked.reserveCapacity(min(childURLs.count, limit * 2))

        for childURL in childURLs {
            if isCancelled() { return [] }
            let name = childURL.lastPathComponent
            guard !name.isEmpty else { continue }

            let values = try? childURL.resourceValues(forKeys: Set(resourceKeys))
            let isHidden = name.hasPrefix(".") || (values?.isHidden == true)
            if !effectiveIncludeHidden && isHidden {
                continue
            }

            let matchRank: Int
            let exactCaseMatch: Bool
            if lowerQuery.isEmpty {
                matchRank = 0
                exactCaseMatch = false
            } else {
                let lowerName = name.lowercased()
                if lowerName == lowerQuery {
                    matchRank = 0
                    exactCaseMatch = (name == filterQuery)
                } else if lowerName.hasPrefix(lowerQuery) {
                    matchRank = 1
                    exactCaseMatch = name.hasPrefix(filterQuery)
                } else if lowerName.contains(lowerQuery) {
                    matchRank = 2
                    exactCaseMatch = name.contains(filterQuery)
                } else {
                    continue
                }
            }

            let candidatePath = searchDirectory == "/" ? "/\(name)" : "\(searchDirectory)/\(name)"
            let isDir = isCompletionDirectory(childURL: childURL, path: candidatePath, name: name, values: values)
            let candidate = PathCompletionCandidate(
                name: name,
                path: candidatePath,
                uri: FileURI.file(candidatePath),
                isDirectory: isDir,
                isHidden: isHidden
            )
            ranked.append(RankedCandidate(candidate: candidate, matchRank: matchRank, exactCaseMatch: exactCaseMatch))
        }

        guard !isCancelled() else { return [] }
        ranked.sort { lhs, rhs in
            if lhs.matchRank != rhs.matchRank {
                return lhs.matchRank < rhs.matchRank
            }
            if lhs.candidate.isDirectory != rhs.candidate.isDirectory {
                return lhs.candidate.isDirectory
            }
            if lhs.exactCaseMatch != rhs.exactCaseMatch {
                return lhs.exactCaseMatch
            }
            return lhs.candidate.name.localizedStandardCompare(rhs.candidate.name) == .orderedAscending
        }

        guard !isCancelled() else { return [] }
        return ranked.prefix(limit).map(\.candidate)
    }

    // MARK: - Local Resolution Helpers

    /// Resolves the human-readable archive display form produced by `FileURI.displayPath`
    /// (e.g. `/tmp/demo.zip!/src/main.swift`) to its host archive path.
    ///
    /// Go-To-Path and the Command Palette present decoded paths to users; submitting one must behave
    /// like pasting an explicit `archive://` URI (jump to the host archive's folder and highlight it,
    /// never enter archives on path jump). Returns `nil` when the string is not an archive display
    /// path — including when a real local file or folder with that exact path exists (local wins).
    private static func archiveDisplayPathHost(_ path: String) -> String? {
        guard path.hasPrefix("/"), !localItemExists(path) else { return nil }
        var candidates: [String] = []
        var searchStart = path.startIndex
        while let delimiter = path.range(of: "!/", range: searchStart..<path.endIndex) {
            let hostPath = String(path[..<delimiter.lowerBound])
            if FileURI.isArchiveFilename((hostPath as NSString).lastPathComponent) {
                candidates.append(hostPath)
            }
            searchStart = delimiter.upperBound
        }
        guard !candidates.isEmpty else { return nil }
        // A decoded archive display path is ambiguous when a real directory itself ends in
        // `.zip!` (e.g. `/tmp/team.zip!/docs.zip!/x`): the first archive-looking `!/` boundary
        // (`/tmp/team.zip`) is not the host. Prefer the candidate that is an existing regular
        // (non-directory) file on disk; only fall back to the first archive-like candidate when
        // the host is missing/stale.
        for candidate in candidates {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory),
               !isDirectory.boolValue {
                return candidate
            }
        }
        return candidates.first
    }

    private static func resolveLocalPath(
        _ localPath: String,
        input: CleanedPathInput,
        forceFileIfExists: Bool
    ) -> PathJumpResolution {
        let canonicalPath: String
        if localPath.contains("/./") || localPath.contains("/../") || localPath.hasSuffix("/.") || localPath.hasSuffix("/..") {
            canonicalPath = normalizeLocalSlashes(URL(fileURLWithPath: localPath).standardized.path)
        } else {
            canonicalPath = localPath
        }

        var lstatBuf = stat()
        let hasLstat = (Darwin.lstat(canonicalPath, &lstatBuf) == 0)

        if !hasLstat {
            // Item does not exist on disk (not even as a broken symlink).
            let uri = FileURI.file(canonicalPath)
            let displayName = canonicalPath == "/" ? "/" : uri.lastPathComponent
            let ancestor = nearestExistingLocalDirectory(for: canonicalPath)
            return PathJumpResolution(
                input: input,
                kind: .notFound,
                targetURI: uri,
                destinationDirectoryURI: ancestor,
                highlightItemURI: nil,
                requiresShowingHiddenFiles: false,
                displayName: displayName
            )
        }

        // Root directory is always a navigable directory.
        if canonicalPath == "/" {
            let rootURI = FileURI.file("/")
            return PathJumpResolution(
                input: input,
                kind: .directory,
                targetURI: rootURI,
                destinationDirectoryURI: rootURI,
                highlightItemURI: nil,
                requiresShowingHiddenFiles: false,
                displayName: "/"
            )
        }

        // Canonicalize on-disk casing (case-insensitive APFS) without expanding symlinks,
        // so FileURI matches LocalFileProvider listings in all browser views.
        let diskPath = canonicalizeDiskCasePreservingSymlinks(canonicalPath)
        let uri = FileURI.file(diskPath)
        let itemURL = URL(fileURLWithPath: diskPath)
        let displayName = diskPath == "/" ? "/" : uri.lastPathComponent

        let isSymlink = (lstatBuf.st_mode & S_IFMT) == S_IFLNK
        let isArchiveName = FileURI.isArchiveFilename(uri.lastPathComponent)

        if isSymlink {
            var statBuf = stat()
            let targetExists = (Darwin.fstatat(AT_FDCWD, diskPath, &statBuf, 0) == 0)

            if !targetExists {
                // Broken symlink — reveal the symlink itself in its parent directory.
                let (destDirURI, highlightURI) = navigableParentAndHighlightURI(forItemPath: diskPath)
                return PathJumpResolution(
                    input: input,
                    kind: .file,
                    targetURI: uri,
                    destinationDirectoryURI: destDirURI,
                    highlightItemURI: highlightURI,
                    requiresShowingHiddenFiles: isItemHidden(at: itemURL, path: diskPath, lastPathComponent: uri.lastPathComponent),
                    displayName: displayName
                )
            }

            let targetIsDir = (statBuf.st_mode & S_IFMT) == S_IFDIR
            let resolvedURL = itemURL.resolvingSymlinksInPath()
            let targetIsPackage = isPackageURL(resolvedURL) || isPackageURL(itemURL)
            let targetIsArchive = isArchiveName || FileURI.isArchiveFilename(resolvedURL.lastPathComponent)

            if targetIsDir && !targetIsPackage && !targetIsArchive && !forceFileIfExists {
                // Resolve directory symlinks for destinationDirectoryURI so LocalFileProvider.listDirectory
                // does not fail with ENOTDIR when enumerating a user-created directory symlink on macOS.
                let resolvedDiskPath = canonicalizeDiskCasePreservingSymlinks(resolvedURL.path)
                let destinationURI = FileURI.file(resolvedDiskPath)
                return PathJumpResolution(
                    input: input,
                    kind: .directory,
                    targetURI: uri,
                    destinationDirectoryURI: destinationURI,
                    highlightItemURI: nil,
                    requiresShowingHiddenFiles: false,
                    displayName: displayName
                )
            } else {
                // Symlink to file, package, or archive -> reveal the symlink in its OWN parent folder.
                let (destDirURI, highlightURI) = navigableParentAndHighlightURI(forItemPath: diskPath)
                return PathJumpResolution(
                    input: input,
                    kind: .file,
                    targetURI: uri,
                    destinationDirectoryURI: destDirURI,
                    highlightItemURI: highlightURI,
                    requiresShowingHiddenFiles: isItemHidden(at: itemURL, path: diskPath, lastPathComponent: uri.lastPathComponent),
                    displayName: displayName
                )
            }
        }

        // Non-symlink local item.
        let isDir = (lstatBuf.st_mode & S_IFMT) == S_IFDIR
        let isPkg = isPackageURL(itemURL)

        if isDir && !isPkg && !isArchiveName && !forceFileIfExists {
            let navigableDirPath = resolveNavigableDirectoryPath(diskPath)
            let destURI = FileURI.file(navigableDirPath)
            return PathJumpResolution(
                input: input,
                kind: .directory,
                targetURI: destURI,
                destinationDirectoryURI: destURI,
                highlightItemURI: nil,
                requiresShowingHiddenFiles: false,
                displayName: displayName
            )
        } else {
            let (destDirURI, highlightURI) = navigableParentAndHighlightURI(forItemPath: diskPath)
            return PathJumpResolution(
                input: input,
                kind: .file,
                targetURI: highlightURI,
                destinationDirectoryURI: destDirURI,
                highlightItemURI: highlightURI,
                requiresShowingHiddenFiles: isItemHidden(at: itemURL, path: diskPath, lastPathComponent: uri.lastPathComponent),
                displayName: displayName
            )
        }
    }

    private static func nearestExistingLocalDirectory(for path: String) -> FileURI? {
        var current = path
        while true {
            let parent = (current as NSString).deletingLastPathComponent
            let candidate = parent.isEmpty ? "/" : normalizeLocalSlashes(parent)
            if isNavigableLocalDirectory(candidate) {
                return FileURI.file(resolveNavigableDirectoryPath(candidate))
            }
            if candidate == "/" || candidate == current {
                break
            }
            current = candidate
        }
        return nil
    }

    /// Normalizes on-disk case on case-insensitive APFS without expanding symlinks.
    private static func canonicalizeDiskCasePreservingSymlinks(_ path: String) -> String {
        guard path.hasPrefix("/"), path != "/" else { return path }

        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [.canonicalPathKey, .nameKey])

        if let canonical = values?.canonicalPath {
            let normalizedCanonical = normalizeLocalSlashes(canonical)
            let lowerPath = path.lowercased()
            let lowerCanonical = normalizedCanonical.lowercased()
            if lowerCanonical == lowerPath {
                return normalizedCanonical
            }
            // Preserve macOS system symlink prefixes (/var, /tmp, /etc -> /private/...) while fixing casing.
            if lowerCanonical == "/private" + lowerPath {
                return String(normalizedCanonical.dropFirst("/private".count))
            }
        }

        // Ancestor contains a symlink whose resolved target differs from input path:
        // preserve parent path and fix the leaf component's on-disk casing via `.nameKey`.
        if let diskName = values?.name, !diskName.isEmpty {
            let currentLeaf = (path as NSString).lastPathComponent
            if diskName.lowercased() == currentLeaf.lowercased() && diskName != currentLeaf {
                let parent = (path as NSString).deletingLastPathComponent
                let normalizedParent = parent.isEmpty ? "/" : normalizeLocalSlashes(parent)
                return normalizedParent == "/" ? "/\(diskName)" : "\(normalizedParent)/\(diskName)"
            }
        }

        return path
    }

    /// Returns a directory path that is safe for `FileManager.contentsOfDirectory` (resolving user-created
    /// directory symlinks to avoid ENOTDIR, while keeping system prefixes like `/tmp`, `/var`, `/etc` intact)
    /// and canonicalizes its on-disk casing.
    private static func resolveNavigableDirectoryPath(_ path: String) -> String {
        guard path.hasPrefix("/"), path != "/" else { return path }
        let resolved = normalizeLocalSlashes(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        return canonicalizeDiskCasePreservingSymlinks(resolved)
    }

    /// Resolves the navigable parent directory URI and matching child highlight URI for an item.
    /// Keeps normal parents untouched; resolves user-created directory symlinks in the parent chain
    /// so `LocalFileProvider.listDirectory` never fails with ENOTDIR and the child URI matches.
    private static func navigableParentAndHighlightURI(forItemPath itemPath: String) -> (destinationDirectoryURI: FileURI, highlightItemURI: FileURI) {
        let leaf = (itemPath as NSString).lastPathComponent
        let rawParent = (itemPath as NSString).deletingLastPathComponent
        let parent = rawParent.isEmpty ? "/" : normalizeLocalSlashes(rawParent)
        let navigableParent = resolveNavigableDirectoryPath(parent)
        let destURI = FileURI.file(navigableParent)
        let highlightPath = navigableParent == "/" ? "/\(leaf)" : "\(navigableParent)/\(leaf)"
        return (destURI, FileURI.file(highlightPath))
    }

    private static func isNavigableLocalDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var statBuf = stat()
        guard Darwin.fstatat(AT_FDCWD, path, &statBuf, 0) == 0 else { return false }
        guard (statBuf.st_mode & S_IFMT) == S_IFDIR else { return false }
        if path == "/" { return true }
        let url = URL(fileURLWithPath: path)
        if isPackageURL(url) { return false }
        if FileURI.isArchiveFilename(url.lastPathComponent) { return false }
        return true
    }

    private static func isCompletionDirectory(
        childURL: URL,
        path: String,
        name: String,
        values: URLResourceValues?
    ) -> Bool {
        if values?.isSymbolicLink == true {
            var statBuf = stat()
            guard Darwin.fstatat(AT_FDCWD, path, &statBuf, 0) == 0,
                  (statBuf.st_mode & S_IFMT) == S_IFDIR else {
                return false
            }
            let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            if isPackageURL(resolvedURL) || isPackageURL(childURL) {
                return false
            }
            if FileURI.isArchiveFilename(name) || FileURI.isArchiveFilename(resolvedURL.lastPathComponent) {
                return false
            }
            return true
        }

        let isDir = values?.isDirectory == true
        guard isDir else { return false }
        if values?.isPackage == true || values?.isApplication == true {
            return false
        }
        if FileURI.isArchiveFilename(name) {
            return false
        }
        return true
    }

    private static func isPackageURL(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isPackageKey, .isApplicationKey]) else {
            return false
        }
        return values.isPackage == true || values.isApplication == true
    }

    private static func isItemHidden(at url: URL, path: String, lastPathComponent: String) -> Bool {
        if lastPathComponent != "/" && lastPathComponent.hasPrefix(".") {
            return true
        }
        if let values = try? url.resourceValues(forKeys: [.isHiddenKey]), values.isHidden == true {
            return true
        }
        var statBuf = stat()
        if Darwin.lstat(path, &statBuf) == 0, (statBuf.st_flags & UInt32(UF_HIDDEN)) != 0 {
            return true
        }
        return false
    }

    private static func localItemExists(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var statBuf = stat()
        return Darwin.lstat(path, &statBuf) == 0
    }

    // MARK: - Cleaning & Parsing Helpers

    private static func containsNewline(_ text: String) -> Bool {
        text.contains("\n") || text.contains("\r")
    }

    private static func stripMatchingOuterQuotes(_ text: String) -> (value: String, didStripQuotes: Bool, didUnescapeSingleQuote: Bool) {
        guard text.count >= 2, let first = text.first, let last = text.last else {
            return (text, false, false)
        }

        if first == "\"" && last == "\"" {
            let interior = String(text.dropFirst().dropLast())
            // Avoid stripping quotes from two separate quoted strings like `"/a" "/b"`.
            var escaped = false
            for ch in interior {
                if escaped {
                    escaped = false
                    continue
                }
                if ch == "\\" {
                    escaped = true
                    continue
                }
                if ch == "\"" {
                    return (text, false, false)
                }
            }
            return (interior, true, false)
        }

        if first == "'" && last == "'" {
            let interior = String(text.dropFirst().dropLast())
            if !interior.contains("'") {
                return (interior, true, false)
            }
            // Support POSIX shell single-quote escaping pattern `'\''` (as emitted by FileURI.shellEscapedPath).
            let replaced = interior.replacingOccurrences(of: "'\\''", with: "\u{0000}")
            if !replaced.contains("'") {
                let unescaped = replaced.replacingOccurrences(of: "\u{0000}", with: "'")
                return (unescaped, true, true)
            }
            return (text, false, false)
        }

        return (text, false, false)
    }

    private static func decodeFileURLToPOSIXPath(_ raw: String) -> String? {
        guard raw.lowercased().hasPrefix("file://") else { return nil }
        let afterScheme = String(raw.dropFirst("file://".count))
        guard !afterScheme.isEmpty else { return nil }

        let rawPath: String
        if afterScheme.hasPrefix("/") {
            rawPath = afterScheme
        } else if afterScheme.lowercased().hasPrefix("localhost/") {
            rawPath = String(afterScheme.dropFirst("localhost".count))
        } else if let url = URL(string: raw), url.isFileURL, !url.path.isEmpty {
            return url.path
        } else {
            return nil
        }

        return rawPath.removingPercentEncoding ?? rawPath
    }

    private static func parseSupportedScheme(_ text: String) -> (scheme: FileScheme, normalized: String)? {
        guard let range = text.range(of: "://") else { return nil }
        let rawScheme = String(text[..<range.lowerBound]).lowercased()
        guard let scheme = FileScheme(rawValue: rawScheme) else { return nil }
        let remainder = String(text[range.upperBound...])
        return (scheme, "\(rawScheme)://\(remainder)")
    }

    private static func unescapeShellBackslashes(_ text: String, onlyPunctuation: Bool) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex

        while index < text.endIndex {
            let ch = text[index]
            if ch == "\\" {
                let nextIndex = text.index(after: index)
                if nextIndex < text.endIndex {
                    let nextChar = text[nextIndex]
                    if !onlyPunctuation || shellEscapablePunctuation.contains(nextChar) {
                        result.append(nextChar)
                        index = text.index(after: nextIndex)
                        continue
                    }
                }
            }
            result.append(ch)
            index = text.index(after: index)
        }

        return result
    }

    private static func isRelativePathToken(_ text: String) -> Bool {
        text == "." || text == ".." || text.hasPrefix("./") || text.hasPrefix("../")
    }

    private static func previewLocalPath(_ candidate: String, baseDirectoryURI: FileURI?) -> String? {
        var path = candidate
        if path.hasPrefix("~") {
            let expanded = (path as NSString).expandingTildeInPath
            if expanded != path {
                path = expanded
            }
        }
        if isRelativePathToken(path),
           let base = baseDirectoryURI,
           base.isLocal,
           let basePath = base.localFileURL?.path {
            let combined = basePath == "/" ? "/\(path)" : "\(basePath)/\(path)"
            path = URL(fileURLWithPath: combined).standardized.path
        }
        guard path.hasPrefix("/") else { return nil }
        return normalizeLocalSlashes(path)
    }

    private static func stripExistingEditorLineSuffix(from path: String) -> String? {
        // Attempt stripping trailing `:digits` (e.g. `file.swift:42` or `log:12:34` -> `log:12`).
        guard let firstStripped = stripSingleTrailingColonDigits(from: path) else {
            return nil
        }
        if localItemExists(firstStripped) {
            return firstStripped
        }
        // Attempt stripping a second `:digits` (e.g. `file.swift:42:10` -> `file.swift`).
        guard let secondStripped = stripSingleTrailingColonDigits(from: firstStripped) else {
            return nil
        }
        if localItemExists(secondStripped) {
            return secondStripped
        }
        return nil
    }

    private static func stripSingleTrailingColonDigits(from path: String) -> String? {
        guard let colonIdx = path.lastIndex(of: ":") else { return nil }
        // Do not strip past the final path separator.
        if let slashIdx = path.lastIndex(of: "/"), colonIdx < slashIdx {
            return nil
        }
        let suffix = path[path.index(after: colonIdx)...]
        guard !suffix.isEmpty, suffix.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        let prefix = String(path[..<colonIdx])
        guard !prefix.isEmpty, prefix != "/" else { return nil }
        return prefix
    }

    private static func normalizeLocalSlashes(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var collapsed = ""
        collapsed.reserveCapacity(path.count)
        var previousWasSlash = false
        for ch in path {
            if ch == "/" {
                if !previousWasSlash {
                    collapsed.append(ch)
                    previousWasSlash = true
                }
            } else {
                collapsed.append(ch)
                previousWasSlash = false
            }
        }
        while collapsed.count > 1 && collapsed.hasSuffix("/") {
            collapsed.removeLast()
        }
        return collapsed
    }

    private static func normalizeSlashesPreservingScheme(_ uriString: String) -> String {
        guard let schemeRange = uriString.range(of: "://") else {
            return normalizeLocalSlashes(uriString)
        }
        let schemePart = String(uriString[..<schemeRange.upperBound])
        let rest = String(uriString[schemeRange.upperBound...])

        // Collapse duplicate slashes in the post-scheme portion.
        var collapsed = ""
        collapsed.reserveCapacity(rest.count)
        var previousWasSlash = false
        for ch in rest {
            if ch == "/" {
                if !previousWasSlash {
                    collapsed.append(ch)
                    previousWasSlash = true
                }
            } else {
                collapsed.append(ch)
                previousWasSlash = false
            }
        }

        // Preserve archive root (`archive:///path/foo.zip!/`) and remote host root (`sftp://host/`).
        if collapsed.hasSuffix("!/") {
            return schemePart + collapsed
        }

        if let firstSlash = collapsed.firstIndex(of: "/") {
            let afterFirstSlash = collapsed[collapsed.index(after: firstSlash)...]
            if !afterFirstSlash.isEmpty && collapsed.hasSuffix("/") {
                while collapsed.count > 1 && collapsed.hasSuffix("/") && !collapsed.hasSuffix("!/") {
                    let withoutLast = collapsed.dropLast()
                    if withoutLast.firstIndex(of: "/") == nil {
                        break
                    }
                    collapsed.removeLast()
                }
            }
        }

        return schemePart + collapsed
    }

    private static func hasTrailingSlashInRawInput(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let unquoted = stripMatchingOuterQuotes(trimmed).value
        return unquoted.hasSuffix("/")
    }
}

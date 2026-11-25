import Foundation

// MARK: - Archive Virtual File System Provider (ZIP / TAR / GZ / TGZ / BZ2 / XZ / 7z)

public final class ArchiveFileProvider: FileSystemProvider, @unchecked Sendable {
    public let scheme: FileScheme = .archive
    public let capabilities: ProviderCapabilities = .readOnlyArchive

    private struct ArchiveEntry: Sendable {
        let normalizedPath: String   // e.g. "src/main.swift" (no leading or trailing slash)
        let rawArchiveName: String   // exact member string passed to bsdtar for extraction
        let isDirectory: Bool
        let isSymlink: Bool
        let size: Int64
        let modifiedAt: Date?
        let posixPermissions: Int?
    }

    private struct CachedIndex: Sendable {
        let fileSize: Int64
        let modifiedAt: Date?
        let entriesByParent: [String: [ArchiveEntry]]
        let entriesByPath: [String: ArchiveEntry]
    }

    private let lock = NSLock()
    private var indexCache: [String: CachedIndex] = [:]

    public init() {}

    public func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    guard let hostPath = uri.archiveHostPath else {
                        throw VFSError.invalidURI(uri.rawValue)
                    }
                    let innerDir = uri.archiveInnerPath ?? ""
                    let index = try await self.loadIndex(forArchivePath: hostPath)

                    if !innerDir.isEmpty {
                        if let dirEntry = index.entriesByPath[innerDir] {
                            guard dirEntry.isDirectory else {
                                throw VFSError.notADirectory(uri)
                            }
                        } else if index.entriesByParent[innerDir] == nil {
                            throw VFSError.notFound(uri)
                        }
                    }

                    let children = index.entriesByParent[innerDir] ?? []
                    let items = children.map { entry in
                        Self.makeFileItem(entry: entry, archivePath: hostPath)
                    }
                    let processed = options.apply(to: items)
                    var offset = 0
                    while offset < processed.count {
                        if Task.isCancelled {
                            continuation.finish()
                            return
                        }
                        let end = min(offset + options.batchSize, processed.count)
                        continuation.yield(Array(processed[offset..<end]))
                        offset = end
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func metadata(for uri: FileURI) async throws -> FileItem {
        guard let hostPath = uri.archiveHostPath else {
            throw VFSError.invalidURI(uri.rawValue)
        }
        let inner = uri.archiveInnerPath ?? ""
        let index = try await loadIndex(forArchivePath: hostPath)
        if inner.isEmpty {
            let name = (hostPath as NSString).lastPathComponent
            return FileItem(
                uri: uri,
                name: name,
                kind: .folder,
                size: index.fileSize,
                modifiedAt: index.modifiedAt,
                typeDescription: "压缩包根目录",
                isWritable: false
            )
        }
        guard let entry = index.entriesByPath[inner] else {
            throw VFSError.notFound(uri)
        }
        return Self.makeFileItem(entry: entry, archivePath: hostPath)
    }

    public func exists(at uri: FileURI) async -> Bool {
        (try? await metadata(for: uri)) != nil
    }

    public func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let localURL = try await materializeToLocalTemp(uri: uri)
        return try LocalFileReadStream(url: localURL)
    }

    public func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        throw VFSError.readOnlyProvider("压缩包虚拟浏览模式为只读，请先解压后再编辑")
    }

    public func createDirectory(at uri: FileURI) async throws {
        throw VFSError.readOnlyProvider("压缩包虚拟浏览模式不支持新建文件夹")
    }

    public func move(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.readOnlyProvider("压缩包虚拟浏览模式不支持移动")
    }

    public func trash(itemAt uri: FileURI) async throws {
        throw VFSError.readOnlyProvider("压缩包虚拟浏览模式不支持删除")
    }

    public func deletePermanently(itemAt uri: FileURI) async throws {
        throw VFSError.readOnlyProvider("压缩包虚拟浏览模式不支持删除")
    }

    /// Streams a single member from the archive on demand into a temporary cache file (fast even for huge archives).
    public func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        guard let hostPath = uri.archiveHostPath else {
            throw VFSError.invalidURI(uri.rawValue)
        }
        guard let inner = uri.archiveInnerPath, !inner.isEmpty else {
            throw VFSError.archiveError("无法将压缩包根目录作为单个文件读取")
        }

        let index = try await loadIndex(forArchivePath: hostPath)
        guard let entry = index.entriesByPath[inner] else {
            throw VFSError.notFound(uri)
        }
        guard !entry.isDirectory else {
            throw VFSError.archiveError("目标条目是目录，无法按文件流读取：\(inner)")
        }

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioArchiveCache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let stamp = Int(index.modifiedAt?.timeIntervalSince1970 ?? 0)
        let keyHash = String(abs("\(hostPath)|\(stamp)|\(entry.normalizedPath)".hashValue))
        let fileName = (entry.normalizedPath as NSString).lastPathComponent
        let destURL = cacheDir.appendingPathComponent("\(keyHash)-\(fileName)")

        if FileManager.default.fileExists(atPath: destURL.path) {
            return destURL
        }

        // Stream single entry directly via bsdtar -xOf (libarchive) to stdout, falling back to unzip -p for zip.
        let result = try await SubprocessRunner.run(
            executable: "/usr/bin/bsdtar",
            arguments: ["-xOf", hostPath, entry.rawArchiveName],
            timeout: 120
        )

        if result.terminationStatus == 0 {
            try result.stdout.write(to: destURL, options: .atomic)
            return destURL
        }

        if hostPath.lowercased().hasSuffix(".zip") {
            let unzipRes = try await SubprocessRunner.run(
                executable: "/usr/bin/unzip",
                arguments: ["-p", hostPath, entry.rawArchiveName],
                timeout: 120
            )
            if unzipRes.terminationStatus == 0 {
                try unzipRes.stdout.write(to: destURL, options: .atomic)
                return destURL
            }
            throw VFSError.archiveError(unzipRes.stderrString.isEmpty ? "无法解压条目 \(inner)" : unzipRes.stderrString)
        }

        throw VFSError.archiveError(result.stderrString.isEmpty ? "bsdtar 提取失败：\(inner)" : result.stderrString)
    }

    // MARK: - Index Loading & Parsing

    private func loadIndex(forArchivePath archivePath: String) async throws -> CachedIndex {
        let fm = FileManager.default
        guard fm.fileExists(atPath: archivePath) else {
            throw VFSError.notFound(FileURI.file(archivePath))
        }
        let attrs = try? fm.attributesOfItem(atPath: archivePath)
        let fSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = attrs?[.modificationDate] as? Date

        if let cached = lock.withLock({ indexCache[archivePath] }),
           cached.fileSize == fSize && cached.modifiedAt == mtime {
            return cached
        }

        let result = try await SubprocessRunner.run(
            executable: "/usr/bin/bsdtar",
            arguments: ["-tvf", archivePath],
            environment: ["LC_ALL": "C", "TZ": "UTC"],
            timeout: 60
        )

        guard result.terminationStatus == 0 else {
            throw VFSError.archiveError(result.stderrString.isEmpty ? "无法读取压缩包目录" : result.stderrString)
        }

        let parsed = Self.parseBsdtarVerboseOutput(
            result.stdoutString,
            archiveSize: fSize,
            archiveModified: mtime
        )

        lock.withLock {
            if indexCache.count > 32 {
                indexCache.removeAll()
            }
            indexCache[archivePath] = parsed
        }
        return parsed
    }

    private static func parseBsdtarVerboseOutput(
        _ output: String,
        archiveSize: Int64,
        archiveModified: Date?
    ) -> CachedIndex {
        var entriesByPath: [String: ArchiveEntry] = [:]

        let lines = output.split(whereSeparator: \.isNewline)
        for rawLine in lines {
            let line = String(rawLine)
            guard let entry = parseBsdtarLine(line) else { continue }
            if entry.normalizedPath.isEmpty { continue }
            // Skip macOS resource fork noise if present at top level? Keep real files, skip only empty.
            entriesByPath[entry.normalizedPath] = entry
        }

        // Synthesize missing intermediate directories (common in ZIP files created without explicit dir headers).
        let existingPaths = Array(entriesByPath.keys)
        for path in existingPaths {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "." && parent != "/" {
                if entriesByPath[parent] == nil {
                    entriesByPath[parent] = ArchiveEntry(
                        normalizedPath: parent,
                        rawArchiveName: parent + "/",
                        isDirectory: true,
                        isSymlink: false,
                        size: 0,
                        modifiedAt: archiveModified,
                        posixPermissions: 0o755
                    )
                }
                let next = (parent as NSString).deletingLastPathComponent
                if next == parent { break }
                parent = next
            }
        }

        var entriesByParent: [String: [ArchiveEntry]] = [:]
        for entry in entriesByPath.values {
            let parentRaw = (entry.normalizedPath as NSString).deletingLastPathComponent
            let parentKey = (parentRaw == "." || parentRaw == "/") ? "" : parentRaw
            entriesByParent[parentKey, default: []].append(entry)
        }

        return CachedIndex(
            fileSize: archiveSize,
            modifiedAt: archiveModified,
            entriesByParent: entriesByParent,
            entriesByPath: entriesByPath
        )
    }

    /// Parses a line of `bsdtar -tvf` output, e.g.:
    /// `-rw-r--r--  0 user staff   1234 Nov 25 10:15 path/with spaces/file.txt`
    /// `drwxr-xr-x  0 user staff      0 Nov 25  2025 folder/`
    private static func parseBsdtarLine(_ line: String) -> ArchiveEntry? {
        guard line.count > 10 else { return nil }
        let firstChar = line.first!
        guard ["-", "d", "l", "b", "c", "p"].contains(firstChar) else { return nil }

        // Tokenize first 8 whitespace-separated columns; remainder is the filename (preserving spaces!).
        var idx = line.startIndex
        var tokens: [String] = []
        var tokenStart: String.Index?

        while idx < line.endIndex && tokens.count < 8 {
            let ch = line[idx]
            if ch.isWhitespace {
                if let start = tokenStart {
                    tokens.append(String(line[start..<idx]))
                    tokenStart = nil
                }
            } else if tokenStart == nil {
                tokenStart = idx
            }
            idx = line.index(after: idx)
        }

        // Handle case where 8th token ended right before filename or at end.
        while idx < line.endIndex && line[idx].isWhitespace {
            idx = line.index(after: idx)
        }
        guard tokens.count == 8, idx < line.endIndex else { return nil }

        var rawName = String(line[idx...])
        let isSymlink = firstChar == "l"
        if isSymlink, let arrow = rawName.range(of: " -> ") {
            rawName = String(rawName[..<arrow.lowerBound])
        }
        // Strip trailing hardlink annotation if present.
        if let linkRange = rawName.range(of: " link to ") {
            rawName = String(rawName[..<linkRange.lowerBound])
        }

        let isDir = firstChar == "d" || rawName.hasSuffix("/")
        let size = Int64(tokens[4]) ?? 0
        let mode = parsePOSIXMode(tokens[0])
        let date = parseBsdtarDate(month: tokens[5], day: tokens[6], timeOrYear: tokens[7])

        var normalized = rawName
        while normalized.hasPrefix("./") {
            normalized = String(normalized.dropFirst(2))
        }
        normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normalized == "." || normalized.isEmpty { return nil }

        return ArchiveEntry(
            normalizedPath: normalized,
            rawArchiveName: rawName,
            isDirectory: isDir,
            isSymlink: isSymlink,
            size: size,
            modifiedAt: date,
            posixPermissions: mode
        )
    }

    private static func parsePOSIXMode(_ modeStr: String) -> Int? {
        guard modeStr.count >= 10 else { return nil }
        let chars = Array(modeStr)
        var mode = 0
        let map: [(Int, Character, Int)] = [
            (1, "r", 0o400), (2, "w", 0o200), (3, "x", 0o100),
            (4, "r", 0o040), (5, "w", 0o020), (6, "x", 0o010),
            (7, "r", 0o004), (8, "w", 0o002), (9, "x", 0o001)
        ]
        for (i, expected, bit) in map {
            if chars[i] == expected || (expected == "x" && (chars[i] == "s" || chars[i] == "t")) {
                mode |= bit
            }
        }
        return mode
    }

    private static func parseBsdtarDate(month: String, day: String, timeOrYear: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if timeOrYear.contains(":") {
            let year = Calendar(identifier: .gregorian).component(.year, from: Date())
            formatter.dateFormat = "MMM d HH:mm yyyy"
            return formatter.date(from: "\(month) \(day) \(timeOrYear) \(year)")
        } else {
            formatter.dateFormat = "MMM d yyyy"
            return formatter.date(from: "\(month) \(day) \(timeOrYear)")
        }
    }

    private static func makeFileItem(entry: ArchiveEntry, archivePath: String) -> FileItem {
        let name = (entry.normalizedPath as NSString).lastPathComponent
        let kind: FileKind
        if entry.isDirectory {
            kind = .folder
        } else if entry.isSymlink {
            kind = .symlink
        } else if FileURI.isArchiveFilename(name) {
            kind = .archive
        } else {
            kind = .regularFile
        }
        let typeDesc: String = {
            if kind == .folder { return "文件夹" }
            let ext = (name as NSString).pathExtension.uppercased()
            return ext.isEmpty ? "压缩包内文件" : "\(ext) 文件"
        }()

        return FileItem(
            uri: FileURI.archive(filePath: archivePath, innerPath: entry.normalizedPath),
            name: name,
            kind: kind,
            size: entry.isDirectory ? nil : entry.size,
            modifiedAt: entry.modifiedAt,
            typeDescription: typeDesc,
            isHidden: name.hasPrefix("."),
            isWritable: false,
            isExecutable: ((entry.posixPermissions ?? 0) & 0o111) != 0,
            isSymlink: entry.isSymlink,
            posixPermissions: entry.posixPermissions
        )
    }
}

// MARK: - Archive Compression & Extraction Helpers

public enum ArchiveUtility {
    /// Compresses one or more local items into a `.zip` file at `destinationZIP`.
    public static func compress(uris: [FileURI], to destinationZIP: FileURI) async throws {
        guard let destURL = destinationZIP.localFileURL else {
            throw VFSError.invalidURI(destinationZIP.rawValue)
        }
        let localURLs = uris.compactMap(\.localFileURL)
        guard !localURLs.isEmpty else {
            throw VFSError.archiveError("没有可压缩的本地文件")
        }

        let parentDir = localURLs[0].deletingLastPathComponent()
        let allShareParent = localURLs.allSatisfy { $0.deletingLastPathComponent().path == parentDir.path }

        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }

        if allShareParent {
            let names = localURLs.map(\.lastPathComponent)
            let res = try await SubprocessRunner.run(
                executable: "/usr/bin/zip",
                arguments: ["-r", "-y", destURL.path] + names,
                currentDirectory: parentDir,
                timeout: 300
            )
            guard res.terminationStatus == 0 else {
                throw VFSError.archiveError(res.stderrString.isEmpty ? "ZIP 压缩失败" : res.stderrString)
            }
        } else {
            // Multiple parents: use bsdtar with -C pairs to preserve clean basenames.
            var args = ["-a", "-cf", destURL.path]
            for url in localURLs {
                args.append("-C")
                args.append(url.deletingLastPathComponent().path)
                args.append(url.lastPathComponent)
            }
            let res = try await SubprocessRunner.run(
                executable: "/usr/bin/bsdtar",
                arguments: args,
                timeout: 300
            )
            guard res.terminationStatus == 0 else {
                throw VFSError.archiveError(res.stderrString.isEmpty ? "归档压缩失败" : res.stderrString)
            }
        }
    }

    /// Extracts an archive (`file://.../foo.zip` or `archive://.../foo.zip!/`) into `destinationFolder`.
    public static func extract(archiveURI: FileURI, to destinationFolder: FileURI) async throws {
        let archivePath: String
        if let local = archiveURI.localFileURL {
            archivePath = local.path
        } else if let host = archiveURI.archiveHostPath {
            archivePath = host
        } else {
            throw VFSError.invalidURI(archiveURI.rawValue)
        }

        guard let destURL = destinationFolder.localFileURL else {
            throw VFSError.invalidURI(destinationFolder.rawValue)
        }
        try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)

        let res = try await SubprocessRunner.run(
            executable: "/usr/bin/bsdtar",
            arguments: ["-xf", archivePath, "-C", destURL.path],
            timeout: 300
        )
        guard res.terminationStatus == 0 else {
            throw VFSError.archiveError(res.stderrString.isEmpty ? "解压失败" : res.stderrString)
        }
    }
}

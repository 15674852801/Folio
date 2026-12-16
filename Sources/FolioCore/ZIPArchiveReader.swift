import Foundation
import Compression

// MARK: - Errors

/// Errors thrown while reading or extracting ZIP archives.
public enum ZIPArchiveError: Error, LocalizedError, Sendable {
    /// The file does not start with a ZIP signature (or is too small to be a ZIP archive).
    case notZIPArchive
    /// The archive structure is broken or truncated (EOCD, central directory, local header, sizes).
    case malformedArchive(String)
    /// The archive uses a feature this reader does not implement (encryption, exotic compression, multi-disk).
    case unsupportedFeature(String)
    /// The supplied entry does not belong to this archive.
    case entryNotFound(String)
    /// Extraction failed (CRC mismatch, size mismatch, truncated DEFLATE stream, filesystem error).
    case extractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notZIPArchive:
            return "不是有效的 ZIP 归档"
        case .malformedArchive(let reason):
            return "ZIP 归档已损坏：\(reason)"
        case .unsupportedFeature(let feature):
            return "不支持的 ZIP 特性：\(feature)"
        case .entryNotFound(let name):
            return "归档中找不到条目：\(name)"
        case .extractionFailed(let reason):
            return "解压失败：\(reason)"
        }
    }
}

// MARK: - Entry

/// Metadata for one member of a ZIP archive, parsed from the authoritative central directory.
public struct ZIPArchiveEntry: Sendable, Hashable {
    /// 0-based position of this entry in the archive's central directory.
    ///
    /// Part of the entry's identity: two entries that decode to the same name (and even carry
    /// identical data) remain distinct values and can be addressed individually.
    public let entryIndex: Int
    /// Decoded member name exactly as recorded in the central directory (after legacy/UTF-8 decoding).
    public let name: String
    /// Exact raw bytes of the member name as stored in the central directory, before any legacy
    /// encoding or Info-ZIP Unicode Path decoding. Used to detect genuinely ambiguous duplicate raw
    /// names when an exotic member must be extracted by an external tool.
    public let rawNameData: Data
    /// Display/navigation path: leading `./` and `/` stripped, trailing `/` trimmed.
    public let normalizedPath: String
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let compressedSize: Int64
    public let uncompressedSize: Int64
    public let crc32: UInt32
    public let compressionMethod: UInt16
    public let localHeaderOffset: Int64
    public let modifiedAt: Date?
    /// Permission bits only (Unix mode & 0o7777), when the archive records a Unix mode.
    public let posixPermissions: Int?
    public let isEncrypted: Bool
    /// True for macOS `__MACOSX/` AppleDouble resource-fork entries (hidden by extraction/listing).
    public let isAppleDouble: Bool
}

// MARK: - Pausability Observation Probe

/// Task-local observation probe for archive pausability decisions and reader construction.
///
/// Tests wrap the operation under test in
/// `ArchivePausabilityProbe.$onReaderConstructed.withValue({ counter.increment() }) { ... }` to
/// count how many times `ZIPArchiveReader` is constructed (or attempted). Task-local storage keeps
/// parallel tests isolated — there is no process-global mutable state — and production runs with
/// `nil` (zero behavior change).
public enum ArchivePausabilityProbe {
    /// Invoked at the start of every `ZIPArchiveReader.init` attempt (including attempts that
    /// fail because the file is not a ZIP archive).
    @TaskLocal public static var onReaderConstructed: (@Sendable () -> Void)?
}

// MARK: - Reader

/// A self-contained, native ZIP archive reader for macOS.
///
/// - Parses the central directory (including ZIP64 and archive comments), so entries are correct even
///   when local headers use data descriptors (general-purpose bit 3).
/// - Decodes legacy CJK filenames (GBK/GB18030, Big5, Shift-JIS/CP932, EUC-KR/CP949, CP437) using
///   archive-level consensus, and honors Info-ZIP Unicode Path (0x7075) extras.
/// - Extracts stored (0) and deflated (8) entries with streaming DEFLATE via the Compression
///   framework, validates sizes and CRC32, writes atomically, preserves permissions and mtime,
///   and protects against zip-slip / symlink traversal.
///
/// The type is a value type holding only immutable parsed metadata; every operation opens its own
/// file handle, so a reader can be shared across tasks.
public struct ZIPArchiveReader: Sendable {
    public let url: URL
    public let entries: [ZIPArchiveEntry]
    private let entrySet: Set<ZIPArchiveEntry>

    // MARK: Detection

    /// Cheap signature-based check: reads only the first four bytes.
    ///
    /// Returns true for local file headers (`PK\003\004`), end-of-central-directory
    /// (`PK\005\006`), ZIP64 EOCD (`PK\006\006`) and spanned/data-descriptor (`PK\007\010`).
    /// A truncated ZIP still returns true here; `init(url:)` reports the structural damage.
    public static func isZIPArchive(atPath path: String) -> Bool {
        isZIPArchive(at: URL(fileURLWithPath: path))
    }

    public static func isZIPArchive(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let readResult: Data? = try? handle.read(upToCount: 4)
        guard let head = readResult, head.count == 4 else { return false }
        return isZIPMagic(head)
    }

    // MARK: Init

    /// Opens and indexes the archive. Reads only the end-of-central-directory record and the
    /// central directory; entry data is read lazily by `readEntry` / `extractEntry` / `extractAll`.
    public init(url: URL, encodingOverride: ArchiveFilenameEncodingOverride = .auto) throws {
        ArchivePausabilityProbe.onReaderConstructed?()
        self.url = url
        let parsed = try Self.parseCentralDirectory(at: url, encodingOverride: encodingOverride)
        self.entries = parsed
        self.entrySet = Set(parsed)
    }

    // MARK: Entry access

    /// Returns the uncompressed bytes of `entry`, validating its uncompressed size and CRC32.
    ///
    /// For symlink entries the returned bytes are the link target path. Directory entries yield
    /// empty data. Throws `entryNotFound` when `entry` was not produced by this reader.
    public func readEntry(_ entry: ZIPArchiveEntry, control: ArchiveOperationControl? = nil) throws -> Data {
        do {
            try Self.checkpoint(control)
            let target = try resolve(entry)
            try Self.preflight(target)
            return try withArchiveHandle { handle, fileSize in
                var data = Data()
                data.reserveCapacity(Int(min(UInt64(target.uncompressedSize), 8 * 1024 * 1024)))
                try Self.processEntry(target, handle: handle, fileSize: fileSize, control: control) { buffer in
                    if let base = buffer.baseAddress, buffer.count > 0 {
                        data.append(base, count: buffer.count)
                    }
                }
                return data
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapError(error)
        }
    }

    /// Extracts a single entry atomically to `destinationURL`.
    ///
    /// - The parent directory of `destinationURL` must already exist.
    /// - Regular files are streamed to a temporary file in the destination's directory, checked
    ///   (size + CRC32), given mtime/permissions, and atomically renamed over `destinationURL`.
    /// - Directory entries create a directory; symlink entries create a symlink whose target is the
    ///   entry's uncompressed content.
    public func extractEntry(
        _ entry: ZIPArchiveEntry,
        to destinationURL: URL,
        control: ArchiveOperationControl? = nil
    ) throws {
        do {
            try Self.checkpoint(control)
            let target = try resolve(entry)
            try Self.preflight(target)
            let fileManager = FileManager.default
            let parent = destinationURL.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: parent.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ZIPArchiveError.extractionFailed("目标父目录不存在：\(parent.path)")
            }
            try withArchiveHandle { handle, fileSize in
                try Self.extractSingle(target, handle: handle, fileSize: fileSize, to: destinationURL, control: control)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapError(error)
        }
    }

    /// Streams the raw compressed payload of `entry` in bounded chunks, in central-directory
    /// order, to `sink` without ever loading the whole payload into memory.
    ///
    /// Used for method 12 (bzip2) members: the caller feeds chunks to the bzip2 child's stdin while
    /// reading its stdout incrementally into a temp file. Cancellation and cooperative pause are
    /// observed between chunks; the caller's sink errors propagate (and terminate the child).
    func streamCompressedPayload(
        for entry: ZIPArchiveEntry,
        control: ArchiveOperationControl? = nil,
        chunkSize: Int = 64 * 1024,
        shouldCancel: (@Sendable () -> Bool)? = nil,
        to sink: (Data) throws -> Void
    ) throws {
        do {
            try Self.streamingCheckpoint(control, shouldCancel: shouldCancel)
            let target = try resolve(entry)
            guard !target.isDirectory else { return }
            guard !target.isEncrypted else {
                throw ZIPArchiveError.unsupportedFeature("加密条目（\(target.name)）")
            }
            let boundedChunk = max(1, min(chunkSize, 1024 * 1024))
            try withArchiveHandle { handle, fileSize in
                let (dataOffset, compressedSize) = try Self.dataRange(
                    for: target,
                    handle: handle,
                    fileSize: fileSize
                )
                guard compressedSize <= UInt64(Int.max) else {
                    throw ZIPArchiveError.extractionFailed("条目压缩数据过大：\(target.name)")
                }
                var remaining = Int(compressedSize)
                do {
                    try handle.seek(toOffset: dataOffset)
                } catch {
                    throw ZIPArchiveError.malformedArchive("无法定位压缩数据：\(target.name)：\(error.localizedDescription)")
                }
                while remaining > 0 {
                    // Drain Foundation's autoreleased read/write chunks every iteration so the
                    // compressed payload never accumulates in the caller's autorelease pool.
                    let consumed: Int = try autoreleasepool {
                        try Self.streamingCheckpoint(control, shouldCancel: shouldCancel)
                        let want = min(remaining, boundedChunk)
                        let chunk: Data
                        do {
                            guard let read = try handle.read(upToCount: want), !read.isEmpty else {
                                throw ZIPArchiveError.malformedArchive("条目数据被截断")
                            }
                            chunk = read
                        } catch let error as ZIPArchiveError {
                            throw error
                        } catch {
                            throw ZIPArchiveError.malformedArchive("读取压缩数据失败：\(error.localizedDescription)")
                        }
                        try sink(chunk)
                        return chunk.count
                    }
                    remaining -= consumed
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ZIPArchiveError {
            throw error
        } catch {
            // Let a broken-pipe error from the sink (the bzip2 child exited early, e.g. because
            // the payload is corrupt) reach the streaming runner unwrapped, so it can prefer the
            // child's exit status/stderr diagnostic over a generic local write failure.
            if isBrokenPipeError(error) {
                throw error
            }
            throw ZIPArchiveError.extractionFailed("流式读取压缩数据失败：\(error.localizedDescription)")
        }
    }

    /// Validates externally-extracted uncompressed bytes against the central-directory declared
    /// uncompressed size and CRC32. Used by the provider's exotic-method fallback so external tool
    /// output can never bypass ZIP integrity checks or populate a poisoned cache entry.
    static func validateExtractedData(_ data: Data, for entry: ZIPArchiveEntry) throws {
        guard Int64(data.count) == entry.uncompressedSize else {
            throw ZIPArchiveError.extractionFailed(
                "解压后大小与声明不符（\(data.count) ≠ \(entry.uncompressedSize)）：\(entry.name)"
            )
        }
        let actualCRC = zipCRC32(data)
        guard actualCRC == entry.crc32 else {
            throw ZIPArchiveError.extractionFailed(
                String(format: "CRC 校验失败：%@（期望 %08X，实际 %08X）", entry.name, entry.crc32, actualCRC)
            )
        }
    }

    /// Extracts the whole archive into `destinationDirectory`.
    ///
    /// Semantics:
    /// - Preflights every non-AppleDouble, path-safe entry first: if any is encrypted or uses a
    ///   compression method other than store/deflate, `unsupportedFeature` is thrown **before**
    ///   anything is written.
    /// - Skips `__MACOSX/` AppleDouble entries, zip-slip names (`..` components, absolute paths,
    ///   Windows drive prefixes), and symlinks whose target escapes the destination.
    /// - Refuses to overwrite an existing file or a non-empty directory. An existing *empty*
    ///   destination directory is replaced only after the whole archive has been extracted
    ///   successfully into a sibling staging directory.
    /// - All members are extracted into a hidden sibling staging directory
    ///   (`.<uuid>.folio-extract`) and committed atomically with `renamex_np(RENAME_EXCL)`. On
    ///   any failure or cancellation the staging directory is removed and the destination is
    ///   left untouched/absent.
    /// - Duplicate member names are all preserved: the first occurrence keeps its name and later
    ///   collisions receive stable ` (N)` suffixes via `ArchiveNaming.disambiguatePaths`, never
    ///   stealing a raw name reserved by another entry. `entries` itself stays raw.
    /// - Preserves modification times and permission bits, and applies directory metadata after
    ///   children.
    /// - Honors cooperative pause/cancel (`control`) and Task cancellation; `CancellationError`
    ///   propagates unchanged. `onProgress` is called at the start (0/total) and after each
    ///   planned member completes with cumulative uncompressed bytes.
    /// - `caseSensitive` selects the destination-filesystem naming mode used for disambiguation
    ///   (`nil` probes the destination volume). On case-insensitive volumes, members whose names
    ///   collide only by case (`A.txt`/`a.txt`, file `Foo` vs folder `foo/`) are unambiguously
    ///   renamed so no member can overwrite or delete another.
    /// - `preextractedExoticMembers` supplies externally decompressed payload files keyed by
    ///   `entryIndex` for entries whose compression method the native reader does not implement.
    ///   Their bytes are still validated against the central-directory size and CRC32. Without a
    ///   payload for such an entry, extraction throws `unsupportedFeature` (never a whole-archive
    ///   external fallback).
    public func extractAll(
        to destinationDirectory: URL,
        control: ArchiveOperationControl? = nil,
        onProgress: (@Sendable (ArchiveOperationProgress) -> Void)? = nil,
        caseSensitive: Bool? = nil,
        preextractedExoticMembers: [Int: URL]? = nil
    ) throws {
        let resolvedCaseSensitive = caseSensitive
            ?? ArchiveNaming.volumeSupportsCaseSensitiveNames(for: destinationDirectory)
        var stagingURL: URL?
        var removedEmptyDestination = false
        defer {
            if let stagingURL {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }
        do {
            try Self.checkpoint(control)
            let fileManager = FileManager.default

            // 1. Preflight + plan: validate supported features and compute safe relative paths
            //    before touching the destination at all.
            var rawPlan: [(entry: ZIPArchiveEntry, components: [String])] = []
            rawPlan.reserveCapacity(entries.count)
            for entry in entries {
                try Self.checkpoint(control)
                if entry.isAppleDouble { continue }
                guard let components = Self.safeRelativeComponents(for: entry) else { continue }
                try Self.preflight(
                    entry,
                    hasPreextractedPayload: preextractedExoticMembers?[entry.entryIndex] != nil
                )
                rawPlan.append((entry, components))
            }

            // 1b. Duplicate preservation: every planned member gets a unique on-disk path. The
            //     first occurrence keeps its raw relative path; later colliding members receive
            //     ` (N)` suffixes without stealing a raw path reserved by a real entry. A file
            //     member that is also a prefix of another member (e.g. `x` + `x/y.txt`) is
            //     renamed too, so the child's implicit directory never replaces the file's
            //     content. The public `entries` array is untouched (raw duplicates remain).
            let rawRelativePaths = rawPlan.map { $0.components.joined(separator: "/") }
            let uniqueRelativePaths = try ArchiveNaming.disambiguatePathsCancellable(
                rawRelativePaths,
                directoryFlags: rawPlan.map { $0.entry.isDirectory },
                symlinkFlags: rawPlan.map { $0.entry.isSymlink },
                caseSensitive: resolvedCaseSensitive,
                control: control
            )
            var plan: [(entry: ZIPArchiveEntry, components: [String])] = []
            plan.reserveCapacity(rawPlan.count)
            for (index, item) in rawPlan.enumerated() {
                let uniqueComponents = uniqueRelativePaths[index]
                    .split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
                plan.append((item.entry, uniqueComponents))
            }
            let totalEntries = plan.count
            let totalBytes = plan.reduce(Int64(0)) { $0 + max($1.entry.uncompressedSize, 0) }

            // 2. Destination validation (read-only): never overwrite an existing file or a
            //    non-empty directory; record whether an existing *empty* directory may be replaced.
            let destinationPath = Self.trimmedTrailingSlash(destinationDirectory.path)
            var replaceExistingEmptyDirectory = false
            if ArchiveNaming.fileSystemEntryExists(destinationPath) {
                guard Self.pathKind(destinationPath) == .typeDirectory else {
                    throw ZIPArchiveError.extractionFailed("目标路径不是目录：\(destinationDirectory.path)")
                }
                let existingItems: [String]
                do {
                    existingItems = try fileManager.contentsOfDirectory(atPath: destinationPath)
                } catch {
                    throw ZIPArchiveError.extractionFailed(
                        "无法检查目标目录 \(destinationDirectory.path)：\(error.localizedDescription)"
                    )
                }
                guard existingItems.isEmpty else {
                    throw ZIPArchiveError.extractionFailed("目标目录已存在且非空：\(destinationDirectory.path)")
                }
                replaceExistingEmptyDirectory = true
            }

            // 3. Progress baseline. A pause/cancel requested from this callback is observed by
            //    the checkpoint right after it, before any staging directory is created.
            onProgress?(ArchiveOperationProgress(
                completedEntries: 0,
                totalEntries: totalEntries,
                completedBytes: 0,
                totalBytes: totalBytes,
                currentEntryName: nil
            ))
            try Self.checkpoint(control)

            // 4. Create the sibling staging directory. The destination parent is created when
            //    needed; staging lives next to the destination so the final commit is a same-
            //    volume atomic rename.
            let parent = destinationDirectory.deletingLastPathComponent()
            do {
                try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            } catch {
                throw ZIPArchiveError.extractionFailed(
                    "无法创建目标父目录 \(parent.path)：\(error.localizedDescription)"
                )
            }
            let staging = parent.appendingPathComponent(".\(UUID().uuidString).folio-extract", isDirectory: true)
            do {
                try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
            } catch {
                throw ZIPArchiveError.extractionFailed(
                    "无法创建暂存目录 \(staging.path)：\(error.localizedDescription)"
                )
            }
            stagingURL = staging

            // 5. Extract into the staging directory in archive order.
            var completedEntries = 0
            var completedBytes: Int64 = 0
            func reportCompleted(_ entry: ZIPArchiveEntry) throws {
                completedEntries += 1
                completedBytes += max(entry.uncompressedSize, 0)
                onProgress?(ArchiveOperationProgress(
                    completedEntries: completedEntries,
                    totalEntries: totalEntries,
                    completedBytes: completedBytes,
                    totalBytes: totalBytes,
                    currentEntryName: entry.name
                ))
                // A pause/cancel requested from inside the progress callback must take effect
                // before the next member starts (or before the commit).
                try Self.checkpoint(control)
            }

            var directoryMetadata: [(url: URL, entry: ZIPArchiveEntry)] = []
            try withArchiveHandle { handle, fileSize in
                for item in plan {
                    try Self.checkpoint(control)
                    let entry = item.entry
                    let destinationURL = item.components.reduce(staging) {
                        $0.appendingPathComponent($1, isDirectory: false)
                    }
                    if entry.isDirectory {
                        if let dirURL = try Self.prepareDirectories(
                            for: item.components,
                            under: staging,
                            treatLastAsDirectory: true,
                            entryName: entry.name
                        ) {
                            directoryMetadata.append((dirURL, entry))
                        }
                    } else if try Self.prepareDirectories(
                        for: item.components,
                        under: staging,
                        treatLastAsDirectory: false,
                        entryName: entry.name
                    ) != nil {
                        if entry.isSymlink {
                            let data: Data
                            if let preextractedURL = preextractedExoticMembers?[entry.entryIndex] {
                                data = try Self.readPreextractedData(
                                    for: entry,
                                    from: preextractedURL,
                                    control: control
                                )
                            } else {
                                data = try Self.readEntryData(
                                    entry,
                                    handle: handle,
                                    fileSize: fileSize,
                                    control: control
                                )
                            }
                            let linkTarget = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
                            if Self.isSafeSymlinkTarget(linkTarget, entryComponents: item.components) {
                                try Self.writeSymlink(
                                    linkTarget,
                                    to: destinationURL,
                                    parent: destinationURL.deletingLastPathComponent(),
                                    exclusive: true
                                )
                            }
                        } else if let preextractedURL = preextractedExoticMembers?[entry.entryIndex] {
                            try Self.writePreextractedFileAtomically(
                                entry: entry,
                                sourceURL: preextractedURL,
                                destinationURL: destinationURL,
                                control: control
                            )
                        } else {
                            try Self.writeFileAtomically(
                                entry: entry,
                                handle: handle,
                                fileSize: fileSize,
                                destinationURL: destinationURL,
                                control: control,
                                exclusive: true
                            )
                        }
                    }
                    try reportCompleted(entry)
                }
            }

            // 6. Directory metadata in reverse so parent mtimes are not clobbered by child creation.
            for item in directoryMetadata.reversed() {
                Self.applyMetadata(to: item.url, entry: item.entry)
            }

            // 7. Commit: only now may an existing empty destination directory be removed, then
            //    the fully written staging directory is moved into place exclusively.
            try Self.checkpoint(control)
            if replaceExistingEmptyDirectory {
                if rmdir(destinationPath) != 0 {
                    let code = errno
                    throw ZIPArchiveError.extractionFailed(
                        "无法替换已存在的空目标目录 \(destinationDirectory.path)：\(String(cString: strerror(code)))"
                    )
                }
                removedEmptyDestination = true
            }
            let commitDestination = URL(fileURLWithPath: destinationPath)
            do {
                try ArchiveNaming.commitStagedItem(at: staging, to: commitDestination)
            } catch let namingError as ArchiveNamingError {
                // Preserve the user's empty directory if the final exclusive commit failed for
                // any reason other than another item already occupying the destination.
                if removedEmptyDestination, !ArchiveNaming.fileSystemEntryExists(destinationPath) {
                    try? fileManager.createDirectory(atPath: destinationPath, withIntermediateDirectories: false)
                }
                switch namingError {
                case .destinationExists(let url):
                    throw ZIPArchiveError.extractionFailed("目标目录已存在（提交时发生竞争）：\(url.path)")
                case .moveFailed(let url, let reason):
                    throw ZIPArchiveError.extractionFailed("无法提交解压结果到 \(url.path)：\(reason)")
                }
            }
            stagingURL = nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapError(error)
        }
    }

    // MARK: - Resolution & Preflight

    private func resolve(_ entry: ZIPArchiveEntry) throws -> ZIPArchiveEntry {
        guard entrySet.contains(entry) else {
            throw ZIPArchiveError.entryNotFound(entry.name)
        }
        return entry
    }

    private static func preflight(
        _ entry: ZIPArchiveEntry,
        hasPreextractedPayload: Bool = false
    ) throws {
        if entry.isEncrypted {
            throw ZIPArchiveError.unsupportedFeature("加密条目（\(entry.name)）")
        }
        // Directory entries have no compressed payload; their compression method is irrelevant.
        if entry.isDirectory { return }
        if hasPreextractedPayload { return }
        guard entry.compressionMethod == 0 || entry.compressionMethod == 8 else {
            throw ZIPArchiveError.unsupportedFeature("不支持的压缩方式 \(entry.compressionMethod)（\(entry.name)）")
        }
    }

    private static func mapError(_ error: Error) -> ZIPArchiveError {
        if let zipError = error as? ZIPArchiveError { return zipError }
        return ZIPArchiveError.extractionFailed(error.localizedDescription)
    }

    /// Cooperative checkpoint: observes Task cancellation even when no `control` is supplied, then
    /// blocks while `control` is paused and throws `CancellationError` when it is cancelled.
    private static func checkpoint(_ control: ArchiveOperationControl?) throws {
        try Task.checkCancellation()
        try control?.checkpoint()
    }

    /// Checkpoint used by the streaming bzip2 pipeline: observes both the caller's cancellation
    /// flag (which is raised when the enclosing Task is cancelled) and cooperative pause/cancel.
    /// When a cancellation flag is supplied, pause is polled so Task cancellation can interrupt a
    /// paused pipeline instead of waiting for a resume that may never come.
    private static func streamingCheckpoint(
        _ control: ArchiveOperationControl?,
        shouldCancel: (@Sendable () -> Bool)?
    ) throws {
        if shouldCancel?() == true { throw CancellationError() }
        try Task.checkCancellation()
        guard let control else { return }
        if shouldCancel == nil {
            try control.checkpoint()
            return
        }
        while true {
            if shouldCancel?() == true || control.isCancelled { throw CancellationError() }
            if !control.isPaused { return }
            // Timed poll so Task cancellation is observed even while paused.
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private static func trimmedTrailingSlash(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    // MARK: - File Handle Helpers

    private func withArchiveHandle<T>(_ body: (FileHandle, UInt64) throws -> T) throws -> T {
        let handle: FileHandle
        let fileSize: UInt64
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ZIPArchiveError.malformedArchive("无法打开 ZIP 文件 \(url.path)：\(error.localizedDescription)")
        }
        defer { try? handle.close() }
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            throw ZIPArchiveError.malformedArchive("无法读取 ZIP 文件大小：\(error.localizedDescription)")
        }
        return try body(handle, fileSize)
    }

    private static func readExact(_ handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, offset <= UInt64(Int.max) else {
            throw ZIPArchiveError.malformedArchive("归档偏移量无效")
        }
        do {
            try handle.seek(toOffset: offset)
            var data = Data()
            data.reserveCapacity(count)
            var remaining = count
            while remaining > 0 {
                guard let chunk = try handle.read(upToCount: min(remaining, 1 << 20)), !chunk.isEmpty else { break }
                data.append(chunk)
                remaining -= chunk.count
            }
            guard data.count == count else {
                throw ZIPArchiveError.malformedArchive("读取归档数据时遇到意外的文件结尾")
            }
            return data
        } catch let error as ZIPArchiveError {
            throw error
        } catch {
            throw ZIPArchiveError.malformedArchive("读取归档文件失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Central Directory Parsing

    private struct RawRecord {
        let rawName: Data
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let modifiedAt: Date?
        let posixPermissions: Int?
        let isDirectory: Bool
        let isSymlink: Bool
        let isEncrypted: Bool
        let unicodePath: String?
    }

    private static func parseCentralDirectory(
        at url: URL,
        encodingOverride: ArchiveFilenameEncodingOverride
    ) throws -> [ZIPArchiveEntry] {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ZIPArchiveError.malformedArchive("无法打开 ZIP 文件 \(url.path)：\(error.localizedDescription)")
        }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            throw ZIPArchiveError.malformedArchive("无法读取 ZIP 文件大小：\(error.localizedDescription)")
        }

        // Minimum ZIP is a 22-byte EOCD. Distinguish "not a ZIP" from "truncated ZIP".
        guard fileSize >= 4 else { throw ZIPArchiveError.notZIPArchive }
        let head = try readExact(handle, offset: 0, count: 4)
        guard isZIPMagic(head) else { throw ZIPArchiveError.notZIPArchive }
        guard fileSize >= 22 else {
            throw ZIPArchiveError.malformedArchive("ZIP 文件过小或不完整（\(fileSize) 字节）")
        }

        // ---- EOCD search (22-byte record + up to 64 KiB comment, scanning backwards) ----
        let tailSize = Int(min(fileSize, UInt64(22 + 0xFFFF)))
        let tailOffset = fileSize - UInt64(tailSize)
        let tail = [UInt8](try readExact(handle, offset: tailOffset, count: tailSize))
        // ---- Resolve a structurally valid EOCD candidate ----
        // A ZIP comment may itself contain bytes that look like an EOCD record. Candidates are
        // tried newest-first (exact comment-length matches, then lenient fallbacks); a candidate
        // is accepted only when its central directory fits strictly before the candidate record
        // and (for non-empty archives) actually walks as a valid central directory. This keeps a
        // fake EOCD in a comment from hiding the real one while still matching bsdtar/unzip for
        // ambiguous all-zero trailing records.
        let eocdCandidates = findEndOfCentralDirectoryCandidates(in: tail)
        guard !eocdCandidates.isEmpty else {
            throw ZIPArchiveError.malformedArchive("找不到 ZIP 中央目录结束记录（文件可能被截断或缺失中央目录）")
        }
        var resolved: (totalEntries: UInt64, cdSize: UInt64, cdOffset: UInt64)?
        var lastCandidateError: Error?
        for eocdBase in eocdCandidates {
            let candidateOffset = tailOffset + UInt64(eocdBase)
            do {
                let eocdDisk = u16(tail, eocdBase + 4)
                let eocdCDDisk = u16(tail, eocdBase + 6)
                let eocdEntriesOnDisk = u16(tail, eocdBase + 8)
                let eocdTotalEntries = u16(tail, eocdBase + 10)
                let eocdCDSize = u32(tail, eocdBase + 12)
                let eocdCDOffset = u32(tail, eocdBase + 16)

                // ---- ZIP64 EOCD via locator (located immediately before the EOCD record) ----
                var candidateTotalEntries: UInt64
                var candidateCDSize: UInt64
                var candidateCDOffset: UInt64
                if let zip64 = try parseZIP64EndOfCentralDirectory(
                    handle: handle,
                    eocdOffset: candidateOffset,
                    fileSize: fileSize
                ) {
                    candidateTotalEntries = zip64.totalEntries
                    candidateCDSize = zip64.cdSize
                    candidateCDOffset = zip64.cdOffset
                } else {
                    guard eocdDisk == 0, eocdCDDisk == 0, eocdEntriesOnDisk == eocdTotalEntries else {
                        throw ZIPArchiveError.unsupportedFeature("分卷 ZIP 归档")
                    }
                    guard eocdTotalEntries != 0xFFFF, eocdCDSize != 0xFFFF_FFFF, eocdCDOffset != 0xFFFF_FFFF else {
                        throw ZIPArchiveError.malformedArchive("ZIP64 中央目录元数据缺失")
                    }
                    candidateTotalEntries = UInt64(eocdTotalEntries)
                    candidateCDSize = UInt64(eocdCDSize)
                    candidateCDOffset = UInt64(eocdCDOffset)
                }

                // The central directory must end at or before the EOCD candidate itself. A fake
                // EOCD inside a comment typically has zero/oversized offsets that fail here.
                guard candidateCDOffset <= candidateOffset,
                      candidateCDSize <= candidateOffset - candidateCDOffset else {
                    throw ZIPArchiveError.malformedArchive("中央目录超出文件范围")
                }
                guard candidateCDSize <= UInt64(Int.max), candidateTotalEntries <= UInt64(Int.max) else {
                    throw ZIPArchiveError.malformedArchive("中央目录过大")
                }
                if candidateTotalEntries > 0 {
                    guard try validateCentralDirectoryStructure(
                        handle: handle,
                        cdOffset: candidateCDOffset,
                        cdSize: candidateCDSize,
                        totalEntries: candidateTotalEntries
                    ) else {
                        throw ZIPArchiveError.malformedArchive("中央目录结构无效")
                    }
                }
                resolved = (candidateTotalEntries, candidateCDSize, candidateCDOffset)
                break
            } catch {
                lastCandidateError = error
                continue
            }
        }
        guard let resolved else {
            if let lastCandidateError { throw lastCandidateError }
            throw ZIPArchiveError.malformedArchive("找不到 ZIP 中央目录结束记录（文件可能被截断或缺失中央目录）")
        }
        let totalEntries = resolved.totalEntries
        let cdSize = resolved.cdSize
        let cdOffset = resolved.cdOffset
        let cdEnd = cdOffset + cdSize

        // ---- Central directory records ----
        var records: [RawRecord] = []
        records.reserveCapacity(Int(min(totalEntries, 200_000)))
        var cursor = cdOffset
        var index: UInt64 = 0
        while index < totalEntries {
            guard cursor <= cdEnd, cdEnd - cursor >= 46 else {
                throw ZIPArchiveError.malformedArchive("中央目录条目被截断（第 \(index + 1) 个）")
            }
            let header = [UInt8](try readExact(handle, offset: cursor, count: 46))
            guard u32(header, 0) == 0x0201_4b50 else {
                throw ZIPArchiveError.malformedArchive("中央目录签名无效（第 \(index + 1) 个条目）")
            }
            let versionMadeBy = u16(header, 4)
            let flags = u16(header, 8)
            let method = u16(header, 10)
            let dosTime = u16(header, 12)
            let dosDate = u16(header, 14)
            let crc = u32(header, 16)
            let compressed32 = u32(header, 20)
            let uncompressed32 = u32(header, 24)
            let nameLength = Int(u16(header, 28))
            let extraLength = Int(u16(header, 30))
            let commentLength = Int(u16(header, 32))
            let diskStart = u16(header, 34)
            let externalAttributes = u32(header, 38)
            let localOffset32 = u32(header, 42)

            let variableLength = nameLength + extraLength
            let recordLength = UInt64(46 + variableLength + commentLength)
            guard recordLength <= cdEnd - cursor else {
                throw ZIPArchiveError.malformedArchive("中央目录条目超出中央目录范围（第 \(index + 1) 个）")
            }
            let variable = variableLength > 0
                ? try readExact(handle, offset: cursor + 46, count: variableLength)
                : Data()
            cursor += recordLength
            index += 1

            let variableBytes = [UInt8](variable)
            let rawName = Data(variableBytes.prefix(nameLength))
            let extraBytes = Array(variableBytes.dropFirst(nameLength))

            // ---- Extra fields: ZIP64 (0x0001), Unicode Path (0x7075), extended timestamp (0x5455) ----
            var uncompressedSize = UInt64(uncompressed32)
            var compressedSize = UInt64(compressed32)
            var localHeaderOffset = UInt64(localOffset32)
            var needUncompressed = uncompressed32 == 0xFFFF_FFFF
            var needCompressed = compressed32 == 0xFFFF_FFFF
            var needOffset = localOffset32 == 0xFFFF_FFFF
            var needDisk = diskStart == 0xFFFF
            var unicodePath: String?
            var extendedMTime: Int64?
            var zip64Complete = true

            var p = 0
            while p + 4 <= extraBytes.count {
                let fieldID = u16(extraBytes, p)
                let fieldSize = Int(u16(extraBytes, p + 2))
                p += 4
                guard p + fieldSize <= extraBytes.count else { break } // tolerate trailing garbage
                let field = Array(extraBytes[p..<(p + fieldSize)])
                switch fieldID {
                case 0x0001:
                    var q = 0
                    if needUncompressed {
                        guard q + 8 <= field.count else { zip64Complete = false; break }
                        uncompressedSize = u64(field, q)
                        q += 8
                        needUncompressed = false
                    }
                    if zip64Complete, needCompressed {
                        guard q + 8 <= field.count else { zip64Complete = false; break }
                        compressedSize = u64(field, q)
                        q += 8
                        needCompressed = false
                    }
                    if zip64Complete, needOffset {
                        guard q + 8 <= field.count else { zip64Complete = false; break }
                        localHeaderOffset = u64(field, q)
                        q += 8
                        needOffset = false
                    }
                    if zip64Complete, needDisk {
                        guard q + 4 <= field.count else { zip64Complete = false; break }
                        let diskNumber = u32(field, q)
                        guard diskNumber == 0 else {
                            throw ZIPArchiveError.unsupportedFeature("分卷 ZIP 归档")
                        }
                        needDisk = false
                    }
                case 0x7075:
                    // Info-ZIP Unicode Path: version(1), CRC32 of raw CD name(4), UTF-8 name.
                    // The CRC covers the *original* raw name bytes, not the Unicode name.
                    if field.count >= 5, field[0] == 1 {
                        let expectedCRC = u32(field, 1)
                        let nameBytes = Data(field[5...])
                        if !nameBytes.isEmpty, zipCRC32(rawName) == expectedCRC,
                           let decoded = String(data: nameBytes, encoding: .utf8), !decoded.isEmpty {
                            unicodePath = decoded
                        }
                    }
                case 0x5455:
                    // Extended timestamp: flags(1), mtime(4) [atime(4)] [ctime(4)].
                    if field.count >= 5, (field[0] & 0x01) != 0 {
                        let seconds = Int32(bitPattern: u32(field, 1))
                        if seconds != 0 {
                            extendedMTime = Int64(seconds)
                        }
                    }
                default:
                    break
                }
                p += fieldSize
            }
            guard zip64Complete, !needUncompressed, !needCompressed, !needOffset, !needDisk else {
                throw ZIPArchiveError.malformedArchive("ZIP64 扩展字段不完整（\(rawName.count) 字节文件名）")
            }
            guard compressedSize <= UInt64(Int64.max), uncompressedSize <= UInt64(Int64.max),
                  localHeaderOffset <= UInt64(Int64.max) else {
                throw ZIPArchiveError.malformedArchive("条目尺寸或偏移量超出支持范围")
            }

            // ---- Attributes ----
            let hostOS = UInt8(versionMadeBy >> 8)
            let rawMode = Int((externalAttributes >> 16) & 0xFFFF)
            let dosAttributes = UInt8(externalAttributes & 0xFF)
            let fileType = rawMode & 0o170000
            let isUnixHost = hostOS == 3 || hostOS == 19 // Unix, macOS/Darwin
            var isSymlink = false
            var isDirectory = dosAttributes & 0x10 != 0
            var posixPermissions: Int?
            if isUnixHost {
                isSymlink = fileType == 0o120000
                if fileType == 0o040000 { isDirectory = true }
                if rawMode != 0 {
                    let permissions = rawMode & 0o7777
                    if permissions != 0 { posixPermissions = permissions }
                }
            } else if fileType == 0o120000 || fileType == 0o040000 || fileType == 0o100000 {
                // Some non-Unix writers still store a Unix mode in the upper 16 bits.
                isSymlink = fileType == 0o120000
                if fileType == 0o040000 { isDirectory = true }
                let permissions = rawMode & 0o7777
                if permissions != 0 { posixPermissions = permissions }
            }
            if rawName.last == 0x2F { isDirectory = true } // trailing "/"
            if isSymlink { isDirectory = false }

            let isEncrypted = (flags & 0x0001) != 0 || (flags & 0x0040) != 0 || method == 99

            let modifiedAt: Date? = {
                if let extendedMTime { return Date(timeIntervalSince1970: TimeInterval(extendedMTime)) }
                return dosDateTime(date: dosDate, time: dosTime)
            }()

            records.append(RawRecord(
                rawName: rawName,
                flags: flags,
                method: method,
                crc: crc,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset,
                modifiedAt: modifiedAt,
                posixPermissions: posixPermissions,
                isDirectory: isDirectory,
                isSymlink: isSymlink,
                isEncrypted: isEncrypted,
                unicodePath: unicodePath
            ))
        }

        // ---- Decode all names with archive-level encoding consensus ----
        let candidates = records.map { record in
            ZIPNameCandidate(
                rawName: record.rawName,
                utf8Flag: (record.flags & 0x0800) != 0,
                unicodePathExtra: record.unicodePath
            )
        }
        let names = ArchiveFilenameDecoder.decodeZIPNames(candidates, override: encodingOverride)

        var entries: [ZIPArchiveEntry] = []
        entries.reserveCapacity(records.count)
        for (recordIndex, pair) in zip(records, names).enumerated() {
            let (record, name) = pair
            let normalizedPath = normalizePath(name)
            // Skip root entries such as "./" or "/"; they carry no navigable member.
            if normalizedPath.isEmpty || normalizedPath == "." { continue }
            let isAppleDouble = normalizedPath == "__MACOSX" || normalizedPath.hasPrefix("__MACOSX/")
            // Identity is the raw central-directory position, so entries skipped above do not
            // renumber the members that remain and duplicates stay distinct.
            entries.append(ZIPArchiveEntry(
                entryIndex: recordIndex,
                name: name,
                rawNameData: record.rawName,
                normalizedPath: normalizedPath,
                isDirectory: record.isDirectory,
                isSymlink: record.isSymlink,
                compressedSize: Int64(record.compressedSize),
                uncompressedSize: Int64(record.uncompressedSize),
                crc32: record.crc,
                compressionMethod: record.method,
                localHeaderOffset: Int64(record.localHeaderOffset),
                modifiedAt: record.modifiedAt,
                posixPermissions: record.posixPermissions,
                isEncrypted: record.isEncrypted,
                isAppleDouble: isAppleDouble
            ))
        }
        return entries
    }

    /// Returns EOCD signature offsets inside `tail`, newest first. Exact comment-length matches
    /// (the spec-conformant case) are tried before lenient fallbacks for archives with trailing
    /// garbage; candidate validation happens in `parseCentralDirectory`.
    private static func findEndOfCentralDirectoryCandidates(in tail: [UInt8]) -> [Int] {
        guard tail.count >= 22 else { return [] }
        var exact: [Int] = []
        var lenient: [Int] = []
        var index = tail.count - 22
        while index >= 0 {
            if tail[index] == 0x50, tail[index + 1] == 0x4B,
               tail[index + 2] == 0x05, tail[index + 3] == 0x06 {
                let commentLength = Int(tail[index + 20]) | (Int(tail[index + 21]) << 8)
                let end = index + 22 + commentLength
                if end == tail.count {
                    exact.append(index)
                } else if end < tail.count {
                    lenient.append(index)
                }
            }
            index -= 1
        }
        return exact + lenient
    }

    /// Walks the central directory headers to verify that `totalEntries` well-formed CD records
    /// fit inside `[cdOffset, cdOffset + cdSize)`. Used to reject fake EOCD candidates found in
    /// archive comments before committing to a record.
    private static func validateCentralDirectoryStructure(
        handle: FileHandle,
        cdOffset: UInt64,
        cdSize: UInt64,
        totalEntries: UInt64
    ) throws -> Bool {
        let cdEnd = cdOffset + cdSize
        var cursor = cdOffset
        var remaining = totalEntries
        while remaining > 0 {
            guard cursor <= cdEnd, cdEnd - cursor >= 46 else { return false }
            let header = [UInt8](try readExact(handle, offset: cursor, count: 46))
            guard u32(header, 0) == 0x0201_4b50 else { return false }
            let nameLength = UInt64(u16(header, 28))
            let extraLength = UInt64(u16(header, 30))
            let commentLength = UInt64(u16(header, 32))
            let recordLength = 46 + nameLength + extraLength + commentLength
            guard recordLength <= cdEnd - cursor else { return false }
            cursor += recordLength
            remaining -= 1
        }
        return true
    }

    private static func parseZIP64EndOfCentralDirectory(
        handle: FileHandle,
        eocdOffset: UInt64,
        fileSize: UInt64
    ) throws -> (totalEntries: UInt64, cdSize: UInt64, cdOffset: UInt64)? {
        guard eocdOffset >= 20 else { return nil }
        guard let locatorData = try? readExact(handle, offset: eocdOffset - 20, count: 20) else { return nil }
        let locator = [UInt8](locatorData)
        guard u32(locator, 0) == 0x0706_4b50 else { return nil }
        let diskWithEOCD = u32(locator, 4)
        let zip64Offset = u64(locator, 8)
        let totalDisks = u32(locator, 16)
        guard diskWithEOCD == 0, totalDisks <= 1 else {
            throw ZIPArchiveError.unsupportedFeature("分卷 ZIP 归档")
        }
        guard zip64Offset <= fileSize, fileSize - zip64Offset >= 56 else {
            throw ZIPArchiveError.malformedArchive("ZIP64 结束记录位置无效")
        }
        let recordData: Data
        do {
            recordData = try readExact(handle, offset: zip64Offset, count: 56)
        } catch {
            throw ZIPArchiveError.malformedArchive("ZIP64 结束记录被截断")
        }
        let record = [UInt8](recordData)
        guard u32(record, 0) == 0x0606_4b50 else {
            throw ZIPArchiveError.malformedArchive("ZIP64 结束记录签名无效")
        }
        let sizeOfRecord = u64(record, 4)
        guard sizeOfRecord >= 44 else {
            throw ZIPArchiveError.malformedArchive("ZIP64 结束记录长度无效")
        }
        let diskNumber = u32(record, 16)
        let cdStartDisk = u32(record, 20)
        let entriesOnDisk = u64(record, 24)
        let totalEntries = u64(record, 32)
        let cdSize = u64(record, 40)
        let cdOffset = u64(record, 48)
        guard diskNumber == 0, cdStartDisk == 0, entriesOnDisk == totalEntries else {
            throw ZIPArchiveError.unsupportedFeature("分卷 ZIP 归档")
        }
        return (totalEntries, cdSize, cdOffset)
    }

    // MARK: - Path / Date / Attribute Helpers

    private static func normalizePath(_ name: String) -> String {
        var path = name
        var changed = true
        while changed {
            changed = false
            while path.hasPrefix("./") {
                path.removeFirst(2)
                changed = true
            }
            while path.hasPrefix("/") {
                path.removeFirst()
                changed = true
            }
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private static func dosDateTime(date: UInt16, time: UInt16) -> Date? {
        guard date != 0 || time != 0 else { return nil }
        let day = Int(date & 0x1F)
        let month = Int((date >> 5) & 0x0F)
        let year = Int((date >> 9) & 0x7F) + 1980
        let second = Int(time & 0x1F) * 2
        let minute = Int((time >> 5) & 0x3F)
        let hour = Int((time >> 11) & 0x1F)
        guard month >= 1, month <= 12, day >= 1, day <= 31, hour < 24, minute < 60, second < 60 else {
            return nil
        }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: components)
    }

    /// Permission bits and modification time. Filesystem errors are ignored: metadata is
    /// best-effort and must never fail an otherwise successful extraction.
    private static func applyMetadata(to url: URL, entry: ZIPArchiveEntry) {
        var attributes: [FileAttributeKey: Any] = [:]
        if let modifiedAt = entry.modifiedAt {
            attributes[.modificationDate] = modifiedAt
        }
        if let permissions = entry.posixPermissions {
            let mode = permissions & 0o777
            if mode != 0 {
                attributes[.posixPermissions] = mode
            }
        }
        guard !attributes.isEmpty else { return }
        try? FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
    }

    // MARK: - Entry Data Access

    /// Validates the local header and returns the absolute offset + byte length of the entry's
    /// compressed payload. Central-directory sizes are authoritative, including for entries whose
    /// local headers carry data descriptors (bit 3) with zeroed sizes.
    private static func dataRange(
        for entry: ZIPArchiveEntry,
        handle: FileHandle,
        fileSize: UInt64
    ) throws -> (dataOffset: UInt64, compressedSize: UInt64) {
        guard entry.localHeaderOffset >= 0 else {
            throw ZIPArchiveError.malformedArchive("本地文件头偏移量无效：\(entry.name)")
        }
        let offset = UInt64(entry.localHeaderOffset)
        guard offset <= fileSize, fileSize - offset >= 30 else {
            throw ZIPArchiveError.malformedArchive("本地文件头超出文件范围：\(entry.name)")
        }
        let header = [UInt8](try readExact(handle, offset: offset, count: 30))
        guard u32(header, 0) == 0x0403_4b50 else {
            throw ZIPArchiveError.malformedArchive("本地文件头签名无效：\(entry.name)")
        }
        let nameLength = UInt64(u16(header, 26))
        let extraLength = UInt64(u16(header, 28))
        let dataOffset = offset + 30 + nameLength + extraLength
        guard dataOffset <= fileSize else {
            throw ZIPArchiveError.malformedArchive("本地文件头超出文件范围：\(entry.name)")
        }
        guard entry.compressedSize >= 0 else {
            throw ZIPArchiveError.malformedArchive("压缩大小无效：\(entry.name)")
        }
        let compressedSize = UInt64(entry.compressedSize)
        guard compressedSize <= fileSize - dataOffset else {
            throw ZIPArchiveError.malformedArchive("条目压缩数据超出文件范围：\(entry.name)")
        }
        return (dataOffset, compressedSize)
    }

    private static func readEntryData(
        _ entry: ZIPArchiveEntry,
        handle: FileHandle,
        fileSize: UInt64,
        control: ArchiveOperationControl?
    ) throws -> Data {
        try preflight(entry)
        var data = Data()
        data.reserveCapacity(Int(min(UInt64(entry.uncompressedSize), 8 * 1024 * 1024)))
        try processEntry(entry, handle: handle, fileSize: fileSize, control: control) { buffer in
            if let base = buffer.baseAddress, buffer.count > 0 {
                data.append(base, count: buffer.count)
            }
        }
        return data
    }

    /// Streams the uncompressed bytes of `entry` to `emit`, enforcing the declared uncompressed
    /// size, stream completeness for DEFLATE, and CRC32.
    private static func processEntry(
        _ entry: ZIPArchiveEntry,
        handle: FileHandle,
        fileSize: UInt64,
        control: ArchiveOperationControl?,
        emit: (UnsafeBufferPointer<UInt8>) throws -> Void
    ) throws {
        try checkpoint(control)
        guard entry.uncompressedSize >= 0 else {
            throw ZIPArchiveError.malformedArchive("解压大小无效：\(entry.name)")
        }
        let expectedSize = UInt64(entry.uncompressedSize)
        let (dataOffset, compressedSize) = try dataRange(for: entry, handle: handle, fileSize: fileSize)

        var crc = CRC32()
        var produced: UInt64 = 0
        let sink: (UnsafeBufferPointer<UInt8>) throws -> Void = { buffer in
            guard buffer.count > 0 else { return }
            try checkpoint(control)
            crc.update(buffer)
            produced += UInt64(buffer.count)
            if produced > expectedSize {
                throw ZIPArchiveError.extractionFailed("解压后大小超出声明大小：\(entry.name)")
            }
            try emit(buffer)
        }

        switch entry.compressionMethod {
        case 0:
            guard compressedSize == expectedSize else {
                throw ZIPArchiveError.extractionFailed("存储条目大小不一致：\(entry.name)")
            }
            if compressedSize > 0 {
                try copyRange(handle: handle, offset: dataOffset, count: compressedSize, control: control, sink: sink)
            }
        case 8:
            if compressedSize == 0 {
                guard expectedSize == 0 else {
                    throw ZIPArchiveError.extractionFailed("DEFLATE 压缩数据为空：\(entry.name)")
                }
            } else {
                try inflate(
                    handle: handle,
                    offset: dataOffset,
                    count: compressedSize,
                    entryName: entry.name,
                    control: control,
                    sink: sink
                )
            }
        default:
            throw ZIPArchiveError.unsupportedFeature("不支持的压缩方式 \(entry.compressionMethod)（\(entry.name)）")
        }

        guard produced == expectedSize else {
            throw ZIPArchiveError.extractionFailed("解压后大小与声明不符（\(produced) ≠ \(expectedSize)）：\(entry.name)")
        }
        let actualCRC = crc.finalize()
        guard actualCRC == entry.crc32 else {
            throw ZIPArchiveError.extractionFailed(
                String(format: "CRC 校验失败：%@（期望 %08X，实际 %08X）", entry.name, entry.crc32, actualCRC)
            )
        }
    }

    private static func copyRange(
        handle: FileHandle,
        offset: UInt64,
        count: UInt64,
        control: ArchiveOperationControl?,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Void
    ) throws {
        guard count <= UInt64(Int.max) else {
            throw ZIPArchiveError.extractionFailed("条目过大")
        }
        var remaining = Int(count)
        do {
            try handle.seek(toOffset: offset)
            while remaining > 0 {
                try checkpoint(control)
                let want = min(remaining, 256 * 1024)
                guard let chunk = try handle.read(upToCount: want), !chunk.isEmpty else {
                    throw ZIPArchiveError.malformedArchive("条目数据被截断")
                }
                try chunk.withUnsafeBytes { raw in
                    let pointer = raw.bindMemory(to: UInt8.self)
                    guard let base = pointer.baseAddress else { return }
                    try sink(UnsafeBufferPointer(start: base, count: pointer.count))
                }
                remaining -= chunk.count
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ZIPArchiveError {
            throw error
        } catch {
            throw ZIPArchiveError.extractionFailed("读取压缩数据失败：\(error.localizedDescription)")
        }
    }

    /// Streaming raw-DEFLATE decoder (`COMPRESSION_ZLIB` in Apple's Compression framework decodes
    /// zlib-wrapped *and* raw DEFLATE streams; ZIP method 8 is raw DEFLATE without a zlib header).
    private static func inflate(
        handle: FileHandle,
        offset: UInt64,
        count: UInt64,
        entryName: String,
        control: ArchiveOperationControl?,
        sink: (UnsafeBufferPointer<UInt8>) throws -> Void
    ) throws {
        guard count <= UInt64(Int.max) else {
            throw ZIPArchiveError.extractionFailed("压缩数据过大：\(entryName)")
        }
        var stream = makeCompressionStream()
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZIPArchiveError.extractionFailed("无法初始化解压器：\(entryName)")
        }
        defer { compression_stream_destroy(&stream) }

        let inputChunkSize = 256 * 1024
        let outputChunkSize = 256 * 1024
        var outputBuffer = [UInt8](repeating: 0, count: outputChunkSize)
        var remaining = Int(count)
        var sawEnd = false

        do {
            try handle.seek(toOffset: offset)
            while !sawEnd {
                try checkpoint(control)
                let feed = min(remaining, inputChunkSize)
                var input = Data()
                if feed > 0 {
                    guard let chunk = try handle.read(upToCount: feed), chunk.count == feed else {
                        throw ZIPArchiveError.malformedArchive("压缩数据被截断：\(entryName)")
                    }
                    input = chunk
                    remaining -= feed
                }
                let isFinal = remaining == 0
                var streamError = false
                try input.withUnsafeBytes { rawInput in
                    try outputBuffer.withUnsafeMutableBufferPointer { dst in
                        guard let dstBase = dst.baseAddress else { return }
                        if feed > 0, let srcBase = rawInput.bindMemory(to: UInt8.self).baseAddress {
                            stream.src_ptr = srcBase
                        } else {
                            // compression_stream has non-optional pointers; a zero-length source
                            // still needs a valid address (never dereferenced when src_size == 0).
                            stream.src_ptr = UnsafePointer(dstBase)
                        }
                        stream.src_size = feed
                        let flags: Int32 = isFinal ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                        while true {
                            try checkpoint(control)
                            stream.dst_ptr = dstBase
                            stream.dst_size = outputChunkSize
                            let status = compression_stream_process(&stream, flags)
                            let produced = outputChunkSize - stream.dst_size
                            if produced > 0 {
                                try sink(UnsafeBufferPointer(start: dstBase, count: produced))
                            }
                            if status == COMPRESSION_STATUS_END {
                                sawEnd = true
                                return
                            }
                            if status == COMPRESSION_STATUS_ERROR {
                                streamError = true
                                return
                            }
                            // COMPRESSION_STATUS_OK:
                            // The Compression framework may return OK after producing only part
                            // of the available output (it can stop short of a full buffer and
                            // report src_size == 0 while more output is pending). Keep draining
                            // until it ends, errors, or makes no progress at all.
                            if stream.src_size > 0 { continue } // unconsumed input: drain more output
                            if produced > 0 { continue }        // pending output: keep draining
                            break // no input consumed and no output produced: needs more input
                        }
                    }
                }
                if streamError {
                    throw ZIPArchiveError.extractionFailed("DEFLATE 数据损坏，无法解压：\(entryName)")
                }
                if !sawEnd && isFinal {
                    throw ZIPArchiveError.extractionFailed("DEFLATE 压缩流不完整：\(entryName)")
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ZIPArchiveError {
            throw error
        } catch {
            throw ZIPArchiveError.extractionFailed("读取或解压 DEFLATE 数据失败：\(error.localizedDescription)")
        }
    }

    private static func makeCompressionStream() -> compression_stream {
        var dummyDst: [UInt8] = [0]
        let dummySrc: [UInt8] = [0]
        return dummyDst.withUnsafeMutableBufferPointer { dst in
            dummySrc.withUnsafeBufferPointer { src in
                compression_stream(
                    dst_ptr: dst.baseAddress!,
                    dst_size: 0,
                    src_ptr: src.baseAddress!,
                    src_size: 0,
                    state: nil
                )
            }
        }
    }

    // MARK: - Extraction Helpers

    private static func extractSingle(
        _ entry: ZIPArchiveEntry,
        handle: FileHandle,
        fileSize: UInt64,
        to destinationURL: URL,
        control: ArchiveOperationControl?
    ) throws {
        try checkpoint(control)
        let fileManager = FileManager.default
        if entry.isDirectory {
            if let kind = pathKind(destinationURL.path), kind != .typeDirectory {
                do { try fileManager.removeItem(at: destinationURL) } catch {
                    throw ZIPArchiveError.extractionFailed("无法替换已存在项 \(destinationURL.path)：\(error.localizedDescription)")
                }
            }
            do {
                try fileManager.createDirectory(at: destinationURL, withIntermediateDirectories: true)
            } catch {
                throw ZIPArchiveError.extractionFailed("无法创建目录 \(destinationURL.path)：\(error.localizedDescription)")
            }
            applyMetadata(to: destinationURL, entry: entry)
            return
        }
        if entry.isSymlink {
            let data = try readEntryData(entry, handle: handle, fileSize: fileSize, control: control)
            let linkTarget = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            try writeSymlink(linkTarget, to: destinationURL, parent: destinationURL.deletingLastPathComponent())
            return
        }
        try writeFileAtomically(
            entry: entry,
            handle: handle,
            fileSize: fileSize,
            destinationURL: destinationURL,
            control: control
        )
    }

    /// Reads an externally decompressed payload file and validates it against the central
    /// directory's declared uncompressed size and CRC32 before trusting a single byte.
    private static func readPreextractedData(
        for entry: ZIPArchiveEntry,
        from sourceURL: URL,
        control: ArchiveOperationControl?
    ) throws -> Data {
        try checkpoint(control)
        let data: Data
        do {
            data = try Data(contentsOf: sourceURL)
        } catch {
            throw ZIPArchiveError.extractionFailed(
                "无法读取外部解压结果（\(entry.name)）：\(error.localizedDescription)"
            )
        }
        try validateExtractedData(data, for: entry)
        return data
    }

    /// Streams an externally decompressed payload file into a temporary file, re-validating the
    /// declared uncompressed size and CRC32 while copying, then commits it exclusively. This is
    /// the batch-extraction counterpart for entries whose compression method the native reader
    /// does not implement (e.g. method 12 bzip2).
    private static func writePreextractedFileAtomically(
        entry: ZIPArchiveEntry,
        sourceURL: URL,
        destinationURL: URL,
        control: ArchiveOperationControl?
    ) throws {
        let fileManager = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".folio-zip-\(UUID().uuidString).tmp", isDirectory: false)
        var tempCreated = false
        var outHandle: FileHandle?
        do {
            let inputHandle: FileHandle
            do {
                inputHandle = try FileHandle(forReadingFrom: sourceURL)
            } catch {
                throw ZIPArchiveError.extractionFailed(
                    "无法读取外部解压结果（\(entry.name)）：\(error.localizedDescription)"
                )
            }
            defer { try? inputHandle.close() }

            guard fileManager.createFile(atPath: tempURL.path, contents: nil) else {
                throw ZIPArchiveError.extractionFailed("无法在 \(parent.path) 创建临时文件")
            }
            tempCreated = true
            let writer = try FileHandle(forWritingTo: tempURL)
            outHandle = writer

            var crc = CRC32()
            var produced: Int64 = 0
            while true {
                // Read under a per-chunk autorelease pool: the payload file can be tens of MiB
                // and Foundation would otherwise retain every chunk in the current pool.
                let chunk: Data = try autoreleasepool {
                    try checkpoint(control)
                    do {
                        return try inputHandle.read(upToCount: 256 * 1024) ?? Data()
                    } catch {
                        throw ZIPArchiveError.extractionFailed(
                            "读取外部解压结果失败（\(entry.name)）：\(error.localizedDescription)"
                        )
                    }
                }
                if chunk.isEmpty { break }
                produced += Int64(chunk.count)
                if produced > entry.uncompressedSize {
                    throw ZIPArchiveError.extractionFailed(
                        "解压后大小与声明不符（超出 \(entry.uncompressedSize)）：\(entry.name)"
                    )
                }
                try autoreleasepool {
                    crc.update(chunk)
                    try writer.write(contentsOf: chunk)
                }
            }
            try writer.close()
            outHandle = nil

            guard produced == entry.uncompressedSize else {
                throw ZIPArchiveError.extractionFailed(
                    "解压后大小与声明不符（\(produced) ≠ \(entry.uncompressedSize)）：\(entry.name)"
                )
            }
            let actualCRC = crc.finalize()
            guard actualCRC == entry.crc32 else {
                throw ZIPArchiveError.extractionFailed(
                    String(format: "CRC 校验失败：%@（期望 %08X，实际 %08X）", entry.name, entry.crc32, actualCRC)
                )
            }
            applyMetadata(to: tempURL, entry: entry)
            try replaceItem(at: destinationURL, with: tempURL, exclusive: true)
            tempCreated = false
        } catch is CancellationError {
            if let outHandle { try? outHandle.close() }
            if tempCreated { try? fileManager.removeItem(at: tempURL) }
            throw CancellationError()
        } catch {
            if let outHandle { try? outHandle.close() }
            if tempCreated { try? fileManager.removeItem(at: tempURL) }
            if let zipError = error as? ZIPArchiveError { throw zipError }
            throw ZIPArchiveError.extractionFailed(
                "写入 \(destinationURL.path) 失败：\(error.localizedDescription)"
            )
        }
    }

    /// Streams `entry` into a temporary file next to `destinationURL`, validates it, applies
    /// metadata and atomically renames it into place. The temporary file is removed on failure.
    private static func writeFileAtomically(
        entry: ZIPArchiveEntry,
        handle: FileHandle,
        fileSize: UInt64,
        destinationURL: URL,
        control: ArchiveOperationControl?,
        exclusive: Bool = false
    ) throws {
        let fileManager = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".folio-zip-\(UUID().uuidString).tmp", isDirectory: false)

        var tempCreated = false
        var outHandle: FileHandle?
        do {
            guard fileManager.createFile(atPath: tempURL.path, contents: nil) else {
                throw ZIPArchiveError.extractionFailed("无法在 \(parent.path) 创建临时文件")
            }
            tempCreated = true
            let writer = try FileHandle(forWritingTo: tempURL)
            outHandle = writer
            try processEntry(entry, handle: handle, fileSize: fileSize, control: control) { buffer in
                guard let base = buffer.baseAddress, buffer.count > 0 else { return }
                try checkpoint(control)
                try autoreleasepool {
                    try writer.write(contentsOf: Data(bytes: base, count: buffer.count))
                }
            }
            try writer.close()
            outHandle = nil
            applyMetadata(to: tempURL, entry: entry)
            try replaceItem(at: destinationURL, with: tempURL, exclusive: exclusive)
            tempCreated = false
        } catch is CancellationError {
            if let outHandle { try? outHandle.close() }
            if tempCreated { try? fileManager.removeItem(at: tempURL) }
            throw CancellationError()
        } catch {
            if let outHandle { try? outHandle.close() }
            if tempCreated { try? fileManager.removeItem(at: tempURL) }
            if let zipError = error as? ZIPArchiveError { throw zipError }
            throw ZIPArchiveError.extractionFailed("写入 \(destinationURL.path) 失败：\(error.localizedDescription)")
        }
    }

    /// Atomically commits `tempURL` to `destinationURL`.
    ///
    /// With `exclusive: true` (batch `extractAll`) the commit uses `renamex_np(RENAME_EXCL)` and
    /// never overwrites or deletes anything that already exists: a collision is reported as an
    /// extraction failure so a previously extracted member or case-insensitive sibling can never
    /// be silently replaced. With `exclusive: false` (explicit single-entry `extractEntry`) the
    /// historical overwrite behavior is preserved for the caller-chosen destination, replacing an
    /// empty directory if one occupies the path.
    private static func replaceItem(
        at destinationURL: URL,
        with tempURL: URL,
        exclusive: Bool = false
    ) throws {
        if exclusive {
            do {
                try ArchiveNaming.commitStagedItem(at: tempURL, to: destinationURL)
                return
            } catch let namingError as ArchiveNamingError {
                throw ZIPArchiveError.extractionFailed(
                    "无法写入目标文件 \(destinationURL.path)：\(namingError.localizedDescription)"
                )
            }
        }
        if rename(tempURL.path, destinationURL.path) == 0 { return }
        let firstError = errno
        if let kind = pathKind(destinationURL.path), kind == .typeDirectory {
            if rmdir(destinationURL.path) == 0, rename(tempURL.path, destinationURL.path) == 0 {
                return
            }
        }
        throw ZIPArchiveError.extractionFailed(
            "无法写入目标文件 \(destinationURL.path)：\(String(cString: strerror(firstError)))"
        )
    }

    private static func writeSymlink(
        _ target: String,
        to destinationURL: URL,
        parent: URL,
        exclusive: Bool = false
    ) throws {
        let fileManager = FileManager.default
        let tempURL = parent.appendingPathComponent(".folio-zip-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try fileManager.createSymbolicLink(atPath: tempURL.path, withDestinationPath: target)
        } catch {
            throw ZIPArchiveError.extractionFailed("无法创建符号链接 \(destinationURL.path)：\(error.localizedDescription)")
        }
        do {
            try replaceItem(at: destinationURL, with: tempURL, exclusive: exclusive)
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw error
        }
    }

    private static func pathKind(_ path: String) -> FileAttributeType? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let type = attributes[.type] as? FileAttributeType else { return nil }
        return type
    }

    /// Creates every directory in `components` under `root` (up to and including the last
    /// component when `treatLastAsDirectory` is true, otherwise excluding it).
    ///
    /// Returns the URL of the last ensured directory, or nil **only** when the entry is skipped by
    /// the safety policy: an existing path component is a symlink (an extracted symlink must never
    /// be followed for writes) or a component would escape `root`. Real filesystem failures
    /// (permission denied, name too long, a file that cannot be replaced by a directory) throw
    /// `extractionFailed` carrying `entryName` instead of being silently treated as a skip.
    /// A regular file occupying a required directory slot is a hard failure (never deleted):
    /// disambiguation guarantees same-batch members never need this, and removing an existing
    /// entry here could destroy a previously extracted member or a case-insensitive sibling.
    private static func prepareDirectories(
        for components: [String],
        under root: URL,
        treatLastAsDirectory: Bool,
        entryName: String
    ) throws -> URL? {
        let fileManager = FileManager.default
        let count = treatLastAsDirectory ? components.count : max(components.count - 1, 0)
        var current = root
        // Compare raw file paths (not `standardizedFileURL`, which can resolve the `/tmp` symlink
        // for the root but not for appended children, producing false prefix mismatches).
        let rootPath = root.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        for index in 0..<count {
            current.appendPathComponent(components[index], isDirectory: true)
            // Defense in depth: a component must never escape the destination root.
            let candidatePath = current.path
            guard candidatePath == rootPath || candidatePath.hasPrefix(rootPrefix) else { return nil }
            switch pathKind(candidatePath) {
            case nil:
                do {
                    try fileManager.createDirectory(at: current, withIntermediateDirectories: false)
                } catch {
                    // Another entry/process may have created it; accept an existing directory.
                    if pathKind(candidatePath) == .typeDirectory { continue }
                    throw ZIPArchiveError.extractionFailed(
                        "无法创建目录 \(candidatePath)（条目 \(entryName)）：\(error.localizedDescription)"
                    )
                }
            case .some(.typeDirectory):
                continue
            case .some(.typeSymbolicLink):
                return nil // never follow an extracted symlink
            case .some:
                throw ZIPArchiveError.extractionFailed(
                    "无法创建目录 \(candidatePath)：已存在同名文件（条目 \(entryName)）"
                )
            }
        }
        return count == 0 ? root : current
    }

    /// Splits an entry name into safe relative path components for extraction.
    ///
    /// Returns nil (skip) for names that are empty/root, absolute (`/` or `\`), Windows
    /// drive-qualified (`C:/...`, `C:\...`, `C:`), contain NUL, or contain a `..` component under
    /// either `/` or `\` separators. Backslashes remain literal filename characters on macOS and
    /// are not turned into directory separators for the actual extraction path.
    private static func safeRelativeComponents(for entry: ZIPArchiveEntry) -> [String]? {
        let name = entry.name
        if name.isEmpty || name.contains("\u{0}") { return nil }
        let slashed = name.replacingOccurrences(of: "\\", with: "/")
        if slashed.hasPrefix("/") { return nil }
        let scalars = Array(slashed.unicodeScalars)
        if scalars.count >= 2, isASCIIAlpha(scalars[0]), scalars[1] == ":" {
            if scalars.count == 2 || scalars[2] == "/" || scalars[2] == "\\" { return nil }
        }
        for part in slashed.split(separator: "/", omittingEmptySubsequences: true) {
            if part == ".." { return nil }
        }
        let normalized = entry.normalizedPath
        if normalized.isEmpty || normalized == "." { return nil }
        var components: [String] = []
        for part in normalized.split(separator: "/", omittingEmptySubsequences: true) {
            if part == ".." { return nil }
            if part == "." { continue } // harmless interior `.` (e.g. `a/./b` -> `a/b`)
            if part.contains("\u{0}") { return nil }
            components.append(String(part))
        }
        return components.isEmpty ? nil : components
    }

    private static func isASCIIAlpha(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    /// A symlink target is extracted only when it is relative and cannot escape the destination
    /// root after resolving `..` against the link's parent directory.
    private static func isSafeSymlinkTarget(_ target: String, entryComponents: [String]) -> Bool {
        if target.isEmpty || target.contains("\u{0}") { return false }
        if target.hasPrefix("/") || target.hasPrefix("\\") { return false }
        var stack = Array(entryComponents.dropLast())
        for part in target.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if stack.isEmpty { return false }
                stack.removeLast()
            } else {
                stack.append(String(part))
            }
        }
        return true
    }

    // MARK: - Little-Endian Readers

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        UInt64(u32(bytes, offset)) | (UInt64(u32(bytes, offset + 4)) << 32)
    }

    private static func isZIPMagic(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(4))
        let value = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
        switch value {
        case 0x0403_4b50, 0x0605_4b50, 0x0606_4b50, 0x0807_4b50:
            return true
        default:
            return false
        }
    }
}

// MARK: - CRC32

/// Incremental CRC-32 (IEEE 802.3, polynomial 0xEDB88320) as used by ZIP entries.
struct ZIPCRC32 {
    private var crc: UInt32 = 0xFFFF_FFFF

    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) != 0 ? (0xEDB8_8320 ^ (value >> 1)) : (value >> 1)
            }
            table[index] = value
        }
        return table
    }()

    mutating func update(_ bytes: UnsafeBufferPointer<UInt8>) {
        let table = ZIPCRC32.table
        var value = crc
        for byte in bytes {
            value = table[Int((value ^ UInt32(byte)) & 0xFF)] ^ (value >> 8)
        }
        crc = value
    }

    mutating func update(_ data: Data) {
        data.withUnsafeBytes { raw in
            let pointer = raw.bindMemory(to: UInt8.self)
            guard let base = pointer.baseAddress, pointer.count > 0 else { return }
            update(UnsafeBufferPointer(start: base, count: pointer.count))
        }
    }

    func finalize() -> UInt32 {
        crc ^ 0xFFFF_FFFF
    }
}

private typealias CRC32 = ZIPCRC32

/// CRC-32 of `data` (used to validate Info-ZIP Unicode Path extras and by tests via `@testable`).
func zipCRC32(_ data: Data) -> UInt32 {
    var crc = ZIPCRC32()
    crc.update(data)
    return crc.finalize()
}

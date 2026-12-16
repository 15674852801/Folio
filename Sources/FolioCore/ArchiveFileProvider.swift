import Foundation

// MARK: - Archive Virtual File System Provider (ZIP / TAR / GZ / TGZ / BZ2 / XZ / 7z)

public final class ArchiveFileProvider: FileSystemProvider, @unchecked Sendable {
    public let scheme: FileScheme = .archive
    public let capabilities: ProviderCapabilities = .readOnlyArchive

    private struct ArchiveEntry: Sendable {
        /// Display/navigation path: unique within the index (duplicates get a ` (N)` suffix),
        /// no leading or trailing slash.
        var normalizedPath: String
        /// Exact member string passed to bsdtar for extraction (may contain leading `./`, etc.).
        let rawArchiveName: String
        /// Archive-order identity: the ZIP central-directory index, or the parser's line index
        /// for non-ZIP archives. Synthesized intermediate directories use `-1` (no member).
        let entryIndex: Int
        let isDirectory: Bool
        let isSymlink: Bool
        let size: Int64
        let modifiedAt: Date?
        let posixPermissions: Int?
        /// Native ZIP entry metadata when this archive was indexed by `ZIPArchiveReader`.
        let zipEntry: ZIPArchiveEntry?
    }

    private struct CachedIndex: Sendable {
        let stamp: ArchiveFileStamp
        let fileSize: Int64
        let modifiedAt: Date?
        /// Encoding override the index was built with. A registry change (from this provider or
        /// another instance) makes the cache entry stale so the index rebuilds immediately.
        let encodingOverride: ArchiveFilenameEncodingOverride
        let entriesByParent: [String: [ArchiveEntry]]
        let entriesByPath: [String: ArchiveEntry]
        let zipReader: ZIPArchiveReader?
        /// Precomputed raw-name multiplicity for O(1) ambiguity checks (ZIP raw bytes / non-ZIP
        /// raw member names) instead of filtering the full entry list per fallback member.
        let rawNameDataCounts: [Data: Int]
        let rawArchiveNameCounts: [String: Int]
    }

    private let lock = NSLock()
    private var indexCache: [String: CachedIndex] = [:]
    /// Test/diagnostic override for the case-sensitivity of disambiguation. `nil` probes the
    /// archive host volume.
    private let caseSensitivityOverride: Bool?
    private let observerLock = NSLock()
    private var _namingStepObserver: (@Sendable (Int) -> Void)?

    /// Instance-level observation hook for index preprocessing (tests): forwarded to
    /// `ArchiveNaming.disambiguatePathsCancellable` as its per-step `onStep` hook while building
    /// the index for this provider instance. `nil` in production, keeping the production
    /// 256-iteration cancellation checkpoint interval and zero hook overhead.
    ///
    /// This lives on the provider instance (never process-global state), so parallel tests using
    /// separate providers stay isolated. The hook runs synchronously on the index-building task;
    /// tests can gate on a step and then cancel that task to deterministically prove mid-
    /// preprocessing cancellation.
    public var namingStepObserver: (@Sendable (Int) -> Void)? {
        get { observerLock.withLock { _namingStepObserver } }
        set { observerLock.withLock { _namingStepObserver = newValue } }
    }

    public init(caseSensitive: Bool? = nil) {
        self.caseSensitivityOverride = caseSensitive
    }

    // MARK: - Archive Filename Encoding Override

    /// Selects a manual filename-encoding override for `path` and invalidates the cached index so
    /// the next listing rebuilds immediately with the chosen codec.
    ///
    /// The override lives in the process-wide `ArchiveEncodingRegistry` keyed by the canonical
    /// host path, so `ArchiveUtility.extract` and every other provider instance follow the same
    /// selection. Materialized-cache keys include the override, so stale files from the previous
    /// decoding are never mistaken for the newly decoded entry.
    public func setEncodingOverride(_ override: ArchiveFilenameEncodingOverride, forArchivePath path: String) {
        let canonical = ArchiveEncodingRegistry.canonicalPath(path)
        ArchiveEncodingRegistry.shared.setOverride(override, forArchivePath: canonical)
        lock.withLock {
            _ = indexCache.removeValue(forKey: canonical)
        }
    }

    /// Returns the manual filename-encoding override currently selected for `path` (`.auto` when
    /// none was set).
    public func encodingOverride(forArchivePath path: String) -> ArchiveFilenameEncodingOverride {
        ArchiveEncodingRegistry.shared.override(forArchivePath: path)
    }

    /// Drops the cached index for `path`; the next listing/read rebuilds it from the archive.
    public func invalidateIndex(forArchivePath path: String) {
        let canonical = ArchiveEncodingRegistry.canonicalPath(path)
        lock.withLock {
            _ = indexCache.removeValue(forKey: canonical)
        }
    }

    // MARK: - FileSystemProvider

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
                            // A cancelled listing must not look like a successful empty/partial
                            // directory: propagate CancellationError so callers can distinguish
                            // cancellation from "no entries".
                            continuation.finish(throwing: CancellationError())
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

    /// Streams a single member from the archive on demand into a temporary cache file (fast even
    /// for huge archives).
    ///
    /// Cache entries are keyed by archive identity + entry path + encoding override + member
    /// identity (`entryIndex`), and validated on every hit against a sidecar SHA-256 so an
    /// externally edited/truncated/planted cache file is detected and repaired from the archive.
    public func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        guard let hostPath = uri.archiveHostPath else {
            throw VFSError.invalidURI(uri.rawValue)
        }
        guard let inner = uri.archiveInnerPath, !inner.isEmpty else {
            throw VFSError.archiveError("无法将压缩包根目录作为单个文件读取")
        }
        guard let stamp = ArchiveFileStamp.read(atPath: hostPath) else {
            throw VFSError.notFound(FileURI.file(hostPath))
        }

        let index = try await loadIndex(forArchivePath: hostPath)
        guard let entry = index.entriesByPath[inner] else {
            throw VFSError.notFound(uri)
        }
        guard !entry.isDirectory else {
            throw VFSError.archiveError("目标条目是目录，无法按文件流读取：\(inner)")
        }

        // Encrypted ZIP entries are not supported by the native reader. Do not fall back to
        // bsdtar/unzip for these: with no passphrase on stdin, bsdtar loops printing
        // "Enter passphrase:" and would flood the error message and logs.
        if let zipEntry = entry.zipEntry, zipEntry.isEncrypted {
            throw VFSError.archiveError("不支持的 ZIP 特性：加密条目（\(inner)）")
        }

        let fm = FileManager.default
        let cacheDir = fm.temporaryDirectory
            .appendingPathComponent("FolioArchiveCache", isDirectory: true)
        try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        // Stable cache identity: SHA-256 over archive path, size, exact mtime, inode, entry path,
        // the filename-encoding override and the member's archive-order index. The override keeps
        // `.auto` and forced-legacy decodings apart; the entry index keeps duplicate display names
        // (e.g. two `dup.txt` entries listed as `dup.txt` / `dup (2).txt`) apart.
        let keyHash = ArchiveCacheKey.hash(
            archivePath: hostPath,
            stamp: stamp,
            entryPath: entry.normalizedPath,
            encodingOverride: index.encodingOverride,
            entryIndex: entry.entryIndex
        )
        let safeFileName = ArchiveCacheKey.safeCacheFileName(for: entry.normalizedPath)
        let destURL = cacheDir.appendingPathComponent("\(keyHash)-\(safeFileName)", isDirectory: false)
        let metadataURL = ArchiveMaterializedCache.metadataURL(in: cacheDir, keyHash: keyHash)

        // Reuse a cached entry only when it is a regular file whose bytes still match the sidecar
        // SHA-256 (and, for non-symlink entries, the archive's expected size). `fileExists` and
        // `attributesOfItem` follow links, so `ArchiveFileIdentity` uses `lstat` to reject symlinks
        // (e.g. a stale item from an older build, or a planted link to a host file), dangling links
        // and directories. A tampered/truncated/missing-sidecar file is removed and re-extracted.
        if Self.isCacheEntryIntact(fileURL: destURL, metadataURL: metadataURL, entry: entry) {
            return destURL
        }
        try? fm.removeItem(at: destURL)
        try? fm.removeItem(at: metadataURL)

        // Preferred path for ZIP: native central-directory reader, which decodes legacy
        // (GBK/Big5/Shift-JIS/EUC-KR) names, handles arbitrary characters literally (no glob
        // expansion, no leading-dash option ambiguity) and avoids spawning a process.
        var nativeFailure: ZIPArchiveError?
        if let reader = index.zipReader, let zipEntry = entry.zipEntry {
            do {
                try Task.checkCancellation()
                if zipEntry.isSymlink {
                    // Never materialize a ZIP symlink entry as an actual symlink in the shared
                    // preview cache: a link such as `link -> /etc/passwd` would make Quick Look /
                    // read streams follow an arbitrary host path. Write the stored link target
                    // text instead (also what `unzip -p` returns), keeping the cache a flat,
                    // self-contained regular file.
                    let targetData = try reader.readEntry(zipEntry, control: nil)
                    return try Self.writeMaterializedData(targetData, to: destURL, metadataURL: metadataURL)
                }
                try reader.extractEntry(zipEntry, to: destURL, control: nil)
                return try Self.finishMaterialization(destURL: destURL, metadataURL: metadataURL)
            } catch is CancellationError {
                try? fm.removeItem(at: destURL)
                try? fm.removeItem(at: metadataURL)
                throw CancellationError()
            } catch let error as VFSError {
                try? fm.removeItem(at: destURL)
                try? fm.removeItem(at: metadataURL)
                throw error
            } catch let error as ZIPArchiveError {
                try? fm.removeItem(at: destURL)
                try? fm.removeItem(at: metadataURL)
                // Only exotic compression (a method other than stored/deflate) may fall back to
                // bsdtar/unzip. CRC mismatch, size mismatch, corrupt DEFLATE streams, local I/O
                // failures, malformed directories, missing entries and encrypted members are real
                // extraction errors and are reported directly — never retried with another tool.
                guard Self.canFallbackToExternalTools(zipError: error, zipEntry: zipEntry) else {
                    throw VFSError.archiveError("无法解压条目 \(inner)：\(error.localizedDescription)")
                }
                nativeFailure = error
            } catch {
                try? fm.removeItem(at: destURL)
                try? fm.removeItem(at: metadataURL)
                throw VFSError.archiveError("无法解压条目 \(inner)：\(error.localizedDescription)")
            }
        }

        // ZIP exotic-compression fallback: validate the member identity, decompress by
        // central-directory payload/entryIndex when possible (method 12 bzip2), validate the
        // declared size + CRC32, and only then write the cache. Never fall through to a blind
        // raw-name bsdtar lookup.
        if let nativeFailure, let reader = index.zipReader, let zipEntry = entry.zipEntry {
            do {
                try await Self.extractExoticZIPMemberToFile(
                    archivePath: hostPath,
                    reader: reader,
                    entry: zipEntry,
                    destinationURL: destURL,
                    rawNameDataCounts: index.rawNameDataCounts,
                    control: nil
                )
                return try Self.finishMaterialization(destURL: destURL, metadataURL: metadataURL)
            } catch is CancellationError {
                try? fm.removeItem(at: destURL)
                try? fm.removeItem(at: metadataURL)
                throw CancellationError()
            } catch let error as VFSError {
                try? fm.removeItem(at: destURL)
                try? fm.removeItem(at: metadataURL)
                throw error
            } catch {
                try? fm.removeItem(at: destURL)
                try? fm.removeItem(at: metadataURL)
                throw VFSError.archiveError("无法解压条目 \(inner)：\(nativeFailure.localizedDescription)")
            }
        }

        // Non-ZIP single-member fallback: an external tool can only select by member name, so a
        // duplicate raw name is inherently ambiguous. Refuse instead of silently returning the
        // first match (ZIP duplicates are handled natively by entryIndex, never here).
        if Self.hasAmbiguousRawArchiveName(entry, in: index) {
            throw VFSError.archiveError(
                "无法精确提取条目 \(entry.rawArchiveName)：归档中存在多个同名原始成员，外部工具无法按条目索引区分"
            )
        }

        // Fallback for non-ZIP formats (tar/tgz/7z/...) and exotic-compression ZIP entries that
        // the native reader does not implement: stream a single entry via `bsdtar -xOf` with a
        // clean UTF-8 environment and a glob-escaped literal member name. `--` ensures names
        // starting with `-` are safe. (ZIP exotic members are handled above by index/CRC.)
        let pattern = ArchiveMemberPattern.bsdtarLiteral(entry.rawArchiveName)
        let result = try await SubprocessRunner.run(
            executable: "/usr/bin/bsdtar",
            arguments: ["-xOf", hostPath, "--", pattern],
            environment: ArchiveToolEnvironment.clean,
            timeout: 120,
            replaceEnvironment: true
        )
        if result.terminationStatus == 0 {
            return try Self.writeMaterializedData(result.stdout, to: destURL, metadataURL: metadataURL)
        }

        if hostPath.lowercased().hasSuffix(".zip") || ZIPArchiveReader.isZIPArchive(atPath: hostPath) {
            // Info-ZIP unzip fallback. It has its own wildcard parser, so escape glob characters.
            let unzipRes = try await SubprocessRunner.run(
                executable: "/usr/bin/unzip",
                arguments: ["-p", hostPath, ArchiveMemberPattern.unzipLiteral(entry.rawArchiveName)],
                environment: ArchiveToolEnvironment.clean,
                timeout: 120,
                replaceEnvironment: true
            )
            if unzipRes.terminationStatus == 0 {
                return try Self.writeMaterializedData(unzipRes.stdout, to: destURL, metadataURL: metadataURL)
            }
            if let nativeFailure {
                throw VFSError.archiveError("无法解压条目 \(inner)：\(nativeFailure.localizedDescription)")
            }
            throw VFSError.archiveError(unzipRes.stderrString.isEmpty ? "无法解压条目 \(inner)" : unzipRes.stderrString)
        }

        if let nativeFailure {
            throw VFSError.archiveError("无法解压条目 \(inner)：\(nativeFailure.localizedDescription)")
        }
        throw VFSError.archiveError(result.stderrString.isEmpty ? "bsdtar 提取失败：\(inner)" : result.stderrString)
    }

    // MARK: - Materialized Cache Integrity

    /// Returns true only when the cached file is a regular file whose current bytes match the
    /// sidecar SHA-256 and (for regular members) the archive's expected uncompressed size.
    private static func isCacheEntryIntact(
        fileURL: URL,
        metadataURL: URL,
        entry: ArchiveEntry
    ) -> Bool {
        guard let actualSize = ArchiveFileIdentity.regularFileSize(atPath: fileURL.path) else {
            return false
        }
        guard let metadata = ArchiveMaterializedCache.readMetadata(at: metadataURL),
              metadata.version == ArchiveCacheMetadata.currentVersion else {
            return false
        }
        // The sidecar must describe the bytes currently on disk (catches truncation/appends).
        guard metadata.size == actualSize else { return false }
        // Symlink entries cache the link target text as a regular file, so `entry.size` (0 for a
        // symlink) does not describe the cached bytes; the content hash still pins them exactly.
        if !entry.isSymlink, actualSize != entry.size {
            return false
        }
        guard let actualHash = ArchiveFileHash.sha256Hex(atPath: fileURL.path),
              actualHash == metadata.sha256 else {
            return false
        }
        return true
    }

    /// Extracts a single native/external ZIP failure to the external-tool fallback only when the
    /// native reader rejected an exotic compression method. Stored (0) and deflate (8) failures
    /// are data/IO errors and must not be retried with bsdtar/unzip.
    private static func canFallbackToExternalTools(
        zipError: ZIPArchiveError,
        zipEntry: ZIPArchiveEntry
    ) -> Bool {
        guard case .unsupportedFeature = zipError else { return false }
        guard !zipEntry.isEncrypted else { return false }
        return zipEntry.compressionMethod != 0 && zipEntry.compressionMethod != 8
    }

    /// True when more than one real member shares the same raw name bytes. Only external tools
    /// that select by member name (`bsdtar`/`unzip`) are affected: method 12 (bzip2) is extracted
    /// from the member's exact compressed byte range by `entryIndex`, so duplicate raw names are
    /// harmless for it.
    private static func hasAmbiguousRawArchiveName(_ entry: ArchiveEntry, in index: CachedIndex) -> Bool {
        guard entry.entryIndex >= 0 else { return false }
        return index.rawArchiveNameCounts[entry.rawArchiveName, default: 0] > 1
    }

    /// Thread-safe stdout accumulator for the streaming bzip2 pipeline. Each chunk is written
    /// directly to the temporary target file while CRC-32 and the uncompressed byte count are
    /// updated incrementally — the decompressed member is never buffered in memory.
    private final class ExoticStreamAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var crc = ZIPCRC32()
        private var written: Int64 = 0
        private let expectedSize: Int64
        private let entryName: String
        private let writer: FileHandle

        init(entry: ZIPArchiveEntry, writer: FileHandle) {
            self.entryName = entry.name
            self.expectedSize = entry.uncompressedSize
            self.writer = writer
        }

        func consume(_ chunk: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            let next = written + Int64(chunk.count)
            guard next <= expectedSize else {
                throw ZIPArchiveError.extractionFailed("解压后大小超出声明大小：\(entryName)")
            }
            crc.update(chunk)
            do {
                try writer.write(contentsOf: chunk)
            } catch {
                throw ZIPArchiveError.extractionFailed(
                    "写入临时文件失败（\(entryName)）：\(error.localizedDescription)"
                )
            }
            written = next
        }

        func validate(expectedCRC: UInt32) throws {
            lock.lock()
            defer { lock.unlock() }
            guard written == expectedSize else {
                throw ZIPArchiveError.extractionFailed(
                    "解压后大小与声明不符（\(written) ≠ \(expectedSize)）：\(entryName)"
                )
            }
            let actualCRC = crc.finalize()
            guard actualCRC == expectedCRC else {
                throw ZIPArchiveError.extractionFailed(
                    String(format: "CRC 校验失败：%@（期望 %08X，实际 %08X）", entryName, expectedCRC, actualCRC)
                )
            }
        }
    }

    /// Writes already-extracted bytes to a hidden temp file next to `destinationURL` and commits
    /// it exclusively, cleaning the temp file on failure. Used for non-bzip2 exotic methods.
    private static func writeExoticDataAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".folio-exotic-\(UUID().uuidString).tmp", isDirectory: false)
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            try data.write(to: tempURL, options: .atomic)
            try ArchiveNaming.commitStagedItem(at: tempURL, to: destinationURL)
        } catch let naming as ArchiveNamingError {
            try? fm.removeItem(at: tempURL)
            throw VFSError.archiveError("无法写入目标文件 \(destinationURL.lastPathComponent)：\(naming.localizedDescription)")
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Cooperative pause/cancel checkpoint usable from the streaming subprocess queues, where no
    /// Swift Task context exists: polls `control` and the runner's cancellation flag so Task
    /// cancellation can interrupt a pause and terminate/cleanup the child.
    private static func streamingControlCheckpoint(
        _ control: ArchiveOperationControl?,
        isCancelled: @Sendable () -> Bool
    ) throws {
        if isCancelled() { throw CancellationError() }
        guard let control else { return }
        while true {
            if isCancelled() || control.isCancelled { throw CancellationError() }
            if !control.isPaused { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// Streams a method-12 (bzip2) member from its exact central-directory compressed range into
    /// `/usr/bin/bzip2 -dc` stdin in 64 KiB chunks, writing stdout chunks straight to a hidden temp
    /// file and validating incremental size/CRC32 before an exclusive atomic commit.
    private static func streamBzip2ExoticMember(
        reader: ZIPArchiveReader,
        entry: ZIPArchiveEntry,
        destinationURL: URL,
        control: ArchiveOperationControl?
    ) async throws {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".folio-exotic-\(UUID().uuidString).tmp", isDirectory: false)
        var tempCreated = false
        var writer: FileHandle?
        do {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            guard fm.createFile(atPath: tempURL.path, contents: nil) else {
                throw VFSError.ioError("无法创建临时解压文件：\(tempURL.lastPathComponent)")
            }
            tempCreated = true
            let outputHandle = try FileHandle(forWritingTo: tempURL)
            writer = outputHandle
            let accumulator = ExoticStreamAccumulator(entry: entry, writer: outputHandle)

            let result: StreamingProcessResult
            do {
                result = try await SubprocessRunner.runStreaming(
                    executable: "/usr/bin/bzip2",
                    arguments: ["-dc"],
                    environment: ArchiveToolEnvironment.clean,
                    timeout: 120,
                    replaceEnvironment: true,
                    stdinProducer: { stdinHandle, isCancelled in
                        try reader.streamCompressedPayload(
                            for: entry,
                            control: control,
                            chunkSize: 64 * 1024,
                            shouldCancel: isCancelled
                        ) { chunk in
                            try stdinHandle.write(contentsOf: chunk)
                        }
                    },
                    stdoutConsumer: { chunk, isCancelled in
                        try Self.streamingControlCheckpoint(control, isCancelled: isCancelled)
                        try accumulator.consume(chunk)
                    }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as VFSError {
                throw error
            } catch let error as ZIPArchiveError {
                throw VFSError.archiveError("无法解压条目 \(entry.name)：\(error.localizedDescription)")
            } catch {
                throw VFSError.archiveError("无法解压条目 \(entry.name)：bzip2 启动失败（\(error.localizedDescription)）")
            }
            try outputHandle.close()
            writer = nil

            guard result.terminationStatus == 0 else {
                let detail = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                throw VFSError.archiveError(
                    detail.isEmpty
                        ? "无法解压条目 \(entry.name)：bzip2 解压失败"
                        : "无法解压条目 \(entry.name)：bzip2 解压失败（\(detail)）"
                )
            }
            do {
                try accumulator.validate(expectedCRC: entry.crc32)
            } catch let error as ZIPArchiveError {
                throw VFSError.archiveError("无法解压条目 \(entry.name)：\(error.localizedDescription)")
            }
            do {
                try ArchiveNaming.commitStagedItem(at: tempURL, to: destinationURL)
            } catch let naming as ArchiveNamingError {
                throw VFSError.archiveError("无法写入目标文件 \(destinationURL.lastPathComponent)：\(naming.localizedDescription)")
            }
            tempCreated = false
        } catch {
            if let writer { try? writer.close() }
            if tempCreated { try? fm.removeItem(at: tempURL) }
            throw error
        }
    }

    /// Extracts an exotic non-bzip2 member by raw member name via bsdtar/unzip. The caller must
    /// have verified that the raw name is unique in the archive.
    private static func externalExoticMemberData(
        archivePath: String,
        entry: ZIPArchiveEntry
    ) async throws -> Data {
        var lastError = ""
        let bsdtar: ProcessResult
        do {
            bsdtar = try await SubprocessRunner.run(
                executable: "/usr/bin/bsdtar",
                arguments: ["-xOf", archivePath, "--", ArchiveMemberPattern.bsdtarLiteral(entry.name)],
                environment: ArchiveToolEnvironment.clean,
                timeout: 120,
                replaceEnvironment: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as VFSError {
            throw error
        } catch {
            throw VFSError.archiveError("无法解压条目 \(entry.name)：bsdtar 启动失败（\(error.localizedDescription)）")
        }
        if bsdtar.terminationStatus == 0 {
            return bsdtar.stdout
        }
        lastError = bsdtar.stderrString

        let unzip: ProcessResult
        do {
            unzip = try await SubprocessRunner.run(
                executable: "/usr/bin/unzip",
                arguments: ["-p", archivePath, ArchiveMemberPattern.unzipLiteral(entry.name)],
                environment: ArchiveToolEnvironment.clean,
                timeout: 120,
                replaceEnvironment: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as VFSError {
            throw error
        } catch {
            throw VFSError.archiveError("无法解压条目 \(entry.name)：unzip 启动失败（\(error.localizedDescription)）")
        }
        guard unzip.terminationStatus == 0 else {
            if lastError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lastError = unzip.stderrString
            }
            let detail = lastError.trimmingCharacters(in: .whitespacesAndNewlines)
            throw VFSError.archiveError(
                detail.isEmpty
                    ? "无法解压条目 \(entry.name)：不支持的压缩方式 \(entry.compressionMethod)"
                    : "无法解压条目 \(entry.name)：不支持的压缩方式 \(entry.compressionMethod)（\(detail)）"
            )
        }
        return unzip.stdout
    }

    /// Extracts one exotic-compression ZIP member to `destinationURL` (file path), atomically.
    ///
    /// - Method 12 (bzip2) is always extracted from the member's exact compressed range by
    ///   `entryIndex` via a chunked bzip2 pipeline; duplicate raw names are allowed and never
    ///   cause ambiguity.
    /// - Methods other than 0/8/12 use bsdtar/unzip by raw name, so they are refused when
    ///   `rawNameDataCounts` reports more than one member with the same raw name bytes.
    /// - Results are validated against the central-directory uncompressed size and CRC32.
    static func extractExoticZIPMemberToFile(
        archivePath: String,
        reader: ZIPArchiveReader,
        entry: ZIPArchiveEntry,
        destinationURL: URL,
        rawNameDataCounts: [Data: Int],
        control: ArchiveOperationControl?
    ) async throws {
        try Task.checkCancellation()
        try control?.checkpoint()

        if entry.compressionMethod == 12 {
            try await streamBzip2ExoticMember(
                reader: reader,
                entry: entry,
                destinationURL: destinationURL,
                control: control
            )
        } else {
            // Only name-based external tools need the ambiguity guard.
            let sameRawNameCount = rawNameDataCounts[entry.rawNameData, default: 0]
            if sameRawNameCount > 1 {
                throw VFSError.archiveError(
                    "无法精确提取条目 \(entry.name)：原始 ZIP 中存在 \(sameRawNameCount) 个同名条目，外部工具无法按条目索引区分"
                )
            }
            let data = try await externalExoticMemberData(archivePath: archivePath, entry: entry)
            do {
                try ZIPArchiveReader.validateExtractedData(data, for: entry)
            } catch let zipError as ZIPArchiveError {
                throw VFSError.archiveError("无法解压条目 \(entry.name)：\(zipError.localizedDescription)")
            }
            try writeExoticDataAtomically(data, to: destinationURL)
        }
    }

    /// Writes materialized bytes atomically and records their sidecar metadata.
    private static func writeMaterializedData(
        _ data: Data,
        to destURL: URL,
        metadataURL: URL
    ) throws -> URL {
        do {
            try data.write(to: destURL, options: .atomic)
            return try finishMaterialization(destURL: destURL, metadataURL: metadataURL)
        } catch {
            try? FileManager.default.removeItem(at: destURL)
            try? FileManager.default.removeItem(at: metadataURL)
            throw error
        }
    }

    /// Writes the sidecar (version, size, SHA-256) for a freshly materialized cache entry.
    private static func finishMaterialization(destURL: URL, metadataURL: URL) throws -> URL {
        do {
            guard let size = ArchiveFileIdentity.regularFileSize(atPath: destURL.path),
                  let hash = ArchiveFileHash.sha256Hex(atPath: destURL.path) else {
                throw VFSError.archiveError("无法校验已缓存的归档条目：\(destURL.lastPathComponent)")
            }
            try ArchiveMaterializedCache.writeMetadata(
                ArchiveCacheMetadata(
                    version: ArchiveCacheMetadata.currentVersion,
                    size: size,
                    sha256: hash
                ),
                to: metadataURL
            )
            return destURL
        } catch {
            try? FileManager.default.removeItem(at: destURL)
            try? FileManager.default.removeItem(at: metadataURL)
            throw error
        }
    }

    // MARK: - Index Loading & Parsing

    private func loadIndex(forArchivePath archivePath: String) async throws -> CachedIndex {
        guard let stamp = ArchiveFileStamp.read(atPath: archivePath) else {
            throw VFSError.notFound(FileURI.file(archivePath))
        }
        let encodingOverride = ArchiveEncodingRegistry.shared.override(forArchivePath: archivePath)
        let caseSensitive = caseSensitivityOverride
            ?? ArchiveNaming.volumeSupportsCaseSensitiveNames(for: URL(fileURLWithPath: archivePath))
        // Snapshot the instance-level step observer once so a concurrent mutation cannot change
        // the hook mid-build; `nil` in production.
        let stepObserver = namingStepObserver
        // Cache keyed by canonical host path so the registry (also canonicalized) and the index
        // cache agree even when the archive is addressed through a symlinked temp directory.
        let cacheKey = ArchiveEncodingRegistry.canonicalPath(archivePath)

        if let cached = lock.withLock({ indexCache[cacheKey] }),
           cached.stamp == stamp,
           cached.encodingOverride == encodingOverride {
            return cached
        }

        let index: CachedIndex
        if ZIPArchiveReader.isZIPArchive(atPath: archivePath) {
            do {
                let reader = try ZIPArchiveReader(
                    url: URL(fileURLWithPath: archivePath),
                    encodingOverride: encodingOverride
                )
                index = try Self.buildZIPIndex(
                    reader: reader,
                    stamp: stamp,
                    encodingOverride: encodingOverride,
                    caseSensitive: caseSensitive,
                    onNamingStep: stepObserver
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let zipError as ZIPArchiveError {
                // A file with a ZIP signature is treated as a ZIP: genuine structural damage or an
                // unsupported archive feature is a hard, explicit error. Only an explicit
                // `notZIPArchive` (e.g. the file changed between the signature probe and parsing)
                // falls back to the generic bsdtar index.
                if case .notZIPArchive = zipError {
                    index = try await loadBsdtarIndex(
                        forArchivePath: archivePath,
                        stamp: stamp,
                        encodingOverride: encodingOverride,
                        caseSensitive: caseSensitive,
                        onNamingStep: stepObserver
                    )
                } else {
                    throw VFSError.archiveError(zipError.localizedDescription)
                }
            } catch {
                throw VFSError.archiveError(error.localizedDescription)
            }
        } else {
            index = try await loadBsdtarIndex(
                forArchivePath: archivePath,
                stamp: stamp,
                encodingOverride: encodingOverride,
                caseSensitive: caseSensitive,
                onNamingStep: stepObserver
            )
        }

        lock.withLock {
            if indexCache.count > 32 {
                indexCache.removeAll()
            }
            indexCache[cacheKey] = index
        }
        return index
    }

    private func loadBsdtarIndex(
        forArchivePath archivePath: String,
        stamp: ArchiveFileStamp,
        encodingOverride: ArchiveFilenameEncodingOverride,
        caseSensitive: Bool,
        onNamingStep: (@Sendable (Int) -> Void)? = nil
    ) async throws -> CachedIndex {
        // List exact member names (`-tf`) and metadata (`-tvf`) in parallel. Both use a clean
        // UTF-8 environment: without it, a GUI-launched app's C locale makes bsdtar print
        // non-ASCII names as octal escapes (`\344\270\255...`).
        async let namesResult = SubprocessRunner.run(
            executable: "/usr/bin/bsdtar",
            arguments: ["-tf", archivePath],
            environment: ArchiveToolEnvironment.clean,
            timeout: 60,
            replaceEnvironment: true
        )
        async let verboseResult = SubprocessRunner.run(
            executable: "/usr/bin/bsdtar",
            arguments: ["-tvf", archivePath],
            environment: ArchiveToolEnvironment.clean,
            timeout: 60,
            replaceEnvironment: true
        )
        let (names, verbose) = try await (namesResult, verboseResult)

        guard names.terminationStatus == 0 else {
            throw VFSError.archiveError(names.stderrString.isEmpty ? "无法读取压缩包目录" : names.stderrString)
        }
        guard verbose.terminationStatus == 0 else {
            throw VFSError.archiveError(verbose.stderrString.isEmpty ? "无法读取压缩包目录" : verbose.stderrString)
        }

        let members = BsdtarListingParser.parse(
            namesOutput: names.stdout,
            verboseOutput: verbose.stdout,
            encodingOverride: encodingOverride
        )

        var rawOrdered: [(rawPath: String, entry: ArchiveEntry)] = []
        rawOrdered.reserveCapacity(members.count)
        for member in members {
            guard let rawNormalized = Self.normalizedSafePath(member.normalizedPath) else { continue }
            rawOrdered.append((
                rawPath: rawNormalized,
                entry: ArchiveEntry(
                    normalizedPath: rawNormalized,
                    rawArchiveName: member.rawName,
                    entryIndex: member.entryIndex,
                    isDirectory: member.isDirectory,
                    isSymlink: member.isSymlink,
                    size: member.size,
                    modifiedAt: member.modifiedAt,
                    posixPermissions: member.posixPermissions,
                    zipEntry: nil
                )
            ))
        }
        return try Self.finalizeIndex(
            ordered: rawOrdered,
            stamp: stamp,
            zipReader: nil,
            encodingOverride: encodingOverride,
            caseSensitive: caseSensitive,
            onNamingStep: onNamingStep
        )
    }

    private static func buildZIPIndex(
        reader: ZIPArchiveReader,
        stamp: ArchiveFileStamp,
        encodingOverride: ArchiveFilenameEncodingOverride,
        caseSensitive: Bool,
        onNamingStep: (@Sendable (Int) -> Void)? = nil
    ) throws -> CachedIndex {
        var rawOrdered: [(rawPath: String, entry: ArchiveEntry)] = []
        rawOrdered.reserveCapacity(reader.entries.count)
        for zipEntry in reader.entries {
            // Match bsdtar/libarchive: hide AppleDouble `__MACOSX/` resource-fork noise.
            guard !zipEntry.isAppleDouble else { continue }
            // Keep the listing consistent with full extraction: never expose zip-slip /
            // absolute / drive-qualified members that the extractor refuses to write.
            guard ArchiveNaming.isSafeExtractionRelativeName(zipEntry.name) else { continue }
            let rawNormalized = zipEntry.normalizedPath
            guard let safeRawNormalized = Self.normalizedSafePath(rawNormalized) else { continue }
            let isDirectory = zipEntry.isDirectory || zipEntry.name.hasSuffix("/")
            let size: Int64 = (isDirectory || zipEntry.isSymlink) ? 0 : zipEntry.uncompressedSize
            let permissions = zipEntry.posixPermissions ?? (isDirectory ? 0o755 : 0o644)
            rawOrdered.append((
                rawPath: safeRawNormalized,
                entry: ArchiveEntry(
                    normalizedPath: safeRawNormalized,
                    rawArchiveName: zipEntry.name,
                    entryIndex: zipEntry.entryIndex,
                    isDirectory: isDirectory,
                    isSymlink: zipEntry.isSymlink,
                    size: size,
                    modifiedAt: zipEntry.modifiedAt,
                    posixPermissions: permissions,
                    zipEntry: zipEntry
                )
            ))
        }
        var rawNameDataCounts: [Data: Int] = [:]
        rawNameDataCounts.reserveCapacity(reader.entries.count)
        for zipEntry in reader.entries {
            rawNameDataCounts[zipEntry.rawNameData, default: 0] += 1
        }
        return try Self.finalizeIndex(
            ordered: rawOrdered,
            stamp: stamp,
            zipReader: reader,
            encodingOverride: encodingOverride,
            caseSensitive: caseSensitive,
            rawNameDataCounts: rawNameDataCounts,
            onNamingStep: onNamingStep
        )
    }

    /// Builds the navigable index from entries in archive order.
    ///
    /// Duplicate decoded paths are disambiguated with `ArchiveNaming.disambiguatePaths` in archive
    /// order (`dup.txt`, then `dup (2).txt`, ...) so every member — including two entries whose
    /// raw names collide or whose decoded names coincide — stays individually addressable. The
    /// unique path is what listing, metadata, URIs, streams and single-entry extraction use, while
    /// the raw member name and the ZIP entry identity (`entryIndex`) are preserved so the exact
    /// member is extracted. `entriesByParent` preserves archive order (explicit entries first,
    /// synthesized intermediate directories appended in first-use order).
    private static func finalizeIndex(
        ordered rawOrdered: [(rawPath: String, entry: ArchiveEntry)],
        stamp: ArchiveFileStamp,
        zipReader: ZIPArchiveReader?,
        encodingOverride: ArchiveFilenameEncodingOverride,
        caseSensitive: Bool,
        rawNameDataCounts: [Data: Int]? = nil,
        rawArchiveNameCounts: [String: Int]? = nil,
        onNamingStep: (@Sendable (Int) -> Void)? = nil
    ) throws -> CachedIndex {
        let resolvedNameDataCounts: [Data: Int] = rawNameDataCounts ?? [:]
        let resolvedArchiveNameCounts: [String: Int] = rawArchiveNameCounts ?? {
            var counts: [String: Int] = [:]
            counts.reserveCapacity(rawOrdered.count)
            for item in rawOrdered where !item.entry.isDirectory {
                counts[item.entry.rawArchiveName, default: 0] += 1
            }
            return counts
        }()
        let uniquePaths = try ArchiveNaming.disambiguatePathsCancellable(
            rawOrdered.map { $0.rawPath },
            directoryFlags: rawOrdered.map { $0.entry.isDirectory },
            symlinkFlags: rawOrdered.map { $0.entry.isSymlink },
            caseSensitive: caseSensitive,
            control: nil,
            onStep: onNamingStep
        )

        var orderedEntries: [ArchiveEntry] = []
        orderedEntries.reserveCapacity(rawOrdered.count)
        var entriesByPath: [String: ArchiveEntry] = [:]
        entriesByPath.reserveCapacity(rawOrdered.count)

        for (index, item) in rawOrdered.enumerated() {
            var entry = item.entry
            entry.normalizedPath = uniquePaths[index]
            orderedEntries.append(entry)
            entriesByPath[entry.normalizedPath] = entry
        }

        // Synthesize missing intermediate directories (common in ZIP files created without
        // explicit dir headers) on the disambiguated paths.
        let explicitEntries = orderedEntries
        for entry in explicitEntries {
            var parent = (entry.normalizedPath as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "." && parent != "/" {
                if entriesByPath[parent] == nil {
                    let synthesized = ArchiveEntry(
                        normalizedPath: parent,
                        rawArchiveName: parent + "/",
                        entryIndex: -1,
                        isDirectory: true,
                        isSymlink: false,
                        size: 0,
                        modifiedAt: stamp.modifiedAt,
                        posixPermissions: 0o755,
                        zipEntry: nil
                    )
                    entriesByPath[parent] = synthesized
                    orderedEntries.append(synthesized)
                }
                let next = (parent as NSString).deletingLastPathComponent
                if next == parent { break }
                parent = next
            }
        }

        var entriesByParent: [String: [ArchiveEntry]] = [:]
        for entry in orderedEntries {
            let parentRaw = (entry.normalizedPath as NSString).deletingLastPathComponent
            let parentKey = (parentRaw == "." || parentRaw == "/") ? "" : parentRaw
            entriesByParent[parentKey, default: []].append(entry)
        }

        return CachedIndex(
            stamp: stamp,
            fileSize: stamp.size,
            modifiedAt: stamp.modifiedAt,
            encodingOverride: encodingOverride,
            entriesByParent: entriesByParent,
            entriesByPath: entriesByPath,
            zipReader: zipReader,
            rawNameDataCounts: resolvedNameDataCounts,
            rawArchiveNameCounts: resolvedArchiveNameCounts
        )
    }

    /// Normalizes an archive member path and rejects traversal components (`..`) so the virtual
    /// filesystem cannot escape the archive root. Legitimate names containing `.` inside a
    /// component (`.gitignore`, `a..b`) are preserved.
    private static func normalizedSafePath(_ path: String) -> String? {
        var normalized = path
        while normalized.hasPrefix("./") {
            normalized = String(normalized.dropFirst(2))
        }
        normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.isEmpty else { return nil }
        // Collapse repeated slashes and interior `.` segments (common in sloppy archives and
        // treated the same way by the ZIP extractor) while rejecting `..` traversal.
        var components: [String] = []
        for component in normalized.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." { continue }
            if component == ".." { return nil }
            components.append(String(component))
        }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "/")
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
    /// Whether a ZIP extraction can be driven entirely by the native reader (and therefore honours
    /// pause/cancel checkpoints). Returns `false` when the archive uses exotic compression methods
    /// that require external tools, or when it is encrypted (which fails before extraction).
    public static func isZIPExtractionPausable(atPath archivePath: String) -> Bool {
        let encodingOverride = ArchiveEncodingRegistry.shared.override(forArchivePath: archivePath)
        guard let reader = try? ZIPArchiveReader(
            url: URL(fileURLWithPath: archivePath),
            encodingOverride: encodingOverride
        ) else {
            return false
        }
        if reader.entries.contains(where: { $0.isEncrypted && !$0.isAppleDouble }) {
            return false
        }
        let needsExternalTools = reader.entries.contains { entry in
            !entry.isAppleDouble
                && ArchiveNaming.isSafeExtractionRelativeName(entry.name)
                && !entry.isDirectory
                && entry.compressionMethod != 0
                && entry.compressionMethod != 8
        }
        return !needsExternalTools
    }

    /// Compresses one or more local items into a `.zip` file, returning the actual destination URI.
    ///
    /// An existing destination file, directory or symlink is never overwritten or deleted: the
    /// output is auto-uniqued (`name 2.zip`, ...), with the source URLs themselves reserved so
    /// compressing `归档.zip` into `归档.zip` yields `归档 2.zip`. The archive is written inside
    /// a hidden per-operation `.folio-compress-<uuid>/` directory in the final parent (which also
    /// holds Info-ZIP's internal `zi*` temp files) and atomically committed with an exclusive
    /// rename, so a tool failure or cancellation leaves every original untouched and no debris.
    @discardableResult
    public static func compress(
        uris: [FileURI],
        to destinationZIP: FileURI,
        control: ArchiveOperationControl? = nil
    ) async throws -> FileURI {
        try Task.checkCancellation()
        try control?.checkpoint()

        guard let requestedDestURL = destinationZIP.localFileURL else {
            throw VFSError.invalidURI(destinationZIP.rawValue)
        }
        let localURLs = uris.compactMap(\.localFileURL)
        guard !localURLs.isEmpty else {
            throw VFSError.archiveError("没有可压缩的本地文件")
        }
        for url in localURLs {
            // `lstat`-based: a dangling symlink source still occupies the name and is compressible
            // with `zip -y`; a genuinely missing source must fail before any staging work.
            guard ArchiveNaming.fileSystemEntryExists(url.path) else {
                throw VFSError.archiveError("无法压缩：源项目不存在（\(url.lastPathComponent)）")
            }
        }

        let fm = FileManager.default
        let parentDir = requestedDestURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw VFSError.ioError("无法创建压缩目标目录 \(parentDir.path)：\(error.localizedDescription)")
        }

        // Never overwrite or delete an existing destination. `excluding` also reserves the source
        // paths, so a source that IS the requested destination (or a source colliding with a
        // chosen name) can never be targeted.
        let finalURL = ArchiveNaming.uniqueItemURL(
            preferred: requestedDestURL,
            isDirectory: false,
            excluding: localURLs
        )
        // Per-operation hidden staging directory in the final parent — or, when the destination
        // itself is inside a source folder (e.g. compressing `project` to `project/out.zip`), in
        // the nearest ancestor outside every source directory so the staging archive/`zi*` temp
        // can never be swept into the archive being created. The archive inside keeps the `.zip`
        // extension so bsdtar `-a` still selects the ZIP format for multi-parent archives.
        // Putting a directory (not just a file) here matters for Info-ZIP: `zip` writes its
        // in-progress data to its own `ziXXXXXX` temp file in a temp directory and only renames to
        // the archive path at the end. `-b` points that temp directory at our staging directory,
        // so while zip runs the staging entry is visible next to the destination and a killed zip
        // can never leave a `zi*` temp file (or partial archive) outside our cleanup scope.
        let stagingParent = Self.stagingParentDirectory(for: parentDir, sources: localURLs)
        let stagingDir = stagingParent.appendingPathComponent(
            ".folio-compress-\(UUID().uuidString)",
            isDirectory: true
        )
        let stagingArchive = stagingDir.appendingPathComponent("archive.zip", isDirectory: false)
        // When (and only when) the staging directory still lives inside a source folder —
        // possible when the source itself is a volume/mount root so walking up would cross a
        // volume boundary — exclude it explicitly from the archive member tree.
        let stagingExclusions = Self.stagingExclusionMemberPaths(for: stagingDir, sources: localURLs)
        // In the rare in-source fallback, keep Info-ZIP's own `zi*` temp outside the source tree
        // as well so the staging directory is empty while zip scans the source (only the staging
        // dir entry could then leak, and `-x <dir>/` removes it deterministically).
        let zipTempDir: URL? = stagingExclusions.isEmpty
            ? nil
            : fm.temporaryDirectory.appendingPathComponent("FolioZipTemp-\(UUID().uuidString)", isDirectory: true)

        do {
            try Task.checkCancellation()
            try control?.checkpoint()

            do {
                try fm.createDirectory(at: stagingDir, withIntermediateDirectories: false)
                if let zipTempDir {
                    try fm.createDirectory(at: zipTempDir, withIntermediateDirectories: true)
                }
            } catch {
                throw VFSError.ioError("无法创建压缩暂存目录：\(error.localizedDescription)")
            }

            let sourceParent = localURLs[0].deletingLastPathComponent()
            let allShareParent = localURLs.allSatisfy {
                $0.deletingLastPathComponent().path == sourceParent.path
            }

            if allShareParent {
                let names = localURLs.map(\.lastPathComponent)
                // `-nw` disables zip's wildcard expansion and `--` makes names starting with `-`
                // literal; the clean UTF-8 env keeps Chinese/emoji names intact.
                // `-b <stagingDir>` keeps zip's internal `zi*` temp files inside our staging dir
                // so cancellation cleanup removes them too.
                var zipArguments = [
                    "-r", "-y", "-nw",
                    "-b", zipTempDir?.path ?? stagingDir.path,
                    stagingArchive.path
                ]
                if !stagingExclusions.isEmpty {
                    // `-nw` also makes `-x` patterns literal, so exclude the exact staging dir
                    // (trailing slash matches the directory entry) and the staging archive path.
                    zipArguments.append("-x")
                    for exclusion in stagingExclusions {
                        zipArguments.append(exclusion + "/")
                        zipArguments.append(exclusion + "/archive.zip")
                    }
                }
                zipArguments.append("--")
                zipArguments.append(contentsOf: names)
                let res = try await SubprocessRunner.run(
                    executable: "/usr/bin/zip",
                    arguments: zipArguments,
                    currentDirectory: sourceParent,
                    environment: ArchiveToolEnvironment.clean,
                    timeout: 300,
                    replaceEnvironment: true
                )
                guard res.terminationStatus == 0 else {
                    throw VFSError.archiveError(res.stderrString.isEmpty ? "ZIP 压缩失败" : res.stderrString)
                }
            } else {
                // Multiple parents: use bsdtar with -C pairs to preserve clean basenames.
                var args = ["-a", "-cf", stagingArchive.path]
                for exclusion in stagingExclusions {
                    args.append("--exclude")
                    args.append(exclusion)
                    args.append("--exclude")
                    args.append(exclusion + "/*")
                }
                for url in localURLs {
                    args.append("-C")
                    args.append(url.deletingLastPathComponent().path)
                    let name = url.lastPathComponent
                    // bsdtar parses a bare `-name` as an option; `./-name` is safe and normalizes
                    // back to `-name` inside Folio's archive browser.
                    args.append(name.hasPrefix("-") ? "./\(name)" : name)
                }
                let res = try await SubprocessRunner.run(
                    executable: "/usr/bin/bsdtar",
                    arguments: args,
                    environment: ArchiveToolEnvironment.clean,
                    timeout: 300,
                    replaceEnvironment: true
                )
                guard res.terminationStatus == 0 else {
                    throw VFSError.archiveError(res.stderrString.isEmpty ? "归档压缩失败" : res.stderrString)
                }
            }

            try Task.checkCancellation()
            try control?.checkpoint()

            let committed = try commitWithUniqueRetry(
                stagingURL: stagingArchive,
                initialCandidate: finalURL,
                preferredURL: requestedDestURL,
                isDirectory: false,
                excluding: localURLs
            )
            // The archive has been moved out; drop the now-empty staging directory (and any
            // leftover zip-internal temp files, if a tool ever leaves one behind).
            try? fm.removeItem(at: stagingDir)
            if let zipTempDir { try? fm.removeItem(at: zipTempDir) }
            return FileURI.fileURL(committed)
        } catch {
            // Tool failure, cancellation or a commit error: discard the whole staging directory
            // (zip's `zi*` temp files, the partial archive and any other debris), leaving the
            // original destination and sources intact.
            try? fm.removeItem(at: stagingDir)
            if let zipTempDir { try? fm.removeItem(at: zipTempDir) }
            throw error
        }
    }

    /// Extracts an archive (`file://.../foo.zip` or `archive://.../foo.zip!/`) into a new folder,
    /// returning the actual destination URI.
    ///
    /// An existing destination (file, symlink, or directory — including an empty one) is never
    /// extracted into or overwritten: the destination is auto-uniqued (`name 2`, ...). Extraction
    /// is staged in a sibling `.<uuid>.folio-extract` directory and atomically committed with an
    /// exclusive rename only after the whole archive succeeded, so a failure or cancellation
    /// leaves the requested destination untouched and no staging debris behind. ZIP archives use
    /// the native reader (honoring the registered filename-encoding override and one
    /// disambiguation plan); ZIP members with an unsupported compression method are validated and
    /// extracted individually at their planned path (never via a whole-archive bsdtar fallback),
    /// while only non-ZIP formats use bsdtar with the same staging discipline. A file with a ZIP
    /// signature that is structurally damaged or uses an unsupported archive feature fails with an
    /// explicit error instead of being silently retried as a non-ZIP archive.
    @discardableResult
    public static func extract(
        archiveURI: FileURI,
        to destinationFolder: FileURI,
        control: ArchiveOperationControl? = nil,
        onProgress: (@Sendable (ArchiveOperationProgress) -> Void)? = nil,
        caseSensitive: Bool? = nil
    ) async throws -> FileURI {
        try Task.checkCancellation()
        try control?.checkpoint()

        let archivePath: String
        if let local = archiveURI.localFileURL {
            archivePath = local.path
        } else if let host = archiveURI.archiveHostPath {
            archivePath = host
        } else {
            throw VFSError.invalidURI(archiveURI.rawValue)
        }

        guard let requestedDestURL = destinationFolder.localFileURL else {
            throw VFSError.invalidURI(destinationFolder.rawValue)
        }

        // Full extraction must obey the same filename-encoding selection as browsing.
        let encodingOverride = ArchiveEncodingRegistry.shared.override(forArchivePath: archivePath)

        // ZIP: probe the native reader and reject encrypted/structurally damaged archives with a
        // clean error *before* creating the destination, its parent or any staging directory. A
        // file with a ZIP signature is never silently re-indexed or re-extracted with bsdtar just
        // because native parsing failed; only an explicit `notZIPArchive` falls back to the
        // generic non-ZIP path.
        var zipReader: ZIPArchiveReader?
        if ZIPArchiveReader.isZIPArchive(atPath: archivePath) {
            do {
                let reader = try ZIPArchiveReader(
                    url: URL(fileURLWithPath: archivePath),
                    encodingOverride: encodingOverride
                )
                // Password-protected archives cannot be extracted natively. Surface a clear
                // error instead of falling back to bsdtar, which would block on a passphrase
                // prompt (and spam "Enter passphrase:" when stdin is closed).
                if reader.entries.contains(where: { $0.isEncrypted && !$0.isAppleDouble }) {
                    throw VFSError.archiveError("不支持的 ZIP 特性：加密压缩包（暂不支持密码保护）")
                }
                zipReader = reader
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as VFSError {
                throw error
            } catch let error as ZIPArchiveError {
                if case .notZIPArchive = error {
                    zipReader = nil
                } else {
                    throw VFSError.archiveError(error.localizedDescription)
                }
            } catch {
                throw VFSError.archiveError(error.localizedDescription)
            }
        }

        let fm = FileManager.default
        let resolvedCaseSensitive = caseSensitive
            ?? ArchiveNaming.volumeSupportsCaseSensitiveNames(for: requestedDestURL)

        // Mixed-method ZIPs: pre-extract only the exotic members (in the order/identity of the
        // reader's entries) before touching the destination. Each payload is validated against the
        // central directory's uncompressed size + CRC32, then the native reader performs the
        // unified encoding/disambiguation plan and extracts every member (native or pre-extracted)
        // into its staging tree. This replaces the old whole-archive `bsdtar -xf` fallback that
        // bypassed both the encoding override and duplicate disambiguation.
        var exoticTempDirectory: URL?
        var preextractedExoticMembers: [Int: URL] = [:]
        defer {
            if let exoticTempDirectory {
                try? fm.removeItem(at: exoticTempDirectory)
            }
        }
        if let reader = zipReader {
            // Precompute raw-name multiplicities exactly once for the whole extraction so each
            // exotic member's ambiguity check is O(1) (never an O(N) scan per member / O(N²)).
            var rawNameDataCounts: [Data: Int] = [:]
            rawNameDataCounts.reserveCapacity(reader.entries.count)
            for entry in reader.entries {
                rawNameDataCounts[entry.rawNameData, default: 0] += 1
            }
            let exoticEntries = reader.entries.filter { entry in
                !entry.isAppleDouble
                    && ArchiveNaming.isSafeExtractionRelativeName(entry.name)
                    && !entry.isDirectory
                    && entry.compressionMethod != 0
                    && entry.compressionMethod != 8
            }
            if !exoticEntries.isEmpty {
                let tempDirectory = fm.temporaryDirectory
                    .appendingPathComponent("FolioExoticExtract-\(UUID().uuidString)", isDirectory: true)
                do {
                    try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
                } catch {
                    throw VFSError.ioError("无法创建外部解压暂存目录：\(error.localizedDescription)")
                }
                exoticTempDirectory = tempDirectory
                for exoticEntry in exoticEntries {
                    try Task.checkCancellation()
                    try control?.checkpoint()
                    let payloadURL = tempDirectory
                        .appendingPathComponent("\(exoticEntry.entryIndex).payload", isDirectory: false)
                    try await ArchiveFileProvider.extractExoticZIPMemberToFile(
                        archivePath: archivePath,
                        reader: reader,
                        entry: exoticEntry,
                        destinationURL: payloadURL,
                        rawNameDataCounts: rawNameDataCounts,
                        control: control
                    )
                    preextractedExoticMembers[exoticEntry.entryIndex] = payloadURL
                }
            }
        }

        let parentDir = requestedDestURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw VFSError.ioError("无法创建解压目标父目录 \(parentDir.path)：\(error.localizedDescription)")
        }

        // Never extract into/overwrite an existing destination, even an empty directory.
        let finalURL = ArchiveNaming.uniqueItemURL(preferred: requestedDestURL, isDirectory: true)
        // The reader's `extractAll` stages in the destination's parent and commits exclusively to
        // the directory we pass; we pass our own sibling staging path and then commit that to the
        // final unique destination. Nothing ever lands on the requested destination before commit.
        let stagingURL = parentDir.appendingPathComponent(
            ".\(UUID().uuidString).folio-extract",
            isDirectory: true
        )

        do {
            if let reader = zipReader {
                do {
                    try reader.extractAll(
                        to: stagingURL,
                        control: control,
                        onProgress: onProgress,
                        caseSensitive: resolvedCaseSensitive,
                        preextractedExoticMembers: preextractedExoticMembers.isEmpty
                            ? nil
                            : preextractedExoticMembers
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as VFSError {
                    throw error
                } catch let error as ZIPArchiveError {
                    // Never retry a real ZIP with bsdtar: CRC/size/deflate/path/IO failures and
                    // malformed member structures are definitive extraction errors.
                    throw VFSError.archiveError(error.localizedDescription)
                } catch {
                    throw VFSError.archiveError(error.localizedDescription)
                }
            }

            if zipReader == nil {
                try? fm.removeItem(at: stagingURL)
                do {
                    try fm.createDirectory(at: stagingURL, withIntermediateDirectories: true)
                } catch {
                    throw VFSError.ioError("无法创建解压暂存目录：\(error.localizedDescription)")
                }
                let res = try await SubprocessRunner.run(
                    executable: "/usr/bin/bsdtar",
                    arguments: ["-xf", archivePath, "-C", stagingURL.path],
                    environment: ArchiveToolEnvironment.clean,
                    timeout: 300,
                    replaceEnvironment: true
                )
                guard res.terminationStatus == 0 else {
                    throw VFSError.archiveError(res.stderrString.isEmpty ? "解压失败" : res.stderrString)
                }
            }

            try Task.checkCancellation()
            try control?.checkpoint()

            let committed = try commitWithUniqueRetry(
                stagingURL: stagingURL,
                initialCandidate: finalURL,
                preferredURL: requestedDestURL,
                isDirectory: true
            )
            return FileURI.fileURL(committed)
        } catch {
            // Any failure or cancellation: discard the staging tree; the requested destination and
            // any pre-existing items were never touched.
            try? fm.removeItem(at: stagingURL)
            throw error
        }
    }

    /// Picks the nearest same-volume ancestor of `destinationParent` that is not inside any
    /// directory source being compressed. Normally this is `destinationParent` itself; it only
    /// moves up for the awkward "compress a folder into a ZIP inside that same folder" case,
    /// keeping the staging directory (and zip's `zi*` temp) out of the archive contents while
    /// staying on the same volume for the atomic rename. If the source is itself a mount/volume
    /// root (so every same-volume ancestor is still inside the source), it stops at the closest
    /// same-volume directory and the caller excludes the staging path from the archive instead.
    private static func stagingParentDirectory(for destinationParent: URL, sources: [URL]) -> URL {
        let fm = FileManager.default
        func canonical(_ url: URL) -> String {
            url.resolvingSymlinksInPath().standardizedFileURL.path
        }
        func deviceID(_ url: URL) -> dev_t? {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            return info.st_dev
        }
        let sourceDirectories: [String] = sources.compactMap { url in
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return nil
            }
            return canonical(url)
        }
        guard !sourceDirectories.isEmpty else { return destinationParent }
        let destinationDevice = deviceID(destinationParent)

        func isInsideSource(_ path: String) -> Bool {
            for source in sourceDirectories {
                if path == source { return true }
                let prefix = source.hasSuffix("/") ? source : source + "/"
                if path.hasPrefix(prefix) { return true }
            }
            return false
        }

        var candidate = destinationParent
        while isInsideSource(canonical(candidate)) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            // Do not walk across a volume boundary: the final exclusive rename must stay on the
            // destination's device. The caller will exclude an in-source staging dir instead.
            if let destinationDevice, let parentDevice = deviceID(parent), parentDevice != destinationDevice {
                break
            }
            candidate = parent
        }
        return candidate
    }

    /// Archive-member prefixes under which an in-source staging directory would appear, for each
    /// source directory that contains it. Empty in the normal case where staging was placed
    /// outside every source. Each returned prefix is relative to the archive root (source
    /// basename + relative path inside that source) and needs a trailing `/` for zip's literal
    /// `-x` directory pattern.
    private static func stagingExclusionMemberPaths(for stagingDir: URL, sources: [URL]) -> [String] {
        let fm = FileManager.default
        func canonical(_ url: URL) -> String {
            url.resolvingSymlinksInPath().standardizedFileURL.path
        }
        let stagingCanonical = canonical(stagingDir)
        var exclusions: [String] = []
        for source in sources {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            let sourceCanonical = canonical(source)
            guard !sourceCanonical.isEmpty, sourceCanonical != "/" else { continue }
            let prefix = sourceCanonical.hasSuffix("/") ? sourceCanonical : sourceCanonical + "/"
            guard stagingCanonical.hasPrefix(prefix) else { continue }
            let relativeInsideSource = String(stagingCanonical.dropFirst(prefix.count))
            guard !relativeInsideSource.isEmpty else { continue }
            let memberPath = source.lastPathComponent + "/" + relativeInsideSource
            if !exclusions.contains(memberPath) {
                exclusions.append(memberPath)
            }
        }
        return exclusions
    }

    /// Atomically commits a staging file/directory to a still-free destination, retrying with the
    /// next unique name when another writer wins the race for the chosen name. Never overwrites.
    private static func commitWithUniqueRetry(
        stagingURL: URL,
        initialCandidate: URL,
        preferredURL: URL,
        isDirectory: Bool,
        excluding: [URL] = []
    ) throws -> URL {
        var candidate = initialCandidate
        var attempts = 0
        while true {
            do {
                try ArchiveNaming.commitStagedItem(at: stagingURL, to: candidate)
                return candidate
            } catch ArchiveNamingError.destinationExists {
                attempts += 1
                guard attempts < 64 else {
                    throw ArchiveNamingError.destinationExists(candidate)
                }
                candidate = ArchiveNaming.uniqueItemURL(
                    preferred: preferredURL,
                    isDirectory: isDirectory,
                    excluding: excluding
                )
            }
        }
    }
}

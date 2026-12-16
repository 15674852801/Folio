import Compression
import CoreFoundation
import Darwin
import Foundation
import Testing
@testable import FolioCore

// MARK: - Archive Audit Regression Tests (Core)
//
// Regression coverage for the ZIP / archive audit items handled by FolioCore:
//   P0-02 compress destination safety      P0-03 extract destination safety
//   P1-01 encoding override                P1-02 duplicate members
//   P1-03 materialized cache integrity     P1-04 single-file error classification
//   P1-05 extraction I/O failures          P1-06 cancellation / pause / progress
//   P1-07 nested & remote archive browsing P2-01 leading/trailing-space names
//   P2-02 `team.zip!` display-path host preference
// plus unit tests for `ArchiveNaming` and `ArchiveOperationControl`.
//
// Fixtures are either raw ZIP bytes built in Swift (legacy GBK names, duplicate names, CRC/size
// corruption, exotic compression, malformed streams) or real files created by `/usr/bin/zip`,
// `/usr/bin/bsdtar` and `/usr/bin/bzip2`. Every test uses its own unique temp directory and
// removes the materialized cache entries / encoding overrides it created, so the suite is
// parallel-safe and leaves no debris in TMPDIR or `FolioArchiveCache`.

// MARK: - Temp Directory

private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("ArchiveAuditRegressionTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try await body(base)
}

// MARK: - Small Concurrency Helpers

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func get() -> T {
        lock.withLock { value }
    }

    func set(_ newValue: T) {
        lock.withLock { value = newValue }
    }
}

/// Polls `condition` until it returns true or the timeout expires. Returns the final condition value.
private func waitUntil(
    timeout: TimeInterval = 5.0,
    interval: UInt64 = 5_000_000,
    _ condition: () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: interval)
    }
    return await condition()
}

// MARK: - Fixture Tool Runner (real macOS tools; clean UTF-8 environment)

private struct ToolResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data

    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

private func fixtureToolEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env.removeValue(forKey: "LC_ALL")
    env.removeValue(forKey: "LC_CTYPE")
    env["LANG"] = "en_US.UTF-8"
    env["LC_CTYPE"] = "UTF-8"
    env["LC_MESSAGES"] = "C"
    env["LC_TIME"] = "C"
    env["LC_COLLATE"] = "C"
    env["LC_NUMERIC"] = "C"
    env["TZ"] = "UTC"
    return env
}

private func runTool(
    _ executable: String,
    _ arguments: [String],
    currentDirectory: URL? = nil,
    stdinData: Data? = nil
) throws -> ToolResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let currentDirectory {
        process.currentDirectoryURL = currentDirectory
    }
    process.environment = fixtureToolEnvironment()

    let outPipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = errPipe
    var inPipe: Pipe?
    if stdinData != nil {
        let pipe = Pipe()
        process.standardInput = pipe
        inPipe = pipe
    } else {
        process.standardInput = FileHandle.nullDevice
    }

    try process.run()
    if let stdinData, let inPipe {
        inPipe.fileHandleForWriting.write(stdinData)
        try? inPipe.fileHandleForWriting.close()
    }
    let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
    let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ToolResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
}

// MARK: - GBK Fixture Encoding

private func gbkBytes(_ string: String) throws -> Data {
    let encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )
    guard let data = string.data(using: encoding, allowLossyConversion: false),
          String(data: data, encoding: encoding) == string else {
        throw ZIPFixtureError.message("Unable to GBK-encode fixture name: \(string)")
    }
    return data
}

// MARK: - Raw ZIP Fixture Builder
//
// Supports: arbitrary raw name bytes (GBK with bit 11 clear), store/deflate/bzip2, CRC and
// declared-size overrides, pre-compressed payloads (exotic method 12), directories, duplicates,
// and UTF-8 flag control. `dataOffsets`/`compressedSizes` let tests corrupt a specific entry's
// compressed payload byte-exactly.

private struct RawZIPEntry {
    enum Method: UInt16 {
        case store = 0
        case deflate = 8
        case bzip2 = 12
        case lzma = 14
    }

    var nameBytes: Data
    var content: Data
    var method: Method
    var utf8Flag: Bool
    var isDirectory: Bool
    var crcOverride: UInt32?
    var uncompressedSizeOverride: Int64?
    var compressedOverride: Data?
}

private func zipEntry(
    _ name: String,
    _ content: String = "",
    contentData: Data? = nil,
    rawNameBytes: Data? = nil,
    method: RawZIPEntry.Method = .store,
    utf8Flag: Bool = true,
    isDirectory: Bool = false,
    crcOverride: UInt32? = nil,
    uncompressedSizeOverride: Int64? = nil,
    compressedOverride: Data? = nil
) -> RawZIPEntry {
    RawZIPEntry(
        nameBytes: rawNameBytes ?? Data(name.utf8),
        content: contentData ?? Data(content.utf8),
        method: method,
        utf8Flag: utf8Flag,
        isDirectory: isDirectory,
        crcOverride: crcOverride,
        uncompressedSizeOverride: uncompressedSizeOverride,
        compressedOverride: compressedOverride
    )
}

private struct BuiltZIP {
    let data: Data
    let dataOffsets: [Int]
    let compressedSizes: [Int]
}

private enum ZIPFixtureError: Error {
    case message(String)
}

private func appendLE16(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
}

private func appendLE32(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}

private enum ZIPFixture {
    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var crc = UInt32(index)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// Raw DEFLATE (RFC 1951) via Apple's Compression framework (`COMPRESSION_ZLIB` is raw deflate).
    static func rawDeflate(_ input: Data) throws -> Data {
        if input.isEmpty { return Data([0x03, 0x00]) }
        let capacity = max(input.count * 2 + 64, 128)
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destination.deallocate() }
        let written = input.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(destination, capacity, base, input.count, nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else {
            throw ZIPFixtureError.message("Compression framework raw deflate failed")
        }
        return Data(bytes: destination, count: written)
    }

    /// Builds a complete non-ZIP64 archive: local headers + central directory + EOCD.
    /// Deterministic (fixed DOS timestamp); no extra fields, no data descriptors.
    static func build(_ entries: [RawZIPEntry]) throws -> BuiltZIP {
        guard entries.count <= Int(UInt16.max) else {
            throw ZIPFixtureError.message("too many entries for a non-ZIP64 fixture")
        }
        let dosTime: UInt16 = 0x6000 // 12:00:00
        let dosDate: UInt16 = 0x5822 // 2024-01-02

        var local = Data()
        var central = Data()
        var dataOffsets: [Int] = []
        var compressedSizes: [Int] = []
        dataOffsets.reserveCapacity(entries.count)
        compressedSizes.reserveCapacity(entries.count)

        for entry in entries {
            let name = entry.nameBytes
            if entry.isDirectory {
                guard name.last == 0x2F else {
                    throw ZIPFixtureError.message("directory entry name must end with '/'")
                }
                guard entry.content.isEmpty else {
                    throw ZIPFixtureError.message("directory entry must not carry content")
                }
            }

            let crc = entry.crcOverride ?? crc32(entry.content)
            let methodRaw: UInt16
            let compressed: Data
            switch entry.method {
            case .store:
                methodRaw = 0
                compressed = entry.compressedOverride ?? entry.content
            case .deflate:
                methodRaw = 8
                if let override = entry.compressedOverride {
                    compressed = override
                } else {
                    compressed = try rawDeflate(entry.content)
                }
            case .bzip2:
                methodRaw = 12
                compressed = entry.compressedOverride ?? Data()
            case .lzma:
                methodRaw = 14
                compressed = entry.compressedOverride ?? Data()
            }
            let uncompressed = entry.uncompressedSizeOverride ?? Int64(entry.content.count)
            let flags: UInt16 = entry.utf8Flag ? 0x0800 : 0
            let localOffset = UInt32(local.count)
            let dataOffset = local.count + 30 + name.count
            dataOffsets.append(dataOffset)
            compressedSizes.append(compressed.count)

            // Local file header (30 bytes + name + data).
            appendLE32(0x0403_4B50, to: &local)
            appendLE16(20, to: &local) // version needed
            appendLE16(flags, to: &local)
            appendLE16(methodRaw, to: &local)
            appendLE16(dosTime, to: &local)
            appendLE16(dosDate, to: &local)
            appendLE32(crc, to: &local)
            appendLE32(UInt32(compressed.count), to: &local)
            appendLE32(UInt32(uncompressed), to: &local)
            appendLE16(UInt16(name.count), to: &local)
            appendLE16(0, to: &local) // extra length
            local.append(name)
            local.append(compressed)

            // Central directory header (46 bytes + name).
            appendLE32(0x0201_4B50, to: &central)
            appendLE16(0x031E, to: &central) // made by: UNIX, v3.0
            appendLE16(20, to: &central) // version needed
            appendLE16(flags, to: &central)
            appendLE16(methodRaw, to: &central)
            appendLE16(dosTime, to: &central)
            appendLE16(dosDate, to: &central)
            appendLE32(crc, to: &central)
            appendLE32(UInt32(compressed.count), to: &central)
            appendLE32(UInt32(uncompressed), to: &central)
            appendLE16(UInt16(name.count), to: &central)
            appendLE16(0, to: &central) // extra length
            appendLE16(0, to: &central) // comment length
            appendLE16(0, to: &central) // disk number start
            appendLE16(0, to: &central) // internal attributes
            let unixMode: UInt32 = entry.isDirectory ? 0o040755 : 0o100644
            let externalAttributes: UInt32 = (unixMode << 16) | (entry.isDirectory ? 0x10 : 0)
            appendLE32(externalAttributes, to: &central)
            appendLE32(localOffset, to: &central)
            central.append(name)
        }

        var archive = Data()
        archive.append(local)
        let centralOffset = UInt32(archive.count)
        archive.append(central)

        // End of central directory record (22 bytes, no comment).
        appendLE32(0x0605_4B50, to: &archive)
        appendLE16(0, to: &archive)
        appendLE16(0, to: &archive)
        appendLE16(UInt16(entries.count), to: &archive)
        appendLE16(UInt16(entries.count), to: &archive)
        appendLE32(UInt32(central.count), to: &archive)
        appendLE32(centralOffset, to: &archive)
        appendLE16(0, to: &archive)

        return BuiltZIP(data: archive, dataOffsets: dataOffsets, compressedSizes: compressedSizes)
    }
}

@discardableResult
private func writeZIP(_ entries: [RawZIPEntry], to url: URL) throws -> URL {
    let built = try ZIPFixture.build(entries)
    try built.data.write(to: url, options: .atomic)
    return url
}

// MARK: - Filesystem / Stream / Cache Helpers

private func siblingEntries(in directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

/// Any hidden staging file/directory left behind by archive operations (`.<uuid>.folio-extract`
/// or `.folio-compress-<uuid>.zip`).
private func stagingLeftovers(in directory: URL) -> [String] {
    siblingEntries(in: directory).filter { $0.contains(".folio-extract") || $0.contains(".folio-compress") }
}

private func readAll(_ stream: any FileReadStream, chunkSize: Int = 64 * 1024) async throws -> Data {
    var data = Data()
    while true {
        try Task.checkCancellation()
        let chunk = try await stream.read(maxLength: chunkSize)
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    try await stream.close()
    return data
}

private func itemsByName(_ items: [FileItem]) -> [String: FileItem] {
    Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
}

private func cacheDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("FolioArchiveCache", isDirectory: true)
}

private func cacheMetadataURL(forMaterializedURL url: URL) -> URL {
    // Cache file name is "<64-hex-key>-<safe-name>"; the sidecar is "<64-hex-key>.folio-cache-meta".
    let key = String(url.lastPathComponent.prefix(64))
    return cacheDirectory().appendingPathComponent("\(key)\(ArchiveMaterializedCache.metadataSuffix)")
}

/// Removes the cache data file and its sidecar for each URL returned by `materializeToLocalTemp`.
private func removeCacheArtifacts(forMaterializedURLs urls: [URL]) {
    let fm = FileManager.default
    let dir = cacheDirectory()
    for url in urls {
        let key = String(url.lastPathComponent.prefix(64))
        try? fm.removeItem(at: url)
        try? fm.removeItem(at: dir.appendingPathComponent("\(key)\(ArchiveMaterializedCache.metadataSuffix)"))
    }
}

/// Returns true if a materialized cache entry (data file or sidecar) exists for `entryPath` in the
/// given archive, trying both the explicit entry-index and legacy no-index cache-key shapes.
private func cacheArtifactExists(archivePath: String, entryPath: String) -> Bool {
    guard let stamp = ArchiveFileStamp.read(atPath: archivePath) else { return false }
    let fm = FileManager.default
    let dir = cacheDirectory()
    let safeName = ArchiveCacheKey.safeCacheFileName(for: entryPath)
    for entryIndex in [nil, 0] as [Int?] {
        let key = ArchiveCacheKey.hash(
            archivePath: archivePath,
            stamp: stamp,
            entryPath: entryPath,
            encodingOverride: .auto,
            entryIndex: entryIndex
        )
        if fm.fileExists(atPath: dir.appendingPathComponent("\(key)-\(safeName)").path) { return true }
        if fm.fileExists(atPath: dir.appendingPathComponent("\(key)\(ArchiveMaterializedCache.metadataSuffix)").path) { return true }
    }
    return false
}

private func cacheNames(containing marker: String) -> [String] {
    let dir = cacheDirectory()
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names
        .filter { $0.contains(marker) && !$0.hasSuffix(ArchiveMaterializedCache.metadataSuffix) }
        .sorted()
}

/// Removes any cache data file whose name contains `marker`, plus its sidecar.
private func removeCacheEntries(containing marker: String) {
    let fm = FileManager.default
    let dir = cacheDirectory()
    let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
    let dataNames = names.filter { $0.contains(marker) && !$0.hasSuffix(ArchiveMaterializedCache.metadataSuffix) }
    let keys = Set(dataNames.map { String($0.prefix(64)) })
    for name in dataNames {
        try? fm.removeItem(at: dir.appendingPathComponent(name))
    }
    for name in names where name.hasSuffix(ArchiveMaterializedCache.metadataSuffix) {
        if keys.contains(String(name.prefix(64))) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}

/// Removes cache data files created after `before` whose names end with `suffix`, plus sidecars.
private func removeNewCacheEntries(addedSince before: Set<String>, suffix: String) {
    let fm = FileManager.default
    let dir = cacheDirectory()
    let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
    let newNames = Set(names).subtracting(before)
    let dataNames = newNames.filter { !$0.hasSuffix(ArchiveMaterializedCache.metadataSuffix) && $0.hasSuffix(suffix) }
    let keys = Set(dataNames.map { String($0.prefix(64)) })
    for name in dataNames {
        try? fm.removeItem(at: dir.appendingPathComponent(name))
    }
    for name in newNames where name.hasSuffix(ArchiveMaterializedCache.metadataSuffix) {
        if keys.contains(String(name.prefix(64))) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}

private func currentCacheNames() -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: cacheDirectory().path)) ?? [])
}

/// Extracts the inner message of `VFSError.archiveError`; returns nil for any other error kind.
private func archiveErrorMessage(_ error: Error?) -> String? {
    guard let error, let vfs = error as? VFSError, case .archiveError(let message) = vfs else { return nil }
    return message
}

private func realPath(_ path: String) -> String {
    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
}

/// Tiled 64 KiB random block: the DEFLATE window is 32 KiB, so a 64 KiB period cannot be
/// back-referenced and `/usr/bin/zip` stays slow enough (~2 s for 16 MiB) to cancel mid-run.
private func incompressibleData(byteCount: Int) -> Data {
    let blockSize = 64 * 1024
    var block = Data(count: blockSize)
    block.withUnsafeMutableBytes { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        var generator = SystemRandomNumberGenerator()
        for index in 0..<blockSize {
            bytes[index] = UInt8.random(in: 0...255, using: &generator)
        }
    }
    var data = Data(capacity: byteCount)
    while data.count < byteCount {
        let remaining = byteCount - data.count
        data.append(contentsOf: block.prefix(min(remaining, blockSize)))
    }
    return data
}

// MARK: - Pause / Cancel Extraction Probe

/// Drives one cooperative extraction: pauses inside the progress callback at `pauseAtEntry`,
/// records whether it was paused/finished and the final outcome string ("ok" / "cancelled" / "error:…").
private final class ExtractionProbe: @unchecked Sendable {
    let control = ArchiveOperationControl()
    let pauseAtEntry: Int
    private let paused = LockedBox<Bool>(false)
    private let finished = LockedBox<Bool>(false)
    private let outcome = LockedBox<String>("pending")
    private let actual = LockedBox<URL?>(nil)

    init(pauseAtEntry: Int = 1) {
        self.pauseAtEntry = pauseAtEntry
    }

    var isPaused: Bool { paused.get() }
    var isFinished: Bool { finished.get() }
    var result: String { outcome.get() }
    var actualURL: URL? { actual.get() }

    func record(progress: ArchiveOperationProgress) {
        if progress.completedEntries == pauseAtEntry {
            control.pause()
            paused.set(true)
        }
    }

    func finish(_ result: String, actualURL: URL? = nil) {
        if let actualURL { actual.set(actualURL) }
        outcome.set(result)
        finished.set(true)
    }
}

private func startReaderExtraction(
    reader: ZIPArchiveReader,
    destination: URL,
    probe: ExtractionProbe
) -> Task<Void, Never> {
    Task {
        do {
            try reader.extractAll(to: destination, control: probe.control) { progress in
                probe.record(progress: progress)
            }
            probe.finish("ok")
        } catch is CancellationError {
            probe.finish("cancelled")
        } catch {
            probe.finish("error:\(error)")
        }
    }
}

private func startUtilityExtraction(
    archiveURI: FileURI,
    destination: URL,
    probe: ExtractionProbe
) -> Task<Void, Never> {
    Task {
        do {
            let actual = try await ArchiveUtility.extract(
                archiveURI: archiveURI,
                to: FileURI.fileURL(destination),
                control: probe.control,
                onProgress: { progress in probe.record(progress: progress) }
            )
            probe.finish("ok", actualURL: actual.localFileURL)
        } catch is CancellationError {
            probe.finish("cancelled")
        } catch {
            probe.finish("error:\(error)")
        }
    }
}

/// Builds a multi-entry ZIP with deterministic entries `entry-000.txt` ... and returns the expected
/// contents keyed by entry name.
@discardableResult
private func makeMultiEntryZIP(
    at url: URL,
    prefix: String,
    count: Int,
    bytesPerEntry: Int
) throws -> [String: Data] {
    var entries: [RawZIPEntry] = []
    var expected: [String: Data] = [:]
    for index in 0..<count {
        let name = String(format: "entry-%03d.txt", index)
        let payload = Data("\(prefix)-\(index)-".utf8)
            + Data(repeating: UInt8(0x41 + (index % 26)), count: bytesPerEntry)
        entries.append(zipEntry(name, contentData: payload, utf8Flag: true))
        expected[name] = payload
    }
    try writeZIP(entries, to: url)
    return expected
}

// MARK: - Audit Regression Suite

@Suite("Archive Audit Regression (Core)")
struct ArchiveAuditRegressionTests {

    // MARK: - P0-02: compress destination safety

    @Test("P0-02: compress preserves an existing target ZIP and returns the unique `name 2.zip` it wrote")
    func p0_02_compressPreservesExistingZIPAndReturnsUniqueDestination() async throws {
        try await withTempDirectory { base in
            let work = base.appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let source = work.appendingPathComponent("报告.txt")
            let sourceData = Data("new report content\n".utf8)
            try sourceData.write(to: source)
            let existing = work.appendingPathComponent("归档.zip")
            let oldBytes = try ZIPFixture.build([zipEntry("old.txt", "OLD CONTENT", utf8Flag: true)]).data
            try oldBytes.write(to: existing)

            let actual = try await ArchiveUtility.compress(
                uris: [FileURI.fileURL(source)],
                to: FileURI.fileURL(existing)
            )
            let actualURL = try #require(actual.localFileURL)
            #expect(actualURL.standardizedFileURL.path == work.appendingPathComponent("归档 2.zip").standardizedFileURL.path,
                    "existing `归档.zip` must yield `归档 2.zip`, got \(actualURL.path)")
            #expect(try Data(contentsOf: existing) == oldBytes, "existing target ZIP must never be modified")
            #expect(try Data(contentsOf: source) == sourceData, "source must remain intact")

            let reader = try ZIPArchiveReader(url: actualURL)
            #expect(reader.entries.map(\.normalizedPath) == ["报告.txt"])
            let entry = try #require(reader.entries.first)
            #expect(try reader.readEntry(entry) == sourceData)

            #expect(stagingLeftovers(in: work).isEmpty, "no .folio-compress staging may remain: \(siblingEntries(in: work))")
            #expect(Set(siblingEntries(in: work)) == ["报告.txt", "归档.zip", "归档 2.zip"])
        }
    }

    @Test("P0-02: compress preserves an existing same-name folder and never turns it into a ZIP")
    func p0_02_compressPreservesExistingSameNameFolder() async throws {
        try await withTempDirectory { base in
            let work = base.appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let source = work.appendingPathComponent("notes.txt")
            try Data("notes content\n".utf8).write(to: source)

            // A folder whose name collides with the requested archive destination.
            let folder = work.appendingPathComponent("notes.zip", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let keep = folder.appendingPathComponent("keep.txt")
            try Data("keep me".utf8).write(to: keep)

            let actual = try await ArchiveUtility.compress(
                uris: [FileURI.fileURL(source)],
                to: FileURI.fileURL(folder)
            )
            let actualURL = try #require(actual.localFileURL)
            #expect(actualURL.standardizedFileURL.path == work.appendingPathComponent("notes 2.zip").standardizedFileURL.path)

            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue,
                    "the existing folder must still exist as a folder")
            #expect(try Data(contentsOf: keep) == Data("keep me".utf8))

            let reader = try ZIPArchiveReader(url: actualURL)
            #expect(reader.entries.map(\.normalizedPath) == ["notes.txt"])
            #expect(stagingLeftovers(in: work).isEmpty)
        }
    }

    @Test("P0-02: multi-select containing the target archive compresses to `归档 2.zip` and keeps the source archive intact")
    func p0_02_compressMultiSelectIncludingSourceArchive() async throws {
        try await withTempDirectory { base in
            let work = base.appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let sourceArchive = work.appendingPathComponent("归档.zip")
            let sourceArchiveBytes = try ZIPFixture.build([zipEntry("old.txt", "OLD", utf8Flag: true)]).data
            try sourceArchiveBytes.write(to: sourceArchive)
            let a = work.appendingPathComponent("a.txt")
            let b = work.appendingPathComponent("b.txt")
            try Data("alpha".utf8).write(to: a)
            try Data("beta".utf8).write(to: b)

            let actual = try await ArchiveUtility.compress(
                uris: [FileURI.fileURL(sourceArchive), FileURI.fileURL(a), FileURI.fileURL(b)],
                to: FileURI.fileURL(sourceArchive)
            )
            let actualURL = try #require(actual.localFileURL)
            #expect(actualURL.standardizedFileURL.path == work.appendingPathComponent("归档 2.zip").standardizedFileURL.path)
            #expect(try Data(contentsOf: sourceArchive) == sourceArchiveBytes,
                    "the source archive itself must be untouched")

            let reader = try ZIPArchiveReader(url: actualURL)
            let names = reader.entries.map(\.normalizedPath)
            #expect(Set(names) == ["归档.zip", "a.txt", "b.txt"], "unexpected members: \(names)")
            let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.normalizedPath, $0) })
            let archiveEntry = try #require(byName["归档.zip"])
            #expect(try reader.readEntry(archiveEntry) == sourceArchiveBytes, "the old archive must be stored verbatim")
            let aEntry = try #require(byName["a.txt"])
            let bEntry = try #require(byName["b.txt"])
            #expect(try reader.readEntry(aEntry) == Data("alpha".utf8))
            #expect(try reader.readEntry(bEntry) == Data("beta".utf8))
            #expect(stagingLeftovers(in: work).isEmpty)
        }
    }

    @Test("P0-02: compress tool failure throws, leaves the existing target untouched and removes staging")
    func p0_02_compressToolFailureLeavesExistingTargetUntouched() async throws {
        try await withTempDirectory { base in
            let work = base.appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let existing = work.appendingPathComponent("target.zip")
            let oldBytes = try ZIPFixture.build([zipEntry("old.txt", "OLD", utf8Flag: true)]).data
            try oldBytes.write(to: existing)
            let missing = work.appendingPathComponent("missing.txt")

            var thrown: Error?
            do {
                _ = try await ArchiveUtility.compress(
                    uris: [FileURI.fileURL(missing)],
                    to: FileURI.fileURL(existing)
                )
            } catch {
                thrown = error
            }
            #expect(thrown != nil, "compressing a missing source must throw, never report success")
            #expect(try Data(contentsOf: existing) == oldBytes, "existing target must be unchanged")
            #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("target 2.zip").path),
                    "no unique destination may be left behind on failure")
            #expect(stagingLeftovers(in: work).isEmpty, "no .folio-compress staging may remain: \(siblingEntries(in: work))")
            #expect(Set(siblingEntries(in: work)) == ["target.zip"])
        }
    }

    @Test("P0-02: cancellation (pre-cancelled Task or cancelled control) throws and leaves the existing target untouched")
    func p0_02_compressPreCancelledLeavesExistingTargetUntouched() async throws {
        try await withTempDirectory { base in
            let work = base.appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let source = work.appendingPathComponent("payload.txt")
            try Data("payload".utf8).write(to: source)
            let existing = work.appendingPathComponent("target.zip")
            let oldBytes = try ZIPFixture.build([zipEntry("old.txt", "OLD", utf8Flag: true)]).data
            try oldBytes.write(to: existing)

            // 1. A Task cancelled before ArchiveUtility.compress is entered.
            let gate = AsyncGate()
            let task = Task {
                await gate.wait()
                return try await ArchiveUtility.compress(
                    uris: [FileURI.fileURL(source)],
                    to: FileURI.fileURL(existing)
                )
            }
            task.cancel()
            await gate.fire()
            var taskCancelled = false
            var otherError: Error?
            do {
                _ = try await task.value
            } catch is CancellationError {
                taskCancelled = true
            } catch {
                otherError = error
            }
            #expect(taskCancelled, "pre-cancelled Task must throw CancellationError, got \(String(describing: otherError))")

            // 2. A pre-cancelled ArchiveOperationControl.
            let control = ArchiveOperationControl()
            control.cancel()
            var controlCancelled = false
            var controlError: Error?
            do {
                _ = try await ArchiveUtility.compress(
                    uris: [FileURI.fileURL(source)],
                    to: FileURI.fileURL(existing),
                    control: control
                )
            } catch is CancellationError {
                controlCancelled = true
            } catch {
                controlError = error
            }
            #expect(controlCancelled, "cancelled control must throw CancellationError, got \(String(describing: controlError))")

            #expect(try Data(contentsOf: existing) == oldBytes, "existing target must be unchanged after cancellation")
            #expect(try Data(contentsOf: source) == Data("payload".utf8))
            #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("target 2.zip").path))
            #expect(stagingLeftovers(in: work).isEmpty, "no .folio-compress staging may remain: \(siblingEntries(in: work))")
            #expect(Set(siblingEntries(in: work)) == ["payload.txt", "target.zip"])
        }
    }

    @Test("P0-02: cancelling a running compress (Task.cancel) throws, terminates zip and cleans staging")
    func p0_02_compressMidRunTaskCancellationCleansStaging() async throws {
        try await withTempDirectory { base in
            let work = base.appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let source = work.appendingPathComponent("archive-audit-big.bin")
            // 64 MiB of incompressible data: `zip` then runs for ~2 s, leaving a wide, load-proof
            // window between the staging dir appearing and the archive being committed.
            let bigData = incompressibleData(byteCount: 64 * 1024 * 1024)
            try bigData.write(to: source)
            let existing = work.appendingPathComponent("target.zip")
            let oldBytes = try ZIPFixture.build([zipEntry("old.txt", "OLD", utf8Flag: true)]).data
            try oldBytes.write(to: existing)

            // Snapshot the directory *before* starting the task: compress creates a hidden staging
            // directory `.folio-compress-<uuid>/` (holding `archive.zip`, with zip's `zi*` temp
            // directed inside it) before launching zip, so any new top-level entry proves the
            // operation is mid-run and has not committed yet.
            let baselineEntries = Set(siblingEntries(in: work))
            #expect(baselineEntries == ["archive-audit-big.bin", "target.zip"])
            let task = Task {
                try await ArchiveUtility.compress(
                    uris: [FileURI.fileURL(source)],
                    to: FileURI.fileURL(existing)
                )
            }
            // Wait specifically for the hidden `.folio-compress-<uuid>/` staging directory (never
            // for a committed `target 2.zip`), polling at 1 ms so the cancel lands while zip runs.
            let sawStaging = await waitUntil(timeout: 15, interval: 1_000_000) {
                siblingEntries(in: work).contains { $0.hasPrefix(".folio-compress-") }
            }
            #expect(sawStaging, "compress must create its hidden .folio-compress-<uuid>/ staging dir before launching zip")
            let stagingStillPresent = siblingEntries(in: work).contains { $0.hasPrefix(".folio-compress-") }
            #expect(stagingStillPresent, "staging dir must still exist when cancellation is requested (zip should still be running)")
            task.cancel()

            var cancelled = false
            var otherError: Error?
            do {
                _ = try await task.value
            } catch is CancellationError {
                cancelled = true
            } catch {
                otherError = error
            }
            #expect(cancelled, "mid-run cancellation must throw CancellationError, got \(String(describing: otherError))")
            #expect(try Data(contentsOf: existing) == oldBytes, "existing target must be unchanged")
            #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("target 2.zip").path),
                    "no unique destination may be committed after cancellation")
            #expect(stagingLeftovers(in: work).isEmpty, "staging must be removed: \(siblingEntries(in: work))")
            #expect(Set(siblingEntries(in: work)) == baselineEntries,
                    "only the source and existing target may remain (no temp/staging debris): \(siblingEntries(in: work))")
            #expect(try Data(contentsOf: source) == bigData, "the source file must be intact")
        }
    }

    // MARK: - P0-03: extract destination safety

    @Test("P0-03: extract preserves an existing target directory, returns `dir 2`, and writes the new tree there")
    func p0_03_extractPreservesExistingDirectoryAndWritesUniqueTree() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("payload.zip")
            try writeZIP([
                zipEntry("doc.txt", "from archive", utf8Flag: true),
                zipEntry("sub/extra.txt", "extra", utf8Flag: true)
            ], to: zipURL)
            let out = base.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let edited = out.appendingPathComponent("doc.txt")
            try Data("edited by user".utf8).write(to: edited)

            let actual = try await ArchiveUtility.extract(
                archiveURI: FileURI.fileURL(zipURL),
                to: FileURI.fileURL(out)
            )
            let actualURL = try #require(actual.localFileURL)
            #expect(actualURL.standardizedFileURL.path == base.appendingPathComponent("out 2").standardizedFileURL.path,
                    "existing `out` must yield `out 2`, got \(actualURL.path)")
            #expect(try Data(contentsOf: edited) == Data("edited by user".utf8),
                    "the pre-existing target directory must not be modified")
            #expect(Set(siblingEntries(in: out)) == ["doc.txt"])

            #expect(try Data(contentsOf: actualURL.appendingPathComponent("doc.txt")) == Data("from archive".utf8))
            #expect(try Data(contentsOf: actualURL.appendingPathComponent("sub/extra.txt")) == Data("extra".utf8))
            #expect(stagingLeftovers(in: base).isEmpty, "no .folio-extract staging may remain: \(siblingEntries(in: base))")
            #expect(Set(siblingEntries(in: base)) == ["payload.zip", "out", "out 2"])
        }
    }

    @Test("P0-03: a CRC-failing multi-entry ZIP throws and leaves the existing target directory untouched with no debris")
    func p0_03_extractCRCFailureLeavesExistingTargetUntouched() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("bad.zip")
            try writeZIP([
                zipEntry("good.txt", "good content", utf8Flag: true),
                zipEntry("bad.txt", "bad content", utf8Flag: true, crcOverride: 0xDEAD_BEEF)
            ], to: zipURL)
            let out = base.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let doc = out.appendingPathComponent("doc.txt")
            try Data("precious user document".utf8).write(to: doc)

            var thrown: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            } catch {
                thrown = error
            }
            let message = try #require(archiveErrorMessage(thrown),
                                       "extract must throw VFSError.archiveError, got \(String(describing: thrown))")
            #expect(message.contains("CRC"), "CRC failure must be reported as CRC, got: \(message)")
            #expect(try Data(contentsOf: doc) == Data("precious user document".utf8),
                    "pre-existing target directory/doc must be untouched")
            #expect(Set(siblingEntries(in: out)) == ["doc.txt"])
            #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("out 2").path),
                    "no new destination directory may be left behind")
            #expect(stagingLeftovers(in: base).isEmpty, "no staging may remain: \(siblingEntries(in: base))")
            #expect(Set(siblingEntries(in: base)) == ["bad.zip", "out"])
        }
    }

    @Test("P0-03: a real write failure (read-only parent) throws, keeps the existing target untouched and cleans staging")
    func p0_03_extractWriteFailureInReadOnlyParent() async throws {
        guard geteuid() != 0 else { return } // root bypasses POSIX directory permissions
        try await withTempDirectory { base in
            let fm = FileManager.default
            let ro = base.appendingPathComponent("ro", isDirectory: true)
            try fm.createDirectory(at: ro, withIntermediateDirectories: true)
            let existing = ro.appendingPathComponent("existing", isDirectory: true)
            try fm.createDirectory(at: existing, withIntermediateDirectories: true)
            let doc = existing.appendingPathComponent("doc.txt")
            try Data("original-doc".utf8).write(to: doc)
            let zipURL = base.appendingPathComponent("payload.zip")
            try writeZIP([zipEntry("doc.txt", "from archive", utf8Flag: true), zipEntry("other.txt", "other", utf8Flag: true)], to: zipURL)

            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ro.path) }

            var thrown: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(existing))
            } catch {
                thrown = error
            }
            #expect(thrown != nil, "a read-only parent must make extraction throw, never report success")
            #expect(try Data(contentsOf: doc) == Data("original-doc".utf8), "existing target must be untouched")
            #expect(!fm.fileExists(atPath: ro.appendingPathComponent("existing 2").path),
                    "no unique destination may be created in a read-only parent")
            #expect(siblingEntries(in: ro) == ["existing"], "no staging/partial output may remain: \(siblingEntries(in: ro))")
            #expect(stagingLeftovers(in: ro).isEmpty)
        }
    }

    @Test("P0-03: ZIPArchiveReader.extractAll refuses a non-empty destination and replaces an empty one only on success")
    func p0_03_readerExtractAllRefusesNonEmptyDirectoryAndReplacesEmptyOnlyOnSuccess() async throws {
        try await withTempDirectory { base in
            let fm = FileManager.default
            let zipURL = base.appendingPathComponent("good.zip")
            try writeZIP([
                zipEntry("a.txt", "alpha", utf8Flag: true),
                zipEntry("b.txt", "beta", utf8Flag: true)
            ], to: zipURL)
            let reader = try ZIPArchiveReader(url: zipURL)

            // 1. Existing non-empty destination: throws, leaves every existing item untouched, no staging.
            let nonEmpty = base.appendingPathComponent("non-empty", isDirectory: true)
            try fm.createDirectory(at: nonEmpty, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: nonEmpty.appendingPathComponent("keep.txt"))
            var nonEmptyError: Error?
            do {
                try reader.extractAll(to: nonEmpty)
            } catch {
                nonEmptyError = error
            }
            #expect(nonEmptyError is ZIPArchiveError, "expected ZIPArchiveError, got \(String(describing: nonEmptyError))")
            #expect(Set(siblingEntries(in: nonEmpty)) == ["keep.txt"], "non-empty destination must be untouched")
            #expect(try Data(contentsOf: nonEmpty.appendingPathComponent("keep.txt")) == Data("keep".utf8))
            #expect(stagingLeftovers(in: base).isEmpty, "no staging may remain: \(siblingEntries(in: base))")

            // 2. Existing empty destination: allowed, replaced only after full extraction succeeds.
            let emptyOut = base.appendingPathComponent("empty-out", isDirectory: true)
            try fm.createDirectory(at: emptyOut, withIntermediateDirectories: true)
            try reader.extractAll(to: emptyOut)
            #expect(Set(siblingEntries(in: emptyOut)) == ["a.txt", "b.txt"])
            #expect(try Data(contentsOf: emptyOut.appendingPathComponent("a.txt")) == Data("alpha".utf8))
            #expect(try Data(contentsOf: emptyOut.appendingPathComponent("b.txt")) == Data("beta".utf8))
            #expect(stagingLeftovers(in: base).isEmpty)

            // 3. Failure with an existing empty destination: the empty directory stays as it was.
            let badURL = base.appendingPathComponent("bad.zip")
            try writeZIP([
                zipEntry("bad.txt", "bad", utf8Flag: true, crcOverride: 0x1234_5678)
            ], to: badURL)
            let badReader = try ZIPArchiveReader(url: badURL)
            let emptyOut2 = base.appendingPathComponent("empty-out-2", isDirectory: true)
            try fm.createDirectory(at: emptyOut2, withIntermediateDirectories: true)
            var failure: Error?
            do {
                try badReader.extractAll(to: emptyOut2)
            } catch {
                failure = error
            }
            #expect(failure is ZIPArchiveError, "expected ZIPArchiveError, got \(String(describing: failure))")
            #expect(fm.fileExists(atPath: emptyOut2.path), "failed extraction must not delete the existing empty directory")
            #expect(try fm.contentsOfDirectory(atPath: emptyOut2.path).isEmpty, "existing empty directory must remain empty")
            #expect(stagingLeftovers(in: base).isEmpty, "no staging may remain: \(siblingEntries(in: base))")
        }
    }

    // MARK: - P1-01: filename-encoding override

    @Test("P1-01: GBK encoding override restores 路.txt / 目录.txt across listing, metadata, streams, copy and extraction")
    func p1_01_encodingOverrideRestoresGBKNamesAcrossProviderAndVFS() async throws {
        // Fixture premise: both GBK names are ALSO valid UTF-8, which is why auto mode misreads them.
        #expect(try gbkBytes("路.txt") == Data([0xC2, 0xB7, 0x2E, 0x74, 0x78, 0x74]))
        #expect(String(data: try gbkBytes("路.txt"), encoding: .utf8) == "·.txt")
        #expect(try gbkBytes("目录.txt") == Data([0xC4, 0xBF, 0xC2, 0xBC, 0x2E, 0x74, 0x78, 0x74]))
        #expect(String(data: try gbkBytes("目录.txt"), encoding: .utf8) == "Ŀ¼.txt")

        try await withTempDirectory { base in
            let luZip = base.appendingPathComponent("lu.zip")
            try writeZIP([
                zipEntry("路.txt", "road-content", rawNameBytes: try gbkBytes("路.txt"), utf8Flag: false)
            ], to: luZip)
            let muluZip = base.appendingPathComponent("mulu.zip")
            try writeZIP([
                zipEntry("目录.txt", "dir-content", rawNameBytes: try gbkBytes("目录.txt"), utf8Flag: false)
            ], to: muluZip)

            let router = VFSRouter(registerDefaults: true)
            let provider = try #require(try router.provider(for: .archive) as? ArchiveFileProvider)
            let luRoot = FileURI.archive(filePath: luZip.path, innerPath: "")
            let muluRoot = FileURI.archive(filePath: muluZip.path, innerPath: "")
            var cacheURLs: [URL] = []
            defer {
                router.setArchiveEncodingOverride(.auto, for: luRoot)
                router.setArchiveEncodingOverride(.auto, for: muluRoot)
                ArchiveEncodingRegistry.shared.removeOverride(forArchivePath: luZip.path)
                ArchiveEncodingRegistry.shared.removeOverride(forArchivePath: muluZip.path)
                removeCacheArtifacts(forMaterializedURLs: cacheURLs)
            }

            // --- Auto: single ambiguous GBK entries are read as valid UTF-8 (the misread). ---
            let luAutoItems = try await router.listAllItems(at: luRoot)
            #expect(luAutoItems.map(\.name) == ["·.txt"], "auto mode must show the UTF-8 misread `·.txt`")
            let muluAutoItems = try await router.listAllItems(at: muluRoot)
            #expect(muluAutoItems.map(\.name) == ["Ŀ¼.txt"], "auto mode must show the UTF-8 misread `Ŀ¼.txt`")
            #expect(router.archiveEncodingOverride(for: luRoot) == .auto)
            #expect(router.archiveEncodingOverride(for: muluRoot) == .auto)

            let luAutoItem = try #require(luAutoItems.first)
            let muluAutoItem = try #require(muluAutoItems.first)
            let luAutoURL = try await router.materializeToLocalTemp(uri: luAutoItem.uri)
            cacheURLs.append(luAutoURL)
            let muluAutoURL = try await router.materializeToLocalTemp(uri: muluAutoItem.uri)
            cacheURLs.append(muluAutoURL)
            #expect(luAutoURL.lastPathComponent.hasSuffix("·.txt"))
            #expect(muluAutoURL.lastPathComponent.hasSuffix("Ŀ¼.txt"))
            #expect(try Data(contentsOf: luAutoURL) == Data("road-content".utf8))
            #expect(try Data(contentsOf: muluAutoURL) == Data("dir-content".utf8))

            // --- Override: lu.zip via the VFSRouter wrapper, mulu.zip via the provider API. ---
            router.setArchiveEncodingOverride(.gb18030, for: luRoot)
            provider.setEncodingOverride(.gb18030, forArchivePath: muluZip.path)
            #expect(router.archiveEncodingOverride(for: luRoot) == .gb18030)
            #expect(router.archiveEncodingOverride(for: muluRoot) == .gb18030)
            #expect(provider.encodingOverride(forArchivePath: muluZip.path) == .gb18030)

            let luItems = try await router.listAllItems(at: luRoot)
            #expect(luItems.map(\.name) == ["路.txt"])
            let muluItems = try await router.listAllItems(at: muluRoot)
            #expect(muluItems.map(\.name) == ["目录.txt"])

            let luItem = try #require(luItems.first)
            let luMeta = try await router.metadata(for: luItem.uri)
            #expect(luMeta.name == "路.txt")
            #expect(luMeta.uri.archiveInnerPath == "路.txt")
            #expect(luMeta.size == Int64("road-content".utf8.count))
            let luStreamed = try await readAll(router.openReadStream(at: luItem.uri))
            #expect(luStreamed == Data("road-content".utf8))
            let luURL = try await router.materializeToLocalTemp(uri: luItem.uri)
            cacheURLs.append(luURL)
            #expect(luURL.lastPathComponent.hasSuffix("路.txt"))
            #expect(luURL != luAutoURL, "auto and gb18030 cache URLs must differ")
            #expect(try Data(contentsOf: luURL) == Data("road-content".utf8))
            let luCopied = base.appendingPathComponent("copied-lu.txt")
            try await router.copy(from: luItem.uri, to: FileURI.fileURL(luCopied))
            #expect(try Data(contentsOf: luCopied) == Data("road-content".utf8))
            let luOut = base.appendingPathComponent("extracted-lu", isDirectory: true)
            let luActual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(luZip), to: FileURI.fileURL(luOut))
            let luOutURL = try #require(luActual.localFileURL)
            #expect(luOutURL.standardizedFileURL.path == luOut.standardizedFileURL.path)
            #expect(Set(siblingEntries(in: luOutURL)) == ["路.txt"])
            #expect(try Data(contentsOf: luOutURL.appendingPathComponent("路.txt")) == Data("road-content".utf8))

            let muluItem = try #require(muluItems.first)
            let muluMeta = try await router.metadata(for: muluItem.uri)
            #expect(muluMeta.name == "目录.txt")
            #expect(muluMeta.uri.archiveInnerPath == "目录.txt")
            #expect(muluMeta.size == Int64("dir-content".utf8.count))
            let muluStreamed = try await readAll(router.openReadStream(at: muluItem.uri))
            #expect(muluStreamed == Data("dir-content".utf8))
            let muluURL = try await router.materializeToLocalTemp(uri: muluItem.uri)
            cacheURLs.append(muluURL)
            #expect(muluURL.lastPathComponent.hasSuffix("目录.txt"))
            #expect(muluURL != muluAutoURL, "auto and gb18030 cache URLs must differ")
            #expect(try Data(contentsOf: muluURL) == Data("dir-content".utf8))
            let muluCopied = base.appendingPathComponent("copied-mulu.txt")
            try await router.copy(from: muluItem.uri, to: FileURI.fileURL(muluCopied))
            #expect(try Data(contentsOf: muluCopied) == Data("dir-content".utf8))
            let muluOut = base.appendingPathComponent("extracted-mulu", isDirectory: true)
            let muluActual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(muluZip), to: FileURI.fileURL(muluOut))
            let muluOutURL = try #require(muluActual.localFileURL)
            #expect(Set(siblingEntries(in: muluOutURL)) == ["目录.txt"])
            #expect(try Data(contentsOf: muluOutURL.appendingPathComponent("目录.txt")) == Data("dir-content".utf8))

            // --- Switch back to auto: the index rebuilds and the UTF-8 reading returns. ---
            router.setArchiveEncodingOverride(.auto, for: luRoot)
            router.setArchiveEncodingOverride(.auto, for: muluRoot)
            #expect(router.archiveEncodingOverride(for: luRoot) == .auto)
            #expect(provider.encodingOverride(forArchivePath: muluZip.path) == .auto)
            let luBack = try await router.listAllItems(at: luRoot)
            #expect(luBack.map(\.name) == ["·.txt"])
            let muluBack = try await router.listAllItems(at: muluRoot)
            #expect(muluBack.map(\.name) == ["Ŀ¼.txt"])
            let luAutoAgain = try await router.materializeToLocalTemp(uri: luAutoItem.uri)
            #expect(luAutoAgain == luAutoURL, "switching back to auto must reuse the auto cache key")
            #expect(try Data(contentsOf: luAutoAgain) == Data("road-content".utf8))
        }
    }

    @Test("P1-01: registry canonicalizes paths and VFSRouter encoding wrappers delegate correctly")
    func p1_01_registryCanonicalPathAndRouterWrappers() async throws {
        try await withTempDirectory { base in
            let realZip = base.appendingPathComponent("real-gbk.zip")
            try writeZIP([
                zipEntry("路.txt", "road", rawNameBytes: try gbkBytes("路.txt"), utf8Flag: false)
            ], to: realZip)
            let linkZip = base.appendingPathComponent("link-gbk.zip")
            try FileManager.default.createSymbolicLink(atPath: linkZip.path, withDestinationPath: realZip.path)
            defer {
                ArchiveEncodingRegistry.shared.removeOverride(forArchivePath: realZip.path)
                ArchiveEncodingRegistry.shared.removeOverride(forArchivePath: linkZip.path)
            }

            let registry = ArchiveEncodingRegistry.shared
            #expect(ArchiveEncodingRegistry.canonicalPath(realZip.path) == ArchiveEncodingRegistry.canonicalPath(linkZip.path),
                    "canonical path must resolve symlinks so aliases share one override")
            #expect(registry.override(forArchivePath: realZip.path) == .auto)

            let router = VFSRouter(registerDefaults: true)
            let provider = try #require(try router.provider(for: .archive) as? ArchiveFileProvider)
            let realRoot = FileURI.archive(filePath: realZip.path, innerPath: "")
            let linkRoot = FileURI.archive(filePath: linkZip.path, innerPath: "")

            // Set through the provider on the real path, read back through the symlink alias.
            provider.setEncodingOverride(.gb18030, forArchivePath: realZip.path)
            #expect(provider.encodingOverride(forArchivePath: realZip.path) == .gb18030)
            #expect(provider.encodingOverride(forArchivePath: linkZip.path) == .gb18030,
                    "override must be found via a symlink alias of the archive path")
            #expect(registry.override(forArchivePath: linkZip.path) == .gb18030)
            #expect(router.archiveEncodingOverride(for: realRoot) == .gb18030)
            #expect(router.archiveEncodingOverride(for: linkRoot) == .gb18030)

            // Reset via the VFSRouter wrapper using the symlink-aliased URI; both views must see auto.
            router.setArchiveEncodingOverride(.auto, for: linkRoot)
            #expect(provider.encodingOverride(forArchivePath: realZip.path) == .auto)
            #expect(registry.override(forArchivePath: realZip.path) == .auto)

            // Set via the VFSRouter wrapper; registry and provider both observe it.
            router.setArchiveEncodingOverride(.gb18030, for: realRoot)
            #expect(registry.override(forArchivePath: linkZip.path) == .gb18030)
            #expect(provider.encodingOverride(forArchivePath: linkZip.path) == .gb18030)

            // Non-archive URIs: always .auto and no-op for writes.
            let localRoot = FileURI.fileURL(base)
            #expect(router.archiveEncodingOverride(for: localRoot) == .auto)
            router.setArchiveEncodingOverride(.gb18030, for: localRoot)
            #expect(router.archiveEncodingOverride(for: localRoot) == .auto)
            #expect(registry.override(forArchivePath: base.path) == .auto)

            // Listing through the symlinked archive host honors the shared override.
            let items = try await router.listAllItems(at: linkRoot)
            #expect(items.map(\.name) == ["路.txt"])
        }
    }

    @Test("P1-01: ArchiveCacheKey hashes include the encoding override and are deterministic")
    func p1_01_cacheKeyIncludesEncodingOverride() {
        let stamp = ArchiveFileStamp(size: 123, mtimeSeconds: 1_700_000_000, mtimeNanoseconds: 42, inode: 7)
        let path = "/tmp/encoding-key.zip"
        let entryPath = "路.txt"
        let auto = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: entryPath)
        let autoAgain = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: entryPath, encodingOverride: .auto)
        let gb = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: entryPath, encodingOverride: .gb18030)
        let big5 = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: entryPath, encodingOverride: .big5)
        #expect(auto == autoAgain, "hash must be deterministic")
        #expect(auto != gb, "auto and gb18030 must not share a cache key")
        #expect(gb != big5, "different overrides must not share a cache key")
        #expect(auto.count == 64)
        #expect(Set([auto, gb, big5]).count == 3)
    }

    // MARK: - P1-02: duplicate members

    @Test("P1-02: duplicate names get deterministic ` (2)` display paths and exact per-entry content")
    func p1_02_duplicateEntriesGetDeterministicSuffixesAndExactContent() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("dups.zip")
            try writeZIP([
                zipEntry("dup.txt", "first", utf8Flag: true),
                zipEntry("dup.txt", "second", utf8Flag: true)
            ], to: zipURL)
            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }

            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            #expect(Set(items.map(\.name)) == ["dup.txt", "dup (2).txt"])
            #expect(items.count == 2)
            let repeated = try await router.listAllItems(at: root)
            #expect(repeated.map(\.name) == items.map(\.name), "listing must be deterministic")

            let byName = itemsByName(items)
            let first = try #require(byName["dup.txt"], "the first duplicate keeps its raw name")
            let second = try #require(byName["dup (2).txt"], "the second duplicate gets a stable suffix")

            let firstMeta = try await router.metadata(for: first.uri)
            let secondMeta = try await router.metadata(for: second.uri)
            #expect(firstMeta.name == "dup.txt")
            #expect(secondMeta.name == "dup (2).txt")
            #expect(firstMeta.size == Int64("first".utf8.count))
            #expect(secondMeta.size == Int64("second".utf8.count))

            let firstData = try await readAll(router.openReadStream(at: first.uri))
            let secondData = try await readAll(router.openReadStream(at: second.uri))
            #expect(firstData == Data("first".utf8), "dup.txt must address the first archived member")
            #expect(secondData == Data("second".utf8), "dup (2).txt must address the second archived member")

            let firstURL = try await router.materializeToLocalTemp(uri: first.uri)
            let secondURL = try await router.materializeToLocalTemp(uri: second.uri)
            cacheURLs.append(contentsOf: [firstURL, secondURL])
            #expect(firstURL != secondURL, "duplicate members must have distinct cache URLs")
            #expect(try Data(contentsOf: firstURL) == Data("first".utf8))
            #expect(try Data(contentsOf: secondURL) == Data("second".utf8))

            // Full extraction preserves both members (provider -> ArchiveUtility -> reader).
            let out = base.appendingPathComponent("extracted", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            #expect(Set(siblingEntries(in: outURL)) == ["dup.txt", "dup (2).txt"])
            #expect(try Data(contentsOf: outURL.appendingPathComponent("dup.txt")) == Data("first".utf8))
            #expect(try Data(contentsOf: outURL.appendingPathComponent("dup (2).txt")) == Data("second".utf8))

            // Reader identity: entryIndex distinguishes the duplicates; reader.extractAll keeps both.
            let reader = try ZIPArchiveReader(url: zipURL)
            #expect(reader.entries.map(\.entryIndex) == [0, 1])
            #expect(reader.entries.map(\.normalizedPath) == ["dup.txt", "dup.txt"])
            #expect(Set(reader.entries).count == 2, "duplicate entries must remain distinct Hashable values")
            #expect(reader.entries[0] != reader.entries[1])
            let direct = base.appendingPathComponent("direct-second.txt")
            try reader.extractEntry(reader.entries[1], to: direct)
            #expect(try Data(contentsOf: direct) == Data("second".utf8),
                    "entryIndex identity must address the exact archived member")
            let readerOut = base.appendingPathComponent("reader-out", isDirectory: true)
            try reader.extractAll(to: readerOut)
            #expect(Set(siblingEntries(in: readerOut)) == ["dup.txt", "dup (2).txt"])
            #expect(try Data(contentsOf: readerOut.appendingPathComponent("dup.txt")) == Data("first".utf8))
            #expect(try Data(contentsOf: readerOut.appendingPathComponent("dup (2).txt")) == Data("second".utf8))
        }
    }

    @Test("P1-02: disambiguation never steals a raw name already reserved by a real `foo (2).txt` entry")
    func p1_02_reservedRealNameIsNotStolenByDuplicateSuffix() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("reserved.zip")
            try writeZIP([
                zipEntry("foo.txt", "first-dup", utf8Flag: true),
                zipEntry("foo.txt", "second-dup", utf8Flag: true),
                zipEntry("foo (2).txt", "real-two", utf8Flag: true)
            ], to: zipURL)
            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            #expect(Set(items.map(\.name)) == ["foo.txt", "foo (2).txt", "foo (3).txt"],
                    "unexpected listing: \(items.map(\.name))")
            let byName = itemsByName(items)
            let first = try #require(byName["foo.txt"])
            let realTwo = try #require(byName["foo (2).txt"])
            let second = try #require(byName["foo (3).txt"])
            let firstData = try await readAll(router.openReadStream(at: first.uri))
            let realTwoData = try await readAll(router.openReadStream(at: realTwo.uri))
            let secondData = try await readAll(router.openReadStream(at: second.uri))
            #expect(firstData == Data("first-dup".utf8))
            #expect(realTwoData == Data("real-two".utf8), "the real foo (2).txt must keep its own content")
            #expect(secondData == Data("second-dup".utf8))

            let out = base.appendingPathComponent("extracted", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            #expect(Set(siblingEntries(in: outURL)) == ["foo.txt", "foo (2).txt", "foo (3).txt"])
            #expect(try Data(contentsOf: outURL.appendingPathComponent("foo.txt")) == Data("first-dup".utf8))
            #expect(try Data(contentsOf: outURL.appendingPathComponent("foo (2).txt")) == Data("real-two".utf8))
            #expect(try Data(contentsOf: outURL.appendingPathComponent("foo (3).txt")) == Data("second-dup".utf8))
        }
    }

    @Test("P1-02: mixed UTF-8/GBK duplicate names keep archive order and per-entry content when swapped")
    func p1_02_mixedEncodingDuplicatesAndOrderSwap() async throws {
        #expect(String(data: try gbkBytes("重复.txt"), encoding: .utf8) == nil,
                "GBK bytes for 重复.txt must not be valid UTF-8 (so auto decodes them as GBK)")

        try await withTempDirectory { base in
            let gbkName = try gbkBytes("重复.txt")
            let utf8Entry = zipEntry("重复.txt", "utf8-entry", utf8Flag: true)
            let gbkEntry = zipEntry("重复.txt", "gbk-entry", rawNameBytes: gbkName, utf8Flag: false)
            let aURL = base.appendingPathComponent("mixed-a.zip")
            try writeZIP([utf8Entry, gbkEntry], to: aURL)
            let bURL = base.appendingPathComponent("mixed-b.zip")
            try writeZIP([gbkEntry, utf8Entry], to: bURL)

            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }

            func verify(
                _ zipURL: URL,
                firstContent: String,
                secondContent: String,
                outName: String
            ) async throws {
                let router = VFSRouter(registerDefaults: true)
                let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
                let items = try await router.listAllItems(at: root)
                #expect(Set(items.map(\.name)) == ["重复.txt", "重复 (2).txt"],
                        "mixed-encoding duplicates must share one display name: \(items.map(\.name))")
                let byName = itemsByName(items)
                let first = try #require(byName["重复.txt"])
                let second = try #require(byName["重复 (2).txt"])
                let firstData = try await readAll(router.openReadStream(at: first.uri))
                let secondData = try await readAll(router.openReadStream(at: second.uri))
                #expect(firstData == Data(firstContent.utf8),
                        "first occurrence must keep the unsuffixed name and its content")
                #expect(secondData == Data(secondContent.utf8))

                let firstURL = try await router.materializeToLocalTemp(uri: first.uri)
                let secondURL = try await router.materializeToLocalTemp(uri: second.uri)
                cacheURLs.append(contentsOf: [firstURL, secondURL])
                #expect(firstURL != secondURL, "cache URLs must differ between duplicate entries")

                let out = base.appendingPathComponent(outName, isDirectory: true)
                let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
                let outURL = try #require(actual.localFileURL)
                #expect(Set(siblingEntries(in: outURL)) == ["重复.txt", "重复 (2).txt"])
                #expect(try Data(contentsOf: outURL.appendingPathComponent("重复.txt")) == Data(firstContent.utf8))
                #expect(try Data(contentsOf: outURL.appendingPathComponent("重复 (2).txt")) == Data(secondContent.utf8))

                let reader = try ZIPArchiveReader(url: zipURL)
                #expect(reader.entries.map(\.entryIndex) == [0, 1])
                #expect(Set(reader.entries).count == 2)
            }

            // UTF-8-flagged entry first, GBK entry second.
            try await verify(aURL, firstContent: "utf8-entry", secondContent: "gbk-entry", outName: "out-a")
            // Swapped archive order: the GBK entry now owns the unsuffixed display name.
            try await verify(bURL, firstContent: "gbk-entry", secondContent: "utf8-entry", outName: "out-b")
        }
    }

    @Test("P1-02: ArchiveCacheKey hashes include the entry index so duplicate members never collide")
    func p1_02_cacheKeyIncludesEntryIndex() {
        let stamp = ArchiveFileStamp(size: 321, mtimeSeconds: 1_700_000_100, mtimeNanoseconds: 5, inode: 9)
        let path = "/tmp/dup-key.zip"
        let bare = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: "dup.txt")
        let index0 = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: "dup.txt", entryIndex: 0)
        let index1 = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: "dup.txt", entryIndex: 1)
        let index1Again = ArchiveCacheKey.hash(archivePath: path, stamp: stamp, entryPath: "dup.txt", entryIndex: 1)
        #expect(bare != index0 && bare != index1, "an explicit entry index must change the key")
        #expect(index0 != index1, "different entry indices must not share a cache key")
        #expect(index1 == index1Again, "hash must be deterministic")
        #expect(Set([bare, index0, index1]).count == 3)
    }

    // MARK: - P1-03: materialized cache integrity & independent working copies

    @Test("P1-03: tampered cached bytes and missing/tampered sidecars are detected and repaired from the archive")
    func p1_03_tamperedCacheIsDetectedAndRepaired() async throws {
        try await withTempDirectory { base in
            let mark = String(UUID().uuidString.prefix(8))
            let entryName = "cache-\(mark).txt"
            // Equal-length tamper: a size/mtime-only cache check cannot catch this; SHA-256 must.
            let original = Data("ORIGINAL-CONTENT-0123456789".utf8)
            let tampered = Data("TAMPERED-CONTENT-0123456789".utf8)
            #expect(original.count == tampered.count)

            let zipURL = base.appendingPathComponent("cache.zip")
            try writeZIP([
                zipEntry(entryName, String(decoding: original, as: UTF8.self), utf8Flag: true)
            ], to: zipURL)
            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let item = try #require(items.first { $0.name == entryName })
            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }

            let cachedURL = try await router.materializeToLocalTemp(uri: item.uri)
            cacheURLs.append(cachedURL)
            #expect(try Data(contentsOf: cachedURL) == original)
            let metaURL = cacheMetadataURL(forMaterializedURL: cachedURL)
            #expect(FileManager.default.fileExists(atPath: metaURL.path), "materialization must write a sidecar")

            let originalMtime: Date? = {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path) else { return nil }
                return attrs[.modificationDate] as? Date
            }()
            func tamperData(restoreMtime: Bool = true) throws {
                try tampered.write(to: cachedURL)
                if restoreMtime, let originalMtime {
                    try FileManager.default.setAttributes([.modificationDate: originalMtime], ofItemAtPath: cachedURL.path)
                }
            }

            // 1. Equal-length tamper with restored mtime -> materialize returns archived bytes, cache repaired.
            try tamperData()
            let repaired = try await router.materializeToLocalTemp(uri: item.uri)
            #expect(repaired == cachedURL)
            #expect(try Data(contentsOf: repaired) == original, "cache must be repaired from archived bytes")
            #expect(FileManager.default.fileExists(atPath: metaURL.path))

            // 2. openReadStream also returns archived bytes and repairs the cache.
            try tamperData()
            let streamed = try await readAll(router.openReadStream(at: item.uri))
            #expect(streamed == original)
            #expect(try Data(contentsOf: cachedURL) == original)

            // 3. VFSRouter.copy also returns archived bytes and repairs the cache.
            try tamperData()
            let copyDest = base.appendingPathComponent("copy-\(mark).txt")
            try await router.copy(from: item.uri, to: FileURI.fileURL(copyDest))
            #expect(try Data(contentsOf: copyDest) == original)
            #expect(try Data(contentsOf: cachedURL) == original)

            // 4. Deleted sidecar -> the entry is re-extracted and the sidecar recreated.
            try tamperData()
            try FileManager.default.removeItem(at: metaURL)
            let afterDelete = try await router.materializeToLocalTemp(uri: item.uri)
            #expect(try Data(contentsOf: afterDelete) == original)
            #expect(FileManager.default.fileExists(atPath: metaURL.path), "sidecar must be recreated")

            // 5. Tampered sidecar -> re-extract even though data length/mtime look valid.
            try tamperData()
            try Data("garbage".utf8).write(to: metaURL)
            let afterTamper = try await router.materializeToLocalTemp(uri: item.uri)
            #expect(try Data(contentsOf: afterTamper) == original)
            #expect(try Data(contentsOf: metaURL) != Data("garbage".utf8), "sidecar must be rewritten")
        }
    }

    @Test("P1-03: ArchiveWorkingCopy returns an independent path outside the read cache and leaves local URIs untouched")
    func p1_03_workingCopyIsIndependentOfReadCache() async throws {
        try await withTempDirectory { base in
            let mark = String(UUID().uuidString.prefix(8))
            let entryName = "working-\(mark).txt"
            let archived = Data("ARCHIVED-WORKING-CONTENT".utf8)
            let zipURL = base.appendingPathComponent("working.zip")
            try writeZIP([zipEntry(entryName, String(decoding: archived, as: UTF8.self), utf8Flag: true)], to: zipURL)
            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let item = try #require(items.first { $0.name == entryName })
            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }

            let working = try await ArchiveWorkingCopy.makeWorkingCopy(for: item.uri, router: router)
            defer {
                try? FileManager.default.removeItem(at: working)
                let parent = working.deletingLastPathComponent()
                if parent.lastPathComponent != "FolioWorkingCopies", parent.path.contains("FolioWorkingCopies") {
                    try? FileManager.default.removeItem(at: parent)
                }
            }
            #expect(FileManager.default.fileExists(atPath: working.path))
            #expect(try Data(contentsOf: working) == archived)
            let cachePath = cacheDirectory().standardizedFileURL.path
            let workingPath = working.standardizedFileURL.path
            #expect(!workingPath.hasPrefix(cachePath + "/"), "working copy must live outside FolioArchiveCache")
            #expect(!workingPath.contains("FolioArchiveCache"), "working copy must not reuse the preview cache directory")
            #expect(workingPath.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path),
                    "working copy should live under TMPDIR")

            // Mutating the working copy must not affect the read cache or later reads.
            let mutated = Data("MUTATED-WORKING-COPY".utf8)
            try mutated.write(to: working)
            #expect(try Data(contentsOf: working) == mutated)

            let materialized = try await router.materializeToLocalTemp(uri: item.uri)
            cacheURLs.append(materialized)
            #expect(try Data(contentsOf: materialized) == archived, "read cache must still hold archived bytes")
            let streamed = try await readAll(router.openReadStream(at: item.uri))
            #expect(streamed == archived)
            #expect(try Data(contentsOf: working) == mutated, "working copy must remain independently editable")

            // Local file:// URIs return the original local URL without copying.
            let localFile = base.appendingPathComponent("local-only-\(mark).txt")
            let localContent = Data("LOCAL-FILE-CONTENT".utf8)
            try localContent.write(to: localFile)
            let localWorking = try await ArchiveWorkingCopy.makeWorkingCopy(for: FileURI.fileURL(localFile), router: router)
            #expect(localWorking.standardizedFileURL.path == localFile.standardizedFileURL.path)
            #expect(try Data(contentsOf: localWorking) == localContent)
            #expect(!localWorking.standardizedFileURL.path.hasPrefix(cachePath + "/"))
        }
    }

    // MARK: - P1-04: single-file error classification

    @Test("P1-04: bad CRC, size mismatch and corrupt DEFLATE throw VFSError.archiveError (no fallback success, no cache debris)")
    func p1_04_singleFileIntegrityFailuresThrowArchiveErrorWithoutFallback() async throws {
        try await withTempDirectory { base in
            let mark = String(UUID().uuidString.prefix(8))

            // Bad CRC.
            let crcEntryName = "badcrc-\(mark).txt"
            let crcContent = Data("crc-content-\(mark)".utf8)
            let crcZIP = try ZIPFixture.build([
                zipEntry(crcEntryName, String(decoding: crcContent, as: UTF8.self), utf8Flag: true, crcOverride: 0xDEAD_BEEF)
            ]).data

            // Declared uncompressed size larger than the stored payload.
            let sizeEntryName = "badsize-\(mark).txt"
            let sizeContent = Data("size-content-\(mark)".utf8)
            let sizeZIP = try ZIPFixture.build([
                zipEntry(sizeEntryName, String(decoding: sizeContent, as: UTF8.self), utf8Flag: true,
                         uncompressedSizeOverride: Int64(sizeContent.count + 50))
            ]).data

            // Corrupt DEFLATE stream: set the first block header byte to an invalid block type.
            let deflateEntryName = "baddeflate-\(mark).txt"
            let deflateContent = Data(String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 200).utf8)
            let builtDeflate = try ZIPFixture.build([
                zipEntry(deflateEntryName, String(decoding: deflateContent, as: UTF8.self), method: .deflate, utf8Flag: true)
            ])
            #expect(builtDeflate.compressedSizes[0] >= 8, "deflate fixture must be long enough to corrupt")
            var corruptBytes = [UInt8](builtDeflate.data)
            let deflateDataOffset = builtDeflate.dataOffsets[0]
            corruptBytes[deflateDataOffset] = 0xFF
            corruptBytes[deflateDataOffset + 1] = 0xFF
            let deflateZIP = Data(corruptBytes)

            let cases: [(name: String, entryName: String, zipData: Data, expectedAny: [String])] = [
                ("badcrc", crcEntryName, crcZIP, ["CRC"]),
                ("badsize", sizeEntryName, sizeZIP, ["大小"]),
                ("baddeflate", deflateEntryName, deflateZIP, ["损坏", "CRC"])
            ]
            let router = VFSRouter(registerDefaults: true)
            let fm = FileManager.default

            for testCase in cases {
                let marker = testCase.entryName
                defer { removeCacheEntries(containing: marker) }
                let zipURL = base.appendingPathComponent("\(testCase.name)-\(mark).zip")
                try testCase.zipData.write(to: zipURL)
                let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
                let items = try await router.listAllItems(at: root)
                let item = try #require(items.first { $0.name == testCase.entryName })

                // openReadStream must throw VFSError.archiveError, not fall back to unzip/bsdtar success.
                var streamError: Error?
                do {
                    _ = try await readAll(router.openReadStream(at: item.uri))
                } catch {
                    streamError = error
                }
                let streamMessage = try #require(archiveErrorMessage(streamError),
                                                  "openReadStream must throw VFSError.archiveError for \(testCase.name), got \(String(describing: streamError))")
                #expect(testCase.expectedAny.contains { streamMessage.contains($0) },
                        "\(testCase.name) stream error must mention \(testCase.expectedAny), got: \(streamMessage)")

                // materializeToLocalTemp must throw the same classified error.
                var materializeError: Error?
                do {
                    _ = try await router.materializeToLocalTemp(uri: item.uri)
                } catch {
                    materializeError = error
                }
                let materializeMessage = try #require(archiveErrorMessage(materializeError),
                                                      "materializeToLocalTemp must throw VFSError.archiveError for \(testCase.name), got \(String(describing: materializeError))")
                #expect(testCase.expectedAny.contains { materializeMessage.contains($0) },
                        "\(testCase.name) materialize error must mention \(testCase.expectedAny), got: \(materializeMessage)")

                // Whole-archive extraction must throw the same classified error and clean up.
                let out = base.appendingPathComponent("out-\(testCase.name)-\(mark)", isDirectory: true)
                var extractError: Error?
                do {
                    _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
                } catch {
                    extractError = error
                }
                let extractMessage = try #require(archiveErrorMessage(extractError),
                                                  "ArchiveUtility.extract must throw VFSError.archiveError for \(testCase.name), got \(String(describing: extractError))")
                #expect(testCase.expectedAny.contains { extractMessage.contains($0) },
                        "\(testCase.name) extract error must mention \(testCase.expectedAny), got: \(extractMessage)")
                #expect(!fm.fileExists(atPath: out.path), "\(testCase.name): failed extraction must not leave an output directory")
                #expect(stagingLeftovers(in: base).isEmpty, "\(testCase.name): no staging may remain: \(siblingEntries(in: base))")

                // No cache file may be left behind for a failed single-file read: neither a data file
                // nor a sidecar under any cache-key shape for this entry.
                #expect(cacheNames(containing: marker).isEmpty,
                        "\(testCase.name): failed read must not leave cache debris for \(marker): \(cacheNames(containing: marker))")
                #expect(!cacheArtifactExists(archivePath: zipURL.path, entryPath: marker),
                        "\(testCase.name): failed read must not leave a cache data file or sidecar for \(marker)")
            }
        }
    }

    @Test("P1-04: an exotic compression method (bzip2, method 12) still falls back to system tools for single-file reads and extraction")
    func p1_04_exoticCompressionMethodFallsBackToSystemTools() async throws {
        try await withTempDirectory { base in
            let mark = String(UUID().uuidString.prefix(8))
            let entryName = "bzip2-\(mark).txt"
            let content = Data("bzip2-exotic-content-\(mark)\n".utf8)
            let compressedResult = try runTool("/usr/bin/bzip2", ["-c"], stdinData: content)
            #expect(compressedResult.status == 0, "fixture bzip2 failed: \(compressedResult.stderrText)")
            #expect(compressedResult.stdout.starts(with: Data("BZh".utf8)), "bzip2 stream must start with BZh")
            let bzip2Data = compressedResult.stdout

            let zipURL = base.appendingPathComponent("exotic.zip")
            let built = try ZIPFixture.build([
                zipEntry(entryName, contentData: content, method: .bzip2, utf8Flag: true, compressedOverride: bzip2Data)
            ])
            try built.data.write(to: zipURL)

            // The native reader must report unsupportedFeature (method 12) rather than data corruption.
            let reader = try ZIPArchiveReader(url: zipURL)
            let entry = try #require(reader.entries.first)
            #expect(entry.compressionMethod == 12, "fixture must use bzip2 method 12")
            var nativeError: Error?
            do {
                _ = try reader.readEntry(entry)
            } catch {
                nativeError = error
            }
            if let zipError = nativeError as? ZIPArchiveError, case .unsupportedFeature = zipError {
                // Expected: exotic method is classified as unsupported, not corrupt.
            } else {
                Issue.record("reader should throw ZIPArchiveError.unsupportedFeature for method 12, got \(String(describing: nativeError))")
            }

            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let item = try #require(items.first { $0.name == entryName })
            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }

            let streamed = try await readAll(router.openReadStream(at: item.uri))
            #expect(streamed == content, "exotic-compression single-file stream must fall back to bsdtar/unzip")
            let materialized = try await router.materializeToLocalTemp(uri: item.uri)
            cacheURLs.append(materialized)
            #expect(try Data(contentsOf: materialized) == content)

            let out = base.appendingPathComponent("exotic-out", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            #expect(Set(siblingEntries(in: outURL)) == [entryName])
            #expect(try Data(contentsOf: outURL.appendingPathComponent(entryName)) == content,
                    "whole-archive extraction must fall back to bsdtar for exotic compression")
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }

    // MARK: - P1-05: extraction I/O failures

    @Test("P1-05: an overlong member component fails extraction with the entry name and leaves no staging debris")
    func p1_05_overlongEntryNameFailsWithEntryNameAndNoStagingDebris() async throws {
        try await withTempDirectory { base in
            let fm = FileManager.default
            let longComponent = String(repeating: "a", count: 300)
            let entryName = "\(longComponent)/file.txt"
            let zipURL = base.appendingPathComponent("overlong.zip")
            try writeZIP([
                zipEntry("ok.txt", "ok", utf8Flag: true),
                zipEntry(entryName, "deep", utf8Flag: true)
            ], to: zipURL)

            // Reader path.
            let reader = try ZIPArchiveReader(url: zipURL)
            let readerOut = base.appendingPathComponent("reader-out", isDirectory: true)
            var readerError: Error?
            do {
                try reader.extractAll(to: readerOut)
            } catch {
                readerError = error
            }
            let zipError = try #require(readerError as? ZIPArchiveError,
                                        "expected ZIPArchiveError, got \(String(describing: readerError))")
            #expect(zipError.localizedDescription.contains(longComponent),
                    "error must name the failing entry, got: \(zipError.localizedDescription)")
            #expect(!fm.fileExists(atPath: readerOut.path), "no destination may be created on I/O failure")
            #expect(stagingLeftovers(in: base).isEmpty, "no staging may remain: \(siblingEntries(in: base))")

            // ArchiveUtility.extract path.
            let utilOut = base.appendingPathComponent("utility-out", isDirectory: true)
            var extractError: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(utilOut))
            } catch {
                extractError = error
            }
            let message = try #require(archiveErrorMessage(extractError),
                                       "expected VFSError.archiveError carrying the entry name, got \(String(describing: extractError))")
            #expect(message.contains(longComponent), "error must name the failing entry, got: \(message)")
            #expect(!fm.fileExists(atPath: utilOut.path), "no destination may be created on I/O failure")
            #expect(stagingLeftovers(in: base).isEmpty, "no staging may remain: \(siblingEntries(in: base))")
            #expect(Set(siblingEntries(in: base)) == ["overlong.zip"], "only the archive may remain: \(siblingEntries(in: base))")
        }
    }

    @Test("P1-05: extraction into a read-only parent throws and never reports success")
    func p1_05_readOnlyParentExtractionThrowsWithoutReportingSuccess() async throws {
        guard geteuid() != 0 else { return } // root bypasses POSIX directory permissions
        try await withTempDirectory { base in
            let fm = FileManager.default
            let ro = base.appendingPathComponent("ro", isDirectory: true)
            try fm.createDirectory(at: ro, withIntermediateDirectories: true)
            let zipURL = base.appendingPathComponent("payload.zip")
            try writeZIP([
                zipEntry("a.txt", "alpha", utf8Flag: true),
                zipEntry("b.txt", "beta", utf8Flag: true)
            ], to: zipURL)

            try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ro.path) }

            // Reader path.
            let reader = try ZIPArchiveReader(url: zipURL)
            let readerOut = ro.appendingPathComponent("reader-out", isDirectory: true)
            var readerError: Error?
            do {
                try reader.extractAll(to: readerOut)
            } catch {
                readerError = error
            }
            #expect(readerError is ZIPArchiveError, "reader must throw ZIPArchiveError, got \(String(describing: readerError))")
            #expect(!fm.fileExists(atPath: readerOut.path), "read-only parent must not produce output")
            #expect(siblingEntries(in: ro).isEmpty, "no staging/partial output may remain: \(siblingEntries(in: ro))")

            // ArchiveUtility.extract path.
            let utilOut = ro.appendingPathComponent("utility-out", isDirectory: true)
            var extractError: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(utilOut))
            } catch {
                extractError = error
            }
            #expect(extractError != nil, "ArchiveUtility.extract must throw, never report success")
            #expect(!fm.fileExists(atPath: utilOut.path), "read-only parent must not produce output")
            #expect(siblingEntries(in: ro).isEmpty, "no staging/partial output may remain: \(siblingEntries(in: ro))")
        }
    }

    // MARK: - P1-06: cancellation / pause / progress

    @Test("P1-06: SubprocessRunner cancellation throws CancellationError promptly and terminates the child process")
    func p1_06_subprocessRunnerCancellationTerminatesChildProcess() async throws {
        try await withTempDirectory { base in
            let pidFile = base.appendingPathComponent("child.pid")
            let script = "echo $$ > '\(pidFile.path)'; exec /bin/sleep 30"
            let task = Task {
                try await SubprocessRunner.run(
                    executable: "/bin/sh",
                    arguments: ["-c", script],
                    timeout: 30
                )
            }

            let wrotePid = await waitUntil(timeout: 3, interval: 10_000_000) {
                guard let text = try? String(contentsOf: pidFile, encoding: .utf8) else { return false }
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            #expect(wrotePid, "child shell must write its pid before sleeping")
            let pidText = try String(contentsOf: pidFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let pid = try #require(pid_t(pidText), "invalid pid written by child: \(pidText)")
            #expect(kill(pid, 0) == 0, "child pid \(pid) should be alive before cancellation")

            let cancelStart = Date()
            task.cancel()
            var cancellationError: Error?
            do {
                _ = try await task.value
            } catch {
                cancellationError = error
            }
            let elapsed = Date().timeIntervalSince(cancelStart)
            let wasCancellation: Bool = {
                if let cancellationError { return cancellationError is CancellationError }
                return false
            }()
            #expect(wasCancellation, "expected CancellationError, got \(String(describing: cancellationError))")
            #expect(elapsed < 2.0, "cancellation must settle within ~2s, took \(elapsed)s")

            let childGone = await waitUntil(timeout: 2, interval: 10_000_000) {
                kill(pid, 0) != 0
            }
            #expect(childGone, "child process pid \(pid) must be terminated/reaped after cancellation (kill(pid, 0) still == 0)")
        }
    }

    @Test("P1-06: ZIPArchiveReader.extractAll pauses at an entry boundary and resumes to completion")
    func p1_06_readerExtractAllPausesAndResumes() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("multi.zip")
            let expected = try makeMultiEntryZIP(at: zipURL, prefix: "pause", count: 12, bytesPerEntry: 4096)
            let caseDir = base.appendingPathComponent("pause-case", isDirectory: true)
            try FileManager.default.createDirectory(at: caseDir, withIntermediateDirectories: true)
            let destination = caseDir.appendingPathComponent("out", isDirectory: true)
            let reader = try ZIPArchiveReader(url: zipURL)
            let probe = ExtractionProbe(pauseAtEntry: 1)
            let task = startReaderExtraction(reader: reader, destination: destination, probe: probe)

            let paused = await waitUntil { probe.isPaused }
            #expect(paused, "extraction must reach the progress callback for entry 1")
            try await Task.sleep(nanoseconds: 150_000_000)

            #expect(!probe.isFinished, "paused extraction must not finish")
            #expect(!FileManager.default.fileExists(atPath: destination.path), "destination must not appear while paused")
            #expect(stagingLeftovers(in: caseDir).count == 1,
                    "a paused extraction keeps its hidden staging sibling, got: \(siblingEntries(in: caseDir))")

            probe.control.resume()
            await task.value
            #expect(probe.result == "ok", "resumed extraction must complete: \(probe.result)")
            #expect(FileManager.default.fileExists(atPath: destination.path))
            for (name, payload) in expected {
                #expect(try Data(contentsOf: destination.appendingPathComponent(name)) == payload, "content mismatch for \(name)")
            }
            #expect(stagingLeftovers(in: caseDir).isEmpty, "no staging may remain after success: \(siblingEntries(in: caseDir))")
        }
    }

    @Test("P1-06: cancelling a paused reader extraction (control.cancel or Task.cancel) throws CancellationError and cleans staging")
    func p1_06_readerExtractAllCancelWhilePaused() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("multi.zip")
            _ = try makeMultiEntryZIP(at: zipURL, prefix: "cancel", count: 12, bytesPerEntry: 4096)
            let reader = try ZIPArchiveReader(url: zipURL)

            // 1. ArchiveOperationControl.cancel() while paused.
            let controlCaseDir = base.appendingPathComponent("control-case", isDirectory: true)
            try FileManager.default.createDirectory(at: controlCaseDir, withIntermediateDirectories: true)
            let controlDest = controlCaseDir.appendingPathComponent("out", isDirectory: true)
            let controlProbe = ExtractionProbe()
            let controlTask = startReaderExtraction(reader: reader, destination: controlDest, probe: controlProbe)
            let controlPaused = await waitUntil { controlProbe.isPaused }
            #expect(controlPaused)
            controlProbe.control.cancel()
            await controlTask.value
            #expect(controlProbe.result == "cancelled", "expected CancellationError, got \(controlProbe.result)")
            #expect(!FileManager.default.fileExists(atPath: controlDest.path), "cancelled extraction must not leave a destination")
            #expect(siblingEntries(in: controlCaseDir).isEmpty,
                    "cancelled extraction must remove staging: \(siblingEntries(in: controlCaseDir))")

            // 2. Task.cancel() while paused: the checkpoint's timed wait must observe Task cancellation.
            let taskCaseDir = base.appendingPathComponent("task-case", isDirectory: true)
            try FileManager.default.createDirectory(at: taskCaseDir, withIntermediateDirectories: true)
            let taskDest = taskCaseDir.appendingPathComponent("out", isDirectory: true)
            let taskProbe = ExtractionProbe()
            let extractionTask = startReaderExtraction(reader: reader, destination: taskDest, probe: taskProbe)
            let taskPaused = await waitUntil { taskProbe.isPaused }
            #expect(taskPaused)
            extractionTask.cancel()
            let observedCancel = await waitUntil(timeout: 2) { taskProbe.isFinished }
            #expect(observedCancel, "Task cancellation must be observed while paused")
            await extractionTask.value
            #expect(taskProbe.result == "cancelled", "expected CancellationError, got \(taskProbe.result)")
            #expect(!FileManager.default.fileExists(atPath: taskDest.path))
            #expect(siblingEntries(in: taskCaseDir).isEmpty,
                    "cancelled extraction must remove staging: \(siblingEntries(in: taskCaseDir))")
        }
    }

    @Test("P1-06: ArchiveUtility.extract pauses, resumes, and cleans up on cancel (control.cancel and Task.cancel)")
    func p1_06_archiveUtilityExtractPauseResumeAndCancel() async throws {
        try await withTempDirectory { base in
            let fm = FileManager.default
            let zipURL = base.appendingPathComponent("multi.zip")
            let expected = try makeMultiEntryZIP(at: zipURL, prefix: "util", count: 10, bytesPerEntry: 4096)
            let archiveURI = FileURI.fileURL(zipURL)
            let expectedNames = Set(expected.keys)

            // 1. Pause -> resume -> completes at the requested (free) destination.
            let pauseDir = base.appendingPathComponent("pause-case", isDirectory: true)
            try fm.createDirectory(at: pauseDir, withIntermediateDirectories: true)
            let pauseDest = pauseDir.appendingPathComponent("out", isDirectory: true)
            let pauseProbe = ExtractionProbe()
            let pauseTask = startUtilityExtraction(archiveURI: archiveURI, destination: pauseDest, probe: pauseProbe)
            let didPause = await waitUntil { pauseProbe.isPaused }
            #expect(didPause, "ArchiveUtility.extract must surface progress for entry 1")
            try await Task.sleep(nanoseconds: 150_000_000)
            #expect(!pauseProbe.isFinished, "paused ArchiveUtility.extract must not finish")
            #expect(!fm.fileExists(atPath: pauseDest.path), "destination must not appear while paused")
            pauseProbe.control.resume()
            await pauseTask.value
            #expect(pauseProbe.result == "ok", "resumed extraction must complete: \(pauseProbe.result)")
            #expect(pauseProbe.actualURL?.standardizedFileURL.path == pauseDest.standardizedFileURL.path)
            #expect(Set(siblingEntries(in: pauseDest)) == expectedNames)
            for (name, payload) in expected {
                #expect(try Data(contentsOf: pauseDest.appendingPathComponent(name)) == payload, "content mismatch for \(name)")
            }
            #expect(stagingLeftovers(in: pauseDir).isEmpty, "no staging may remain after success: \(siblingEntries(in: pauseDir))")
            #expect(Set(siblingEntries(in: pauseDir)) == ["out"])

            // 2. control.cancel() while paused.
            let cancelDir = base.appendingPathComponent("cancel-case", isDirectory: true)
            try fm.createDirectory(at: cancelDir, withIntermediateDirectories: true)
            let cancelDest = cancelDir.appendingPathComponent("out", isDirectory: true)
            let cancelProbe = ExtractionProbe()
            let cancelTask = startUtilityExtraction(archiveURI: archiveURI, destination: cancelDest, probe: cancelProbe)
            let cancelPaused = await waitUntil { cancelProbe.isPaused }
            #expect(cancelPaused)
            cancelProbe.control.cancel()
            await cancelTask.value
            #expect(cancelProbe.result == "cancelled", "expected CancellationError, got \(cancelProbe.result)")
            #expect(!fm.fileExists(atPath: cancelDest.path), "cancelled extraction must not leave a destination")
            #expect(siblingEntries(in: cancelDir).isEmpty,
                    "cancelled extraction must remove both staging layers: \(siblingEntries(in: cancelDir))")

            // 3. Task.cancel() while paused.
            let taskDir = base.appendingPathComponent("task-cancel-case", isDirectory: true)
            try fm.createDirectory(at: taskDir, withIntermediateDirectories: true)
            let taskDest = taskDir.appendingPathComponent("out", isDirectory: true)
            let taskProbe = ExtractionProbe()
            let extractionTask = startUtilityExtraction(archiveURI: archiveURI, destination: taskDest, probe: taskProbe)
            let taskPaused = await waitUntil { taskProbe.isPaused }
            #expect(taskPaused)
            extractionTask.cancel()
            let observedCancel = await waitUntil(timeout: 2) { taskProbe.isFinished }
            #expect(observedCancel, "Task cancellation must be observed while paused")
            await extractionTask.value
            #expect(taskProbe.result == "cancelled", "expected CancellationError, got \(taskProbe.result)")
            #expect(!fm.fileExists(atPath: taskDest.path))
            #expect(siblingEntries(in: taskDir).isEmpty,
                    "cancelled extraction must remove both staging layers: \(siblingEntries(in: taskDir))")
            #expect(stagingLeftovers(in: base).isEmpty, "no staging may remain anywhere: \(siblingEntries(in: base))")
        }
    }

    @Test("P1-06: ArchiveOperationControl pause/resume/cancel semantics and Task-cancellation observation")
    func p1_06_archiveOperationControlUnitBehavior() async throws {
        let control = ArchiveOperationControl()
        #expect(!control.isPaused)
        #expect(!control.isCancelled)
        try control.checkpoint()

        // Pause blocks a waiter until resume.
        control.pause()
        #expect(control.isPaused)
        let released = LockedBox<Bool>(false)
        let waiter = Task {
            do {
                try control.checkpoint()
                released.set(true)
            } catch {
                released.set(false)
            }
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(!released.get(), "checkpoint must block while paused")
        control.resume()
        await waiter.value
        #expect(released.get(), "resume must release the paused checkpoint")
        #expect(!control.isPaused)

        // cancel() unblocks a paused waiter with CancellationError.
        control.pause()
        let cancelledFlag = LockedBox<Bool>(false)
        let proceeded = LockedBox<Bool>(false)
        let cancelWaiter = Task {
            do {
                try control.checkpoint()
                proceeded.set(true)
            } catch is CancellationError {
                cancelledFlag.set(true)
            } catch {
            }
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        control.cancel()
        await cancelWaiter.value
        #expect(cancelledFlag.get(), "cancel() must make a paused checkpoint throw CancellationError")
        #expect(!proceeded.get())
        #expect(control.isCancelled)
        #expect(!control.isPaused)
        var checkpointError: Error?
        do {
            try control.checkpoint()
        } catch {
            checkpointError = error
        }
        let checkpointWasCancellation: Bool = {
            if let checkpointError { return checkpointError is CancellationError }
            return false
        }()
        #expect(checkpointWasCancellation, "a cancelled control must keep throwing CancellationError")

        // Task.cancel() is observed while paused (the timed wait keeps Task cancellation observable).
        let taskControl = ArchiveOperationControl()
        taskControl.pause()
        let taskCancelled = LockedBox<Bool>(false)
        let taskWaiter = Task {
            do {
                try taskControl.checkpoint()
            } catch is CancellationError {
                taskCancelled.set(true)
            } catch {
            }
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        taskWaiter.cancel()
        let cancelledObserved = await waitUntil(timeout: 2) { taskCancelled.get() }
        #expect(cancelledObserved, "Task cancellation must be observed while paused")
        await taskWaiter.value
    }

    // MARK: - P1-07: nested / remote archives

    private func makeNestedArchiveFixture(in base: URL) throws -> URL {
        let innerData = try ZIPFixture.build([
            zipEntry("inside.txt", "inner-content", utf8Flag: true),
            zipEntry("sub/note.txt", "note-content", utf8Flag: true)
        ]).data
        let outerData = try ZIPFixture.build([
            zipEntry("inner.zip", contentData: innerData, utf8Flag: true),
            zipEntry("outer.txt", "outer-content", utf8Flag: true)
        ]).data
        let outerURL = base.appendingPathComponent("outer.zip")
        try outerData.write(to: outerURL)
        return outerURL
    }

    @Test("P1-07: nested inner.zip is listed as an archive, materializes to a readable ZIP, and is not directly browsable")
    func p1_07_nestedArchiveEntryMaterializesAndBrowses() async throws {
        try await withTempDirectory { base in
            let outerURL = try makeNestedArchiveFixture(in: base)
            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: outerURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let byName = itemsByName(items)
            let innerItem = try #require(byName["inner.zip"])
            let outerItem = try #require(byName["outer.txt"])
            #expect(innerItem.kind == .archive, "inner.zip must be listed as an archive, got \(innerItem.kind)")
            #expect(outerItem.kind == .regularFile)

            // Materializing the nested archive yields a real local .zip readable by ZIPArchiveReader.
            let localInner = try await router.materializeToLocalTemp(uri: innerItem.uri)
            let cacheURLs: [URL] = [localInner]
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }
            #expect(localInner.pathExtension == "zip")
            let innerReader = try ZIPArchiveReader(url: localInner)
            #expect(Set(innerReader.entries.map(\.normalizedPath)) == ["inside.txt", "sub/note.txt"])
            let inside = try #require(innerReader.entries.first { $0.normalizedPath == "inside.txt" })
            #expect(try innerReader.readEntry(inside) == Data("inner-content".utf8))

            // Direct archive-root helpers: only a local archive file is directly addressable.
            let localArchiveItem = FileItem(
                uri: FileURI.fileURL(outerURL),
                name: "outer.zip",
                kind: .archive
            )
            let directRoot = try #require(ArchiveBrowseTarget.directArchiveRootURI(for: localArchiveItem))
            #expect(directRoot == FileURI.archive(filePath: outerURL.path, innerPath: ""))
            #expect(ArchiveBrowseTarget.directArchiveRootURI(for: innerItem) == nil,
                    "nested archive entries must not be directly browsable")
            let remoteArchiveItem = FileItem(
                uri: FileURI.remote(scheme: .sftp, host: "srv", path: "/remote/data.zip"),
                name: "data.zip",
                kind: .archive
            )
            #expect(ArchiveBrowseTarget.directArchiveRootURI(for: remoteArchiveItem) == nil,
                    "remote archives must not be directly browsable")
            let folderItem = FileItem(uri: FileURI.fileURL(base), name: base.lastPathComponent, kind: .folder)
            #expect(ArchiveBrowseTarget.directArchiveRootURI(for: folderItem) == nil)

            // ArchiveBrowseTarget.materializeArchiveForBrowsing on a local archive returns it as-is.
            let passthrough = try await ArchiveBrowseTarget.materializeArchiveForBrowsing(
                uri: FileURI.fileURL(outerURL),
                router: router
            )
            #expect(passthrough.standardizedFileURL.path == outerURL.standardizedFileURL.path)
        }
    }

    @Test("P1-07: materializeArchiveForBrowsing turns a nested archive entry into a browsable local archive root")
    func p1_07_materializeArchiveForBrowsingOpensNestedArchiveContents() async throws {
        try await withTempDirectory { base in
            let outerURL = try makeNestedArchiveFixture(in: base)
            let router = VFSRouter(registerDefaults: true)
            let nestedURI = FileURI.archive(filePath: outerURL.path, innerPath: "inner.zip")

            let materialized = try await ArchiveBrowseTarget.materializeArchiveForBrowsing(uri: nestedURI, router: router)
            defer {
                // The materialized archive lives under TMPDIR/FolioArchiveWorkspaces/<uuid>-<name>
                // (a shared managed directory); remove only our file and the directory if now empty.
                try? FileManager.default.removeItem(at: materialized)
                let parent = materialized.deletingLastPathComponent()
                if parent.lastPathComponent == "FolioArchiveWorkspaces" {
                    let remaining = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
                    if remaining.isEmpty { try? FileManager.default.removeItem(at: parent) }
                }
                removeCacheEntries(containing: "inner.zip")
            }
            #expect(FileManager.default.fileExists(atPath: materialized.path))
            #expect(materialized.pathExtension == "zip")
            #expect(!materialized.standardizedFileURL.path.hasPrefix(cacheDirectory().standardizedFileURL.path + "/"),
                    "browsing materialization must live outside FolioArchiveCache")
            #expect(materialized.lastPathComponent.hasSuffix("inner.zip"))

            let rootURI = ArchiveBrowseTarget.archiveRootURI(forMaterializedArchive: materialized)
            #expect(rootURI.isArchive)
            #expect(rootURI.archiveHostPath == materialized.path)
            #expect(rootURI.archiveInnerPath == "")
            let items = try await router.listAllItems(at: rootURI)
            #expect(Set(items.map(\.name)) == ["inside.txt", "sub"])
            let byName = itemsByName(items)
            let inside = try #require(byName["inside.txt"])
            let insideData = try await readAll(router.openReadStream(at: inside.uri))
            #expect(insideData == Data("inner-content".utf8), "nested archive contents must be browsable")
        }
    }

    // MARK: - P2-01: leading / trailing spaces in member names

    @Test("P2-01: bsdtar listing parser aligns -tf/-tvf and preserves leading and trailing spaces")
    func p2_01_bsdtarParserPreservesLeadingAndTrailingSpaces() {
        let names = Data("a.txt\n a.txt\na.txt \n".utf8)
        // `-tvf` padding hides the exact leading/trailing spaces; alignment with `-tf` must win.
        let verbose = Data("""
        -rw-r--r--  0 user  group  5 Jan  2 12:00 a.txt
        -rw-r--r--  0 user  group  6 Jan  2 12:00  a.txt
        -rw-r--r--  0 user  group  7 Jan  2 12:00 a.txt 

        """.utf8)
        let members = BsdtarListingParser.parse(namesOutput: names, verboseOutput: verbose)
        #expect(members.count == 3, "expected 3 parsed members, got \(members.count)")
        #expect(members.map(\.rawName) == ["a.txt", " a.txt", "a.txt "])
        #expect(members.map(\.normalizedPath) == ["a.txt", " a.txt", "a.txt "])
        #expect(members.map(\.entryIndex) == [0, 1, 2])
        #expect(members.map(\.size) == [5, 6, 7])
        #expect(members.allSatisfy { !$0.isDirectory })
    }

    @Test("P2-01: ZIP and .tar.gz preserve `a.txt`, ` a.txt` and `a.txt ` through listing, streams and extraction")
    func p2_01_zipAndTarGZPreserveLeadingAndTrailingSpaces() async throws {
        try await withTempDirectory { base in
            let fm = FileManager.default
            let names = ["a.txt", " a.txt", "a.txt "]
            let contents: [String: String] = ["a.txt": "plain", " a.txt": "leading", "a.txt ": "trailing"]
            let expected = contents.mapValues { Data($0.utf8) }
            let router = VFSRouter(registerDefaults: true)
            let cacheBefore = currentCacheNames()
            defer { removeNewCacheEntries(addedSince: cacheBefore, suffix: "-a.txt") }

            // --- ZIP fixture (raw names with literal spaces) ---
            let zipURL = base.appendingPathComponent("spaces.zip")
            try writeZIP(names.map { zipEntry($0, contents[$0]!, utf8Flag: true) }, to: zipURL)
            let zipRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let zipItems = try await router.listAllItems(at: zipRoot)
            #expect(Set(zipItems.map(\.name)) == Set(names), "ZIP listing must preserve spaces: \(zipItems.map(\.name))")
            #expect(zipItems.count == 3)
            let zipByName = itemsByName(zipItems)
            for name in names {
                let item = try #require(zipByName[name], "missing ZIP item `\(name)`")
                let streamed = try await readAll(router.openReadStream(at: item.uri))
                #expect(streamed == expected[name], "ZIP stream mismatch for `\(name)`")
            }
            let zipOut = base.appendingPathComponent("zip-out", isDirectory: true)
            let zipActual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(zipOut))
            let zipOutURL = try #require(zipActual.localFileURL)
            #expect(Set(siblingEntries(in: zipOutURL)) == Set(names), "ZIP extract must write all three names: \(siblingEntries(in: zipOutURL))")
            for name in names {
                #expect(try Data(contentsOf: zipOutURL.appendingPathComponent(name)) == expected[name], "ZIP extract mismatch for `\(name)`")
            }

            // --- .tar.gz fixture created by the real bsdtar ---
            let staging = base.appendingPathComponent("tar-staging", isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for name in names {
                try expected[name]!.write(to: staging.appendingPathComponent(name))
            }
            let tarURL = base.appendingPathComponent("spaces.tar.gz")
            let tarResult = try runTool(
                "/usr/bin/bsdtar",
                ["-czf", tarURL.path, "--"] + names,
                currentDirectory: staging
            )
            #expect(tarResult.status == 0, "bsdtar tar.gz fixture failed: \(tarResult.stderrText)")

            let tarRoot = FileURI.archive(filePath: tarURL.path, innerPath: "")
            let tarItems = try await router.listAllItems(at: tarRoot)
            #expect(Set(tarItems.map(\.name)) == Set(names), "tar.gz listing must preserve spaces: \(tarItems.map(\.name))")
            #expect(tarItems.count == 3, "unexpected tar.gz members: \(tarItems.map(\.name))")
            let tarByName = itemsByName(tarItems)
            for name in names {
                let item = try #require(tarByName[name], "missing tar.gz item `\(name)`")
                let streamed = try await readAll(router.openReadStream(at: item.uri))
                #expect(streamed == expected[name], "tar.gz stream mismatch for `\(name)`")
            }
            let tarOut = base.appendingPathComponent("tar-out", isDirectory: true)
            let tarActual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(tarURL), to: FileURI.fileURL(tarOut))
            let tarOutURL = try #require(tarActual.localFileURL)
            #expect(Set(siblingEntries(in: tarOutURL)) == Set(names), "tar.gz extract must write all three names: \(siblingEntries(in: tarOutURL))")
            for name in names {
                #expect(try Data(contentsOf: tarOutURL.appendingPathComponent(name)) == expected[name], "tar.gz extract mismatch for `\(name)`")
            }
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }

    // MARK: - P2-02: `team.zip!` display-path host preference

    @Test("P2-02: archive display path resolves the real host inside `team.zip!` and a real first-candidate archive wins")
    func p2_02_archiveDisplayPathPrefersRealHostOverZipBangDirectory() async throws {
        try await withTempDirectory { base in
            let fm = FileManager.default
            // Real directory whose name ends in `.zip!` — not an archive itself.
            let teamDir = base.appendingPathComponent("team.zip!", isDirectory: true)
            try fm.createDirectory(at: teamDir, withIntermediateDirectories: true)
            let docsZip = teamDir.appendingPathComponent("docs.zip")
            let docsBytes = try ZIPFixture.build([zipEntry("x.txt", "x-content", utf8Flag: true)]).data
            try docsBytes.write(to: docsZip)
            let firstCandidate = base.appendingPathComponent("team.zip")
            #expect(!fm.fileExists(atPath: firstCandidate.path), "precondition: only the `team.zip!` directory exists")

            let uri = FileURI.archive(filePath: docsZip.path, innerPath: "x")
            let display = uri.displayPath
            #expect(display == "\(docsZip.path)!/x", "displayPath must be decoded: \(display)")
            #expect(!display.contains("%"), "displayPath must not contain percent-encoding: \(display)")

            // FileURI round-trips through rawValue and the display form.
            let roundTripped = FileURI(rawValue: uri.rawValue)
            #expect(roundTripped == uri)
            #expect(roundTripped.archiveHostPath == docsZip.path)
            #expect(roundTripped.archiveInnerPath == "x")
            #expect(roundTripped.displayPath == display)
            #expect(FileURI.archive(filePath: docsZip.path, innerPath: "x") == uri)

            // cleanInput preserves the literal display path verbatim.
            let cleaned = PathJumpResolver.cleanInput(display)
            #expect(cleaned.cleaned == display, "cleanInput must preserve literal `team.zip!` path: \(cleaned.cleaned)")
            let cleanedRaw = PathJumpResolver.cleanInput(uri.rawValue)
            #expect(cleanedRaw.cleaned == uri.rawValue, "cleanInput must leave archive:// URIs untouched")

            // Resolve: the real existing host is `team.zip!/docs.zip`, never the non-existent `team.zip`.
            let resolution = PathJumpResolver.resolve(display)
            #expect(resolution.kind == .file, "expected a file highlight, got \(resolution.kind)")
            let targetHost = try #require(resolution.targetURI?.localFileURL?.path,
                                          "targetURI must be the local host archive, got \(String(describing: resolution.targetURI))")
            let highlightHost = try #require(resolution.highlightItemURI?.localFileURL?.path,
                                             "highlightItemURI must be the local host archive")
            #expect(realPath(targetHost) == realPath(docsZip.path),
                    "target must resolve to \(docsZip.path), got \(targetHost)")
            #expect(realPath(highlightHost) == realPath(docsZip.path),
                    "highlight must resolve to \(docsZip.path), got \(highlightHost)")
            #expect((targetHost as NSString).lastPathComponent == "docs.zip")
            #expect(targetHost.contains("team.zip!/docs.zip"), "host path must include the real `team.zip!` directory: \(targetHost)")
            #expect(!targetHost.hasSuffix("/team.zip"), "must not pick the first archive-looking candidate `team.zip`")
            let destinationHost = try #require(resolution.destinationDirectoryURI?.localFileURL?.path)
            #expect(realPath(destinationHost) == realPath(teamDir.path),
                    "destination directory must be the parent `team.zip!` folder: \(destinationHost)")

            // Now create a real archive file at the first candidate: local existence wins normally.
            try docsBytes.write(to: firstCandidate)
            let secondResolution = PathJumpResolver.resolve(display)
            let secondHost = try #require(secondResolution.targetURI?.localFileURL?.path)
            #expect(realPath(secondHost) == realPath(firstCandidate.path),
                    "a real existing first-candidate archive must win, got \(secondHost)")
            #expect((secondHost as NSString).lastPathComponent == "team.zip")
            #expect(PathJumpResolver.cleanInput(display).cleaned == display)

            // The `archive://` form still addresses the real docs.zip host.
            let uriResolution = PathJumpResolver.resolve(uri.rawValue)
            let uriHost = try #require(uriResolution.targetURI?.localFileURL?.path)
            #expect(realPath(uriHost) == realPath(docsZip.path))
        }
    }

    // MARK: - ArchiveNaming unit tests

    @Test("ArchiveNaming: stem/extension splitting and duplicate suffix rules")
    func archiveNamingStemExtensionAndDisambiguation() {
        func split(_ name: String, isDirectory: Bool = false) -> (String, String) {
            let result = ArchiveNaming.splitStemAndExtension(name: name, isDirectory: isDirectory)
            return (result.stem, result.extWithDot)
        }
        #expect(split("foo.txt") == ("foo", ".txt"))
        #expect(split("README") == ("README", ""))
        #expect(split(".gitignore") == (".gitignore", ""))
        #expect(split("a.b.c") == ("a.b", ".c"))
        #expect(split("archive.tar.gz") == ("archive", ".tar.gz"))
        #expect(split("archive.tar.bz2") == ("archive", ".tar.bz2"))
        #expect(split("archive.tar.xz") == ("archive", ".tar.xz"))
        #expect(split("dir", isDirectory: true) == ("dir", ""))
        #expect(split("dir.zip", isDirectory: true) == ("dir.zip", ""))

        #expect(ArchiveNaming.disambiguatedLeaf("foo.txt", counter: 2) == "foo (2).txt")
        #expect(ArchiveNaming.disambiguatedLeaf("archive.tar.gz", counter: 2) == "archive (2).tar.gz")
        #expect(ArchiveNaming.disambiguatedLeaf("dir", counter: 2) == "dir (2)")
        #expect(ArchiveNaming.disambiguatedLeaf("README", counter: 3) == "README (3)")

        // First occurrence keeps its name; later collisions get ` (N)`; reserved raw names are never stolen.
        let reserved = ArchiveNaming.disambiguatePaths(["foo.txt", "foo.txt", "foo (2).txt"])
        #expect(reserved == ["foo.txt", "foo (3).txt", "foo (2).txt"])
        #expect(ArchiveNaming.disambiguatePaths(["dup.txt", "dup.txt"]) == ["dup.txt", "dup (2).txt"])
        #expect(ArchiveNaming.disambiguatePaths(["d/a.txt", "d/a.txt"]) == ["d/a.txt", "d/a (2).txt"])
        #expect(ArchiveNaming.disambiguatePaths(["d", "d"]) == ["d", "d (2)"])
        #expect(ArchiveNaming.disambiguatePaths(["d/", "d/"]) == ["d/", "d (2)/"])
        #expect(ArchiveNaming.disambiguatePaths(["a.txt", " a.txt", "a.txt "]) == ["a.txt", " a.txt", "a.txt "],
                "distinct names differing only by spaces must not be rewritten")
        // Deterministic for a given input order.
        let input = ["x.txt", "x.txt", "x (2).txt", "x.txt"]
        #expect(ArchiveNaming.disambiguatePaths(input) == ArchiveNaming.disambiguatePaths(input))
        // Three raw duplicates -> (2), (3), (4).
        #expect(ArchiveNaming.disambiguatePaths(["same.txt", "same.txt", "same.txt", "same.txt"])
            == ["same.txt", "same (2).txt", "same (3).txt", "same (4).txt"])
    }

    @Test("ArchiveNaming: unique archive/directory URLs never overwrite files, folders, symlinks or excluded sources")
    func archiveNamingUniqueArchiveAndDirectoryURLs() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveNamingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default

        func last(_ url: URL) -> String { url.lastPathComponent }
        func writeFile(_ name: String, _ content: String = "x") throws -> URL {
            let url = base.appendingPathComponent(name)
            try Data(content.utf8).write(to: url)
            return url
        }

        // Archive names: preferred -> `name.zip`, then Finder-style `name 2.zip`, ... and no double `.zip`.
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "报告", in: base)) == "报告.zip")
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "归档.zip", in: base)) == "归档.zip")
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "", in: base)) == "归档.zip")
        try Data("existing".utf8).write(to: base.appendingPathComponent("报告.zip"))
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "报告", in: base)) == "报告 2.zip")
        // A folder occupying `报告 2.zip` is also treated as occupied.
        try fm.createDirectory(at: base.appendingPathComponent("报告 2.zip", isDirectory: true), withIntermediateDirectories: true)
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "报告", in: base)) == "报告 3.zip")
        // Existing `.zip`-suffixed base name with a collision -> `归档 2.zip` (not `归档.zip 2.zip`).
        _ = try writeFile("归档.zip")
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "归档.zip", in: base)) == "归档 2.zip")
        // `excluding` reserves source URLs even when nothing exists on disk yet.
        let reservedSource = base.appendingPathComponent("source.zip")
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "source", in: base, excluding: [reservedSource])) == "source 2.zip")

        // A dangling symlink still occupies the name (`lstat`-based existence check).
        try fm.createSymbolicLink(atPath: base.appendingPathComponent("dangling.zip").path,
                                  withDestinationPath: base.appendingPathComponent("does-not-exist.zip").path)
        #expect(ArchiveNaming.fileSystemEntryExists(base.appendingPathComponent("dangling.zip").path),
                "a dangling symlink must count as occupying its name")
        #expect(last(ArchiveNaming.uniqueArchiveFileURL(baseName: "dangling", in: base)) == "dangling 2.zip")

        // Compound extension preservation in `uniqueItemURL`.
        _ = try writeFile("report.tar.gz")
        let compound = ArchiveNaming.uniqueItemURL(preferred: base.appendingPathComponent("report.tar.gz"))
        #expect(last(compound) == "report 2.tar.gz")
        // Directory suffix style (no extension splitting).
        try fm.createDirectory(at: base.appendingPathComponent("payload", isDirectory: true), withIntermediateDirectories: true)
        #expect(last(ArchiveNaming.uniqueExtractionDirectoryURL(baseName: "payload", in: base)) == "payload 2")
        _ = try writeFile("payload 2")
        #expect(last(ArchiveNaming.uniqueExtractionDirectoryURL(baseName: "payload", in: base)) == "payload 3")
        #expect(last(ArchiveNaming.uniqueExtractionDirectoryURL(baseName: "", in: base)) == "解压结果")
    }

    @Test("ArchiveNaming: commitStagedItem is an exclusive atomic rename and reports EEXIST without overwriting")
    func archiveNamingCommitStagedItemIsExclusive() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveNamingCommitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default

        // 1. Staging file -> free destination: succeeds and moves (staging disappears).
        let stagingA = base.appendingPathComponent("staging-a.txt")
        try Data("new-a".utf8).write(to: stagingA)
        let destA = base.appendingPathComponent("dest-a.txt")
        try ArchiveNaming.commitStagedItem(at: stagingA, to: destA)
        #expect(!fm.fileExists(atPath: stagingA.path), "staging must be moved, not copied")
        #expect(try Data(contentsOf: destA) == Data("new-a".utf8))

        // 2. Staging file -> existing destination: throws destinationExists, keeps both untouched.
        let stagingB = base.appendingPathComponent("staging-b.txt")
        try Data("new-b".utf8).write(to: stagingB)
        let destB = base.appendingPathComponent("dest-b.txt")
        try Data("existing-b".utf8).write(to: destB)
        var eexistError: ArchiveNamingError?
        do {
            try ArchiveNaming.commitStagedItem(at: stagingB, to: destB)
        } catch let error as ArchiveNamingError {
            eexistError = error
        } catch {
            Issue.record("expected ArchiveNamingError, got \(error)")
        }
        if case .destinationExists(let reported)? = eexistError {
            #expect(reported.standardizedFileURL.path == destB.standardizedFileURL.path)
        } else {
            Issue.record("expected .destinationExists, got \(String(describing: eexistError))")
        }
        #expect(try Data(contentsOf: destB) == Data("existing-b".utf8), "existing destination must never be overwritten")
        #expect(try Data(contentsOf: stagingB) == Data("new-b".utf8), "staging must remain after a refused commit")

        // 3. Staging directory -> free destination: succeeds with contents.
        let stagingDir = base.appendingPathComponent("staging-dir", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: stagingDir.appendingPathComponent("f.txt"))
        let destDir = base.appendingPathComponent("dest-dir", isDirectory: true)
        try ArchiveNaming.commitStagedItem(at: stagingDir, to: destDir)
        #expect(!fm.fileExists(atPath: stagingDir.path))
        #expect(try Data(contentsOf: destDir.appendingPathComponent("f.txt")) == Data("inside".utf8))

        // 4. Staging directory -> existing destination directory: throws destinationExists, leaves both intact.
        let stagingDir2 = base.appendingPathComponent("staging-dir-2", isDirectory: true)
        try fm.createDirectory(at: stagingDir2, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: stagingDir2.appendingPathComponent("new.txt"))
        let destDir2 = base.appendingPathComponent("dest-dir-2", isDirectory: true)
        try fm.createDirectory(at: destDir2, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: destDir2.appendingPathComponent("keep.txt"))
        var dirError: ArchiveNamingError?
        do {
            try ArchiveNaming.commitStagedItem(at: stagingDir2, to: destDir2)
        } catch let error as ArchiveNamingError {
            dirError = error
        } catch {
            Issue.record("expected ArchiveNamingError, got \(error)")
        }
        if case .destinationExists? = dirError {
            // Expected.
        } else {
            Issue.record("expected .destinationExists for existing directory, got \(String(describing: dirError))")
        }
        #expect(Set(siblingEntries(in: destDir2)) == ["keep.txt"], "existing destination directory must be untouched")
        #expect(Set(siblingEntries(in: stagingDir2)) == ["new.txt"], "staging directory must remain after a refused commit")
    }

    // MARK: - R2-10: mixed compression methods, external fallback integrity & ZIP error strictness

    @Test("R3-22: cancelling a large in-flight provider listing really aborts with CancellationError (no success/partial result)")
    func r2_19_cancelledProviderListingThrowsCancellation() async throws {
        try await withTempDirectory { base in
            let entryCount = 40_000
            let zipURL = base.appendingPathComponent("listing-cancel.zip")
            let built = try ZIPFixture.build((0..<entryCount).map { index in
                zipEntry("list_\(index).txt", "X", method: .store, utf8Flag: true)
            })
            try built.data.write(to: zipURL)

            // A dedicated provider instance carries the instance-level step observer, so this
            // test's deterministic gate is scoped to this listing only (no global mutable state;
            // parallel tests are unaffected).
            // Pure non-blocking deterministic cancellation: the listing task starts by awaiting
            // an async start gate; the test arms `task.cancel()` and opens the gate. At the
            // preprocessing step the synchronous observer fires the armed `Task.cancel()` (a
            // thread-safe flag update, no wait). `AsyncThrowingStream.onTermination` cancels the
            // detached listing task; its next cancellation checkpoint throws CancellationError.
            let cancelStep = 256
            let gate = StepCancellationGate(targetStep: cancelStep)
            let provider = ArchiveFileProvider()
            provider.namingStepObserver = { step in gate.observe(step) }

            let router = VFSRouter(registerDefaults: true)
            router.register(provider)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")

            let task = Task { () -> Result<Int, Error> in
                await gate.startGate.wait()
                defer { gate.markFinished() }
                do {
                    return .success(try await router.listAllItems(at: root).count)
                } catch {
                    return .failure(error)
                }
            }
            gate.arm { task.cancel() }
            await gate.startGate.open()
            let outcome = await task.value
            let afterCancel = gate.elapsedSinceCancellation ?? .infinity

            switch outcome {
            case .success(let count):
                Issue.record("cancelled in-flight listing silently completed with \(count) entries instead of throwing CancellationError")
            case .failure(let error):
                #expect(error is CancellationError,
                        "a cancelled listing must throw CancellationError, got \(String(describing: error))")
            }
            // Cancellation happened at a known point strictly inside preprocessing: the gate
            // fired the real cancellation trigger, and only a small prefix of the steps ran.
            #expect(gate.sawTaskCancellation, "the gate must fire cancellation at the preprocessing step")
            #expect(gate.hasEntered, "cancellation must happen after preprocessing started, not before")
            #expect(gate.maxObservedStep >= cancelStep,
                    "observer must reach at least step \(cancelStep), observed max \(gate.maxObservedStep)")
            #expect(gate.observedStepCount >= cancelStep,
                    "at least \(cancelStep) steps must run before cancellation, observed \(gate.observedStepCount)")
            #expect(gate.maxObservedStep < entryCount / 10,
                    "mid-preprocessing abort must happen far below the 40,000 entries")
            #expect(gate.observedStepCount < entryCount / 10,
                    "only a small prefix of the 40,000 entries may be processed before abort, observed \(gate.observedStepCount)")
            #expect(afterCancel < 2.0, "cancelled listing must return promptly, took \(afterCancel)s")
            provider.namingStepObserver = nil
        }
    }

    @Test("R2-10: a mixed-method ZIP (GBK bzip2 + duplicate names + deflate) keeps one encoding/disambiguation plan across listing, single reads and extraction")
    func r2_10_mixedMethodZIPHonorsEncodingDisambiguationAndIntegrity() async throws {
        try await withTempDirectory { base in
            let mark = String(UUID().uuidString.prefix(8))
            let bzipContent = Data("bzip2-gbk-\(mark)".utf8)
            let bzipResult = try runTool("/usr/bin/bzip2", ["-c"], stdinData: bzipContent)
            #expect(bzipResult.status == 0, "fixture bzip2 failed: \(bzipResult.stderrText)")
            let bzipData = bzipResult.stdout
            let dossierContent = Data("bzip2-dossier-\(mark)".utf8)
            let dossierResult = try runTool("/usr/bin/bzip2", ["-c"], stdinData: dossierContent)
            #expect(dossierResult.status == 0, "fixture bzip2 failed: \(dossierResult.stderrText)")
            let dossierData = dossierResult.stdout

            let gbkLu = try gbkBytes("路.txt")
            let gbkDup = try gbkBytes("重复.txt")
            let gbkDossier = try gbkBytes("档案.txt")
            let zipURL = base.appendingPathComponent("mixed-r2-10.zip")
            try writeZIP([
                // Legacy-encoded name that is only decodable via the manual GB18030 override.
                zipEntry("", contentData: bzipContent, rawNameBytes: gbkLu, method: .bzip2, utf8Flag: false, compressedOverride: bzipData),
                // Mixed-encoding duplicate: GBK member + UTF-8 (bit 11) member decode to the
                // same display name under the manual GB18030 override, and the native reader
                // must preserve both by entryIndex while keeping the flagged UTF-8 name intact.
                zipEntry("", "GBK-DUP-FIRST", rawNameBytes: gbkDup, method: .deflate, utf8Flag: false),
                zipEntry("重复.txt", "UTF8-DUP-SECOND", method: .deflate, utf8Flag: true),
                // Exotic method whose raw name is unique but whose decoded display name collides
                // with a native UTF-8 member: the exotic member must still be extracted by
                // entryIndex/CRC at its disambiguated target path (no name-based external lookup).
                zipEntry("", contentData: dossierContent, rawNameBytes: gbkDossier, method: .bzip2, utf8Flag: false, compressedOverride: dossierData),
                zipEntry("档案.txt", "UTF8-DOSSIER-SECOND", method: .deflate, utf8Flag: true),
                zipEntry("plain.txt", "PLAIN", method: .deflate, utf8Flag: true),
            ], to: zipURL)

            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            router.setArchiveEncodingOverride(.gb18030, for: root)
            defer { router.setArchiveEncodingOverride(.auto, for: root) }

            let items = try await router.listAllItems(at: root)
            let byName = itemsByName(items)
            #expect(Set(byName.keys) == ["路.txt", "重复.txt", "重复 (2).txt", "档案.txt", "档案 (2).txt", "plain.txt"],
                    "manual GB18030 + disambiguation must apply to the mixed listing: \(items.map(\.name))")

            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }

            let expectedData: [String: String] = [
                "路.txt": String(decoding: bzipContent, as: UTF8.self),
                "重复.txt": "GBK-DUP-FIRST",
                "重复 (2).txt": "UTF8-DUP-SECOND",
                "档案.txt": String(decoding: dossierContent, as: UTF8.self),
                "档案 (2).txt": "UTF8-DOSSIER-SECOND",
                "plain.txt": "PLAIN",
            ]
            for (name, expected) in expectedData {
                let item = try #require(byName[name], "missing mixed member \(name)")
                let streamed = try await readAll(router.openReadStream(at: item.uri))
                #expect(String(decoding: streamed, as: UTF8.self) == expected,
                        "single-file state for \(name) must follow the archive-order disambiguation")
            }
            // The exotic GBK member streams/materializes through validated bzip2 fallback, and the
            // cache sidecar records the validated bytes.
            let exoticItem = try #require(byName["路.txt"])
            let materialized = try await router.materializeToLocalTemp(uri: exoticItem.uri)
            cacheURLs.append(materialized)
            #expect(try Data(contentsOf: materialized) == bzipContent)

            let out = base.appendingPathComponent("mixed-out", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            #expect(Set(siblingEntries(in: outURL)) == Set(expectedData.keys),
                    "whole extraction must use the same decoded + disambiguated names: \(siblingEntries(in: outURL))")
            for (name, expected) in expectedData {
                #expect(try Data(contentsOf: outURL.appendingPathComponent(name)) == Data(expected.utf8),
                        "extracted content mismatch for \(name)")
            }
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }

    @Test("R2-10: external exotic extraction validates central-directory size and CRC32 and never leaves cache debris")
    func r2_10_externalExoticValidationRejectsSizeAndCRCMismatch() async throws {
        try await withTempDirectory { base in
            let content = Data("bzip2-integrity-content".utf8)
            let bzipResult = try runTool("/usr/bin/bzip2", ["-c"], stdinData: content)
            #expect(bzipResult.status == 0, "fixture bzip2 failed: \(bzipResult.stderrText)")
            let bzipData = bzipResult.stdout
            let router = VFSRouter(registerDefaults: true)

            let cases: [(name: String, crc: UInt32?, size: Int64?, expectedTerms: [String])] = [
                ("badcrc", 0x1234_5678, nil, ["CRC"]),
                ("badsize", nil, Int64(content.count + 5), ["大小"]),
            ]
            for testCase in cases {
                let entryName = "\(testCase.name)-\(UUID().uuidString.prefix(6)).txt"
                let zipURL = base.appendingPathComponent("\(testCase.name).zip")
                try writeZIP([
                    zipEntry(
                        entryName,
                        contentData: content,
                        method: .bzip2,
                        utf8Flag: true,
                        crcOverride: testCase.crc,
                        uncompressedSizeOverride: testCase.size,
                        compressedOverride: bzipData
                    )
                ], to: zipURL)
                let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
                let items = try await router.listAllItems(at: root)
                let item = try #require(items.first { $0.name == entryName })

                var materializeError: Error?
                do {
                    _ = try await router.materializeToLocalTemp(uri: item.uri)
                } catch {
                    materializeError = error
                }
                let singleMessage = try #require(archiveErrorMessage(materializeError),
                                                 "single read must throw VFSError for \(testCase.name), got \(String(describing: materializeError))")
                for term in testCase.expectedTerms {
                    #expect(singleMessage.contains(term), "single read error for \(testCase.name) must mention \(term): \(singleMessage)")
                }
                #expect(!cacheArtifactExists(archivePath: zipURL.path, entryPath: entryName),
                        "failed external validation must not leave cache data/sidecar for \(testCase.name)")

                let out = base.appendingPathComponent("\(testCase.name)-out", isDirectory: true)
                var extractError: Error?
                do {
                    _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
                } catch {
                    extractError = error
                }
                let extractMessage = try #require(archiveErrorMessage(extractError),
                                                  "whole extraction must throw VFSError for \(testCase.name), got \(String(describing: extractError))")
                for term in testCase.expectedTerms {
                    #expect(extractMessage.contains(term), "extraction error for \(testCase.name) must mention \(term): \(extractMessage)")
                }
                #expect(!FileManager.default.fileExists(atPath: out.path), "no destination may be created for \(testCase.name)")
                #expect(stagingLeftovers(in: base).isEmpty, "no staging debris for \(testCase.name): \(siblingEntries(in: base))")
            }
        }
    }

    @Test("R3-12: same-raw-name bzip2 + deflate + bzip2 members are all extracted by entryIndex at their disambiguated names")
    func r3_12_sameRawNameBzip2MembersExtractByIndex() async throws {
        try await withTempDirectory { base in
            let mark = String(UUID().uuidString.prefix(8))
            let rawName = "dup-r3-\(mark).txt"
            let stem = (rawName as NSString).deletingPathExtension
            let firstContent = Data("BZIP-FIRST".utf8)
            let thirdContent = Data("BZIP-THIRD".utf8)
            let firstBzip = try runTool("/usr/bin/bzip2", ["-c"], stdinData: firstContent)
            let thirdBzip = try runTool("/usr/bin/bzip2", ["-c"], stdinData: thirdContent)
            #expect(firstBzip.status == 0 && thirdBzip.status == 0)

            let zipURL = base.appendingPathComponent("dup-r3-bzip2-deflate.zip")
            try writeZIP([
                zipEntry(rawName, contentData: firstContent, method: .bzip2, utf8Flag: true, compressedOverride: firstBzip.stdout),
                zipEntry(rawName, "DEFLATE-SECOND", method: .deflate, utf8Flag: true),
                zipEntry(rawName, contentData: thirdContent, method: .bzip2, utf8Flag: true, compressedOverride: thirdBzip.stdout),
            ], to: zipURL)

            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let byName = itemsByName(items)
            let expectedNames = ["\(stem).txt", "\(stem) (2).txt", "\(stem) (3).txt"]
            #expect(Set(byName.keys) == Set(expectedNames),
                    "raw duplicates must be listed with deterministic suffixes: \(items.map(\.name))")

            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }
            let expectedData: [String: Data] = [
                expectedNames[0]: firstContent,
                expectedNames[1]: Data("DEFLATE-SECOND".utf8),
                expectedNames[2]: thirdContent,
            ]
            // Each duplicate (including both bzip2 members and the native deflate member) must be
            // individually addressable by its entryIndex and stream its own bytes.
            for name in expectedNames {
                let item = try #require(byName[name])
                let streamed = try await readAll(router.openReadStream(at: item.uri))
                #expect(streamed == expectedData[name], "single read mismatch for \(name)")
                let materialized = try await router.materializeToLocalTemp(uri: item.uri)
                cacheURLs.append(materialized)
                #expect(try Data(contentsOf: materialized) == expectedData[name],
                        "materialized content mismatch for \(name)")
            }
            #expect(Set(cacheURLs.map(\.path)).count == expectedNames.count,
                    "duplicate members must have distinct cache files")

            // Whole extraction: the two bzip2 members are streamed from their own byte ranges and
            // the deflate member is written natively; every disambiguated target gets its content.
            let out = base.appendingPathComponent("dup-r3-out", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            #expect(Set(siblingEntries(in: outURL)) == Set(expectedNames),
                    "whole extraction names mismatch: \(siblingEntries(in: outURL))")
            for name in expectedNames {
                #expect(try Data(contentsOf: outURL.appendingPathComponent(name)) == expectedData[name],
                        "extracted content mismatch for \(name)")
            }
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }

    @Test("R3-12: non-bzip2 exotic methods that require name-based external tools still refuse duplicate raw names")
    func r3_12_nonBzip2ExoticDuplicateRawNameStillRefused() async throws {
        try await withTempDirectory { base in
            let mark = String(UUID().uuidString.prefix(8))
            let rawName = "lzma-dup-\(mark).bin"
            let stem = (rawName as NSString).deletingPathExtension
            // Method 14 (LZMA) is not implemented natively and cannot be extracted by entryIndex;
            // duplicate raw names make name-based bsdtar/unzip fallback inherently ambiguous.
            let zipURL = base.appendingPathComponent("dup-r3-lzma.zip")
            try writeZIP([
                zipEntry(rawName, "NATIVE-STORE-FIRST", method: .store, utf8Flag: true),
                zipEntry(rawName, "LZMA-SECOND", method: .lzma, utf8Flag: true),
            ], to: zipURL)

            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let byName = itemsByName(items)
            #expect(Set(byName.keys) == [rawName, "\(stem) (2).bin"],
                    "duplicates must be listed with suffixes: \(items.map(\.name))")
            let nativeItem = try #require(byName[rawName])
            let lzmaItem = try #require(byName["\(stem) (2).bin"])

            // Native duplicate remains addressable; the name-based external fallback refuses.
            #expect(try await readAll(router.openReadStream(at: nativeItem.uri)) == Data("NATIVE-STORE-FIRST".utf8))
            var readError: Error?
            do {
                _ = try await router.materializeToLocalTemp(uri: lzmaItem.uri)
            } catch {
                readError = error
            }
            let readMessage = try #require(archiveErrorMessage(readError),
                                           "ambiguous LZMA duplicate must throw VFSError, got \(String(describing: readError))")
            #expect(readMessage.contains("同名"), "error must explain raw-name ambiguity: \(readMessage)")
            #expect(!cacheArtifactExists(archivePath: zipURL.path, entryPath: "\(stem) (2).bin"),
                    "refused fallback must not leave cache debris")

            let out = base.appendingPathComponent("dup-r3-lzma-out", isDirectory: true)
            var extractError: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            } catch {
                extractError = error
            }
            let extractMessage = try #require(archiveErrorMessage(extractError),
                                              "ambiguous LZMA duplicate extraction must throw VFSError, got \(String(describing: extractError))")
            #expect(extractMessage.contains("同名"), "extraction error must explain raw-name ambiguity: \(extractMessage)")
            #expect(!FileManager.default.fileExists(atPath: out.path), "no destination may be created when external fallback is ambiguous")
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }

    @Test("R3-21: many method-12 members extract linearly (no per-member O(N) raw-name rescans)")
    func r3_21_manyBzip2MembersExtractInLinearTime() async throws {
        try await withTempDirectory { base in
            let count = 96
            var entries: [RawZIPEntry] = []
            var expected: [String: Data] = [:]
            entries.reserveCapacity(count)
            for index in 0..<count {
                let name = "many-bz-\(String(format: "%03d", index)).txt"
                let content = Data("bzip-member-\(index)-payload".utf8)
                let compressed = try runTool("/usr/bin/bzip2", ["-c"], stdinData: content)
                #expect(compressed.status == 0)
                entries.append(zipEntry(name, contentData: content, method: .bzip2, utf8Flag: true, compressedOverride: compressed.stdout))
                expected[name] = content
            }
            let zipURL = base.appendingPathComponent("many-bzip2.zip")
            try writeZIP(entries, to: zipURL)

            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            #expect(items.count == count)

            let out = base.appendingPathComponent("many-bzip2-out", isDirectory: true)
            let startedAt = Date()
            do {
                let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
                let outURL = try #require(actual.localFileURL)
                #expect(Set(siblingEntries(in: outURL)) == Set(expected.keys))
                for (name, content) in expected {
                    #expect(try Data(contentsOf: outURL.appendingPathComponent(name)) == content,
                            "content mismatch for \(name)")
                }
            } catch {
                Issue.record("many-bzip2 extraction failed: \(error)")
            }
            // 96 bzip2 children dominate; the old O(N²) raw-name rescans are gone. Generous bound
            // to stay robust under CI load while still catching pathological quadratic behavior.
            let seconds = Date().timeIntervalSince(startedAt)
            #expect(seconds < 30, "96 method-12 members took \(seconds)s (possible quadratic fallback)")
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }

    @Test("R3-21: a large method-12 member streams incrementally (size+CRC valid, corrupt CRC/data rejected with cleanup)")
    func r3_21_largeBzip2MemberStreamsWithIncrementalValidation() async throws {
        try await withTempDirectory { base in
            // 8 MiB pseudo-random payload: exercises 64 KiB chunks in both directions and makes
            // full-buffer buffering easy to spot in memory profiles.
            let byteCount = 8 * 1024 * 1024
            var content = Data(count: byteCount)
            content.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var state: UInt64 = 0x9E37_79B9_7F4A_7C15
                for index in 0..<byteCount {
                    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    base[index] = UInt8(truncatingIfNeeded: state >> 32)
                }
            }
            // Feed bzip2 via a file argument instead of the test helper's stdin pipe: for an 8 MiB
            // payload the helper writes all stdin before draining stdout, which would deadlock once
            // bzip2's stdout pipe fills.
            let largeInputURL = base.appendingPathComponent("large-input.bin")
            try content.write(to: largeInputURL)
            let compressed = try runTool("/usr/bin/bzip2", ["-c", largeInputURL.path])
            #expect(compressed.status == 0)
            let entryName = "large-stream.bin"
            let zipURL = base.appendingPathComponent("large-bzip2.zip")
            try writeZIP([
                zipEntry(entryName, contentData: content, method: .bzip2, utf8Flag: true, compressedOverride: compressed.stdout)
            ], to: zipURL)
            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let item = try #require(items.first { $0.name == entryName })
            var cacheURLs: [URL] = []
            defer { removeCacheArtifacts(forMaterializedURLs: cacheURLs) }

            // Single-file stream/materialize: bytes identical, incremental CRC/size validated.
            let materialized = try await router.materializeToLocalTemp(uri: item.uri)
            cacheURLs.append(materialized)
            #expect(try Data(contentsOf: materialized) == content, "large streamed materialization mismatch")

            let out = base.appendingPathComponent("large-bzip2-out", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            #expect(Set(siblingEntries(in: outURL)) == [entryName])
            #expect(try Data(contentsOf: outURL.appendingPathComponent(entryName)) == content,
                    "large whole-archive streamed extraction mismatch")

            // Incremental CRC mismatch (valid bzip2 stream, wrong central CRC) must fail cleanly.
            let badCrcURL = base.appendingPathComponent("large-bzip2-badcrc.zip")
            try writeZIP([
                zipEntry(
                    entryName,
                    contentData: content,
                    method: .bzip2,
                    utf8Flag: true,
                    crcOverride: 0x1234_5678,
                    compressedOverride: compressed.stdout
                )
            ], to: badCrcURL)
            let badRoot = FileURI.archive(filePath: badCrcURL.path, innerPath: "")
            let badItems = try await router.listAllItems(at: badRoot)
            let badItem = try #require(badItems.first { $0.name == entryName })
            var badReadError: Error?
            do {
                _ = try await router.materializeToLocalTemp(uri: badItem.uri)
            } catch {
                badReadError = error
            }
            let badReadMessage = try #require(archiveErrorMessage(badReadError),
                                              "large bad-CRC read must throw VFSError, got \(String(describing: badReadError))")
            #expect(badReadMessage.contains("CRC"), "incremental CRC error expected: \(badReadMessage)")
            #expect(!cacheArtifactExists(archivePath: badCrcURL.path, entryPath: entryName),
                    "bad-CRC large read must not leave cache debris")
            let badOut = base.appendingPathComponent("large-bzip2-badcrc-out", isDirectory: true)
            var badExtractError: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(badCrcURL), to: FileURI.fileURL(badOut))
            } catch {
                badExtractError = error
            }
            let badExtractMessage = try #require(archiveErrorMessage(badExtractError),
                                                 "large bad-CRC extraction must throw VFSError, got \(String(describing: badExtractError))")
            #expect(badExtractMessage.contains("CRC"), "incremental CRC extraction error expected: \(badExtractMessage)")
            #expect(!FileManager.default.fileExists(atPath: badOut.path))

            // Corrupt compressed payload: bzip2 fails, no cache/destination/staging debris.
            var corruptBytes = [UInt8](try Data(contentsOf: zipURL))
            let builtForOffsets = try ZIPFixture.build([
                zipEntry(entryName, contentData: content, method: .bzip2, utf8Flag: true, compressedOverride: compressed.stdout)
            ])
            let payloadStart = builtForOffsets.dataOffsets[0]
            let flipOffset = min(payloadStart + compressed.stdout.count / 2, corruptBytes.count - 1)
            corruptBytes[flipOffset] ^= 0xFF
            let corruptURL = base.appendingPathComponent("large-bzip2-corrupt.zip")
            try Data(corruptBytes).write(to: corruptURL)
            let corruptRoot = FileURI.archive(filePath: corruptURL.path, innerPath: "")
            let corruptItems = try await router.listAllItems(at: corruptRoot)
            let corruptItem = try #require(corruptItems.first { $0.name == entryName })
            var corruptReadError: Error?
            do {
                _ = try await router.materializeToLocalTemp(uri: corruptItem.uri)
            } catch {
                corruptReadError = error
            }
            let corruptReadMessage = try #require(archiveErrorMessage(corruptReadError),
                                                  "corrupt large bzip2 read must throw VFSError, got \(String(describing: corruptReadError))")
            #expect(corruptReadMessage.contains("bzip2"),
                    "corrupt bzip2 read must surface the bzip2 diagnostic: \(corruptReadMessage)")
            #expect(!cacheArtifactExists(archivePath: corruptURL.path, entryPath: entryName))
            let corruptOut = base.appendingPathComponent("large-bzip2-corrupt-out", isDirectory: true)
            var corruptExtractError: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(corruptURL), to: FileURI.fileURL(corruptOut))
            } catch {
                corruptExtractError = error
            }
            let corruptExtractMessage = try #require(archiveErrorMessage(corruptExtractError))
            #expect(corruptExtractMessage.contains("bzip2"),
                    "corrupt bzip2 extraction must surface the bzip2 diagnostic: \(corruptExtractMessage)")
            #expect(!FileManager.default.fileExists(atPath: corruptOut.path))
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }

    @Test("R2-10: corrupt/truncated ZIPs raise explicit errors and are never silently re-indexed or extracted by bsdtar")
    func r2_10_corruptZIPNeverFallsBackToExternalTools() async throws {
        try await withTempDirectory { base in
            let fm = FileManager.default
            let router = VFSRouter(registerDefaults: true)

            // 1) Truncated ZIP: magic intact, EOCD gone => index/root metadata and extraction fail
            //    with a native ZIP error, not a bsdtar listing/extraction fallback.
            let validURL = base.appendingPathComponent("valid.zip")
            let built = try ZIPFixture.build([
                zipEntry("first.txt", "FIRST", method: .deflate, utf8Flag: true),
                zipEntry("second.txt", "SECOND", method: .deflate, utf8Flag: true),
            ])
            try built.data.write(to: validURL)
            let truncatedURL = base.appendingPathComponent("truncated.zip")
            try Data(built.data.dropLast(10)).write(to: truncatedURL)
            #expect(ZIPArchiveReader.isZIPArchive(atPath: truncatedURL.path), "fixture must retain ZIP magic")

            let truncatedRoot = FileURI.archive(filePath: truncatedURL.path, innerPath: "")
            var listError: Error?
            do {
                _ = try await router.listAllItems(at: truncatedRoot)
            } catch {
                listError = error
            }
            let listMessage = try #require(archiveErrorMessage(listError),
                                           "truncated ZIP listing must throw VFSError, got \(String(describing: listError))")
            #expect(listMessage.contains("ZIP") && listMessage.contains("损坏"),
                    "truncated ZIP must fail with a native ZIP damage error, got: \(listMessage)")

            let truncatedOut = base.appendingPathComponent("truncated-out", isDirectory: true)
            var extractError: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(truncatedURL), to: FileURI.fileURL(truncatedOut))
            } catch {
                extractError = error
            }
            let extractMessage = try #require(archiveErrorMessage(extractError),
                                              "truncated ZIP extraction must throw VFSError, got \(String(describing: extractError))")
            #expect(extractMessage.contains("ZIP") && extractMessage.contains("损坏"),
                    "truncated ZIP extraction must fail natively, got: \(extractMessage)")
            #expect(!fm.fileExists(atPath: truncatedOut.path))
            #expect(stagingLeftovers(in: base).isEmpty)

            // 2) Structurally valid central directory but corrupted local header for the second
            //    member: listing succeeds natively, extraction must fail directly (no bsdtar retry).
            var corruptBytes = [UInt8](built.data)
            let secondNameLength = zipEntry("second.txt", "SECOND").nameBytes.count
            let secondLocalOffset = built.dataOffsets[1] - 30 - secondNameLength
            corruptBytes[secondLocalOffset] = 0x00
            let corruptURL = base.appendingPathComponent("corrupt-local.zip")
            try Data(corruptBytes).write(to: corruptURL)
            let corruptRoot = FileURI.archive(filePath: corruptURL.path, innerPath: "")
            let listed = try await router.listAllItems(at: corruptRoot)
            #expect(Set(listed.map(\.name)) == ["first.txt", "second.txt"],
                    "central directory remains readable; listing must succeed natively")
            let secondItem = try #require(listed.first { $0.name == "second.txt" })
            var corruptReadError: Error?
            do {
                _ = try await router.materializeToLocalTemp(uri: secondItem.uri)
            } catch {
                corruptReadError = error
            }
            let readMessage = try #require(archiveErrorMessage(corruptReadError),
                                           "corrupt local header single read must throw VFSError, got \(String(describing: corruptReadError))")
            #expect(readMessage.contains("本地文件头") || readMessage.contains("ZIP 归档已损坏"),
                    "corrupt local header single read must surface the native ZIP error: \(readMessage)")
            #expect(!cacheArtifactExists(archivePath: corruptURL.path, entryPath: "second.txt"),
                    "failed native read must not leave cache data/sidecar")

            let corruptOut = base.appendingPathComponent("corrupt-out", isDirectory: true)
            var corruptError: Error?
            do {
                _ = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(corruptURL), to: FileURI.fileURL(corruptOut))
            } catch {
                corruptError = error
            }
            let corruptMessage = try #require(archiveErrorMessage(corruptError),
                                              "corrupt local header extraction must throw VFSError, got \(String(describing: corruptError))")
            #expect(corruptMessage.contains("本地文件头") || corruptMessage.contains("ZIP 归档已损坏"),
                    "corrupt local header must surface the native ZIP error: \(corruptMessage)")
            #expect(!fm.fileExists(atPath: corruptOut.path))
            #expect(stagingLeftovers(in: base).isEmpty)
        }
    }
}

// MARK: - Async Gate (pre-cancelled Task test helper)

private actor AsyncGate {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if fired { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func fire() {
        fired = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

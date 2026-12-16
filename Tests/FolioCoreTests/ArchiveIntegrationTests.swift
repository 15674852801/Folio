import Compression
import CoreFoundation
import Foundation
import Testing
@testable import FolioCore

// MARK: - Archive Integration Test Support
//
// These are end-to-end acceptance tests for archive browsing, streaming, extraction and the
// materialized-entry cache. Fixtures come from two sources:
//   * real macOS tools: /usr/bin/zip, /usr/bin/ditto, /usr/bin/bsdtar
//   * hand-written raw ZIP bytes, needed for Windows-style GBK entries whose UTF-8 flag (bit 11)
//     is clear and for archives without explicit directory entries (macOS tools cannot emit those).
//
// Locale: the suite is expected to pass both normally and under a hostile C locale:
//     env LC_ALL=C LANG=C swift test --filter ArchiveIntegrationTests
// Fixture-creation subprocesses below receive an explicit UTF-8 environment so the fixtures
// themselves are stable; archive browsing/extraction goes through FolioCore, which must supply
// its own clean UTF-8 environment to bsdtar/zip (otherwise bsdtar prints `\344\270\255` octal
// escapes for every Chinese filename). Names are checked for those escape sequences explicitly.

// MARK: - Process Helper

private struct ToolResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data

    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
}

/// Explicit UTF-8 environment for fixture-creation tools, so tests behave the same when the test
/// process itself runs under `LC_ALL=C LANG=C`.
private func fixtureToolEnvironment() -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    environment.removeValue(forKey: "LC_ALL")
    environment.removeValue(forKey: "LC_CTYPE")
    environment["LANG"] = "en_US.UTF-8"
    environment["LC_CTYPE"] = "UTF-8"
    environment["LC_MESSAGES"] = "C"
    environment["LC_TIME"] = "C"
    environment["LC_COLLATE"] = "C"
    environment["LC_NUMERIC"] = "C"
    environment["TZ"] = "UTC"
    return environment
}

/// Runs a fixture-creation tool synchronously. Inputs are tiny, so reading stdout/stderr before
/// `waitUntilExit()` cannot fill a pipe buffer.
private func runTool(
    _ executable: String,
    _ arguments: [String],
    currentDirectory: URL? = nil
) throws -> ToolResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let currentDirectory {
        process.currentDirectoryURL = currentDirectory
    }
    process.environment = fixtureToolEnvironment()

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    process.standardInput = FileHandle.nullDevice

    try process.run()
    let stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let stderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ToolResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
}

// MARK: - Shared Fixture

/// Staging tree used by the real-tool (zip / ditto / bsdtar) tests. Names cover Chinese, emoji,
/// spaces, glob metacharacters, a leading dash, NFD, `->`, `link to`, and a nested directory.
private enum ArchiveFixture {
    static let folderName = "中文 资料"
    static let nfdFileName = "e\u{0301}.txt"

    static let fileContents: [String: String] = [
        "中文 文件.txt": "你好，世界！UTF-8 归档内容。\n",
        "😀 emoji.txt": "emoji 😀 内容\n",
        "spaced file.txt": "space content\n",
        "a[1]*?b.txt": "wildcard content\n",
        "-leading.txt": "leading dash content\n",
        "e\u{0301}.txt": "nfd content\n",
        "arrow -> target.txt": "arrow content\n",
        "link to notes.txt": "link content\n",
        "报告2024.txt": "report content\n",
        "目录/子目录.txt": "nested content\n",
    ]

    /// Files directly inside the top folder (nested paths excluded).
    static var topLevelFileContents: [String: String] {
        fileContents.filter { !$0.key.contains("/") }
    }

    /// Names directly inside the top folder: top-level files plus the `目录` folder.
    static var topLevelNames: [String] {
        topLevelFileContents.keys.sorted() + ["目录"]
    }
}

// MARK: - GBK Encoding Helper

private enum GBKFixtureEncoding {
    /// GB18030 (a superset of GBK) via CoreFoundation, used only to build Windows-style fixtures.
    static let encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )
}

private enum ArchiveTestError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let text): return text
        }
    }
}

/// Encodes a fixture filename as GBK/GB18030 bytes and verifies the round-trip. The returned bytes
/// are exactly what a Windows ZIP tool would put in the central directory with bit 11 cleared.
private func gbkBytes(_ string: String) throws -> Data {
    let encoding = GBKFixtureEncoding.encoding
    guard let data = string.data(using: encoding),
          String(data: data, encoding: encoding) == string else {
        throw ArchiveTestError.message("Unable to GBK-encode fixture name: \(string)")
    }
    return data
}

// MARK: - Raw ZIP Fixture Builder

/// Minimal hand-written ZIP entry used to create archives that macOS tools cannot produce:
/// legacy-encoded names with bit 11 clear, and file-only archives without directory entries.
private struct RawZIPEntry {
    enum Method: UInt16 {
        case store = 0
        case deflate = 8
    }

    let nameBytes: Data
    let content: Data
    let method: Method
    let utf8Flag: Bool
    let isDirectory: Bool

    /// UTF-8 name with general-purpose bit 11 set.
    static func utf8File(_ name: String, content: String, method: Method = .store) -> RawZIPEntry {
        RawZIPEntry(
            nameBytes: Data(name.utf8),
            content: Data(content.utf8),
            method: method,
            utf8Flag: true,
            isDirectory: false
        )
    }

    /// GBK name with general-purpose bit 11 CLEAR (Windows-style ZIP).
    static func gbkFile(_ name: String, content: String, method: Method = .store) throws -> RawZIPEntry {
        RawZIPEntry(
            nameBytes: try gbkBytes(name),
            content: Data(content.utf8),
            method: method,
            utf8Flag: false,
            isDirectory: false
        )
    }

    static func utf8Directory(_ name: String) -> RawZIPEntry {
        let path = name.hasSuffix("/") ? name : name + "/"
        return RawZIPEntry(
            nameBytes: Data(path.utf8),
            content: Data(),
            method: .store,
            utf8Flag: true,
            isDirectory: true
        )
    }

    static func gbkDirectory(_ name: String) throws -> RawZIPEntry {
        let path = name.hasSuffix("/") ? name : name + "/"
        return RawZIPEntry(
            nameBytes: try gbkBytes(path),
            content: Data(),
            method: .store,
            utf8Flag: false,
            isDirectory: true
        )
    }
}

private enum RawZIPBuilder {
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

    /// Raw DEFLATE (RFC 1951) using the Compression framework's zlib codec, matching ZIP method 8.
    static func rawDeflate(_ input: Data) throws -> Data {
        guard !input.isEmpty else {
            throw ArchiveTestError.message("Raw ZIP deflate entries need non-empty content")
        }
        let capacity = max(input.count * 2 + 64, 64)
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { destination.deallocate() }
        let written = input.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(destination, capacity, base, input.count, nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else {
            throw ArchiveTestError.message("Compression framework raw deflate failed")
        }
        return Data(bytes: destination, count: written)
    }

    /// Builds a complete ZIP archive: local file headers + central directory + EOCD.
    /// Deterministic (fixed DOS timestamp, no extra fields, no data descriptors).
    static func build(_ entries: [RawZIPEntry]) throws -> Data {
        guard entries.count <= Int(UInt16.max) else {
            throw ArchiveTestError.message("Too many entries for a non-ZIP64 fixture")
        }
        // Fixed timestamp: 2024-01-02 12:00:00 (tests never assert on exact mtimes).
        let dosTime: UInt16 = 0x6000
        let dosDate: UInt16 = 0x5822

        var localBlob = Data()
        var centralBlob = Data()

        for entry in entries {
            let name = entry.nameBytes
            if entry.isDirectory {
                guard name.last == 0x2F else {
                    throw ArchiveTestError.message("Directory entry name must end with '/'")
                }
                guard entry.content.isEmpty else {
                    throw ArchiveTestError.message("Directory entry must not carry content")
                }
            }
            let crc = crc32(entry.content)
            let method: UInt16
            let compressed: Data
            switch entry.method {
            case .store:
                method = 0
                compressed = entry.content
            case .deflate:
                method = 8
                compressed = try rawDeflate(entry.content)
            }
            let flags: UInt16 = entry.utf8Flag ? 0x0800 : 0
            let localOffset = UInt32(localBlob.count)

            // Local file header (30 bytes + name + data).
            localBlob.appendLittleEndian(UInt32(0x0403_4B50))
            localBlob.appendLittleEndian(UInt16(20)) // version needed to extract
            localBlob.appendLittleEndian(flags)
            localBlob.appendLittleEndian(method)
            localBlob.appendLittleEndian(dosTime)
            localBlob.appendLittleEndian(dosDate)
            localBlob.appendLittleEndian(crc)
            localBlob.appendLittleEndian(UInt32(compressed.count))
            localBlob.appendLittleEndian(UInt32(entry.content.count))
            localBlob.appendLittleEndian(UInt16(name.count))
            localBlob.appendLittleEndian(UInt16(0)) // extra length
            localBlob.append(name)
            localBlob.append(compressed)

            // Central directory header (46 bytes + name).
            centralBlob.appendLittleEndian(UInt32(0x0201_4B50))
            centralBlob.appendLittleEndian(UInt16(0x031E)) // made by: UNIX, version 3.0
            centralBlob.appendLittleEndian(UInt16(20)) // version needed
            centralBlob.appendLittleEndian(flags)
            centralBlob.appendLittleEndian(method)
            centralBlob.appendLittleEndian(dosTime)
            centralBlob.appendLittleEndian(dosDate)
            centralBlob.appendLittleEndian(crc)
            centralBlob.appendLittleEndian(UInt32(compressed.count))
            centralBlob.appendLittleEndian(UInt32(entry.content.count))
            centralBlob.appendLittleEndian(UInt16(name.count))
            centralBlob.appendLittleEndian(UInt16(0)) // extra length
            centralBlob.appendLittleEndian(UInt16(0)) // comment length
            centralBlob.appendLittleEndian(UInt16(0)) // disk number start
            centralBlob.appendLittleEndian(UInt16(0)) // internal attributes
            let unixMode: UInt32 = entry.isDirectory ? 0o040755 : 0o100644
            let externalAttributes: UInt32 = (unixMode << 16) | (entry.isDirectory ? 0x10 : 0)
            centralBlob.appendLittleEndian(externalAttributes)
            centralBlob.appendLittleEndian(localOffset)
            centralBlob.append(name)
        }

        var archive = Data()
        archive.append(localBlob)
        let centralDirectoryOffset = UInt32(archive.count)
        archive.append(centralBlob)

        // End of central directory record (22 bytes, no comment).
        archive.appendLittleEndian(UInt32(0x0605_4B50))
        archive.appendLittleEndian(UInt16(0)) // this disk
        archive.appendLittleEndian(UInt16(0)) // disk with central directory
        archive.appendLittleEndian(UInt16(entries.count))
        archive.appendLittleEndian(UInt16(entries.count))
        archive.appendLittleEndian(UInt32(centralBlob.count))
        archive.appendLittleEndian(centralDirectoryOffset)
        archive.appendLittleEndian(UInt16(0)) // comment length
        return archive
    }

    /// Raw member names from the central directory, for fixture self-checks (e.g. proving a ditto
    /// archive really contains `__MACOSX/` AppleDouble entries before asserting they are hidden).
    static func centralDirectoryNames(in zipData: Data) -> [Data] {
        let bytes = [UInt8](zipData)
        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset])
                | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16)
                | (Int(bytes[offset + 3]) << 24)
        }
        guard bytes.count >= 22 else { return [] }
        var eocd = -1
        var cursor = bytes.count - 22
        while cursor >= 0 {
            if bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
               bytes[cursor + 2] == 0x05, bytes[cursor + 3] == 0x06 {
                eocd = cursor
                break
            }
            cursor -= 1
        }
        guard eocd >= 0 else { return [] }
        let entryCount = u16(eocd + 10)
        let centralSize = u32(eocd + 12)
        let centralOffset = u32(eocd + 16)
        guard centralOffset >= 0, centralOffset + centralSize <= bytes.count else { return [] }

        var names: [Data] = []
        var position = centralOffset
        let centralEnd = centralOffset + centralSize
        while position + 46 <= centralEnd, names.count < entryCount {
            guard bytes[position] == 0x50, bytes[position + 1] == 0x4B,
                  bytes[position + 2] == 0x01, bytes[position + 3] == 0x02 else { break }
            let nameLength = u16(position + 28)
            let extraLength = u16(position + 30)
            let commentLength = u16(position + 32)
            let nameStart = position + 46
            guard nameStart + nameLength <= bytes.count else { break }
            names.append(Data(bytes[nameStart..<(nameStart + nameLength)]))
            position = nameStart + nameLength + extraLength + commentLength
        }
        return names
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndianValue = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndianValue) { buffer in
            append(contentsOf: buffer)
        }
    }
}

// MARK: - Staging / Assertion Helpers

/// Creates `<base>/staging/<folderName>/...` with UTF-8 content for each relative file path.
@discardableResult
private func makeStagingFolder(
    in base: URL,
    folderName: String,
    fileContents: [String: String]
) throws -> URL {
    let folder = base
        .appendingPathComponent("staging", isDirectory: true)
        .appendingPathComponent(folderName, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (relativePath, content) in fileContents {
        let fileURL = folder.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: fileURL, options: .atomic)
    }
    return folder
}

/// All paths (files and directories) under `root`, relative to `root`, using `/` separators.
private func relativePaths(under root: URL) -> Set<String> {
    let rootPath = root.standardizedFileURL.path
    var result: Set<String> = []
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: nil,
        options: []
    ) else {
        return result
    }
    for case let url as URL in enumerator {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else { continue }
        result.insert(String(path.dropFirst(rootPath.count + 1)))
    }
    return result
}

/// Expected set of files + directories for an extracted/copied tree, including synthesized parents.
private func expectedTree(files: [String: String], topFolder: String? = nil) -> Set<String> {
    var expected: Set<String> = []
    func insertWithAncestors(_ path: String) {
        var components = path.split(separator: "/").map(String.init)
        while !components.isEmpty {
            expected.insert(components.joined(separator: "/"))
            components.removeLast()
        }
    }
    if let topFolder {
        insertWithAncestors(topFolder)
    }
    for relativePath in files.keys {
        let fullPath = topFolder.map { "\($0)/\(relativePath)" } ?? relativePath
        insertWithAncestors(fullPath)
    }
    return expected
}

/// Sequence elements are compared by Unicode scalars, NOT by Swift's canonical-equivalence String
/// equality, so an NFD filename normalized to NFC does not silently pass.
private func containsScalarExact(_ names: [String], _ target: String) -> Bool {
    names.contains { $0.unicodeScalars.elementsEqual(target.unicodeScalars) }
}

/// Any name that looks like a libarchive C-locale octal escape, e.g. `\344` or `\270`.
private func octalEscapedNames(_ names: [String]) -> [String] {
    let pattern = #"\\[0-7]{2,3}"#
    return names.filter { name in
        name.range(of: pattern, options: .regularExpression) != nil
    }
}

private func itemsByName(_ items: [FileItem]) -> [String: FileItem] {
    Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
}

private func readAllBytes(from stream: any FileReadStream, chunkSize: Int = 4096) async throws -> Data {
    var result = Data()
    while true {
        let chunk = try await stream.read(maxLength: chunkSize)
        if chunk.isEmpty { break }
        result.append(chunk)
    }
    try await stream.close()
    return result
}

private func streamBytes(
    _ router: VFSRouter,
    at uri: FileURI,
    chunkSize: Int = 4096
) async throws -> Data {
    let stream = try await router.openReadStream(at: uri)
    return try await readAllBytes(from: stream, chunkSize: chunkSize)
}

// MARK: - Assertion Helpers

private func expectNames(_ actual: [String], equals expected: [String], _ label: String) {
    let actualSorted = actual.sorted()
    let expectedSorted = expected.sorted()
    #expect(actualSorted == expectedSorted, "\(label): expected \(expectedSorted), got \(actualSorted)")
}

private func expectTree(_ actual: Set<String>, equals expected: Set<String>, _ label: String) {
    #expect(actual == expected, "\(label): expected \(expected.sorted()), got \(actual.sorted())")
}

private func expectUTF8File(_ url: URL, equals expected: String, _ label: String) throws {
    let data = try Data(contentsOf: url)
    let text = String(data: data, encoding: .utf8)
    #expect(text == expected, "\(label): content mismatch at \(url.lastPathComponent) (got \(data.count) bytes)")
}

private func expectCleanNames(_ names: [String], _ label: String) {
    let offenders = octalEscapedNames(names)
    #expect(offenders.isEmpty, "\(label): octal-escape-like names leaked: \(offenders)")
    let gbkEscapes = names.filter { $0.contains("\\344") || $0.contains("\\270") }
    #expect(gbkEscapes.isEmpty, "\(label): GBK octal escapes leaked: \(gbkEscapes)")
}

// MARK: - Archive Integration Tests

@Suite("Archive Integration Tests")
struct ArchiveIntegrationTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioArchiveIntegrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try await body(base)
    }

    // MARK: 1. macOS zip: UTF-8 names with bit 11 clear + special characters

    @Test("UTF-8 ZIP from /usr/bin/zip lists, streams, materializes and copies special-character names")
    func utf8ZIPSpecialNamesListStreamMaterializeCopy() async throws {
        try await withTempDirectory { base in
            let stagingFolder = try makeStagingFolder(
                in: base,
                folderName: ArchiveFixture.folderName,
                fileContents: ArchiveFixture.fileContents
            )
            // Chinese archive filename also exercises archive:// host-path encoding/decoding.
            let zipURL = base.appendingPathComponent("中文 归档.zip")
            let zipResult = try runTool(
                "/usr/bin/zip",
                ["-r", "-y", zipURL.path, ArchiveFixture.folderName],
                currentDirectory: stagingFolder.deletingLastPathComponent()
            )
            try #require(zipResult.status == 0, "zip fixture creation failed: \(zipResult.stderrText)")

            // macOS zip stores UTF-8 names with bit 11 clear; verify the fixture really is that shape.
            let rawNames = RawZIPBuilder.centralDirectoryNames(in: try Data(contentsOf: zipURL))
            let decodedRawNames = rawNames.map { String(decoding: $0, as: UTF8.self) }
            #expect(decodedRawNames.contains("\(ArchiveFixture.folderName)/中文 文件.txt"))
            #expect(!decodedRawNames.contains { $0.hasPrefix("__MACOSX") })

            let router = VFSRouter(registerDefaults: true)
            let provider = ArchiveFileProvider()
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")

            // Archive-root metadata for a Chinese host filename.
            let rootMeta = try await router.metadata(for: archiveRoot)
            #expect(rootMeta.isDirectory)
            #expect(rootMeta.name == "中文 归档.zip")

            // Root listing: only the top folder created by `zip -r`.
            let rootItems = try await router.listAllItems(at: archiveRoot)
            expectNames(rootItems.map(\.name), equals: [ArchiveFixture.folderName], "UTF-8 zip root")
            let folderItem = try #require(rootItems.first)
            #expect(folderItem.isDirectory)
            #expect(folderItem.uri.archiveHostPath == zipURL.path)
            #expect(folderItem.uri.archiveInnerPath == ArchiveFixture.folderName)

            // Navigate into the Chinese-named top folder.
            let folderURI = archiveRoot.appendingPathComponent(ArchiveFixture.folderName)
            #expect(folderURI.archiveInnerPath == ArchiveFixture.folderName)
            let folderItems = try await router.listAllItems(at: folderURI)
            let folderNames = folderItems.map(\.name)
            expectNames(folderNames, equals: ArchiveFixture.topLevelNames, "UTF-8 zip folder")
            expectCleanNames(folderNames, "UTF-8 zip folder")
            #expect(containsScalarExact(folderNames, ArchiveFixture.nfdFileName), "NFD filename must stay decomposed")

            let byName = itemsByName(folderItems)
            let nestedDir = try #require(byName["目录"])
            #expect(nestedDir.isDirectory)
            let nestedDirMeta = try await router.metadata(for: nestedDir.uri)
            #expect(nestedDirMeta.isDirectory)

            // `listDirectory` streams in batches; verify batch boundaries and full coverage.
            var batches: [[String]] = []
            for try await batch in router.listDirectory(
                at: folderURI,
                options: ListOptions(batchSize: 2)
            ) {
                batches.append(batch.map(\.name))
            }
            #expect(!batches.isEmpty)
            #expect(batches.allSatisfy { $0.count <= 2 }, "batchSize 2 must cap each batch")
            expectNames(batches.flatMap { $0 }, equals: ArchiveFixture.topLevelNames, "UTF-8 zip batched listing")

            // Single-file streaming through ArchiveFileProvider.openReadStream (tiny chunks force
            // multiple reads), plus metadata sizes for every top-level file.
            for (name, content) in ArchiveFixture.topLevelFileContents {
                let item = try #require(byName[name], "missing item \(name)")
                #expect(!item.isDirectory)
                #expect(item.uri.archiveHostPath == zipURL.path)
                #expect(item.uri.archiveInnerPath == "\(ArchiveFixture.folderName)/\(name)")
                #expect(item.size == Int64(content.utf8.count), "size mismatch for \(name)")
                let stream = try await provider.openReadStream(at: item.uri)
                let streamed = try await readAllBytes(from: stream, chunkSize: 5)
                #expect(String(data: streamed, encoding: .utf8) == content, "streamed bytes mismatch for \(name)")
            }

            // Nested directory navigation + streaming.
            let nestedURI = folderURI.appendingPathComponent("目录")
            let nestedItems = try await router.listAllItems(at: nestedURI)
            expectNames(nestedItems.map(\.name), equals: ["子目录.txt"], "UTF-8 zip nested folder")
            let nestedItem = try #require(nestedItems.first)
            #expect(nestedItem.uri.archiveInnerPath == "\(ArchiveFixture.folderName)/目录/子目录.txt")
            let nestedBytes = try await streamBytes(router, at: nestedItem.uri, chunkSize: 3)
            #expect(String(data: nestedBytes, encoding: .utf8) == "nested content\n")

            // materializeToLocalTemp: readable file, correct extension, safe flat cache filename.
            let materializedNames = ["中文 文件.txt", "e\u{0301}.txt", "a[1]*?b.txt", "报告2024.txt"]
            for name in materializedNames {
                let item = try #require(byName[name], "missing item \(name)")
                let materializedURL = try await router.materializeToLocalTemp(uri: item.uri)
                let expectedContent = try #require(ArchiveFixture.fileContents[name])
                #expect(FileManager.default.fileExists(atPath: materializedURL.path))
                let materializedData = try Data(contentsOf: materializedURL)
                #expect(materializedData == Data(expectedContent.utf8), "materialized bytes mismatch for \(name)")
                #expect(materializedURL.pathExtension == "txt", "materialized cache must keep extension for \(name)")
                #expect(materializedURL.lastPathComponent.hasSuffix(".txt"))
                #expect(!materializedURL.lastPathComponent.contains("/"))
                #expect(!materializedURL.lastPathComponent.contains(".."))
                #expect(materializedURL.path.hasPrefix(FileManager.default.temporaryDirectory.path))
            }

            // VFSRouter.copy: archive:// -> file:// for Chinese, wildcard, leading-dash and NFD names.
            let copyDir = base.appendingPathComponent("copied-from-zip", isDirectory: true)
            for name in ["中文 文件.txt", "a[1]*?b.txt", "-leading.txt", "e\u{0301}.txt", "arrow -> target.txt", "link to notes.txt"] {
                let item = try #require(byName[name], "missing item \(name)")
                let destURL = copyDir.appendingPathComponent("copied-\(name)")
                try await router.copy(from: item.uri, to: FileURI.fileURL(destURL))
                let expectedContent = try #require(ArchiveFixture.fileContents[name])
                try expectUTF8File(destURL, equals: expectedContent, "archive->local copy \(name)")
            }
            let copiedNames = try FileManager.default.contentsOfDirectory(atPath: copyDir.path)
            #expect(containsScalarExact(copiedNames, "copied-\(ArchiveFixture.nfdFileName)"))
        }
    }

    @Test("VFSRouter.copy recursively copies a ZIP folder with special names to local disk")
    func vfsRouterCopiesArchiveFolderTreeToLocal() async throws {
        try await withTempDirectory { base in
            let stagingFolder = try makeStagingFolder(
                in: base,
                folderName: ArchiveFixture.folderName,
                fileContents: ArchiveFixture.fileContents
            )
            let zipURL = base.appendingPathComponent("copy-source.zip")
            let zipResult = try runTool(
                "/usr/bin/zip",
                ["-r", "-y", zipURL.path, ArchiveFixture.folderName],
                currentDirectory: stagingFolder.deletingLastPathComponent()
            )
            try #require(zipResult.status == 0, "zip fixture creation failed: \(zipResult.stderrText)")

            let router = VFSRouter(registerDefaults: true)
            let folderURI = FileURI.archive(filePath: zipURL.path, innerPath: ArchiveFixture.folderName)
            let destDir = base.appendingPathComponent("copied-tree", isDirectory: true)
            try await router.copy(from: folderURI, to: FileURI.fileURL(destDir))

            let copiedTree = relativePaths(under: destDir)
            expectTree(copiedTree, equals: expectedTree(files: ArchiveFixture.fileContents), "recursive archive->local copy")
            #expect(containsScalarExact(Array(copiedTree), ArchiveFixture.nfdFileName), "copied NFD name must stay decomposed")
            #expect(octalEscapedNames(Array(copiedTree)).isEmpty, "copied tree contains octal-escape-like names")
            for (relativePath, content) in ArchiveFixture.fileContents {
                try expectUTF8File(destDir.appendingPathComponent(relativePath), equals: content, "recursive copy \(relativePath)")
            }
        }
    }

    // MARK: 2. Windows-style GBK ZIP (bit 11 clear, store + deflate, explicit dirs, ambiguous bytes)

    @Test("Windows GBK ZIP without UTF-8 flag decodes names, streams, copies and extracts")
    func windowsGBKZIPDecodesLegacyNames() async throws {
        try await withTempDirectory { base in
            let chineseContent = "GBK 文件名的中文内容\n"
            let reportContent = "2024 年度报告正文（GBK 文件名 + deflate 数据）\n"
            let wildcardContent = "通配符与方括号内容\n"
            let noteContent = "目录下的说明内容\n"
            let ambiguousContent = "歧义字节解析为 GBK 目录\n"

            // Note: "目录" encodes to GBK bytes C4 BF C2 BC, which are ALSO valid UTF-8 for "Ŀ¼".
            // Archive-level consensus with the other GBK entries must still decode it as "目录".
            let entries: [RawZIPEntry] = [
                try RawZIPEntry.gbkFile("中文 文件.txt", content: chineseContent, method: .store),
                try RawZIPEntry.gbkDirectory("目录"),
                try RawZIPEntry.gbkDirectory("目录/子目录"),
                try RawZIPEntry.gbkFile("目录/子目录/报告2024.docx", content: reportContent, method: .deflate),
                try RawZIPEntry.gbkFile("测试[1]*?数据.txt", content: wildcardContent, method: .deflate),
                try RawZIPEntry.gbkFile("目录/说明.txt", content: noteContent, method: .store),
                try RawZIPEntry.gbkFile("目录.txt", content: ambiguousContent, method: .store),
            ]
            let zipData = try RawZIPBuilder.build(entries)
            // Self-check: all names are bit-11-clear GBK bytes, and the two "目录*" names really are
            // UTF-8-valid byte sequences that a naive UTF-8 decoder would misread as "Ŀ¼".
            let rawNames = RawZIPBuilder.centralDirectoryNames(in: zipData)
            let ambiguousDirectoryBytes = try gbkBytes("目录/")
            let ambiguousFileBytes = try gbkBytes("目录.txt")
            for rawName in rawNames {
                let utf8Attempt = String(data: rawName, encoding: .utf8)
                if rawName == ambiguousDirectoryBytes || rawName == ambiguousFileBytes {
                    #expect(utf8Attempt?.hasPrefix("Ŀ") == true, "fixture must include the GBK/UTF-8 ambiguous 目录 bytes")
                } else if rawName.contains(where: { $0 >= 0x80 }) {
                    #expect(utf8Attempt == nil, "non-ambiguous GBK fixture names must be invalid UTF-8")
                }
            }

            let zipURL = base.appendingPathComponent("windows-gbk.zip")
            try zipData.write(to: zipURL, options: .atomic)

            let router = VFSRouter(registerDefaults: true)
            let provider = ArchiveFileProvider()
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")

            // Root listing: decoded Chinese names (not octal escapes, not "Ŀ¼").
            let rootItems = try await router.listAllItems(at: archiveRoot)
            let rootNames = rootItems.map(\.name)
            expectNames(
                rootNames,
                equals: ["中文 文件.txt", "目录", "目录.txt", "测试[1]*?数据.txt"],
                "GBK zip root"
            )
            expectCleanNames(rootNames, "GBK zip root")
            #expect(!rootNames.contains { $0.contains("Ŀ") || $0.contains("¼") }, "ambiguous 目录 must not decode as UTF-8 Ŀ¼")
            let rootByName = itemsByName(rootItems)

            let dirItem = try #require(rootByName["目录"], "missing decoded 目录 directory")
            #expect(dirItem.isDirectory)
            #expect(dirItem.uri.archiveHostPath == zipURL.path)
            #expect(dirItem.uri.archiveInnerPath == "目录")

            // Explicit nested dirs (子目录) and their children.
            let dirItems = try await router.listAllItems(at: dirItem.uri)
            expectNames(dirItems.map(\.name), equals: ["子目录", "说明.txt"], "GBK zip 目录")
            expectCleanNames(dirItems.map(\.name), "GBK zip 目录")
            let dirByName = itemsByName(dirItems)
            let subdirItem = try #require(dirByName["子目录"])
            #expect(subdirItem.isDirectory)
            #expect(subdirItem.uri.archiveInnerPath == "目录/子目录")

            let reportItems = try await router.listAllItems(at: subdirItem.uri)
            expectNames(reportItems.map(\.name), equals: ["报告2024.docx"], "GBK zip 目录/子目录")
            let reportItem = try #require(reportItems.first)
            #expect(!reportItem.isDirectory)
            #expect(reportItem.uri.archiveInnerPath == "目录/子目录/报告2024.docx")
            #expect(reportItem.size == Int64(reportContent.utf8.count), "GBK deflate entry size mismatch")

            // Single-entry streaming: stored, deflated, nested, and the ambiguous 目录.txt entry.
            let streamCases: [(item: FileItem, content: String)] = [
                (try #require(rootByName["中文 文件.txt"]), chineseContent),
                (try #require(rootByName["测试[1]*?数据.txt"]), wildcardContent),
                (try #require(rootByName["目录.txt"]), ambiguousContent),
                (try #require(dirByName["说明.txt"]), noteContent),
                (reportItem, reportContent),
            ]
            for (item, expected) in streamCases {
                let stream = try await provider.openReadStream(at: item.uri)
                let data = try await readAllBytes(from: stream, chunkSize: 4)
                #expect(String(data: data, encoding: .utf8) == expected, "GBK streamed bytes mismatch for \(item.name)")
            }

            // Materialize: `.docx` keeps its extension, cache name is flat, decoded and traversal-free.
            let docxURL = try await router.materializeToLocalTemp(uri: reportItem.uri)
            #expect(FileManager.default.fileExists(atPath: docxURL.path))
            let docxData = try Data(contentsOf: docxURL)
            #expect(docxData == Data(reportContent.utf8), "GBK materialized content mismatch")
            #expect(docxURL.pathExtension == "docx", "cache filename must keep .docx extension")
            #expect(docxURL.lastPathComponent.hasSuffix(".docx"))
            #expect(!docxURL.lastPathComponent.contains("/"))
            #expect(!docxURL.lastPathComponent.contains(".."))
            #expect(!docxURL.lastPathComponent.contains("子目录"), "cache filename must be flattened to the last component")
            #expect(docxURL.path.hasPrefix(FileManager.default.temporaryDirectory.path))

            let ambiguousURL = try await router.materializeToLocalTemp(uri: try #require(rootByName["目录.txt"]).uri)
            #expect(ambiguousURL.lastPathComponent.hasSuffix("目录.txt"), "cache name must use the decoded GBK name")
            #expect(try Data(contentsOf: ambiguousURL) == Data(ambiguousContent.utf8))
            #expect(ambiguousURL.deletingLastPathComponent() == docxURL.deletingLastPathComponent(), "cache files must share one flat directory")

            // VFSRouter.copy: archive:// -> file:// with decoded Chinese + wildcard names.
            let copyDir = base.appendingPathComponent("copied-from-gbk", isDirectory: true)
            let wildcardItem = try #require(rootByName["测试[1]*?数据.txt"])
            let wildcardDest = copyDir.appendingPathComponent("复制-[1]*?数据.txt")
            try await router.copy(from: wildcardItem.uri, to: FileURI.fileURL(wildcardDest))
            try expectUTF8File(wildcardDest, equals: wildcardContent, "GBK archive->local copy wildcard")
            let reportDest = copyDir.appendingPathComponent("复制-报告2024.docx")
            try await router.copy(from: reportItem.uri, to: FileURI.fileURL(reportDest))
            #expect(try Data(contentsOf: reportDest) == Data(reportContent.utf8), "GBK nested deflate copy mismatch")

            // Full extraction restores decoded filenames and contents.
            let extractDir = base.appendingPathComponent("extracted-gbk", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            let expectedFiles: [String: String] = [
                "中文 文件.txt": chineseContent,
                "目录/说明.txt": noteContent,
                "目录/子目录/报告2024.docx": reportContent,
                "测试[1]*?数据.txt": wildcardContent,
                "目录.txt": ambiguousContent,
            ]
            let extractedTree = relativePaths(under: extractDir)
            expectTree(extractedTree, equals: expectedTree(files: expectedFiles), "GBK full extraction")
            expectCleanNames(Array(extractedTree), "GBK full extraction")
            #expect(!extractedTree.contains { $0.contains("Ŀ") || $0.contains("¼") }, "extracted names must not contain UTF-8 misdecode of GBK 目录")
            for (relativePath, expected) in expectedFiles {
                try expectUTF8File(extractDir.appendingPathComponent(relativePath), equals: expected, "GBK extracted \(relativePath)")
            }
            // The extracted 目录 directory itself must be named 目录, not Ŀ¼.
            let extractedTopLevel = try FileManager.default.contentsOfDirectory(atPath: extractDir.path)
            expectNames(extractedTopLevel, equals: ["中文 文件.txt", "目录", "目录.txt", "测试[1]*?数据.txt"], "GBK extracted top level")
        }
    }

    // MARK: 2b. Mixed archive: bit11 UTF-8 entries + legacy GBK entries in one ZIP

    @Test("Mixed UTF-8-flagged and GBK entries decode per entry")
    func mixedUTF8AndGBKZIPDecodesPerEntry() async throws {
        try await withTempDirectory { base in
            let utf8Content = "UTF-8 条目内容\n"
            let gbkContent = "GBK 条目内容\n"
            let entries: [RawZIPEntry] = [
                try RawZIPEntry.gbkDirectory("混合"),
                RawZIPEntry.utf8File("混合/UTF8 中文.txt", content: utf8Content, method: .store),
                try RawZIPEntry.gbkFile("混合/GBK 中文.txt", content: gbkContent, method: .deflate),
                RawZIPEntry.utf8File("mix/plain.txt", content: "plain content\n", method: .store),
            ]
            let zipData = try RawZIPBuilder.build(entries)
            let zipURL = base.appendingPathComponent("mixed-encoding.zip")
            try zipData.write(to: zipURL, options: .atomic)

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")

            let rootItems = try await router.listAllItems(at: archiveRoot)
            expectNames(rootItems.map(\.name), equals: ["mix", "混合"], "mixed zip root")
            expectCleanNames(rootItems.map(\.name), "mixed zip root")
            let rootByName = itemsByName(rootItems)
            let mixedDir = try #require(rootByName["混合"])
            #expect(mixedDir.isDirectory)

            let mixedItems = try await router.listAllItems(at: mixedDir.uri)
            expectNames(mixedItems.map(\.name), equals: ["GBK 中文.txt", "UTF8 中文.txt"], "mixed zip 混合")
            expectCleanNames(mixedItems.map(\.name), "mixed zip 混合")
            let mixedByName = itemsByName(mixedItems)

            let utf8Item = try #require(mixedByName["UTF8 中文.txt"])
            let gbkItem = try #require(mixedByName["GBK 中文.txt"])
            #expect(utf8Item.uri.archiveInnerPath == "混合/UTF8 中文.txt")
            #expect(gbkItem.uri.archiveInnerPath == "混合/GBK 中文.txt")

            let utf8Bytes = try await streamBytes(router, at: utf8Item.uri, chunkSize: 3)
            #expect(String(data: utf8Bytes, encoding: .utf8) == utf8Content, "bit11 UTF-8 entry mismatch")
            let gbkBytesRead = try await streamBytes(router, at: gbkItem.uri, chunkSize: 3)
            #expect(String(data: gbkBytesRead, encoding: .utf8) == gbkContent, "legacy GBK entry mismatch in mixed archive")

            let materializedURL = try await router.materializeToLocalTemp(uri: gbkItem.uri)
            #expect(materializedURL.pathExtension == "txt")
            #expect(try Data(contentsOf: materializedURL) == Data(gbkContent.utf8))

            // Full extraction writes both encodings correctly.
            let extractDir = base.appendingPathComponent("extracted-mixed", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            let expectedFiles: [String: String] = [
                "混合/UTF8 中文.txt": utf8Content,
                "混合/GBK 中文.txt": gbkContent,
                "mix/plain.txt": "plain content\n",
            ]
            let extractedTree = relativePaths(under: extractDir)
            expectTree(extractedTree, equals: expectedTree(files: expectedFiles), "mixed zip extraction")
            expectCleanNames(Array(extractedTree), "mixed zip extraction")
            for (relativePath, expected) in expectedFiles {
                try expectUTF8File(extractDir.appendingPathComponent(relativePath), equals: expected, "mixed extracted \(relativePath)")
            }
        }
    }

    // MARK: 3. macOS ditto archive (Finder Compress simulation)

    @Test("ditto ZIP hides __MACOSX AppleDouble noise while preserving Chinese/NFD/emoji names")
    func dittoZIPHidesAppleDoubleAndExtracts() async throws {
        try await withTempDirectory { base in
            let stagingFolder = try makeStagingFolder(
                in: base,
                folderName: ArchiveFixture.folderName,
                fileContents: ArchiveFixture.fileContents
            )
            let zipURL = base.appendingPathComponent("Finder 压缩.zip")
            let dittoResult = try runTool(
                "/usr/bin/ditto",
                [
                    "-c", "-k", "--sequesterRsrc", "--keepParent",
                    stagingFolder.path, zipURL.path,
                ]
            )
            try #require(dittoResult.status == 0, "ditto fixture creation failed: \(dittoResult.stderrText)")

            // Prove the fixture really carries AppleDouble resource-fork noise that must be hidden.
            let rawNames = RawZIPBuilder.centralDirectoryNames(in: try Data(contentsOf: zipURL))
                .map { String(decoding: $0, as: UTF8.self) }
            #expect(rawNames.contains { $0.hasPrefix("__MACOSX/") }, "ditto --sequesterRsrc fixture should contain __MACOSX entries")
            #expect(rawNames.contains { $0.contains("/._") }, "ditto fixture should contain AppleDouble ._ entries")

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")

            // Root listing: __MACOSX is not exposed (matches bsdtar's listing behaviour).
            let rootItems = try await router.listAllItems(at: archiveRoot)
            expectNames(rootItems.map(\.name), equals: [ArchiveFixture.folderName], "ditto zip root")
            #expect(!rootItems.contains { $0.name == "__MACOSX" || $0.name.hasPrefix("._") })

            let folderURI = archiveRoot.appendingPathComponent(ArchiveFixture.folderName)
            let folderItems = try await router.listAllItems(at: folderURI)
            let folderNames = folderItems.map(\.name)
            expectNames(folderNames, equals: ArchiveFixture.topLevelNames, "ditto zip folder")
            expectCleanNames(folderNames, "ditto zip folder")
            #expect(!folderNames.contains { $0 == "__MACOSX" || $0.hasPrefix("._") || $0.contains("__MACOSX") })
            #expect(containsScalarExact(folderNames, ArchiveFixture.nfdFileName), "ditto NFD filename must stay decomposed")

            let byName = itemsByName(folderItems)

            // Single-entry extraction: Chinese, emoji and NFD names.
            for name in ["中文 文件.txt", ArchiveFixture.nfdFileName, "😀 emoji.txt", "a[1]*?b.txt"] {
                let item = try #require(byName[name], "missing ditto item \(name)")
                let expectedContent = try #require(ArchiveFixture.fileContents[name])
                let stream = try await router.openReadStream(at: item.uri)
                let data = try await readAllBytes(from: stream, chunkSize: 5)
                #expect(String(data: data, encoding: .utf8) == expectedContent, "ditto streamed bytes mismatch for \(name)")
                let materializedURL = try await router.materializeToLocalTemp(uri: item.uri)
                let materializedData = try Data(contentsOf: materializedURL)
                #expect(materializedData == Data(expectedContent.utf8), "ditto materialized bytes mismatch for \(name)")
                #expect(materializedURL.pathExtension == "txt", "ditto materialized cache must keep .txt for \(name)")
            }

            let nfdItem = try #require(byName[ArchiveFixture.nfdFileName])
            let nfdURL = try await router.materializeToLocalTemp(uri: nfdItem.uri)
            #expect(nfdURL.lastPathComponent.hasSuffix(ArchiveFixture.nfdFileName), "NFD cache filename must keep the decomposed name")
            #expect(nfdURL.lastPathComponent.unicodeScalars.contains { $0.value == 0x0301 }, "NFD cache filename must keep the combining acute scalar")

            // Full extraction: exact clean tree, no __MACOSX, no ._ files.
            let extractDir = base.appendingPathComponent("extracted-ditto", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            let extractedTree = relativePaths(under: extractDir)
            let expectedFiles = ArchiveFixture.fileContents
            expectTree(extractedTree, equals: expectedTree(files: expectedFiles, topFolder: ArchiveFixture.folderName), "ditto full extraction")
            expectCleanNames(Array(extractedTree), "ditto full extraction")
            #expect(!extractedTree.contains { path in
                path.contains("__MACOSX") || path.split(separator: "/").contains { $0.hasPrefix("._") }
            }, "extraction must not write AppleDouble noise")
            #expect(
                containsScalarExact(Array(extractedTree), "\(ArchiveFixture.folderName)/\(ArchiveFixture.nfdFileName)"),
                "extracted NFD filename must stay decomposed"
            )
            for (relativePath, content) in expectedFiles {
                try expectUTF8File(
                    extractDir.appendingPathComponent("\(ArchiveFixture.folderName)/\(relativePath)"),
                    equals: content,
                    "ditto extracted \(relativePath)"
                )
            }
            let extractedTopLevel = try FileManager.default.contentsOfDirectory(atPath: extractDir.path)
            expectNames(extractedTopLevel, equals: [ArchiveFixture.folderName], "ditto extracted top level")
        }
    }

    // MARK: 4. Non-ZIP .tar.gz: bsdtar listing parser, literal member extraction, full extract

    @Test("tar.gz with root-level Chinese and special names lists, streams, copies and extracts")
    func tarGzWithChineseAndSpecialNames() async throws {
        try await withTempDirectory { base in
            let stagingFolder = try makeStagingFolder(
                in: base,
                folderName: ArchiveFixture.folderName,
                fileContents: ArchiveFixture.fileContents
            )
            // Build a root-level archive (no enclosing folder) so `-leading.txt` and
            // `a[1]*?b.txt` are archive member names that begin with `-` / glob metacharacters.
            // `--` is required for bsdtar to accept the leading-dash member name literally.
            // Chinese + space archive filename also exercises archive:// host-path handling.
            let tarURL = base.appendingPathComponent("资料 备份.tar.gz")
            let tarResult = try runTool(
                "/usr/bin/bsdtar",
                ["-czf", tarURL.path, "--"] + ArchiveFixture.topLevelNames,
                currentDirectory: stagingFolder
            )
            try #require(tarResult.status == 0, "bsdtar fixture creation failed: \(tarResult.stderrText)")

            // Fixture sanity: the tar really contains root-level leading-dash / wildcard / NFD members.
            let rawListing = try runTool("/usr/bin/bsdtar", ["-tf", tarURL.path])
            try #require(rawListing.status == 0, "bsdtar -tf failed: \(rawListing.stderrText)")
            let fixtureNames = rawListing.stdoutText.split(separator: "\n").map(String.init)
            #expect(fixtureNames.contains("-leading.txt"), "fixture must have a root-level -leading.txt")
            #expect(fixtureNames.contains("a[1]*?b.txt"), "fixture must have a root-level a[1]*?b.txt")
            #expect(fixtureNames.contains(ArchiveFixture.nfdFileName), "fixture must have a root-level NFD name")

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: tarURL.path, innerPath: "")

            // Root listing: every top-level entry decoded from aligned bsdtar -tf/-tvf output.
            let rootItems = try await router.listAllItems(at: archiveRoot)
            let rootNames = rootItems.map(\.name)
            expectNames(rootNames, equals: ArchiveFixture.topLevelNames, "tar.gz root")
            expectCleanNames(rootNames, "tar.gz root")
            #expect(containsScalarExact(rootNames, ArchiveFixture.nfdFileName), "tar.gz NFD filename must stay decomposed")
            let byName = itemsByName(rootItems)

            // `-tf`/`-tvf` alignment must not strip " -> " or " link to " from regular file names.
            #expect(byName["arrow -> target.txt"] != nil, "name containing '->' was mangled")
            #expect(byName["link to notes.txt"] != nil, "name containing 'link to' was mangled")
            let leadingDashItem = try #require(byName["-leading.txt"], "leading-dash name missing")
            let wildcardItem = try #require(byName["a[1]*?b.txt"], "glob-metacharacter name missing")
            #expect(leadingDashItem.uri.archiveInnerPath == "-leading.txt")
            #expect(wildcardItem.uri.archiveInnerPath == "a[1]*?b.txt")
            let directoryItem = try #require(byName["目录"], "nested directory missing")
            #expect(directoryItem.isDirectory)

            // Single-entry streaming for EVERY top-level file. bsdtar must receive a glob-escaped
            // literal member pattern and `--` so `-leading.txt` and `a[1]*?b.txt` are not interpreted
            // (an unescaped `a[1]*?b.txt` fails with "Not found in archive"; a bare leading `-` is
            // parsed as an option without `--`).
            for (name, content) in ArchiveFixture.topLevelFileContents {
                let item = try #require(byName[name], "missing tar.gz item \(name)")
                #expect(item.uri.archiveInnerPath == name)
                #expect(item.size == Int64(content.utf8.count), "tar.gz size mismatch for \(name)")
                let stream = try await router.openReadStream(at: item.uri)
                let data = try await readAllBytes(from: stream, chunkSize: 7)
                #expect(String(data: data, encoding: .utf8) == content, "tar.gz streamed bytes mismatch for \(name)")
            }

            // Explicitly exercise the wildcard-unsafe, leading-dash and "link to" names through
            // materialize too (the streaming loop cached them; content must be identical).
            for name in ["a[1]*?b.txt", "-leading.txt", "link to notes.txt", "arrow -> target.txt"] {
                let item = try #require(byName[name], "missing tar.gz item \(name)")
                let expectedContent = try #require(ArchiveFixture.fileContents[name])
                let materializedURL = try await router.materializeToLocalTemp(uri: item.uri)
                let data = try Data(contentsOf: materializedURL)
                #expect(data == Data(expectedContent.utf8), "tar.gz materialized bytes mismatch for \(name)")
                #expect(materializedURL.pathExtension == "txt", "tar.gz materialized cache must keep .txt for \(name)")
                #expect(!materializedURL.lastPathComponent.contains("/"))
                #expect(!materializedURL.lastPathComponent.contains(".."))
            }
            let materializedLeadingDashURL = try await router.materializeToLocalTemp(uri: leadingDashItem.uri)
            #expect(
                materializedLeadingDashURL.lastPathComponent.hasSuffix("-leading.txt"),
                "leading-dash entry cache filename must keep its decoded name"
            )

            // Nested entry through a Chinese folder name.
            let nestedItems = try await router.listAllItems(at: directoryItem.uri)
            expectNames(nestedItems.map(\.name), equals: ["子目录.txt"], "tar.gz nested folder")
            let nestedItem = try #require(nestedItems.first)
            let nestedBytes = try await streamBytes(router, at: nestedItem.uri, chunkSize: 3)
            #expect(String(data: nestedBytes, encoding: .utf8) == "nested content\n")

            // VFSRouter.copy from a non-ZIP archive for wildcard + leading-dash names.
            let copyDir = base.appendingPathComponent("copied-from-tar", isDirectory: true)
            for name in ["a[1]*?b.txt", "-leading.txt"] {
                let item = try #require(byName[name], "missing tar.gz item \(name)")
                let destURL = copyDir.appendingPathComponent(name)
                try await router.copy(from: item.uri, to: FileURI.fileURL(destURL))
                let expectedContent = try #require(ArchiveFixture.fileContents[name])
                try expectUTF8File(destURL, equals: expectedContent, "tar.gz archive->local copy \(name)")
            }

            // Full extraction writes every special name and content correctly.
            let extractDir = base.appendingPathComponent("extracted-tar", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            let extractedTree = relativePaths(under: extractDir)
            expectTree(
                extractedTree,
                equals: expectedTree(files: ArchiveFixture.fileContents),
                "tar.gz full extraction"
            )
            expectCleanNames(Array(extractedTree), "tar.gz full extraction")
            #expect(
                containsScalarExact(Array(extractedTree), ArchiveFixture.nfdFileName),
                "tar.gz extracted NFD filename must stay decomposed"
            )
            for (relativePath, content) in ArchiveFixture.fileContents {
                try expectUTF8File(
                    extractDir.appendingPathComponent(relativePath),
                    equals: content,
                    "tar.gz extracted \(relativePath)"
                )
            }
        }
    }

    // MARK: 4b. ArchiveUtility.compress round-trips

    @Test("ArchiveUtility.compress round-trip preserves a Chinese folder and special file names")
    func compressRoundtripWithChineseFolder() async throws {
        try await withTempDirectory { base in
            let stagingFolder = try makeStagingFolder(
                in: base,
                folderName: ArchiveFixture.folderName,
                fileContents: ArchiveFixture.fileContents
            )
            let zipURL = base.appendingPathComponent("压缩 结果.zip")
            try await ArchiveUtility.compress(
                uris: [FileURI.fileURL(stagingFolder)],
                to: FileURI.fileURL(zipURL)
            )
            #expect(FileManager.default.fileExists(atPath: zipURL.path))

            // The zip tool must receive a clean UTF-8 environment: raw member names are UTF-8.
            let rawNames = RawZIPBuilder.centralDirectoryNames(in: try Data(contentsOf: zipURL))
                .map { String(decoding: $0, as: UTF8.self) }
            #expect(rawNames.contains("\(ArchiveFixture.folderName)/中文 文件.txt"), "compressed archive must store UTF-8 member names")
            #expect(rawNames.contains("\(ArchiveFixture.folderName)/e\u{0301}.txt"), "compressed archive must store the NFD name")
            #expect(!rawNames.contains { $0.hasPrefix("__MACOSX") }, "zip compress must not add AppleDouble entries")

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let rootItems = try await router.listAllItems(at: archiveRoot)
            expectNames(rootItems.map(\.name), equals: [ArchiveFixture.folderName], "compress round-trip root")

            let folderURI = archiveRoot.appendingPathComponent(ArchiveFixture.folderName)
            let folderItems = try await router.listAllItems(at: folderURI)
            let byName = itemsByName(folderItems)
            expectNames(folderItems.map(\.name), equals: ArchiveFixture.topLevelNames, "compress round-trip folder")
            expectCleanNames(folderItems.map(\.name), "compress round-trip folder")
            #expect(containsScalarExact(folderItems.map(\.name), ArchiveFixture.nfdFileName), "compress round-trip NFD filename must stay decomposed")

            let wildcardItem = try #require(byName["a[1]*?b.txt"])
            let streamed = try await streamBytes(router, at: wildcardItem.uri, chunkSize: 3)
            #expect(String(data: streamed, encoding: .utf8) == ArchiveFixture.fileContents["a[1]*?b.txt"])

            // Extract via the `file://` form of archiveURI (extract accepts both file:// and archive://).
            let extractDir = base.appendingPathComponent("extracted-compress", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(extractDir))
            let extractedTree = relativePaths(under: extractDir)
            expectTree(
                extractedTree,
                equals: expectedTree(files: ArchiveFixture.fileContents, topFolder: ArchiveFixture.folderName),
                "compress round-trip extraction"
            )
            expectCleanNames(Array(extractedTree), "compress round-trip extraction")
            #expect(
                containsScalarExact(Array(extractedTree), "\(ArchiveFixture.folderName)/\(ArchiveFixture.nfdFileName)"),
                "compress round-trip extracted NFD filename must stay decomposed"
            )
            for (relativePath, content) in ArchiveFixture.fileContents {
                try expectUTF8File(
                    extractDir.appendingPathComponent("\(ArchiveFixture.folderName)/\(relativePath)"),
                    equals: content,
                    "compress round-trip extracted \(relativePath)"
                )
            }
        }
    }

    @Test("ArchiveUtility.compress handles leading-dash, wildcard and Chinese file names in one archive")
    func compressHandlesLeadingDashAndWildcardNames() async throws {
        try await withTempDirectory { base in
            let stage = base.appendingPathComponent("compress-stage", isDirectory: true)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            let files: [String: String] = [
                "-leading.txt": "leading dash content\n",
                "a[1]*?b.txt": "wildcard content\n",
                "link to notes.txt": "link content\n",
                "中文 文件.txt": "chinese content\n",
            ]
            for (name, content) in files {
                try Data(content.utf8).write(to: stage.appendingPathComponent(name), options: .atomic)
            }
            let zipURL = base.appendingPathComponent("special-names.zip")
            let sourceURIs = files.keys.sorted().map { FileURI.fileURL(stage.appendingPathComponent($0)) }
            try await ArchiveUtility.compress(uris: sourceURIs, to: FileURI.fileURL(zipURL))

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let rootItems = try await router.listAllItems(at: archiveRoot)
            expectNames(rootItems.map(\.name), equals: Array(files.keys), "compress special names root")
            expectCleanNames(rootItems.map(\.name), "compress special names root")

            let byName = itemsByName(rootItems)
            for (name, content) in files {
                let item = try #require(byName[name], "missing compressed item \(name)")
                let data = try await streamBytes(router, at: item.uri, chunkSize: 5)
                #expect(String(data: data, encoding: .utf8) == content, "compress round-trip content mismatch for \(name)")
            }

            let extractDir = base.appendingPathComponent("extracted-special", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            let extractedTree = relativePaths(under: extractDir)
            expectTree(extractedTree, equals: expectedTree(files: files), "compress special names extraction")
            for (name, content) in files {
                try expectUTF8File(extractDir.appendingPathComponent(name), equals: content, "compress special names extracted \(name)")
            }
        }
    }

    // MARK: 5. Materialized-entry cache robustness

    @Test("materializeToLocalTemp cache is stable, safe, flat and invalidates on content/archive change")
    func materializeCacheStableSafeAndInvalidated() async throws {
        try await withTempDirectory { base in
            let v1Content = "cache-v1"
            let nestedSameBasenameContent = "nested-same-basename"
            let docxContent = "docx-v1"
            let v2Content = "cache-v2" // same byte length as v1Content, so only content + mtime change.

            func buildCacheArchive(firstFileContent: String) throws -> Data {
                try RawZIPBuilder.build([
                    RawZIPEntry.utf8File("cache/数据 文件.txt", content: firstFileContent, method: .store),
                    RawZIPEntry.utf8File("cache/nested/数据 文件.txt", content: nestedSameBasenameContent, method: .store),
                    RawZIPEntry.utf8File("cache/nested/报告 2024.docx", content: docxContent, method: .store),
                ])
            }

            let archiveURL = base.appendingPathComponent("cache-archive.zip")
            let v1Data = try buildCacheArchive(firstFileContent: v1Content)
            #expect(v1Data == (try buildCacheArchive(firstFileContent: v1Content)), "raw ZIP fixture builder must be deterministic")
            try v1Data.write(to: archiveURL, options: .atomic)

            let router = VFSRouter(registerDefaults: true)
            let provider = ArchiveFileProvider()
            let archiveRoot = FileURI.archive(filePath: archiveURL.path, innerPath: "")
            let cacheDirURI = archiveRoot.appendingPathComponent("cache")

            let cacheItems = try await router.listAllItems(at: cacheDirURI)
            let cacheByName = itemsByName(cacheItems)
            let aItem = try #require(cacheByName["数据 文件.txt"], "missing cache/数据 文件.txt")
            let nestedURI = cacheDirURI.appendingPathComponent("nested")
            let nestedItems = try await router.listAllItems(at: nestedURI)
            let nestedByName = itemsByName(nestedItems)
            let bItem = try #require(nestedByName["数据 文件.txt"], "missing nested 数据 文件.txt")
            let cItem = try #require(nestedByName["报告 2024.docx"], "missing nested 报告 2024.docx")

            // 1) Repeated materialize calls return the same cached URL and correct bytes.
            let aURL1 = try await router.materializeToLocalTemp(uri: aItem.uri)
            let aURL2 = try await router.materializeToLocalTemp(uri: aItem.uri)
            let aURLFromFreshProvider = try await provider.materializeToLocalTemp(uri: aItem.uri)
            #expect(aURL1 == aURL2, "materializeToLocalTemp must be stable for the same entry")
            #expect(aURL1 == aURLFromFreshProvider, "cache key must be deterministic across provider instances")
            #expect(FileManager.default.fileExists(atPath: aURL1.path))
            let aData1 = try Data(contentsOf: aURL1)
            #expect(aData1 == Data(v1Content.utf8), "cached content mismatch")

            // 2) Cache filename: SHA-256 key prefix + decoded last component, flat dir, extension kept,
            //    no traversal or nested entry path in the filename.
            let aName = aURL1.lastPathComponent
            #expect(aURL1.path.hasPrefix(FileManager.default.temporaryDirectory.path), "cache must live under the temp directory")
            #expect(aName.range(of: #"^[0-9a-f]{64}-"#, options: .regularExpression) != nil, "cache key must be a deterministic SHA-256 hex prefix, got \(aName)")
            #expect(aName.hasSuffix("数据 文件.txt"), "cache filename must keep the decoded last component, got \(aName)")
            #expect(!aName.contains("/"), "cache filename must not contain a path separator")
            #expect(!aName.contains(".."), "cache filename must not contain traversal segments")
            #expect(aURL1.standardizedFileURL.pathComponents.allSatisfy { $0 != ".." })
            #expect(aName != ".." && aName != ".")
            #expect(!aName.contains("cache-archive"), "cache filename must not embed the host archive path")

            // 3) Different entries -> distinct URLs, even with the same basename. Cache is flat.
            let bURL = try await router.materializeToLocalTemp(uri: bItem.uri)
            let cURL = try await router.materializeToLocalTemp(uri: cItem.uri)
            #expect(bURL != aURL1, "different entries with the same basename must not share a cache URL")
            #expect(cURL != aURL1)
            #expect(cURL != bURL)
            #expect(aURL1.deletingLastPathComponent() == bURL.deletingLastPathComponent(), "cache files must share one flat directory")
            #expect(aURL1.deletingLastPathComponent() == cURL.deletingLastPathComponent(), "nested entry cache must be flat too")
            #expect(bURL.lastPathComponent.hasSuffix("数据 文件.txt"))
            #expect(bURL.lastPathComponent != aName, "same basename still needs a distinct hash prefix")
            #expect(try Data(contentsOf: bURL) == Data(nestedSameBasenameContent.utf8), "nested entry content mismatch")
            #expect(try Data(contentsOf: cURL) == Data(docxContent.utf8), "docx entry content mismatch")

            let cName = cURL.lastPathComponent
            #expect(cName.range(of: #"^[0-9a-f]{64}-"#, options: .regularExpression) != nil)
            #expect(cName.hasSuffix("报告 2024.docx"), "cache filename must keep decoded .docx name, got \(cName)")
            #expect(cURL.pathExtension == "docx", "cache filename must keep the extension")
            #expect(!cName.contains("nested"), "cache filename must not include parent directories")
            #expect(!cName.contains(".."))
            #expect(!cName.contains("/"))

            // 4) Modifying the archive (same size, new content, bumped mtime) invalidates the cache key
            //    and the in-memory index, so the new content is materialized.
            let v2Data = try buildCacheArchive(firstFileContent: v2Content)
            #expect(v2Data.count == v1Data.count, "cache invalidation fixture should keep the archive byte size identical to isolate mtime")
            try v2Data.write(to: archiveURL) // in place: same inode, same size, new bytes
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(120)],
                ofItemAtPath: archiveURL.path
            )

            let aURLAfterModification = try await router.materializeToLocalTemp(uri: aItem.uri)
            #expect(aURLAfterModification != aURL1, "archive modification must yield a distinct cache URL")
            let aDataAfter = try Data(contentsOf: aURLAfterModification)
            #expect(aDataAfter == Data(v2Content.utf8), "modified archive must materialize the new content")
            let staleData = try Data(contentsOf: aURL1)
            #expect(staleData == Data(v1Content.utf8), "the old cache file must remain intact under the old key")
            // The listing still resolves the same logical entry after the rewrite.
            let cacheItemsAfter = try await router.listAllItems(at: cacheDirURI)
            expectNames(cacheItemsAfter.map(\.name), equals: ["数据 文件.txt", "nested"], "cache dir listing after archive rewrite")

            // 5) A different archive path (byte-identical copy) yields a distinct cache key.
            let copyURL = base.appendingPathComponent("cache-archive-copy.zip")
            try FileManager.default.copyItem(at: archiveURL, to: copyURL)
            let copyRoot = FileURI.archive(filePath: copyURL.path, innerPath: "")
            let copyCacheItems = try await router.listAllItems(at: copyRoot.appendingPathComponent("cache"))
            let copyAItem = try #require(itemsByName(copyCacheItems)["数据 文件.txt"])
            let copyAURL = try await router.materializeToLocalTemp(uri: copyAItem.uri)
            #expect(copyAURL != aURLAfterModification, "different archive path must yield a distinct cache URL")
            let copyAData = try Data(contentsOf: copyAURL)
            #expect(copyAData == Data(v2Content.utf8), "copied archive materialization content mismatch")

            // 6) Cache file extension preserved for the Chinese/space names too.
            #expect(aURLAfterModification.pathExtension == "txt")
            #expect(copyAURL.pathExtension == "txt")
        }
    }

    // MARK: 6. ZIP with only file entries (no explicit directory records)

    @Test("ZIP without explicit directory entries synthesizes folders and supports navigation/extraction")
    func zipWithoutDirectoryEntriesSynthesizesFolders() async throws {
        try await withTempDirectory { base in
            let files: [String: String] = [
                "single.txt": "single file\n",
                "无目录/嵌套/深层.txt": "deep file\n",
                "无目录/另一层/文件.txt": "other file\n",
            ]
            let entries: [RawZIPEntry] = [
                RawZIPEntry.utf8File("single.txt", content: "single file\n", method: .store),
                RawZIPEntry.utf8File("无目录/嵌套/深层.txt", content: "deep file\n", method: .store),
                RawZIPEntry.utf8File("无目录/另一层/文件.txt", content: "other file\n", method: .deflate),
            ]
            let zipData = try RawZIPBuilder.build(entries)
            // Fixture sanity: only file entries, no directory records at all.
            let rawNames = RawZIPBuilder.centralDirectoryNames(in: zipData)
                .map { String(decoding: $0, as: UTF8.self) }
            #expect(rawNames == ["single.txt", "无目录/嵌套/深层.txt", "无目录/另一层/文件.txt"])
            #expect(!rawNames.contains { $0.hasSuffix("/") }, "fixture must not contain explicit directory entries")
            let zipURL = base.appendingPathComponent("no-dir-entries.zip")
            try zipData.write(to: zipURL, options: .atomic)

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")

            // Root: synthesized 无目录 folder + plain file.
            let rootItems = try await router.listAllItems(at: archiveRoot)
            expectNames(rootItems.map(\.name), equals: ["single.txt", "无目录"], "no-dir zip root")
            expectCleanNames(rootItems.map(\.name), "no-dir zip root")
            let rootByName = itemsByName(rootItems)
            let singleItem = try #require(rootByName["single.txt"])
            #expect(!singleItem.isDirectory)
            let synthesizedFolder = try #require(rootByName["无目录"])
            #expect(synthesizedFolder.isDirectory, "missing intermediate folder must be synthesized")
            let synthesizedMeta = try await router.metadata(for: synthesizedFolder.uri)
            #expect(synthesizedMeta.isDirectory)

            // Navigate into the synthesized folder and a synthesized nested folder.
            let folderURI = archiveRoot.appendingPathComponent("无目录")
            let folderItems = try await router.listAllItems(at: folderURI)
            expectNames(folderItems.map(\.name), equals: ["另一层", "嵌套"], "no-dir zip 无目录")
            let allIntermediatesAreFolders = folderItems.allSatisfy { $0.isDirectory }
            #expect(allIntermediatesAreFolders, "all synthesized intermediates must be folders")
            let folderByName = itemsByName(folderItems)

            let nestedURI = folderURI.appendingPathComponent("嵌套")
            let nestedItems = try await router.listAllItems(at: nestedURI)
            expectNames(nestedItems.map(\.name), equals: ["深层.txt"], "no-dir zip 无目录/嵌套")
            let deepItem = try #require(nestedItems.first)
            #expect(!deepItem.isDirectory)
            #expect(deepItem.uri.archiveInnerPath == "无目录/嵌套/深层.txt")
            #expect(deepItem.size == Int64("deep file\n".utf8.count))
            let deepData = try await streamBytes(router, at: deepItem.uri, chunkSize: 3)
            #expect(String(data: deepData, encoding: .utf8) == "deep file\n")

            let otherURI = folderURI.appendingPathComponent("另一层")
            let otherItems = try await router.listAllItems(at: otherURI)
            expectNames(otherItems.map(\.name), equals: ["文件.txt"], "no-dir zip 无目录/另一层")
            let otherItem = try #require(otherItems.first)
            #expect(otherItem.uri.archiveInnerPath == "无目录/另一层/文件.txt")
            let otherURL = try await router.materializeToLocalTemp(uri: otherItem.uri)
            #expect(otherURL.pathExtension == "txt")
            #expect(try Data(contentsOf: otherURL) == Data("other file\n".utf8))

            // `metadata` on a synthesized intermediate directory works.
            let nestedDirItem = try #require(folderByName["嵌套"])
            #expect(nestedDirItem.isDirectory)
            let nestedDirMeta = try await router.metadata(for: nestedDirItem.uri)
            #expect(nestedDirMeta.isDirectory)

            // Extraction also creates the missing intermediate directories.
            let extractDir = base.appendingPathComponent("extracted-no-dir-entries", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            let extractedTree = relativePaths(under: extractDir)
            expectTree(extractedTree, equals: expectedTree(files: files), "no-dir zip extraction")
            for (relativePath, expected) in files {
                try expectUTF8File(extractDir.appendingPathComponent(relativePath), equals: expected, "no-dir zip extracted \(relativePath)")
            }
        }
    }
}

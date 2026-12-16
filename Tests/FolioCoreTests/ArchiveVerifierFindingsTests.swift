import Foundation
import Testing
@testable import FolioCore

// MARK: - Lead-owned edge regressions found by independent verification
//
// Two edge cases not covered by the main audit suite:
//   * P0-02: compressing a folder into a ZIP located inside that same folder must not sweep the
//     staging directory / Info-ZIP `zi*` temp into the archive.
//   * P2-01: a tar member whose whole name is whitespace (`" "`) must survive `-tf`/`-tvf`
//     alignment and be listed, streamed and extracted like any other name.

private func verifierToolEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env.removeValue(forKey: "LC_ALL")
    env.removeValue(forKey: "LC_CTYPE")
    env["LANG"] = "en_US.UTF-8"
    env["LC_CTYPE"] = "UTF-8"
    env["LC_MESSAGES"] = "C"
    env["LC_TIME"] = "C"
    env["TZ"] = "UTC"
    return env
}

@discardableResult
private func runVerifierTool(
    _ executable: String,
    _ arguments: [String],
    currentDirectory: URL? = nil
) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = verifierToolEnvironment()
    if let currentDirectory { process.currentDirectoryURL = currentDirectory }
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

private func verifierRelativePaths(under root: URL) -> Set<String> {
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: []
    ) else { return [] }
    var paths = Set<String>()
    let base = root.standardizedFileURL.path
    for case let url as URL in enumerator {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { continue }
        paths.insert(String(path.dropFirst(base.count + 1)))
    }
    return paths
}

private func verifierReadAll(_ stream: any FileReadStream) async throws -> Data {
    var data = Data()
    while true {
        let chunk = try await stream.read(maxLength: 7)
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    try await stream.close()
    return data
}

private func verifierLE16(_ value: UInt16) -> Data {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Data($0) }
}

private func verifierLE32(_ value: UInt32) -> Data {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Data($0) }
}

/// Minimal stored-method ZIP builder (no extra fields) for raw member-name collision fixtures.
private func verifierRawStoreZIP(_ entries: [(name: String, content: String)]) -> Data {
    var output = Data()
    var central = Data()
    for entry in entries {
        let name = Data(entry.name.utf8)
        let content = Data(entry.content.utf8)
        let crc = zipCRC32(content)
        let offset = UInt32(output.count)
        output += verifierLE32(0x0403_4b50)
        output += verifierLE16(20)
        output += verifierLE16(0x0800) // UTF-8 flag
        output += verifierLE16(0) // store
        output += verifierLE16(0)
        output += verifierLE16(0)
        output += verifierLE32(crc)
        output += verifierLE32(UInt32(content.count))
        output += verifierLE32(UInt32(content.count))
        output += verifierLE16(UInt16(name.count))
        output += verifierLE16(0)
        output += name
        output += content

        central += verifierLE32(0x0201_4b50)
        central += verifierLE16((3 << 8) | 20)
        central += verifierLE16(20)
        central += verifierLE16(0x0800)
        central += verifierLE16(0)
        central += verifierLE16(0)
        central += verifierLE16(0)
        central += verifierLE32(crc)
        central += verifierLE32(UInt32(content.count))
        central += verifierLE32(UInt32(content.count))
        central += verifierLE16(UInt16(name.count))
        central += verifierLE16(0)
        central += verifierLE16(0)
        central += verifierLE16(0)
        central += verifierLE16(0)
        central += verifierLE32(0o100644 << 16)
        central += verifierLE32(offset)
        central += name
    }
    let centralOffset = UInt32(output.count)
    output += central
    output += verifierLE32(0x0605_4b50)
    output += verifierLE16(0)
    output += verifierLE16(0)
    output += verifierLE16(UInt16(entries.count))
    output += verifierLE16(UInt16(entries.count))
    output += verifierLE32(UInt32(central.count))
    output += verifierLE32(centralOffset)
    output += verifierLE16(0)
    return output
}

@Suite("Archive Verifier Findings Regressions")
struct ArchiveVerifierFindingsTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioArchiveVerifierTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try await body(base)
    }

    @Test("P0-02: compressing a folder into a ZIP inside that folder excludes staging/temp members")
    func compressIntoSourceFolderExcludesStaging() async throws {
        try await withTempDirectory { base in
            let project = base.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: project.appendingPathComponent("sub"), withIntermediateDirectories: true)
            let fileContents = [
                "a.txt": "A",
                "sub/b.txt": "B"
            ]
            for (relative, content) in fileContents {
                try Data(content.utf8).write(to: project.appendingPathComponent(relative), options: .atomic)
            }

            let requested = project.appendingPathComponent("out.zip")
            let actual = try await ArchiveUtility.compress(
                uris: [FileURI.fileURL(project)],
                to: FileURI.fileURL(requested)
            )
            let actualURL = try #require(actual.localFileURL)
            #expect(actualURL.lastPathComponent == "out.zip", "destination was free, so it keeps its name")
            let reader = try ZIPArchiveReader(url: actualURL)
            let memberPaths = reader.entries.map(\.normalizedPath)
            #expect(!memberPaths.contains { $0.contains(".folio-compress") || $0.contains("archive.zip") || $0.contains("zi") },
                    "archive must not contain staging or zip-internal temp members: \(memberPaths)")
            #expect(Set(memberPaths) == ["project", "project/a.txt", "project/sub", "project/sub/b.txt"],
                    "archive should contain only the source tree: \(memberPaths)")
            #expect(try Data(contentsOf: project.appendingPathComponent("a.txt")) == Data("A".utf8))
            #expect(try Data(contentsOf: project.appendingPathComponent("sub/b.txt")) == Data("B".utf8))
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: project.path)) ?? []
            #expect(!leftovers.contains { $0.hasPrefix(".folio-compress") }, "no staging dir may remain in source: \(leftovers)")
            let baseEntries = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
            #expect(!baseEntries.contains { $0.hasPrefix(".folio-compress") }, "no staging dir may remain in base: \(baseEntries)")
        }
    }

    @Test("P0-02: multi-parent compress with destination inside a source folder excludes staging")
    func multiParentCompressIntoSourceFolderExcludesStaging() async throws {
        try await withTempDirectory { base in
            let project = base.appendingPathComponent("project", isDirectory: true)
            let other = base.appendingPathComponent("other", isDirectory: true)
            try FileManager.default.createDirectory(at: project.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try Data("A".utf8).write(to: project.appendingPathComponent("a.txt"))
            try Data("B".utf8).write(to: project.appendingPathComponent("sub/b.txt"))
            try Data("O".utf8).write(to: other.appendingPathComponent("o.txt"))

            let requested = project.appendingPathComponent("out.zip")
            let actual = try await ArchiveUtility.compress(
                uris: [
                    FileURI.fileURL(project),
                    FileURI.fileURL(other.appendingPathComponent("o.txt"))
                ],
                to: FileURI.fileURL(requested)
            )
            let actualURL = try #require(actual.localFileURL)
            let reader = try ZIPArchiveReader(url: actualURL)
            let memberPaths = reader.entries.map(\.normalizedPath)
            #expect(!memberPaths.contains { $0.contains(".folio-compress") || $0.contains("archive.zip") },
                    "multi-parent archive must not include staging: \(memberPaths)")
            #expect(Set(memberPaths) == ["o.txt", "project", "project/a.txt", "project/sub", "project/sub/b.txt"],
                    "unexpected archive members: \(memberPaths)")
            #expect(try Data(contentsOf: project.appendingPathComponent("a.txt")) == Data("A".utf8))
            #expect(try Data(contentsOf: other.appendingPathComponent("o.txt")) == Data("O".utf8))
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: project.path)) ?? []
            #expect(!leftovers.contains { $0.hasPrefix(".folio-compress") }, "no staging dir may remain: \(leftovers)")
        }
    }

    @Test("P2-01: whitespace-only tar member name is listed, streamed and extracted")
    func tarWhitespaceOnlyMemberName() async throws {
        try await withTempDirectory { base in
            let staging = base.appendingPathComponent("staging", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let files: [String: String] = [
                " ": "SPACEONLY",
                " a.txt": "LEAD",
                "a.txt ": "TRAIL",
                "a.txt": "PLAIN"
            ]
            for (name, content) in files {
                try Data(content.utf8).write(to: staging.appendingPathComponent(name), options: .atomic)
            }
            let tarURL = base.appendingPathComponent("spaces.tar.gz")
            let createStatus = try runVerifierTool(
                "/usr/bin/bsdtar",
                ["-czf", tarURL.path, "--"] + files.keys.sorted(),
                currentDirectory: staging
            )
            try #require(createStatus == 0)

            let router = VFSRouter(registerDefaults: true)
            let root = FileURI.archive(filePath: tarURL.path, innerPath: "")
            let items = try await router.listAllItems(at: root)
            let names = Set(items.map(\.name))
            #expect(names == Set(files.keys), "all spaced names including a whitespace-only member must be listed: \(names.map { $0.debugDescription })")

            for (name, content) in files {
                let item = try #require(items.first { $0.name == name }, "missing tar member \(name.debugDescription)")
                let data = try await verifierReadAll(router.openReadStream(at: item.uri))
                #expect(String(data: data, encoding: .utf8) == content, "streamed content mismatch for \(name.debugDescription)")
            }

            let out = base.appendingPathComponent("extracted", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: root, to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            #expect(verifierRelativePaths(under: outURL) == Set(files.keys),
                    "extraction must create every spaced name: \((try? FileManager.default.contentsOfDirectory(atPath: outURL.path)) ?? [])")
            for (name, content) in files {
                let data = try Data(contentsOf: outURL.appendingPathComponent(name))
                #expect(String(data: data, encoding: .utf8) == content, "extracted content mismatch for \(name.debugDescription)")
            }
        }
    }

    @Test("P1-02: a file member and a same-name child directory both survive listing and extraction in either order")
    func fileAndChildCollisionPreserved() async throws {
        try await withTempDirectory { base in
            let orders: [[(name: String, content: String)]] = [
                [("x", "FILE"), ("x/y.txt", "CHILD")],
                [("x/y.txt", "CHILD"), ("x", "FILE")]
            ]
            for (orderIndex, entries) in orders.enumerated() {
                let zipURL = base.appendingPathComponent("collide-\(orderIndex).zip")
                try verifierRawStoreZIP(entries).write(to: zipURL)

                let router = VFSRouter(registerDefaults: true)
                let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
                let rootItems = try await router.listAllItems(at: root)
                #expect(Set(rootItems.map(\.name)) == ["x", "x (2)"],
                        "file x must be renamed while x becomes the child folder: \(rootItems.map(\.name))")
                let folder = try #require(rootItems.first { $0.name == "x" })
                #expect(folder.isDirectory)
                let file = try #require(rootItems.first { $0.name == "x (2)" })
                #expect(!file.isDirectory)

                let childItems = try await router.listAllItems(at: folder.uri)
                #expect(childItems.map(\.name) == ["y.txt"])
                let child = try #require(childItems.first)
                #expect(try await verifierReadAll(router.openReadStream(at: child.uri)) == Data("CHILD".utf8))
                #expect(try await verifierReadAll(router.openReadStream(at: file.uri)) == Data("FILE".utf8))

                let out = base.appendingPathComponent("collide-out-\(orderIndex)", isDirectory: true)
                let actual = try await ArchiveUtility.extract(archiveURI: root, to: FileURI.fileURL(out))
                let outURL = try #require(actual.localFileURL)
                #expect(verifierRelativePaths(under: outURL) == ["x", "x/y.txt", "x (2)"])
                #expect(try Data(contentsOf: outURL.appendingPathComponent("x (2)")) == Data("FILE".utf8),
                        "the file member's content must not be replaced by the child's implicit directory")
                #expect(try Data(contentsOf: outURL.appendingPathComponent("x/y.txt")) == Data("CHILD".utf8))
            }

            // A renamed file must also avoid an implicit parent directory used by another member
            // (`x (2)/z.txt`): file x becomes `x (3)` so `x (2)` stays a folder.
            let residualOrders: [[(name: String, content: String)]] = [
                [("x", "FILE"), ("x/y.txt", "CHILD"), ("x (2)/z.txt", "Z")],
                [("x (2)/z.txt", "Z"), ("x", "FILE"), ("x/y.txt", "CHILD")]
            ]
            for (orderIndex, entries) in residualOrders.enumerated() {
                let zipURL = base.appendingPathComponent("residual-\(orderIndex).zip")
                try verifierRawStoreZIP(entries).write(to: zipURL)
                let router = VFSRouter(registerDefaults: true)
                let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
                let rootItems = try await router.listAllItems(at: root)
                #expect(Set(rootItems.map(\.name)) == ["x", "x (2)", "x (3)"],
                        "file x must become x (3) when x (2) is an implicit folder: \(rootItems.map(\.name))")
                let fileItem = try #require(rootItems.first { $0.name == "x (3)" })
                #expect(try await verifierReadAll(router.openReadStream(at: fileItem.uri)) == Data("FILE".utf8))

                let out = base.appendingPathComponent("residual-out-\(orderIndex)", isDirectory: true)
                let actual = try await ArchiveUtility.extract(archiveURI: root, to: FileURI.fileURL(out))
                let outURL = try #require(actual.localFileURL)
                #expect(verifierRelativePaths(under: outURL) == ["x", "x (2)", "x (2)/z.txt", "x/y.txt", "x (3)"])
                #expect(try Data(contentsOf: outURL.appendingPathComponent("x (3)")) == Data("FILE".utf8))
                #expect(try Data(contentsOf: outURL.appendingPathComponent("x (2)/z.txt")) == Data("Z".utf8))
                #expect(try Data(contentsOf: outURL.appendingPathComponent("x/y.txt")) == Data("CHILD".utf8))
            }
        }
    }
}

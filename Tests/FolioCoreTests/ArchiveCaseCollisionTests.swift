import Foundation
import Testing
@testable import FolioCore

// MARK: - R2-11: case-insensitive archive member collisions
//
// On the default macOS APFS volume (case-insensitive), an archive containing `A.txt` + `a.txt`
// or file `Foo` + `foo/bar.txt` must not let the second member silently overwrite/delete the
// first. Disambiguation must fold case keys and the extraction commit must be exclusive.

private func caseLE16(_ value: UInt16) -> Data {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Data($0) }
}

private func caseLE32(_ value: UInt32) -> Data {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Data($0) }
}

/// Minimal stored-method ZIP builder supporting arbitrary relative names (including `/`).
private func caseRawZIP(_ entries: [(name: String, content: String)]) -> Data {
    var output = Data()
    var central = Data()
    for entry in entries {
        let name = Data(entry.name.utf8)
        let content = Data(entry.content.utf8)
        let crc = zipCRC32(content)
        let offset = UInt32(output.count)
        output += caseLE32(0x0403_4b50)
        output += caseLE16(20)
        output += caseLE16(0x0800)
        output += caseLE16(0)
        output += caseLE16(0)
        output += caseLE16(0)
        output += caseLE32(crc)
        output += caseLE32(UInt32(content.count))
        output += caseLE32(UInt32(content.count))
        output += caseLE16(UInt16(name.count))
        output += caseLE16(0)
        output += name
        output += content

        central += caseLE32(0x0201_4b50)
        central += caseLE16((3 << 8) | 20)
        central += caseLE16(20)
        central += caseLE16(0x0800)
        central += caseLE16(0)
        central += caseLE16(0)
        central += caseLE16(0)
        central += caseLE32(crc)
        central += caseLE32(UInt32(content.count))
        central += caseLE32(UInt32(content.count))
        central += caseLE16(UInt16(name.count))
        central += caseLE16(0)
        central += caseLE16(0)
        central += caseLE16(0)
        central += caseLE16(0)
        central += caseLE32(0o100644 << 16)
        central += caseLE32(offset)
        central += name
    }
    let centralOffset = UInt32(output.count)
    output += central
    output += caseLE32(0x0605_4b50)
    output += caseLE16(0)
    output += caseLE16(0)
    output += caseLE16(UInt16(entries.count))
    output += caseLE16(UInt16(entries.count))
    output += caseLE32(UInt32(central.count))
    output += caseLE32(centralOffset)
    output += caseLE16(0)
    return output
}

private func caseRelativePaths(under root: URL) -> Set<String> {
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: nil,
        options: []
    ) else { return [] }
    let base = root.standardizedFileURL.path
    var paths = Set<String>()
    for case let url as URL in enumerator {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { continue }
        paths.insert(String(path.dropFirst(base.count + 1)))
    }
    return paths
}

@Suite("Archive Case-Insensitive Collision Safety (R2-11)")
struct ArchiveCaseCollisionTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioCaseCollision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try await body(base)
    }

    @Test("R2-11: on a case-insensitive volume, file/file, file/folder and folder/folder case collisions all survive listing and extraction")
    func caseInsensitiveCollisionsPreserveEveryMember() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("case-collisions.zip")
            let entries: [(name: String, content: String)] = [
                ("A.txt", "UPPER"),
                ("a.txt", "lower"),
                ("Foo", "FILE-FOO"),
                ("foo/bar.txt", "CHILD"),
                ("Dir/x", "DX"),
                ("dir/y", "DY"),
                ("Dir/a", "DA1"),
                ("dir/a", "DA2"),
                ("Empty/", ""),
                ("empty/", "")
            ]
            try caseRawZIP(entries).write(to: zipURL)

            // Provider listing with explicit case-insensitive mode.
            let router = VFSRouter(registerDefaults: false)
            router.register(LocalFileProvider())
            router.register(ArchiveFileProvider(caseSensitive: false))
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let rootItems = try await router.listAllItems(at: root)
            let rootByName = Dictionary(uniqueKeysWithValues: rootItems.map { ($0.name, $0) })
            #expect(Set(rootByName.keys) == ["A.txt", "a (2).txt", "Foo (2)", "foo", "Dir", "Empty", "Empty (2)"],
                    "case-insensitive listing must fold and disambiguate every collision: \(rootItems.map(\.name))")

            let fooItems = try await router.listAllItems(at: try #require(rootByName["foo"]).uri)
            #expect(fooItems.map(\.name) == ["bar.txt"])
            let dirItems = try await router.listAllItems(at: try #require(rootByName["Dir"]).uri)
            #expect(Set(dirItems.map(\.name)) == ["x", "y", "a", "a (2)"],
                    "different-case folder prefixes merge into one canonical folder: \(dirItems.map(\.name))")

            // Whole extraction on the real volume (auto-detects APFS case-insensitivity).
            let out = base.appendingPathComponent("case-out", isDirectory: true)
            let actual = try await ArchiveUtility.extract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(out))
            let outURL = try #require(actual.localFileURL)
            let extracted = caseRelativePaths(under: outURL)
            #expect(extracted == [
                "Dir", "foo", "Empty", "Empty (2)", "A.txt", "a (2).txt", "Foo (2)", "foo/bar.txt",
                "Dir/x", "Dir/y", "Dir/a", "Dir/a (2)"
            ], "every member must land on a unique case-folded path: \(extracted.sorted())")
            let contents: [String: String] = [
                "A.txt": "UPPER",
                "a (2).txt": "lower",
                "Foo (2)": "FILE-FOO",
                "foo/bar.txt": "CHILD",
                "Dir/x": "DX",
                "Dir/y": "DY",
                "Dir/a": "DA1",
                "Dir/a (2)": "DA2"
            ]
            for (relative, expected) in contents {
                #expect(try String(contentsOf: outURL.appendingPathComponent(relative), encoding: .utf8) == expected,
                        "content mismatch for \(relative)")
            }

            // Direct reader extraction with explicit caseSensitive: false must produce the same plan.
            let readerOut = base.appendingPathComponent("reader-case-out", isDirectory: true)
            let reader = try ZIPArchiveReader(url: zipURL)
            try reader.extractAll(to: readerOut, caseSensitive: false)
            #expect(caseRelativePaths(under: readerOut) == extracted,
                    "reader and utility plans must agree: \(caseRelativePaths(under: readerOut).sorted())")

            // Explicit caseSensitive: true on a case-insensitive volume must refuse the second
            // conflicting member (exclusive commit) instead of silently overwriting the first.
            if !ArchiveNaming.volumeSupportsCaseSensitiveNames(for: base) {
                let forcedOut = base.appendingPathComponent("forced-sensitive-out", isDirectory: true)
                var forcedError: Error?
                do {
                    _ = try await ArchiveUtility.extract(
                        archiveURI: FileURI.fileURL(zipURL),
                        to: FileURI.fileURL(forcedOut),
                        caseSensitive: true
                    )
                } catch {
                    forcedError = error
                }
                #expect(forcedError != nil, "caseSensitive: true on a case-insensitive volume must not silently overwrite")
                #expect(!FileManager.default.fileExists(atPath: forcedOut.path),
                        "failed extraction must not leave a destination")
                let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? [])
                    .filter { $0.contains(".folio-extract") }
                #expect(leftovers.isEmpty, "failed extraction must clean staging: \(leftovers)")
            }
        }
    }

    @Test("R2-11: disambiguation differs correctly between caseSensitive true and false")
    func caseSensitiveModeSelection() {
        #expect(ArchiveNaming.disambiguatePaths(
            ["A.txt", "a.txt"],
            directoryFlags: [false, false],
            symlinkFlags: [false, false],
            caseSensitive: true
        ) == ["A.txt", "a.txt"], "case-sensitive volumes keep distinct case names")

        #expect(ArchiveNaming.disambiguatePaths(
            ["A.txt", "a.txt"],
            directoryFlags: [false, false],
            symlinkFlags: [false, false],
            caseSensitive: false
        ) == ["A.txt", "a (2).txt"], "case-insensitive volumes must disambiguate A.txt/a.txt")

        #expect(ArchiveNaming.disambiguatePaths(
            ["Foo", "foo/bar.txt"],
            directoryFlags: [false, false],
            symlinkFlags: [false, false],
            caseSensitive: true
        ) == ["Foo", "foo/bar.txt"], "file Foo and folder foo coexist on a case-sensitive volume")

        #expect(ArchiveNaming.disambiguatePaths(
            ["Foo", "foo/bar.txt"],
            directoryFlags: [false, false],
            symlinkFlags: [false, false],
            caseSensitive: false
        ) == ["Foo (2)", "foo/bar.txt"], "file Foo must be renamed away from implicit folder foo")

        #expect(ArchiveNaming.disambiguatePaths(
            ["Dir/x", "dir/y"],
            directoryFlags: [false, false],
            symlinkFlags: [false, false],
            caseSensitive: true
        ) == ["Dir/x", "dir/y"], "case-sensitive volume keeps two distinct folders")
    }

    @Test("R2-11: full Unicode case-fold collisions (ß/SS, ﬁ/fi, Σ/ς, ſ/s) are disambiguated on case-insensitive volumes")
    func unicodeCaseFoldCollisionsPreserveEveryMember() async throws {
        try await withTempDirectory { base in
            let zipURL = base.appendingPathComponent("unicode-casefold.zip")
            let entries: [(name: String, content: String)] = [
                ("ß.txt", "SS-FIRST"),
                ("SS.txt", "SS-SECOND"),
                ("ﬁle.txt", "FI-FIRST"),
                ("file.txt", "FI-SECOND"),
                ("Σ.txt", "SIGMA-FIRST"),
                ("ς.txt", "SIGMA-SECOND"),
                ("ſ.txt", "LONGS-FIRST"),
                ("s.txt", "LONGS-SECOND"),
                ("STRASSE", "FILE-STRASSE"),
                ("straße/child.txt", "CHILD-STRASSE"),
                ("ᲀ.txt", "ROUNDED-VE"),
                ("в.txt", "CYRILLIC-VE")
            ]
            try caseRawZIP(entries).write(to: zipURL)

            // These pairs are genuinely equal under APFS/HFS+ full case folding.
            #expect(ArchiveNaming.caseInsensitiveKey("ß.txt") == ArchiveNaming.caseInsensitiveKey("SS.txt"))
            #expect(ArchiveNaming.caseInsensitiveKey("ﬁle.txt") == ArchiveNaming.caseInsensitiveKey("file.txt"))
            #expect(ArchiveNaming.caseInsensitiveKey("Σ.txt") == ArchiveNaming.caseInsensitiveKey("ς.txt"))
            #expect(ArchiveNaming.caseInsensitiveKey("ſ.txt") == ArchiveNaming.caseInsensitiveKey("s.txt"))
            #expect(ArchiveNaming.caseInsensitiveKey("ᲀ.txt") == ArchiveNaming.caseInsensitiveKey("в.txt"),
                    "APFS/HFS+ folds Cyrillic Extended-C U+1C80 to modern в")

            let router = VFSRouter(registerDefaults: false)
            router.register(LocalFileProvider())
            router.register(ArchiveFileProvider(caseSensitive: false))
            let root = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let rootItems = try await router.listAllItems(at: root)
            let expectedNames: Set<String> = [
                "ß.txt", "SS (2).txt",
                "ﬁle.txt", "file (2).txt",
                "Σ.txt", "ς (2).txt",
                "ſ.txt", "s (2).txt",
                "STRASSE (2)", "straße",
                "ᲀ.txt", "в (2).txt"
            ]
            #expect(Set(rootItems.map(\.name)) == expectedNames,
                    "full-casefold collisions must be listed with unique names: \(rootItems.map(\.name))")

            let out = base.appendingPathComponent("unicode-casefold-out", isDirectory: true)
            let actual = try await ArchiveUtility.extract(
                archiveURI: FileURI.fileURL(zipURL),
                to: FileURI.fileURL(out),
                caseSensitive: false
            )
            let outURL = try #require(actual.localFileURL)
            let expectedPaths: Set<String> = expectedNames.union(["straße/child.txt"])
            #expect(caseRelativePaths(under: outURL) == expectedPaths,
                    "every full-casefold collision must land on a unique path: \(caseRelativePaths(under: outURL).sorted())")
            let contents: [String: String] = [
                "ß.txt": "SS-FIRST",
                "SS (2).txt": "SS-SECOND",
                "ﬁle.txt": "FI-FIRST",
                "file (2).txt": "FI-SECOND",
                "Σ.txt": "SIGMA-FIRST",
                "ς (2).txt": "SIGMA-SECOND",
                "ſ.txt": "LONGS-FIRST",
                "s (2).txt": "LONGS-SECOND",
                "STRASSE (2)": "FILE-STRASSE",
                "straße/child.txt": "CHILD-STRASSE",
                "ᲀ.txt": "ROUNDED-VE",
                "в (2).txt": "CYRILLIC-VE"
            ]
            for (relative, expected) in contents {
                #expect(try String(contentsOf: outURL.appendingPathComponent(relative), encoding: .utf8) == expected,
                        "content mismatch for \(relative)")
            }
        }
    }
}

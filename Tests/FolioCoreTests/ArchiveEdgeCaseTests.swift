import Foundation
import Testing
@testable import FolioCore

// MARK: - Lead-owned archive edge-case tests
//
// Complements ArchiveIntegrationTests with tricky member names that exercise the bsdtar
// list-unescaping / literal-pattern path and archive:// URIs containing the `!` delimiter:
//   * literal backslashes, tabs, newlines and control characters inside tar member names
//   * `!/` inside the host directory, archive filename and inner entry paths
//   * stable SHA-256 cache keys and safe cache filenames

private func archiveEdgeToolEnvironment() -> [String: String] {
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
private func runArchiveEdgeTool(
    _ executable: String,
    _ arguments: [String],
    currentDirectory: URL? = nil
) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = archiveEdgeToolEnvironment()
    if let currentDirectory {
        process.currentDirectoryURL = currentDirectory
    }
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

private func relativeFilePaths(under root: URL) -> Set<String> {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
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

private func edgeReadAll(_ stream: any FileReadStream) async throws -> Data {
    var data = Data()
    while true {
        let chunk = try await stream.read(maxLength: 3)
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    try await stream.close()
    return data
}

private func edgeLE16(_ value: UInt16) -> Data {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Data($0) }
}

private func edgeLE32(_ value: UInt32) -> Data {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Data($0) }
}

@Suite("Archive Edge-Case Tests")
struct ArchiveEdgeCaseTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioArchiveEdgeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try await body(base)
    }

    private func withTempDirectorySync(_ body: (URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioArchiveEdgeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    // MARK: 1. tar member names with backslash / control characters / arrow / link-to

    @Test("tar.gz with backslash, tab, newline and control characters lists and extracts literally")
    func tarControlCharactersRoundTrip() async throws {
        try await withTempDirectory { base in
            let staging = base.appendingPathComponent("staging", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

            let files: [String: String] = [
                "中文\\文件.txt": "chinese backslash content\n",
                "a\\b.txt": "ascii backslash content\n",
                "tab\there.txt": "tab content\n",
                "line\nbreak.txt": "newline content\n",
                "ctrl\u{01}.txt": "control content\n",
                "arrow -> target.txt": "arrow content\n",
                "link to notes.txt": "link content\n",
                "a[1]*?b.txt": "wildcard content\n",
                "-leading.txt": "dash content\n",
                "back\\nslash.txt": "literal backslash-n content\n"
            ]
            for (name, content) in files {
                try Data(content.utf8).write(to: staging.appendingPathComponent(name), options: .atomic)
            }

            // `bsdtar -czf archive -C staging .` stores names prefixed with "./" and emits the
            // tar format's own escaping for names containing backslashes/control characters.
            let tarURL = base.appendingPathComponent("edge names.tar.gz")
            let createStatus = try runArchiveEdgeTool(
                "/usr/bin/bsdtar",
                ["-czf", tarURL.path, "-C", staging.path, "."]
            )
            try #require(createStatus == 0)

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: tarURL.path, innerPath: "")
            let items = try await router.listAllItems(at: archiveRoot)
            let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
            #expect(Set(byName.keys) == Set(files.keys), "tar listing must preserve every special name")

            // Single-entry streaming must pass a glob-escaped literal pattern AND `--`.
            for (name, content) in files {
                let item = try #require(byName[name], "missing tar item \(name)")
                let stream = try await router.openReadStream(at: item.uri)
                let data = try await edgeReadAll(stream)
                #expect(String(data: data, encoding: .utf8) == content, "tar streamed bytes mismatch for \(name)")
            }

            let extractDir = base.appendingPathComponent("extracted", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            let tree = relativeFilePaths(under: extractDir)
            #expect(tree == Set(files.keys), "tar full extraction must reproduce every special name")

            for (name, content) in files {
                let extracted = extractDir.appendingPathComponent(name)
                let data = try Data(contentsOf: extracted)
                #expect(String(data: data, encoding: .utf8) == content, "tar extracted bytes mismatch for \(name)")
            }
        }
    }

    // MARK: 2. `!` in host folder / archive name / inner entry path + ZIP backslash name

    @Test("ZIP with ! in host folder, archive name and inner entry path lists, streams and extracts")
    func zipWithBangPathsAndBackslashNames() async throws {
        try await withTempDirectory { base in
            let hostFolder = base.appendingPathComponent("资料! 目录", isDirectory: true)
            let staging = hostFolder.appendingPathComponent("打包源", isDirectory: true)
            try FileManager.default.createDirectory(
                at: staging.appendingPathComponent("a!", isDirectory: true),
                withIntermediateDirectories: true
            )

            let files: [String: String] = [
                "中文 文件.txt": "chinese content\n",
                "a!/b.txt": "bang inner content\n",
                "back\\slash.txt": "zip backslash content\n",
                "arrow -> target.txt": "zip arrow content\n",
                "link to notes.txt": "zip link content\n",
                "%E4%B8%AD 百分号.txt": "percent literal content\n",
                "#? 符号.txt": "hash question content\n"
            ]
            for (relative, content) in files {
                let url = staging.appendingPathComponent(relative)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(content.utf8).write(to: url, options: .atomic)
            }

            let zipURL = hostFolder.appendingPathComponent("归档! 包.zip")
            // `-nw --` keeps `!`, backslashes and spaces literal at creation time too.
            let createStatus = try runArchiveEdgeTool(
                "/usr/bin/zip",
                ["-r", "-y", "-nw", zipURL.path, "--"] + Array(files.keys).sorted(),
                currentDirectory: staging
            )
            try #require(createStatus == 0)

            // FileURI must keep the host/delimiter round-trip unambiguous with `!` everywhere.
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            #expect(archiveRoot.archiveHostPath == zipURL.path)
            #expect(archiveRoot.archiveInnerPath == "")
            let bangDirURI = archiveRoot.appendingPathComponent("a!")
            #expect(bangDirURI.archiveInnerPath == "a!")
            #expect(bangDirURI.archiveHostPath == zipURL.path)

            let router = VFSRouter(registerDefaults: true)
            let rootItems = try await router.listAllItems(at: archiveRoot)
            let rootByName = Dictionary(uniqueKeysWithValues: rootItems.map { ($0.name, $0) })
            #expect(Set(rootByName.keys) == Set([
                "中文 文件.txt", "a!", "back\\slash.txt", "arrow -> target.txt", "link to notes.txt",
                "%E4%B8%AD 百分号.txt", "#? 符号.txt"
            ]))
            #expect(rootByName["a!"]?.isDirectory == true)

            // Entry named with `!/` inside the archive.
            let bangItems = try await router.listAllItems(at: bangDirURI)
            #expect(bangItems.map(\.name) == ["b.txt"])
            let bangItem = try #require(bangItems.first)
            #expect(bangItem.uri.archiveHostPath == zipURL.path)
            #expect(bangItem.uri.archiveInnerPath == "a!/b.txt")
            let bangData = try await edgeReadAll(router.openReadStream(at: bangItem.uri))
            #expect(String(data: bangData, encoding: .utf8) == "bang inner content\n")

            for name in [
                "中文 文件.txt", "back\\slash.txt", "arrow -> target.txt", "link to notes.txt",
                "%E4%B8%AD 百分号.txt", "#? 符号.txt"
            ] {
                let item = try #require(rootByName[name], "missing zip item \(name)")
                let data = try await edgeReadAll(router.openReadStream(at: item.uri))
                #expect(String(data: data, encoding: .utf8) == files[name], "zip streamed bytes mismatch for \(name)")
                let materialized = try await router.materializeToLocalTemp(uri: item.uri)
                #expect(try Data(contentsOf: materialized) == Data(files[name]!.utf8))
            }

            let extractDir = base.appendingPathComponent("extracted-zip", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            #expect(relativeFilePaths(under: extractDir) == Set(files.keys).union(["a!"]))
            let extractedBang = try Data(contentsOf: extractDir.appendingPathComponent("a!/b.txt"))
            #expect(String(data: extractedBang, encoding: .utf8) == "bang inner content\n")
        }
    }

    @Test("ArchiveUtility.compress merges items from multiple parent folders with clean names")
    func compressMultipleParents() async throws {
        try await withTempDirectory { base in
            let dirA = base.appendingPathComponent("文件夹 A", isDirectory: true)
            let dirB = base.appendingPathComponent("文件夹 B", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

            let files: [(url: URL, name: String, content: String)] = [
                (dirA.appendingPathComponent("中文 文件.txt"), "中文 文件.txt", "multi-parent chinese\n"),
                (dirB.appendingPathComponent("-leading.txt"), "-leading.txt", "multi-parent dash\n"),
                (dirB.appendingPathComponent("other 文件.txt"), "other 文件.txt", "multi-parent spaced\n")
            ]
            for file in files {
                try Data(file.content.utf8).write(to: file.url, options: .atomic)
            }

            let zipURL = base.appendingPathComponent("多目录 合并.zip")
            try await ArchiveUtility.compress(
                uris: files.map { FileURI.fileURL($0.url) },
                to: FileURI.fileURL(zipURL)
            )

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let rootItems = try await router.listAllItems(at: archiveRoot)
            let byName = Dictionary(uniqueKeysWithValues: rootItems.map { ($0.name, $0) })
            #expect(Set(byName.keys) == Set(files.map(\.name)), "multi-parent compress must store clean basenames")

            for file in files {
                let item = try #require(byName[file.name], "missing compressed item \(file.name)")
                let data = try await edgeReadAll(router.openReadStream(at: item.uri))
                #expect(String(data: data, encoding: .utf8) == file.content, "multi-parent streamed bytes mismatch for \(file.name)")
            }

            let extractDir = base.appendingPathComponent("extracted-multi", isDirectory: true)
            try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            #expect(relativeFilePaths(under: extractDir) == Set(files.map(\.name)))
            for file in files {
                let data = try Data(contentsOf: extractDir.appendingPathComponent(file.name))
                #expect(String(data: data, encoding: .utf8) == file.content, "multi-parent extracted bytes mismatch for \(file.name)")
            }
        }
    }

    @Test("ZIP symlink entries materialize as safe regular target text and never escape the cache")
    func zipSymlinkMaterializationIsSafe() async throws {
        try await withTempDirectory { base in
            let staging = base.appendingPathComponent("symlink-stage", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data("normal content\n".utf8).write(to: staging.appendingPathComponent("normal.txt"))
            try FileManager.default.createSymbolicLink(
                atPath: staging.appendingPathComponent("leak.txt").path,
                withDestinationPath: "/etc/hosts"
            )
            try FileManager.default.createSymbolicLink(
                atPath: staging.appendingPathComponent("inside.txt").path,
                withDestinationPath: "normal.txt"
            )

            let zipURL = base.appendingPathComponent("symlinks.zip")
            let createStatus = try runArchiveEdgeTool(
                "/usr/bin/zip",
                ["-r", "-y", "-nw", zipURL.path, "--", "normal.txt", "leak.txt", "inside.txt"],
                currentDirectory: staging
            )
            try #require(createStatus == 0)

            // Plant a stale/poisoned cache item at the exact key this entry will use: a symlink
            // pointing outside. A cache hit must never return or follow a symlink.
            let stamp = try #require(ArchiveFileStamp.read(atPath: zipURL.path))
            let cacheDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("FolioArchiveCache", isDirectory: true)
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let plantedKey = ArchiveCacheKey.hash(archivePath: zipURL.path, stamp: stamp, entryPath: "leak.txt")
            let plantedName = ArchiveCacheKey.safeCacheFileName(for: "leak.txt")
            let plantedURL = cacheDir.appendingPathComponent("\(plantedKey)-\(plantedName)")
            try? FileManager.default.removeItem(at: plantedURL)
            let outsideSecret = base.appendingPathComponent("outside-secret.txt")
            try Data("OUTSIDE SECRET CONTENT\n".utf8).write(to: outsideSecret)
            try FileManager.default.createSymbolicLink(
                atPath: plantedURL.path,
                withDestinationPath: outsideSecret.path
            )

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let rootItems = try await router.listAllItems(at: archiveRoot)
            let byName = Dictionary(uniqueKeysWithValues: rootItems.map { ($0.name, $0) })
            let leakItem = try #require(byName["leak.txt"])
            #expect(leakItem.isSymlink)

            // Reading/materializing a ZIP symlink must expose the stored target text, never follow
            // the link into the host filesystem (`/etc/hosts`).
            let leakData = try await edgeReadAll(router.openReadStream(at: leakItem.uri))
            #expect(String(data: leakData, encoding: .utf8) == "/etc/hosts")
            let materialized = try await router.materializeToLocalTemp(uri: leakItem.uri)
            let attrs = try FileManager.default.attributesOfItem(atPath: materialized.path)
            #expect((attrs[.type] as? FileAttributeType) != .typeSymbolicLink, "cache entry must be a regular file")
            let materializedData = try Data(contentsOf: materialized)
            #expect(String(data: materializedData, encoding: .utf8) == "/etc/hosts")
            #expect(!String(data: materializedData, encoding: .utf8)!.contains("localhost"), "must not leak /etc/hosts content")
            #expect(!String(data: materializedData, encoding: .utf8)!.contains("OUTSIDE SECRET"), "must not follow a poisoned cache symlink")
            #expect(materialized.pathExtension == "txt")
        }
    }

    @Test("Archive display paths whose host contains backslashes or shell punctuation resolve to the host archive")
    func archiveDisplayPathWithBackslashHost() throws {
        try withTempDirectorySync { base in
            // Host names with literal backslash / question mark / `!` are valid on APFS and are
            // exactly what FileURI.displayPath decodes to for Go-To-Path.
            let hosts = [
                base.appendingPathComponent("weird\\?arch! 包.zip"),
                base.appendingPathComponent("bang!/dir").appendingPathComponent("归档!.zip")
            ]
            for host in hosts {
                let parent = host.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                try Data("placeholder".utf8).write(to: host, options: .atomic)

                let innerURI = FileURI.archive(filePath: host.path, innerPath: "a!/b.txt")
                let resolvedInner = PathJumpResolver.resolve(innerURI.displayPath)
                #expect(resolvedInner.targetURI?.path == host.path, "inner display path must resolve host \(host.lastPathComponent)")

                let rootURI = FileURI.archive(filePath: host.path, innerPath: "")
                let resolvedRoot = PathJumpResolver.resolve(rootURI.displayPath)
                #expect(resolvedRoot.targetURI?.path == host.path, "root display path must resolve host \(host.lastPathComponent)")
            }
        }
    }

    @Test("Long non-BMP archive names keep working through the preview cache without filename overflow")
    func longEmojiArchiveNameMaterializes() async throws {
        try await withTempDirectory { base in
            let staging = base.appendingPathComponent("emoji-stage", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            // 95 emoji + ".txt" = 194 UTF-16 units. Prepending a 64-hex cache prefix used to
            // overflow the 255-unit filesystem filename limit (NSCocoaErrorDomain 514).
            let name = String(repeating: "😀", count: 95) + ".txt"
            let content = "long emoji content\n"
            try Data(content.utf8).write(to: staging.appendingPathComponent(name), options: .atomic)

            let zipURL = base.appendingPathComponent("long-emoji.zip")
            let createStatus = try runArchiveEdgeTool(
                "/usr/bin/zip",
                ["-r", "-y", "-nw", zipURL.path, "--", name],
                currentDirectory: staging
            )
            try #require(createStatus == 0)

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: archiveRoot)
            #expect(items.map(\.name) == [name])
            let item = try #require(items.first)
            let streamed = try await edgeReadAll(router.openReadStream(at: item.uri))
            #expect(String(data: streamed, encoding: .utf8) == content)
            let materialized = try await router.materializeToLocalTemp(uri: item.uri)
            #expect(materialized.lastPathComponent.utf16.count <= 255)
            #expect(materialized.lastPathComponent.hasSuffix(".txt"))
            #expect(try Data(contentsOf: materialized) == Data(content.utf8))
        }
    }

    @Test("A structurally valid fake EOCD inside an archive comment cannot hide the real directory")
    func fakeEOCDInCommentDoesNotHideRealEntries() async throws {
        try await withTempDirectory { base in
            let staging = base.appendingPathComponent("eocd-stage", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data("real content\n".utf8).write(to: staging.appendingPathComponent("real.txt"))

            let zipURL = base.appendingPathComponent("eocd-comment.zip")
            let createStatus = try runArchiveEdgeTool(
                "/usr/bin/zip",
                ["-r", "-y", "-nw", zipURL.path, "--", "real.txt"],
                currentDirectory: staging
            )
            try #require(createStatus == 0)
            var data = try Data(contentsOf: zipURL)
            #expect(data.count >= 22)
            let realEOCD = data.count - 22
            #expect(Array(data[realEOCD..<(realEOCD + 4)]) == [0x50, 0x4B, 0x05, 0x06])

            // Append an archive comment that ends with a 22-byte fake EOCD record. Its declared
            // central directory (`cdSize=10`, `cdOffset=total-10`) extends past the candidate
            // record itself, so it is structurally invalid and must be skipped in favour of the
            // real EOCD 25 bytes earlier. (The original reader accepted it and listed nothing.)
            let commentPrefix = Data("abc".utf8)
            let total = data.count + commentPrefix.count + 22
            var fake = Data([0x50, 0x4B, 0x05, 0x06])
            fake += edgeLE16(0) // disk
            fake += edgeLE16(0) // CD disk
            fake += edgeLE16(0) // entries on disk
            fake += edgeLE16(0) // total entries
            fake += edgeLE32(10) // CD size
            fake += edgeLE32(UInt32(total - 10)) // CD offset (past the fake candidate)
            fake += edgeLE16(0) // comment length
            #expect(fake.count == 22)

            // Patch the real EOCD comment length and append prefix + fake EOCD.
            let commentLength = UInt16(commentPrefix.count + fake.count)
            data.replaceSubrange((data.count - 2)..<data.count, with: edgeLE16(commentLength))
            data.append(commentPrefix)
            data.append(fake)
            try data.write(to: zipURL, options: .atomic)

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let items = try await router.listAllItems(at: archiveRoot)
            #expect(items.map(\.name) == ["real.txt"], "fake trailing EOCD must not hide real entries")
            let item = try #require(items.first)
            let content = try await edgeReadAll(router.openReadStream(at: item.uri))
            #expect(String(data: content, encoding: .utf8) == "real content\n")
        }
    }

    // MARK: 4. Encrypted archives

    @Test("Encrypted ZIP archives fail with a clear error instead of bsdtar passphrase prompts")
    func encryptedZIPFailsCleanly() async throws {
        try await withTempDirectory { base in
            let staging = base.appendingPathComponent("encrypted-stage", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data("top secret\n".utf8).write(to: staging.appendingPathComponent("secret.txt"))

            let zipURL = base.appendingPathComponent("encrypted.zip")
            let createStatus = try runArchiveEdgeTool(
                "/usr/bin/zip",
                ["-r", "-y", "-nw", "-P", "secret", zipURL.path, "--", "secret.txt"],
                currentDirectory: staging
            )
            try #require(createStatus == 0)

            let router = VFSRouter(registerDefaults: true)
            let archiveRoot = FileURI.archive(filePath: zipURL.path, innerPath: "")
            let rootItems = try await router.listAllItems(at: archiveRoot)
            #expect(rootItems.map(\.name) == ["secret.txt"], "encrypted ZIP names should still be listable")
            let item = try #require(rootItems.first)

            var streamError: VFSError?
            do {
                _ = try await edgeReadAll(router.openReadStream(at: item.uri))
            } catch let error as VFSError {
                streamError = error
            }
            guard case .archiveError(let streamMessage)? = streamError else {
                Issue.record("encrypted ZIP stream should fail with VFSError.archiveError, got \(String(describing: streamError))")
                return
            }
            #expect(streamMessage.contains("加密"))
            #expect(!streamMessage.contains("Enter passphrase"), "must not leak bsdtar passphrase prompt spam")
            #expect(streamMessage.count < 300, "error message must stay concise, got \(streamMessage.count) chars")

            let extractDir = base.appendingPathComponent("encrypted-out", isDirectory: true)
            var extractError: VFSError?
            do {
                try await ArchiveUtility.extract(archiveURI: archiveRoot, to: FileURI.fileURL(extractDir))
            } catch let error as VFSError {
                extractError = error
            }
            guard case .archiveError(let extractMessage)? = extractError else {
                Issue.record("encrypted ZIP extract should fail with VFSError.archiveError, got \(String(describing: extractError))")
                return
            }
            #expect(extractMessage.contains("加密"))
            #expect(!extractMessage.contains("Enter passphrase"))
            #expect(extractMessage.count < 300, "error message must stay concise, got \(extractMessage.count) chars")
            #expect(relativeFilePaths(under: extractDir).isEmpty, "encrypted archive must not write partial files")
        }
    }

    // MARK: 5. Cache key / filename helpers

    @Test("SHA-256 cache keys are stable, input-sensitive and safe for hostile entry names")
    func cacheKeyAndSafeFilenameHelpers() {
        let stampA = ArchiveFileStamp(size: 123, mtimeSeconds: 1_700_000_000, mtimeNanoseconds: 111, inode: 42)
        let stampB = ArchiveFileStamp(size: 123, mtimeSeconds: 1_700_000_001, mtimeNanoseconds: 111, inode: 42)
        let stampC = ArchiveFileStamp(size: 124, mtimeSeconds: 1_700_000_000, mtimeNanoseconds: 111, inode: 42)
        let stampD = ArchiveFileStamp(size: 123, mtimeSeconds: 1_700_000_000, mtimeNanoseconds: 112, inode: 42)
        let pathA = "/tmp/archive-a.zip"
        let pathB = "/tmp/archive-b.zip"
        let entryA = "目录/中文 文件.txt"
        let entryB = "目录/其他 文件.txt"

        let base = ArchiveCacheKey.hash(archivePath: pathA, stamp: stampA, entryPath: entryA)
        #expect(base.count == 64)
        #expect(base.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        #expect(base == ArchiveCacheKey.hash(archivePath: pathA, stamp: stampA, entryPath: entryA), "must be deterministic")
        #expect(base != ArchiveCacheKey.hash(archivePath: pathB, stamp: stampA, entryPath: entryA), "path must participate")
        #expect(base != ArchiveCacheKey.hash(archivePath: pathA, stamp: stampA, entryPath: entryB), "entry path must participate")
        #expect(base != ArchiveCacheKey.hash(archivePath: pathA, stamp: stampB, entryPath: entryA), "exact mtime seconds must participate")
        #expect(base != ArchiveCacheKey.hash(archivePath: pathA, stamp: stampD, entryPath: entryA), "mtime nanoseconds must participate")
        #expect(base != ArchiveCacheKey.hash(archivePath: pathA, stamp: stampC, entryPath: entryA), "size must participate")

        #expect(ArchiveCacheKey.safeCacheFileName(for: "目录/中文 文件.txt") == "中文 文件.txt")
        #expect(ArchiveCacheKey.safeCacheFileName(for: "a!/b.txt") == "b.txt")
        #expect(ArchiveCacheKey.safeCacheFileName(for: "..") == "file")
        #expect(ArchiveCacheKey.safeCacheFileName(for: "dir/.") == "file")
        #expect(ArchiveCacheKey.safeCacheFileName(for: "bad\u{01}name:file.txt") == "bad_name_file.txt")
        #expect(ArchiveCacheKey.safeCacheFileName(for: "a\\b.txt") == "a_b.txt")

        let longName = String(repeating: "长", count: 200) + ".docx"
        let safeLong = ArchiveCacheKey.safeCacheFileName(for: longName)
        #expect(safeLong.utf16.count <= 180)
        #expect(65 + safeLong.utf16.count <= 255, "cache filename including the 64-hex prefix must fit the filesystem limit")
        #expect(safeLong.hasSuffix(".docx"), "long names must keep their extension")
        #expect(!safeLong.contains("/"))
        #expect(!safeLong.contains(".."))

        // Non-BMP emoji are 2 UTF-16 units each; 95 emoji + ".txt" (194 units) used to overflow
        // the 255-unit filesystem limit once the 65-char hash prefix was prepended.
        let emojiLongName = String(repeating: "😀", count: 95) + ".txt"
        let safeEmoji = ArchiveCacheKey.safeCacheFileName(for: emojiLongName)
        #expect(safeEmoji.utf16.count <= 180)
        #expect(65 + safeEmoji.utf16.count <= 255)
        #expect(safeEmoji.hasSuffix(".txt"), "long emoji names must keep their extension")
        #expect(!safeEmoji.contains("/"))
        #expect(!safeEmoji.isEmpty)
    }
}

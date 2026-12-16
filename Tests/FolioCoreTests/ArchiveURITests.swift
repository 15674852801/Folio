import Testing
import Foundation
@testable import FolioCore

@Suite("Archive URI Tests")
struct ArchiveURITests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveURITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    /// Minimal empty ZIP end-of-central-directory payload so `FileURI.isArchiveFilename` paths
    /// reference a real file on disk during PathJumpResolver checks.
    private func writeEmptyZip(at url: URL) throws {
        try Data([0x50, 0x4B, 0x05, 0x06]).write(to: url)
    }

    // MARK: - 1. Chinese host + inner encode/decode

    @Test("Chinese host and inner paths encode to a percent-encoded URI and decode back to readable names")
    func chineseHostAndInnerRoundTrip() {
        let host = "/Users/张三/压缩包/项目 文档.zip"
        let inner = "中文目录/文件 名.txt"
        let uri = FileURI.archive(filePath: host, innerPath: inner)

        #expect(uri.scheme == .archive)
        #expect(uri.isArchive)
        #expect(!uri.isLocal)
        #expect(uri.localFileURL == nil)
        #expect(uri.rawValue.hasPrefix("archive:///Users/"))
        // Raw URI must be percent-encoded (no raw Chinese or spaces) and contain a single delimiter.
        #expect(!uri.rawValue.contains("张"))
        #expect(!uri.rawValue.contains(" "))
        #expect(uri.rawValue.contains("%E5%BC%A0%E4%B8%89"))
        #expect(uri.rawValue.components(separatedBy: "!/").count == 2)

        // Decoded accessors never leak percent-encoding.
        #expect(uri.archiveHostPath == host)
        #expect(uri.archiveInnerPath == inner)
        #expect(uri.path == "/中文目录/文件 名.txt")
        #expect(uri.lastPathComponent == "文件 名.txt")
        #expect(uri.pathExtension == "txt")
        #expect(uri.displayPath == "/Users/张三/压缩包/项目 文档.zip!/中文目录/文件 名.txt")
        #expect(!uri.displayPath.contains("%"))
        #expect(uri.description == uri.rawValue)

        // Round-trip through rawValue, string initializer, and archive factory.
        #expect(FileURI(rawValue: uri.rawValue) == uri)
        #expect(FileURI(uri.rawValue) == uri)
        #expect(FileURI.archive(filePath: host, innerPath: inner) == uri)

        // Breadcrumbs: human-readable titles, decoded URIs, single archive boundary.
        let crumbs = uri.breadcrumbs
        #expect(crumbs.map(\.title) == ["/", "Users", "张三", "压缩包", "项目 文档.zip", "中文目录", "文件 名.txt"])
        #expect(crumbs.map(\.isArchiveBoundary) == [false, false, false, false, true, false, false])
        #expect(crumbs[3].uri == FileURI.file("/Users/张三/压缩包"))
        #expect(crumbs[4].uri == FileURI.archive(filePath: host, innerPath: ""))
        #expect(crumbs[5].uri == FileURI.archive(filePath: host, innerPath: "中文目录"))
        #expect(crumbs.last?.uri == uri)
        #expect(Set(crumbs.map(\.id)).count == crumbs.count)

        // Parent navigation and root behavior.
        let dirURI = FileURI.archive(filePath: host, innerPath: "中文目录")
        let rootURI = FileURI.archive(filePath: host, innerPath: "")
        #expect(uri.deletingLastPathComponent == dirURI)
        #expect(dirURI.deletingLastPathComponent == rootURI)
        #expect(rootURI.deletingLastPathComponent == FileURI.file("/Users/张三/压缩包"))
        #expect(rootURI.lastPathComponent == "项目 文档.zip")
        #expect(rootURI.path == "/")
        #expect(rootURI.archiveInnerPath == "")
        #expect(rootURI.displayPath == "/Users/张三/压缩包/项目 文档.zip!/")
        #expect(rootURI.breadcrumbs.map(\.title) == ["/", "Users", "张三", "压缩包", "项目 文档.zip"])
        #expect(rootURI.breadcrumbs.last?.isArchiveBoundary == true)

        // Appending components rebuilds the same encoded URI.
        #expect(rootURI.appendingPathComponent("中文目录").appendingPathComponent("文件 名.txt") == uri)
    }

    // MARK: - 2. Special characters

    @Test("Spaces, emoji, #, ?, %, +, brackets, and & survive archive URI round-trips")
    func specialCharactersRoundTrip() {
        let host = "/tmp/空 格/#哈希?问号+加号%百分号&等号=😀/[方括号]/归档!.zip"
        let inner = "子 目录/文件#1?x+2%25&a=b!.txt"
        let uri = FileURI.archive(filePath: host, innerPath: inner)

        // Characters that would break URI parsing are percent-encoded; `+` stays literal so it
        // decodes back to `+` rather than a space.
        #expect(!uri.rawValue.contains(" "))
        #expect(!uri.rawValue.contains("#"))
        #expect(!uri.rawValue.contains("?"))
        #expect(!uri.rawValue.contains("😀"))
        #expect(!uri.rawValue.contains("归档"))
        #expect(!uri.rawValue.contains("["))
        #expect(!uri.rawValue.contains("]"))
        #expect(uri.rawValue.contains("%20"))
        #expect(uri.rawValue.contains("%23"))
        #expect(uri.rawValue.contains("%3F"))
        #expect(uri.rawValue.contains("%25"))
        #expect(uri.rawValue.contains("%5B"))
        #expect(uri.rawValue.contains("%5D"))
        #expect(uri.rawValue.contains("%F0%9F%98%80"))
        #expect(uri.rawValue.contains("+"))
        #expect(!uri.rawValue.contains("%2B"))
        #expect(uri.rawValue.components(separatedBy: "!/").count == 2)

        #expect(uri.archiveHostPath == host)
        #expect(uri.archiveInnerPath == inner)
        #expect(uri.displayPath == "\(host)!/\(inner)")
        #expect(FileURI(rawValue: uri.rawValue).archiveHostPath == host)
        #expect(FileURI(rawValue: uri.rawValue).archiveInnerPath == inner)

        #expect(uri.breadcrumbs.map(\.title) == [
            "/", "tmp", "空 格", "#哈希?问号+加号%百分号&等号=😀", "[方括号]", "归档!.zip",
            "子 目录", "文件#1?x+2%25&a=b!.txt"
        ])
        #expect(uri.breadcrumbs[5].isArchiveBoundary)
        #expect(uri.deletingLastPathComponent == FileURI.archive(filePath: host, innerPath: "子 目录"))
        #expect(FileURI.archive(filePath: host, innerPath: "子 目录").deletingLastPathComponent
            == FileURI.archive(filePath: host, innerPath: ""))
    }

    // MARK: - 3. `!/` delimiter ambiguity

    @Test("Literal ! in host folders and inner entries is escaped so the archive delimiter stays unambiguous")
    func bangDelimiterIsUnambiguous() {
        // Host directory named `foo!` and an inner entry path containing `!/`.
        let host = "/tmp/foo!/bar.zip"
        let inner = "a!/b.txt"
        let uri = FileURI.archive(filePath: host, innerPath: inner)

        #expect(uri.rawValue == "archive:///tmp/foo%21/bar.zip!/a%21/b.txt")
        #expect(uri.rawValue.components(separatedBy: "!/").count == 2)
        #expect(uri.archiveHostPath == host)
        #expect(uri.archiveInnerPath == inner)
        #expect(uri.displayPath == "/tmp/foo!/bar.zip!/a!/b.txt")
        #expect(uri.path == "/a!/b.txt")
        #expect(uri.lastPathComponent == "b.txt")

        #expect(uri.breadcrumbs.map(\.title) == ["/", "tmp", "foo!", "bar.zip", "a!", "b.txt"])
        #expect(uri.breadcrumbs.map(\.isArchiveBoundary) == [false, false, false, true, false, false])
        #expect(uri.breadcrumbs[3].uri == FileURI.archive(filePath: host, innerPath: ""))

        let dirURI = FileURI.archive(filePath: host, innerPath: "a!")
        let rootURI = FileURI.archive(filePath: host, innerPath: "")
        #expect(uri.deletingLastPathComponent == dirURI)
        #expect(dirURI.deletingLastPathComponent == rootURI)
        #expect(rootURI.deletingLastPathComponent == FileURI.file("/tmp/foo!"))
        #expect(rootURI.appendingPathComponent("a!").appendingPathComponent("b.txt") == uri)
        #expect(rootURI.displayPath == "/tmp/foo!/bar.zip!/")
        #expect(rootURI.archiveHostPath == host)
        #expect(rootURI.archiveInnerPath == "")

        // PathJumpResolver's scheme cleaning must not rewrite encoded `%21` or the delimiter.
        #expect(PathJumpResolver.cleanInput(uri.rawValue).cleaned == uri.rawValue)
    }

    @Test("Backward-compatible parsing recovers the host archive from legacy URIs with literal !")
    func legacyLiteralBangParsing() {
        // Older builds emitted literal `!` characters; a host archived under a `foo!` folder used
        // to produce `archive:///tmp/foo!/bar.zip!/…`, which the first-`!/` split misparsed.
        let legacy = FileURI(rawValue: "archive:///tmp/foo!/bar.zip!/a!/b.txt")
        #expect(legacy.archiveHostPath == "/tmp/foo!/bar.zip")
        #expect(legacy.archiveInnerPath == "a!/b.txt")
        #expect(legacy.displayPath == "/tmp/foo!/bar.zip!/a!/b.txt")

        let legacyRoot = FileURI(rawValue: "archive:///tmp/foo!/bar.zip!/")
        #expect(legacyRoot.archiveHostPath == "/tmp/foo!/bar.zip")
        #expect(legacyRoot.archiveInnerPath == "")
        #expect(legacyRoot.displayPath == "/tmp/foo!/bar.zip!/")

        // Literal `!` in the host archive filename itself (not followed by `/`) still parses.
        let legacyBangInName = FileURI(rawValue: "archive:///tmp/foo!bar.zip!/inner/x.txt")
        #expect(legacyBangInName.archiveHostPath == "/tmp/foo!bar.zip")
        #expect(legacyBangInName.archiveInnerPath == "inner/x.txt")

        // When the host is already archive-like, the first `!/` wins (matches old behavior).
        let legacyAmbiguous = FileURI(rawValue: "archive:///tmp/a.zip!/b.zip!/c")
        #expect(legacyAmbiguous.archiveHostPath == "/tmp/a.zip")
        #expect(legacyAmbiguous.archiveInnerPath == "b.zip!/c")

        // Legacy percent-encoded Chinese URIs decode to readable names.
        let legacyChinese = FileURI(rawValue: "archive:///tmp/%E4%B8%AD%E6%96%87.zip!/%E7%9B%AE%E5%BD%95/a.txt")
        #expect(legacyChinese.archiveHostPath == "/tmp/中文.zip")
        #expect(legacyChinese.archiveInnerPath == "目录/a.txt")
        #expect(legacyChinese.displayPath == "/tmp/中文.zip!/目录/a.txt")
    }

    // MARK: - 4. NFD

    @Test("NFD file names round-trip without Unicode normalization")
    func nfdRoundTrip() {
        let nfdName = "cafe\u{0301}"
        let nfdHost = "/tmp/\(nfdName).zip"
        let nfdInner = "\(nfdName)/\(nfdName) 文件.txt"
        let uri = FileURI.archive(filePath: nfdHost, innerPath: nfdInner)

        // `%CC%81` is the UTF-8 encoding of U+0301 COMBINING ACUTE ACCENT (NFD stays decomposed).
        #expect(uri.rawValue.contains("%CC%81"))
        #expect(Array((uri.archiveHostPath ?? "").unicodeScalars) == Array(nfdHost.unicodeScalars))
        #expect(Array((uri.archiveInnerPath ?? "").unicodeScalars) == Array(nfdInner.unicodeScalars))
        #expect(Array(uri.displayPath.unicodeScalars) == Array("\(nfdHost)!/\(nfdInner)".unicodeScalars))
        #expect(Array(FileURI(rawValue: uri.rawValue).displayPath.unicodeScalars) == Array(uri.displayPath.unicodeScalars))

        let crumbs = uri.breadcrumbs
        #expect(crumbs.count == 5)
        #expect(Array(crumbs[2].title.unicodeScalars) == Array("\(nfdName).zip".unicodeScalars))
        #expect(crumbs[2].isArchiveBoundary)
        #expect(Array(crumbs[3].title.unicodeScalars) == Array(nfdName.unicodeScalars))
        #expect(Array(crumbs[4].title.unicodeScalars) == Array("\(nfdName) 文件.txt".unicodeScalars))
    }

    // MARK: - 5. Finder path segments

    @Test("Finder path segments keep decoded titles, archive boundary, and external-volume roles")
    func finderPathSegmentsArchiveRoles() {
        let extHost = "/Volumes/外置盘/项目/演示 包.zip"
        let dirURI = FileURI.archive(filePath: extHost, innerPath: "目录")
        let fileURI = FileURI.archive(filePath: extHost, innerPath: "目录/中文.txt")

        let fileSegs = dirURI.finderPathSegments(
            selectedURI: fileURI,
            selectedIsDirectory: false,
            rootVolumeName: "Macintosh HD",
            localizedDirectoryName: { path in path == "/Volumes/外置盘" ? "外部磁盘" : nil }
        )
        #expect(fileSegs.map(\.title) == ["外部磁盘", "项目", "演示 包.zip", "目录", "中文.txt"])
        #expect(fileSegs.map(\.role) == [.externalVolume, .folder, .archiveBoundary, .folder, .file])
        #expect(fileSegs.last?.isNavigableContainer == false)
        #expect(fileSegs[0].uri == FileURI.file("/Volumes/外置盘"))
        #expect(fileSegs[1].uri == FileURI.file("/Volumes/外置盘/项目"))
        #expect(fileSegs[2].uri == FileURI.archive(filePath: extHost, innerPath: ""))
        #expect(fileSegs[3].uri == dirURI)
        #expect(fileSegs[4].uri == fileURI)

        // Trailing selected directory stays a navigable folder.
        let dirSegs = dirURI.finderPathSegments(
            selectedURI: dirURI,
            selectedIsDirectory: true,
            rootVolumeName: "Macintosh HD"
        )
        #expect(dirSegs.map(\.title) == ["外置盘", "项目", "演示 包.zip", "目录"])
        #expect(dirSegs.map(\.role) == [.externalVolume, .folder, .archiveBoundary, .folder])
        #expect(dirSegs.last?.isNavigableContainer == true)

        // Archive root with a selected trailing file.
        let rootURI = FileURI.archive(filePath: extHost, innerPath: "")
        let rootSegs = rootURI.finderPathSegments(
            selectedURI: FileURI.archive(filePath: extHost, innerPath: "说明.txt"),
            selectedIsDirectory: false,
            rootVolumeName: "Macintosh HD"
        )
        #expect(rootSegs.map(\.title) == ["外置盘", "项目", "演示 包.zip", "说明.txt"])
        #expect(rootSegs.map(\.role) == [.externalVolume, .folder, .archiveBoundary, .file])
        #expect(rootSegs.last?.isNavigableContainer == false)

        // Archive boundary as the first component (archive file directly under /Volumes).
        let directURI = FileURI.archive(filePath: "/Volumes/demo.zip", innerPath: "a/b.txt")
        let directSegs = directURI.finderPathSegments(rootVolumeName: "Macintosh HD")
        #expect(directSegs.map(\.title) == ["demo.zip", "a", "b.txt"])
        #expect(directSegs.map(\.role) == [.archiveBoundary, .folder, .folder])

        // Archive on the system volume expands from the root volume.
        let sysURI = FileURI.archive(filePath: "/Users/张三/演示.zip", innerPath: "a")
        let sysSegs = sysURI.finderPathSegments(rootVolumeName: "Macintosh HD")
        #expect(sysSegs.map(\.title) == ["Macintosh HD", "Users", "张三", "演示.zip", "a"])
        #expect(sysSegs.map(\.role) == [.rootVolume, .folder, .folder, .archiveBoundary, .folder])
    }

    // MARK: - 6. Shell escaping

    @Test("shellEscapedPath quotes decoded archive display paths and round-trips through cleanInput")
    func shellEscapedArchivePath() {
        let uri = FileURI.archive(filePath: "/tmp/中文 文件.zip", innerPath: "目录/文件 #1.txt")
        let escaped = uri.shellEscapedPath
        #expect(escaped == "'/tmp/中文 文件.zip!/目录/文件 #1.txt'")
        #expect(!escaped.contains("%E4"))
        #expect(PathJumpResolver.cleanInput(escaped).cleaned == uri.displayPath)
        #expect(PathJumpResolver.cleanInput(escaped).cleaningNotes.contains("已去除引号"))

        // Single quotes use POSIX `'\''` escaping (archive `!` always forces quoting).
        let quotedURI = FileURI.archive(filePath: "/tmp/it's 归档.zip", innerPath: "a b.txt")
        let quotedEscaped = quotedURI.shellEscapedPath
        #expect(quotedEscaped == "'/tmp/it'\\''s 归档.zip!/a b.txt'")
        let cleaned = PathJumpResolver.cleanInput(quotedEscaped)
        #expect(cleaned.cleaned == quotedURI.displayPath)
        #expect(cleaned.cleaningNotes.contains("已去除引号"))
        #expect(cleaned.cleaningNotes.contains("已还原转义字符"))

        let rootURI = FileURI.archive(filePath: "/tmp/demo.zip", innerPath: "")
        #expect(rootURI.shellEscapedPath == "'/tmp/demo.zip!/'")
    }

    // MARK: - 7. PathJumpResolver display-path regression

    @Test("Decoded archive display paths resolve the host archive as a local file, matching archive:// URIs")
    func archiveDisplayPathResolvesHostArchive() throws {
        try withTempDirectory { root in
            let folder = root.appendingPathComponent("项目 目录", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let zip = folder.appendingPathComponent("发布 包.zip")
            try writeEmptyZip(at: zip)

            let expectedHostURI = FileURI.fileURL(zip)
            let expectedFolderURI = FileURI.fileURL(folder)
            let archiveURI = FileURI.archive(filePath: zip.path, innerPath: "中文目录/说明.txt")
            let displayPath = archiveURI.displayPath

            #expect(PathJumpResolver.looksLikePath(displayPath))
            #expect(PathJumpResolver.cleanInput(displayPath).cleaned == displayPath)

            let res = PathJumpResolver.resolve(displayPath)
            #expect(res.kind == .file)
            #expect(res.targetURI == expectedHostURI)
            #expect(res.targetURI?.isArchive == false)
            #expect(res.destinationDirectoryURI == expectedFolderURI)
            #expect(res.highlightItemURI == expectedHostURI)
            #expect(res.displayName == "发布 包.zip")
            #expect(res.input.cleaned == displayPath)

            // Quoting the display path works the same way.
            #expect(PathJumpResolver.resolve("\"\(displayPath)\"").kind == .file)

            // Explicit archive:// URIs keep the exact same semantics.
            let explicit = PathJumpResolver.resolve(archiveURI.rawValue)
            #expect(explicit.kind == .file)
            #expect(explicit.targetURI == expectedHostURI)
            #expect(explicit.destinationDirectoryURI == expectedFolderURI)
            #expect(explicit.highlightItemURI == expectedHostURI)

            // Archive root display path (`/path/foo.zip!/`).
            let rootDisplay = FileURI.archive(filePath: zip.path, innerPath: "").displayPath
            #expect(PathJumpResolver.cleanInput(rootDisplay).cleaned == rootDisplay)
            let rootRes = PathJumpResolver.resolve(rootDisplay)
            #expect(rootRes.kind == .file)
            #expect(rootRes.targetURI == expectedHostURI)
            #expect(rootRes.destinationDirectoryURI == expectedFolderURI)
            #expect(PathJumpResolver.resolve("'\(rootDisplay)'").kind == .file)

            // Missing host archive -> .notFound on the host archive path with nearest existing parent.
            let missingDisplay = "\(folder.path)/不存在.zip!/inner/a.txt"
            let missingRes = PathJumpResolver.resolve(missingDisplay)
            #expect(missingRes.kind == .notFound)
            #expect(missingRes.targetURI == FileURI.file("\(folder.path)/不存在.zip"))
            #expect(missingRes.destinationDirectoryURI == expectedFolderURI)
            #expect(missingRes.highlightItemURI == nil)
            #expect(missingRes.displayName == "不存在.zip")
        }
    }

    @Test("Archive display paths with ! in the host folder resolve the correct host archive")
    func archiveDisplayPathWithBangHostFolder() throws {
        try withTempDirectory { root in
            let bangFolder = root.appendingPathComponent("foo!", isDirectory: true)
            try FileManager.default.createDirectory(at: bangFolder, withIntermediateDirectories: true)
            let zip = bangFolder.appendingPathComponent("bar.zip")
            try writeEmptyZip(at: zip)

            let archiveURI = FileURI.archive(filePath: zip.path, innerPath: "a!/b.txt")
            let displayPath = archiveURI.displayPath
            #expect(displayPath == "\(zip.path)!/a!/b.txt")

            let res = PathJumpResolver.resolve(displayPath)
            #expect(res.kind == .file)
            #expect(res.targetURI == FileURI.fileURL(zip))
            #expect(res.destinationDirectoryURI == FileURI.fileURL(bangFolder))
            #expect(res.highlightItemURI == FileURI.fileURL(zip))
            #expect(res.displayName == "bar.zip")

            // Explicit encoded archive:// URI resolves identically.
            let explicit = PathJumpResolver.resolve(archiveURI.rawValue)
            #expect(explicit.kind == .file)
            #expect(explicit.targetURI == FileURI.fileURL(zip))
            #expect(explicit.destinationDirectoryURI == FileURI.fileURL(bangFolder))
        }
    }

    @Test("Real local paths containing !/ still win over archive display-path interpretation")
    func localPathWithBangWinsOverArchiveDisplayPath() throws {
        try withTempDirectory { root in
            // A real folder whose name looks archive-ish plus a trailing `!` (e.g. `literal.zip!`).
            let literalFolder = root.appendingPathComponent("literal.zip!", isDirectory: true)
            try FileManager.default.createDirectory(at: literalFolder, withIntermediateDirectories: true)
            let note = literalFolder.appendingPathComponent("note.txt")
            try "hello".write(to: note, atomically: true, encoding: .utf8)

            let res = PathJumpResolver.resolve(note.path)
            #expect(res.kind == .file)
            #expect(res.targetURI == FileURI.fileURL(note))
            #expect(res.destinationDirectoryURI == FileURI.fileURL(literalFolder))
            #expect(res.highlightItemURI == FileURI.fileURL(note))

            // A real folder named `foo!` whose child is not an archive: the host candidate
            // (`/…/foo`) is not archive-like, so local resolution is used.
            let bangFolder = root.appendingPathComponent("foo!", isDirectory: true)
            try FileManager.default.createDirectory(at: bangFolder, withIntermediateDirectories: true)
            let innerFile = bangFolder.appendingPathComponent("plain.txt")
            try "plain".write(to: innerFile, atomically: true, encoding: .utf8)

            let plainRes = PathJumpResolver.resolve(innerFile.path)
            #expect(plainRes.kind == .file)
            #expect(plainRes.targetURI == FileURI.fileURL(innerFile))

            // A real folder named `dir!` addressed with a trailing slash still resolves as a folder.
            let bangDir = root.appendingPathComponent("dir!", isDirectory: true)
            try FileManager.default.createDirectory(at: bangDir, withIntermediateDirectories: true)
            let bangDirRes = PathJumpResolver.resolve(bangDir.path + "/")
            #expect(bangDirRes.kind == .directory)
            #expect(bangDirRes.destinationDirectoryURI == FileURI.fileURL(bangDir))

            // A real file whose name ends in `!`, addressed with a trailing slash, still resolves
            // as that local file (trailing-slash normalization keeps its previous behavior).
            let bangFile = root.appendingPathComponent("file!")
            try "x".write(to: bangFile, atomically: true, encoding: .utf8)
            let bangFileRes = PathJumpResolver.resolve(bangFile.path + "/")
            #expect(bangFileRes.kind == .file)
            #expect(bangFileRes.targetURI == FileURI.fileURL(bangFile))
        }
    }
}

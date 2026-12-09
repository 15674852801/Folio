import Testing
import Foundation
@testable import FolioCore

@Suite("PathJumpResolver Tests")
struct PathJumpResolverTests {
    private func withTempDirectory(_ body: (URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("PathJumpResolverTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    // MARK: - 1. looksLikePath

    @Test("looksLikePath recognizes absolute, tilde, VFS schemes, optional quotes, and relative toggle")
    func looksLikePathChecks() {
        // Reject empty / whitespace / multi-line
        #expect(!PathJumpResolver.looksLikePath(""))
        #expect(!PathJumpResolver.looksLikePath("   \t  "))
        #expect(!PathJumpResolver.looksLikePath("/tmp/a\n/tmp/b"))
        #expect(!PathJumpResolver.looksLikePath("/tmp/a\r"))
        #expect(!PathJumpResolver.looksLikePath("/tmp/a\n"))

        // Absolute & tilde & quotes
        #expect(PathJumpResolver.looksLikePath("/"))
        #expect(PathJumpResolver.looksLikePath("/Users/alice/Documents"))
        #expect(PathJumpResolver.looksLikePath("  \"/Users/alice/My Docs\"  "))
        #expect(PathJumpResolver.looksLikePath("'/Users/alice/My Docs'"))
        #expect(PathJumpResolver.looksLikePath("~"))
        #expect(PathJumpResolver.looksLikePath("~/Desktop"))
        #expect(PathJumpResolver.looksLikePath("\"~/Desktop/note.md\""))
        #expect(!PathJumpResolver.looksLikePath("~approx500ms"))

        // Supported VFS schemes
        #expect(PathJumpResolver.looksLikePath("file:///Users/alice/a.txt"))
        #expect(PathJumpResolver.looksLikePath("FILE:///Users/alice/a.txt"))
        #expect(PathJumpResolver.looksLikePath("sftp://prod/var/log"))
        #expect(PathJumpResolver.looksLikePath("webdav://cloud.example.com/docs"))
        #expect(PathJumpResolver.looksLikePath("s3://my-bucket/assets"))
        #expect(PathJumpResolver.looksLikePath("smb://nas.local/media"))
        #expect(PathJumpResolver.looksLikePath("archive:///tmp/demo.zip!/a.txt"))

        // Unsupported schemes & bare scheme prefixes & non-paths
        #expect(!PathJumpResolver.looksLikePath("https://example.com/path"))
        #expect(!PathJumpResolver.looksLikePath("http://localhost:8080"))
        #expect(!PathJumpResolver.looksLikePath("file://"))
        #expect(!PathJumpResolver.looksLikePath("sftp://"))
        #expect(!PathJumpResolver.looksLikePath("hello world"))
        #expect(!PathJumpResolver.looksLikePath("README.md"))
        #expect(!PathJumpResolver.looksLikePath(".env"))

        // Relative paths
        #expect(!PathJumpResolver.looksLikePath(".", allowRelative: false))
        #expect(!PathJumpResolver.looksLikePath("..", allowRelative: false))
        #expect(!PathJumpResolver.looksLikePath("./src", allowRelative: false))
        #expect(!PathJumpResolver.looksLikePath("../README.md", allowRelative: false))

        #expect(PathJumpResolver.looksLikePath(".", allowRelative: true))
        #expect(PathJumpResolver.looksLikePath("..", allowRelative: true))
        #expect(PathJumpResolver.looksLikePath("./src", allowRelative: true))
        #expect(PathJumpResolver.looksLikePath("../README.md", allowRelative: true))
        #expect(PathJumpResolver.looksLikePath("\"./src/main.swift\"", allowRelative: true))
        #expect(!PathJumpResolver.looksLikePath(".gitignore", allowRelative: true))
        #expect(!PathJumpResolver.looksLikePath("src/main.swift", allowRelative: true))
    }

    // MARK: - 2. cleanInput

    @Test("cleanInput strips quotes, decodes file://, unescapes shell escapes, expands tilde, resolves relative, strips editor line numbers, and normalizes slashes")
    func cleanInputAllTransformations() throws {
        try withTempDirectory { root in
            let subDir = root.appendingPathComponent("sub", isDirectory: true)
            let spacedDir = root.appendingPathComponent("My Docs (2025)", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: spacedDir, withIntermediateDirectories: true)

            let swiftFile = subDir.appendingPathComponent("App.swift")
            try "let x = 1\n".write(to: swiftFile, atomically: true, encoding: .utf8)

            let specialFile = spacedDir.appendingPathComponent("report [final] & notes'1.txt")
            try "ok".write(to: specialFile, atomically: true, encoding: .utf8)

            let literalColonFile = subDir.appendingPathComponent("log:42")
            try "colon".write(to: literalColonFile, atomically: true, encoding: .utf8)

            let literalBackslashFile = subDir.appendingPathComponent("keep\\ space.txt")
            try "bs".write(to: literalBackslashFile, atomically: true, encoding: .utf8)

            // 1. Whitespace + double quotes + trailing/duplicate slashes
            let quoted = PathJumpResolver.cleanInput("  \"\(subDir.path)///\"  \n")
            #expect(quoted.cleaned == subDir.path)
            #expect(quoted.cleaningNotes == ["已去除引号"])

            // Single quotes & Folio shellEscapedPath round-trip (`'\''`)
            let shellEscaped = FileURI.fileURL(specialFile).shellEscapedPath
            let unquotedSingle = PathJumpResolver.cleanInput(shellEscaped)
            #expect(unquotedSingle.cleaned == specialFile.path)
            #expect(unquotedSingle.cleaningNotes.contains("已去除引号"))
            #expect(unquotedSingle.cleaningNotes.contains("已还原转义字符"))

            // Two separate quoted strings must not have outer quotes stripped
            let twoQuoted = PathJumpResolver.cleanInput("\"/tmp/a\" \"/tmp/b\"")
            #expect(twoQuoted.cleaned == "\"/tmp/a\" \"/tmp/b\"")
            #expect(!twoQuoted.cleaningNotes.contains("已去除引号"))

            // 2. file:// decoding (percent-encoding, localhost, Unicode)
            let encodedURL = specialFile.absoluteString
            let decoded = PathJumpResolver.cleanInput(encodedURL)
            #expect(decoded.cleaned == specialFile.path)
            #expect(decoded.cleaningNotes == ["已解码 file://"])

            let localhostFileURL = PathJumpResolver.cleanInput("file://localhost/tmp/hello%20world/%E6%96%87%E6%A1%A3.txt")
            #expect(localhostFileURL.cleaned == "/tmp/hello world/文档.txt")
            #expect(localhostFileURL.cleaningNotes == ["已解码 file://"])

            // 3. POSIX shell backslash unescaping
            let escapedInput = "\(root.path)/My\\ Docs\\ \\(2025\\)/report\\ \\[final\\]\\ \\&\\ notes\\'1.txt"
            let unescaped = PathJumpResolver.cleanInput(escapedInput)
            #expect(unescaped.cleaned == specialFile.path)
            #expect(unescaped.cleaningNotes == ["已还原转义字符"])

            // Escaped punctuation for non-existent path still unescapes when verbatim doesn't exist
            let escapedMissing = PathJumpResolver.cleanInput("/tmp/Missing\\ Folder/a\\;b\\#c\\$d\\,e\\\\f")
            #expect(escapedMissing.cleaned == "/tmp/Missing Folder/a;b#c$d,e\\f")
            #expect(escapedMissing.cleaningNotes == ["已还原转义字符"])

            // Verbatim file with literal backslash is NOT unescaped
            let verbatimBackslash = PathJumpResolver.cleanInput(literalBackslashFile.path)
            #expect(verbatimBackslash.cleaned == literalBackslashFile.path)
            #expect(!verbatimBackslash.cleaningNotes.contains("已还原转义字符"))

            // 4. Tilde expansion
            let homePath = FileManager.default.homeDirectoryForCurrentUser.path
            let tildeOnly = PathJumpResolver.cleanInput("~")
            #expect(tildeOnly.cleaned == homePath)
            #expect(tildeOnly.cleaningNotes == ["已展开 ~"])

            let tildeSub = PathJumpResolver.cleanInput("~/Desktop/")
            #expect(tildeSub.cleaned == "\(homePath)/Desktop")
            #expect(tildeSub.cleaningNotes == ["已展开 ~"])

            // 5. Relative path resolution against local baseDirectoryURI
            let baseURI = FileURI.fileURL(subDir)
            let relDot = PathJumpResolver.cleanInput(".", baseDirectoryURI: baseURI)
            #expect(relDot.cleaned == subDir.path)
            #expect(relDot.cleaningNotes == ["已解析相对路径"])

            let relParent = PathJumpResolver.cleanInput("..", baseDirectoryURI: baseURI)
            #expect(relParent.cleaned == root.path)
            #expect(relParent.cleaningNotes == ["已解析相对路径"])

            let relFile = PathJumpResolver.cleanInput("./App.swift", baseDirectoryURI: baseURI)
            #expect(relFile.cleaned == swiftFile.path)
            #expect(relFile.cleaningNotes == ["已解析相对路径"])

            let relUpSibling = PathJumpResolver.cleanInput("../My Docs (2025)/", baseDirectoryURI: baseURI)
            #expect(relUpSibling.cleaned == spacedDir.path)
            #expect(relUpSibling.cleaningNotes == ["已解析相对路径"])

            // Relative path without local baseDirectoryURI stays unresolved
            let relRemoteBase = PathJumpResolver.cleanInput("./App.swift", baseDirectoryURI: FileURI("sftp://host/var"))
            #expect(relRemoteBase.cleaned == "./App.swift")
            #expect(!relRemoteBase.cleaningNotes.contains("已解析相对路径"))

            // 6. Editor :line and :line:col suffix stripping
            let withLine = PathJumpResolver.cleanInput("\(swiftFile.path):42")
            #expect(withLine.cleaned == swiftFile.path)
            #expect(withLine.cleaningNotes == ["已剥离行号"])

            let withLineCol = PathJumpResolver.cleanInput("\(swiftFile.path):42:18")
            #expect(withLineCol.cleaned == swiftFile.path)
            #expect(withLineCol.cleaningNotes == ["已剥离行号"])

            // Existing file whose real name ends in `:42` is kept intact
            let verbatimColon = PathJumpResolver.cleanInput(literalColonFile.path)
            #expect(verbatimColon.cleaned == literalColonFile.path)
            #expect(!verbatimColon.cleaningNotes.contains("已剥离行号"))

            // Adding `:99` after `log:42` strips only `:99` and finds `log:42`
            let colonFileWithLine = PathJumpResolver.cleanInput("\(literalColonFile.path):99")
            #expect(colonFileWithLine.cleaned == literalColonFile.path)
            #expect(colonFileWithLine.cleaningNotes == ["已剥离行号"])

            // Nonexistent file with `:42` does NOT strip `:42`
            let missingWithLine = PathJumpResolver.cleanInput("\(subDir.path)/NoSuchFile.swift:42")
            #expect(missingWithLine.cleaned == "\(subDir.path)/NoSuchFile.swift:42")
            #expect(!missingWithLine.cleaningNotes.contains("已剥离行号"))

            // 7. Root slash and scheme `://` preserved
            #expect(PathJumpResolver.cleanInput("///").cleaned == "/")
            #expect(PathJumpResolver.cleanInput("sftp://prod//var//log/").cleaned == "sftp://prod/var/log")
            #expect(PathJumpResolver.cleanInput("sftp://prod/").cleaned == "sftp://prod/")
            #expect(PathJumpResolver.cleanInput("archive:///tmp//demo.zip!/").cleaned == "archive:///tmp/demo.zip!/")

            // Combined: quoted + file:// + :line:col
            let combined = PathJumpResolver.cleanInput("\"\(swiftFile.absoluteString):10:5\"")
            #expect(combined.cleaned == swiftFile.path)
            #expect(combined.cleaningNotes == ["已去除引号", "已解码 file://", "已剥离行号"])
        }
    }

    // MARK: - 3. resolve (files, folders, archives, packages, hidden, symlinks, notFound, remote)

    @Test("resolve distinguishes regular directories, regular files, archives, and macOS packages")
    func resolveFilesDirectoriesArchivesAndPackages() throws {
        try withTempDirectory { root in
            let folder = root.appendingPathComponent("Projects", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let file = folder.appendingPathComponent("notes.md")
            try "# Notes".write(to: file, atomically: true, encoding: .utf8)

            let zipFile = folder.appendingPathComponent("release.zip")
            try Data([0x50, 0x4B, 0x05, 0x06]).write(to: zipFile)

            let tarGzFile = folder.appendingPathComponent("backup.tar.gz")
            try Data([0x1F, 0x8B]).write(to: tarGzFile)

            let appBundle = folder.appendingPathComponent("Demo.app", isDirectory: true)
            let appContents = appBundle.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: appContents, withIntermediateDirectories: true)

            let xcodeproj = folder.appendingPathComponent("Sample.xcodeproj", isDirectory: true)
            try FileManager.default.createDirectory(at: xcodeproj, withIntermediateDirectories: true)

            let bundlePkg = folder.appendingPathComponent("Plugin.bundle", isDirectory: true)
            try FileManager.default.createDirectory(at: bundlePkg, withIntermediateDirectories: true)

            let spacedZip = folder.appendingPathComponent("my release.zip")
            try Data([0x50, 0x4B, 0x05, 0x06]).write(to: spacedZip)

            let folderURI = FileURI.fileURL(folder)

            // Regular directory
            let dirRes = PathJumpResolver.resolve(folder.path)
            #expect(dirRes.kind == .directory)
            #expect(dirRes.targetURI == folderURI)
            #expect(dirRes.destinationDirectoryURI == folderURI)
            #expect(dirRes.highlightItemURI == nil)
            #expect(!dirRes.requiresShowingHiddenFiles)
            #expect(dirRes.displayName == "Projects")

            // Root directory
            let rootRes = PathJumpResolver.resolve("/")
            #expect(rootRes.kind == .directory)
            #expect(rootRes.targetURI == .rootDirectory)
            #expect(rootRes.destinationDirectoryURI == .rootDirectory)
            #expect(rootRes.highlightItemURI == nil)
            #expect(rootRes.displayName == "/")

            // Regular file
            let fileRes = PathJumpResolver.resolve(file.path)
            let fileURI = FileURI.fileURL(file)
            #expect(fileRes.kind == .file)
            #expect(fileRes.targetURI == fileURI)
            #expect(fileRes.destinationDirectoryURI == folderURI)
            #expect(fileRes.highlightItemURI == fileURI)
            #expect(!fileRes.requiresShowingHiddenFiles)
            #expect(fileRes.displayName == "notes.md")

            // Archives (.zip and .tar.gz) MUST resolve as .file, NEVER .directory / archive://
            let zipURI = FileURI.fileURL(zipFile)
            let zipRes = PathJumpResolver.resolve(zipFile.path)
            #expect(zipRes.kind == .file)
            #expect(zipRes.targetURI == zipURI)
            #expect(zipRes.targetURI?.isLocal == true)
            #expect(zipRes.destinationDirectoryURI == folderURI)
            #expect(zipRes.highlightItemURI == zipURI)
            #expect(zipRes.displayName == "release.zip")

            let tarRes = PathJumpResolver.resolve(tarGzFile.path)
            #expect(tarRes.kind == .file)
            #expect(tarRes.destinationDirectoryURI == folderURI)
            #expect(tarRes.highlightItemURI == FileURI.fileURL(tarGzFile))

            // Pasted archive:// URI MUST resolve host archive as local .file in its parent directory
            let pastedArchiveInner = FileURI.archive(filePath: zipFile.path, innerPath: "src/main.swift").rawValue
            let archiveInnerRes = PathJumpResolver.resolve(pastedArchiveInner)
            #expect(archiveInnerRes.kind == .file)
            #expect(archiveInnerRes.targetURI == zipURI)
            #expect(archiveInnerRes.targetURI?.isArchive == false)
            #expect(archiveInnerRes.destinationDirectoryURI == folderURI)
            #expect(archiveInnerRes.highlightItemURI == zipURI)
            #expect(archiveInnerRes.displayName == "release.zip")

            let pastedArchiveRoot = FileURI.archive(filePath: zipFile.path, innerPath: "").rawValue
            let archiveRootRes = PathJumpResolver.resolve(pastedArchiveRoot)
            #expect(archiveRootRes.kind == .file)
            #expect(archiveRootRes.targetURI == zipURI)
            #expect(archiveRootRes.destinationDirectoryURI == folderURI)
            #expect(archiveRootRes.highlightItemURI == zipURI)

            let spacedArchiveRaw = FileURI.archive(filePath: spacedZip.path, innerPath: "a/b.txt").rawValue
            let spacedArchiveRes = PathJumpResolver.resolve(spacedArchiveRaw)
            #expect(spacedArchiveRes.kind == .file)
            #expect(spacedArchiveRes.targetURI == FileURI.fileURL(spacedZip))
            #expect(spacedArchiveRes.destinationDirectoryURI == folderURI)
            #expect(spacedArchiveRes.highlightItemURI == FileURI.fileURL(spacedZip))

            // Nonexistent archive:// URI resolves as .notFound with nearest existing parent
            let missingArchiveRes = PathJumpResolver.resolve("archive://\(folder.path)/missing.zip!/inner/a.txt")
            #expect(missingArchiveRes.kind == .notFound)
            #expect(missingArchiveRes.targetURI == FileURI.file("\(folder.path)/missing.zip"))
            #expect(missingArchiveRes.targetURI?.isArchive == false)
            #expect(missingArchiveRes.destinationDirectoryURI == folderURI)
            #expect(missingArchiveRes.highlightItemURI == nil)

            // macOS packages (.app, .xcodeproj) MUST resolve as .file, NEVER .directory
            let appURI = FileURI.fileURL(appBundle)
            let appRes = PathJumpResolver.resolve(appBundle.path)
            #expect(appRes.kind == .file)
            #expect(appRes.targetURI == appURI)
            #expect(appRes.destinationDirectoryURI == folderURI)
            #expect(appRes.highlightItemURI == appURI)
            #expect(appRes.displayName == "Demo.app")

            let xcodeprojURI = FileURI.fileURL(xcodeproj)
            let xcodeRes = PathJumpResolver.resolve(xcodeproj.path)
            #expect(xcodeRes.kind == .file)
            #expect(xcodeRes.targetURI == xcodeprojURI)
            #expect(xcodeRes.destinationDirectoryURI == folderURI)
            #expect(xcodeRes.highlightItemURI == xcodeprojURI)

            let bundleURI = FileURI.fileURL(bundlePkg)
            let bundleRes = PathJumpResolver.resolve(bundlePkg.path)
            #expect(bundleRes.kind == .file)
            #expect(bundleRes.targetURI == bundleURI)
            #expect(bundleRes.destinationDirectoryURI == folderURI)
            #expect(bundleRes.highlightItemURI == bundleURI)
        }
    }

    @Test("resolve handles hidden dotfiles, UF_HIDDEN files, and hidden directories")
    func resolveHiddenItems() throws {
        try withTempDirectory { root in
            let hiddenDir = root.appendingPathComponent(".config", isDirectory: true)
            try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)

            let dotFile = root.appendingPathComponent(".env")
            try "SECRET=1".write(to: dotFile, atomically: true, encoding: .utf8)

            var hiddenFlagFile = root.appendingPathComponent("secret.txt")
            try "hidden".write(to: hiddenFlagFile, atomically: true, encoding: .utf8)
            var resourceValues = URLResourceValues()
            resourceValues.isHidden = true
            try hiddenFlagFile.setResourceValues(resourceValues)

            let visibleInsideHiddenDir = hiddenDir.appendingPathComponent("settings.json")
            try "{}".write(to: visibleInsideHiddenDir, atomically: true, encoding: .utf8)

            let dotFileRes = PathJumpResolver.resolve(dotFile.path)
            #expect(dotFileRes.kind == .file)
            #expect(dotFileRes.requiresShowingHiddenFiles == true)
            #expect(dotFileRes.destinationDirectoryURI == FileURI.fileURL(root))
            #expect(dotFileRes.highlightItemURI == FileURI.fileURL(dotFile))

            let hiddenFlagRes = PathJumpResolver.resolve(hiddenFlagFile.path)
            #expect(hiddenFlagRes.kind == .file)
            #expect(hiddenFlagRes.requiresShowingHiddenFiles == true)

            let hiddenDirRes = PathJumpResolver.resolve(hiddenDir.path)
            #expect(hiddenDirRes.kind == .directory)
            #expect(hiddenDirRes.requiresShowingHiddenFiles == false)

            let visibleInHiddenRes = PathJumpResolver.resolve(visibleInsideHiddenDir.path)
            #expect(visibleInHiddenRes.kind == .file)
            #expect(visibleInHiddenRes.requiresShowingHiddenFiles == false)
            #expect(visibleInHiddenRes.destinationDirectoryURI == FileURI.fileURL(hiddenDir))
        }
    }

    @Test("resolve handles symlinks to directories, files, packages, and broken symlinks")
    func resolveSymlinksAndBrokenSymlinks() throws {
        try withTempDirectory { root in
            let targetsDir = root.appendingPathComponent("targets", isDirectory: true)
            let linksDir = root.appendingPathComponent("links", isDirectory: true)
            let targetFolder = targetsDir.appendingPathComponent("real-folder", isDirectory: true)
            let nestedInTargetFolder = targetFolder.appendingPathComponent("nested.txt")
            let targetApp = targetsDir.appendingPathComponent("Real.app", isDirectory: true)
            let targetFile = targetsDir.appendingPathComponent("real-file.txt")

            try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
            try "nested".write(to: nestedInTargetFolder, atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: linksDir, withIntermediateDirectories: true)
            try "data".write(to: targetFile, atomically: true, encoding: .utf8)

            let linkToDir = linksDir.appendingPathComponent("dir-link")
            let linkToFile = linksDir.appendingPathComponent("file-link")
            let linkToApp = linksDir.appendingPathComponent("app-link")
            let brokenLink = linksDir.appendingPathComponent("broken-link")
            let hiddenBrokenLink = linksDir.appendingPathComponent(".hidden-broken")

            try FileManager.default.createSymbolicLink(at: linkToDir, withDestinationURL: targetFolder)
            try FileManager.default.createSymbolicLink(at: linkToFile, withDestinationURL: targetFile)
            try FileManager.default.createSymbolicLink(at: linkToApp, withDestinationURL: targetApp)
            try FileManager.default.createSymbolicLink(
                atPath: brokenLink.path,
                withDestinationPath: targetsDir.appendingPathComponent("does-not-exist").path
            )
            try FileManager.default.createSymbolicLink(
                atPath: hiddenBrokenLink.path,
                withDestinationPath: targetsDir.appendingPathComponent("also-missing").path
            )

            let linksDirURI = FileURI.fileURL(linksDir)

            // Symlink to regular directory -> .directory with resolved target destinationDirectoryURI (avoids macOS ENOTDIR)
            let dirLinkRes = PathJumpResolver.resolve(linkToDir.path)
            #expect(dirLinkRes.kind == .directory)
            #expect(dirLinkRes.targetURI == FileURI.fileURL(linkToDir))
            #expect(dirLinkRes.destinationDirectoryURI == FileURI.fileURL(targetFolder))
            #expect(dirLinkRes.highlightItemURI == nil)
            if let destURL = dirLinkRes.destinationDirectoryURI?.localFileURL {
                let listed = try FileManager.default.contentsOfDirectory(at: destURL, includingPropertiesForKeys: nil)
                #expect(listed.map(\.lastPathComponent) == ["nested.txt"])
            }

            // File inside a user-created directory symlink resolves to navigable real parent & matching child URI
            let fileViaDirLinkRes = PathJumpResolver.resolve("\(linkToDir.path)/nested.txt")
            #expect(fileViaDirLinkRes.kind == .file)
            #expect(fileViaDirLinkRes.destinationDirectoryURI == FileURI.fileURL(targetFolder))
            #expect(fileViaDirLinkRes.highlightItemURI == FileURI.fileURL(nestedInTargetFolder))

            // Symlink to regular file -> .file in symlink's OWN parent directory, highlighting symlink URI
            let fileLinkRes = PathJumpResolver.resolve(linkToFile.path)
            #expect(fileLinkRes.kind == .file)
            #expect(fileLinkRes.targetURI == FileURI.fileURL(linkToFile))
            #expect(fileLinkRes.destinationDirectoryURI == linksDirURI)
            #expect(fileLinkRes.highlightItemURI == FileURI.fileURL(linkToFile))
            #expect(fileLinkRes.displayName == "file-link")

            // Symlink to package (.app) -> .file in symlink's OWN parent directory
            let appLinkRes = PathJumpResolver.resolve(linkToApp.path)
            #expect(appLinkRes.kind == .file)
            #expect(appLinkRes.targetURI == FileURI.fileURL(linkToApp))
            #expect(appLinkRes.destinationDirectoryURI == linksDirURI)
            #expect(appLinkRes.highlightItemURI == FileURI.fileURL(linkToApp))

            // Broken symlink -> .file in symlink's OWN parent directory so user can reveal it
            let brokenRes = PathJumpResolver.resolve(brokenLink.path)
            #expect(brokenRes.kind == .file)
            #expect(brokenRes.targetURI == FileURI.fileURL(brokenLink))
            #expect(brokenRes.destinationDirectoryURI == linksDirURI)
            #expect(brokenRes.highlightItemURI == FileURI.fileURL(brokenLink))
            #expect(brokenRes.requiresShowingHiddenFiles == false)

            // Hidden broken symlink -> .file with requiresShowingHiddenFiles = true
            let hiddenBrokenRes = PathJumpResolver.resolve(hiddenBrokenLink.path)
            #expect(hiddenBrokenRes.kind == .file)
            #expect(hiddenBrokenRes.destinationDirectoryURI == linksDirURI)
            #expect(hiddenBrokenRes.highlightItemURI == FileURI.fileURL(hiddenBrokenLink))
            #expect(hiddenBrokenRes.requiresShowingHiddenFiles == true)
        }
    }

    @Test("resolve handles nonexistent paths with nearest existing ancestor, remote URIs, and invalid inputs")
    func resolveNotFoundRemoteAndInvalid() throws {
        try withTempDirectory { root in
            let existingSub = root.appendingPathComponent("alpha", isDirectory: true)
            try FileManager.default.createDirectory(at: existingSub, withIntermediateDirectories: true)

            let regularFile = existingSub.appendingPathComponent("leaf.txt")
            try "hi".write(to: regularFile, atomically: true, encoding: .utf8)

            let appPkg = existingSub.appendingPathComponent("Tool.app", isDirectory: true)
            try FileManager.default.createDirectory(at: appPkg, withIntermediateDirectories: true)

            // Deep missing path walks up to nearest existing directory
            let missingPath = "\(existingSub.path)/beta/gamma/delta.txt"
            let missingRes = PathJumpResolver.resolve(missingPath)
            #expect(missingRes.kind == .notFound)
            #expect(missingRes.targetURI == FileURI.file(missingPath))
            #expect(missingRes.destinationDirectoryURI == FileURI.fileURL(existingSub))
            #expect(missingRes.highlightItemURI == nil)
            #expect(missingRes.displayName == "delta.txt")

            // Missing path beneath a regular file skips the file and lands on its parent directory
            let underFile = PathJumpResolver.resolve("\(regularFile.path)/child/grandchild")
            #expect(underFile.kind == .notFound)
            #expect(underFile.destinationDirectoryURI == FileURI.fileURL(existingSub))

            // Missing path beneath a package skips the package and lands on its parent directory
            let underPkg = PathJumpResolver.resolve("\(appPkg.path)/missing-child")
            #expect(underPkg.kind == .notFound)
            #expect(underPkg.destinationDirectoryURI == FileURI.fileURL(existingSub))

            // Remote VFS URIs
            for rawRemote in [
                "sftp://prod-server/var/log/nginx.log",
                "webdav://cloud.example.com/docs/",
                "s3://my-bucket/assets/logo.png",
                "smb://nas.local/share"
            ] {
                let res = PathJumpResolver.resolve(rawRemote)
                #expect(res.kind == .remote)
                #expect(res.targetURI != nil)
                #expect(res.destinationDirectoryURI == res.targetURI)
                #expect(res.highlightItemURI == nil)
                #expect(!res.requiresShowingHiddenFiles)
            }

            let sftpRoot = PathJumpResolver.resolve("sftp://prod-server/")
            #expect(sftpRoot.kind == .remote)
            #expect(sftpRoot.displayName == "prod-server")

            let sftpFile = PathJumpResolver.resolve("sftp://prod-server/var/log/app.log")
            #expect(sftpFile.kind == .remote)
            #expect(sftpFile.displayName == "app.log")

            // Invalid / empty / unsupported schemes / multi-line
            for invalid in ["", "   ", "plain text", "https://example.com/file.txt", "sftp://", "sftp:///no-host", "/tmp/a\n/tmp/b"] {
                let res = PathJumpResolver.resolve(invalid)
                #expect(res.kind == .notFound)
                #expect(res.targetURI == nil)
                #expect(res.destinationDirectoryURI == nil)
                #expect(res.highlightItemURI == nil)
            }
        }
    }

    @Test("resolve canonicalizes on-disk case on case-insensitive volumes without expanding symlinks")
    func resolveCanonicalizesDiskCaseOnAPFS() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("PathJumpCaseTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let subDir = base.appendingPathComponent("MixedFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let swiftFile = subDir.appendingPathComponent("Package.swift")
        try "// swift-tools-version: 6.0\n".write(to: swiftFile, atomically: true, encoding: .utf8)

        // Skip case-insensitivity assertions on case-sensitive volumes.
        let wrongCaseFilePath = "\(base.path)/mixedfolder/package.swift"
        guard FileManager.default.fileExists(atPath: wrongCaseFilePath) else { return }

        let res = PathJumpResolver.resolve(wrongCaseFilePath)
        #expect(res.kind == .file)
        #expect(res.destinationDirectoryURI == FileURI.fileURL(subDir))
        #expect(res.highlightItemURI == FileURI.fileURL(swiftFile))
        #expect(res.displayName == "Package.swift")

        // Verify exact FileURI match against LocalFileProvider.listDirectory
        let provider = LocalFileProvider()
        var listedURIs: Set<FileURI> = []
        if let dest = res.destinationDirectoryURI {
            for try await batch in provider.listDirectory(at: dest, options: .default) {
                for item in batch {
                    listedURIs.insert(item.uri)
                }
            }
        }
        if let highlight = res.highlightItemURI {
            #expect(listedURIs.contains(highlight))
        }

        // Wrong-case directory path canonicalizes parent and leaf
        let wrongCaseDirRes = PathJumpResolver.resolve("\(base.path)/MIXEDFOLDER")
        #expect(wrongCaseDirRes.kind == .directory)
        #expect(wrongCaseDirRes.destinationDirectoryURI == FileURI.fileURL(subDir))
        #expect(wrongCaseDirRes.displayName == "MixedFolder")

        // Symlink to file and broken symlink preserve symlink path while fixing disk case
        let fileLink = base.appendingPathComponent("MyFileLink")
        let brokenLink = base.appendingPathComponent("MyBrokenLink")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: swiftFile)
        try FileManager.default.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: "/nonexistent/target")

        let linkRes = PathJumpResolver.resolve("\(base.path)/myfilelink")
        #expect(linkRes.kind == .file)
        #expect(linkRes.destinationDirectoryURI == FileURI.fileURL(base))
        #expect(linkRes.highlightItemURI == FileURI.fileURL(fileLink))
        #expect(linkRes.displayName == "MyFileLink")

        let brokenRes = PathJumpResolver.resolve("\(base.path)/MYBROKENLINK")
        #expect(brokenRes.kind == .file)
        #expect(brokenRes.destinationDirectoryURI == FileURI.fileURL(base))
        #expect(brokenRes.highlightItemURI == FileURI.fileURL(brokenLink))
        #expect(brokenRes.displayName == "MyBrokenLink")

        // System symlink ancestor (`/etc` -> `/private/etc`) keeps `/etc` and fixes leaf case
        let etcHosts = PathJumpResolver.resolve("/etc/HOSTS")
        #expect(etcHosts.kind == .file)
        #expect(etcHosts.destinationDirectoryURI == FileURI.file("/etc"))
        #expect(etcHosts.highlightItemURI == FileURI.file("/etc/hosts"))
        #expect(etcHosts.displayName == "hosts")
    }

    // MARK: - 4. resolveClipboardCandidate

    @Test("resolveClipboardCandidate filters invalid, long, multiline, relative, nonexistent, and same-directory paths")
    func resolveClipboardCandidateFiltering() throws {
        try withTempDirectory { root in
            let dirA = root.appendingPathComponent("dirA", isDirectory: true)
            let dirB = root.appendingPathComponent("dirB", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

            let fileInA = dirA.appendingPathComponent("readme.txt")
            try "hello".write(to: fileInA, atomically: true, encoding: .utf8)

            let currentURI = FileURI.fileURL(dirA)

            // Rejected inputs
            #expect(PathJumpResolver.resolveClipboardCandidate(nil, currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("", currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("/" + String(repeating: "a", count: 2049), currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("\(dirB.path)\n", currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("\(dirB.path)\r\(dirA.path)", currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("./readme.txt", currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("https://apple.com", currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("\(root.path)/nonexistent", currentDirectoryURI: currentURI) == nil)

            // No-op jump to current directory is rejected (raw, trailing slash, file://)
            #expect(PathJumpResolver.resolveClipboardCandidate(dirA.path, currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate("\(dirA.path)/", currentDirectoryURI: currentURI) == nil)
            #expect(PathJumpResolver.resolveClipboardCandidate(dirA.absoluteString, currentDirectoryURI: currentURI) == nil)

            // Different directory is accepted
            let dirBCandidate = PathJumpResolver.resolveClipboardCandidate(dirB.path, currentDirectoryURI: currentURI)
            #expect(dirBCandidate?.kind == .directory)
            #expect(dirBCandidate?.destinationDirectoryURI == FileURI.fileURL(dirB))

            // File inside CURRENT directory IS accepted (highlighting/revealing is useful)
            let fileCandidate = PathJumpResolver.resolveClipboardCandidate("\"\(fileInA.path):12\"", currentDirectoryURI: currentURI)
            #expect(fileCandidate?.kind == .file)
            #expect(fileCandidate?.destinationDirectoryURI == currentURI)
            #expect(fileCandidate?.highlightItemURI == FileURI.fileURL(fileInA))

            // Remote URI is accepted
            let remoteCandidate = PathJumpResolver.resolveClipboardCandidate("sftp://box/etc/hosts", currentDirectoryURI: currentURI)
            #expect(remoteCandidate?.kind == .remote)
            #expect(remoteCandidate?.destinationDirectoryURI == FileURI("sftp://box/etc/hosts"))
        }
    }

    // MARK: - 5. completions

    @Test("completions supports trailing slash, ranking, folders-first, dotfiles, packages, symlinks, and limit")
    func completionsBehavior() throws {
        try withTempDirectory { root in
            // Create test hierarchy inside root
            let dirAlpha = root.appendingPathComponent("alpha", isDirectory: true)
            let dirAlphaBeta = root.appendingPathComponent("alphaBeta", isDirectory: true)
            let dirMyAlpha = root.appendingPathComponent("my_alpha_dir", isDirectory: true)
            let dirZeta = root.appendingPathComponent("zeta", isDirectory: true)
            let appPkg = root.appendingPathComponent("alphaApp.app", isDirectory: true)
            let fileAlpha = root.appendingPathComponent("alpha.txt")
            let fileMyAlpha = root.appendingPathComponent("x_alpha.md")
            let zipArchive = root.appendingPathComponent("alphaPack.zip")
            let dotEnv = root.appendingPathComponent(".env")
            let dotGitignore = root.appendingPathComponent(".gitignore")
            let childInsideAlpha = dirAlpha.appendingPathComponent("inside.swift")
            let childInsideZeta = dirZeta.appendingPathComponent("zetaChild.txt")

            for dir in [dirAlpha, dirAlphaBeta, dirMyAlpha, dirZeta, appPkg] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            for file in [fileAlpha, fileMyAlpha, dotEnv, dotGitignore, childInsideAlpha, childInsideZeta] {
                try "x".write(to: file, atomically: true, encoding: .utf8)
            }
            try Data([0x50, 0x4B, 0x05, 0x06]).write(to: zipArchive)

            let linkToZeta = root.appendingPathComponent("alphaLinkDir")
            let brokenLink = root.appendingPathComponent("alphaBroken")
            try FileManager.default.createSymbolicLink(at: linkToZeta, withDestinationURL: dirZeta)
            try FileManager.default.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: "/nonexistent/target")

            // 1. Trailing slash lists children inside `alpha/`
            let insideAlpha = PathJumpResolver.completions(for: "\(dirAlpha.path)/")
            #expect(insideAlpha.map(\.name) == ["inside.swift"])
            #expect(insideAlpha.first?.isDirectory == false)

            // 1b. Trailing slash on a directory symlink enumerates target children while preserving symlink prefix
            let insideLinkDir = PathJumpResolver.completions(for: "\(linkToZeta.path)/")
            #expect(insideLinkDir.map(\.name) == ["zetaChild.txt"])
            #expect(insideLinkDir.first?.path == "\(linkToZeta.path)/zetaChild.txt")
            #expect(insideLinkDir.first?.isDirectory == false)

            let prefixInsideLinkDir = PathJumpResolver.completions(for: "\(linkToZeta.path)/zeta")
            #expect(prefixInsideLinkDir.map(\.name) == ["zetaChild.txt"])
            #expect(prefixInsideLinkDir.first?.path == "\(linkToZeta.path)/zetaChild.txt")

            // 2. Trailing slash on root lists visible entries (folders first, packages & archives marked isDirectory == false)
            let rootChildren = PathJumpResolver.completions(for: "\(root.path)/", includeHidden: false, limit: 50)
            let names = rootChildren.map(\.name)
            #expect(!names.contains(".env"))
            #expect(!names.contains(".gitignore"))

            let appCandidate = rootChildren.first(where: { $0.name == "alphaApp.app" })
            #expect(appCandidate != nil)
            #expect(appCandidate?.isDirectory == false)

            let zipCandidate = rootChildren.first(where: { $0.name == "alphaPack.zip" })
            #expect(zipCandidate != nil)
            #expect(zipCandidate?.isDirectory == false)

            let dirLinkCandidate = rootChildren.first(where: { $0.name == "alphaLinkDir" })
            #expect(dirLinkCandidate?.isDirectory == true)

            let brokenLinkCandidate = rootChildren.first(where: { $0.name == "alphaBroken" })
            #expect(brokenLinkCandidate?.isDirectory == false)

            // All directories appear before all non-directories when listing children
            if let firstFileIndex = rootChildren.firstIndex(where: { !$0.isDirectory }) {
                #expect(rootChildren[firstFileIndex...].allSatisfy { !$0.isDirectory })
            }

            // 3. Without trailing slash: exact > prefix > substring, folders before files within same tier
            let ranked = PathJumpResolver.completions(for: "\(root.path)/ALPHA", includeHidden: false, limit: 50)
            #expect(ranked.first?.name == "alpha") // exact match first

            let prefixNames = ["alphaBeta", "alphaLinkDir", "alpha.txt", "alphaApp.app", "alphaBroken", "alphaPack.zip"]
            let subNames = ["my_alpha_dir", "x_alpha.md"]

            let idxExact = ranked.firstIndex(where: { $0.name == "alpha" })!
            let idxPrefixDir = ranked.firstIndex(where: { $0.name == "alphaBeta" })!
            let idxPrefixFile = ranked.firstIndex(where: { $0.name == "alpha.txt" })!
            let idxPrefixPkg = ranked.firstIndex(where: { $0.name == "alphaApp.app" })!
            let idxSubDir = ranked.firstIndex(where: { $0.name == "my_alpha_dir" })!
            let idxSubFile = ranked.firstIndex(where: { $0.name == "x_alpha.md" })!

            #expect(idxExact < idxPrefixDir)
            #expect(idxPrefixDir < idxPrefixFile)
            #expect(idxPrefixDir < idxPrefixPkg)
            #expect(idxPrefixFile < idxSubDir)
            #expect(idxSubDir < idxSubFile)
            #expect(Set(ranked.map(\.name)) == Set(["alpha"] + prefixNames + subNames))

            // 4. Dotfile prefix automatically reveals hidden files even when includeHidden == false
            let dotMatches = PathJumpResolver.completions(for: "\(root.path)/.e", includeHidden: false)
            #expect(dotMatches.map(\.name) == [".env"])
            #expect(dotMatches.first?.isHidden == true)

            let dotAll = PathJumpResolver.completions(for: "\(root.path)/.", includeHidden: false)
            #expect(dotAll.prefix(2).map(\.name) == [".env", ".gitignore"])
            #expect(dotAll.prefix(2).allSatisfy { $0.isHidden })

            // 5. includeHidden: true shows dotfiles on trailing slash
            let withHidden = PathJumpResolver.completions(for: "\(root.path)/", includeHidden: true, limit: 50)
            #expect(withHidden.contains(where: { $0.name == ".env" && $0.isHidden }))
            #expect(withHidden.contains(where: { $0.name == ".gitignore" && $0.isHidden }))

            // 6. Limit cap & edge cases
            let limited = PathJumpResolver.completions(for: "\(root.path)/", includeHidden: true, limit: 3)
            #expect(limited.count == 3)
            #expect(PathJumpResolver.completions(for: "\(root.path)/", limit: 0).isEmpty)

            // 7. Relative completion with baseDirectoryURI
            let relChildren = PathJumpResolver.completions(for: "./alpha/", baseDirectoryURI: FileURI.fileURL(root))
            #expect(relChildren.map(\.name) == ["inside.swift"])

            // 8. Shell-escaped spaced path completions
            let spacedFolder = root.appendingPathComponent("My Folder", isDirectory: true)
            let spacedChild = spacedFolder.appendingPathComponent("item.txt")
            try FileManager.default.createDirectory(at: spacedFolder, withIntermediateDirectories: true)
            try "hi".write(to: spacedChild, atomically: true, encoding: .utf8)

            let escapedPrefix = PathJumpResolver.completions(for: "\(root.path)/My\\ Fol")
            #expect(escapedPrefix.map(\.name) == ["My Folder"])
            #expect(escapedPrefix.first?.isDirectory == true)

            let escapedChildren = PathJumpResolver.completions(for: "\(root.path)/My\\ Folder/")
            #expect(escapedChildren.map(\.name) == ["item.txt"])

            // 9. Packages do not list children when followed by trailing slash
            #expect(PathJumpResolver.completions(for: "\(appPkg.path)/").isEmpty)

            // 10. Remote URIs return empty completions
            #expect(PathJumpResolver.completions(for: "sftp://prod/var/").isEmpty)
        }
    }
}

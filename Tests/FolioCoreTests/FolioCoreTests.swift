import Testing
import Foundation
@testable import FolioCore

@Suite("FolioCore VFS & Services Tests")
struct FolioCoreTests {
    private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try await body(base)
    }

    private func withTempDirectorySync(_ body: (URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(base)
    }

    // MARK: - 1. FileURI & VFSRouter Parsing and Routing

    @Test("FileURI local parsing, tilde expansion, shell escaping, and breadcrumbs")
    func fileURILocalParsingAndHelpers() {
        let simple = FileURI.file("/Users/tester/Projects/Folio/")
        #expect(simple.scheme == .file)
        #expect(simple.isLocal)
        #expect(!simple.isArchive)
        #expect(!simple.isRemote)
        #expect(simple.path == "/Users/tester/Projects/Folio")
        #expect(simple.lastPathComponent == "Folio")
        #expect(simple.displayPath == "/Users/tester/Projects/Folio")
        #expect(simple.deletingLastPathComponent.path == "/Users/tester/Projects")
        #expect(simple.appendingPathComponent("README.md").path == "/Users/tester/Projects/Folio/README.md")
        #expect(simple.appendingPathComponent("README.md").pathExtension == "md")

        // Tilde expansion
        let home = FileURI("~/Desktop")
        #expect(home != nil)
        #expect(home?.path.hasSuffix("/Desktop") == true)
        #expect(home?.path.hasPrefix("~") == false)

        // Spaces & single quotes in shellEscapedPath
        let spaced = FileURI.file("/tmp/my folder/it's a file.txt")
        #expect(spaced.path == "/tmp/my folder/it's a file.txt")
        #expect(spaced.localFileURL?.path == "/tmp/my folder/it's a file.txt")
        #expect(spaced.shellEscapedPath == "'/tmp/my folder/it'\\''s a file.txt'")

        let safe = FileURI.file("/usr/local/bin/folio")
        #expect(safe.shellEscapedPath == "/usr/local/bin/folio")

        // Breadcrumbs
        let crumbs = FileURI.file("/Users/tester/docs").breadcrumbs
        #expect(crumbs.map(\.title) == ["/", "Users", "tester", "docs"])
        #expect(crumbs.last?.uri == FileURI.file("/Users/tester/docs"))

        // Native Finder full path segments (never middle-truncated)
        let deepSystem = FileURI.file("/Users/tester/Projects/company/backend/src/auth")
        let systemSegs = deepSystem.finderPathSegments(
            selectedURI: deepSystem.appendingPathComponent("login.swift"),
            selectedIsDirectory: false,
            rootVolumeName: "Macintosh HD",
            localizedDirectoryName: { path in path == "/Users" ? "用户" : nil }
        )
        #expect(systemSegs.map(\.title) == ["Macintosh HD", "用户", "tester", "Projects", "company", "backend", "src", "auth", "login.swift"])
        #expect(systemSegs.first?.role == .rootVolume)
        #expect(systemSegs.last?.role == .file)
        #expect(systemSegs.last?.isNavigableContainer == false)

        let extDir = FileURI.file("/Volumes/T9/super/filework/Sources/FolioApp/Views")
        let extSegs = extDir.finderPathSegments(
            selectedURI: extDir.appendingPathComponent("FinderPathBarView.swift"),
            selectedIsDirectory: false,
            rootVolumeName: "Macintosh HD"
        )
        #expect(extSegs.map(\.title) == ["T9", "super", "filework", "Sources", "FolioApp", "Views", "FinderPathBarView.swift"])
        #expect(extSegs.first?.role == .externalVolume)
        #expect(extSegs[1].role == .folder)
        #expect(extSegs.last?.role == .file)

        // Viewing `/Volumes` directly keeps `Macintosh HD > Volumes > T9` without collapsing prefix
        let volumesRoot = FileURI.file("/Volumes")
        let volumesSegs = volumesRoot.finderPathSegments(
            selectedURI: FileURI.file("/Volumes/T9"),
            selectedIsDirectory: true,
            rootVolumeName: "Macintosh HD"
        )
        #expect(volumesSegs.map(\.title) == ["Macintosh HD", "Volumes", "T9"])
        #expect(volumesSegs.last?.role == .folder)

        // Archive on external volume keeps every host & inner segment
        let extArchive = FileURI.archive(filePath: "/Volumes/T9/super/demo.zip", innerPath: "a/b/c")
        let archiveSegs = extArchive.finderPathSegments(
            selectedURI: extArchive.appendingPathComponent("note.md"),
            selectedIsDirectory: false,
            rootVolumeName: "Macintosh HD"
        )
        #expect(archiveSegs.map(\.title) == ["T9", "super", "demo.zip", "a", "b", "c", "note.md"])
        #expect(archiveSegs[0].role == .externalVolume)
        #expect(archiveSegs[2].role == .archiveBoundary)
        #expect(archiveSegs.last?.role == .file)
    }

    @Test("FileURI archive parsing, boundary breadcrumbs, and parent navigation")
    func fileURIArchiveParsingAndBreadcrumbs() {
        let rootArchive = FileURI.archive(filePath: "/tmp/my archive.zip", innerPath: "")
        #expect(rootArchive.scheme == .archive)
        #expect(rootArchive.isArchive)
        #expect(rootArchive.localFileURL == nil)
        #expect(rootArchive.archiveHostPath == "/tmp/my archive.zip")
        #expect(rootArchive.archiveInnerPath == "")
        #expect(rootArchive.path == "/")
        #expect(rootArchive.lastPathComponent == "my archive.zip")
        #expect(rootArchive.displayPath == "/tmp/my archive.zip!/")
        // Parent of archive root returns containing local directory
        #expect(rootArchive.deletingLastPathComponent == FileURI.file("/tmp"))

        let nested = rootArchive.appendingPathComponent("src").appendingPathComponent("hello world.swift")
        #expect(nested.archiveHostPath == "/tmp/my archive.zip")
        #expect(nested.archiveInnerPath == "src/hello world.swift")
        #expect(nested.path == "/src/hello world.swift")
        #expect(nested.lastPathComponent == "hello world.swift")
        #expect(nested.pathExtension == "swift")
        #expect(nested.deletingLastPathComponent == FileURI.archive(filePath: "/tmp/my archive.zip", innerPath: "src"))

        let crumbs = nested.breadcrumbs
        #expect(crumbs.map(\.title) == ["/", "tmp", "my archive.zip", "src", "hello world.swift"])
        #expect(crumbs[2].isArchiveBoundary)
        #expect(!crumbs[3].isArchiveBoundary)

        #expect(FileURI.isArchiveFilename("release.tar.gz"))
        #expect(FileURI.isArchiveFilename("bundle.ZIP"))
        #expect(FileURI.isArchiveFilename("pack.7z"))
        #expect(!FileURI.isArchiveFilename("README.md"))
    }

    @Test("FileURI remote parsing and VFSRouter scheme dispatch")
    func fileURIRemoteParsingAndVFSRouterDispatch() throws {
        let sftpURI = FileURI.remote(scheme: .sftp, host: "prod-server", path: "/var/log/app.log")
        #expect(sftpURI.scheme == .sftp)
        #expect(sftpURI.isRemote)
        #expect(sftpURI.host == "prod-server")
        #expect(sftpURI.path == "/var/log/app.log")
        #expect(sftpURI.lastPathComponent == "app.log")
        #expect(sftpURI.deletingLastPathComponent == FileURI.remote(scheme: .sftp, host: "prod-server", path: "/var/log"))
        #expect(sftpURI.breadcrumbs.map(\.title) == ["prod-server", "var", "log", "app.log"])

        let parsed = FileURI("s3://my-bucket/assets/logo.png")
        #expect(parsed?.scheme == .s3)
        #expect(parsed?.host == "my-bucket")
        #expect(parsed?.path == "/assets/logo.png")

        let router = VFSRouter(registerDefaults: true)
        for scheme in FileScheme.allCases {
            let provider = try router.provider(for: scheme)
            #expect(provider.scheme == scheme)
        }
        #expect(router.capabilities(for: FileURI.file("/tmp")).contains(.trash))
        #expect(router.capabilities(for: FileURI.archive(filePath: "/tmp/a.zip")) == .readOnlyArchive)

        // Empty router throws unsupportedScheme
        let emptyRouter = VFSRouter(registerDefaults: false)
        #expect(throws: VFSError.unsupportedScheme("sftp")) {
            _ = try emptyRouter.provider(for: .sftp)
        }
    }

    // MARK: - 2. LocalFileProvider CRUD, Streams, Sorting, Tags, Hash, FolderSize, Git

    @Test("LocalFileProvider CRUD, streaming I/O, hidden toggle, natural sort, and filtering")
    func localFileProviderCRUDAndStreaming() async throws {
        try await withTempDirectory { tempRoot in
            let router = VFSRouter(registerDefaults: true)
            let dirURI = FileURI.fileURL(tempRoot.appendingPathComponent("workspace"))
            try await router.createDirectory(at: dirURI)
            let dirExists = await router.exists(at: dirURI)
            #expect(dirExists)

            let subDirURI = dirURI.appendingPathComponent("alpha-dir", isDirectory: true)
            try await router.createDirectory(at: subDirURI)

            let fileA = dirURI.appendingPathComponent("file2.txt")
            let fileB = dirURI.appendingPathComponent("file10.txt")
            let hiddenFile = dirURI.appendingPathComponent(".secret")

            // Write via stream
            let writeStream = try await router.openWriteStream(at: fileA, expectedSize: 11)
            try await writeStream.write(Data("hello ".utf8))
            try await writeStream.write(Data("folio".utf8))
            try await writeStream.close()

            try await router.createFile(at: fileB, contents: Data("second file content".utf8))
            try await router.createFile(at: hiddenFile, contents: Data("hidden".utf8))

            // Read back via stream in small chunks
            let readStream = try await router.openReadStream(at: fileA)
            #expect(readStream.totalBytes == 11)
            var collected = Data()
            while true {
                let chunk = try await readStream.read(maxLength: 4)
                if chunk.isEmpty { break }
                collected.append(chunk)
            }
            try await readStream.close()
            #expect(String(data: collected, encoding: .utf8) == "hello folio")

            // List excluding hidden, folders first, natural sort (file2 before file10)
            let visibleItems = try await router.listAllItems(
                at: dirURI,
                options: ListOptions(includeHidden: false, foldersFirst: true, sortBy: .name, ascending: true, batchSize: 1)
            )
            #expect(visibleItems.map(\.name) == ["alpha-dir", "file2.txt", "file10.txt"])
            #expect(visibleItems[0].isDirectory)

            // List including hidden
            let allItems = try await router.listAllItems(
                at: dirURI,
                options: ListOptions(includeHidden: true, foldersFirst: true, sortBy: .name, ascending: true)
            )
            #expect(allItems.map(\.name).contains(".secret"))

            // Filter query
            let filtered = try await router.listAllItems(
                at: dirURI,
                options: ListOptions(includeHidden: false, filterQuery: "file10")
            )
            #expect(filtered.map(\.name) == ["file10.txt"])

            // Copy & Move & Delete
            let copiedURI = dirURI.appendingPathComponent("copied.txt")
            try await router.copy(from: fileA, to: copiedURI)
            let movedURI = dirURI.appendingPathComponent("renamed.txt")
            try await router.move(from: copiedURI, to: movedURI)
            #expect(await router.exists(at: movedURI))
            #expect(!(await router.exists(at: copiedURI)))
            #expect(router.isSameVolume(source: fileA, destination: movedURI))

            try await router.deletePermanently(itemAt: movedURI)
            #expect(!(await router.exists(at: movedURI)))

            // Metadata check
            let meta = try await router.metadata(for: fileA)
            #expect(meta.name == "file2.txt")
            #expect(meta.baseName == "file2")
            #expect(meta.fileExtension == "txt")
            #expect(meta.size == 11)
            #expect(meta.kind == .regularFile)
        }
    }

    @Test("Hashes, Finder tags, FolderSizeCalculator, fuzzy search, volumes, and GitStatusActor")
    func hashesTagsFolderSizeFuzzySearchAndGit() async throws {
        try await withTempDirectory { tempRoot in
            let router = VFSRouter(registerDefaults: true)
            let helloURI = FileURI.fileURL(tempRoot.appendingPathComponent("hello.txt"))
            try await router.createFile(at: helloURI, contents: Data("hello".utf8))

            let sha = try await FileHashCalculator.sha256(for: helloURI, router: router)
            #expect(sha == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
            let md5 = try await FileHashCalculator.md5(for: helloURI, router: router)
            #expect(md5 == "5d41402abc4b2a76b9719d911017c592")

            // Finder tags
            try FinderTagManager.setTags([.blue, .green], for: helloURI)
            #expect(Set(FinderTagManager.tags(for: helloURI)) == Set([.blue, .green]))
            let toggled = try FinderTagManager.toggleTag(.blue, for: helloURI)
            #expect(toggled == [.green])

            // FolderSizeCalculator
            let calc = FolderSizeCalculator(maxEntries: 8)
            let sub = tempRoot.appendingPathComponent("sized-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data(repeating: 0xAB, count: 4096).write(to: sub.appendingPathComponent("a.bin"))
            let subURI = FileURI.fileURL(sub)
            let computed = try await calc.size(for: subURI)
            #expect(computed >= 4096)
            #expect(await calc.cachedSize(for: subURI) == computed)
            await calc.invalidate(uri: subURI)
            #expect(await calc.cachedSize(for: subURI) == nil)

            // Fuzzy search
            let sampleItems = [
                FileItem(uri: FileURI.file("/a/MainBrowserView.swift"), name: "MainBrowserView.swift", kind: .regularFile),
                FileItem(uri: FileURI.file("/a/README.md"), name: "README.md", kind: .regularFile),
                FileItem(uri: FileURI.file("/a/mbv_notes.txt"), name: "mbv_notes.txt", kind: .regularFile)
            ]
            let fuzzy = SearchService.fuzzyFilter(items: sampleItems, query: "mbv")
            #expect(fuzzy.count == 2)
            #expect(fuzzy.first?.item.name == "mbv_notes.txt")

            // Volumes
            #expect(!VolumeManager.mountedVolumes().isEmpty)

            // GitStatusActor on a fresh temp git repo
            let gitDir = tempRoot.appendingPathComponent("repo", isDirectory: true)
            try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
            let gitBin = FileManager.default.isExecutableFile(atPath: "/Library/Developer/CommandLineTools/usr/bin/git")
                ? "/Library/Developer/CommandLineTools/usr/bin/git"
                : "/usr/bin/git"
            let initExit = try runProcess(executable: gitBin, arguments: ["-C", gitDir.path, "init", "-b", "main"])
            #expect(initExit == 0)
            try Data("untracked".utf8).write(to: gitDir.appendingPathComponent("newfile.swift"))
            let gitActor = GitStatusActor()
            let summary = await gitActor.repoSummary(for: FileURI.fileURL(gitDir), forceRefresh: true)
            #expect(summary != nil)
            #expect(summary?.branch == "main")
            #expect(summary?.changedCount == 1)
            #expect(summary?.status(for: FileURI.fileURL(gitDir.appendingPathComponent("newfile.swift"))) == .untracked)
        }
    }

    // MARK: - 3. ArchiveFileProvider (Real /usr/bin/zip -> List -> Stream Extract -> Cross-VFS Copy)

    @Test("ArchiveFileProvider lists real /usr/bin/zip entries and stream-extracts single files")
    func archiveFileProviderWithRealZipAndStreamExtraction() async throws {
        try await withTempDirectory { tempRoot in
            // Prepare fixture tree
            let stagingDir = tempRoot.appendingPathComponent("zip-staging", isDirectory: true)
            let nestedDir = stagingDir.appendingPathComponent("src/nested dir", isDirectory: true)
            let assetsDir = stagingDir.appendingPathComponent("assets", isDirectory: true)
            try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

            let readmeText = "# Folio Archive Test\n中文内容测试 12345\n"
            let spacedText = "Hello from a spaced nested path inside a real ZIP archive!"
            let binaryPayload = Data((0..<256).map { UInt8($0) })

            try Data(readmeText.utf8).write(to: stagingDir.appendingPathComponent("README.md"))
            try Data("let answer = 42\n".utf8).write(to: stagingDir.appendingPathComponent("src/main.swift"))
            try Data(spacedText.utf8).write(to: nestedDir.appendingPathComponent("hello world.txt"))
            try binaryPayload.write(to: assetsDir.appendingPathComponent("bytes.bin"))

            // Create real zip archive using /usr/bin/zip
            let zipURL = tempRoot.appendingPathComponent("sample archive.zip")
            let exitCode = try runProcess(
                executable: "/usr/bin/zip",
                arguments: ["-r", zipURL.path, "README.md", "src", "assets"],
                currentDirectory: stagingDir
            )
            #expect(exitCode == 0)
            #expect(FileManager.default.fileExists(atPath: zipURL.path))

            let provider = ArchiveFileProvider()
            let router = VFSRouter(registerDefaults: true)
            let archiveRootURI = FileURI.archive(filePath: zipURL.path, innerPath: "")

            // List root entries
            let rootItems = try await router.listAllItems(at: archiveRootURI, options: ListOptions(foldersFirst: true))
            #expect(rootItems.map(\.name) == ["assets", "src", "README.md"])
            #expect(rootItems[0].isDirectory)
            #expect(rootItems[1].isDirectory)
            #expect(!rootItems[2].isDirectory)
            #expect(!rootItems[2].isWritable)

            // List nested directory with space in name
            let nestedURI = FileURI.archive(filePath: zipURL.path, innerPath: "src/nested dir")
            let nestedItems = try await router.listAllItems(at: nestedURI)
            #expect(nestedItems.map(\.name) == ["hello world.txt"])
            #expect(nestedItems.first?.size == Int64(spacedText.utf8.count))

            // Metadata checks
            let rootMeta = try await provider.metadata(for: archiveRootURI)
            #expect(rootMeta.isDirectory)
            let fileURI = FileURI.archive(filePath: zipURL.path, innerPath: "src/nested dir/hello world.txt")
            let fileMeta = try await provider.metadata(for: fileURI)
            #expect(fileMeta.name == "hello world.txt")

            // Stream-extract single text file with spaces
            let textStream = try await provider.openReadStream(at: fileURI)
            var textData = Data()
            while true {
                let chunk = try await textStream.read(maxLength: 16)
                if chunk.isEmpty { break }
                textData.append(chunk)
            }
            try await textStream.close()
            #expect(String(data: textData, encoding: .utf8) == spacedText)

            // Stream-extract binary file and verify exact bytes
            let binURI = FileURI.archive(filePath: zipURL.path, innerPath: "assets/bytes.bin")
            let binStream = try await provider.openReadStream(at: binURI)
            var binData = Data()
            while true {
                let chunk = try await binStream.read(maxLength: 64)
                if chunk.isEmpty { break }
                binData.append(chunk)
            }
            try await binStream.close()
            #expect(binData == binaryPayload)

            // Cross-provider copy via VFSRouter: archive:// -> file://
            let extractedDest = FileURI.fileURL(tempRoot.appendingPathComponent("extracted-readme.md"))
            try await router.copy(
                from: FileURI.archive(filePath: zipURL.path, innerPath: "README.md"),
                to: extractedDest
            )
            let destLocal = try #require(extractedDest.localFileURL)
            let copiedText = try String(contentsOf: destLocal, encoding: .utf8)
            #expect(copiedText == readmeText)

            // Verify read-only mutations fail with VFSError.readOnlyProvider
            var gotReadOnlyError = false
            do {
                try await provider.createDirectory(at: FileURI.archive(filePath: zipURL.path, innerPath: "newdir"))
            } catch VFSError.readOnlyProvider {
                gotReadOnlyError = true
            }
            #expect(gotReadOnlyError)

            // Verify ArchiveUtility.compress & extract round-trip
            let roundTripZip = FileURI.fileURL(tempRoot.appendingPathComponent("roundtrip.zip"))
            try await ArchiveUtility.compress(
                uris: [FileURI.fileURL(stagingDir.appendingPathComponent("README.md"))],
                to: roundTripZip
            )
            let extractTarget = FileURI.fileURL(tempRoot.appendingPathComponent("extracted-folder"))
            try await ArchiveUtility.extract(archiveURI: roundTripZip, to: extractTarget)
            let roundTripContent = try String(
                contentsOf: tempRoot.appendingPathComponent("extracted-folder/README.md"),
                encoding: .utf8
            )
            #expect(roundTripContent == readmeText)
        }
    }

    // MARK: - 4. RemoteBookmarkStore Persistence & Lookup

    @Test("RemoteBookmarkStore CRUD, host lookup, and JSON disk persistence")
    func remoteBookmarkStoreCRUDAndPersistence() throws {
        try withTempDirectorySync { tempRoot in
            let storageFile = tempRoot.appendingPathComponent("bookmarks/remote-bookmarks.json")
            let testKeychain = KeychainCredentialStore(service: "com.folio.filemanager.tests.\(UUID().uuidString)")
            let store = RemoteBookmarkStore(storageURL: storageFile, keychain: testKeychain)

            #expect(store.allBookmarks().isEmpty)

            var sftp = RemoteBookmark(
                name: "Prod Server",
                protocolType: .sftp,
                host: "10.0.0.12",
                port: 2222,
                username: "deploy",
                basePath: "/var/www",
                sshKeyPath: "~/.ssh/id_ed25519"
            )
            let s3 = RemoteBookmark(
                name: "Assets Bucket",
                protocolType: .s3,
                host: "s3.amazonaws.com",
                username: "AKIAEXAMPLE",
                basePath: "/",
                bucket: "folio-assets",
                region: "ap-northeast-1"
            )

            try store.upsert(sftp)
            try store.upsert(s3)

            #expect(store.allBookmarks().count == 2)
            #expect(store.bookmark(id: sftp.id)?.host == "10.0.0.12")
            #expect(store.bookmark(forHost: sftp.id.uuidString)?.id == sftp.id)
            #expect(store.bookmark(forHost: "10.0.0.12")?.id == sftp.id)
            #expect(store.bookmark(forHost: "Assets Bucket")?.id == s3.id)
            #expect(sftp.rootURI == FileURI.remote(scheme: .sftp, host: sftp.id.uuidString, path: "/var/www"))
            #expect(sftp.effectivePort == 2222)
            #expect(s3.effectivePort == 443)

            // Update existing bookmark
            sftp.name = "Prod Server Updated"
            sftp.port = 22
            try store.upsert(sftp)
            #expect(store.allBookmarks().count == 2)
            #expect(store.bookmark(id: sftp.id)?.name == "Prod Server Updated")

            // Reload from disk with a brand new RemoteBookmarkStore instance
            let reloaded = RemoteBookmarkStore(storageURL: storageFile, keychain: testKeychain)
            #expect(reloaded.allBookmarks().count == 2)
            #expect(reloaded.bookmark(id: sftp.id)?.name == "Prod Server Updated")
            #expect(reloaded.bookmark(id: s3.id)?.bucket == "folio-assets")

            // Remove bookmark and verify disk persistence
            try reloaded.remove(id: sftp.id)
            #expect(reloaded.allBookmarks().count == 1)
            #expect(reloaded.bookmark(id: sftp.id) == nil)

            let reloadedAfterDelete = RemoteBookmarkStore(storageURL: storageFile, keychain: testKeychain)
            #expect(reloadedAfterDelete.allBookmarks().count == 1)
            #expect(reloadedAfterDelete.allBookmarks().first?.id == s3.id)
        }
    }

    // MARK: - 5. DirectoryWatcher Regression (Deep Subtree Noise vs Direct Child Events)

    @Test("DirectoryWatcher ignores deep subtree noise and detects direct child changes")
    func directoryWatcherIgnoresDeepSubtreeNoise() async throws {
        try await withTempDirectory { tempRoot in
            let watchedDir = tempRoot.appendingPathComponent("watched", isDirectory: true)
            let deepDir = watchedDir.appendingPathComponent("level1/level2", isDirectory: true)
            try FileManager.default.createDirectory(at: deepDir, withIntermediateDirectories: true)

            // Wait briefly so initial directory creation FSEvents settle before starting the stream.
            try await Task.sleep(for: .milliseconds(350))

            let watchedURI = FileURI.fileURL(watchedDir)
            let stream = LocalFileProvider().watchDirectory(at: watchedURI)

            actor EventCollector {
                var events: [FileSystemEvent] = []
                func append(_ event: FileSystemEvent) { events.append(event) }
                func snapshot() -> [FileSystemEvent] { events }
            }
            let collector = EventCollector()

            let listenTask = Task {
                for await event in stream {
                    await collector.append(event)
                }
            }
            defer { listenTask.cancel() }

            try await Task.sleep(for: .milliseconds(250))

            // 1. Write & modify files deep inside nested subdirectories — must NOT emit reload storms.
            let deepNoise1 = deepDir.appendingPathComponent("noise1.txt")
            let deepNoise2 = watchedDir.appendingPathComponent("level1/noise2.txt")
            try Data("deep noise 1".utf8).write(to: deepNoise1)
            try Data("deep noise 2".utf8).write(to: deepNoise2)
            try await Task.sleep(for: .milliseconds(500))

            let eventsAfterDeepNoise = await collector.snapshot()
            #expect(eventsAfterDeepNoise.isEmpty, "Deep subtree writes must not trigger directory watcher events, got: \(eventsAfterDeepNoise)")

            // 2. Create a direct child inside the watched directory — MUST emit an event.
            let directFile = watchedDir.appendingPathComponent("direct-child.txt")
            try Data("direct child".utf8).write(to: directFile)

            var sawDirectEvent = false
            for _ in 0..<20 {
                let current = await collector.snapshot()
                if !current.isEmpty {
                    sawDirectEvent = true
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(sawDirectEvent, "Direct child creation should trigger a DirectoryWatcher event")
        }
    }

    // MARK: - 6. Cloud Drive Auto-Discovery, Custom Store & Mounted Virtual Volume Helpers

    @Test("CloudDriveManager discovers iCloud, CloudStorage multi-accounts, and deduplicates classic sync folders")
    func cloudDriveAutoDiscoveryAndDeduplication() throws {
        try withTempDirectorySync { fakeHome in
            let fm = FileManager.default
            let iCloudDir = fakeHome.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
            let cloudStorage = fakeHome.appendingPathComponent("Library/CloudStorage", isDirectory: true)
            let gdrivePersonal = cloudStorage.appendingPathComponent("GoogleDrive-alice@gmail.com", isDirectory: true)
            let gdriveWork = cloudStorage.appendingPathComponent("GoogleDrive-bob@company.com", isDirectory: true)
            let oneDrivePersonal = cloudStorage.appendingPathComponent("OneDrive-Personal", isDirectory: true)
            let dropboxCloud = cloudStorage.appendingPathComponent("Dropbox", isDirectory: true)
            let boxCloud = cloudStorage.appendingPathComponent("Box-Box", isDirectory: true)
            let nextcloud = cloudStorage.appendingPathComponent("Nextcloud-home", isDirectory: true)
            let nutstoreClassic = fakeHome.appendingPathComponent("Nutstore Files", isDirectory: true)

            for dir in [iCloudDir, gdrivePersonal, gdriveWork, oneDrivePersonal, dropboxCloud, boxCloud, nextcloud, nutstoreClassic] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            // Symlink classic ~/Dropbox -> ~/Library/CloudStorage/Dropbox (must NOT duplicate)
            try fm.createSymbolicLink(
                at: fakeHome.appendingPathComponent("Dropbox"),
                withDestinationURL: dropboxCloud
            )

            let discovered = CloudDriveManager.discoverSystemCloudDrives(homeDirectory: fakeHome)

            // iCloud Drive appears first
            #expect(discovered.first?.kind == .iCloud)
            #expect(discovered.first?.name == "iCloud Drive")

            // Multi-account Google Drive disambiguated cleanly
            let gdrives = discovered.filter { $0.kind == .googleDrive }
            #expect(gdrives.count == 2)
            #expect(Set(gdrives.map(\.name)) == Set(["Google Drive (alice@gmail.com)", "Google Drive (bob@company.com)"]))

            // Single-account providers & generic CloudStorage providers
            #expect(discovered.contains(where: { $0.kind == .oneDrive && $0.name == "OneDrive" }))
            #expect(discovered.filter { $0.kind == .dropbox }.count == 1)
            #expect(discovered.contains(where: { $0.kind == .box && $0.name == "Box" }))
            #expect(discovered.contains(where: { $0.name == "Nextcloud" && $0.subtitle == "home" }))

            // Classic fallback folder picked up when not present in CloudStorage
            #expect(discovered.contains(where: { $0.kind == .jianguoyun && $0.name == "坚果云" }))
        }
    }

    @Test("CustomCloudDriveStore CRUD persistence and MountedVolume virtual capacity formatting")
    func customCloudDriveStoreAndVirtualVolumeCapacity() throws {
        try withTempDirectorySync { tempRoot in
            let storeFile = tempRoot.appendingPathComponent("cloud-drives.json")
            let store = CustomCloudDriveStore(storageURL: storeFile)
            #expect(store.allDrives().isEmpty)

            let gdriveDir = tempRoot.appendingPathComponent("MyGoogleDrive", isDirectory: true)
            try FileManager.default.createDirectory(at: gdriveDir, withIntermediateDirectories: true)

            var custom = CloudDriveItem(
                id: "custom:gdrive",
                name: "我的 Google 云盘",
                uri: FileURI.fileURL(gdriveDir),
                kind: .googleDrive,
                source: .custom
            )
            try store.upsert(custom)
            #expect(store.allDrives().count == 1)
            #expect(store.drive(id: custom.id)?.isAvailable == true)

            custom.name = "Google 工作空间"
            try store.upsert(custom)

            let reloaded = CustomCloudDriveStore(storageURL: storeFile)
            #expect(reloaded.allDrives().count == 1)
            #expect(reloaded.drive(id: custom.id)?.name == "Google 工作空间")

            try reloaded.remove(id: custom.id)
            #expect(CustomCloudDriveStore(storageURL: storeFile).allDrives().isEmpty)

            // Virtual mounted cloud drive (0/0 capacity, e.g. 115Mac) must not show misleading "0 KB"
            let virtualMount = MountedVolume(
                id: "/Volumes/115Mac",
                name: "115Mac",
                uri: FileURI.file("/Volumes/115Mac"),
                isInternal: false,
                isRemovable: false,
                isEjectable: false,
                isNetworkVolume: true,
                totalCapacity: 0,
                availableCapacity: 0
            )
            #expect(virtualMount.formattedAvailableSpace == nil)

            // Real full volume (totalCapacity > 0, availableCapacity == 0) still reports capacity
            let realFullDisk = MountedVolume(
                id: "/Volumes/FullSSD",
                name: "FullSSD",
                uri: FileURI.file("/Volumes/FullSSD"),
                isInternal: false,
                isRemovable: true,
                isEjectable: true,
                isNetworkVolume: false,
                totalCapacity: 500_000_000_000,
                availableCapacity: 0
            )
            #expect(realFullDisk.formattedAvailableSpace != nil)

            // Trash capability detection
            #expect(VolumeManager.supportsTrash(for: FileURI.fileURL(gdriveDir)))
            #expect(!VolumeManager.supportsTrash(for: FileURI.remote(scheme: .sftp, host: "srv", path: "/a")))

            // HiddenSystemCloudDriveStore persistence & discovery filtering
            let hiddenFile = tempRoot.appendingPathComponent("hidden-cloud-drives.json")
            let hiddenStore = HiddenSystemCloudDriveStore(storageURL: hiddenFile)
            #expect(hiddenStore.hiddenIDs().isEmpty)
            try hiddenStore.hide(id: "system:cloudstorage:OneDrive-Personal")
            #expect(hiddenStore.isHidden(id: "system:cloudstorage:OneDrive-Personal"))
            let reloadedHidden = HiddenSystemCloudDriveStore(storageURL: hiddenFile)
            #expect(reloadedHidden.isHidden(id: "system:cloudstorage:OneDrive-Personal"))

            let fakeHome = tempRoot.appendingPathComponent("fake-home", isDirectory: true)
            let oneDriveDir = fakeHome.appendingPathComponent("Library/CloudStorage/OneDrive-Personal", isDirectory: true)
            let gdriveDir2 = fakeHome.appendingPathComponent("Library/CloudStorage/GoogleDrive-me@gmail.com", isDirectory: true)
            try FileManager.default.createDirectory(at: oneDriveDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: gdriveDir2, withIntermediateDirectories: true)

            let filtered = CloudDriveManager.discoverSystemCloudDrives(
                homeDirectory: fakeHome,
                excludingIDs: reloadedHidden.hiddenIDs()
            )
            #expect(!filtered.contains(where: { $0.kind == .oneDrive }))
            #expect(filtered.contains(where: { $0.kind == .googleDrive }))

            try reloadedHidden.unhide(id: "system:cloudstorage:OneDrive-Personal")
            let restored = CloudDriveManager.discoverSystemCloudDrives(
                homeDirectory: fakeHome,
                excludingIDs: reloadedHidden.hiddenIDs()
            )
            #expect(restored.contains(where: { $0.kind == .oneDrive }))
        }
    }

    @Test("RemoteFileProvider disconnect cleans up per-bookmark caches and sessions")
    func remoteFileProviderDisconnectCleansResources() async throws {
        let bookmark = RemoteBookmark(
            name: "Temp SFTP",
            protocolType: .sftp,
            host: "127.0.0.1"
        )
        let fm = FileManager.default
        let sftpDir = fm.temporaryDirectory
            .appendingPathComponent("FolioSFTPCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        let previewDir = fm.temporaryDirectory
            .appendingPathComponent("FolioPreviewCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        try fm.createDirectory(at: sftpDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
        try Data("cached".utf8).write(to: sftpDir.appendingPathComponent("test.txt"))
        try Data("preview".utf8).write(to: previewDir.appendingPathComponent("img.png"))

        let provider = RemoteFileProvider(scheme: .sftp)
        await provider.disconnect(bookmark: bookmark)

        #expect(!fm.fileExists(atPath: sftpDir.path))
        #expect(!fm.fileExists(atPath: previewDir.path))
        #expect(!provider.hasActiveSession(for: bookmark.id))
    }

    // MARK: - Helpers

    private func runProcess(executable: String, arguments: [String], currentDirectory: URL? = nil) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        if let cwd = currentDirectory {
            proc.currentDirectoryURL = cwd
        }
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    }
}

import FolioCore
@testable import FolioCore
import Foundation
import Testing

// MARK: - Minimal remote mock with symlink support for VFSRouter symlink-contract tests

private final class R3RemoteMock: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme = .sftp
    let capabilities: ProviderCapabilities = .remoteFull

    private struct Entry {
        var isDirectory: Bool
        var data: Data?
        var isSymlink: Bool = false
        var symlinkTarget: String?
        var identity: String?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    private static func key(_ host: String, _ path: String) -> String {
        "\(host.lowercased())|\(normalize(path))"
    }

    private static func normalize(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path.hasPrefix("/") ? path : "/\(path)"
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private func ensureParents(_ host: String, _ path: String) {
        entries["\(host.lowercased())|/"] = Entry(isDirectory: true)
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty && parent != "/" {
            entries[Self.key(host, parent)] = Entry(isDirectory: true)
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    func seedDirectory(host: String, path: String) {
        lock.withLock {
            ensureParents(host, path)
            entries[Self.key(host, path)] = Entry(isDirectory: true)
        }
    }

    func seedFile(host: String, path: String, data: Data) {
        lock.withLock {
            ensureParents(host, path)
            entries[Self.key(host, path)] = Entry(isDirectory: false, data: data, identity: "mock:\(UUID().uuidString)")
        }
    }

    func seedSymlink(host: String, path: String, target: String?) {
        lock.withLock {
            ensureParents(host, path)
            entries[Self.key(host, path)] = Entry(isDirectory: false, data: Data(), isSymlink: true, symlinkTarget: target)
        }
    }

    private static func makeItem(uri: FileURI, host: String, path: String, entry: Entry) -> FileItem {
        let name = path == "/" ? "/" : (path as NSString).lastPathComponent
        if entry.isSymlink {
            return FileItem(
                uri: FileURI.remote(scheme: .sftp, host: host, path: path),
                name: name,
                kind: .symlink,
                size: 0,
                isSymlink: true,
                symlinkTarget: entry.symlinkTarget,
                fileIdentity: entry.identity,
                fileIdentityStrength: .weak
            )
        }
        if entry.isDirectory {
            return FileItem(uri: FileURI.remote(scheme: .sftp, host: host, path: path), name: name, kind: .folder)
        }
        return FileItem(
            uri: FileURI.remote(scheme: .sftp, host: host, path: path),
            name: name,
            kind: .regularFile,
            size: Int64(entry.data?.count ?? 0),
            fileIdentity: entry.identity,
            fileIdentityStrength: .strong
        )
    }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let host = uri.host ?? ""
        let dir = Self.normalize(uri.path)
        let result: Result<[FileItem], Error> = lock.withLock {
            guard entries[Self.key(host, dir)]?.isDirectory == true else {
                return .failure(VFSError.notFound(uri))
            }
            let prefix = "\(host.lowercased())|"
            var items: [FileItem] = []
            for (key, entry) in entries where key.hasPrefix(prefix) {
                let path = String(key.dropFirst(prefix.count))
                guard path != "/", (path as NSString).deletingLastPathComponent == dir else { continue }
                items.append(Self.makeItem(uri: uri, host: host, path: path, entry: entry))
            }
            return .success(options.apply(to: items))
        }
        return AsyncThrowingStream { continuation in
            switch result {
            case .success(let items):
                if !items.isEmpty { continuation.yield(items) }
                continuation.finish()
            case .failure(let error):
                continuation.finish(throwing: error)
            }
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        let host = uri.host ?? ""
        let path = Self.normalize(uri.path)
        return try lock.withLock {
            guard let entry = entries[Self.key(host, path)] else { throw VFSError.notFound(uri) }
            return Self.makeItem(uri: uri, host: host, path: path, entry: entry)
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let host = uri.host ?? ""
        let path = Self.normalize(uri.path)
        let data: Data = try lock.withLock {
            guard let entry = entries[Self.key(host, path)], !entry.isDirectory else { throw VFSError.notFound(uri) }
            return entry.data ?? Data()
        }
        return MemoryFileReadStream(data: data)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        let host = uri.host ?? ""
        let path = Self.normalize(uri.path)
        return R3MockWriteStream { [weak self] data in
            self?.seedFile(host: host, path: path, data: data)
        }
    }

    func createDirectory(at uri: FileURI) async throws {
        seedDirectory(host: uri.host ?? "", path: uri.path)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        guard source.isSameRemoteConnection(as: destination) else {
            throw VFSError.unsupportedOperation("cross connection")
        }
        let host = source.host ?? ""
        let srcKey = Self.key(host, source.path)
        let dstKey = Self.key(host, destination.path)
        try lock.withLock {
            guard let entry = entries[srcKey] else { throw VFSError.notFound(source) }
            guard entries[dstKey] == nil else { throw VFSError.alreadyExists(destination) }
            if entry.isDirectory {
                let prefix = "\(srcKey)/"
                var moved: [(String, Entry)] = []
                for (key, value) in entries where key == srcKey || key.hasPrefix(prefix) {
                    moved.append((key, value))
                }
                for (key, _) in moved { entries.removeValue(forKey: key) }
                for (key, value) in moved {
                    entries["\(dstKey)\(String(key.dropFirst(srcKey.count)))"] = value
                }
            } else {
                entries.removeValue(forKey: srcKey)
                entries[dstKey] = entry
            }
        }
    }

    func trash(itemAt uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("no trash")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let host = uri.host ?? ""
        let key = Self.key(host, uri.path)
        lock.withLock {
            guard let entry = entries[key] else { return }
            if entry.isDirectory {
                let prefix = "\(key)/"
                for existing in entries.keys where existing == key || existing.hasPrefix(prefix) {
                    entries.removeValue(forKey: existing)
                }
            } else {
                entries.removeValue(forKey: key)
            }
        }
    }
}

private final class R3MockWriteStream: FileWriteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var closed = false
    private let onCommit: @Sendable (Data) -> Void

    init(onCommit: @escaping @Sendable (Data) -> Void) {
        self.onCommit = onCommit
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        lock.withLock { buffer.append(data) }
    }

    func close() async throws {
        let data: Data? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            return buffer
        }
        if let data { onCommit(data) }
    }

    func abort() async {
        lock.withLock { closed = true; buffer = Data() }
    }
}

private func r3TempDir(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func r3LocalRouter() -> (VFSRouter, LocalFileProvider) {
    let provider = LocalFileProvider()
    let router = VFSRouter(registerDefaults: false)
    router.register(provider)
    return (router, provider)
}

// MARK: - R3-01: manifest identity verification & non-recursive cleanup

@Suite("R3 Foundation — manifest identity & non-recursive source cleanup")
struct R3ManifestIdentityTests {
    @Test("Replacing a copied source file with another file preserves the new file and reports a skip")
    func cleanupSkipsReplacedFile() async throws {
        let root = try r3TempDir("R3ReplacedFile")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, _) = r3LocalRouter()

        let src = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("OLD-A".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data("B".utf8).write(to: src.appendingPathComponent("b.txt"))
        let manifest = CopiedTreeManifest(
            rootIsDirectory: true,
            rootIdentity: CopiedMemberIdentity.captureLocal(url: src),
            members: [
                CopiedTreeMember(
                    relativePath: "a.txt",
                    isDirectory: false,
                    identity: CopiedMemberIdentity.captureLocal(url: src.appendingPathComponent("a.txt"))
                ),
                CopiedTreeMember(
                    relativePath: "b.txt",
                    isDirectory: false,
                    identity: CopiedMemberIdentity.captureLocal(url: src.appendingPathComponent("b.txt"))
                )
            ]
        )

        // Simulate an external program replacing a.txt with a brand-new file (new inode).
        let aURL = src.appendingPathComponent("a.txt")
        let replacement = root.appendingPathComponent("replacement.tmp")
        try Data("NEW-A-CONTENT".utf8).write(to: replacement)
        try fm.removeItem(at: aURL)
        try fm.moveItem(at: replacement, to: aURL)

        let report = await SourceTreeCleaner.cleanup(
            sourceRoot: FileURI.fileURL(src),
            manifest: manifest,
            router: router
        )

        // b.txt was unchanged and is removed; the replaced a.txt and root stay.
        #expect(try Data(contentsOf: aURL) == Data("NEW-A-CONTENT".utf8))
        #expect(!fm.fileExists(atPath: src.appendingPathComponent("b.txt").path))
        #expect(report.hasFailures == false)
        #expect(report.rootRemoved == false)
        #expect(report.removedFileMembers.map(\.relativePath) == ["b.txt"])
        #expect(report.skippedMembers.contains { $0.relativePath == "a.txt" })
        #expect(report.skippedMembers.first { $0.relativePath == "a.txt" }?.reason.contains("身份") == true)
        #expect(report.onlyNewContentRemains)
    }

    @Test("An in-place edit with the same size but a changed mtime is preserved")
    func cleanupSkipsInPlaceEditedFile() async throws {
        let root = try r3TempDir("R3EditedFile")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, _) = r3LocalRouter()

        let src = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        let aURL = src.appendingPathComponent("a.txt")
        try Data("AAAA".utf8).write(to: aURL)
        let manifest = CopiedTreeManifest(
            rootIsDirectory: false,
            rootIdentity: CopiedMemberIdentity.captureLocal(url: aURL),
            members: []
        )
        // In-place same-size edit: inode unchanged, size unchanged, mtime changes.
        let handle = try FileHandle(forWritingTo: aURL)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data("BBBB".utf8))
        try handle.close()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)], ofItemAtPath: aURL.path)

        let report = await SourceTreeCleaner.cleanup(
            sourceRoot: FileURI.fileURL(aURL),
            manifest: manifest,
            router: router
        )
        #expect(try Data(contentsOf: aURL) == Data("BBBB".utf8))
        #expect(report.rootRemoved == false)
        #expect(report.hasFailures == false)
        #expect(report.skippedMembers.contains { $0.relativePath.isEmpty && $0.reason.contains("修改时间") })
    }

    @Test("A copied file replaced by a non-empty directory is never recursively deleted")
    func cleanupSkipsFileReplacedByNonEmptyDirectory() async throws {
        let root = try r3TempDir("R3FileToDirectory")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, _) = r3LocalRouter()

        let src = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        let aURL = src.appendingPathComponent("a.txt")
        try Data("OLD".utf8).write(to: aURL)
        let manifest = CopiedTreeManifest(
            rootIsDirectory: true,
            rootIdentity: CopiedMemberIdentity.captureLocal(url: src),
            members: [
                CopiedTreeMember(
                    relativePath: "a.txt",
                    isDirectory: false,
                    identity: CopiedMemberIdentity.captureLocal(url: aURL)
                )
            ]
        )
        // Replace a.txt with a non-empty directory of the same name.
        try fm.removeItem(at: aURL)
        try fm.createDirectory(at: aURL.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try Data("KEEP-ME".utf8).write(to: aURL.appendingPathComponent("nested/keep.txt"))

        let report = await SourceTreeCleaner.cleanup(
            sourceRoot: FileURI.fileURL(src),
            manifest: manifest,
            router: router
        )
        #expect(try Data(contentsOf: aURL.appendingPathComponent("nested/keep.txt")) == Data("KEEP-ME".utf8))
        #expect(fm.fileExists(atPath: aURL.path))
        #expect(report.hasFailures == false)
        #expect(report.removedFileMembers.isEmpty)
        #expect(report.skippedMembers.contains { $0.relativePath == "a.txt" && $0.reason.contains("类型") })
    }

    @Test("removeNonDirectoryItem refuses directories without deleting their contents")
    func removeNonDirectoryItemRefusesDirectories() async throws {
        let root = try r3TempDir("R3RemoveNonDir")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, _) = r3LocalRouter()

        let dir = root.appendingPathComponent("dir", isDirectory: true)
        try fm.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("KEEP".utf8).write(to: dir.appendingPathComponent("sub/keep.txt"))
        do {
            try await router.removeNonDirectoryItem(at: FileURI.fileURL(dir))
            Issue.record("Expected refusal to remove a directory")
        } catch let error as VFSError {
            if case .ioError = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(try Data(contentsOf: dir.appendingPathComponent("sub/keep.txt")) == Data("KEEP".utf8))

        // Plain file and symlink are removed with unlink semantics.
        let file = root.appendingPathComponent("file.txt")
        try Data("X".utf8).write(to: file)
        try await router.removeNonDirectoryItem(at: FileURI.fileURL(file))
        #expect(!fm.fileExists(atPath: file.path))

        let target = root.appendingPathComponent("target.txt")
        try Data("T".utf8).write(to: target)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "target.txt")
        try await router.removeNonDirectoryItem(at: FileURI.fileURL(link))
        var st = stat()
        #expect(Darwin.lstat(link.path, &st) != 0)
        #expect(try Data(contentsOf: target) == Data("T".utf8), "unlink must not touch the symlink target")
    }
}

// MARK: - R3-03: exclusive rename fallback via link(2) / directory refusal

@Suite("R3 Foundation — exclusive rename fallback")
struct R3ExclusiveRenameFallbackTests {
    private func unsupportedRename() -> ExclusiveRename.RenameExclusiveFunction {
        { _, _, _ in (-1, ENOTSUP) }
    }

    @Test("File fallback uses link+unlink and never overwrites a racing destination")
    func fileFallbackLinkUnlink() throws {
        let root = try r3TempDir("R3ExclusiveFallback")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let source = root.appendingPathComponent("source.txt")
        try Data("SRC".utf8).write(to: source)
        let dest = root.appendingPathComponent("dest.txt")

        // No destination: link+unlink moves the file.
        let moved = ExclusiveRename.rename(source: source, destination: dest, renameExclusive: unsupportedRename())
        if case .renamed = moved {} else { Issue.record("Expected link fallback rename, got \(moved)") }
        #expect(!fm.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: dest) == Data("SRC".utf8))

        // Destination exists: link(2) returns EEXIST atomically; nothing is overwritten.
        let source2 = root.appendingPathComponent("source2.txt")
        try Data("SRC2".utf8).write(to: source2)
        let race = ExclusiveRename.rename(source: source2, destination: dest, renameExclusive: unsupportedRename())
        if case .destinationExists = race {} else { Issue.record("Expected destinationExists, got \(race)") }
        #expect(try Data(contentsOf: dest) == Data("SRC".utf8))
        #expect(try Data(contentsOf: source2) == Data("SRC2".utf8))
    }

    @Test("Symlink fallback moves the link itself and directory fallback is refused")
    func symlinkAndDirectoryFallback() throws {
        let root = try r3TempDir("R3ExclusiveFallbackKinds")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let target = root.appendingPathComponent("target.txt")
        try Data("TARGET".utf8).write(to: target)
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "target.txt")
        let movedLink = root.appendingPathComponent("moved-link")
        let linkOutcome = ExclusiveRename.rename(source: link, destination: movedLink, renameExclusive: unsupportedRename())
        if case .renamed = linkOutcome {} else { Issue.record("Expected symlink fallback rename, got \(linkOutcome)") }
        var st = stat()
        #expect(Darwin.lstat(movedLink.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFLNK)
        #expect(try fm.destinationOfSymbolicLink(atPath: movedLink.path) == "target.txt")
        #expect(try Data(contentsOf: target) == Data("TARGET".utf8), "target content untouched")

        // Directory: never degrade to lstat + rename.
        let dir = root.appendingPathComponent("dir", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("INSIDE".utf8).write(to: dir.appendingPathComponent("x.txt"))
        let dirDest = root.appendingPathComponent("dir-dest", isDirectory: true)
        let dirOutcome = ExclusiveRename.rename(source: dir, destination: dirDest, renameExclusive: unsupportedRename())
        if case .unsupported = dirOutcome {} else { Issue.record("Expected directory fallback to be unsupported, got \(dirOutcome)") }
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("x.txt").path))
        #expect(!fm.fileExists(atPath: dirDest.path))
    }

    @Test("LocalFileProvider.move and moveExclusive refuse directory fallback on ENOTSUP and move files via linkat+unlink")
    func localProviderExclusiveFallbackOnENOTSUP() async throws {
        let root = try r3TempDir("R3ExclusiveLocalDir")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let provider = LocalFileProvider()

        // Two directories: one exercised through `move`, one through `moveExclusive`.
        let dirMove = root.appendingPathComponent("dir-move", isDirectory: true)
        let dirMoveDest = root.appendingPathComponent("dir-move-dest", isDirectory: true)
        let dirExclusive = root.appendingPathComponent("dir-exclusive", isDirectory: true)
        let dirExclusiveDest = root.appendingPathComponent("dir-exclusive-dest", isDirectory: true)
        for (dir, name) in [(dirMove, "move"), (dirExclusive, "exclusive")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("KEEP-\(name)".utf8).write(to: dir.appendingPathComponent("a.txt"))
        }
        // Two files: one through `move`, one through `moveExclusive`.
        let fileMove = root.appendingPathComponent("file-move.txt")
        let fileMoveDest = root.appendingPathComponent("file-move-dest.txt")
        let fileExclusive = root.appendingPathComponent("file-exclusive.txt")
        let fileExclusiveDest = root.appendingPathComponent("file-exclusive-dest.txt")
        try Data("FILE-MOVE".utf8).write(to: fileMove)
        try Data("FILE-EXCLUSIVE".utf8).write(to: fileExclusive)

        try await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, ENOTSUP) }) {
            // Directory through `move`: explicit refusal, never moveItem.
            do {
                try await provider.move(from: FileURI.fileURL(dirMove), to: FileURI.fileURL(dirMoveDest))
                Issue.record("Expected directory move to be refused without RENAME_EXCL")
            } catch let error as VFSError {
                if case .unsupportedOperation(let message) = error {
                    #expect(message.contains("RENAME_EXCL"))
                    #expect(message.contains("目录"))
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }
            #expect(try Data(contentsOf: dirMove.appendingPathComponent("a.txt")) == Data("KEEP-move".utf8))
            #expect(!fm.fileExists(atPath: dirMoveDest.path))

            // Directory through `moveExclusive`: same explicit refusal, never moveItem.
            do {
                try await provider.moveExclusive(from: FileURI.fileURL(dirExclusive), to: FileURI.fileURL(dirExclusiveDest))
                Issue.record("Expected directory moveExclusive to be refused without RENAME_EXCL")
            } catch let error as VFSError {
                if case .unsupportedOperation(let message) = error {
                    #expect(message.contains("RENAME_EXCL"))
                    #expect(message.contains("目录"))
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }
            #expect(try Data(contentsOf: dirExclusive.appendingPathComponent("a.txt")) == Data("KEEP-exclusive".utf8))
            #expect(!fm.fileExists(atPath: dirExclusiveDest.path))

            // Files fall back to linkat+unlink under ENOTSUP (both entry points).
            try await provider.move(from: FileURI.fileURL(fileMove), to: FileURI.fileURL(fileMoveDest))
            #expect(!fm.fileExists(atPath: fileMove.path))
            #expect(try Data(contentsOf: fileMoveDest) == Data("FILE-MOVE".utf8))

            try await provider.moveExclusive(from: FileURI.fileURL(fileExclusive), to: FileURI.fileURL(fileExclusiveDest))
            #expect(!fm.fileExists(atPath: fileExclusive.path))
            #expect(try Data(contentsOf: fileExclusiveDest) == Data("FILE-EXCLUSIVE".utf8))
        }

        // When even the linkat fallback is unavailable (e.g., EIO/EPERM), file moves are refused
        // with a file-specific unsupportedOperation message; nothing is moved or overwritten.
        let refusedFile = root.appendingPathComponent("file-refused.txt")
        let refusedDest = root.appendingPathComponent("file-refused-dest.txt")
        try Data("REFUSED-FILE".utf8).write(to: refusedFile)
        do {
            try await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, EIO) }) {
                try await provider.moveExclusive(
                    from: FileURI.fileURL(refusedFile),
                    to: FileURI.fileURL(refusedDest)
                )
            }
            Issue.record("Expected file moveExclusive to be refused when link fallback is unavailable")
        } catch let error as VFSError {
            if case .unsupportedOperation(let message) = error {
                #expect(message.contains("RENAME_EXCL"))
                #expect(message.contains("文件"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(try Data(contentsOf: refusedFile) == Data("REFUSED-FILE".utf8))
        #expect(!fm.fileExists(atPath: refusedDest.path))

        // Outside the task-local scope the real RENAME_EXCL path is used again and an ordinary
        // directory move succeeds (sanity check that the override did not leak).
        let dirNormal = root.appendingPathComponent("dir-normal", isDirectory: true)
        let dirNormalDest = root.appendingPathComponent("dir-normal-dest", isDirectory: true)
        try fm.createDirectory(at: dirNormal, withIntermediateDirectories: true)
        try Data("NORMAL".utf8).write(to: dirNormal.appendingPathComponent("a.txt"))
        try await provider.moveExclusive(from: FileURI.fileURL(dirNormal), to: FileURI.fileURL(dirNormalDest))
        #expect(!fm.fileExists(atPath: dirNormal.path))
        #expect(try Data(contentsOf: dirNormalDest.appendingPathComponent("a.txt")) == Data("NORMAL".utf8))
    }

    @Test("ExclusiveRename task-local override is isolated between concurrent tasks")
    func renameOverrideIsTaskLocal() async throws {
        let root = try r3TempDir("R3ExclusiveTaskLocal")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let provider = LocalFileProvider()
        let overriddenDir = root.appendingPathComponent("overridden", isDirectory: true)
        let overriddenDest = root.appendingPathComponent("overridden-dest", isDirectory: true)
        let normalDir = root.appendingPathComponent("normal", isDirectory: true)
        let normalDest = root.appendingPathComponent("normal-dest", isDirectory: true)
        for dir in [overriddenDir, normalDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("X".utf8).write(to: dir.appendingPathComponent("a.txt"))
        }

        // Task A holds an ENOTSUP override for 150 ms. Task B starts 30 ms later, while A's
        // override is active, and performs an ordinary directory move that must NOT see it.
        let overriddenTask = Task { () -> Bool in
            await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, ENOTSUP) }) {
                try? await Task.sleep(nanoseconds: 150_000_000)
                do {
                    try await provider.move(
                        from: FileURI.fileURL(overriddenDir),
                        to: FileURI.fileURL(overriddenDest)
                    )
                    return false
                } catch let error as VFSError {
                    if case .unsupportedOperation = error {
                        return !FileManager.default.fileExists(atPath: overriddenDest.path)
                    }
                    return false
                } catch {
                    return false
                }
            }
        }
        let normalTask = Task { () -> Bool in
            try? await Task.sleep(nanoseconds: 30_000_000)
            do {
                try await provider.move(
                    from: FileURI.fileURL(normalDir),
                    to: FileURI.fileURL(normalDest)
                )
                return true
            } catch {
                return false
            }
        }
        let overriddenOK = await overriddenTask.value
        let normalOK = await normalTask.value
        #expect(overriddenOK, "the overridden task must see its ENOTSUP refusal")
        #expect(normalOK, "an unrelated concurrent task must still use the real RENAME_EXCL path")
        #expect(try Data(contentsOf: normalDest.appendingPathComponent("a.txt")) == Data("X".utf8))
    }
}

// MARK: - R3-05 / R3-06 local primitives

@Suite("R3 Foundation — exclusive create & conditional delete")
struct R3ExclusiveCreateAndIdentityTests {
    @Test("createFileExclusive never truncates an existing file; concurrent creates have exactly one winner")
    func createFileExclusiveConcurrency() async throws {
        let root = try r3TempDir("R3CreateExclusive")
        defer { try? FileManager.default.removeItem(at: root) }
        let (router, _) = r3LocalRouter()

        let target = root.appendingPathComponent("new.txt")
        try await router.createFileExclusive(at: FileURI.fileURL(target), contents: Data("WINNER".utf8))
        #expect(try Data(contentsOf: target) == Data("WINNER".utf8))

        do {
            try await router.createFileExclusive(at: FileURI.fileURL(target), contents: Data("LOSER".utf8))
            Issue.record("Expected alreadyExists for an existing file")
        } catch let error as VFSError {
            if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(try Data(contentsOf: target) == Data("WINNER".utf8), "existing content must never be truncated")

        // Concurrent creates on a fresh path: exactly one wins, content is not interleaved/truncated.
        let raceURL = root.appendingPathComponent("race.txt")
        let raceURI = FileURI.fileURL(raceURL)
        let outcomes = await withTaskGroup(of: Bool.self) { group -> [Bool] in
            for index in 0..<8 {
                group.addTask {
                    do {
                        try await router.createFileExclusive(
                            at: raceURI,
                            contents: Data("CONTENT-\(index)".utf8)
                        )
                        return true
                    } catch let error as VFSError {
                        if case .alreadyExists = error { return false }
                        return false
                    } catch {
                        return false
                    }
                }
            }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        #expect(outcomes.filter { $0 }.count == 1, "exactly one concurrent exclusive create may succeed")
        let finalData = try Data(contentsOf: raceURL)
        let text = try #require(String(data: finalData, encoding: .utf8))
        #expect(text.hasPrefix("CONTENT-"))
        #expect(finalData.count == "CONTENT-0".count)
    }

    @Test("Local conditional delete verifies the strong identity token")
    func localConditionalDelete() async throws {
        let root = try r3TempDir("R3ConditionalDelete")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, _) = r3LocalRouter()

        let target = root.appendingPathComponent("note.txt")
        try Data("V1".utf8).write(to: target)
        let item = try #require(try await router.probeItem(at: FileURI.fileURL(target)))
        let token = try #require(item.fileIdentity)
        #expect(item.effectiveIdentityStrength == .strong)

        // Wrong token: refuse and keep the file.
        do {
            try await router.deletePermanentlyIfMatches(at: FileURI.fileURL(target), expectedIdentity: "local:0:0:0")
            Issue.record("Expected identityMismatch")
        } catch let error as VFSError {
            if case .identityMismatch = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(fm.fileExists(atPath: target.path))

        // Replace with a new file: old token no longer matches.
        let replacement = root.appendingPathComponent("replacement.tmp")
        try Data("V2".utf8).write(to: replacement)
        try fm.removeItem(at: target)
        try fm.moveItem(at: replacement, to: target)
        do {
            try await router.deletePermanentlyIfMatches(at: FileURI.fileURL(target), expectedIdentity: token)
            Issue.record("Expected identityMismatch for a replaced file")
        } catch let error as VFSError {
            if case .identityMismatch = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(try Data(contentsOf: target) == Data("V2".utf8))

        // Matching token deletes exactly that file.
        let newItem = try #require(try await router.probeItem(at: FileURI.fileURL(target)))
        try await router.deletePermanentlyIfMatches(
            at: FileURI.fileURL(target),
            expectedIdentity: try #require(newItem.fileIdentity)
        )
        #expect(!fm.fileExists(atPath: target.path))
    }
}

// MARK: - R3-04: staging ownership

@Suite("R3 Foundation — staging ownership")
struct R3StagingOwnershipTests {
    @Test("Ownership cleanup removes only the object this task created")
    func ownershipCleanup() async throws {
        let root = try r3TempDir("R3Ownership")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, _) = r3LocalRouter()

        // Never marked: cleanup must not touch an existing competing object.
        let competing = root.appendingPathComponent("competing.txt")
        try Data("COMPETING".utf8).write(to: competing)
        let notOwned = StagingOwnership(uri: FileURI.fileURL(competing))
        #expect(notOwned.wasCreatedByUs == false)
        let didClean = await notOwned.cleanup(router: router)
        #expect(didClean == false)
        #expect(try Data(contentsOf: competing) == Data("COMPETING".utf8))

        // Created by us and unchanged: cleaned up.
        let ours = root.appendingPathComponent("ours.txt")
        try Data("OURS".utf8).write(to: ours)
        let owned = StagingOwnership(uri: FileURI.fileURL(ours))
        owned.markCreated(identity: CopiedMemberIdentity.captureLocal(url: ours))
        #expect(owned.wasCreatedByUs)
        let cleaned = await owned.cleanup(router: router)
        #expect(cleaned)
        #expect(!fm.fileExists(atPath: ours.path))

        // Created by us, then replaced by a competing object: identity mismatch → preserved.
        let replaced = root.appendingPathComponent("replaced.txt")
        try Data("OURS".utf8).write(to: replaced)
        let replacedOwnership = StagingOwnership(uri: FileURI.fileURL(replaced))
        replacedOwnership.markCreated(identity: CopiedMemberIdentity.captureLocal(url: replaced))
        let tmp = root.appendingPathComponent("other.tmp")
        try Data("OTHER".utf8).write(to: tmp)
        try fm.removeItem(at: replaced)
        try fm.moveItem(at: tmp, to: replaced)
        let cleanedReplaced = await replacedOwnership.cleanup(router: router)
        #expect(cleanedReplaced == false)
        #expect(try Data(contentsOf: replaced) == Data("OTHER".utf8))

        // Directory staging tree: owned tree is removed recursively.
        let stagedDir = root.appendingPathComponent("stage-dir", isDirectory: true)
        try fm.createDirectory(at: stagedDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("X".utf8).write(to: stagedDir.appendingPathComponent("sub/x.txt"))
        let dirOwnership = StagingOwnership(uri: FileURI.fileURL(stagedDir))
        dirOwnership.markCreated(identity: CopiedMemberIdentity.captureLocal(url: stagedDir))
        let cleanedDir = await dirOwnership.cleanup(router: router)
        #expect(cleanedDir)
        #expect(!fm.fileExists(atPath: stagedDir.path))
    }
}

// MARK: - R3-13 / R3-14: VFSRouter symlink contract

@Suite("R3 Foundation — VFSRouter symlink contract")
struct R3VFSRouterSymlinkTests {
    private func makeRouter() -> (VFSRouter, R3RemoteMock) {
        let router = VFSRouter(registerDefaults: false)
        let remote = R3RemoteMock()
        router.register(LocalFileProvider())
        router.register(remote)
        return (router, remote)
    }

    @Test("A symlink with no verifiable target is rejected instead of byte-copied")
    func symlinkWithoutTargetRejected() async throws {
        let root = try r3TempDir("R3SymlinkNoTarget")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, remote) = makeRouter()
        remote.seedDirectory(host: "srv", path: "/pkg")
        remote.seedFile(host: "srv", path: "/pkg/file.txt", data: Data("F".utf8))
        remote.seedSymlink(host: "srv", path: "/pkg/link", target: nil)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        do {
            try await router.copy(
                from: FileURI.remote(scheme: .sftp, host: "srv", path: "/pkg"),
                to: FileURI.fileURL(destDir.appendingPathComponent("pkg"))
            )
            Issue.record("Expected symlink without target to be rejected")
        } catch let error as VFSError {
            if case .unsupportedOperation(let message) = error {
                #expect(message.contains("符号链接"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(!fm.fileExists(atPath: destDir.appendingPathComponent("pkg").path))
        let leftovers = try fm.contentsOfDirectory(atPath: destDir.path).filter { $0.contains(".folio-transfer-") }
        #expect(leftovers.isEmpty)
        // Source remains intact.
        let sourceItem = try await remote.metadata(for: FileURI.remote(scheme: .sftp, host: "srv", path: "/pkg/link"))
        #expect(sourceItem.isSymlink)

        // Nested symlink: the same refusal applies recursively.
        remote.seedDirectory(host: "srv", path: "/pkg2/inner")
        remote.seedSymlink(host: "srv", path: "/pkg2/inner/link", target: nil)
        do {
            try await router.copy(
                from: FileURI.remote(scheme: .sftp, host: "srv", path: "/pkg2"),
                to: FileURI.fileURL(destDir.appendingPathComponent("pkg2"))
            )
            Issue.record("Expected nested symlink without target to be rejected")
        } catch {
            // expected
        }
        #expect(!fm.fileExists(atPath: destDir.appendingPathComponent("pkg2").path))
        #expect(try fm.contentsOfDirectory(atPath: destDir.path).filter { $0.contains(".folio-transfer-") }.isEmpty)
    }

    @Test("A symlink with a known target is recreated as a link when the target supports symlinks")
    func symlinkWithTargetRecreated() async throws {
        let root = try r3TempDir("R3SymlinkKnownTarget")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let (router, remote) = makeRouter()
        remote.seedDirectory(host: "srv", path: "/pkg")
        remote.seedFile(host: "srv", path: "/pkg/file.txt", data: Data("F".utf8))
        remote.seedSymlink(host: "srv", path: "/pkg/link", target: "file.txt")
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        try await router.copy(
            from: FileURI.remote(scheme: .sftp, host: "srv", path: "/pkg"),
            to: FileURI.fileURL(destDir.appendingPathComponent("pkg"))
        )
        let copiedLink = destDir.appendingPathComponent("pkg/link")
        var st = stat()
        #expect(Darwin.lstat(copiedLink.path, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFLNK)
        #expect(try fm.destinationOfSymbolicLink(atPath: copiedLink.path) == "file.txt")
        #expect(try Data(contentsOf: destDir.appendingPathComponent("pkg/file.txt")) == Data("F".utf8))
    }
}

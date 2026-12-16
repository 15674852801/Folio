import FolioCore
@testable import FolioCore
import Foundation
import Testing

// MARK: - Minimal multi-host mock for VFSRouter cross-connection move tests

private final class R2MockProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme = .webdav
    let capabilities: ProviderCapabilities = .remoteFull

    private struct Entry {
        var data: Data?
        var isDirectory: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var readHook: (@Sendable (_ host: String, _ path: String) -> Void)?
    private var deleteErrors: [String: VFSError] = [:]
    private var metadataSizeOverrides: [String: Int64] = [:]

    private static func key(_ host: String, _ path: String) -> String {
        let normalized: String
        if path.isEmpty || path == "/" {
            normalized = "/"
        } else {
            var p = path.hasPrefix("/") ? path : "/\(path)"
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            normalized = p
        }
        return "\(host.lowercased())|\(normalized)"
    }

    private static func normalize(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path.hasPrefix("/") ? path : "/\(path)"
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    func setReadHook(_ hook: @escaping @Sendable (_ host: String, _ path: String) -> Void) {
        lock.withLock { readHook = hook }
    }

    func setDeleteError(host: String, path: String, error: VFSError) {
        lock.withLock { deleteErrors[Self.key(host, path)] = error }
    }

    /// Overrides the size advertised by metadata/listing while the actual object/stream keeps its
    /// real length (models a truncated remote download for R2-04).
    func setMetadataSizeOverride(host: String, path: String, size: Int64) {
        lock.withLock { metadataSizeOverrides[Self.key(host, path)] = size }
    }

    private func ensureParentsLocked(host: String, path: String) {
        entries["\(host.lowercased())|/"] = Entry(data: nil, isDirectory: true)
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty && parent != "/" {
            entries[Self.key(host, parent)] = Entry(data: nil, isDirectory: true)
            parent = (parent as NSString).deletingLastPathComponent
        }
    }

    func seedDirectory(host: String, path: String) {
        lock.withLock {
            ensureParentsLocked(host: host, path: path)
            entries[Self.key(host, path)] = Entry(data: nil, isDirectory: true)
        }
    }

    func seedFile(host: String, path: String, data: Data) {
        lock.withLock {
            ensureParentsLocked(host: host, path: path)
            entries[Self.key(host, path)] = Entry(data: data, isDirectory: false)
        }
    }

    func fileData(host: String, path: String) -> Data? {
        lock.withLock { entries[Self.key(host, path)]?.data }
    }

    func hasDirectory(host: String, path: String) -> Bool {
        lock.withLock { entries[Self.key(host, path)]?.isDirectory == true }
    }

    func allLabels() -> [String] {
        lock.withLock { Array(entries.keys) }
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
                guard path != "/" else { continue }
                guard (path as NSString).deletingLastPathComponent == dir else { continue }
                let name = (path as NSString).lastPathComponent
                let childURI = FileURI.remote(scheme: scheme, host: host, path: path)
                if entry.isDirectory {
                    items.append(FileItem(uri: childURI, name: name, kind: .folder))
                } else {
                    let actual = Int64(entry.data?.count ?? 0)
                    let advertised = metadataSizeOverrides[key] ?? actual
                    items.append(FileItem(uri: childURI, name: name, kind: .regularFile, size: advertised))
                }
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
            let name = path == "/" ? "/" : (path as NSString).lastPathComponent
            if entry.isDirectory {
                return FileItem(uri: uri, name: name, kind: .folder)
            }
            let actual = Int64(entry.data?.count ?? 0)
            let advertised = metadataSizeOverrides[Self.key(host, path)] ?? actual
            return FileItem(uri: uri, name: name, kind: .regularFile, size: advertised)
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let host = uri.host ?? ""
        let path = Self.normalize(uri.path)
        let (data, hook): (Data, (@Sendable (String, String) -> Void)?) = try lock.withLock {
            guard let entry = entries[Self.key(host, path)], !entry.isDirectory, let data = entry.data else {
                throw VFSError.notFound(uri)
            }
            return (data, readHook)
        }
        hook?(host, path)
        return MemoryFileReadStream(data: data)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        let host = uri.host ?? ""
        let path = Self.normalize(uri.path)
        return R2MockWriteStream { [weak self] data in
            self?.seedFile(host: host, path: path, data: data)
        }
    }

    func createDirectory(at uri: FileURI) async throws {
        seedDirectory(host: uri.host ?? "", path: uri.path)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        guard source.isSameRemoteConnection(as: destination) else {
            throw VFSError.unsupportedOperation("cross-connection move must go through VFSRouter")
        }
        let host = source.host ?? ""
        let srcKey = Self.key(host, source.path)
        let dstKey = Self.key(host, destination.path)
        try lock.withLock {
            guard let entry = entries[srcKey] else { throw VFSError.notFound(source) }
            guard entries[dstKey] == nil else { throw VFSError.alreadyExists(destination) }
            if entry.isDirectory {
                let srcPrefix = "\(srcKey)/"
                var moved: [(String, Entry)] = []
                for (key, value) in entries where key == srcKey || key.hasPrefix(srcPrefix) {
                    moved.append((key, value))
                }
                for (key, _) in moved { entries.removeValue(forKey: key) }
                for (key, value) in moved {
                    let suffix = String(key.dropFirst(srcKey.count))
                    entries["\(dstKey)\(suffix)"] = value
                }
            } else {
                entries.removeValue(forKey: srcKey)
                entries[dstKey] = entry
            }
        }
    }

    func trash(itemAt uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("mock no trash")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let host = uri.host ?? ""
        let key = Self.key(host, uri.path)
        let injected: VFSError? = lock.withLock { deleteErrors[key] }
        if let injected { throw injected }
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

private final class R2MockWriteStream: FileWriteStream, @unchecked Sendable {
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

private func r2TempDir(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func r2CrossVolumeDir(_ prefix: String) throws -> URL {
    // The repository lives on the external data volume in the test environment (different `st_dev`
    // from the per-user temporary directory), which lets us exercise real cross-volume moves.
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let base = repoRoot.appendingPathComponent(".build/r2-crossvol", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let url = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func r2Member(_ relativePath: String, isDirectory: Bool, root: URL) -> CopiedTreeMember {
    let url = root.appendingPathComponent(relativePath)
    return CopiedTreeMember(
        relativePath: relativePath,
        isDirectory: isDirectory,
        identity: CopiedMemberIdentity.captureLocal(url: url)
    )
}

private func r2Manifest(root: URL, members: [(String, Bool)]) -> CopiedTreeManifest {
    CopiedTreeManifest(
        rootIsDirectory: true,
        rootIdentity: CopiedMemberIdentity.captureLocal(url: root),
        members: members.map { r2Member($0.0, isDirectory: $0.1, root: root) }
    )
}

private func deviceID(_ url: URL) -> UInt64? {
    var st = stat()
    guard Darwin.lstat(url.path, &st) == 0 else { return nil }
    return UInt64(st.st_dev)
}

// MARK: - R2-01 / R2-02 / R2-13 foundation tests

@Suite("R2 Foundation — safe source cleanup, exclusive primitives & symlinks")
struct R2FoundationSafetyTests {
    @Test("SourceTreeCleaner deletes only manifest members and preserves new source content")
    func cleanerPreservesNewSourceContent() async throws {
        let root = try r2TempDir("R2CleanerNewChild")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let fm = FileManager.default
        let provider = LocalFileProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)

        let src = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try Data("A".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data("B".utf8).write(to: src.appendingPathComponent("sub/b.txt"))

        let manifest = r2Manifest(root: src, members: [
            ("a.txt", false),
            ("sub", true),
            ("sub/b.txt", false),
            ("empty", true)
        ])
        // New content appears in the source after the copy completed.
        try Data("LATE".utf8).write(to: src.appendingPathComponent("late.txt"))
        try Data("NEW".utf8).write(to: src.appendingPathComponent("sub/new.txt"))

        let report = await SourceTreeCleaner.cleanup(
            sourceRoot: FileURI.fileURL(src),
            manifest: manifest,
            router: router
        )

        // Copied members are gone, new content and its directories are preserved.
        #expect(!fm.fileExists(atPath: src.appendingPathComponent("a.txt").path))
        #expect(!fm.fileExists(atPath: src.appendingPathComponent("sub/b.txt").path))
        #expect(!fm.fileExists(atPath: src.appendingPathComponent("empty").path))
        #expect(try Data(contentsOf: src.appendingPathComponent("late.txt")) == Data("LATE".utf8))
        #expect(try Data(contentsOf: src.appendingPathComponent("sub/new.txt")) == Data("NEW".utf8))
        #expect(fm.fileExists(atPath: src.appendingPathComponent("sub").path))
        #expect(report.hasFailures == false)
        #expect(report.rootRemoved == false)
        #expect(report.onlyNewContentRemains)
        #expect(Set(report.removedFileMembers.map(\.relativePath)) == ["a.txt", "sub/b.txt"])
        #expect(report.keptNonEmptyDirectories.contains("sub"))
        #expect(report.keptNonEmptyDirectories.contains(""))
    }

    @Test("SourceTreeCleaner removes a fully copied tree and reports completion")
    func cleanerCompleteRemoval() async throws {
        let root = try r2TempDir("R2CleanerComplete")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let provider = LocalFileProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)

        let src = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("A".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data("B".utf8).write(to: src.appendingPathComponent("sub/b.txt"))
        let manifest = r2Manifest(root: src, members: [
            ("a.txt", false),
            ("sub", true),
            ("sub/b.txt", false)
        ])
        let report = await SourceTreeCleaner.cleanup(
            sourceRoot: FileURI.fileURL(src),
            manifest: manifest,
            router: router
        )
        #expect(report.isComplete)
        #expect(report.rootRemoved)
        #expect(report.hasFailures == false)
        #expect(!fm.fileExists(atPath: src.path))
        // Deleting the root must have used rmdir semantics, not recursive removal.
        let parentChildren = try fm.contentsOfDirectory(atPath: root.path)
        #expect(parentChildren.isEmpty)
    }

    @Test("SourceTreeCleaner surfaces deletion failures without deleting anything else")
    func cleanerReportsFailures() async throws {
        let root = try r2TempDir("R2CleanerFailure")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let fm = FileManager.default
        let provider = LocalFileProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)

        let src = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        try Data("A".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data("B".utf8).write(to: src.appendingPathComponent("b.txt"))
        let manifest = r2Manifest(root: src, members: [
            ("a.txt", false),
            ("b.txt", false)
        ])
        // Removing entries requires write permission on the parent directory.
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: src.path)

        let report = await SourceTreeCleaner.cleanup(
            sourceRoot: FileURI.fileURL(src),
            manifest: manifest,
            router: router
        )
        #expect(report.hasFailures)
        #expect(report.isComplete == false)
        #expect(report.rootRemoved == false)
        #expect(fm.fileExists(atPath: src.appendingPathComponent("a.txt").path))
        #expect(fm.fileExists(atPath: src.appendingPathComponent("b.txt").path))
        #expect(fm.fileExists(atPath: src.path))
        #expect(report.failures.count == 2)
    }

    @Test("Exclusive primitives never overwrite an existing target and leave it untouched")
    func exclusivePrimitivesNeverOverwrite() async throws {
        let root = try r2TempDir("R2Exclusive")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let provider = LocalFileProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)

        // ExclusiveRename
        let a = root.appendingPathComponent("a.txt")
        let b = root.appendingPathComponent("b.txt")
        try Data("A".utf8).write(to: a)
        try Data("B".utf8).write(to: b)
        let outcome = ExclusiveRename.rename(source: a, destination: b)
        if case .destinationExists = outcome {} else { Issue.record("Expected destinationExists, got \(outcome)") }
        #expect(try Data(contentsOf: b) == Data("B".utf8))
        #expect(try Data(contentsOf: a) == Data("A".utf8))

        // LocalFileProvider.copy: existing target refused, existing content untouched, no temp debris.
        let sourceDir = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try Data("SRC".utf8).write(to: sourceDir.appendingPathComponent("new.txt"))
        let existing = root.appendingPathComponent("dst", isDirectory: true)
        try fm.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("KEEP".utf8).write(to: existing.appendingPathComponent("keep.txt"))
        do {
            try await provider.copy(from: FileURI.fileURL(sourceDir), to: FileURI.fileURL(existing))
            Issue.record("Expected copy onto an existing destination to fail")
        } catch let error as VFSError {
            if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(try Data(contentsOf: existing.appendingPathComponent("keep.txt")) == Data("KEEP".utf8))
        #expect(!fm.fileExists(atPath: existing.appendingPathComponent("new.txt").path))
        let rootNames = try fm.contentsOfDirectory(atPath: root.path)
        #expect(!rootNames.contains { $0.contains(".folio-copy-tmp-") || $0.contains(".folio-transfer-tmp-") })

        // LocalFileProvider.copy to a fresh destination succeeds and preserves exec bits + symlink.
        let fresh = root.appendingPathComponent("fresh", isDirectory: true)
        try fm.createDirectory(at: sourceDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let script = sourceDir.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try fm.createSymbolicLink(atPath: sourceDir.appendingPathComponent("link").path, withDestinationPath: "run.sh")
        try await provider.copy(from: FileURI.fileURL(sourceDir), to: FileURI.fileURL(fresh))
        let copiedMode = try #require((try fm.attributesOfItem(atPath: fresh.appendingPathComponent("run.sh").path)[.posixPermissions] as? NSNumber)?.intValue)
        #expect((copiedMode & 0o777) == 0o755)
        let copiedLink = try fresh.appendingPathComponent("link").resourceValues(forKeys: [.isSymbolicLinkKey])
        #expect(copiedLink.isSymbolicLink == true)

        // moveExclusive refuses occupied destination; source remains.
        let moveSrc = root.appendingPathComponent("move-src.txt")
        try Data("MOVE-SRC".utf8).write(to: moveSrc)
        let moveDst = root.appendingPathComponent("move-dst.txt")
        try Data("MOVE-DST".utf8).write(to: moveDst)
        do {
            try await router.moveExclusive(from: FileURI.fileURL(moveSrc), to: FileURI.fileURL(moveDst))
            Issue.record("Expected moveExclusive to fail on an existing destination")
        } catch let error as VFSError {
            if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(try Data(contentsOf: moveDst) == Data("MOVE-DST".utf8))
        #expect(try Data(contentsOf: moveSrc) == Data("MOVE-SRC".utf8))

        // createDirectoryExclusive refuses an existing directory.
        let dirTarget = root.appendingPathComponent("dir-existing", isDirectory: true)
        try fm.createDirectory(at: dirTarget, withIntermediateDirectories: true)
        try Data("KEEP".utf8).write(to: dirTarget.appendingPathComponent("file.txt"))
        do {
            try await provider.createDirectoryExclusive(at: FileURI.fileURL(dirTarget))
            Issue.record("Expected createDirectoryExclusive to fail on an existing directory")
        } catch let error as VFSError {
            if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(try Data(contentsOf: dirTarget.appendingPathComponent("file.txt")) == Data("KEEP".utf8))

        // openWriteStream(exclusive: true) refuses to truncate an existing file.
        let writeTarget = root.appendingPathComponent("write-existing.txt")
        try Data("ORIGINAL".utf8).write(to: writeTarget)
        do {
            _ = try await provider.openWriteStream(at: FileURI.fileURL(writeTarget), expectedSize: nil, exclusive: true)
            Issue.record("Expected exclusive write stream to refuse an existing file")
        } catch let error as VFSError {
            if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        #expect(try Data(contentsOf: writeTarget) == Data("ORIGINAL".utf8))
        // Non-exclusive path still works for an existing target (replace staging path).
        let overwrite = try await provider.openWriteStream(at: FileURI.fileURL(writeTarget), expectedSize: 3, exclusive: false)
        try await overwrite.write(Data("NEW".utf8))
        try await overwrite.close()
        #expect(try Data(contentsOf: writeTarget) == Data("NEW".utf8))
    }

    @Test("Local metadata/probe maps lstat errno precisely (notFound vs permissionDenied)")
    func localMetadataErrnoMapping() async throws {
        let root = try r2TempDir("R2MetadataErrno")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("locked").path)
            try? FileManager.default.removeItem(at: root)
        }
        let fm = FileManager.default
        let provider = LocalFileProvider()

        let missingURI = FileURI.fileURL(root.appendingPathComponent("missing.txt"))
        #expect(try await provider.probeItem(at: missingURI) == nil)
        do {
            _ = try await provider.metadata(for: missingURI)
            Issue.record("Expected notFound")
        } catch let error as VFSError {
            if case .notFound = error {} else { Issue.record("Unexpected error: \(error)") }
        }

        let normal = root.appendingPathComponent("normal.txt")
        try Data("ok".utf8).write(to: normal)
        let item = try await provider.metadata(for: FileURI.fileURL(normal))
        #expect(item.name == "normal.txt")
        #expect(item.fileIdentity?.hasPrefix("local:") == true)

        // A permission error on lstat must NOT be reported as notFound.
        let lockedDir = root.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let hidden = lockedDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: hidden)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        let hiddenURI = FileURI.fileURL(hidden)
        if geteuid() != 0 {
            do {
                let probed = try await provider.probeItem(at: hiddenURI)
                Issue.record("Expected permissionDenied for child of unreadable directory, got \(String(describing: probed))")
            } catch let error as VFSError {
                if case .permissionDenied = error {
                    // expected
                } else {
                    Issue.record("Expected permissionDenied, got \(error)")
                }
            }
        }
    }

    @Test("Cross-volume local move preserves tree/attributes and leaves no staging debris")
    func crossVolumeLocalMovePreservesTree() async throws {
        let tempRoot = try r2TempDir("R2CrossVolSrc")
        let crossRoot = try r2CrossVolumeDir("R2CrossVolDst")
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            try? FileManager.default.removeItem(at: crossRoot)
        }
        guard let a = deviceID(tempRoot), let b = deviceID(crossRoot), a != b else {
            // Environment does not expose two volumes; the staged cross-volume path is covered by
            // the engine tests using injected providers/cancellation.
            return
        }
        let fm = FileManager.default
        let src = tempRoot.appendingPathComponent("pkg", isDirectory: true)
        try fm.createDirectory(at: src.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
        let exe = src.appendingPathComponent("Contents/MacOS/Demo")
        try Data("binary".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try fm.createSymbolicLink(
            atPath: src.appendingPathComponent("Contents/link").path,
            withDestinationPath: "MacOS/Demo"
        )
        let dst = crossRoot.appendingPathComponent("pkg", isDirectory: true)
        let provider = LocalFileProvider()
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)

        try await router.move(from: FileURI.fileURL(src), to: FileURI.fileURL(dst))

        #expect(!fm.fileExists(atPath: src.path))
        #expect(try Data(contentsOf: dst.appendingPathComponent("Contents/MacOS/Demo")) == Data("binary".utf8))
        let mode = try #require((try fm.attributesOfItem(atPath: dst.appendingPathComponent("Contents/MacOS/Demo").path)[.posixPermissions] as? NSNumber)?.intValue)
        #expect((mode & 0o777) == 0o755)
        let linkValues = try dst.appendingPathComponent("Contents/link").resourceValues(forKeys: [.isSymbolicLinkKey])
        #expect(linkValues.isSymbolicLink == true)
        #expect(try fm.destinationOfSymbolicLink(atPath: dst.appendingPathComponent("Contents/link").path) == "MacOS/Demo")
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: dst.appendingPathComponent("empty").path, isDirectory: &isDir) && isDir.boolValue)
        let leftovers = try fm.contentsOfDirectory(atPath: crossRoot.path).filter { $0.contains(".folio-transfer-tmp-") }
        #expect(leftovers.isEmpty)
    }
}

// MARK: - VFSRouter cross-connection move with source mutations/failures (R2-01)

@Suite("R2 Foundation — cross-connection move source cleanup")
struct R2CrossConnectionCleanupTests {
    private func makeRouter() -> (VFSRouter, R2MockProvider) {
        let router = VFSRouter(registerDefaults: false)
        let provider = R2MockProvider()
        router.register(provider)
        return (router, provider)
    }

    @Test("A new source child appearing during cross-connection copy is preserved; committed target stays intact")
    func crossConnectionMoveNewSourceChild() async throws {
        let (router, provider) = makeRouter()
        provider.seedDirectory(host: "A", path: "/src")
        provider.seedFile(host: "A", path: "/src/a.txt", data: Data("A".utf8))
        provider.seedFile(host: "A", path: "/src/b.txt", data: Data("B".utf8))
        provider.seedDirectory(host: "B", path: "/")
        // A new source child appears after the first file has been read for the copy.
        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func fire() -> Bool {
                lock.withLock {
                    if fired { return false }
                    fired = true
                    return true
                }
            }
        }
        let once = OnceFlag()
        provider.setReadHook { host, path in
            guard host == "A", path == "/src/a.txt" else { return }
            if once.fire() { provider.seedFile(host: "A", path: "/src/late.txt", data: Data("LATE".utf8)) }
        }

        let source = FileURI.remote(scheme: .webdav, host: "A", path: "/src")
        let destination = FileURI.remote(scheme: .webdav, host: "B", path: "/src")
        do {
            try await router.move(from: source, to: destination)
            Issue.record("Expected move to report incomplete source cleanup when a new child appeared")
        } catch {
            // Expected: target committed, source root kept with new child.
        }

        // Committed destination is complete and preserved.
        #expect(provider.fileData(host: "B", path: "/src/a.txt") == Data("A".utf8))
        #expect(provider.fileData(host: "B", path: "/src/b.txt") == Data("B".utf8))
        // New source child is preserved; copied members were cleaned up.
        #expect(provider.fileData(host: "A", path: "/src/late.txt") == Data("LATE".utf8))
        #expect(provider.hasDirectory(host: "A", path: "/src"))
        #expect(provider.fileData(host: "A", path: "/src/a.txt") == nil)
        #expect(provider.fileData(host: "A", path: "/src/b.txt") == nil)
        // No staging leftovers.
        #expect(provider.allLabels().filter { $0.contains(".folio-transfer-") }.isEmpty)
    }

    @Test("A source-cleanup failure keeps the committed target and the remaining source member")
    func crossConnectionMoveCleanupFailure() async throws {
        let (router, provider) = makeRouter()
        provider.seedDirectory(host: "A", path: "/src")
        provider.seedFile(host: "A", path: "/src/a.txt", data: Data("A".utf8))
        provider.seedFile(host: "A", path: "/src/b.txt", data: Data("B".utf8))
        provider.seedDirectory(host: "B", path: "/")
        provider.setDeleteError(host: "A", path: "/src/b.txt", error: .remoteError("injected source delete failure"))

        let source = FileURI.remote(scheme: .webdav, host: "A", path: "/src")
        let destination = FileURI.remote(scheme: .webdav, host: "B", path: "/src")
        do {
            try await router.move(from: source, to: destination)
            Issue.record("Expected move to report source cleanup failure")
        } catch {
            // Expected.
        }

        // Target is complete and must NEVER be removed because source cleanup failed.
        #expect(provider.fileData(host: "B", path: "/src/a.txt") == Data("A".utf8))
        #expect(provider.fileData(host: "B", path: "/src/b.txt") == Data("B".utf8))
        // a.txt was cleaned up; b.txt remains in the source (each file has at least one full copy).
        #expect(provider.fileData(host: "A", path: "/src/a.txt") == nil)
        #expect(provider.fileData(host: "A", path: "/src/b.txt") == Data("B".utf8))
        #expect(provider.hasDirectory(host: "A", path: "/src"))
        #expect(provider.allLabels().filter { $0.contains(".folio-transfer-") }.isEmpty)
    }

    @Test("A competing destination that appears before commit is never overwritten")
    func crossConnectionMoveCompetingDestination() async throws {
        let (router, provider) = makeRouter()
        provider.seedDirectory(host: "A", path: "/docs")
        provider.seedFile(host: "A", path: "/docs/report.txt", data: Data("NEW".utf8))
        provider.seedDirectory(host: "B", path: "/docs")
        // A competing file appears at the destination while the source is being read for staging.
        final class OnceFlag2: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func fire() -> Bool {
                lock.withLock {
                    if fired { return false }
                    fired = true
                    return true
                }
            }
        }
        let once = OnceFlag2()
        provider.setReadHook { host, path in
            guard host == "A", path == "/docs/report.txt" else { return }
            if once.fire() { provider.seedFile(host: "B", path: "/docs/report.txt", data: Data("COMPETING".utf8)) }
        }

        let source = FileURI.remote(scheme: .webdav, host: "A", path: "/docs/report.txt")
        let destination = FileURI.remote(scheme: .webdav, host: "B", path: "/docs/report.txt")
        do {
            try await router.move(from: source, to: destination)
            Issue.record("Expected the exclusive commit to fail on the competing destination")
        } catch {
            // Expected.
        }
        // Competing target untouched; source intact; no staging leftovers.
        #expect(provider.fileData(host: "B", path: "/docs/report.txt") == Data("COMPETING".utf8))
        #expect(provider.fileData(host: "A", path: "/docs/report.txt") == Data("NEW".utf8))
        #expect(provider.allLabels().filter { $0.contains(".folio-transfer-") }.isEmpty)
    }

    @Test("VFSRouter rejects a metadata-vs-reader length conflict before commit and keeps the source")
    func vfsRouterLengthConflictRejectsCopyAndMove() async throws {
        let (router, provider) = makeRouter()
        provider.seedDirectory(host: "A", path: "/docs")
        provider.seedFile(host: "A", path: "/docs/truncated.bin", data: Data(repeating: 0x41, count: 80))
        // Metadata advertises 100 bytes while the reader declares/yields 80.
        provider.setMetadataSizeOverride(host: "A", path: "/docs/truncated.bin", size: 100)
        provider.seedDirectory(host: "B", path: "/docs")

        let source = FileURI.remote(scheme: .webdav, host: "A", path: "/docs/truncated.bin")
        let copyDestination = FileURI.remote(scheme: .webdav, host: "B", path: "/docs/copied.bin")
        do {
            try await router.copy(from: source, to: copyDestination)
            Issue.record("Expected copy to reject the declared-length conflict")
        } catch {
            // expected
        }
        #expect(provider.fileData(host: "B", path: "/docs/copied.bin") == nil)
        #expect(provider.fileData(host: "A", path: "/docs/truncated.bin")?.count == 80)
        #expect(provider.allLabels().filter { $0.contains(".folio-transfer-") }.isEmpty)

        let moveDestination = FileURI.remote(scheme: .webdav, host: "B", path: "/docs/moved.bin")
        do {
            try await router.move(from: source, to: moveDestination)
            Issue.record("Expected move to reject the declared-length conflict")
        } catch {
            // expected
        }
        // Source must never be deleted when the copied length cannot be verified.
        #expect(provider.fileData(host: "A", path: "/docs/truncated.bin")?.count == 80)
        #expect(provider.fileData(host: "B", path: "/docs/moved.bin") == nil)
        #expect(provider.allLabels().filter { $0.contains(".folio-transfer-") }.isEmpty)
    }

    @Test("VFSRouter copy never overwrites a competing destination that appears during staging")
    func vfsRouterCopyCompetingDestination() async throws {
        let (router, provider) = makeRouter()
        provider.seedDirectory(host: "A", path: "/docs")
        provider.seedFile(host: "A", path: "/docs/report.txt", data: Data("NEW".utf8))
        provider.seedDirectory(host: "B", path: "/docs")

        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func fire() -> Bool {
                lock.withLock {
                    if fired { return false }
                    fired = true
                    return true
                }
            }
        }
        let once = OnceFlag()
        provider.setReadHook { host, path in
            guard host == "A", path == "/docs/report.txt" else { return }
            if once.fire() { provider.seedFile(host: "B", path: "/docs/report.txt", data: Data("COMPETING".utf8)) }
        }

        let source = FileURI.remote(scheme: .webdav, host: "A", path: "/docs/report.txt")
        let destination = FileURI.remote(scheme: .webdav, host: "B", path: "/docs/report.txt")
        do {
            try await router.copy(from: source, to: destination)
            Issue.record("Expected copy commit to fail on the competing destination")
        } catch {
            // expected
        }
        #expect(provider.fileData(host: "B", path: "/docs/report.txt") == Data("COMPETING".utf8))
        #expect(provider.fileData(host: "A", path: "/docs/report.txt") == Data("NEW".utf8))
        #expect(provider.allLabels().filter { $0.contains(".folio-transfer-") }.isEmpty)
    }
}

// MARK: - SMB store migration (R2-05) & ZIP pausable helper (R2-12)

@Suite("R2 Foundation — SMB store migration & ZIP pausable helper")
struct R2FoundationMigrationTests {
    @Test("RemoteBookmarkStore migrates legacy SMB bookmarks on load and normalizes on upsert")
    func smbStoreMigration() throws {
        let root = try r2TempDir("R2SMBStore")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("remote-bookmarks.json")
        let legacy = """
        [
          {
            "id": "11111111-1111-1111-1111-111111111111",
            "name": "Legacy NAS",
            "protocolType": "smb",
            "host": "nas.local",
            "username": "alice",
            "basePath": "/Public/media",
            "useTLS": true
          }
        ]
        """
        try Data(legacy.utf8).write(to: storage)
        let store = RemoteBookmarkStore(
            storageURL: storage,
            keychain: KeychainCredentialStore(service: "com.folio.r2.tests.\(UUID().uuidString)")
        )
        let bookmarks = store.allBookmarks()
        #expect(bookmarks.count == 1)
        let migrated = try #require(bookmarks.first)
        #expect(migrated.shareName == "Public")
        #expect(migrated.basePath == "/media")
        #expect(migrated.smbShareName == "Public")
        #expect(migrated.smbRelativeBasePath == "/media")
        // The migration is persisted back to disk.
        let onDisk = try JSONDecoder().decode([RemoteBookmark].self, from: Data(contentsOf: storage))
        #expect(onDisk.first?.shareName == "Public")
        #expect(onDisk.first?.basePath == "/media")

        // Upsert normalizes a legacy-shaped bookmark before storing.
        let raw = RemoteBookmark(
            name: "Raw",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/"
        )
        var legacyUpsert = raw
        legacyUpsert.basePath = "/Public"
        legacyUpsert.shareName = nil
        try store.upsert(legacyUpsert)
        let stored = try #require(store.bookmark(id: raw.id))
        #expect(stored.shareName == "Public")
        #expect(stored.basePath == "/")
        // Runtime mapping must not strip a legitimate share-named subfolder.
        let volumes = URL(fileURLWithPath: "/Volumes")
        let mounted = try #require(stored.smbMountedURL(remotePath: "/Public/report.txt", volumesDirectory: volumes))
        #expect(mounted.path == "/Volumes/Public/Public/report.txt")
        let rootMounted = try #require(stored.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(rootMounted.path == "/Volumes/Public")
    }

    @Test("ZIP extraction pausability reflects native vs external-tool backends")
    func zipPausableHelper() throws {
        let root = try r2TempDir("R2ZIPPausable")
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appendingPathComponent("hello.txt")
        try Data("hello-zip".utf8).write(to: payload)
        let zipURL = root.appendingPathComponent("normal.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", zipURL.path, payload.lastPathComponent]
        process.currentDirectoryURL = root
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "zip fixture failed")
        #expect(ArchiveUtility.isZIPExtractionPausable(atPath: zipURL.path) == true)
        #expect(ArchiveUtility.isZIPExtractionPausable(atPath: payload.path) == false)

        // A ZIP entry using an exotic compression method (12 = bzip2) requires external tools and
        // therefore is not pausable. Minimal single-entry ZIP (store-equivalent structure).
        let exotic = root.appendingPathComponent("exotic.zip")
        try makeExoticMethodZIP(name: "b.txt", payload: Data("bzip2-payload".utf8), method: 12).write(to: exotic)
        #expect(ArchiveUtility.isZIPExtractionPausable(atPath: exotic.path) == false)
    }
}

/// Builds a minimal single-entry non-ZIP64 archive with an arbitrary compression method. Used only
/// to verify pausability classification (the reader only parses the central directory).
private func makeExoticMethodZIP(name: String, payload: Data, method: UInt16) throws -> Data {
    func le16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]) }
    func le32(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)
        ])
    }
    let nameData = Data(name.utf8)
    let compressed = payload // content bytes are irrelevant for central-directory parsing
    let crc = crc32(payload)
    var local = Data()
    local.append(le32(0x0403_4B50))
    local.append(le16(20))
    local.append(le16(0x0800))
    local.append(le16(method))
    local.append(le16(0x6000))
    local.append(le16(0x5822))
    local.append(le32(crc))
    local.append(le32(UInt32(compressed.count)))
    local.append(le32(UInt32(payload.count)))
    local.append(le16(UInt16(nameData.count)))
    local.append(le16(0))
    local.append(nameData)
    local.append(compressed)
    let centralOffset = UInt32(local.count)
    var central = Data()
    central.append(le32(0x0201_4B50))
    central.append(le16(0x031E))
    central.append(le16(20))
    central.append(le16(0x0800))
    central.append(le16(method))
    central.append(le16(0x6000))
    central.append(le16(0x5822))
    central.append(le32(crc))
    central.append(le32(UInt32(compressed.count)))
    central.append(le32(UInt32(payload.count)))
    central.append(le16(UInt16(nameData.count)))
    central.append(le16(0))
    central.append(le16(0))
    central.append(le16(0))
    central.append(le16(0))
    central.append(le32(0))
    central.append(le32(0))
    central.append(nameData)
    var archive = local
    archive.append(central)
    archive.append(le32(0x0605_4B50))
    archive.append(le16(0))
    archive.append(le16(0))
    archive.append(le16(1))
    archive.append(le16(1))
    archive.append(le32(UInt32(central.count)))
    archive.append(le32(centralOffset))
    archive.append(le16(0))
    return archive
}

private func crc32(_ data: Data) -> UInt32 {
    var table = [UInt32](repeating: 0, count: 256)
    for i in 0..<256 {
        var crc = UInt32(i)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        table[i] = crc
    }
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFF_FFFF
}

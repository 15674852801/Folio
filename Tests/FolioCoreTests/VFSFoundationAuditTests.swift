import CryptoKit
@testable import FolioCore
import Foundation
import Testing

// MARK: - Foundation Mock Provider (multi-host, failure injection)

private final class FoundationMockProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme
    let capabilities: ProviderCapabilities

    private struct Entry {
        var data: Data?
        var isDirectory: Bool
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var metadataErrors: [String: VFSError] = [:]
    private var failingReadPaths: Set<String> = []
    private var truncatingReadPaths: Set<String> = []
    private var failingOpenWritePaths: Set<String> = []
    private(set) var moveCalls: [String] = []
    private(set) var deleteCalls: [String] = []

    init(scheme: FileScheme = .sftp, capabilities: ProviderCapabilities = .remoteFull) {
        self.scheme = scheme
        self.capabilities = capabilities
    }

    private static func key(_ host: String, _ path: String) -> String {
        let normalized = path == "/" ? "/" : (path.hasSuffix("/") ? String(path.dropLast()) : path)
        return "\(host)|\(normalized)"
    }

    func seedDirectory(host: String, path: String) {
        lock.withLock {
            entries[Self.key(host, "/")] = Entry(data: nil, isDirectory: true)
            var current = path == "/" ? "/" : (path.hasPrefix("/") ? path : "/\(path)")
            while current != "/" {
                entries[Self.key(host, current)] = Entry(data: nil, isDirectory: true)
                let parent = (current as NSString).deletingLastPathComponent
                current = parent.isEmpty ? "/" : parent
            }
        }
    }

    func seedFile(host: String, path: String, data: Data) {
        seedDirectory(host: host, path: (path as NSString).deletingLastPathComponent)
        lock.withLock {
            entries[Self.key(host, path)] = Entry(data: data, isDirectory: false)
        }
    }

    func setMetadataError(host: String, path: String, error: VFSError) {
        lock.withLock {
            metadataErrors[Self.key(host, path)] = error
        }
    }

    func failReads(host: String, path: String) {
        _ = lock.withLock { failingReadPaths.insert(Self.key(host, path)) }
    }

    func truncateReads(host: String, path: String) {
        _ = lock.withLock { truncatingReadPaths.insert(Self.key(host, path)) }
    }

    func failOpenWrites(host: String, path: String) {
        _ = lock.withLock { failingOpenWritePaths.insert(Self.key(host, path)) }
    }

    func fileData(host: String, path: String) -> Data? {
        lock.withLock { entries[Self.key(host, path)]?.data }
    }

    func existsEntry(host: String, path: String) -> Bool {
        lock.withLock { entries[Self.key(host, path)] != nil }
    }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let host = uri.host ?? ""
        let dir = Self.normalize(uri.path)
        let result: Result<[FileItem], Error> = lock.withLock {
            if let error = metadataErrors[Self.key(host, dir)] {
                return .failure(error)
            }
            guard let dirEntry = entries[Self.key(host, dir)], dirEntry.isDirectory else {
                return .failure(VFSError.notFound(uri))
            }
            var items: [FileItem] = []
            for (key, entry) in entries where key.hasPrefix("\(host)|") {
                let path = String(key.dropFirst(host.count + 1))
                guard path != "/" else { continue }
                let parent = (path as NSString).deletingLastPathComponent
                guard parent == dir else { continue }
                let name = (path as NSString).lastPathComponent
                let childURI = FileURI.remote(scheme: scheme, host: host, path: path)
                if entry.isDirectory {
                    items.append(FileItem(uri: childURI, name: name, kind: .folder))
                } else {
                    items.append(FileItem(
                        uri: childURI,
                        name: name,
                        kind: .regularFile,
                        size: Int64(entry.data?.count ?? 0)
                    ))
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
            if let error = metadataErrors[Self.key(host, path)] {
                throw error
            }
            guard let entry = entries[Self.key(host, path)] else {
                throw VFSError.notFound(uri)
            }
            let name = path == "/" ? "/" : (path as NSString).lastPathComponent
            if entry.isDirectory {
                return FileItem(uri: uri, name: name, kind: .folder)
            }
            return FileItem(
                uri: uri,
                name: name,
                kind: .regularFile,
                size: Int64(entry.data?.count ?? 0)
            )
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let host = uri.host ?? ""
        let path = Self.normalize(uri.path)
        let data: Data = try lock.withLock {
            if failingReadPaths.contains(Self.key(host, path)) {
                throw VFSError.remoteError("mock read failure")
            }
            guard let entry = entries[Self.key(host, path)], !entry.isDirectory, let data = entry.data else {
                throw VFSError.notFound(uri)
            }
            return data
        }
        if lock.withLock({ truncatingReadPaths.contains(Self.key(host, path)) }) {
            return FoundationTruncatingReadStream(data: data)
        }
        return MemoryFileReadStream(data: data)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        let host = uri.host ?? ""
        let path = Self.normalize(uri.path)
        if lock.withLock({ failingOpenWritePaths.contains(Self.key(host, path)) }) {
            throw VFSError.remoteError("mock write failure")
        }
        return FoundationMockWriteStream { [weak self] data in
            guard let self else { return }
            self.seedFile(host: host, path: path, data: data)
        }
    }

    func createDirectory(at uri: FileURI) async throws {
        seedDirectory(host: uri.host ?? "", path: uri.path)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        let recorded = "\(source.displayPath)->\(destination.displayPath)"
        lock.withLock { moveCalls.append(recorded) }
        guard source.isSameRemoteConnection(as: destination) else {
            throw VFSError.unsupportedOperation("mock cross-connection move is not allowed")
        }
        let host = source.host ?? ""
        let srcKey = Self.key(host, source.path)
        let dstKey = Self.key(host, destination.path)
        try lock.withLock {
            guard let entry = entries[srcKey] else { throw VFSError.notFound(source) }
            if entry.isDirectory {
                guard entries[dstKey] == nil else { throw VFSError.alreadyExists(destination) }
                let prefix = "\(host)|\(Self.normalize(source.path))/"
                var moved: [(String, Entry)] = []
                for (key, value) in entries where key == srcKey || key.hasPrefix(prefix) {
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
        throw VFSError.unsupportedOperation("mock does not support trash")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let host = uri.host ?? ""
        let key = Self.key(host, uri.path)
        lock.withLock {
            deleteCalls.append("\(host)|\(Self.normalize(uri.path))")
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

    private static func normalize(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path.hasPrefix("/") ? path : "/\(path)"
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

private final class FoundationTruncatingReadStream: FileReadStream, @unchecked Sendable {
    private let data: Data
    private var offset = 0
    /// Declares a larger size than the bytes actually returned, simulating a dropped connection.
    var totalBytes: Int64? { Int64(data.count + 64) }

    init(data: Data) {
        self.data = data
    }

    func read(maxLength: Int) async throws -> Data {
        guard offset < data.count else { return Data() }
        let end = min(offset + maxLength, data.count)
        let chunk = data.subdata(in: offset..<end)
        offset = end
        return chunk
    }

    func close() async throws {}
}

private final class FoundationMockWriteStream: FileWriteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var state = 0 // 0 open, 1 committed, 2 aborted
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
            guard state == 0 else { return nil }
            state = 1
            return buffer
        }
        if let data { onCommit(data) }
    }

    func abort() async {
        lock.withLock {
            if state == 0 { state = 2 }
        }
    }
}

private func makeTempDir(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - S3 URI identity (item 6)

@Suite("VFS Foundation — S3 object/prefix identity")
struct S3URIIdentityTests {
    @Test("S3 object foo and folder prefix foo/ have distinct identities")
    func s3ObjectAndPrefixAreDistinct() {
        let root = FileURI.remote(scheme: .s3, host: "bucket", path: "/")
        let object = root.appendingPathComponent("foo", isDirectory: false)
        let folder = root.appendingPathComponent("foo", isDirectory: true)

        #expect(object.rawValue == "s3://bucket/foo")
        #expect(folder.rawValue == "s3://bucket/foo/")
        #expect(object != folder)
        #expect(object.path == "/foo")
        #expect(folder.path == "/foo/")
        #expect(object.lastPathComponent == "foo")
        #expect(folder.lastPathComponent == "foo")

        // Both have the bucket root as parent, never each other.
        #expect(object.deletingLastPathComponent == root)
        #expect(folder.deletingLastPathComponent == root)

        // A child under the prefix is parented by the prefix URI, not the same-name object.
        let child = folder.appendingPathComponent("bar.txt", isDirectory: false)
        #expect(child.rawValue == "s3://bucket/foo/bar.txt")
        #expect(child.deletingLastPathComponent == folder)
        #expect(child.deletingLastPathComponent != object)

        // Nested folder prefixes round-trip with trailing slash.
        let nested = folder.appendingPathComponent("sub", isDirectory: true)
        #expect(nested.rawValue == "s3://bucket/foo/sub/")
        #expect(nested.deletingLastPathComponent == folder)

        // Breadcrumbs: intermediate components are prefixes, final keeps type.
        #expect(folder.breadcrumbs.map(\.title) == ["bucket", "foo"])
        #expect(folder.breadcrumbs.last?.uri == folder)
        #expect(object.breadcrumbs.last?.uri == object)
        let deep = FileURI.remote(scheme: .s3, host: "bucket", path: "/foo/sub/file.txt")
        #expect(deep.breadcrumbs.map(\.title) == ["bucket", "foo", "sub", "file.txt"])
        #expect(deep.breadcrumbs[1].uri == folder)
        #expect(deep.breadcrumbs[2].uri == nested)
        #expect(deep.breadcrumbs.last?.uri == deep)

        // Parsing from raw string preserves trailing slash too.
        #expect(FileURI("s3://bucket/foo/")?.path == "/foo/")
        #expect(FileURI("s3://bucket/foo")?.path == "/foo")
        #expect(FileURI("s3://bucket/foo/") != FileURI("s3://bucket/foo"))
    }

    @Test("Non-S3 remote URIs keep POSIX normalization (no trailing slash)")
    func nonS3RemoteKeepsNormalization() {
        let uri = FileURI.remote(scheme: .sftp, host: "srv", path: "/var/log/")
        #expect(uri.path == "/var/log")
        #expect(uri.rawValue == "sftp://srv/var/log")
        let child = uri.appendingPathComponent("app.log", isDirectory: true)
        #expect(child.path == "/var/log/app.log")
    }
}

// MARK: - VFSRouter connection identity, probe, move, cut/trash policy (items 1, 5, 7, 14)

@Suite("VFS Foundation — router connection identity & three-state probe")
struct VFSRouterFoundationTests {
    @Test("isSameVolume distinguishes remote bookmarks on the same protocol")
    func isSameVolumeRemoteConnections() {
        let router = VFSRouter(registerDefaults: false)
        let a1 = FileURI.remote(scheme: .sftp, host: "bookmark-A", path: "/docs/a.txt")
        let a2 = FileURI.remote(scheme: .sftp, host: "bookmark-A", path: "/other/b.txt")
        let b1 = FileURI.remote(scheme: .sftp, host: "bookmark-B", path: "/docs/a.txt")
        let webdav = FileURI.remote(scheme: .webdav, host: "bookmark-A", path: "/docs/a.txt")
        let local = FileURI.file("/tmp/a.txt")

        #expect(router.isSameVolume(source: a1, destination: a2))
        #expect(!router.isSameVolume(source: a1, destination: b1))
        #expect(!router.isSameVolume(source: a1, destination: webdav))
        #expect(!router.isSameVolume(source: local, destination: a1))
        #expect(!router.isSameVolume(source: a1, destination: local))
        // Host comparison is case-insensitive for non-UUID transient hosts.
        let upper = FileURI.remote(scheme: .sftp, host: "BOOKMARK-A", path: "/x")
        #expect(router.isSameVolume(source: a1, destination: upper))
    }

    @Test("probeItem returns nil only for notFound and rethrows query errors")
    func probeItemThreeState() async throws {
        let router = VFSRouter(registerDefaults: false)
        let provider = FoundationMockProvider(scheme: .sftp)
        provider.seedFile(host: "A", path: "/exists.txt", data: Data("hi".utf8))
        provider.setMetadataError(host: "A", path: "/flaky.txt", error: .remoteError("timed out"))
        provider.setMetadataError(host: "A", path: "/denied.txt", error: .permissionDenied(FileURI.remote(scheme: .sftp, host: "A", path: "/denied.txt")))
        router.register(provider)

        let exists = try await router.probeItem(at: FileURI.remote(scheme: .sftp, host: "A", path: "/exists.txt"))
        #expect(exists?.name == "exists.txt")
        #expect(exists?.size == 2)

        let missing = try await router.probeItem(at: FileURI.remote(scheme: .sftp, host: "A", path: "/missing.txt"))
        #expect(missing == nil)

        await #expect(throws: VFSError.remoteError("timed out")) {
            _ = try await router.probeItem(at: FileURI.remote(scheme: .sftp, host: "A", path: "/flaky.txt"))
        }
        do {
            _ = try await router.probeItem(at: FileURI.remote(scheme: .sftp, host: "A", path: "/denied.txt"))
            Issue.record("probeItem must rethrow permission errors")
        } catch let error as VFSError {
            if case .permissionDenied = error {
                // expected
            } else {
                Issue.record("unexpected error: \(error)")
            }
        }
    }

    @Test("supportsTrash and canCut reflect provider capabilities and local volume Trash")
    func supportsTrashAndCanCut() throws {
        let router = VFSRouter(registerDefaults: true)
        let tempDir = try makeTempDir("VFSFoundationTrash")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let localFile = FileURI.fileURL(tempDir.appendingPathComponent("a.txt"))
        try Data("x".utf8).write(to: try #require(localFile.localFileURL))

        // Local trash support mirrors the actual volume capability.
        #expect(router.supportsTrash(for: localFile) == VolumeManager.supportsTrash(for: localFile))
        // Archives and remote VFS never support Trash.
        let archiveURI = FileURI.archive(filePath: tempDir.appendingPathComponent("a.zip").path, innerPath: "a.txt")
        #expect(!router.supportsTrash(for: archiveURI))
        #expect(!router.supportsTrash(for: FileURI.remote(scheme: .s3, host: "bucket", path: "/foo")))

        // Cut eligibility: local movable; archive/read-only not movable; mixed rejected.
        #expect(router.canCut(uris: [localFile]))
        #expect(!router.canCut(uris: [archiveURI]))
        #expect(!router.canCut(uris: [localFile, archiveURI]))
        #expect(!router.canCut(uris: []))
        // R4-06: real SFTP destructive moves cannot be committed/undone safely, so SFTP is not
        // cuttable; another remote protocol with the same capability remains cuttable.
        #expect(!router.canCut(uris: [FileURI.remote(scheme: .sftp, host: "A", path: "/x")]))
        #expect(router.canCut(uris: [FileURI.remote(scheme: .webdav, host: "A", path: "/x")]))
    }

    @Test("Cross-connection move streams to the other server, verifies, then deletes source")
    func crossConnectionMoveFileAndDirectory() async throws {
        let router = VFSRouter(registerDefaults: false)
        let provider = FoundationMockProvider(scheme: .webdav)
        let payload = Data((0..<4096).map { UInt8($0 % 251) })
        provider.seedFile(host: "A", path: "/docs/report.bin", data: payload)
        provider.seedFile(host: "A", path: "/tree/one.txt", data: Data("one".utf8))
        provider.seedFile(host: "A", path: "/tree/sub/two.txt", data: Data("two".utf8))
        provider.seedDirectory(host: "B", path: "/")
        router.register(provider)

        let aFile = FileURI.remote(scheme: .webdav, host: "A", path: "/docs/report.bin")
        let bFile = FileURI.remote(scheme: .webdav, host: "B", path: "/docs/report.bin")
        try await router.move(from: aFile, to: bFile)

        #expect(provider.fileData(host: "B", path: "/docs/report.bin") == payload)
        #expect(provider.fileData(host: "A", path: "/docs/report.bin") == nil)
        // Only the same-connection staging → final commit may call provider.move on host B; no
        // move may ever cross from host A to host B.
        #expect(!provider.moveCalls.isEmpty)
        #expect(provider.moveCalls.allSatisfy { $0.hasPrefix("webdav://B/") }, "no cross-connection provider.move")

        // Undo-style reverse move back to A.
        try await router.move(from: bFile, to: aFile)
        #expect(provider.fileData(host: "A", path: "/docs/report.bin") == payload)
        #expect(provider.fileData(host: "B", path: "/docs/report.bin") == nil)

        // Directory move across connections copies the full tree before deleting source.
        let aDir = FileURI.remote(scheme: .webdav, host: "A", path: "/tree")
        let bDir = FileURI.remote(scheme: .webdav, host: "B", path: "/tree")
        try await router.move(from: aDir, to: bDir)
        #expect(provider.fileData(host: "B", path: "/tree/one.txt") == Data("one".utf8))
        #expect(provider.fileData(host: "B", path: "/tree/sub/two.txt") == Data("two".utf8))
        #expect(!provider.existsEntry(host: "A", path: "/tree"))
        #expect(!provider.existsEntry(host: "A", path: "/tree/one.txt"))
    }

    @Test("Cross-connection copy failure leaves source intact and cleans partial destination")
    func crossConnectionCopyFailureIsSafe() async throws {
        let router = VFSRouter(registerDefaults: false)
        let provider = FoundationMockProvider(scheme: .webdav)
        provider.seedFile(host: "A", path: "/docs/big.bin", data: Data(repeating: 0x7A, count: 8192))
        provider.truncateReads(host: "A", path: "/docs/big.bin")
        provider.seedDirectory(host: "B", path: "/")
        router.register(provider)

        let source = FileURI.remote(scheme: .webdav, host: "A", path: "/docs/big.bin")
        let destination = FileURI.remote(scheme: .webdav, host: "B", path: "/docs/big.bin")
        do {
            try await router.move(from: source, to: destination)
            Issue.record("Expected incomplete stream to fail the cross-connection move")
        } catch {
            // expected
        }

        // Source must still exist with all bytes; destination must not contain a partial file.
        #expect(provider.fileData(host: "A", path: "/docs/big.bin")?.count == 8192)
        #expect(provider.fileData(host: "B", path: "/docs/big.bin") == nil)
    }

    @Test("Cross-connection move propagates read errors and keeps source")
    func crossConnectionMoveReadError() async throws {
        let router = VFSRouter(registerDefaults: false)
        let provider = FoundationMockProvider(scheme: .webdav)
        provider.seedFile(host: "A", path: "/docs/data.bin", data: Data("abc".utf8))
        provider.failReads(host: "A", path: "/docs/data.bin")
        provider.seedDirectory(host: "B", path: "/")
        router.register(provider)

        let source = FileURI.remote(scheme: .webdav, host: "A", path: "/docs/data.bin")
        let destination = FileURI.remote(scheme: .webdav, host: "B", path: "/docs/data.bin")
        await #expect(throws: VFSError.remoteError("mock read failure")) {
            try await router.move(from: source, to: destination)
        }
        #expect(provider.fileData(host: "A", path: "/docs/data.bin") == Data("abc".utf8))
        #expect(provider.fileData(host: "B", path: "/docs/data.bin") == nil)
    }
}

// MARK: - Stream abort semantics & auto-deleting temp streams (items 8, 19, 20)

@Suite("VFS Foundation — stream abort & temp lifecycle")
struct VFSStreamLifecycleTests {
    @Test("LocalFileWriteStream.abort removes the partial file without committing")
    func localWriteAbortRemovesFile() async throws {
        let dir = try makeTempDir("VFSFoundationLocalAbort")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("partial.bin")

        let stream = try LocalFileWriteStream(url: url)
        try await stream.write(Data("partial".utf8))
        #expect(FileManager.default.fileExists(atPath: url.path))
        await stream.abort()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // A second abort is harmless.
        await stream.abort()
    }

    @Test("TempFileWriteStream.abort never invokes onCommit; close commits exactly once")
    func tempWriteAbortNeverCommits() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var commits: [Data] = []
            func record(_ data: Data) { lock.withLock { commits.append(data) } }
            var snapshot: [Data] { lock.withLock { commits } }
        }
        let recorder = Recorder()
        let uploadDir = FileManager.default.temporaryDirectory.appendingPathComponent("FolioUploads", isDirectory: true)
        let before = (try? FileManager.default.contentsOfDirectory(atPath: uploadDir.path)) ?? []

        let aborted = try TempFileWriteStream(filenameHint: "aborted.bin") { url in
            recorder.record(try Data(contentsOf: url))
        }
        try await aborted.write(Data("half-uploaded".utf8))
        await aborted.abort()
        #expect(recorder.snapshot.isEmpty, "abort must never invoke onCommit")
        let afterAbort = (try? FileManager.default.contentsOfDirectory(atPath: uploadDir.path)) ?? []
        #expect(afterAbort.filter { !before.contains($0) }.isEmpty, "abort must remove its temp file")

        let committed = try TempFileWriteStream(filenameHint: "committed.bin") { url in
            recorder.record(try Data(contentsOf: url))
        }
        try await committed.write(Data("complete".utf8))
        try await committed.close()
        // A repeated close must not commit twice; abort after close is a no-op.
        try await committed.close()
        await committed.abort()
        #expect(recorder.snapshot == [Data("complete".utf8)])
        let afterCommit = (try? FileManager.default.contentsOfDirectory(atPath: uploadDir.path)) ?? []
        #expect(afterCommit.filter { !before.contains($0) }.isEmpty)
    }

    @Test("AutoDeletingLocalFileReadStream deletes its temp file on close and on deinit")
    func autoDeletingReadStreamCleanup() async throws {
        let dir = try makeTempDir("VFSFoundationReadStream")
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data("temporary-download".utf8)

        let url1 = dir.appendingPathComponent("one.bin")
        try payload.write(to: url1)
        let stream1 = try AutoDeletingLocalFileReadStream(url: url1)
        #expect(stream1.totalBytes == Int64(payload.count))
        let read = try await stream1.read(maxLength: 1024)
        #expect(read == payload)
        try await stream1.close()
        #expect(!FileManager.default.fileExists(atPath: url1.path))

        let url2 = dir.appendingPathComponent("two.bin")
        try payload.write(to: url2)
        do {
            let stream2 = try AutoDeletingLocalFileReadStream(url: url2)
            _ = try await stream2.read(maxLength: 4)
            // stream2 drops out of scope here without close().
        }
        #expect(!FileManager.default.fileExists(atPath: url2.path))
    }

    @Test("PreviewCacheManager evicts least-recently-used entries by count and total size")
    func previewCacheEviction() throws {
        let root = try makeTempDir("VFSFoundationPreviewCache")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        func writeFile(_ name: String, bytes: Int, date: Date) throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(repeating: 0x11, count: bytes).write(to: url)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            return url
        }
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let manager = PreviewCacheManager(rootDirectory: root, maxFileCount: 3, maxTotalBytes: 1000)
        // Simulate real materialization: each file is created and registered in turn.
        for index in 1...5 {
            let url = try writeFile("f\(index)", bytes: 10, date: base.addingTimeInterval(Double(index)))
            manager.registerFile(at: url, now: base.addingTimeInterval(Double(index)))
        }

        let remaining = try fm.contentsOfDirectory(atPath: root.path).sorted()
        #expect(remaining.count <= 3)
        #expect(!remaining.contains("f1"))
        #expect(!remaining.contains("f2"))
        #expect(remaining.contains("f5"), "newest file must be kept")

        // Total-size eviction kicks in even when the count is within budget.
        let sizeRoot = try makeTempDir("VFSFoundationPreviewCacheSize")
        defer { try? FileManager.default.removeItem(at: sizeRoot) }
        let big1 = sizeRoot.appendingPathComponent("big1")
        let big2 = sizeRoot.appendingPathComponent("big2")
        let big3 = sizeRoot.appendingPathComponent("big3")
        let sizeManager = PreviewCacheManager(rootDirectory: sizeRoot, maxFileCount: 100, maxTotalBytes: 100)
        try Data(repeating: 0x22, count: 60).write(to: big1)
        sizeManager.registerFile(at: big1, now: base.addingTimeInterval(1))
        try Data(repeating: 0x22, count: 60).write(to: big2)
        sizeManager.registerFile(at: big2, now: base.addingTimeInterval(2))
        try Data(repeating: 0x22, count: 60).write(to: big3)
        sizeManager.registerFile(at: big3, now: base.addingTimeInterval(3))
        let sizeRemaining = try fm.contentsOfDirectory(atPath: sizeRoot.path)
        #expect(sizeRemaining == ["big3"])
    }
}

// MARK: - Local package/symlink/permission semantics (item 11)

@Suite("VFS Foundation — local package, symlink & permission metadata")
struct LocalFileSemanticsTests {
    @Test("Symlinks are reported as symlinks, app bundles and packages as physical directories")
    func symlinkAndPackageKinds() throws {
        let root = try makeTempDir("VFSFoundationLocalKinds")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        // Executable script
        let script = root.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let scriptItem = try #require(LocalFileProvider.buildFileItem(from: script))
        #expect(scriptItem.kind == .regularFile)
        #expect(scriptItem.posixPermissions == 0o755)
        #expect(scriptItem.isExecutable)
        #expect(!scriptItem.isPhysicalDirectory)

        // Application bundle
        let app = root.appendingPathComponent("Demo.app")
        let macos = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: macos.appendingPathComponent("Demo"))
        try Data("<plist/>".utf8).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let appItem = try #require(LocalFileProvider.buildFileItem(from: app))
        #expect(appItem.isPhysicalDirectory, "app bundles are directories on disk even if presented as one item")
        #expect(!appItem.isBrowsableFolder, "app bundles are not navigable folders in the UI")
        #expect(appItem.isPackage)
        #expect(appItem.size == nil)

        // Package bundle
        let bundle = root.appendingPathComponent("Library.bundle")
        try fm.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try Data("resource".utf8).write(to: bundle.appendingPathComponent("Contents/data.bin"))
        let bundleItem = try #require(LocalFileProvider.buildFileItem(from: bundle))
        #expect(bundleItem.isPhysicalDirectory)
        #expect(bundleItem.isPackage)
        #expect(!bundleItem.isBrowsableFolder)

        // Symlink to file and to directory: symlink kind wins over directory.
        let fileLink = root.appendingPathComponent("run-link")
        try fm.createSymbolicLink(atPath: fileLink.path, withDestinationPath: "run.sh")
        let fileLinkItem = try #require(LocalFileProvider.buildFileItem(from: fileLink))
        #expect(fileLinkItem.kind == .symlink)
        #expect(fileLinkItem.isSymlink)
        #expect(fileLinkItem.symlinkTarget == "run.sh")
        #expect(!fileLinkItem.isPhysicalDirectory)

        let dirTarget = root.appendingPathComponent("plain-dir", isDirectory: true)
        try fm.createDirectory(at: dirTarget, withIntermediateDirectories: true)
        let dirLink = root.appendingPathComponent("dir-link")
        try fm.createSymbolicLink(atPath: dirLink.path, withDestinationPath: "plain-dir")
        let dirLinkItem = try #require(LocalFileProvider.buildFileItem(from: dirLink))
        #expect(dirLinkItem.kind == .symlink)
        #expect(dirLinkItem.isSymlink)
        #expect(!dirLinkItem.isPhysicalDirectory)
        #expect(!dirLinkItem.isBrowsableFolder)

        // Plain folder still behaves as before.
        let plainItem = try #require(LocalFileProvider.buildFileItem(from: dirTarget))
        #expect(plainItem.kind == .folder)
        #expect(plainItem.isDirectory)
        #expect(plainItem.isPhysicalDirectory)
    }

    @Test("removeEmptyDirectory refuses non-empty directories and deletes empty ones")
    func removeEmptyDirectorySemantics() async throws {
        let root = try makeTempDir("VFSFoundationRmdir")
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = LocalFileProvider()
        let fm = FileManager.default

        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        try await provider.removeEmptyDirectory(at: FileURI.fileURL(empty))
        #expect(!fm.fileExists(atPath: empty.path))

        let nonEmpty = root.appendingPathComponent("nonempty", isDirectory: true)
        try fm.createDirectory(at: nonEmpty, withIntermediateDirectories: true)
        let child = nonEmpty.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: child)
        do {
            try await provider.removeEmptyDirectory(at: FileURI.fileURL(nonEmpty))
            Issue.record("Expected rmdir to refuse a non-empty directory")
        } catch {
            // expected
        }
        #expect(fm.fileExists(atPath: nonEmpty.path))
        #expect(try Data(contentsOf: child) == Data("keep".utf8))
    }

    @Test("Local copy preserves executable bits, symlinks and directory trees")
    func localCopyPreservesMetadata() async throws {
        let root = try makeTempDir("VFSFoundationLocalCopy")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let source = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let script = source.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let app = source.appendingPathComponent("Demo.app", isDirectory: true)
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: app.appendingPathComponent("Contents/MacOS/Demo"))
        try fm.createSymbolicLink(
            atPath: source.appendingPathComponent("link.sh").path,
            withDestinationPath: "run.sh"
        )

        let provider = LocalFileProvider()
        let dest = root.appendingPathComponent("dst", isDirectory: true)
        try await provider.copy(from: FileURI.fileURL(source), to: FileURI.fileURL(dest))

        let destScript = dest.appendingPathComponent("run.sh")
        let mode = try #require((try fm.attributesOfItem(atPath: destScript.path)[.posixPermissions] as? NSNumber)?.intValue)
        #expect((mode & 0o777) == 0o755)
        #expect(try Data(contentsOf: dest.appendingPathComponent("Demo.app/Contents/MacOS/Demo")) == Data("bin".utf8))

        let destLink = dest.appendingPathComponent("link.sh")
        let linkValues = try destLink.resourceValues(forKeys: [.isSymbolicLinkKey])
        #expect(linkValues.isSymbolicLink == true)
        #expect(try fm.destinationOfSymbolicLink(atPath: destLink.path) == "run.sh")
        #expect(try Data(contentsOf: destLink) == Data("#!/bin/sh\n".utf8))
    }

    @Test("Dangling symlinks are metadata-visible and are copied, moved and deleted as links")
    func danglingSymlinkHandling() async throws {
        let root = try makeTempDir("VFSFoundationDanglingLink")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let ghost = srcDir.appendingPathComponent("ghost")
        try fm.createSymbolicLink(atPath: ghost.path, withDestinationPath: "missing-target.txt")
        #expect(!fm.fileExists(atPath: ghost.path), "precondition: the symlink target does not exist")

        let provider = LocalFileProvider()
        // metadata/probe must see the link itself (lstat), not report notFound.
        let item = try await provider.metadata(for: FileURI.fileURL(ghost))
        #expect(item.kind == .symlink)
        #expect(item.isSymlink)
        #expect(item.symlinkTarget == "missing-target.txt")
        let probed = try await provider.probeItem(at: FileURI.fileURL(ghost))
        #expect(probed?.kind == .symlink)

        // Copying a tree with a dangling link preserves the link as a link.
        let copiedDir = root.appendingPathComponent("copied", isDirectory: true)
        try await provider.copy(from: FileURI.fileURL(srcDir), to: FileURI.fileURL(copiedDir))
        let copiedGhost = copiedDir.appendingPathComponent("ghost")
        let copiedValues = try copiedGhost.resourceValues(forKeys: [.isSymbolicLinkKey])
        #expect(copiedValues.isSymbolicLink == true)
        #expect(try fm.destinationOfSymbolicLink(atPath: copiedGhost.path) == "missing-target.txt")

        // Moving the dangling link itself preserves the link and removes the old entry.
        let moved = srcDir.appendingPathComponent("ghost-moved")
        try await provider.move(from: FileURI.fileURL(ghost), to: FileURI.fileURL(moved))
        #expect(!fm.fileExists(atPath: ghost.path))
        let movedValues = try moved.resourceValues(forKeys: [.isSymbolicLinkKey])
        #expect(movedValues.isSymbolicLink == true)
        #expect(try fm.destinationOfSymbolicLink(atPath: moved.path) == "missing-target.txt")

        // Deleting removes the link entry itself without touching a target (none here).
        try await provider.deletePermanently(itemAt: FileURI.fileURL(moved))
        var st = stat()
        #expect(Darwin.lstat(moved.path, &st) != 0)
    }
}

// MARK: - SMB bookmark normalization (item 17)

@Suite("VFS Foundation — SMB bookmark normalization")
struct VFSFoundationSMBBookmarkNormalizationTests {
    @Test("normalizeSMB splits share and relative base path")
    func normalizeCases() {
        let inferredNested = RemoteBookmark.normalizeSMB(shareName: nil, basePath: "/Public/media")
        #expect(inferredNested.shareName == "Public")
        #expect(inferredNested.basePath == "/media")

        let inferredRoot = RemoteBookmark.normalizeSMB(shareName: nil, basePath: "/Public")
        #expect(inferredRoot.shareName == "Public")
        #expect(inferredRoot.basePath == "/")

        let rootOnly = RemoteBookmark.normalizeSMB(shareName: nil, basePath: "/")
        #expect(rootOnly.shareName == nil)
        #expect(rootOnly.basePath == "/")

        let explicitNested = RemoteBookmark.normalizeSMB(shareName: "Media", basePath: "/photos/2024")
        #expect(explicitNested.shareName == "Media")
        #expect(explicitNested.basePath == "/photos/2024")

        // R3-08: an explicit share is authoritative and never strips basePath, so a legitimate
        // subfolder named like the share survives every normalize call.
        let explicitWithShareNamedBase = RemoteBookmark.normalizeSMB(shareName: "Public", basePath: "/Public/media")
        #expect(explicitWithShareNamedBase.shareName == "Public")
        #expect(explicitWithShareNamedBase.basePath == "/Public/media")

        let explicitShareAsBase = RemoteBookmark.normalizeSMB(shareName: "Public", basePath: "/Public")
        #expect(explicitShareAsBase.shareName == "Public")
        #expect(explicitShareAsBase.basePath == "/Public")

        // Legacy payload with NO explicit share: the first segment is inferred and removed once.
        let inferredRepeated = RemoteBookmark.normalizeSMB(shareName: nil, basePath: "/Public/Public/reports")
        #expect(inferredRepeated.shareName == "Public")
        #expect(inferredRepeated.basePath == "/Public/reports")
        let inferredRepeatedAgain = RemoteBookmark.normalizeSMB(
            shareName: inferredRepeated.shareName,
            basePath: inferredRepeated.basePath
        )
        #expect(inferredRepeatedAgain.shareName == "Public")
        #expect(inferredRepeatedAgain.basePath == "/Public/reports")
        let explicitRepeated = RemoteBookmark.normalizeSMB(shareName: "Public", basePath: "/Public/Public/reports")
        #expect(explicitRepeated.shareName == "Public")
        #expect(explicitRepeated.basePath == "/Public/Public/reports")
    }

    @Test("SMB bookmark init, rootURI and mounted URL mapping never duplicate the share")
    func bookmarkAndMountMapping() throws {
        let inferred = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/media"
        )
        #expect(inferred.shareName == "Public")
        #expect(inferred.basePath == "/media")
        #expect(inferred.smbShareName == "Public")
        #expect(inferred.smbRelativeBasePath == "/media")
        #expect(inferred.rootURI.path == "/media")

        let volumes = URL(fileURLWithPath: "/Volumes")
        let mounted = try #require(inferred.smbMountedURL(remotePath: "/media/clip.mov", volumesDirectory: volumes))
        #expect(mounted.path == "/Volumes/Public/media/clip.mov")
        let shareRoot = try #require(inferred.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(shareRoot.path == "/Volumes/Public")

        let explicit = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/photos",
            shareName: "Public"
        )
        // R3-08: explicit share + `/Public/photos` keeps the share-named subfolder, so the mount
        // maps share-relative `/Public/photos/a.jpg` to `/Volumes/Public/Public/photos/a.jpg`.
        #expect(explicit.shareName == "Public")
        #expect(explicit.basePath == "/Public/photos")
        #expect(explicit.smbRelativeBasePath == "/Public/photos")
        #expect(explicit.rootURI.path == "/Public/photos")
        let explicitRoot = try #require(explicit.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(explicitRoot.path == "/Volumes/Public")
        let explicitMounted = try #require(explicit.smbMountedURL(remotePath: "/Public/photos/a.jpg", volumesDirectory: volumes))
        #expect(explicitMounted.path == "/Volumes/Public/Public/photos/a.jpg")
        #expect(!explicitMounted.path.contains("/Public/Public/Public"))

        let shareAtRoot = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public"
        )
        #expect(shareAtRoot.shareName == "Public")
        #expect(shareAtRoot.basePath == "/")
        #expect(shareAtRoot.rootURI.path == "/")
    }

    @Test("Legacy persisted SMB bookmarks (duplicated share in basePath) decode and map correctly")
    func legacyBookmarkCompatibility() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy NAS",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "alice",
          "basePath": "/Public/media",
          "useTLS": true
        }
        """
        let bookmark = try JSONDecoder().decode(RemoteBookmark.self, from: Data(legacyJSON.utf8))
        // Codable decoding bypasses the normalizing init, so computed properties must normalize.
        #expect(bookmark.basePath == "/Public/media")
        #expect(bookmark.shareName == nil)
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/media")
        #expect(bookmark.rootURI.path == "/media")

        let volumes = URL(fileURLWithPath: "/Volumes")
        let mounted = try #require(bookmark.smbMountedURL(remotePath: "/media/a.txt", volumesDirectory: volumes))
        #expect(mounted.path == "/Volumes/Public/media/a.txt")
        // No duplicated "/Public/Public".
        #expect(!mounted.path.contains("/Public/Public"))
    }

    @Test("R3-08: explicit-share persisted SMB bookmarks keep share-named basePath segments")
    func explicitShareLegacyBookmarkCompatibility() throws {
        let legacyJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "Explicit Legacy NAS",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "alice",
          "basePath": "/Public/media",
          "useTLS": true,
          "shareName": "Public"
        }
        """
        let bookmark = try JSONDecoder().decode(RemoteBookmark.self, from: Data(legacyJSON.utf8))
        // Raw fields stay untouched; accessors normalize idempotently without stripping.
        #expect(bookmark.shareName == "Public")
        #expect(bookmark.basePath == "/Public/media")
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/Public/media")
        #expect(bookmark.rootURI.path == "/Public/media")
        // Repeated normalization never removes another segment.
        #expect(bookmark.normalizedForStorage().basePath == "/Public/media")
        #expect(bookmark.normalizedForStorage().normalizedForStorage().basePath == "/Public/media")

        let volumes = URL(fileURLWithPath: "/Volumes")
        let mounted = try #require(bookmark.smbMountedURL(remotePath: "/Public/media/a.txt", volumesDirectory: volumes))
        #expect(mounted.path == "/Volumes/Public/Public/media/a.txt")
        // One `Public` from the mount + one from the base path; never three.
        #expect(!mounted.path.contains("/Public/Public/Public"))
    }
}

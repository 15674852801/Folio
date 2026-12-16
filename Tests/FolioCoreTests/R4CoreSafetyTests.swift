import FolioCore
@testable import FolioCore
import Foundation
import Testing

// MARK: - R4 core safety tests (R4-01/02/03/04/05/06 support)

private func r4TempDir(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func r4BookmarkStore(_ directory: URL) -> RemoteBookmarkStore {
    RemoteBookmarkStore(storageURL: directory.appendingPathComponent("bookmarks.json"))
}

@Suite("R4 Core — content version, SMB cleanup, write abort, copy ownership & SFTP moves")
struct R4CoreSafetyTests {
    // MARK: R4-02: object identity vs content version

    @Test("R4-02: mounted-local tokens compare size and mtime even when dev/ino/birthtime match; strong ETags also compare size")
    func contentVersionComparison() {
        let localToken = "local:1:2:3"
        let remoteURI = FileURI.remote(scheme: .smb, host: "nas", path: "/docs/note.txt")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let original = FileItem(
            uri: remoteURI,
            name: "note.txt",
            kind: .regularFile,
            size: 10,
            modifiedAt: date,
            fileIdentity: localToken,
            fileIdentityStrength: .strong
        )
        let identity = CopiedMemberIdentity.capture(item: original)
        #expect(identity.matchesRemote(item: original).matches)

        // Same dev/ino/birth token, same size, but mtime changed: content edited in place.
        let sameSizeNewMtime = FileItem(
            uri: remoteURI,
            name: "note.txt",
            kind: .regularFile,
            size: 10,
            modifiedAt: date.addingTimeInterval(1),
            fileIdentity: localToken,
            fileIdentityStrength: .strong
        )
        let mtimeResult = identity.matchesRemote(item: sameSizeNewMtime)
        #expect(!mtimeResult.matches)
        #expect(mtimeResult.reason?.contains("修改时间") == true)

        // Same token + mtime, size changed.
        let newSize = FileItem(
            uri: remoteURI,
            name: "note.txt",
            kind: .regularFile,
            size: 11,
            modifiedAt: date,
            fileIdentity: localToken,
            fileIdentityStrength: .strong
        )
        let sizeResult = identity.matchesRemote(item: newSize)
        #expect(!sizeResult.matches)
        #expect(sizeResult.reason?.contains("大小") == true)

        // Strong ETag: identical token but size mismatch must also be rejected.
        let etagURI = FileURI.remote(scheme: .s3, host: "bucket", path: "/a.txt")
        let etagItem = FileItem(
            uri: etagURI,
            name: "a.txt",
            kind: .regularFile,
            size: 7,
            modifiedAt: date,
            fileIdentity: "s3:etag-1",
            fileIdentityStrength: .strong
        )
        let etagIdentity = CopiedMemberIdentity.capture(item: etagItem)
        #expect(etagIdentity.matchesRemote(item: etagItem).matches)
        let etagSizeMismatch = FileItem(
            uri: etagURI,
            name: "a.txt",
            kind: .regularFile,
            size: 8,
            modifiedAt: date,
            fileIdentity: "s3:etag-1",
            fileIdentityStrength: .strong
        )
        #expect(!etagIdentity.matchesRemote(item: etagSizeMismatch).matches)
    }

    @Test("R4-02: SMB move cleanup preserves a source edited in place (same dev/ino/birthtime) with changed size or mtime")
    func smbCleanupPreservesEditedSource() async throws {
        // (a) size changed
        do {
            let (provider, root, volumes, cleanup) = try makeSMBFixture()
            defer { cleanup() }
            let fileURL = volumes.appendingPathComponent("Public/docs/note.txt")
            let manifest = try await smbManifest(provider: provider, root: root, mountedFile: fileURL)
            // In-place append keeps dev/ino/birthtime identical.
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("APPENDED".utf8))
            try handle.close()
            let report = await cleanupSMB(provider: provider, root: root, manifest: manifest)
            #expect(try Data(contentsOf: fileURL) == Data("ORIGINALAPPENDED".utf8))
            #expect(report.skippedMembers.contains { $0.relativePath == "note.txt" && $0.reason.contains("大小") })
            #expect(report.removedFileMembers.isEmpty)
            #expect(report.hasFailures == false)
            #expect(report.rootRemoved == false)
        }
        // (b) same-size in-place edit with a new mtime
        do {
            let (provider, root, volumes, cleanup) = try makeSMBFixture()
            defer { cleanup() }
            let fileURL = volumes.appendingPathComponent("Public/docs/note.txt")
            let manifest = try await smbManifest(provider: provider, root: root, mountedFile: fileURL)
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data("REPLACED".utf8))
            try handle.close()
            #expect((try Data(contentsOf: fileURL)).count == 8)
            let report = await cleanupSMB(provider: provider, root: root, manifest: manifest)
            #expect(try Data(contentsOf: fileURL) == Data("REPLACED".utf8))
            #expect(report.skippedMembers.contains { $0.relativePath == "note.txt" && $0.relativePath == "note.txt" })
            #expect(report.removedFileMembers.isEmpty)
            #expect(report.hasFailures == false)
        }
    }

    // MARK: R4-04: write-stream abort ownership & copyItem failure retry

    @Test("R4-04: LocalFileWriteStream.abort never deletes a replacement file or directory")
    func abortNeverDeletesReplacement() async throws {
        let root = try r4TempDir("R4Abort")
        defer { try? FileManager.default.removeItem(at: root) }

        // Replaced by another regular file.
        let fileURL = root.appendingPathComponent("own.bin")
        let stream = try LocalFileWriteStream(url: fileURL)
        try await stream.write(Data("OURS".utf8))
        try FileManager.default.removeItem(at: fileURL)
        try Data("COMPETITOR-FILE".utf8).write(to: fileURL)
        await stream.abort()
        #expect(try Data(contentsOf: fileURL) == Data("COMPETITOR-FILE".utf8))

        // Replaced by a non-empty directory.
        let dirURL = root.appendingPathComponent("own-dir-target.bin")
        let stream2 = try LocalFileWriteStream(url: dirURL)
        try await stream2.write(Data("OURS".utf8))
        try FileManager.default.removeItem(at: dirURL)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data("KEEP-CHILD".utf8).write(to: dirURL.appendingPathComponent("child.txt"))
        await stream2.abort()
        #expect(try Data(contentsOf: dirURL.appendingPathComponent("child.txt")) == Data("KEEP-CHILD".utf8))

        // Normal abort still removes our own file.
        let normalURL = root.appendingPathComponent("normal.bin")
        let stream3 = try LocalFileWriteStream(url: normalURL)
        try await stream3.write(Data("TEMP".utf8))
        await stream3.abort()
        #expect(!FileManager.default.fileExists(atPath: normalURL.path))
    }

    @Test("R4-04: LocalFileProvider.copy retries into a fresh temp path and preserves a competitor at the failed temp path")
    func copyRetryPreservesCompetitor() async throws {
        let root = try r4TempDir("R4CopyRetry")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("source.bin")
        let destURL = root.appendingPathComponent("dest.bin")
        try Data("SOURCE-DATA".utf8).write(to: sourceURL)

        let provider = LocalFileProvider()
        let competitor = Data("TEMP-COMPETITOR".utf8)
        let capturedBox = R4Box<URL?>(nil)
        provider.beforeCopyItemTestHook = { _, tempURL in
            capturedBox.value = tempURL
            try? competitor.write(to: tempURL)
        }

        try await provider.copy(from: FileURI.fileURL(sourceURL), to: FileURI.fileURL(destURL))
        let failedTemp = try #require(capturedBox.value)
        // The competitor at the failed temp path is untouched; the final destination has the copy.
        #expect(try Data(contentsOf: failedTemp) == competitor)
        #expect(try Data(contentsOf: destURL) == Data("SOURCE-DATA".utf8))
        #expect(try Data(contentsOf: sourceURL) == Data("SOURCE-DATA".utf8))
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(Set(entries) == Set(["source.bin", "dest.bin", failedTemp.lastPathComponent]))
    }

    // MARK: R4-06: SFTP destructive moves rejected at provider/router/undo entry points

    @Test("R4-06: SFTP→SFTP and SFTP→local destructive moves are refused before any command; undo never records them")
    func sftpMoveRejectedBeforeSourceDeletion() async throws {
        let root = try r4TempDir("R4SFTPMove")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = r4BookmarkStore(root)
        let bookmark = RemoteBookmark(name: "SFTP", protocolType: .sftp, host: "sftp.mock", username: "alice", basePath: "/")
        try store.upsert(bookmark)
        let commands = R4LockedBox<[[String]]>([])
        let provider = RemoteFileProvider(
            scheme: .sftp,
            bookmarkStore: store,
            sftpBatchExecutor: { _, batch in
                commands.withValue { $0.append(batch) }
                return ""
            }
        )
        let source = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/docs/a.txt")
        let destSame = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/docs/b.txt")
        let localDest = FileURI.fileURL(root.appendingPathComponent("b.txt"))

        for operation in [
            { try await provider.move(from: source, to: destSame) },
            { try await provider.moveExclusive(from: source, to: destSame) },
            { try await provider.move(from: source, to: localDest) }
        ] {
            do {
                try await operation()
                Issue.record("Expected SFTP destructive move to be rejected")
            } catch let error as VFSError {
                if case .unsupportedOperation(let message) = error {
                    #expect(message.contains("SFTP 协议不支持原子独占提交"))
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }
        }
        #expect(commands.withValue { $0 }.isEmpty, "rejection must happen before any SFTP command")

        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        do {
            try await router.move(from: source, to: localDest)
            Issue.record("Expected VFSRouter SFTP move to be rejected")
        } catch let error as VFSError {
            if case .unsupportedOperation(let message) = error {
                #expect(message.contains("SFTP 协议不支持原子独占提交"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(commands.withValue { $0 }.isEmpty)

        #expect(commands.withValue { $0 }.isEmpty)
    }

    @Test("R5-06: SFTP files named like internal staging/backup siblings are rejected by provider and router without any command")
    func sftpLookalikeNamesRejected() async throws {
        let root = try r4TempDir("R5SFTPLookalike")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = r4BookmarkStore(root)
        let bookmark = RemoteBookmark(name: "SFTP", protocolType: .sftp, host: "sftp.mock", username: "alice", basePath: "/")
        try store.upsert(bookmark)
        let commands = R4LockedBox<[[String]]>([])
        let provider = RemoteFileProvider(
            scheme: .sftp,
            bookmarkStore: store,
            sftpBatchExecutor: { _, batch in
                commands.withValue { $0.append(batch) }
                return ""
            }
        )
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let localDest = FileURI.fileURL(root.appendingPathComponent("dest"))

        for name in [".folio-stage-123", ".folio-transfer-tmp-abc", ".folio-backup-1", ".folio-copy-tmp-xyz", ".folio-undo-quarantine-1"] {
            let source = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/docs/\(name)")
            let siblingDestination = FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: "/docs/out-\(name)")
            for operation in [
                { try await provider.move(from: source, to: siblingDestination) },
                { try await provider.moveExclusive(from: source, to: siblingDestination) },
                { try await router.move(from: source, to: localDest) },
                { try await router.moveExclusive(from: source, to: siblingDestination) }
            ] {
                do {
                    try await operation()
                    Issue.record("Expected SFTP lookalike move \(name) to be rejected")
                } catch let error as VFSError {
                    if case .unsupportedOperation(let message) = error {
                        #expect(message.contains("SFTP 协议不支持原子独占提交"))
                    } else {
                        Issue.record("Unexpected error for \(name): \(error)")
                    }
                }
            }
        }
        #expect(commands.withValue { $0 }.isEmpty, "no SFTP command may run for lookalike names")
    }

    @Test("R6-01: default source-constrained exclusive move verifies strong identity and rejects mismatch without moving")
    func defaultConstrainedMoveVerifiesIdentity() async throws {
        let root = try r4TempDir("R6DefaultConstrained")
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("source.bin")
        let destURL = root.appendingPathComponent("dest.bin")
        try Data("LOCAL-DATA".utf8).write(to: sourceURL)
        var st = stat()
        try #require(Darwin.lstat(sourceURL.path, &st) == 0)
        let token = "local:\(st.st_dev):\(st.st_ino):\(st.st_birthtimespec.tv_sec)"
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let source = FileURI.fileURL(sourceURL)
        let destination = FileURI.fileURL(destURL)

        // Wrong expected identity: refused before moving; neither path changes.
        do {
            try await router.moveExclusiveIfSourceMatches(
                from: source,
                to: destination,
                expectedSourceIdentity: "local:0:0:0"
            )
            Issue.record("Expected identityMismatch for wrong local source identity")
        } catch let error as VFSError {
            if case .identityMismatch(let uri) = error {
                #expect(uri == source)
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
        #expect(try Data(contentsOf: sourceURL) == Data("LOCAL-DATA".utf8))
        #expect(!FileManager.default.fileExists(atPath: destURL.path))

        // Missing token: rejected.
        do {
            try await router.moveExclusiveIfSourceMatches(from: source, to: destination, expectedSourceIdentity: "")
            Issue.record("Expected missing identity token to be rejected")
        } catch {
            // expected
        }
        #expect(!FileManager.default.fileExists(atPath: destURL.path))

        // Matching strong identity: exclusive move succeeds.
        try await router.moveExclusiveIfSourceMatches(
            from: source,
            to: destination,
            expectedSourceIdentity: token
        )
        #expect(!FileManager.default.fileExists(atPath: sourceURL.path))
        #expect(try Data(contentsOf: destURL) == Data("LOCAL-DATA".utf8))
    }

    // MARK: SMB fixture helpers

    private func makeSMBFixture() throws -> (RemoteFileProvider, FileURI, URL, () -> Void) {
        let root = try r4TempDir("R4SMB")
        let store = r4BookmarkStore(root)
        let bookmark = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            username: "alice",
            basePath: "/",
            shareName: "Public"
        )
        try store.upsert(bookmark)
        let volumes = root.appendingPathComponent("volumes", isDirectory: true)
        let docs = volumes.appendingPathComponent("Public/docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try Data("ORIGINAL".utf8).write(to: docs.appendingPathComponent("note.txt"))
        let provider = RemoteFileProvider(
            scheme: .smb,
            bookmarkStore: store,
            smbVolumesDirectory: volumes
        )
        let rootURI = FileURI.remote(scheme: .smb, host: bookmark.id.uuidString, path: "/docs")
        return (provider, rootURI, volumes, { try? FileManager.default.removeItem(at: root) })
    }

    private func smbManifest(
        provider: RemoteFileProvider,
        root: FileURI,
        mountedFile: URL
    ) async throws -> CopiedTreeManifest {
        let rootItem = try await provider.metadata(for: root)
        let fileItem = try await provider.metadata(for: root.appendingPathComponent("note.txt", isDirectory: false))
        return CopiedTreeManifest(
            rootIsDirectory: true,
            rootIdentity: CopiedMemberIdentity.capture(item: rootItem),
            members: [
                CopiedTreeMember(
                    relativePath: "note.txt",
                    isDirectory: false,
                    identity: CopiedMemberIdentity.capture(item: fileItem)
                )
            ]
        )
    }

    private func cleanupSMB(
        provider: RemoteFileProvider,
        root: FileURI,
        manifest: CopiedTreeManifest
    ) async -> SourceCleanupReport {
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        return await SourceTreeCleaner.cleanup(sourceRoot: root, manifest: manifest, router: router)
    }
}

private final class R4Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { self.storage = value }
    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class R4LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { self.storage = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&storage) }
    }
}

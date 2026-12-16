import Foundation
import Testing
@testable import FolioCore

// MARK: - R2-26: SFTP Download Failure Cleanup
//
// `sftpDownloadToTemp` runs `/usr/bin/sftp` against a remote host. When the `get` command fails
// after writing a partial local file (or exits 0 without producing a file), the per-bookmark
// `TMPDIR/FolioSFTPCache/<bookmark>/` directory must not retain any residue. `RemoteFileProvider`
// exposes an injectable SFTP batch executor so these paths can be exercised without a server.

/// Thread-safe recorder for what the injected SFTP executor observed.
private final class SFTPTestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _commands: [[String]] = []
    private var _partialFilePaths: [String] = []

    func record(commands: [String]) {
        lock.withLock { _commands.append(commands) }
    }

    func recordPartialFile(_ path: String) {
        lock.withLock { _partialFilePaths.append(path) }
    }

    var commands: [[String]] {
        lock.withLock { _commands }
    }

    var partialFilePaths: [String] {
        lock.withLock { _partialFilePaths }
    }
}

/// Extracts the quoted arguments of an SFTP batch command, honoring the `\"` escaping applied by
/// `quoteSFTP`. For `get "<remote>" "<local>"` the last argument is the local destination.
private func quotedSFTPArguments(in command: String) -> [String] {
    var args: [String] = []
    var current = ""
    var inQuotes = false
    var escaping = false
    for character in command {
        if escaping {
            current.append(character)
            escaping = false
            continue
        }
        if character == "\\" && inQuotes {
            escaping = true
            continue
        }
        if character == "\"" {
            if inQuotes {
                args.append(current)
                current = ""
            }
            inQuotes.toggle()
            continue
        }
        if inQuotes {
            current.append(character)
        }
    }
    return args
}

/// Extracts `(remotePath, localPath)` from the `get` batch command emitted by `sftpDownloadToTemp`.
private func parseGetCommand(_ commands: [String]) throws -> (remotePath: String, localPath: String) {
    guard let getCommand = commands.first(where: { $0.hasPrefix("get ") }) else {
        throw VFSError.remoteError("unexpected SFTP commands: \(commands)")
    }
    let args = quotedSFTPArguments(in: getCommand)
    guard args.count == 2 else {
        throw VFSError.remoteError("malformed SFTP get command: \(getCommand)")
    }
    return (args[0], args[1])
}

@Suite("SFTP download failure cleanup (R2-26)")
struct RemoteSFTPCleanupTests {

    // MARK: Harness

    private func makeTempBase() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteSFTPCleanupTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func sftpCacheDirectory(for bookmark: RemoteBookmark) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioSFTPCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
    }

    /// Builds a provider whose SFTP execution is handled entirely by `executor` (no server, no
    /// `/usr/bin/sftp` process, no keychain access). The bookmark is stored in an isolated store so
    /// `resolveBookmark(for:)` yields a stable bookmark id used for the cache directory.
    private func makeHarness(
        executor: @escaping RemoteFileProvider.SFTPBatchExecutor
    ) throws -> (provider: RemoteFileProvider, bookmark: RemoteBookmark, base: URL) {
        let base = try makeTempBase()
        let host = "sftp-\(UUID().uuidString.prefix(8).lowercased()).invalid"
        let bookmark = RemoteBookmark(
            name: "SFTP test \(host)",
            protocolType: .sftp,
            host: host,
            username: "alice",
            basePath: "/"
        )
        let store = RemoteBookmarkStore(storageURL: base.appendingPathComponent("bookmarks.json"))
        try store.upsert(bookmark)
        let provider = RemoteFileProvider(
            scheme: .sftp,
            bookmarkStore: store,
            secretResolver: { _ in "test-secret" },
            sftpBatchExecutor: executor
        )
        return (provider, bookmark, base)
    }

    private func residue(in directory: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    // MARK: Tests

    @Test("R2-26: a failed SFTP download removes the partial temp file and leaves no cache residue")
    func failedSFTPDownloadRemovesPartialTempFile() async throws {
        let fm = FileManager.default
        let recorder = SFTPTestRecorder()
        let harness = try makeHarness { _, commands in
            recorder.record(commands: commands)
            let (remotePath, localPath) = try parseGetCommand(commands)
            guard remotePath == "/remote/报告.bin" else {
                throw VFSError.remoteError("unexpected remote path: \(remotePath)")
            }
            // Simulate `sftp get` writing partial bytes before failing.
            try Data("partial-bytes".utf8).write(to: URL(fileURLWithPath: localPath))
            recorder.recordPartialFile(localPath)
            throw VFSError.remoteError("模拟 SFTP 下载失败")
        }
        defer {
            try? fm.removeItem(at: harness.base)
            try? fm.removeItem(at: sftpCacheDirectory(for: harness.bookmark))
        }

        let uri = FileURI.remote(scheme: .sftp, host: harness.bookmark.host, path: "/remote/报告.bin")
        do {
            _ = try await harness.provider.openReadStream(at: uri)
            Issue.record("failed SFTP download must throw instead of returning a stream")
        } catch let error as VFSError {
            #expect(error.errorDescription?.contains("模拟 SFTP 下载失败") == true,
                    "the underlying SFTP failure must surface, got: \(error.errorDescription ?? "nil")")
        } catch {
            Issue.record("expected VFSError, got: \(error)")
        }

        // The mock wrote a partial file; without cleanup it would still be in the cache directory.
        #expect(recorder.partialFilePaths.count == 1, "the injected SFTP executor must have written a partial file")
        let cacheDir = sftpCacheDirectory(for: harness.bookmark)
        if let partialPath = recorder.partialFilePaths.first {
            #expect(partialPath.hasPrefix(cacheDir.path + "/"),
                    "partial file must live under FolioSFTPCache/<bookmark>/, got: \(partialPath)")
            #expect(!fm.fileExists(atPath: partialPath), "partial SFTP download must be removed on failure")
        }
        #expect(residue(in: cacheDir).isEmpty, "no temp file may remain under FolioSFTPCache/<bookmark>/")
        #expect(recorder.commands.count == 1)
        #expect(recorder.commands.first?.first?.hasPrefix("get ") == true)
    }

    @Test("R2-26: a zero-exit SFTP get that produced no local file throws cleanly and leaves no residue")
    func successfulSFTPCommandWithoutLocalFileThrowsCleanly() async throws {
        let fm = FileManager.default
        let recorder = SFTPTestRecorder()
        let harness = try makeHarness { _, commands in
            recorder.record(commands: commands)
            _ = try parseGetCommand(commands)
            // Exit success without writing the local destination (e.g. truncated / silent failure).
            return ""
        }
        defer {
            try? fm.removeItem(at: harness.base)
            try? fm.removeItem(at: sftpCacheDirectory(for: harness.bookmark))
        }

        let uri = FileURI.remote(scheme: .sftp, host: harness.bookmark.host, path: "/remote/missing.bin")
        do {
            _ = try await harness.provider.openReadStream(at: uri)
            Issue.record("missing downloaded file must throw instead of returning a stream")
        } catch let error as VFSError {
            #expect(error.errorDescription?.contains("未生成临时文件") == true,
                    "missing temp file must surface a clear SFTP download error, got: \(error.errorDescription ?? "nil")")
        } catch {
            Issue.record("expected VFSError, got: \(error)")
        }

        let cacheDir = sftpCacheDirectory(for: harness.bookmark)
        #expect(residue(in: cacheDir).isEmpty, "no temp file may remain under FolioSFTPCache/<bookmark>/")
        #expect(recorder.commands.count == 1)
    }

    @Test("R2-26: a successful SFTP download streams the file and auto-deletes the temp file on close")
    func successfulSFTPDownloadStreamsAndAutoDeletesTempFile() async throws {
        let fm = FileManager.default
        let expected = Data("complete-remote-content".utf8)
        let recorder = SFTPTestRecorder()
        let harness = try makeHarness { _, commands in
            recorder.record(commands: commands)
            let (_, localPath) = try parseGetCommand(commands)
            try expected.write(to: URL(fileURLWithPath: localPath))
            return ""
        }
        defer {
            try? fm.removeItem(at: harness.base)
            try? fm.removeItem(at: sftpCacheDirectory(for: harness.bookmark))
        }

        let uri = FileURI.remote(scheme: .sftp, host: harness.bookmark.host, path: "/remote/complete.bin")
        let stream = try await harness.provider.openReadStream(at: uri)
        // The temp file is under the per-bookmark cache directory while the stream is open.
        let cacheDir = sftpCacheDirectory(for: harness.bookmark)
        let beforeClose = residue(in: cacheDir)
        #expect(beforeClose.count == 1, "downloaded temp file should exist while the stream is open")

        var received = Data()
        while true {
            let chunk = try await stream.read(maxLength: 4)
            if chunk.isEmpty { break }
            received.append(chunk)
        }
        try await stream.close()
        #expect(received == expected)
        #expect(residue(in: cacheDir).isEmpty, "closing the stream must delete the temp file")
    }
}

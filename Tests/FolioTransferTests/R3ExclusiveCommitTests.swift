import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

/// R3-03 follow-up: exclusive commit semantics for `UndoSnapshotStore` and the task-local
/// `ExclusiveRename` override.
///
/// - Under `ENOTSUP`, regular-file snapshot restores succeed through the `linkat + unlink` fallback
///   (both same-volume and cross-volume).
/// - When no safe exclusive commit exists (`ExclusiveRename` returns `.unsupported`), the snapshot
///   and any target stay untouched, the agent's own cross-volume temp is removed, and no
///   `moveItem` degradation happens.
/// - Directory snapshots and occupied directory targets are refused without touching anything.
@Suite("R3 exclusive commit — snapshot restore")
@MainActor
final class R3ExclusiveCommitTests {
    private let tempDir: URL
    private let snapshotBase: URL
    private let repoScratch: URL
    private let repoScratchParent: URL

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioR3ExclusiveCommit-\(UUID().uuidString)", isDirectory: true)
        self.tempDir = root
        self.snapshotBase = root.appendingPathComponent("undo-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Repo checkout (external data volume) vs system temporary directory (internal volume)
        // gives deterministic cross-volume coverage.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        self.repoScratchParent = repoRoot.appendingPathComponent(".build", isDirectory: true)
        self.repoScratch = repoScratchParent
            .appendingPathComponent("r3-exclusive-commit-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
        try? FileManager.default.removeItem(at: repoScratch)
    }

    // MARK: Helpers

    private func makeStore() -> UndoSnapshotStore {
        UndoSnapshotStore(baseDirectory: snapshotBase)
    }

    private func writeSnapshot(_ name: String, data: Data) throws -> URL {
        try FileManager.default.createDirectory(at: snapshotBase, withIntermediateDirectories: true)
        let url = snapshotBase.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func deviceID(_ url: URL) -> UInt64? {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_dev)
    }

    private func ensureScratch() throws {
        try FileManager.default.createDirectory(at: repoScratch, withIntermediateDirectories: true)
    }

    private func tempLeftovers(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.contains(".folio-restore-tmp-") || $0.contains(".folio-transfer-tmp-") }
    }

    // MARK: ENOTSUP file fallback (linkat + unlink)

    @Test("ENOTSUP: same-volume regular-file snapshot restore succeeds via linkat+unlink")
    func sameVolumeRestoreUnderENOTSUP() async throws {
        let store = makeStore()
        let data = Data("SNAPSHOT-ENOTSUP-SAME".utf8)
        let snapshotURL = try writeSnapshot("snap-enotsup-same", data: data)
        let targetURL = tempDir.appendingPathComponent("targets/restored.txt")
        let targetURI = FileURI.fileURL(targetURL)

        try await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, ENOTSUP) }) {
            try await store.restoreLocalSnapshot(snapshotPath: "snap-enotsup-same", to: targetURI)
        }

        #expect(try Data(contentsOf: targetURL) == data)
        #expect(!FileManager.default.fileExists(atPath: snapshotURL.path))
        #expect(tempLeftovers(in: targetURL.deletingLastPathComponent()).isEmpty)
    }

    @Test("ENOTSUP: cross-volume regular-file snapshot restore succeeds via linkat+unlink and cleans its temp")
    func crossVolumeRestoreUnderENOTSUP() async throws {
        let tempDevice = try #require(deviceID(tempDir))
        try ensureScratch()
        let repoDevice = try #require(deviceID(repoScratch))
        try #require(tempDevice != repoDevice, "test requires temp and repo checkout on different volumes")

        let store = makeStore()
        let data = Data("SNAPSHOT-ENOTSUP-CROSS".utf8)
        let snapshotURL = try writeSnapshot("snap-enotsup-cross", data: data)
        let targetURL = repoScratch.appendingPathComponent("targets/restored.txt")
        let targetURI = FileURI.fileURL(targetURL)

        try await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, ENOTSUP) }) {
            try await store.restoreLocalSnapshot(snapshotPath: "snap-enotsup-cross", to: targetURI)
        }

        #expect(try Data(contentsOf: targetURL) == data)
        #expect(!FileManager.default.fileExists(atPath: snapshotURL.path))
        #expect(tempLeftovers(in: targetURL.deletingLastPathComponent()).isEmpty)
    }

    // MARK: Unsupported exclusive commit must refuse and preserve everything

    @Test("Unavailable exclusive commit: same-volume restore refuses, preserves snapshot/target, and retries cleanly")
    func sameVolumeRestoreRefusedWhenExclusiveCommitUnavailable() async throws {
        let store = makeStore()
        let data = Data("SNAPSHOT-REFUSED".utf8)
        let snapshotURL = try writeSnapshot("snap-refused", data: data)
        let targetURL = tempDir.appendingPathComponent("targets/refused-same/restored.txt")
        let targetURI = FileURI.fileURL(targetURL)
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let targetParentBefore = try FileManager.default.contentsOfDirectory(atPath: targetURL.deletingLastPathComponent().path)

        let failure = await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, EIO) }) {
            await captureVFSError {
                try await store.restoreLocalSnapshot(snapshotPath: "snap-refused", to: targetURI)
            }
        }

        let error = try #require(failure)
        guard case .unsupportedOperation(let message) = error else {
            Issue.record("Expected unsupportedOperation, got \(error)")
            return
        }
        #expect(message.contains("RENAME_EXCL"))
        #expect(message.contains("已保留快照"))
        #expect(message.contains("目标不变"))
        // Snapshot intact; no target created; no debris in target directory.
        #expect(try Data(contentsOf: snapshotURL) == data)
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: targetURL.deletingLastPathComponent().path) == targetParentBefore)

        // Once the exclusive primitive is available again, the same snapshot restores cleanly.
        try await store.restoreLocalSnapshot(snapshotPath: "snap-refused", to: targetURI)
        #expect(try Data(contentsOf: targetURL) == data)
        #expect(!FileManager.default.fileExists(atPath: snapshotURL.path))
    }

    @Test("Unavailable exclusive commit: cross-volume restore cleans only its temp and preserves snapshot/target")
    func crossVolumeRestoreRefusedCleansTempAndPreservesSnapshot() async throws {
        let tempDevice = try #require(deviceID(tempDir))
        try ensureScratch()
        let repoDevice = try #require(deviceID(repoScratch))
        try #require(tempDevice != repoDevice, "test requires temp and repo checkout on different volumes")

        let store = makeStore()
        let data = Data("SNAPSHOT-REFUSED-CROSS".utf8)
        let snapshotURL = try writeSnapshot("snap-refused-cross", data: data)
        let targetURL = repoScratch.appendingPathComponent("targets/refused-cross/restored.txt")
        let targetParent = targetURL.deletingLastPathComponent()
        let targetURI = FileURI.fileURL(targetURL)

        let failure = await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, EIO) }) {
            await captureVFSError {
                try await store.restoreLocalSnapshot(snapshotPath: "snap-refused-cross", to: targetURI)
            }
        }

        let error = try #require(failure)
        guard case .unsupportedOperation(let message) = error else {
            Issue.record("Expected unsupportedOperation, got \(error)")
            return
        }
        #expect(message.contains("RENAME_EXCL"))
        #expect(message.contains("已清理暂存"))
        #expect(message.contains("保留快照与目标"))
        // Snapshot untouched, target absent, our temp removed, nothing else left in the parent.
        #expect(try Data(contentsOf: snapshotURL) == data)
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        #expect(tempLeftovers(in: targetParent).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: targetParent.path).isEmpty)

        // Retry with the real exclusive primitive restores the snapshot and removes it.
        try await store.restoreLocalSnapshot(snapshotPath: "snap-refused-cross", to: targetURI)
        #expect(try Data(contentsOf: targetURL) == data)
        #expect(!FileManager.default.fileExists(atPath: snapshotURL.path))
        #expect(tempLeftovers(in: targetParent).isEmpty)
    }

    // MARK: Directory refusal (no moveItem degradation)

    @Test("Directory snapshot is refused without touching the snapshot or target")
    func directorySnapshotRefused() async throws {
        let store = makeStore()
        try FileManager.default.createDirectory(at: snapshotBase, withIntermediateDirectories: true)
        let snapshotDir = snapshotBase.appendingPathComponent("snap-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try Data("KEEP-SNAPSHOT".utf8).write(to: snapshotDir.appendingPathComponent("child.txt"))
        let targetURL = tempDir.appendingPathComponent("targets/dir-snapshot-target")
        let targetURI = FileURI.fileURL(targetURL)

        let failure = await ExclusiveRename.$renameExclusiveOverride.withValue({ _, _, _ in (-1, ENOTSUP) }) {
            await captureVFSError {
                try await store.restoreLocalSnapshot(snapshotPath: "snap-dir", to: targetURI)
            }
        }

        let error = try #require(failure)
        if case .unsupportedOperation(let message) = error {
            #expect(message.contains("目录"))
            #expect(message.contains("保留快照与目标"))
        } else {
            Issue.record("Expected unsupportedOperation for a directory snapshot, got \(error)")
        }
        #expect(FileManager.default.fileExists(atPath: snapshotDir.path))
        #expect(try Data(contentsOf: snapshotDir.appendingPathComponent("child.txt")) == Data("KEEP-SNAPSHOT".utf8))
        #expect(!FileManager.default.fileExists(atPath: targetURL.path))
        #expect(tempLeftovers(in: targetURL.deletingLastPathComponent()).isEmpty)
    }

    @Test("A directory occupying the target is refused and preserves both the snapshot and the directory")
    func occupiedDirectoryTargetRefused() async throws {
        let store = makeStore()
        let data = Data("SNAPSHOT-FOR-OCCUPIED-TARGET".utf8)
        let snapshotURL = try writeSnapshot("snap-occupied-dir", data: data)
        let targetURL = tempDir.appendingPathComponent("targets/occupied-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
        try Data("KEEP-TARGET-DIR".utf8).write(to: targetURL.appendingPathComponent("existing.txt"))
        let targetURI = FileURI.fileURL(targetURL)

        let failure = await captureError {
            try await store.restoreLocalSnapshot(snapshotPath: "snap-occupied-dir", to: targetURI)
        }
        let error = try #require(failure)
        if case TransferError.destinationAlreadyExists = error {
            // Expected: existing target (directory) wins; snapshot kept for retry.
        } else {
            Issue.record("Expected destinationAlreadyExists for a directory target, got \(error)")
        }
        #expect(try Data(contentsOf: snapshotURL) == data)
        #expect(try Data(contentsOf: targetURL.appendingPathComponent("existing.txt")) == Data("KEEP-TARGET-DIR".utf8))
        #expect(tempLeftovers(in: targetURL.deletingLastPathComponent()).isEmpty)
    }

    // MARK: R4-03: cross-volume quarantine snapshot safety

    @Test("R4-03: replacing currentURL with a new file while the quarantined original is copied preserves the replacement")
    func snapshotDuringCopyPreservesReplacementFile() async throws {
        let tempDevice = try #require(deviceID(tempDir))
        try ensureScratch()
        let repoDevice = try #require(deviceID(repoScratch))
        try #require(tempDevice != repoDevice, "test requires temp and repo checkout on different volumes")

        let store = makeStore()
        let data = Data("ORIGINAL-CONTENT".utf8)
        let replacement = Data("REPLACEMENT-CONTENT".utf8)
        let sourceDir = repoScratch.appendingPathComponent("sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("target.txt")
        try data.write(to: sourceURL)
        let token = try localIdentityToken(sourceURL)
        store.duringSnapshotCopyTestHook = { currentURL, _ in
            try? FileManager.default.removeItem(at: currentURL)
            try? replacement.write(to: currentURL)
        }

        let snapshotPath = try await store.snapshotLocalFile(
            currentURL: sourceURL,
            uri: FileURI.fileURL(sourceURL),
            expectedIdentityToken: token
        )

        // Snapshot holds the original; the concurrently created replacement at currentURL is intact.
        #expect(try Data(contentsOf: store.resolveURL(for: snapshotPath)) == data)
        #expect(try Data(contentsOf: sourceURL) == replacement)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sourceDir.path) == ["target.txt"])
    }

    @Test("R4-03: replacing currentURL with a non-empty directory during copy preserves the directory and its child")
    func snapshotDuringCopyPreservesReplacementDirectory() async throws {
        let tempDevice = try #require(deviceID(tempDir))
        try ensureScratch()
        let repoDevice = try #require(deviceID(repoScratch))
        try #require(tempDevice != repoDevice, "test requires temp and repo checkout on different volumes")

        let store = makeStore()
        let data = Data("ORIGINAL-DIR-CASE".utf8)
        let sourceDir = repoScratch.appendingPathComponent("sources-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("target.txt")
        try data.write(to: sourceURL)
        let token = try localIdentityToken(sourceURL)
        store.duringSnapshotCopyTestHook = { currentURL, _ in
            try? FileManager.default.createDirectory(at: currentURL, withIntermediateDirectories: true)
            try? Data("KEEP-CHILD".utf8).write(to: currentURL.appendingPathComponent("child.txt"))
        }

        let snapshotPath = try await store.snapshotLocalFile(
            currentURL: sourceURL,
            uri: FileURI.fileURL(sourceURL),
            expectedIdentityToken: token
        )

        #expect(try Data(contentsOf: store.resolveURL(for: snapshotPath)) == data)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir))
        #expect(isDir.boolValue)
        #expect(try Data(contentsOf: sourceURL.appendingPathComponent("child.txt")) == Data("KEEP-CHILD".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: sourceDir.path) == ["target.txt"])
    }

    @Test("R4-03: replacing currentURL before quarantine is detected and the replacement is moved back untouched")
    func snapshotBeforeQuarantineReplacementRestored() async throws {
        let tempDevice = try #require(deviceID(tempDir))
        try ensureScratch()
        let repoDevice = try #require(deviceID(repoScratch))
        try #require(tempDevice != repoDevice, "test requires temp and repo checkout on different volumes")

        // New file replacement.
        do {
            let store = makeStore()
            let sourceDir = repoScratch.appendingPathComponent("before-file", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
            let sourceURL = sourceDir.appendingPathComponent("target.txt")
            try Data("ORIGINAL".utf8).write(to: sourceURL)
            let token = try localIdentityToken(sourceURL)
            store.beforeQuarantineTestHook = { currentURL in
                try? FileManager.default.removeItem(at: currentURL)
                try? Data("RACING-REPLACEMENT".utf8).write(to: currentURL)
            }
            let failure = await captureError {
                _ = try await store.snapshotLocalFile(
                    currentURL: sourceURL,
                    uri: FileURI.fileURL(sourceURL),
                    expectedIdentityToken: token
                )
            }
            _ = try #require(failure)
            #expect(try Data(contentsOf: sourceURL) == Data("RACING-REPLACEMENT".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: sourceDir.path) == ["target.txt"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: snapshotBase.path).isEmpty)
        }

        // Directory replacement.
        do {
            let store = makeStore()
            let sourceDir = repoScratch.appendingPathComponent("before-dir", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
            let sourceURL = sourceDir.appendingPathComponent("target.txt")
            try Data("ORIGINAL".utf8).write(to: sourceURL)
            let token = try localIdentityToken(sourceURL)
            store.beforeQuarantineTestHook = { currentURL in
                try? FileManager.default.removeItem(at: currentURL)
                try? FileManager.default.createDirectory(at: currentURL, withIntermediateDirectories: true)
                try? Data("KEEP-RACING-DIR".utf8).write(to: currentURL.appendingPathComponent("child.txt"))
            }
            let failure = await captureError {
                _ = try await store.snapshotLocalFile(
                    currentURL: sourceURL,
                    uri: FileURI.fileURL(sourceURL),
                    expectedIdentityToken: token
                )
            }
            _ = try #require(failure)
            #expect(try Data(contentsOf: sourceURL.appendingPathComponent("child.txt")) == Data("KEEP-RACING-DIR".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: sourceDir.path) == ["target.txt"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: snapshotBase.path).isEmpty)
        }
    }

    @Test("R4-03: a stale expected identity or a directory source is refused before any snapshot/removal")
    func snapshotRejectsIdentityMismatchAndDirectory() async throws {
        let store = makeStore()
        let sourceDir = tempDir.appendingPathComponent("reject-sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("target.txt")
        try Data("ORIGINAL".utf8).write(to: sourceURL)

        // Wrong expected token: refuse, file untouched, no snapshot.
        let failure = await captureError {
            _ = try await store.snapshotLocalFile(
                currentURL: sourceURL,
                uri: FileURI.fileURL(sourceURL),
                expectedIdentityToken: "local:0:0:0"
            )
        }
        let error = try #require(failure)
        if case TransferError.undoConflict = error {
            // expected
        } else {
            Issue.record("Expected undoConflict for identity mismatch, got \(error)")
        }
        #expect(try Data(contentsOf: sourceURL) == Data("ORIGINAL".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: snapshotBase.path).isEmpty)

        // Directory source: refuse without moving/deleting it.
        let dirURL = sourceDir.appendingPathComponent("was-directory")
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try Data("CHILD".utf8).write(to: dirURL.appendingPathComponent("child.txt"))
        let dirFailure = await captureError {
            _ = try await store.snapshotLocalFile(currentURL: dirURL, uri: FileURI.fileURL(dirURL))
        }
        _ = try #require(dirFailure)
        #expect(try Data(contentsOf: dirURL.appendingPathComponent("child.txt")) == Data("CHILD".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: snapshotBase.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sourceDir.path).sorted() == ["target.txt", "was-directory"])
    }

    // MARK: R5-03: open writer handle appending during cross-volume snapshot

    @Test("R5-03: an open writer appending during snapshot copy is detected; snapshot discarded and file restored with appended bytes")
    func snapshotDetectsAppendAndRestoresWhenCurrentURLFree() async throws {
        let tempDevice = try #require(deviceID(tempDir))
        try ensureScratch()
        let repoDevice = try #require(deviceID(repoScratch))
        try #require(tempDevice != repoDevice, "test requires temp and repo checkout on different volumes")

        let store = makeStore()
        let original = Data("ORIGINAL-BEFORE-APPEND".utf8)
        let appended = Data("APPENDED-VIA-OPEN-FD".utf8)
        let sourceDir = repoScratch.appendingPathComponent("append-free", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("target.txt")
        try original.write(to: sourceURL)
        let token = try localIdentityToken(sourceURL)

        // Keep a writable descriptor open across the rename to the quarantine path (same inode).
        let fd = Darwin.open(sourceURL.path, O_WRONLY | O_APPEND)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        store.duringSnapshotCopyTestHook = { _, _ in
            appended.withUnsafeBytes { raw in
                _ = Darwin.write(fd, raw.baseAddress, raw.count)
            }
        }

        let failure = await captureError {
            _ = try await store.snapshotLocalFile(
                currentURL: sourceURL,
                uri: FileURI.fileURL(sourceURL),
                expectedIdentityToken: token
            )
        }
        let error = try #require(failure)
        if case TransferError.undoConflict(let message) = error {
            #expect(message.contains("追加或修改"))
        } else {
            Issue.record("Expected undoConflict after append during snapshot, got \(error)")
        }
        // Appended data is 100% retained at the original path; stale snapshot and quarantine gone.
        #expect(try Data(contentsOf: sourceURL) == original + appended)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sourceDir.path) == ["target.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: snapshotBase.path).isEmpty)
    }

    @Test("R5-03: appended quarantine file is kept with full path reported when currentURL is occupied")
    func snapshotDetectsAppendAndKeepsQuarantineWhenCurrentURLOccupied() async throws {
        let tempDevice = try #require(deviceID(tempDir))
        try ensureScratch()
        let repoDevice = try #require(deviceID(repoScratch))
        try #require(tempDevice != repoDevice, "test requires temp and repo checkout on different volumes")

        let store = makeStore()
        let original = Data("ORIGINAL-OCCUPIED-CASE".utf8)
        let appended = Data("APPENDED-OCCUPIED-CASE".utf8)
        let replacement = Data("OCCUPYING-REPLACEMENT".utf8)
        let sourceDir = repoScratch.appendingPathComponent("append-occupied", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("target.txt")
        try original.write(to: sourceURL)
        let token = try localIdentityToken(sourceURL)

        let fd = Darwin.open(sourceURL.path, O_WRONLY | O_APPEND)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        store.beforeQuarantineUnlinkTestHook = { currentURL, _ in
            appended.withUnsafeBytes { raw in
                _ = Darwin.write(fd, raw.baseAddress, raw.count)
            }
            try? replacement.write(to: currentURL)
        }

        let failure = await captureError {
            _ = try await store.snapshotLocalFile(
                currentURL: sourceURL,
                uri: FileURI.fileURL(sourceURL),
                expectedIdentityToken: token
            )
        }
        let error = try #require(failure)
        var quarantinePathInMessage: String?
        if case TransferError.undoConflict(let message) = error {
            #expect(message.contains("追加或修改"))
            #expect(message.contains(".folio-undo-quarantine-"))
            quarantinePathInMessage = message
        } else {
            Issue.record("Expected undoConflict after append during snapshot, got \(error)")
        }
        // The concurrent replacement at currentURL is untouched.
        #expect(try Data(contentsOf: sourceURL) == replacement)
        // The quarantine file is retained (never unlinked) and contains the appended bytes.
        let entries = try FileManager.default.contentsOfDirectory(atPath: sourceDir.path)
        let quarantineName = try #require(entries.first { $0.hasPrefix(".folio-undo-quarantine-") })
        let quarantineURL = sourceDir.appendingPathComponent(quarantineName)
        #expect(try Data(contentsOf: quarantineURL) == original + appended)
        #expect(try #require(quarantinePathInMessage).contains(quarantineURL.path))
        // Stale snapshot was discarded; appended data is not lost.
        #expect(try FileManager.default.contentsOfDirectory(atPath: snapshotBase.path).isEmpty)
    }

    // MARK: Helpers

    private func localIdentityToken(_ url: URL) throws -> String {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw VFSError.notFound(FileURI.fileURL(url))
        }
        return "local:\(st.st_dev):\(st.st_ino):\(st.st_birthtimespec.tv_sec)"
    }

    private func captureVFSError(_ operation: () async throws -> Void) async -> VFSError? {
        do {
            try await operation()
            Issue.record("Expected a VFSError but the operation succeeded")
            return nil
        } catch let error as VFSError {
            return error
        } catch {
            Issue.record("Expected a VFSError, got \(error)")
            return nil
        }
    }

    private func captureError(_ operation: () async throws -> Void) async -> Error? {
        do {
            try await operation()
            Issue.record("Expected an error but the operation succeeded")
            return nil
        } catch {
            return error
        }
    }
}

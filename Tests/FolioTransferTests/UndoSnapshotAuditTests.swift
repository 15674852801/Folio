import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

/// Item 4 (P0-06): undoing "create file" must never lose later edits. The current version of the
/// file is snapshotted on disk (local same-volume move or verified stream copy; remote streamed
/// snapshot) and redo restores from that snapshot. These tests exercise the 21 MiB local case,
/// remote streaming, failure paths and snapshot cleanup.
@Suite("UndoSnapshotAudit")
@MainActor
final class UndoSnapshotAuditTests {
    private let tempDir: URL
    private let snapshotBase: URL

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioUndoSnapshotAudit-\(UUID().uuidString)", isDirectory: true)
        self.tempDir = root
        self.snapshotBase = root.appendingPathComponent("undo-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private func localURL(_ relative: String) -> URL {
        tempDir.appendingPathComponent(relative)
    }

    private func localURI(_ relative: String) -> FileURI {
        FileURI.fileURL(localURL(relative))
    }

    private func mockURI(_ host: String, _ path: String) -> FileURI {
        FileURI.remote(scheme: .sftp, host: host, path: path)
    }

    private func makeLocalRouter() -> VFSRouter {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return router
    }

    private func makeRemoteRouter() -> (VFSRouter, AuditRemoteProvider) {
        let provider = AuditRemoteProvider(scheme: .sftp)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)
        return (router, provider)
    }

    private func makeManager(
        router: VFSRouter,
        maxHistoryCount: Int = 100
    ) -> UndoTransactionManager {
        UndoTransactionManager(
            router: router,
            maxHistoryCount: maxHistoryCount,
            snapshotStore: UndoSnapshotStore(baseDirectory: snapshotBase)
        )
    }

    private func snapshotFiles() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: snapshotBase.path) else { return [] }
        return names.sorted()
    }

    private func snapshotURL(for transaction: UndoTransaction?) -> URL? {
        let snapshotPath: String?
        switch transaction?.operation {
        case .createFileSnapshot(_, let path), .createFileSnapshotTracked(_, let path, _):
            snapshotPath = path
        default:
            snapshotPath = nil
        }
        guard let snapshotPath else { return nil }
        return UndoSnapshotStore(baseDirectory: snapshotBase).resolveURL(for: snapshotPath)
    }

    // MARK: Item 4 Tests

    @Test("Item 4: undoing a 21 MiB edited local file snapshots and redo restores identical bytes")
    func largeLocalFileUndoRedoPreservesTwentyOneMiBEdits() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let noteURI = localURI("large/note.bin")
        let noteURL = localURL("large/note.bin")

        try await manager.performCreateFile(at: noteURI)
        #expect(FileManager.default.fileExists(atPath: noteURL.path))

        // 21 MiB, well over the old 20 MiB in-memory snapshot cap.
        let payload = AuditTestSupport.deterministicData(count: 21 * 1024 * 1024, seed: 71)
        try payload.write(to: noteURL)
        let expectedHash = AuditTestSupport.sha256Hex(payload)

        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: noteURL.path))
        // The snapshot must live on disk (managed store) and match the current bytes.
        let snapshotsAfterUndo = snapshotFiles()
        #expect(snapshotsAfterUndo.count == 1)
        let storedSnapshotURL = try #require(snapshotURL(for: manager.redoStack.last))
        #expect(FileManager.default.fileExists(atPath: storedSnapshotURL.path))
        #expect(try AuditTestSupport.sha256Hex(of: storedSnapshotURL) == expectedHash)

        _ = try await manager.redo()
        #expect(FileManager.default.fileExists(atPath: noteURL.path))
        #expect(try AuditTestSupport.sha256Hex(of: noteURL) == expectedHash)
        // Snapshot is discarded only after the verified restore.
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)

        // A second edit/undo/redo cycle uses a fresh snapshot and never restores stale bytes.
        let secondEdit = Data("SECOND-EDIT-SMALL".utf8)
        try secondEdit.write(to: noteURL)
        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: noteURL.path))
        #expect(snapshotFiles().count == 1)
        _ = try await manager.redo()
        #expect(try Data(contentsOf: noteURL) == secondEdit)
        #expect(snapshotFiles().isEmpty)
    }

    @Test("Item 4: remote edited file undo snapshots via stream and redo restores identical bytes")
    func remoteFileUndoRedoSnapshotsViaStream() async throws {
        let (router, remote) = makeRemoteRouter()
        remote.seedDirectory(host: "mock", path: "/docs")
        let manager = makeManager(router: router)
        let noteURI = mockURI("mock", "/docs/note.md")

        try await manager.performCreateFile(at: noteURI, contents: Data("initial".utf8))
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == Data("initial".utf8))

        // 300 KiB forces the snapshot/restore loops through multiple chunks.
        let edited = AuditTestSupport.deterministicData(count: 300 * 1024, seed: 73)
        remote.seedFile(host: "mock", path: "/docs/note.md", data: edited)

        _ = try await manager.undo()
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(snapshotFiles().count == 1)
        let storedSnapshotURL = try #require(snapshotURL(for: manager.redoStack.last))
        #expect(try AuditTestSupport.sha256Hex(of: storedSnapshotURL) == AuditTestSupport.sha256Hex(edited))

        _ = try await manager.redo()
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == edited)
        #expect(snapshotFiles().isEmpty)
    }

    @Test("Item 4: remote open-read failure during undo leaves the remote file untouched")
    func remoteOpenFailureDuringUndoLeavesRemoteFileUntouched() async throws {
        let (router, remote) = makeRemoteRouter()
        remote.seedDirectory(host: "mock", path: "/docs")
        let manager = makeManager(router: router)
        let noteURI = mockURI("mock", "/docs/note.md")
        try await manager.performCreateFile(at: noteURI, contents: Data("initial".utf8))
        let edited = AuditTestSupport.deterministicData(count: 8 * 1024, seed: 75)
        remote.seedFile(host: "mock", path: "/docs/note.md", data: edited)

        remote.failOpenRead(host: "mock", path: "/docs/note.md", error: .remoteError("injected read failure"))
        do {
            _ = try await manager.undo()
            Issue.record("Expected undo to fail when the remote snapshot read fails")
        } catch {
            // Expected.
        }
        // The remote file is still present with its current content; no snapshot leaked.
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == edited)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)

        // Retrying after the transient failure succeeds and still preserves the edits.
        remote.clearOpenReadFailure(host: "mock", path: "/docs/note.md")
        _ = try await manager.undo()
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(snapshotFiles().count == 1)
        _ = try await manager.redo()
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == edited)
        #expect(snapshotFiles().isEmpty)
    }

    @Test("Item 4: remote mid-read failure during undo leaves the remote file untouched")
    func remoteMidReadFailureDuringUndoLeavesRemoteFileUntouched() async throws {
        let (router, remote) = makeRemoteRouter()
        remote.seedDirectory(host: "mock", path: "/docs")
        let manager = makeManager(router: router)
        let noteURI = mockURI("mock", "/docs/note.md")
        try await manager.performCreateFile(at: noteURI, contents: Data("initial".utf8))
        let edited = AuditTestSupport.deterministicData(count: 4 * 1024, seed: 77)
        remote.seedFile(host: "mock", path: "/docs/note.md", data: edited)
        remote.setReadConfig(
            host: "mock",
            path: "/docs/note.md",
            AuditReadStream.Config(throwAfterBytes: 300, error: .remoteError("injected mid-read failure"))
        )

        do {
            _ = try await manager.undo()
            Issue.record("Expected undo to fail when the remote stream breaks mid-read")
        } catch {
            // Expected.
        }
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == edited)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)

        remote.setReadConfig(host: "mock", path: "/docs/note.md", AuditReadStream.Config())
        _ = try await manager.undo()
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(snapshotFiles().count == 1)
    }

    @Test("Item 4: remote redo write failure keeps the snapshot for retry and never commits partial data")
    func remoteWriteFailureDuringRedoKeepsSnapshotForRetry() async throws {
        let (router, remote) = makeRemoteRouter()
        remote.seedDirectory(host: "mock", path: "/docs")
        let manager = makeManager(router: router)
        let noteURI = mockURI("mock", "/docs/note.md")
        try await manager.performCreateFile(at: noteURI, contents: Data("initial".utf8))
        // 300 KiB spans multiple snapshot chunks so the injected second-chunk write failure fires.
        let edited = AuditTestSupport.deterministicData(count: 300 * 1024, seed: 79)
        remote.seedFile(host: "mock", path: "/docs/note.md", data: edited)

        _ = try await manager.undo()
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        #expect(snapshotFiles().count == 1)

        remote.setWriteConfig(
            host: "mock",
            path: "/docs/note.md",
            AuditWriteStream.Config(writeFailureAtChunk: 2, error: .remoteError("injected redo write failure"))
        )
        do {
            _ = try await manager.redo()
            Issue.record("Expected redo to fail when the snapshot write breaks")
        } catch {
            // Expected.
        }
        // Snapshot kept, transaction still on the redo stack, nothing committed remotely.
        #expect(snapshotFiles().count == 1)
        #expect(manager.redoStack.count == 1)
        #expect(manager.undoStack.isEmpty)
        #expect(!remote.hasNode(host: "mock", path: "/docs/note.md"))
        let writers = remote.writeStreams(forPathContaining: "mock|/docs/note.md")
        // First writer was performCreateFile (committed); second is the failed redo write.
        #expect(writers.count == 2)
        #expect(writers.last?.closeCalls == 0)
        #expect(writers.last?.abortCalls == 1)
        #expect(writers.last?.committed == false)

        // Retry succeeds and only then discards the snapshot.
        remote.setWriteConfig(host: "mock", path: "/docs/note.md", AuditWriteStream.Config())
        _ = try await manager.redo()
        #expect(remote.fileData(host: "mock", path: "/docs/note.md") == edited)
        #expect(snapshotFiles().isEmpty)
        #expect(manager.redoStack.isEmpty)
        #expect(manager.undoStack.count == 1)
        let retriedWriters = remote.writeStreams(forPathContaining: "mock|/docs/note.md")
        #expect(retriedWriters.count == 3)
        #expect(retriedWriters.last?.closeCalls == 1)
        #expect(retriedWriters.last?.abortCalls == 0)
        #expect(retriedWriters.last?.committed == true)
    }

    @Test("Item 4: undo refuses when the created file was replaced by a directory")
    func undoRefusesWhenTargetReplacedByDirectory() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let noteURI = localURI("type-change/item.txt")
        let noteURL = localURL("type-change/item.txt")
        try await manager.performCreateFile(at: noteURI)
        try Data("CREATED".utf8).write(to: noteURL)

        // Replace the file with a directory containing data.
        try FileManager.default.removeItem(at: noteURL)
        try FileManager.default.createDirectory(at: noteURL, withIntermediateDirectories: true)
        let childURL = noteURL.appendingPathComponent("child.txt")
        try Data("CHILD-DATA".utf8).write(to: childURL)

        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when the target is now a directory")
        } catch let error as TransferError {
            if case .undoConflict = error {
                // Expected.
            } else {
                Issue.record("Unexpected TransferError: \(error)")
            }
        }
        // Directory and its child are completely untouched; nothing was snapshotted.
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: noteURL.path, isDirectory: &isDir))
        #expect(isDir.boolValue)
        #expect(try Data(contentsOf: childURL) == Data("CHILD-DATA".utf8))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("Item 4: undo refuses when the created file was replaced by a symlink")
    func undoRefusesWhenTargetReplacedBySymlink() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let noteURI = localURI("type-change/link.txt")
        let noteURL = localURL("type-change/link.txt")
        let realURL = localURL("type-change/real.txt")
        try FileManager.default.createDirectory(
            at: realURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("REAL".utf8).write(to: realURL)
        try await manager.performCreateFile(at: noteURI)
        try Data("CREATED".utf8).write(to: noteURL)

        try FileManager.default.removeItem(at: noteURL)
        try FileManager.default.createSymbolicLink(atPath: noteURL.path, withDestinationPath: "real.txt")

        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when the target is now a symlink")
        } catch let error as TransferError {
            if case .undoConflict = error {
                // Expected.
            } else {
                Issue.record("Unexpected TransferError: \(error)")
            }
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: noteURL.path)
        #expect(attrs[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: noteURL.path) == "real.txt")
        #expect(try Data(contentsOf: realURL) == Data("REAL".utf8))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("Item 4: undo refuses when the created file is already gone")
    func undoRefusesWhenTargetMissing() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router)
        let noteURI = localURI("type-change/missing.txt")
        try await manager.performCreateFile(at: noteURI)
        try FileManager.default.removeItem(at: localURL("type-change/missing.txt"))

        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when the target is missing")
        } catch let error as TransferError {
            if case .undoConflict = error {
                // Expected.
            } else {
                Issue.record("Unexpected TransferError: \(error)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: localURL("type-change/missing.txt").path))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.undoStack.count == 1)
        #expect(manager.redoStack.isEmpty)
    }

    @Test("Item 4: snapshots are discarded on redo, redo-stack clear, history eviction and clearHistory")
    func snapshotsAreDiscardedWhenNoLongerNeeded() async throws {
        let router = makeLocalRouter()
        let manager = makeManager(router: router, maxHistoryCount: 2)
        let noteURI = localURI("lifecycle/note.bin")
        let noteURL = localURL("lifecycle/note.bin")
        try await manager.performCreateFile(at: noteURI)
        try Data("EDITED".utf8).write(to: noteURL)

        _ = try await manager.undo()
        #expect(snapshotFiles().count == 1)
        _ = try await manager.redo()
        #expect(snapshotFiles().isEmpty)

        // Undo again -> a snapshot is needed for redo...
        _ = try await manager.undo()
        #expect(snapshotFiles().count == 1)
        // ...but recording a new operation clears the redo stack and must discard it.
        try await manager.performCreateFile(at: localURI("lifecycle/other.bin"))
        #expect(snapshotFiles().isEmpty)
        #expect(manager.redoStack.isEmpty)
        // The undone note transaction left the undo stack; only the new operation remains.
        #expect(manager.undoStack.count == 1)

        // History cap eviction discards the evicted transaction's snapshot.
        let store = UndoSnapshotStore(baseDirectory: snapshotBase)
        try FileManager.default.createDirectory(at: snapshotBase, withIntermediateDirectories: true)
        try Data("snap".utf8).write(to: store.resolveURL(for: "snap-a"))
        try Data("snap".utf8).write(to: store.resolveURL(for: "snap-b"))
        let evicting = UndoTransactionManager(router: router, maxHistoryCount: 1, snapshotStore: store)
        evicting.record(.createFileSnapshot(uri: localURI("lifecycle/a.txt"), snapshotPath: "snap-a"))
        #expect(FileManager.default.fileExists(atPath: store.resolveURL(for: "snap-a").path))
        evicting.record(.createFileSnapshot(uri: localURI("lifecycle/b.txt"), snapshotPath: "snap-b"))
        #expect(!FileManager.default.fileExists(atPath: store.resolveURL(for: "snap-a").path))
        #expect(FileManager.default.fileExists(atPath: store.resolveURL(for: "snap-b").path))

        // clearHistory discards snapshots still referenced by the stacks.
        evicting.clearHistory()
        #expect(!FileManager.default.fileExists(atPath: store.resolveURL(for: "snap-b").path))
        #expect(evicting.undoStack.isEmpty)
        #expect(evicting.redoStack.isEmpty)
    }

    @Test("Item 4: createFileSnapshot and legacy createFile operations remain Codable")
    func createFileSnapshotOperationIsCodable() throws {
        let snapshotOp = UndoOperation.createFileSnapshot(
            uri: localURI("codec/note2.txt"),
            snapshotPath: "snap-123"
        )
        let legacyOp = UndoOperation.createFile(
            uri: localURI("codec/note.txt"),
            contents: Data("legacy-bytes".utf8)
        )
        let transactions = [
            UndoTransaction(title: "snapshot", operation: snapshotOp),
            UndoTransaction(title: "legacy", operation: legacyOp)
        ]
        let encoded = try JSONEncoder().encode(transactions)
        let decoded = try JSONDecoder().decode([UndoTransaction].self, from: encoded)
        #expect(decoded.count == 2)
        #expect(decoded[0].operation == snapshotOp)
        #expect(decoded[1].operation == legacyOp)
    }
}

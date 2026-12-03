import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

@Suite("UndoTransactionManager")
@MainActor
final class UndoTransactionManagerTests {
    private let tempDir: URL

    init() throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioUndoTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func uri(_ relative: String) -> FileURI {
        FileURI.fileURL(tempDir.appendingPathComponent(relative))
    }

    @Test("Rename supports full Undo and Redo")
    func renameUndoRedo() async throws {
        let manager = UndoTransactionManager(router: .shared)
        let original = uri("draft.txt")
        let renamed = uri("final.txt")
        try Data("hello".utf8).write(to: try #require(original.localFileURL))

        try await manager.performRename(from: original, to: renamed)
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        #expect(manager.canUndo)
        #expect(!manager.canRedo)
        #expect(manager.undoActionTitle != nil)

        _ = try await manager.undo()
        #expect(FileManager.default.fileExists(atPath: original.path))
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
        #expect(!manager.canUndo)
        #expect(manager.canRedo)

        _ = try await manager.redo()
        #expect(!FileManager.default.fileExists(atPath: original.path))
        #expect(FileManager.default.fileExists(atPath: renamed.path))
    }

    @Test("Move across directories supports Undo and Redo")
    func moveUndoRedoAcrossDirectories() async throws {
        let manager = UndoTransactionManager(router: .shared)
        let srcDir = tempDir.appendingPathComponent("src", isDirectory: true)
        let dstDir = tempDir.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstDir, withIntermediateDirectories: true)

        let srcFile = FileURI.fileURL(srcDir.appendingPathComponent("data.json"))
        let dstFile = FileURI.fileURL(dstDir.appendingPathComponent("data.json"))
        try Data("{\"ok\":true}".utf8).write(to: try #require(srcFile.localFileURL))

        try await manager.performMove(pairs: [RenamePair(from: srcFile, to: dstFile)])
        #expect(!FileManager.default.fileExists(atPath: srcFile.path))
        #expect(FileManager.default.fileExists(atPath: dstFile.path))

        _ = try await manager.undo()
        #expect(FileManager.default.fileExists(atPath: srcFile.path))
        #expect(!FileManager.default.fileExists(atPath: dstFile.path))

        _ = try await manager.redo()
        #expect(!FileManager.default.fileExists(atPath: srcFile.path))
        #expect(FileManager.default.fileExists(atPath: dstFile.path))
    }

    @Test("Create file Undo and Redo preserve edited contents")
    func createFileUndoRedoPreservesEditedContents() async throws {
        let manager = UndoTransactionManager(router: .shared)
        let noteURI = uri("note.md")
        let noteURL = try #require(noteURI.localFileURL)

        try await manager.performCreateFile(at: noteURI, contents: Data("# Initial".utf8))
        #expect(FileManager.default.fileExists(atPath: noteURI.path))

        try Data("# Edited Content".utf8).write(to: noteURL)

        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: noteURI.path))

        _ = try await manager.redo()
        #expect(FileManager.default.fileExists(atPath: noteURI.path))
        #expect(try String(contentsOf: noteURL, encoding: .utf8) == "# Edited Content")
    }

    @Test("Create folder Undo safely refuses when folder is non-empty")
    func createFolderUndoRefusesWhenNonEmpty() async throws {
        let manager = UndoTransactionManager(router: .shared)
        let folderURI = uri("Projects")
        let folderURL = try #require(folderURI.localFileURL)

        try await manager.performCreateDirectory(at: folderURI)
        #expect(FileManager.default.fileExists(atPath: folderURI.path))

        let childURL = folderURL.appendingPathComponent("child.txt")
        try Data("keep".utf8).write(to: childURL)

        do {
            _ = try await manager.undo()
            Issue.record("Expected undoConflict when folder is non-empty")
        } catch let err as TransferError {
            if case .undoConflict = err {
                #expect(manager.canUndo)
            } else {
                Issue.record("Unexpected TransferError: \(err)")
            }
        }

        try FileManager.default.removeItem(at: childURL)
        _ = try await manager.undo()
        #expect(!FileManager.default.fileExists(atPath: folderURI.path))

        _ = try await manager.redo()
        #expect(FileManager.default.fileExists(atPath: folderURI.path))
    }

    @Test("Move to Trash supports full Undo recovery and Redo")
    func moveToTrashUndoAndRedo() async throws {
        let manager = UndoTransactionManager(router: .shared)
        let targetURI = uri("trash-test-\(UUID().uuidString.prefix(6)).txt")
        let targetURL = try #require(targetURI.localFileURL)
        let payload = "precious-data"
        try Data(payload.utf8).write(to: targetURL)

        var cleanupTrashURLs: [URL] = []
        defer {
            for u in cleanupTrashURLs {
                try? FileManager.default.removeItem(at: u)
            }
        }

        let records = try await manager.performTrash(uris: [targetURI])
        #expect(records.count == 1)
        let trashedURI = records[0].trashedURI
        if let trashedURL = trashedURI.localFileURL {
            cleanupTrashURLs.append(trashedURL)
        }

        #expect(!FileManager.default.fileExists(atPath: targetURI.path))
        #expect(FileManager.default.fileExists(atPath: trashedURI.path))

        // Undo restores the file from Trash to original location!
        _ = try await manager.undo()
        #expect(FileManager.default.fileExists(atPath: targetURI.path))
        #expect(try String(contentsOf: targetURL, encoding: .utf8) == payload)

        // Redo moves it back to Trash with a fresh recovery URI.
        let redone = try await manager.redo()
        #expect(!FileManager.default.fileExists(atPath: targetURI.path))
        if case .moveToTrash(let updatedRecords) = redone?.operation,
           let newTrashURL = updatedRecords.first?.trashedURI.localFileURL {
            cleanupTrashURLs.append(newTrashURL)
            #expect(FileManager.default.fileExists(atPath: newTrashURL.path))
        } else {
            Issue.record("Expected updated moveToTrash records on redo")
        }
    }

    @Test("History cap and recording new operations clear redo stack")
    func maxHistoryLimitAndNewRecordClearsRedo() async throws {
        let manager = UndoTransactionManager(router: .shared, maxHistoryCount: 2)
        try await manager.performCreateFile(at: uri("f1.txt"))
        try await manager.performCreateFile(at: uri("f2.txt"))
        try await manager.performCreateFile(at: uri("f3.txt"))

        #expect(manager.undoStack.count == 2)

        _ = try await manager.undo()
        #expect(manager.canRedo)

        try await manager.performCreateFile(at: uri("f4.txt"))
        #expect(!manager.canRedo)
    }

    @Test("Detects macOS volume-without-trash errors for mounted cloud drives")
    func detectsTrashUnsupportedErrors() {
        let cocoaUnsupported = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFeatureUnsupportedError,
            userInfo: [NSLocalizedDescriptionKey: "未能将“新建文件夹”移到废纸篓，因为宗卷“115Mac”没有废纸篓。"]
        )
        #expect(UndoTransactionManager.isTrashUnsupportedError(cocoaUnsupported))

        let posixNotSup = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
        #expect(UndoTransactionManager.isTrashUnsupportedError(posixNotSup))

        let wrapped = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteUnknownError,
            userInfo: [NSUnderlyingErrorKey: posixNotSup]
        )
        #expect(UndoTransactionManager.isTrashUnsupportedError(wrapped))

        let chineseOnly = NSError(
            domain: "com.thirdparty.fuse",
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: "因为宗卷“115Mac”没有废纸篓。"]
        )
        #expect(UndoTransactionManager.isTrashUnsupportedError(chineseOnly))

        let normalError = NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError)
        #expect(!UndoTransactionManager.isTrashUnsupportedError(normalError))
    }
}

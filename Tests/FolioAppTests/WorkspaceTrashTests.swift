import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - P0-01 Regression: Workspace "move to trash" must never silently permanently delete
//
// `WorkspaceViewModel.trashItemsAsync` delegates to `TrashCoordinator`:
//   * remote VFS items -> explicit permanent-delete confirmation; decline = zero operations + NO toast;
//     confirm = permanent delete with an accurate "已永久删除" toast (never "已移至废纸篓");
//   * mixed local + remote -> confirm only remote, trash local via undo, state both in the toast;
//   * local-only -> trash with undo, no confirmation, undo hint toast;
//   * partial permanent-delete failures surface an accurate toast and reload panes.

@Suite("Workspace trash flow (P0-01)")
@MainActor
final class WorkspaceTrashTests {
    private let tempDir: URL

    init() throws {
        tempDir = try makeUniqueTempDir("WorkspaceTrashTests")
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private func makeWorkspace(router: VFSRouter) -> WorkspaceViewModel {
        WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: FileURI.fileURL(tempDir),
            scheduleBackgroundWork: false
        )
    }

    private func makeRemoteFixture(
        scheme: FileScheme = .sftp,
        paths: [String] = ["/docs/report.pdf"]
    ) -> (provider: AppTestMockProvider, router: VFSRouter, uris: [FileURI], items: [FileItem], host: String) {
        let host = "mock-\(scheme.rawValue)-\(UUID().uuidString.prefix(8))"
        let provider = AppTestMockProvider(scheme: scheme)
        var uris: [FileURI] = []
        var items: [FileItem] = []
        for path in paths {
            let uri = FileURI.remote(scheme: scheme, host: host, path: path)
            let item = FileItem(uri: uri, name: uri.lastPathComponent, kind: .regularFile, size: 7)
            provider.seedExisting(item)
            uris.append(uri)
            items.append(item)
        }
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        return (provider, router, uris, items, host)
    }

    private func makeLocalFile(_ name: String, contents: String = "local-data") throws -> (uri: FileURI, url: URL, item: FileItem) {
        let url = tempDir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        let uri = FileURI.fileURL(url)
        let item = FileItem(uri: uri, name: name, kind: .regularFile, size: Int64(contents.utf8.count))
        return (uri, url, item)
    }

    // MARK: - Remote: decline

    @Test("P0-01: declining the remote permanent-delete prompt deletes nothing and shows NO success toast")
    func remoteDeclineDoesNotDeleteOrToast() async throws {
        let fixture = makeRemoteFixture(scheme: .sftp)
        let workspace = makeWorkspace(router: fixture.router)
        let recorder = ConfirmationRecorder(shouldConfirm: false)
        workspace.confirmPermanentDeleteHandler = { uris, name in recorder.record(uris, name) }

        let outcome = await workspace.trashItemsAsync(fixture.items)

        #expect(outcome == TrashOutcome.cancelled)
        #expect(recorder.calls == [fixture.uris], "confirm must see exactly the unsupported remote item(s)")
        #expect(recorder.volumeNames.first == fixture.host)
        #expect(fixture.provider.trashCalls.isEmpty, "remote items must never call provider.trash")
        #expect(fixture.provider.deleteCalls.isEmpty, "declining must perform zero deletions")
        #expect(fixture.provider.isIntact(fixture.uris[0]))
        #expect(workspace.toastMessage == nil, "cancellation must not show a deleted / moved-to-trash toast")
        #expect(!workspace.undoManager.canUndo)
    }

    // MARK: - Remote: confirm

    @Test("P0-01: confirming permanently deletes the remote item and shows an accurate permanent-delete toast", arguments: [FileScheme.sftp, .webdav, .s3, .smb])
    func remoteConfirmDeletesWithAccurateToast(scheme: FileScheme) async throws {
        let fixture = makeRemoteFixture(scheme: scheme)
        let workspace = makeWorkspace(router: fixture.router)
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        workspace.confirmPermanentDeleteHandler = { uris, name in recorder.record(uris, name) }

        let outcome = await workspace.trashItemsAsync(fixture.items)

        #expect(recorder.calls == [fixture.uris])
        guard case .completed(let records, let permanentlyDeleted) = outcome else {
            Issue.record("Expected .completed, got \(String(describing: outcome))")
            return
        }
        #expect(records.isEmpty)
        #expect(permanentlyDeleted == 1)
        #expect(fixture.provider.trashCalls.isEmpty, "remote items must never call provider.trash")
        #expect(fixture.provider.deleteCalls == fixture.uris)
        #expect(!fixture.provider.isIntact(fixture.uris[0]))
        #expect(workspace.toastMessage == "已永久删除 1 项")
        #expect(workspace.toastMessage?.contains("废纸篓") == false, "permanent deletion must not claim it was trashed")
        #expect(!workspace.undoManager.canUndo)
    }

    // MARK: - Mixed local + remote

    @Test("P0-01: mixed local + remote trashes local, permanently deletes remote and reports both accurately")
    func mixedSelectionReportsBothAccurately() async throws {
        let provider = AppTestMockProvider(scheme: .sftp)
        let host = "mock-sftp-\(UUID().uuidString.prefix(8))"
        let remoteURI = FileURI.remote(scheme: .sftp, host: host, path: "/docs/clip.mov")
        let remoteItem = FileItem(uri: remoteURI, name: "clip.mov", kind: .regularFile, size: 7)
        provider.seedExisting(remoteItem)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)

        let local = try makeLocalFile("mixed-local.txt")
        guard router.supportsTrash(for: local.uri) else {
            // Test volume has no usable Trash: local-trash assertions cannot run in this environment.
            return
        }

        let workspace = makeWorkspace(router: router)
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        workspace.confirmPermanentDeleteHandler = { uris, name in recorder.record(uris, name) }

        let outcome = await workspace.trashItemsAsync([local.item, remoteItem])

        #expect(recorder.calls == [[remoteURI]], "confirmation must list only the unsupported remote item")
        #expect(recorder.volumeNames.first == host)
        guard case .completed(let records, let permanentlyDeleted) = outcome else {
            Issue.record("Expected .completed, got \(String(describing: outcome))")
            return
        }
        #expect(permanentlyDeleted == 1)
        #expect(records.count == 1)
        #expect(records.first?.originalURI == local.uri)
        #expect(!FileManager.default.fileExists(atPath: local.url.path), "local item must be moved to Trash")
        #expect(provider.deleteCalls == [remoteURI])
        #expect(provider.trashCalls.isEmpty)
        #expect(!provider.isIntact(remoteURI))
        #expect(
            workspace.toastMessage == "已永久删除 1 项，已移至废纸篓 1 项（废纸篓项目可按 ⌘Z 撤销）",
            "mixed result must state both counts and only advertise undo for the trashed items, got: \(workspace.toastMessage ?? "nil")"
        )
        #expect(workspace.undoManager.canUndo)

        // ⌘Z restores the local item; the permanently deleted remote item stays gone.
        _ = try await workspace.undoManager.undo()
        #expect(FileManager.default.fileExists(atPath: local.url.path))
        #expect(try String(contentsOf: local.url, encoding: .utf8) == "local-data")
        #expect(!provider.isIntact(remoteURI))
    }

    // MARK: - Local only

    @Test("P0-01: local-only selection trashes with undo and shows the undo hint without any prompt")
    func localOnlyTrashesWithUndoHint() async throws {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let local = try makeLocalFile("local-only.txt", contents: "precious")
        guard router.supportsTrash(for: local.uri) else { return }

        let workspace = makeWorkspace(router: router)
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        workspace.confirmPermanentDeleteHandler = { uris, name in recorder.record(uris, name) }

        let outcome = await workspace.trashItemsAsync([local.item])

        #expect(recorder.calls.isEmpty, "trashable local items must not prompt for permanent deletion")
        guard case .completed(let records, let permanentlyDeleted) = outcome else {
            Issue.record("Expected .completed, got \(String(describing: outcome))")
            return
        }
        #expect(permanentlyDeleted == 0)
        #expect(records.count == 1)
        #expect(records.first?.originalURI == local.uri)
        #expect(!FileManager.default.fileExists(atPath: local.url.path))
        #expect(workspace.toastMessage == "已移至废纸篓（1 项，按 ⌘Z 可撤销）")
        #expect(workspace.undoManager.canUndo)

        _ = try await workspace.undoManager.undo()
        #expect(FileManager.default.fileExists(atPath: local.url.path))
        #expect(try String(contentsOf: local.url, encoding: .utf8) == "precious")
    }

    // MARK: - Partial failure

    @Test("P0-01: partial permanent-delete failure shows an accurate toast and keeps the undeleted item intact")
    func partialPermanentDeletionReportsAccurately() async throws {
        let fixture = makeRemoteFixture(scheme: .s3, paths: ["/bucket/one.pdf", "/bucket/two.pdf"])
        let secondURI = fixture.uris[1]
        fixture.provider.failDelete(for: secondURI)
        let workspace = makeWorkspace(router: fixture.router)
        let recorder = ConfirmationRecorder(shouldConfirm: true)
        workspace.confirmPermanentDeleteHandler = { uris, name in recorder.record(uris, name) }

        let outcome = await workspace.trashItemsAsync(fixture.items)

        #expect(outcome == nil)
        #expect(recorder.calls == [fixture.uris])
        #expect(fixture.provider.deleteCalls == [fixture.uris[0]], "only the first remote item was deleted")
        #expect(!fixture.provider.isIntact(fixture.uris[0]))
        #expect(fixture.provider.isIntact(secondURI), "the item whose delete failed must remain intact")
        #expect(
            workspace.toastMessage == "已永久删除 1 项，但后续删除失败：远程连接错误：mock delete failure",
            "partial failure toast must report the deleted count and the underlying error, got: \(workspace.toastMessage ?? "nil")"
        )
        #expect(workspace.toastMessage?.contains("移至废纸篓") == false)
    }

    // MARK: - Sync entry point (Cmd+Delete / menu bar)

    @Test("P0-01: sync trashItems entry point routes through the same confirmation flow")
    func syncTrashItemsEntryPoint() async throws {
        let fixture = makeRemoteFixture(scheme: .smb)
        let workspace = makeWorkspace(router: fixture.router)
        workspace.confirmPermanentDeleteHandler = { _, _ in true }

        workspace.trashItems(fixture.items)

        let toasted = await waitForCondition { workspace.toastMessage != nil }
        #expect(toasted)
        #expect(workspace.toastMessage == "已永久删除 1 项")
        #expect(fixture.provider.deleteCalls == fixture.uris)
        #expect(fixture.provider.trashCalls.isEmpty)
    }

    // MARK: - Explicit permanent delete action

    @Test("P1-12/P0-01: explicit permanent delete asks first, cancels cleanly, and reports an accurate toast on confirm")
    func explicitDeletePermanentlyFlow() async throws {
        let fixture = makeRemoteFixture(scheme: .sftp)
        let workspace = makeWorkspace(router: fixture.router)

        // Cancel: no deletion, no toast.
        workspace.confirmDeletePermanentlyHandler = { _ in false }
        let cancelled = await workspace.deletePermanentlyAsync(fixture.items)
        #expect(cancelled == nil)
        #expect(fixture.provider.deleteCalls.isEmpty)
        #expect(fixture.provider.isIntact(fixture.uris[0]))
        #expect(workspace.toastMessage == nil)

        // Confirm: one permanent delete with the explicit permanent-delete toast.
        workspace.confirmDeletePermanentlyHandler = { _ in true }
        let deleted = await workspace.deletePermanentlyAsync(fixture.items)
        #expect(deleted == 1)
        #expect(fixture.provider.deleteCalls == fixture.uris)
        #expect(!fixture.provider.isIntact(fixture.uris[0]))
        #expect(workspace.toastMessage == "已永久删除 1 项")
        #expect(fixture.provider.trashCalls.isEmpty)
    }

    // MARK: - Toast helper contract

    @Test("P0-01: toast wording only mentions 废纸篓 for actually trashed items and only hints ⌘Z with undo records")
    func toastWordingContract() {
        #expect(WorkspaceViewModel.trashOutcomeToast(trashedCount: 0, permanentlyDeletedCount: 2, hasUndoRecords: false) == "已永久删除 2 项")
        #expect(WorkspaceViewModel.trashOutcomeToast(trashedCount: 3, permanentlyDeletedCount: 0, hasUndoRecords: true) == "已移至废纸篓（3 项，按 ⌘Z 可撤销）")
        #expect(WorkspaceViewModel.trashOutcomeToast(trashedCount: 3, permanentlyDeletedCount: 0, hasUndoRecords: false) == "已移至废纸篓（3 项）")
        let mixed = WorkspaceViewModel.trashOutcomeToast(trashedCount: 2, permanentlyDeletedCount: 1, hasUndoRecords: true)
        #expect(mixed == "已永久删除 1 项，已移至废纸篓 2 项（废纸篓项目可按 ⌘Z 撤销）")
        let mixedNoUndo = WorkspaceViewModel.trashOutcomeToast(trashedCount: 2, permanentlyDeletedCount: 1, hasUndoRecords: false)
        #expect(mixedNoUndo == "已永久删除 1 项，已移至废纸篓 2 项")
        #expect(!mixedNoUndo.contains("⌘Z"))
    }
}

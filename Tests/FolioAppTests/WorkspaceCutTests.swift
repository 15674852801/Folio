import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - P1-12 Regression: read-only archive entries must not enter cut state
//
// `WorkspaceViewModel.cutItems` validates `router.canCut(uris:)` BEFORE touching the cutboard:
//   * archive-only selection -> reject with "只读压缩包内文件不支持剪切，请使用复制";
//   * mixed local + archive selection -> reject entirely with the mixed hint;
//   * any existing cut/copy state must stay untouched when a cut is rejected;
//   * local-only movable selection still enters normal cut state.
// The same capability check backs `canCutSelection` (menu disabled state) and the context menu.

@Suite("Workspace cut state & archive guard (P1-12)")
@MainActor
final class WorkspaceCutTests {
    private let tempDir: URL
    private let localFileURL: URL
    private let archiveFileURL: URL
    private let localURI: FileURI
    private let archiveEntryURI: FileURI
    private let localItem: FileItem
    private let archiveEntryItem: FileItem
    private let router: VFSRouter
    private let cutboard: CutboardState
    private let workspace: WorkspaceViewModel

    init() throws {
        tempDir = try makeUniqueTempDir("WorkspaceCutTests")
        localFileURL = tempDir.appendingPathComponent("movable.txt")
        try Data("movable".utf8).write(to: localFileURL)
        archiveFileURL = tempDir.appendingPathComponent("readonly.zip")
        try Data("PK\u{05}\u{06}".utf8).write(to: archiveFileURL)

        localURI = FileURI.fileURL(localFileURL)
        archiveEntryURI = FileURI.archive(filePath: archiveFileURL.path, innerPath: "readme.txt")
        localItem = FileItem(uri: localURI, name: "movable.txt", kind: .regularFile, size: 7)
        archiveEntryItem = FileItem(uri: archiveEntryURI, name: "readme.txt", kind: .regularFile, size: 4)

        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(ArchiveFileProvider())
        self.router = router

        let cutboard = CutboardState(pasteboard: NSPasteboard.withUniqueName())
        self.cutboard = cutboard
        self.workspace = WorkspaceViewModel(
            router: router,
            cutboard: cutboard,
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: FileURI.fileURL(tempDir),
            scheduleBackgroundWork: false
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Capability contract

    @Test("P1-12: router.canCut accepts local items, rejects archive entries and any mixed selection")
    func routerCanCutContract() {
        #expect(router.canCut(uris: [localURI]))
        #expect(!router.canCut(uris: [archiveEntryURI]))
        #expect(!router.canCut(uris: [localURI, archiveEntryURI]))
        #expect(!router.canCut(uris: []))
        // The archive directory itself is read-only for cut purposes too.
        let archiveRoot = FileURI.archive(filePath: archiveFileURL.path, innerPath: "")
        #expect(!router.canCut(uris: [archiveRoot]))
    }

    // MARK: - Archive-only cut rejection

    @Test("P1-12: cutting a read-only archive entry is rejected with a clear toast and leaves cutboard idle")
    func archiveOnlyCutIsRejected() {
        workspace.cutItems([archiveEntryItem])

        #expect(cutboard.mode == .none)
        #expect(!cutboard.isCutting)
        #expect(cutboard.items.isEmpty)
        #expect(cutboard.cutSet.isEmpty)
        #expect(workspace.toastMessage == "只读压缩包内文件不支持剪切，请使用复制")
    }

    // MARK: - Mixed local + archive rejection

    @Test("P1-12: mixed local + archive selection rejects the entire cut and does not enter cut state")
    func mixedSelectionRejectsEntireCut() {
        workspace.cutItems([localItem, archiveEntryItem])

        #expect(cutboard.mode == .none)
        #expect(!cutboard.isCutting)
        #expect(cutboard.items.isEmpty, "the movable local item must not be put on the cutboard either")
        #expect(workspace.toastMessage == "所选项目中包含不支持移动/剪切的项目（如只读压缩包），请使用复制")
    }

    // MARK: - Local-only cut still works

    @Test("P1-12: cutting a movable local item still enters cut state and offers the move hint")
    func localOnlyCutEntersCutState() {
        workspace.cutItems([localItem])

        #expect(cutboard.mode == .cut)
        #expect(cutboard.isCutting)
        #expect(cutboard.items == [localURI])
        #expect(cutboard.isCut(localURI))
        #expect(workspace.toastMessage?.contains("已剪切 1 项") == true)
        #expect(workspace.toastMessage?.contains("⌘V") == true)
    }

    // MARK: - Existing state is never cleared by a rejected cut

    @Test("P1-12: rejecting an archive cut preserves a pre-existing valid cut state")
    func rejectedCutPreservesExistingCutState() {
        workspace.cutItems([localItem])
        #expect(cutboard.mode == .cut)
        #expect(cutboard.items == [localURI])

        // Now attempt to cut a read-only archive entry: the previous valid cut must remain intact.
        workspace.cutItems([archiveEntryItem])

        #expect(cutboard.mode == .cut)
        #expect(cutboard.isCutting)
        #expect(cutboard.items == [localURI])
        #expect(cutboard.isCut(localURI))
        #expect(workspace.toastMessage == "只读压缩包内文件不支持剪切，请使用复制")
    }

    @Test("P1-12: rejecting an archive cut preserves a pre-existing valid copy state")
    func rejectedCutPreservesExistingCopyState() {
        workspace.copyItems([localItem])
        #expect(cutboard.mode == .copy)
        #expect(cutboard.items == [localURI])

        workspace.cutItems([archiveEntryItem])

        #expect(cutboard.mode == .copy)
        #expect(cutboard.items == [localURI])
        #expect(!cutboard.isCutting)
    }

    // MARK: - canCutSelection / canCut

    @Test("P1-12: canCutSelection reflects archive, local and mixed active-pane selections")
    func canCutSelectionReflectsSelection() {
        let pane = workspace.activePane
        #expect(!workspace.canCutSelection, "an empty selection is not cuttable")

        pane.cacheSelectedItems([archiveEntryItem])
        pane.selectedURIs = [archiveEntryURI]
        #expect(!workspace.canCutSelection)
        #expect(!workspace.canCut([archiveEntryItem]))

        pane.cacheSelectedItems([localItem])
        pane.selectedURIs = [localURI]
        #expect(workspace.canCutSelection)
        #expect(workspace.canCut([localItem]))

        pane.cacheSelectedItems([localItem, archiveEntryItem])
        pane.selectedURIs = [localURI, archiveEntryURI]
        #expect(!workspace.canCutSelection)
        #expect(!workspace.canCut([localItem, archiveEntryItem]))

        #expect(!workspace.canCut([]))
    }
}

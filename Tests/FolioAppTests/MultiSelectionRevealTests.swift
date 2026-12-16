import AppKit
import FolioCore
import FolioTransfer
import FolioBrowserViews
@testable import FolioApp
import Foundation
import Testing

// MARK: - P2-06 Regression: multi-file external reveal must not collapse to a single selection
//
// Revealing several same-directory files from Finder/NSFileViewer grouped them correctly, but
// PaneViewModel always emitted `.locateItem(first)`, which made all three browser views overwrite
// their selection with just the target. The pane now emits `.locateItems(target: first,
// highlightURIs: orderedHighlights)` (preserving reveal order) whenever more than one item is
// highlighted, while keeping `.locateItem` for single-item reveals.

@Suite("Multi-selection external reveal & locate (P2-06)")
@MainActor
final class MultiSelectionRevealTests {
    private let tempDir: URL
    private let dirA: URL
    private let dirB: URL
    private let fileURLs: [URL]
    private let fileURIs: [FileURI]

    init() throws {
        tempDir = try makeUniqueTempDir("MultiSelectionRevealTests")
        dirA = tempDir.appendingPathComponent("appA", isDirectory: true)
        dirB = tempDir.appendingPathComponent("appB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        // Created in displayed (name-sorted) order so `primarySelectedItem` equals the first reveal.
        let names = ["alpha.txt", "beta.txt", "gamma.txt"]
        for name in names {
            try Data("content-\(name)".utf8).write(to: dirA.appendingPathComponent(name))
        }
        try Data("other".utf8).write(to: dirB.appendingPathComponent("other.txt"))
        let folderA = dirA
        let urls = names.map { folderA.appendingPathComponent($0) }
        fileURLs = urls
        fileURIs = urls.map { FileURI.fileURL($0) }
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeWorkspace(initialDirectory: URL) -> WorkspaceViewModel {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: FileURI.fileURL(initialDirectory),
            scheduleBackgroundWork: false
        )
    }

    private func locateCommand(for pane: PaneViewModel) -> BrowserViewCommand.Kind? {
        pane.pendingCommand?.kind
    }

    // MARK: Initial reveal (pane not loaded yet)

    @Test("P2-06: revealing 3 same-directory files selects all 3 and emits a multi-locate command")
    func revealThreeFilesPreservesSelection() async throws {
        let workspace = makeWorkspace(initialDirectory: dirA)
        workspace.revealExternalURLs(fileURLs)
        let pane = workspace.activePane

        let ready = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 3
                && pane.selectedURIs.count == 3
                && pane.pendingCommand != nil
        }
        #expect(ready)
        #expect(workspace.tabs.count == 1, "existing tab already browsing the parent folder must be reused")
        #expect(pane.currentURI == FileURI.fileURL(dirA))
        #expect(pane.selectedURIs == Set(fileURIs), "all 3 revealed files must stay selected")
        #expect(pane.primarySelectedItem?.uri == fileURIs[0], "primary selection should be the first revealed file")
        #expect(
            locateCommand(for: pane) == .locateItems(targetURI: fileURIs[0], highlightURIs: fileURIs),
            "multi-file reveal must emit .locateItems with the ordered highlight set"
        )
    }

    @Test("P2-06: single-file reveal keeps the single-item locate command")
    func revealSingleFileUsesLocateItem() async throws {
        let workspace = makeWorkspace(initialDirectory: dirA)
        workspace.revealExternalURLs([fileURLs[1]])
        let pane = workspace.activePane

        let ready = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 3
                && pane.selectedURIs == [self.fileURIs[1]]
                && pane.pendingCommand != nil
        }
        #expect(ready)
        #expect(pane.selectedURIs == [fileURIs[1]])
        #expect(locateCommand(for: pane) == .locateItem(fileURIs[1]))
        #expect(workspace.tabs.count == 1)
    }

    // MARK: Fast path (parent already loaded)

    @Test("P2-06: fast-path reveal on an already-loaded pane keeps reveal order and multi-selection")
    func fastPathRevealPreservesOrderAndSelection() async throws {
        let workspace = makeWorkspace(initialDirectory: dirA)
        let pane = workspace.activePane
        pane.navigate(to: FileURI.fileURL(dirA), recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 3 && !pane.isLoading
        }
        #expect(loaded)
        // Clear any previous command so the assertion observes only this reveal's command.
        pane.sendCommand(.selectAll)

        let reversedOrder = [fileURLs[2], fileURLs[0], fileURLs[1]]
        workspace.revealExternalURLs(reversedOrder)

        let ready = await waitForCondition(timeout: 2) {
            pane.pendingCommand?.kind == .locateItems(
                targetURI: self.fileURIs[2],
                highlightURIs: [self.fileURIs[2], self.fileURIs[0], self.fileURIs[1]]
            )
        }
        #expect(ready)
        #expect(pane.selectedURIs == Set(fileURIs), "fast path must select every revealed URI")
        #expect(workspace.tabs.count == 1, "fast path must not spawn a new tab")
        #expect(
            locateCommand(for: pane) == .locateItems(
                targetURI: fileURIs[2],
                highlightURIs: [fileURIs[2], fileURIs[0], fileURIs[1]]
            ),
            "highlight order must follow the reveal order with the first item as target"
        )

        // A later single-item reveal on the loaded pane collapses to `.locateItem` again.
        workspace.revealExternalURLs([fileURLs[1]])
        let singleReady = await waitForCondition(timeout: 2) {
            pane.pendingCommand?.kind == .locateItem(self.fileURIs[1])
        }
        #expect(singleReady)
        #expect(pane.selectedURIs == [fileURIs[1]])
    }

    // MARK: Different parent folder -> opens/focuses a tab

    @Test("P2-06: revealing files from another folder opens a tab that selects all 3 files")
    func revealFromOtherFolderOpensTab() async throws {
        let workspace = makeWorkspace(initialDirectory: dirB)
        workspace.revealExternalURLs(fileURLs)

        let ready = await waitForCondition(timeout: 3) {
            workspace.tabs.count == 2
                && workspace.activePane.currentURI == FileURI.fileURL(self.dirA)
                && workspace.activePane.selectedURIs.count == 3
                && workspace.activePane.pendingCommand != nil
        }
        #expect(ready)
        let pane = workspace.activePane
        #expect(pane.displayedItems.count == 3)
        #expect(pane.selectedURIs == Set(fileURIs))
        #expect(pane.primarySelectedItem?.uri == fileURIs[0])
        #expect(locateCommand(for: pane) == .locateItems(targetURI: fileURIs[0], highlightURIs: fileURIs))
    }
}

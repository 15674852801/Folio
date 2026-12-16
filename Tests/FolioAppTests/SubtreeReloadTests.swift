import AppKit
import FolioCore
import FolioTransfer
import FolioBrowserViews
@testable import FolioApp
import Foundation
import Testing

// MARK: - Item 8 integration: refresh paths emit `.reloadChildren` for expanded subtrees / Miller columns
//
// HierarchicalListView re-fetches expanded directories and MillerColumnsView reloads open nested
// columns on `.reloadChildren`. The pane must emit that command after a reload/watcher refresh even
// when root items did not change (e.g. a change inside an already-expanded subfolder, or manual
// refresh), while a pending locate command must win the single command slot.

@Suite("Pane refresh emits .reloadChildren (item 8)")
@MainActor
final class SubtreeReloadTests {
    private let host = "subtree.example"
    private let root: FileURI

    init() {
        root = FileURI.remote(scheme: .s3, host: "subtree.example", path: "/root")
    }

    private func makeItems() -> [FileItem] {
        (0..<3).map { index in
            FileItem(
                uri: root.appendingPathComponent("file-\(index).txt", isDirectory: false),
                name: "file-\(index).txt",
                kind: .regularFile,
                size: Int64(index)
            )
        }
    }

    private func makePane(items: [FileItem]) -> (pane: PaneViewModel, provider: AppTestMockProvider) {
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .s3)
        provider.setListedItems(items, for: root)
        router.register(provider)
        return (PaneViewModel(initialURI: root, side: .left, router: router), provider)
    }

    // MARK: Manual / operation reloads

    @Test("item 8: reload emits .reloadChildren even when the root listing is unchanged")
    func reloadEmitsReloadChildrenWhenRootUnchanged() async throws {
        let items = makeItems()
        let fixture = makePane(items: items)
        let pane = fixture.pane
        pane.navigate(to: root, recordHistory: false)

        let initial = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 3 && !pane.isLoading && pane.pendingCommand?.kind == .reloadChildren
        }
        #expect(initial, "the initial completed reload must emit .reloadChildren")
        let snapshotsBefore = pane.appliedListingSnapshotCount

        // Simulate an already-delivered command; a subsequent reload must produce a fresh command.
        pane.sendCommand(.selectAll)
        #expect(pane.pendingCommand?.kind == .selectAll)

        pane.reload(preserveSelection: true)
        let refreshed = await waitForCondition(timeout: 3) {
            pane.pendingCommand?.kind == .reloadChildren && !pane.isLoading
        }
        #expect(refreshed, "reload must emit .reloadChildren so expanded subtrees/columns re-fetch")
        #expect(
            pane.appliedListingSnapshotCount == snapshotsBefore,
            "unchanged root items should not publish a new listing snapshot, yet the subtree reload must still be requested"
        )
        #expect(pane.displayedItems == ListOptions.default.sort(items))
    }

    @Test("item 8: quiet watcher refresh emits .reloadChildren even when root items are unchanged")
    func watcherRefreshEmitsReloadChildrenWhenRootUnchanged() async throws {
        let items = makeItems()
        let fixture = makePane(items: items)
        let pane = fixture.pane
        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) { pane.displayedItems.count == 3 && !pane.isLoading }
        #expect(loaded)
        let snapshotsBefore = pane.appliedListingSnapshotCount
        pane.sendCommand(.selectAll)

        // Run the same quiet watcher-refresh path FSEvents notifications trigger.
        pane.refreshFromWatcherForTesting()
        let refreshed = await waitForCondition(timeout: 3) {
            pane.pendingCommand?.kind == .reloadChildren && !pane.isLoading
        }
        #expect(refreshed, "quiet watcher refresh must request subtree/column reloads")
        #expect(pane.appliedListingSnapshotCount == snapshotsBefore)
        #expect(pane.displayedItems == ListOptions.default.sort(items))
    }

    @Test("item 8: workspace reloadAllVisiblePanes triggers a subtree reload on the active pane")
    func workspaceReloadAllVisiblePanesEmitsReloadChildren() async throws {
        let tempDir = try makeUniqueTempDir("SubtreeReloadTests")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try Data("a".utf8).write(to: tempDir.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: tempDir.appendingPathComponent("b.txt"))
        let dirURI = FileURI.fileURL(tempDir)

        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let workspace = WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirURI,
            scheduleBackgroundWork: false
        )
        let pane = workspace.activePane
        pane.navigate(to: dirURI, recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 2 && !pane.isLoading && pane.pendingCommand?.kind == .reloadChildren
        }
        #expect(loaded)
        let snapshotsBefore = pane.appliedListingSnapshotCount

        pane.sendCommand(.selectAll)
        workspace.reloadAllVisiblePanes()
        let refreshed = await waitForCondition(timeout: 3) {
            pane.pendingCommand?.kind == .reloadChildren && !pane.isLoading
        }
        #expect(refreshed, "reloadAllVisiblePanes must emit .reloadChildren via the pane reload path")
        #expect(pane.appliedListingSnapshotCount == snapshotsBefore)
    }

    // MARK: Locate wins the command slot

    @Test("item 8: a highlight reload emits .locateItems and never clobbers it with .reloadChildren")
    func locateCommandWinsOverReloadChildren() async throws {
        let items = makeItems()
        let fixture = makePane(items: items)
        let pane = fixture.pane
        let highlightURIs = [items[2].uri, items[0].uri]
        pane.navigate(to: root, recordHistory: false, highlightURIs: highlightURIs)

        let ready = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 3
                && pane.selectedURIs == Set(highlightURIs)
                && pane.pendingCommand != nil
        }
        #expect(ready)
        #expect(
            pane.pendingCommand?.kind == .locateItems(targetURI: items[2].uri, highlightURIs: highlightURIs),
            "locate command must win the single command slot when highlights exist"
        )
    }
}

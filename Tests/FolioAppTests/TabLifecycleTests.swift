import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - P1-17 Regression: closing tabs must release BrowserTab / PaneViewModel graphs
//
// `WorkspaceViewModel.configureTabPanes` used to capture the owning `BrowserTab` strongly inside
// each pane's `onDirectoryNavigated` closure, forming a cycle
// `BrowserTab -> PaneViewModel -> closure -> BrowserTab` that leaked both panes and their FSEvents
// watchers after the tab was closed. Closing tabs now breaks every cycle:
//   * callbacks capture only pane IDs (no `tab` capture);
//   * `recordClosedTabs` calls `PaneViewModel.tearDown()` for both panes, removes `paneBridges`
//     and drops closed panes from `archiveBrowseTargetPanes` (cancelling orphaned archive work);
//   * `tearDown()` cancels/clears every async task and nulls all callbacks.

@Suite("Tab & pane lifecycle (P1-17)")
@MainActor
final class TabLifecycleTests {
    private let tempDir: URL
    private let dirURI: FileURI

    init() throws {
        tempDir = try makeUniqueTempDir("TabLifecycleTests")
        try Data("alpha".utf8).write(to: tempDir.appendingPathComponent("alpha.txt"))
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent("sub", isDirectory: true),
            withIntermediateDirectories: true
        )
        dirURI = FileURI.fileURL(tempDir)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private final class WeakBox<T: AnyObject> {
        weak var value: T?
        init(_ value: T) { self.value = value }
    }

    private func makeWorkspace() -> WorkspaceViewModel {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirURI,
            scheduleBackgroundWork: false
        )
    }

    /// Opens a new tab and returns weak boxes to its tab + both panes. The strong local reference
    /// ends when this helper returns; only the workspace retains the tab until it is closed.
    private func openTabCapturingWeakRefs(
        in workspace: WorkspaceViewModel
    ) -> (tab: WeakBox<BrowserTab>, left: WeakBox<PaneViewModel>, right: WeakBox<PaneViewModel>) {
        workspace.openNewTab(uri: dirURI)
        let tab = workspace.tabs[workspace.tabs.count - 1]
        return (WeakBox(tab), WeakBox(tab.leftPane), WeakBox(tab.rightPane))
    }

    private func allReleased(_ boxes: [WeakBox<AnyObject>]) -> Bool {
        boxes.allSatisfy { $0.value == nil }
    }

    // MARK: Close paths

    @Test("P1-17: closeTab tears down both panes and releases the removed BrowserTab / PaneViewModels")
    func closeTabReleasesRemovedTabAndPanes() async throws {
        let workspace = makeWorkspace()
        // Keep the initial tab alive so closeTab actually removes the newly opened target.
        let keepTabID = workspace.activeTabID
        let refs = openTabCapturingWeakRefs(in: workspace)
        guard let targetID = refs.tab.value?.id else {
            Issue.record("expected two tabs before closing")
            return
        }

        // Hold strong references just long enough to observe tearDown's contract, then drop them.
        var activeTasksAfterClose = -1
        var callbacksCleared = false
        var tornDownFlags = false
        do {
            guard let target = workspace.tabs.first(where: { $0.id == targetID }) else {
                Issue.record("target tab missing")
                return
            }
            let left = target.leftPane
            let right = target.rightPane
            workspace.closeTab(id: target.id)
            activeTasksAfterClose = left.activeTaskCount + right.activeTaskCount
            callbacksCleared = left.onDirectoryNavigated == nil
                && left.onRemoteLoadSucceeded == nil
                && left.onSelectionChanged == nil
                && right.onDirectoryNavigated == nil
                && right.onRemoteLoadSucceeded == nil
                && right.onSelectionChanged == nil
            tornDownFlags = left.isTornDownForTesting && right.isTornDownForTesting
        }

        #expect(workspace.tabs.map(\.id) == [keepTabID])
        #expect(tornDownFlags, "closeTab must tear down both panes")
        #expect(activeTasksAfterClose == 0, "tearDown must cancel/clear every async task on both panes")
        #expect(callbacksCleared, "tearDown must clear all pane callbacks")

        let released = await waitForCondition(timeout: 3) {
            refs.tab.value == nil && refs.left.value == nil && refs.right.value == nil
        }
        #expect(released, "closed BrowserTab and both PaneViewModels must deallocate")
    }

    @Test("P1-17: closeOtherTabs releases every removed tab and keeps the surviving tab alive")
    func closeOtherTabsReleasesRemovedTabs() async throws {
        let workspace = makeWorkspace()
        workspace.openNewTab(uri: dirURI)
        let keptTabID = workspace.activeTabID
        let keptPane = workspace.activeTab.leftPane

        let refs = (0..<3).map { _ in openTabCapturingWeakRefs(in: workspace) }
        workspace.closeOtherTabs(keeping: keptTabID)

        #expect(workspace.tabs.map(\.id) == [keptTabID])
        #expect(workspace.activeTab.leftPane.id == keptPane.id)
        #expect(!keptPane.isTornDownForTesting, "surviving tab's pane must not be torn down")
        let released = await waitForCondition(timeout: 3) {
            refs.allSatisfy { $0.tab.value == nil && $0.left.value == nil && $0.right.value == nil }
        }
        #expect(released, "all closed tabs and their panes must deallocate")
    }

    @Test("P1-17: closeTabsToRight releases every tab to the right of the anchor")
    func closeTabsToRightReleasesRemovedTabs() async throws {
        let workspace = makeWorkspace()
        let initialTabID = workspace.activeTabID
        workspace.openNewTab(uri: dirURI)
        let anchorTabID = workspace.activeTabID
        let anchorPane = workspace.activeTab.leftPane

        let refs = (0..<2).map { _ in openTabCapturingWeakRefs(in: workspace) }
        workspace.closeTabsToRight(of: anchorTabID)

        #expect(workspace.tabs.map(\.id) == [initialTabID, anchorTabID])
        #expect(!anchorPane.isTornDownForTesting)
        let released = await waitForCondition(timeout: 3) {
            refs.allSatisfy { $0.tab.value == nil && $0.left.value == nil && $0.right.value == nil }
        }
        #expect(released, "tabs to the right and their panes must deallocate")
    }

    @Test("P1-17: closeAllTabs tears down and releases every previous tab, then installs a fresh tab")
    func closeAllTabsReleasesPreviousTabs() async throws {
        let workspace = makeWorkspace()
        workspace.openNewTab(uri: dirURI)
        let firstRefs = openTabCapturingWeakRefs(in: workspace)
        let secondRefs = openTabCapturingWeakRefs(in: workspace)
        let oldIDs = Set(workspace.tabs.map(\.id))

        workspace.closeAllTabs()

        #expect(workspace.tabs.count == 1)
        #expect(!oldIDs.contains(workspace.tabs[0].id), "closeAllTabs must install a fresh tab")
        #expect(!workspace.activeTab.leftPane.isTornDownForTesting)
        let released = await waitForCondition(timeout: 3) {
            firstRefs.tab.value == nil && firstRefs.left.value == nil && firstRefs.right.value == nil
                && secondRefs.tab.value == nil && secondRefs.left.value == nil && secondRefs.right.value == nil
        }
        #expect(released, "all tabs replaced by closeAllTabs must deallocate")
    }

    // MARK: tearDown contract

    @Test("P1-17: tearDown cancels in-flight tasks, clears callbacks, and ignores late work")
    func tearDownCancelsTasksAndIgnoresLateWork() async throws {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let pane = PaneViewModel(initialURI: dirURI, side: .left, router: router)
        var callbackCalls = 0
        pane.onDirectoryNavigated = { _ in callbackCalls += 1 }
        pane.onRemoteLoadSucceeded = { _ in callbackCalls += 1 }
        pane.onSelectionChanged = { _ in callbackCalls += 1 }
        pane.navigate(to: dirURI, recordHistory: false)
        let loaded = await waitForCondition { pane.displayedItems.count == 2 }
        #expect(loaded)
        #expect(pane.activeTaskCount > 0, "a browsed pane owns load/watch/git tasks before tearDown")

        pane.sendCommand(.beginInlineRename(dirURI.appendingPathComponent("alpha.txt", isDirectory: false)))
        pane.tearDown()

        #expect(pane.isTornDownForTesting)
        #expect(pane.activeTaskCount == 0, "tearDown must cancel and clear every async task")
        #expect(pane.onDirectoryNavigated == nil)
        #expect(pane.onRemoteLoadSucceeded == nil)
        #expect(pane.onSelectionChanged == nil)
        #expect(pane.pendingCommand == nil)
        #expect(!pane.isLoading)

        let callsAfterTearDown = callbackCalls
        // Late navigation / reload / filter / selection writes after tearDown must be inert.
        pane.navigate(to: dirURI, recordHistory: true)
        pane.reload()
        pane.filterQuery = "alpha"
        pane.selectedURIs = [dirURI]
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(pane.activeTaskCount == 0, "post-tearDown calls must not schedule new tasks")
        #expect(callbackCalls == callsAfterTearDown, "post-tearDown calls must not fire callbacks")
        #expect(pane.rawItems.count == 2, "post-tearDown calls must not mutate the detached pane")
    }

    @Test("P1-17: closing a tab cancels a slow in-flight load and leaves the closed pane inert")
    func closingTabCancelsSlowInFlightLoad() async throws {
        let router = VFSRouter(registerDefaults: false)
        let host = "slow-\(UUID().uuidString.prefix(8))"
        let rootURI = FileURI.remote(scheme: .s3, host: host, path: "/")
        let provider = AppTestMockProvider(scheme: .s3)
        let items = (0..<20).map { index in
            FileItem(
                uri: rootURI.appendingPathComponent("file-\(index).txt", isDirectory: false),
                name: "file-\(index).txt",
                kind: .regularFile,
                size: Int64(index)
            )
        }
        provider.setListedItems(items, for: rootURI)
        provider.setListingDelay(nanoseconds: 400_000_000, for: rootURI)
        router.register(provider)

        let workspace = WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirURI,
            scheduleBackgroundWork: false
        )
        let keepTabID = workspace.activeTabID
        workspace.openNewTab(uri: rootURI)
        let slowTab = workspace.tabs[workspace.tabs.count - 1]
        let slowPane = slowTab.leftPane
        #expect(slowPane.isLoading)

        workspace.closeTab(id: slowTab.id)

        #expect(workspace.tabs.map(\.id) == [keepTabID])
        #expect(slowPane.isTornDownForTesting)
        #expect(slowPane.activeTaskCount == 0)
        #expect(!slowPane.isLoading)
        // Wait past the provider's delay: the cancelled load must never publish its batch.
        try? await Task.sleep(nanoseconds: 550_000_000)
        #expect(slowPane.rawItems.isEmpty, "cancelled slow load must not mutate the closed pane")
        #expect(slowPane.displayedItems.isEmpty)
    }
}

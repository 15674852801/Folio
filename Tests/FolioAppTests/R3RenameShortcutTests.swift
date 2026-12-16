import AppKit
import Carbon
import FolioCore
import FolioTransfer
import FolioBrowserViews
import FolioTerminalAndSystem
@testable import FolioApp
import Foundation
import Testing

// MARK: - R3-24 unified multi-selection rename shortcut
//
// `WorkspaceViewModel.performShortcut(.renameItem)` used to inline-rename only the primary item,
// even when several items were selected (the browser views already mapped multi-selection rename to
// batch rename). It now opens the batch rename sheet for multi-selections and keeps inline rename
// for a single selection, with zero selection reporting "not handled".
//
// These tests drive the real local key-monitor routing helper
// (`BrowserShortcutMonitorRouter.route(...)`) and then dispatch its `.performShortcut` result through
// `WorkspaceViewModel.performShortcut(...)`, covering default Return (macOS Classic), F2 (Efficiency
// preset; unbound in Classic unless customized), a custom Cmd+R binding, single vs. multi selection,
// and the text-editing pass-through guard.

@Suite("R3-24 unified multi-selection rename shortcut")
@MainActor
final class R3RenameShortcutTests {
    private let tempDir: URL
    private let dirURI: FileURI
    private let suiteName: String
    nonisolated(unsafe) private let defaults: UserDefaults
    private let shortcutManager: ShortcutManager
    private let fileURIs: [FileURI]

    init() throws {
        let tempDir = try makeUniqueTempDir("R3RenameShortcutTests")
        let names = ["alpha.txt", "beta.txt", "gamma.txt"]
        for name in names {
            try Data("x".utf8).write(to: tempDir.appendingPathComponent(name))
        }
        self.tempDir = tempDir
        self.dirURI = FileURI.fileURL(tempDir)
        let folder = tempDir
        self.fileURIs = names.map { FileURI.fileURL(folder.appendingPathComponent($0)) }

        suiteName = "R3RenameShortcutTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        shortcutManager = ShortcutManager(userDefaults: defaults)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private func makeWorkspace() -> WorkspaceViewModel {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirURI,
            scheduleBackgroundWork: false,
            shortcutManager: shortcutManager
        )
    }

    private func loadActivePane(_ workspace: WorkspaceViewModel) async -> Bool {
        let pane = workspace.activePane
        pane.navigate(to: dirURI, recordHistory: false)
        return await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 3 && !pane.isLoading
        }
    }

    private func keyEvent(_ keyCode: Int, _ modifiers: NSEvent.ModifierFlags = [], characters: String = "") -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: UInt16(keyCode)
        )!
    }

    /// Runs the same decision chain as `MainBrowserView`'s local monitor: resolve the dynamic
    /// shortcut action, route it through `BrowserShortcutMonitorRouter`, and dispatch a
    /// `.performShortcut` route through the workspace.
    private func dispatch(
        _ event: NSEvent,
        workspace: WorkspaceViewModel,
        editing: Bool = false
    ) -> (action: ShortcutAction?, route: BrowserShortcutMonitorRoute, handled: Bool) {
        let action = shortcutManager.action(matching: event)
        let route = BrowserShortcutMonitorRouter.route(
            for: event,
            shortcutAction: action,
            shortcutManager: shortcutManager,
            isEditingText: editing,
            showGoToPath: false,
            showCommandPalette: false,
            isCutting: false
        )
        var handled = false
        if case .performShortcut(let shortcutAction) = route {
            handled = workspace.performShortcut(shortcutAction)
        }
        return (action, route, handled)
    }

    // MARK: Default Return (macOS Classic -> renameItem)

    @Test("R3-24: classic Return on a single selection sends beginInlineRename")
    func classicReturnSingleSelectionInlinesRename() async throws {
        let workspace = makeWorkspace()
        let loaded = await loadActivePane(workspace)
        #expect(loaded)
        let pane = workspace.activePane
        pane.selectedURIs = [fileURIs[0]]
        pane.sendCommand(.selectAll)
        #expect(shortcutManager.enterKeyPreset == .macOSClassic)

        let result = dispatch(keyEvent(kVK_Return), workspace: workspace)
        #expect(result.action == .renameItem)
        #expect(result.route == .performShortcut(.renameItem))
        #expect(result.handled)
        #expect(pane.pendingCommand?.kind == .beginInlineRename(fileURIs[0]))
        #expect(workspace.batchRenameTargetItems == nil)
    }

    @Test("R3-24: classic Return on a multi-selection opens batch rename with all selected items")
    func classicReturnMultiSelectionOpensBatchRename() async throws {
        let workspace = makeWorkspace()
        let loaded = await loadActivePane(workspace)
        #expect(loaded)
        let pane = workspace.activePane
        pane.selectedURIs = Set(fileURIs)
        pane.sendCommand(.selectAll)
        #expect(pane.selectedItems.count == 3)

        let result = dispatch(keyEvent(kVK_Return), workspace: workspace)
        #expect(result.action == .renameItem)
        #expect(result.route == .performShortcut(.renameItem))
        #expect(result.handled)

        let targets = try #require(workspace.batchRenameTargetItems)
        #expect(targets.count == 3)
        #expect(Set(targets.map(\.uri)) == Set(fileURIs), "batch rename must target every selected item")
        #expect(pane.pendingCommand?.kind == .selectAll, "multi-selection rename must not send an inline rename command")
        #expect(pane.selectedURIs == Set(fileURIs), "selection must stay intact for the batch rename sheet")
    }

    // MARK: Efficiency preset (F2 -> renameItem)

    @Test("R3-24: efficiency F2 routes renameItem for single (inline) and multi (batch) selections")
    func efficiencyF2RenamesBySelectionCount() async throws {
        shortcutManager.enterKeyPreset = .efficiency
        let workspace = makeWorkspace()
        let loaded = await loadActivePane(workspace)
        #expect(loaded)
        let pane = workspace.activePane

        // Single selection -> inline rename.
        pane.selectedURIs = [fileURIs[1]]
        pane.sendCommand(.selectAll)
        let single = dispatch(keyEvent(kVK_F2), workspace: workspace)
        #expect(single.action == .renameItem)
        #expect(single.route == .performShortcut(.renameItem))
        #expect(single.handled)
        #expect(pane.pendingCommand?.kind == .beginInlineRename(fileURIs[1]))
        #expect(workspace.batchRenameTargetItems == nil)

        // Multi selection -> batch rename (no inline rename command).
        pane.selectedURIs = Set(fileURIs)
        pane.sendCommand(.selectAll)
        let multi = dispatch(keyEvent(kVK_F2), workspace: workspace)
        #expect(multi.action == .renameItem)
        #expect(multi.route == .performShortcut(.renameItem))
        #expect(multi.handled)
        let targets = try #require(workspace.batchRenameTargetItems)
        #expect(Set(targets.map(\.uri)) == Set(fileURIs))
        #expect(pane.pendingCommand?.kind == .selectAll)
    }

    @Test("R3-24: F2 is unbound in macOS Classic (passes through) unless customized")
    func f2UnboundInClassicPassesThrough() async throws {
        #expect(shortcutManager.enterKeyPreset == .macOSClassic)
        let workspace = makeWorkspace()
        let loaded = await loadActivePane(workspace)
        #expect(loaded)
        let pane = workspace.activePane
        pane.selectedURIs = [fileURIs[0]]
        pane.sendCommand(.selectAll)

        let result = dispatch(keyEvent(kVK_F2), workspace: workspace)
        #expect(result.action == nil)
        #expect(result.route == .passThrough)
        #expect(!result.handled)
        #expect(pane.pendingCommand?.kind == .selectAll, "unbound F2 must not rename")
        #expect(workspace.batchRenameTargetItems == nil)

        // Customizing F2 to renameItem makes it work in Classic mode too.
        shortcutManager.setShortcut(
            KeyCombo(keyCode: UInt32(kVK_F2), keyDisplay: "F2", modifiers: []),
            for: .renameItem
        )
        let custom = dispatch(keyEvent(kVK_F2), workspace: workspace)
        #expect(custom.action == .renameItem)
        #expect(custom.route == .performShortcut(.renameItem))
        #expect(custom.handled)
        #expect(pane.pendingCommand?.kind == .beginInlineRename(fileURIs[0]))
    }

    // MARK: Custom binding (Cmd+R -> renameItem)

    @Test("R3-24: custom Cmd+R binding dispatches renameItem by selection count")
    func customCmdRBindingRoutesRename() async throws {
        shortcutManager.setShortcut(
            KeyCombo(keyCode: UInt32(kVK_ANSI_R), keyDisplay: "R", modifiers: [.command]),
            for: .renameItem
        )
        let workspace = makeWorkspace()
        let loaded = await loadActivePane(workspace)
        #expect(loaded)
        let pane = workspace.activePane
        let event = keyEvent(kVK_ANSI_R, [.command], characters: "r")

        // Multi selection -> batch rename.
        pane.selectedURIs = Set(fileURIs)
        pane.sendCommand(.selectAll)
        let multi = dispatch(event, workspace: workspace)
        #expect(multi.action == .renameItem)
        #expect(multi.route == .performShortcut(.renameItem))
        #expect(multi.handled)
        let targets = try #require(workspace.batchRenameTargetItems)
        #expect(Set(targets.map(\.uri)) == Set(fileURIs))
        #expect(pane.pendingCommand?.kind == .selectAll)

        // Single selection -> inline rename.
        pane.selectedURIs = [fileURIs[2]]
        pane.sendCommand(.selectAll)
        let single = dispatch(event, workspace: workspace)
        #expect(single.action == .renameItem)
        #expect(single.route == .performShortcut(.renameItem))
        #expect(single.handled)
        #expect(pane.pendingCommand?.kind == .beginInlineRename(fileURIs[2]))
    }

    // MARK: Text-editing guard

    @Test("R3-24: while editing text, rename routes pass through and never rename")
    func textEditingPassesThroughWithoutRenaming() async throws {
        shortcutManager.enterKeyPreset = .efficiency
        let workspace = makeWorkspace()
        let loaded = await loadActivePane(workspace)
        #expect(loaded)
        let pane = workspace.activePane
        pane.selectedURIs = Set(fileURIs)
        pane.sendCommand(.selectAll)

        // Return in Efficiency maps to openItem; F2 maps to renameItem. Both must pass through while
        // the first responder is a text field/editor (path input, filter, rename field, terminal).
        let returnResult = dispatch(keyEvent(kVK_Return), workspace: workspace, editing: true)
        #expect(returnResult.route == .passThrough)
        #expect(!returnResult.handled)
        #expect(workspace.batchRenameTargetItems == nil)
        #expect(pane.pendingCommand?.kind == .selectAll)

        let f2Result = dispatch(keyEvent(kVK_F2), workspace: workspace, editing: true)
        #expect(f2Result.action == .renameItem)
        #expect(f2Result.route == .passThrough)
        #expect(!f2Result.handled)
        #expect(workspace.batchRenameTargetItems == nil)
        #expect(pane.pendingCommand?.kind == .selectAll)
        #expect(pane.selectedURIs == Set(fileURIs))
    }

    // MARK: View-side plan parity

    @Test("R3-24: browser view shortcut plan keeps multi-selection rename on batchRename")
    func viewShortcutPlanMatchesWorkspaceMapping() {
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 1) == .renameInline)
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 2) == .batchRename)
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 5) == .batchRename)
    }
}

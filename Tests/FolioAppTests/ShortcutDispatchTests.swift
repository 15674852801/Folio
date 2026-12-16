import AppKit
import Carbon
import FolioCore
import FolioTransfer
import FolioBrowserViews
import FolioTerminalAndSystem
import SwiftUI
@testable import FolioApp
import Foundation
import Testing

// MARK: - P2-10 Regression: saved custom shortcuts drive real workspace dispatch
//
// Menus and the local key monitor now share one path:
//   event -> ShortcutManager.action(matching:) -> WorkspaceViewModel.performShortcut(_:)
// so a custom shortcut saved in Settings actually executes the same behavior as its menu item, and
// menu keyboard shortcuts are derived dynamically from `ShortcutManager.keyboardShortcut(for:)`.
// Special cases that are not ShortcutActions (Escape, Cmd+1..9, `/`, Cmd+Opt+Delete) stay in the
// local monitor.

@Suite("Shortcut dispatch & dynamic menus (P2-10)")
@MainActor
final class ShortcutDispatchTests {
    private let tempDir: URL
    private let subDir: URL
    private let suiteName: String
    nonisolated(unsafe) private let defaults: UserDefaults
    private let shortcutManager: ShortcutManager

    init() throws {
        tempDir = try makeUniqueTempDir("ShortcutDispatchTests")
        subDir = tempDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: tempDir.appendingPathComponent("alpha.txt"))
        try Data("beta".utf8).write(to: tempDir.appendingPathComponent("beta.txt"))
        try Data("notes".utf8).write(to: tempDir.appendingPathComponent("notes.md"))
        try Data("inner".utf8).write(to: subDir.appendingPathComponent("inner.txt"))

        suiteName = "ShortcutDispatchTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        shortcutManager = ShortcutManager(userDefaults: defaults)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private func makeWorkspace(
        router: VFSRouter? = nil,
        initialDirectory: FileURI? = nil
    ) -> WorkspaceViewModel {
        let resolvedRouter: VFSRouter
        if let router {
            resolvedRouter = router
        } else {
            let local = VFSRouter(registerDefaults: false)
            local.register(LocalFileProvider())
            resolvedRouter = local
        }
        return WorkspaceViewModel(
            router: resolvedRouter,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: resolvedRouter),
            initialDirectoryURI: initialDirectory ?? FileURI.fileURL(tempDir),
            scheduleBackgroundWork: false,
            shortcutManager: shortcutManager
        )
    }

    private func keyEvent(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    private func loadDirectory(_ pane: PaneViewModel, _ url: URL, count: Int, timeout: TimeInterval = 3) async -> Bool {
        pane.navigate(to: FileURI.fileURL(url), recordHistory: false)
        return await waitForCondition(timeout: timeout) {
            pane.currentURI == FileURI.fileURL(url) && pane.displayedItems.count == count && !pane.isLoading
        }
    }

    // MARK: Tab actions

    @Test("P2-10: newTab / closeTab / reopenClosedTab dispatch through performShortcut")
    func tabShortcutDispatch() {
        let workspace = makeWorkspace()
        #expect(workspace.tabs.count == 1)

        #expect(workspace.performShortcut(.newTab))
        #expect(workspace.tabs.count == 2)

        #expect(workspace.performShortcut(.closeTab))
        #expect(workspace.tabs.count == 1)
        #expect(workspace.closedTabs.count == 1)

        // With one tab, closeTab is inert and reports "not handled" so the key monitor passes through.
        #expect(!workspace.performShortcut(.closeTab))
        #expect(workspace.tabs.count == 1)

        #expect(workspace.performShortcut(.reopenClosedTab))
        #expect(workspace.tabs.count == 2)
        #expect(workspace.closedTabs.isEmpty)
        #expect(!workspace.performShortcut(.reopenClosedTab), "no closed tabs left to reopen")
    }

    // MARK: File actions

    @Test("P2-10: renameItem sends beginInlineRename and Enter preset switches open/rename mapping")
    func renameAndOpenItemDispatch() async throws {
        let workspace = makeWorkspace()
        let pane = workspace.activePane
        let loaded = await loadDirectory(pane, tempDir, count: 4)
        #expect(loaded)
        let fileURI = FileURI.fileURL(tempDir.appendingPathComponent("alpha.txt"))
        let otherURI = FileURI.fileURL(tempDir.appendingPathComponent("beta.txt"))

        pane.selectedURIs = [fileURI]
        // macOS Classic preset: Return resolves to renameItem and dispatches inline rename.
        #expect(shortcutManager.action(matching: keyEvent(UInt16(kVK_Return))) == .renameItem)
        #expect(workspace.performShortcut(.renameItem))
        #expect(pane.pendingCommand?.kind == .beginInlineRename(fileURI))
        #expect(pane.pendingCommand?.kind != .beginInlineRename(otherURI))

        // No selection: renameItem is not handled (monitor passes the event through).
        pane.selectedURIs = []
        pane.sendCommand(.selectAll)
        #expect(!workspace.performShortcut(.renameItem))
        #expect(pane.pendingCommand?.kind == .selectAll)

        // Efficiency preset: Return resolves to openItem; selecting the folder navigates into it.
        shortcutManager.enterKeyPreset = .efficiency
        let subURI = FileURI.fileURL(subDir)
        pane.selectedURIs = [subURI]
        let enterAction = shortcutManager.action(matching: keyEvent(UInt16(kVK_Return)))
        #expect(enterAction == .openItem)
        #expect(workspace.performShortcut(enterAction!))
        let navigated = await waitForCondition(timeout: 3) {
            pane.currentURI == subURI && pane.displayedItems.count == 1
        }
        #expect(navigated, "openItem on a folder must navigate into it")

        // F2 resolves to renameItem in Efficiency mode.
        let innerURI = FileURI.fileURL(subDir.appendingPathComponent("inner.txt"))
        pane.selectedURIs = [innerURI]
        let f2Action = shortcutManager.action(matching: keyEvent(UInt16(kVK_F2)))
        #expect(f2Action == .renameItem)
        #expect(workspace.performShortcut(f2Action!))
        #expect(pane.pendingCommand?.kind == .beginInlineRename(innerURI))
    }

    @Test("P2-10: quickLook dispatch requires a selection and invokes Quick Look")
    func quickLookDispatch() async throws {
        let workspace = makeWorkspace()
        let pane = workspace.activePane
        let loaded = await loadDirectory(pane, tempDir, count: 4)
        #expect(loaded)
        // Replace the QLPreviewPanel presenter: headless test processes have no AppKit event loop,
        // and opening a real QLPreviewPanel can terminate sibling async tests in the same run.
        var presented: [[FileItem]] = []
        workspace.quickLookPresenter = { items in presented.append(items) }

        pane.selectedURIs = []
        #expect(!workspace.performShortcut(.quickLook), "Quick Look without selection must pass through")
        #expect(presented.isEmpty)

        let alphaURI = FileURI.fileURL(tempDir.appendingPathComponent("alpha.txt"))
        pane.selectedURIs = [alphaURI]
        #expect(workspace.performShortcut(.quickLook))
        #expect(presented.count == 1, "Quick Look dispatch must forward the current selection")
        #expect(presented.first?.map(\.uri) == [alphaURI])
    }

    @Test("P2-10: moveToTrash dispatch invokes the trash coordinator with the current selection")
    func moveToTrashDispatch() async throws {
        let host = "trash-\(UUID().uuidString.prefix(8))"
        let root = FileURI.remote(scheme: .s3, host: host, path: "/")
        let provider = AppTestMockProvider(scheme: .s3)
        let item = FileItem(
            uri: root.appendingPathComponent("victim.txt", isDirectory: false),
            name: "victim.txt",
            kind: .regularFile,
            size: 3
        )
        provider.setListedItems([item], for: root)
        provider.seedExisting(item)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)

        let workspace = makeWorkspace(router: router, initialDirectory: root)
        let pane = workspace.activePane
        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition { pane.displayedItems.count == 1 }
        #expect(loaded)

        let recorder = ConfirmationRecorder(shouldConfirm: false)
        workspace.confirmPermanentDeleteHandler = { uris, volumeName in
            recorder.record(uris, volumeName)
        }
        pane.selectedURIs = [item.uri]
        #expect(workspace.performShortcut(.moveToTrash))
        let asked = await waitForCondition { !recorder.calls.isEmpty }
        #expect(asked, "moveToTrash must route through TrashCoordinator")
        #expect(recorder.calls == [[item.uri]])
        #expect(provider.deleteCalls.isEmpty, "declining the prompt must delete nothing")
        #expect(provider.isIntact(item.uri))

        pane.selectedURIs = []
        #expect(!workspace.performShortcut(.moveToTrash), "moveToTrash without selection must pass through")
    }

    // MARK: View / navigation actions

    @Test("P2-10: view, panel, filter, overlay and navigation actions dispatch to workspace state")
    func viewAndNavigationDispatch() async throws {
        let workspace = makeWorkspace()
        let pane = workspace.activePane

        // View modes.
        #expect(workspace.performShortcut(.viewList))
        #expect(workspace.viewMode == .list)
        #expect(workspace.performShortcut(.viewGrid))
        #expect(workspace.viewMode == .grid)
        #expect(workspace.performShortcut(.viewColumns))
        #expect(workspace.viewMode == .columns)

        // Panels.
        let sidebar = workspace.showSidebar
        #expect(workspace.performShortcut(.toggleSidebar))
        #expect(workspace.showSidebar == !sidebar)
        #expect(workspace.performShortcut(.toggleSidebar))
        #expect(workspace.showSidebar == sidebar)

        let inspector = workspace.showInspector
        #expect(workspace.performShortcut(.showInspectorInfo))
        #expect(workspace.showInspector)
        #expect(workspace.performShortcut(.toggleInspector))
        #expect(workspace.showInspector == false)
        #expect(workspace.performShortcut(.toggleInspector))
        #expect(workspace.showInspector)
        workspace.showInspector = inspector

        let hidden = workspace.showHiddenFiles
        #expect(workspace.performShortcut(.toggleHiddenFiles))
        #expect(workspace.showHiddenFiles == !hidden)
        #expect(workspace.performShortcut(.toggleHiddenFiles))
        #expect(workspace.showHiddenFiles == hidden)

        // Dual pane + focus switching.
        #expect(!workspace.activeTab.isDualPane)
        // Preload the right pane with our temp folder so toggling dual-pane does not browse ~/Downloads.
        let rightPane = workspace.activeTab.rightPane
        rightPane.navigate(to: FileURI.fileURL(tempDir), recordHistory: false)
        _ = await waitForCondition(timeout: 3) { rightPane.displayedItems.count == 4 && !rightPane.isLoading }
        #expect(workspace.performShortcut(.toggleDualPane))
        #expect(workspace.activeTab.isDualPane)
        let activeSide = workspace.activeTab.activeSide
        #expect(workspace.performShortcut(.switchPaneFocus))
        #expect(workspace.activeTab.activeSide != activeSide)
        #expect(workspace.performShortcut(.toggleDualPane))
        #expect(!workspace.activeTab.isDualPane)
        #expect(!workspace.performShortcut(.switchPaneFocus), "pane focus switch is inert in single-pane mode")

        // Filter / Spotlight / overlays.
        pane.filterFocusTrigger = 0
        #expect(workspace.performShortcut(.filterCurrentFolder))
        #expect(!pane.isSpotlightMode)
        #expect(pane.filterFocusTrigger == 1)
        #expect(workspace.performShortcut(.spotlightSearch))
        #expect(pane.isSpotlightMode)
        #expect(pane.filterFocusTrigger == 2)
        pane.isSpotlightMode = false
        #expect(workspace.performShortcut(.focusAddressBar))
        #expect(workspace.showGoToPath)
        workspace.closeGoToPath()
        #expect(workspace.performShortcut(.goToFolder))
        #expect(workspace.showGoToPath)
        workspace.closeGoToPath()
        #expect(workspace.performShortcut(.commandPalette))
        #expect(workspace.showCommandPalette)
        #expect(workspace.performShortcut(.commandPalette))
        #expect(!workspace.showCommandPalette)

        // Navigation: goUp / goBack / goForward report inapplicable history states.
        #expect(!workspace.performShortcut(.goBack), "empty history must pass through to the disabled menu item")
        #expect(!workspace.performShortcut(.goForward))
        let topLoaded = await loadDirectory(pane, tempDir, count: 4)
        #expect(topLoaded)
        let subURI = FileURI.fileURL(subDir)
        pane.navigate(to: subURI, recordHistory: true)
        let subLoaded = await waitForCondition(timeout: 3) {
            pane.currentURI == subURI && pane.displayedItems.count == 1
        }
        #expect(subLoaded)
        #expect(workspace.performShortcut(.goUp))
        let backAtTop = await waitForCondition(timeout: 3) {
            pane.currentURI == FileURI.fileURL(self.tempDir)
                && pane.displayedItems.count == 4
                && !pane.isLoading
        }
        #expect(backAtTop)
        #expect(workspace.performShortcut(.goBack))
        let backAtSub = await waitForCondition(timeout: 3) {
            pane.currentURI == subURI && pane.displayedItems.count == 1 && !pane.isLoading
        }
        #expect(backAtSub)
        #expect(workspace.performShortcut(.goForward))
        let forwardAtTop = await waitForCondition(timeout: 3) {
            pane.currentURI == FileURI.fileURL(self.tempDir)
                && pane.displayedItems.count == 4
                && !pane.isLoading
        }
        #expect(forwardAtTop)
    }

    // MARK: Custom mapping -> real dispatch

    @Test("P2-10: a custom shortcut saved in ShortcutManager resolves and executes via performShortcut")
    func customShortcutRoutesToDispatch() async throws {
        let workspace = makeWorkspace()

        // Save a custom newTab combo and verify the old default no longer matches.
        let customNewTab = KeyCombo(
            keyCode: UInt32(kVK_ANSI_T),
            keyDisplay: "T",
            modifiers: [.command, .option]
        )
        shortcutManager.setShortcut(customNewTab, for: .newTab)
        let customEvent = keyEvent(UInt16(kVK_ANSI_T), [.command, .option])
        let resolved = shortcutManager.action(matching: customEvent)
        #expect(resolved == .newTab)
        #expect(shortcutManager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == nil)

        #expect(workspace.performShortcut(resolved!))
        #expect(workspace.tabs.count == 2)
        #expect(workspace.tabs.count == 2, "the old default combo must not have opened another tab")

        // A fresh manager from the same defaults resolves the custom combo too (Settings save → reload).
        let reloaded = ShortcutManager(userDefaults: defaults)
        #expect(reloaded.action(matching: customEvent) == .newTab)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == nil)
        #expect(reloaded.keyboardShortcut(for: .newTab) == KeyboardShortcut("t", modifiers: [.command, .option]))
    }

    // MARK: Menu/source invariants

    @Test("P2-10: FolioApp menus and MainBrowserView monitor use the dynamic ShortcutManager helpers")
    func menuAndMonitorUseDynamicHelpers() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSource = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/App/FolioApp.swift"),
            encoding: .utf8
        )
        let browserSource = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/Views/MainBrowserView.swift"),
            encoding: .utf8
        )
        let settingsSource = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/Views/SettingsView.swift"),
            encoding: .utf8
        )

        // Menus derive key equivalents dynamically instead of hardcoding the old defaults.
        #expect(appSource.contains("keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .newTab))"))
        #expect(appSource.contains("keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .closeTab))"))
        #expect(appSource.contains("keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .moveToTrash))"))
        #expect(appSource.contains("keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .undo))"))
        #expect(appSource.contains("keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .viewList))"))
        #expect(appSource.contains("keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .goBack))"))
        let dynamicShortcutCount = appSource.components(separatedBy: "keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for:").count - 1
        #expect(dynamicShortcutCount >= 24, "every configurable menu action must derive its shortcut dynamically")
        // No old hardcoded default shortcuts remain for configurable actions.
        for oldLiteral in [
            ".keyboardShortcut(\"t\", modifiers: .command)",
            ".keyboardShortcut(\"w\", modifiers: .command)",
            ".keyboardShortcut(\"o\", modifiers: .command)",
            ".keyboardShortcut(\"z\", modifiers: .command)",
            ".keyboardShortcut(.delete, modifiers: .command)",
            ".keyboardShortcut(\"j\", modifiers: .command)",
        ] {
            #expect(!appSource.contains(oldLiteral), "hardcoded shortcut must not bypass ShortcutManager: \(oldLiteral)")
        }
        // Menu actions route through the shared dispatcher.
        #expect(appSource.contains("workspace.performShortcut(.newTab)"))
        #expect(appSource.contains("workspace.performShortcut(.moveToTrash)"))
        #expect(appSource.contains("workspace.performShortcut(.openItem)"))

        // The local key monitor resolves dynamically and dispatches through performShortcut, while
        // preserving the non-ShortcutAction special cases and text-editing guards.
        #expect(browserSource.contains("workspace.shortcutManager.action(matching: event)"))
        #expect(
            browserSource.contains("performShortcut(let shortcutAction)")
                || browserSource.contains("workspace.performShortcut(shortcutAction)"),
            "matched ShortcutActions must be dispatched through performShortcut"
        )
        #expect(browserSource.contains("workspace.performShortcut(.openInTerminal)"))
        #expect(!browserSource.contains("workspace.shortcutManager.enterOpensItem"))
        #expect(!browserSource.contains("QuickLookController.shared.togglePreview(for: selected"))
        #expect(
            browserSource.contains("BrowserShortcutMonitorRouter.route("),
            "monitor decision logic must route through the dynamic-first pure router"
        )
        #expect(browserSource.contains("event.keyCode == 53 && mods.isEmpty"), "Escape overlay/cut handling preserved")
        #expect(browserSource.contains("tabSwitchIndex("), "Cmd+1..9 tab switch still handled")
        #expect(browserSource.contains("return .filterFocus"), "'/' filter focus preserved")
        #expect(browserSource.contains("return .permanentDelete"), "Cmd+Opt+Delete permanent delete preserved")
        #expect(browserSource.contains("isEditingText"), "text-editing guard preserved")
        // Dynamic ShortcutManager matching wins before the Cmd+1..9 tab fallback (R2-24 ordering).
        let dynamicMatchRange = browserSource.range(of: "let shortcutAction = workspace.shortcutManager.action(matching: event)")
        let routeRange = browserSource.range(of: "BrowserShortcutMonitorRouter.route(")
        if let dynamicMatchRange, let routeRange {
            #expect(dynamicMatchRange.lowerBound < routeRange.lowerBound, "shortcut action must be resolved before routing")
        } else {
            Issue.record("expected dynamic shortcut resolution and router invocation in MainBrowserView")
        }

        // Settings uses the live bundle identifier in the NSFileViewer confirmation copy.
        #expect(settingsSource.contains("workspace.systemIntegration.bundleIdentifier"))
        #expect(!settingsSource.contains("已写入 NSFileViewer = com.folio.filemanager"))
    }
}

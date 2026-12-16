import AppKit
import Carbon
import Foundation
import Testing
import FolioTerminalAndSystem
@testable import FolioApp

// MARK: - R2-24: local key monitor routing order
//
// `MainBrowserView`'s local key monitor must resolve and dispatch dynamic `ShortcutManager`
// actions BEFORE the hardcoded Cmd+1..9 numeric tab switching. A customized binding onto Cmd+1
// therefore wins; Cmd+1..9 only switches tabs when no ShortcutAction matched. Escape overlay /
// cancel-cut, overlay pass-through, editing guards, `/`, and Cmd+Opt+Delete are preserved.

@Suite("R2-24 main monitor shortcut routing")
@MainActor
final class R2ShortcutEventRoutingTests {
    private let suiteName: String
    nonisolated(unsafe) private let defaults: UserDefaults

    init() {
        suiteName = "R2ShortcutEventRoutingTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: Helpers

    private func manager() -> ShortcutManager {
        ShortcutManager(userDefaults: defaults)
    }

    private func keyEvent(
        _ keyCode: Int,
        _ modifiers: NSEvent.ModifierFlags = [],
        characters: String = ""
    ) -> NSEvent {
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

    private func route(
        _ event: NSEvent,
        manager: ShortcutManager,
        editing: Bool = false,
        goToPath: Bool = false,
        palette: Bool = false,
        cutting: Bool = false
    ) -> BrowserShortcutMonitorRoute {
        let shortcutAction = manager.action(matching: event)
        return BrowserShortcutMonitorRouter.route(
            for: event,
            shortcutAction: shortcutAction,
            shortcutManager: manager,
            isEditingText: editing,
            showGoToPath: goToPath,
            showCommandPalette: palette,
            isCutting: cutting
        )
    }

    private func combo(_ keyCode: Int, _ display: String, _ modifiers: KeyModifiers) -> KeyCombo {
        KeyCombo(keyCode: UInt32(keyCode), keyDisplay: display, modifiers: modifiers)
    }

    private func mainBrowserSource() throws -> String {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repoRoot = testsDir.deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/FolioApp/Views/MainBrowserView.swift"),
            encoding: .utf8
        )
    }

    // MARK: Default routing

    @Test("default monitor routes: dynamic actions, Cmd+1..9 fallback, '/', Cmd+Opt+Delete")
    func defaultRoutes() {
        let manager = manager()

        // Cmd+1..9 tab switching is the fallback when no ShortcutAction matches.
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager) == .switchTab(0))
        #expect(route(keyEvent(kVK_ANSI_5, [.command], characters: "5"), manager: manager) == .switchTab(4))
        #expect(route(keyEvent(kVK_ANSI_9, [.command], characters: "9"), manager: manager) == .switchTab(8))

        // Dynamic ShortcutManager actions.
        #expect(route(keyEvent(kVK_ANSI_T, [.command], characters: "t"), manager: manager) == .performShortcut(.newTab))
        #expect(route(keyEvent(kVK_Space, [], characters: " "), manager: manager) == .performShortcut(.quickLook))
        #expect(route(keyEvent(kVK_Return), manager: manager) == .performShortcut(.renameItem))
        #expect(route(keyEvent(kVK_ANSI_O, [.command], characters: "o"), manager: manager) == .performShortcut(.openItem))
        #expect(route(keyEvent(kVK_Delete, [.command]), manager: manager) == .performShortcut(.moveToTrash))
        #expect(route(keyEvent(kVK_ANSI_R, [.command, .shift], characters: "r"), manager: manager) == .performShortcut(.batchRename))
        #expect(route(keyEvent(kVK_ANSI_Grave, [.control], characters: "`"), manager: manager) == .performShortcut(.openInTerminal))

        // Non-ShortcutAction fallbacks.
        #expect(route(keyEvent(kVK_ANSI_Slash, [], characters: "/"), manager: manager) == .filterFocus)
        #expect(route(keyEvent(kVK_Delete, [.command, .option]), manager: manager) == .permanentDelete)
        // Cmd+D duplicate is not handled by the monitor; it stays unmanaged and passes through.
        #expect(route(keyEvent(kVK_ANSI_D, [.command], characters: "d"), manager: manager) == .passThrough)
        // Unrelated key passes through.
        #expect(route(keyEvent(kVK_ANSI_A, [], characters: "a"), manager: manager) == .passThrough)
    }

    // MARK: Dynamic wins over Cmd+1..9

    @Test("a ShortcutAction bound to Cmd+1..9 is dispatched before numeric tab switching")
    func dynamicWinsOverNumericTabSwitch() {
        let manager = manager()
        // Bind newTab onto Cmd+1.
        manager.setShortcut(combo(kVK_ANSI_1, "1", [.command]), for: .newTab)
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager) == .performShortcut(.newTab))
        // Unclaimed numeric shortcuts still switch tabs.
        #expect(route(keyEvent(kVK_ANSI_2, [.command], characters: "2"), manager: manager) == .switchTab(1))
        // The old Cmd+T default is now unbound: it must no longer trigger newTab (and is not a digit).
        #expect(route(keyEvent(kVK_ANSI_T, [.command], characters: "t"), manager: manager) == .passThrough)

        // A different action claimed for Cmd+2 takes precedence too.
        manager.setShortcut(combo(kVK_ANSI_2, "2", [.command]), for: .closeTab)
        #expect(route(keyEvent(kVK_ANSI_2, [.command], characters: "2"), manager: manager) == .performShortcut(.closeTab))
        #expect(route(keyEvent(kVK_ANSI_3, [.command], characters: "3"), manager: manager) == .switchTab(2))

        // Rebinding back to defaults restores Cmd+1..9 switching and Cmd+T newTab.
        manager.resetAllToDefaults()
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager) == .switchTab(0))
        #expect(route(keyEvent(kVK_ANSI_T, [.command], characters: "t"), manager: manager) == .performShortcut(.newTab))
    }

    @Test("rebinding newTab to Cmd+Opt+T: old Cmd+T no longer dispatches, new combo does")
    func rebindNewTabMonitor() {
        let manager = manager()
        manager.setShortcut(combo(kVK_ANSI_T, "T", [.command, .option]), for: .newTab)
        #expect(route(keyEvent(kVK_ANSI_T, [.command], characters: "t"), manager: manager) == .passThrough)
        #expect(route(keyEvent(kVK_ANSI_T, [.command, .option], characters: "t"), manager: manager) == .performShortcut(.newTab))
        // Cmd+1 still switches tabs because nothing claimed it.
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager) == .switchTab(0))
    }

    // MARK: Escape / overlays / editing guards

    @Test("Escape closes overlays or cancels ghost cut; overlays swallow other keys")
    func escapeAndOverlays() {
        let manager = manager()
        let escape = keyEvent(kVK_Escape)

        #expect(route(escape, manager: manager, goToPath: true) == .closeGoToPath)
        #expect(route(escape, manager: manager, palette: true) == .closeCommandPalette)
        #expect(route(escape, manager: manager, goToPath: true, palette: true) == .closeGoToPath)
        #expect(route(escape, manager: manager, cutting: true) == .cancelCut)
        // Escape while typing does not cancel cut state.
        #expect(route(escape, manager: manager, editing: true, cutting: true) == .passThrough)
        // Escape without overlay/cut falls through to dynamic/fallback (no action -> pass through).
        #expect(route(escape, manager: manager) == .passThrough)

        // An open overlay swallows global shortcuts and numeric tab switches.
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager, goToPath: true) == .passThrough)
        #expect(route(keyEvent(kVK_ANSI_T, [.command], characters: "t"), manager: manager, palette: true) == .passThrough)
        #expect(route(keyEvent(kVK_Space, [], characters: " "), manager: manager, goToPath: true) == .passThrough)
    }

    @Test("editing guards: bare-key actions and Cmd+C pass through; Ctrl+` still dispatches; Cmd+1..9 preserved unless claimed")
    func editingGuards() {
        let manager = manager()

        // Default Cmd+1 switches tabs while editing text (no action claimed it).
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager, editing: true) == .switchTab(0))
        // Bare-key actions are skipped while typing.
        #expect(route(keyEvent(kVK_Return), manager: manager, editing: true) == .passThrough)
        #expect(route(keyEvent(kVK_Space, [], characters: " "), manager: manager, editing: true) == .passThrough)
        // Standard text editing shortcuts pass through to the field.
        #expect(route(keyEvent(kVK_ANSI_C, [.command], characters: "c"), manager: manager, editing: true) == .passThrough)
        #expect(route(keyEvent(kVK_ANSI_V, [.command], characters: "v"), manager: manager, editing: true) == .passThrough)
        // Modifier shortcut safe while editing (default Ctrl+` toggles embedded terminal).
        #expect(route(keyEvent(kVK_ANSI_Grave, [.control], characters: "`"), manager: manager, editing: true) == .performShortcut(.openInTerminal))
        // '/' while editing types into the field instead of focusing the filter.
        #expect(route(keyEvent(kVK_ANSI_Slash, [], characters: "/"), manager: manager, editing: true) == .passThrough)
        // Cmd+Opt+Delete does not steal delete while editing.
        #expect(route(keyEvent(kVK_Delete, [.command, .option]), manager: manager, editing: true) == .passThrough)

        // If an action claimed Cmd+1, the editing guard blocks it AND blocks the numeric fallback.
        manager.setShortcut(combo(kVK_ANSI_1, "1", [.command]), for: .newTab)
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager, editing: true) == .passThrough)
        #expect(route(keyEvent(kVK_ANSI_1, [.command], characters: "1"), manager: manager, editing: false) == .performShortcut(.newTab))
    }

    // MARK: Source wiring / ordering invariant + Inspector refreshEpoch forwarding

    @Test("MainBrowserView monitor uses the pure router with dynamic action resolution before the numeric tab fallback")
    func monitorSourceOrdering() throws {
        let source = try mainBrowserSource()
        #expect(source.contains("let route = BrowserShortcutMonitorRouter.route("))
        #expect(source.contains("case .switchTab(let index):"))
        #expect(source.contains("case .performShortcut(let shortcutAction):"))

        // The monitor resolves the dynamic action first and then asks the pure router (which owns
        // the Cmd+1..9 fallback), so a configured binding always precedes numeric tab switching.
        let actionRange = try #require(
            source.range(of: "let shortcutAction = workspace.shortcutManager.action(matching: event)")
        )
        let routeRange = try #require(source.range(of: "let route = BrowserShortcutMonitorRouter.route("))
        #expect(actionRange.lowerBound < routeRange.lowerBound, "dynamic resolution must happen before routing")

        let startRange = try #require(source.range(of: "static func route("))
        let remainder = source[startRange.lowerBound...]
        let endRange = try #require(remainder.range(of: "private static func tabSwitchIndex"))
        let routerBody = String(remainder[..<endRange.lowerBound])
        let dynamicDispatchRange = try #require(routerBody.range(of: "if let shortcutAction {"))
        let lastTabRange = try #require(
            routerBody.range(of: "tabSwitchIndex(mods: mods, characters: chars)", options: .backwards)
        )
        #expect(
            dynamicDispatchRange.lowerBound < lastTabRange.lowerBound,
            "dynamic ShortcutAction dispatch must happen before the Cmd+1..9 tab fallback"
        )
    }

    @Test("MainBrowserView forwards the active pane's refreshEpoch to InspectorView")
    func inspectorRefreshEpochForwarding() throws {
        let source = try mainBrowserSource()
        #expect(source.contains("refreshEpoch: workspace.activePane.refreshEpoch"))
    }
}

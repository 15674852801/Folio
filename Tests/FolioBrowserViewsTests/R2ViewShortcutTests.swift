import AppKit
import Carbon
import Foundation
import SwiftUI
import Testing
import FolioCore
import FolioTerminalAndSystem
@testable import FolioBrowserViews

// MARK: - R2-24: browser views honor dynamic ShortcutManager bindings
//
// The three views used to hardcode Space (Quick Look), Return/F2 (open/rename), Cmd+O, Cmd+Opt+C,
// Cmd+C/X/V/I, Cmd+Shift+R, Cmd+Delete. After rebinding or resetting these actions, the old
// hardcoded combos still fired. Views now resolve every managed key through the shared
// `BrowserViewShortcutResolver` + `BrowserViewShortcutRouter`, so only the currently configured
// combo triggers an action.

@Suite("R2-24 view shortcut routing")
@MainActor
final class R2ViewShortcutTests {
    private let suiteName: String
    nonisolated(unsafe) private let defaults: UserDefaults

    init() {
        suiteName = "R2ViewShortcutTests-\(UUID().uuidString)"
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

    private func combo(_ keyCode: Int, _ display: String, _ modifiers: KeyModifiers) -> KeyCombo {
        KeyCombo(keyCode: UInt32(keyCode), keyDisplay: display, modifiers: modifiers)
    }

    private func source(_ fileName: String) throws -> String {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repoRoot = testsDir.deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/FolioBrowserViews/\(fileName)"),
            encoding: .utf8
        )
    }

    private func slice(_ source: String, from start: String, to end: String) throws -> String {
        let startRange = try #require(source.range(of: start))
        let remainder = source[startRange.lowerBound...]
        let endRange = try #require(remainder.range(of: end))
        return String(remainder[..<endRange.lowerBound])
    }

    // MARK: Default resolution

    @Test("default shortcuts resolve through the shared resolver for all view-managed actions")
    func defaultResolutions() {
        let manager = manager()
        #expect(manager.enterKeyPreset == .macOSClassic)

        let cases: [(NSEvent, ShortcutAction)] = [
            (keyEvent(kVK_Space), .quickLook),
            (keyEvent(kVK_Return), .renameItem),
            (keyEvent(kVK_ANSI_O, [.command]), .openItem),
            (keyEvent(kVK_ANSI_C, [.command]), .copyItems),
            (keyEvent(kVK_ANSI_X, [.command]), .cutItems),
            (keyEvent(kVK_ANSI_V, [.command]), .pasteItems),
            (keyEvent(kVK_ANSI_C, [.command, .option]), .copyAbsolutePath),
            (keyEvent(kVK_ANSI_I, [.command]), .showInspectorInfo),
            (keyEvent(kVK_ANSI_R, [.command, .shift]), .batchRename),
            (keyEvent(kVK_Delete, [.command]), .moveToTrash),
            (keyEvent(kVK_ANSI_T, [.command]), .newTab)
        ]
        for (event, expected) in cases {
            #expect(BrowserViewShortcutResolver.action(for: event, manager: manager) == expected)
            #expect(manager.action(matching: event) == expected, "resolver must match ShortcutManager")
        }

        // Efficiency preset: Return opens the item and F2 renames; Cmd+O is no longer bound.
        manager.enterKeyPreset = .efficiency
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Return), manager: manager) == .openItem)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_F2), manager: manager) == .renameItem)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_O, [.command]), manager: manager) == nil)
    }

    @Test("shared plan mapping covers every view-managed action and respects selection requirements")
    func planMapping() {
        #expect(BrowserViewShortcutRouter.plan(for: .quickLook, selectedCount: 1) == .quickLook)
        #expect(BrowserViewShortcutRouter.plan(for: .quickLook, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .openItem, selectedCount: 1) == .open)
        #expect(BrowserViewShortcutRouter.plan(for: .openItem, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 1) == .renameInline)
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 2) == .batchRename)
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .batchRename, selectedCount: 2) == .batchRename)
        #expect(BrowserViewShortcutRouter.plan(for: .batchRename, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .cutItems, selectedCount: 1) == .cut)
        #expect(BrowserViewShortcutRouter.plan(for: .cutItems, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .copyItems, selectedCount: 1) == .copy)
        #expect(BrowserViewShortcutRouter.plan(for: .copyItems, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .pasteItems, selectedCount: 0) == .paste)
        #expect(BrowserViewShortcutRouter.plan(for: .pasteItems, selectedCount: 3) == .paste)
        #expect(BrowserViewShortcutRouter.plan(for: .copyAbsolutePath, selectedCount: 0) == .copyAbsolutePath)
        #expect(BrowserViewShortcutRouter.plan(for: .copyAbsolutePath, selectedCount: 2) == .copyAbsolutePath)
        #expect(BrowserViewShortcutRouter.plan(for: .showInspectorInfo, selectedCount: 1) == .showInspector)
        #expect(BrowserViewShortcutRouter.plan(for: .showInspectorInfo, selectedCount: 0) == nil)
        #expect(BrowserViewShortcutRouter.plan(for: .moveToTrash, selectedCount: 1) == .moveToTrash)
        #expect(BrowserViewShortcutRouter.plan(for: .moveToTrash, selectedCount: 0) == nil)

        // Workspace/menu-owned actions are not handled by the browser views.
        for action in [ShortcutAction.newTab, .closeTab, .goBack, .goForward, .goUp, .toggleSidebar, .toggleInspector, .undo, .redo] {
            #expect(BrowserViewShortcutRouter.plan(for: action, selectedCount: 2) == nil, "\(action) is workspace-owned")
        }
    }

    // MARK: Rebinding / resetting

    @Test("rebinding quickLook to Cmd+Q: old Space stops triggering, new combo resolves, reset restores Space")
    func rebindQuickLook() {
        let manager = manager()
        let custom = combo(kVK_ANSI_Q, "Q", [.command])
        manager.setShortcut(custom, for: .quickLook)
        #expect(manager.isCustomized(.quickLook))

        // Old hardcoded Space no longer maps to Quick Look.
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Space), manager: manager) == nil)
        // New combo maps to Quick Look and still produces the view plan.
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_Q, [.command]), manager: manager) == .quickLook)
        #expect(BrowserViewShortcutRouter.plan(for: .quickLook, selectedCount: 1) == .quickLook)

        // SwiftUI key mapping (Miller) honors the same override.
        #expect(BrowserViewShortcutResolver.action(matchingKey: .space, modifiers: [], manager: manager) == nil)
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("q"),
                modifiers: [.command],
                manager: manager
            ) == .quickLook
        )

        manager.resetShortcut(for: .quickLook)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Space), manager: manager) == .quickLook)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_Q, [.command]), manager: manager) == nil)
    }

    @Test("rebinding renameItem to Cmd+R: old Return/F2 stop triggering; reset and Enter preset restore defaults")
    func rebindRename() {
        let manager = manager()
        manager.setShortcut(combo(kVK_ANSI_R, "R", [.command]), for: .renameItem)

        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Return), manager: manager) == nil)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_F2), manager: manager) == nil)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_R, [.command]), manager: manager) == .renameItem)
        #expect(BrowserViewShortcutResolver.action(matchingKey: .return, modifiers: [], manager: manager) == nil)
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("r"),
                modifiers: [.command],
                manager: manager
            ) == .renameItem
        )
        // Multi-selection rename still maps to the batch plan.
        #expect(BrowserViewShortcutRouter.plan(for: .renameItem, selectedCount: 2) == .batchRename)

        manager.resetShortcut(for: .renameItem)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Return), manager: manager) == .renameItem)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_R, [.command]), manager: manager) == nil)

        // Enter preset switch clears overrides and changes Return/F2 mapping.
        manager.enterKeyPreset = .efficiency
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Return), manager: manager) == .openItem)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_F2), manager: manager) == .renameItem)
        #expect(BrowserViewShortcutResolver.action(matchingKey: .return, modifiers: [], manager: manager) == .openItem)
    }

    @Test("rebinding moveToTrash to Cmd+Shift+E: old Cmd+Delete stops triggering, new combo resolves")
    func rebindMoveToTrash() {
        let manager = manager()
        manager.setShortcut(combo(kVK_ANSI_E, "E", [.command, .shift]), for: .moveToTrash)

        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Delete, [.command]), manager: manager) == nil)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_E, [.command, .shift]), manager: manager) == .moveToTrash)
        #expect(BrowserViewShortcutRouter.plan(for: .moveToTrash, selectedCount: 1) == .moveToTrash)

        // Cmd+Opt+Delete is not a ShortcutAction; the manager never claims it (views keep it unmanaged).
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_Delete, [.command, .option]), manager: manager) == nil)
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("e"),
                modifiers: [.command, .shift],
                manager: manager
            ) == .moveToTrash
        )
    }

    @Test("rebinding newTab to Cmd+Opt+T: old Cmd+T stops matching; newTab stays workspace-owned in views")
    func rebindNewTab() {
        let manager = manager()
        manager.setShortcut(combo(kVK_ANSI_T, "T", [.command, .option]), for: .newTab)

        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_T, [.command]), manager: manager) == nil)
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_T, [.command, .option]), manager: manager) == .newTab)
        // Cmd+1..9 are not ShortcutActions; the monitor handles them as a fallback.
        #expect(BrowserViewShortcutResolver.action(for: keyEvent(kVK_ANSI_1, [.command]), manager: manager) == nil)
        // Views do not perform tab creation; the workspace monitor owns it.
        #expect(BrowserViewShortcutRouter.plan(for: .newTab, selectedCount: 2) == nil)
    }

    // MARK: SwiftUI key-press mapping (Miller)

    @Test("SwiftUI key mapping covers Space, Return, custom letter combos, and ignores non-ShortcutActions")
    func swiftUIKeyMapping() {
        let manager = manager()

        #expect(BrowserViewShortcutResolver.action(matchingKey: .space, modifiers: [], manager: manager) == .quickLook)
        #expect(BrowserViewShortcutResolver.action(matchingKey: .return, modifiers: [], manager: manager) == .renameItem)
        #expect(BrowserViewShortcutResolver.action(matchingKey: .downArrow, modifiers: [], manager: manager) == nil)
        #expect(BrowserViewShortcutResolver.action(matchingKey: .upArrow, modifiers: [], manager: manager) == nil)
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("o"),
                modifiers: [.command],
                manager: manager
            ) == .openItem
        )
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("c"),
                modifiers: [.command, .option],
                manager: manager
            ) == .copyAbsolutePath
        )
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("r"),
                modifiers: [.command, .shift],
                manager: manager
            ) == .batchRename
        )
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("R"),
                modifiers: [.command, .shift],
                manager: manager
            ) == .batchRename,
            "letter key equivalents match case-insensitively (Shift is carried by modifiers)"
        )
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("i"),
                modifiers: [.command],
                manager: manager
            ) == .showInspectorInfo
        )
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("t"),
                modifiers: [.command],
                manager: manager
            ) == .newTab
        )
        // Cmd+D duplicate and Cmd+1..9 tab switching are not ShortcutActions.
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("d"),
                modifiers: [.command],
                manager: manager
            ) == nil
        )
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("1"),
                modifiers: [.command],
                manager: manager
            ) == nil
        )
        // Wrong modifier set does not match.
        #expect(BrowserViewShortcutResolver.action(matchingKey: .space, modifiers: [.command], manager: manager) == nil)

        manager.enterKeyPreset = .efficiency
        #expect(BrowserViewShortcutResolver.action(matchingKey: .return, modifiers: [], manager: manager) == .openItem)

        // Custom unmodified letter binding works through SwiftUI key mapping.
        manager.setShortcut(combo(kVK_ANSI_Q, "Q", []), for: .quickLook)
        #expect(BrowserViewShortcutResolver.action(matchingKey: .space, modifiers: [], manager: manager) == nil)
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("q"),
                modifiers: [],
                manager: manager
            ) == .quickLook
        )
        #expect(
            BrowserViewShortcutResolver.action(
                matchingKey: KeyEquivalent("q"),
                modifiers: [.command],
                manager: manager
            ) == nil
        )
    }

    // MARK: Source invariants

    @Test("views route managed keys through the dynamic router and contain no hardcoded managed handlers")
    func viewSourcesHaveNoHardcodedManagedHandlers() throws {
        let list = try source("HierarchicalListView.swift")
        let grid = try source("IconGridView.swift")
        let miller = try source("MillerColumnsView.swift")

        let managedDelegateCalls = [
            "browserQuickLook", "browserOpen(", "browserCut(", "browserCopy(",
            "browserPaste(", "browserTrash(", "browserShowInspector",
            "browserRequestBatchRename", "browserCopyAbsolutePath"
        ]

        for (name, text) in [("list", list), ("grid", grid), ("miller", miller)] {
            #expect(text.contains("BrowserViewShortcutResolver.action("), "\(name): dynamic resolver")
            #expect(text.contains("BrowserViewShortcutRouter.plan("), "\(name): shared plan")
            #expect(text.contains("performShortcutPlan"), "\(name): plan executor")
            #expect(!text.contains("event.keyCode == 49"), "\(name): no hardcoded Space")
            #expect(!text.contains("event.keyCode == 36"), "\(name): no hardcoded Return")
            #expect(!text.contains("event.keyCode == 76"), "\(name): no hardcoded keypad Enter")
            #expect(!text.contains("event.keyCode == 120"), "\(name): no hardcoded F2")
            #expect(!text.contains("chars == \"o\""), "\(name): no hardcoded Cmd+O")
            #expect(!text.contains("chars == \"r\""), "\(name): no hardcoded Cmd+Shift+R")
            #expect(!text.contains("case \"c\":"), "\(name): no hardcoded Cmd+C")
            #expect(!text.contains("case \"x\":"), "\(name): no hardcoded Cmd+X")
            #expect(!text.contains("case \"v\":"), "\(name): no hardcoded Cmd+V")
            #expect(!text.contains("case \"i\":"), "\(name): no hardcoded Cmd+I")
        }

        // List/grid: managed delegate calls live only in the plan executor; handleKeyDown keeps
        // only unmanaged duplicate + permanent delete (plus list arrow navigation).
        for (name, text) in [("list", list), ("grid", grid)] {
            let keyHandler = try slice(text, from: "func handleKeyDown", to: "private func performShortcutPlan")
            for call in managedDelegateCalls {
                #expect(!keyHandler.contains(call), "\(name): managed \(call) must not be hardcoded in handleKeyDown")
            }
            #expect(keyHandler.contains("browserDuplicate"), "\(name): Cmd+D duplicate remains unmanaged")
            #expect(keyHandler.contains("browserDeletePermanently"), "\(name): Cmd+Opt+Delete remains unmanaged")
        }
        #expect(try slice(list, from: "func handleKeyDown", to: "private func performShortcutPlan").contains("toggleExpansionAnimated"))

        // Miller: the single SwiftUI key handler delegates managed actions to the plan executor,
        // and hardcoded Space/Return key handlers are gone.
        #expect(!miller.contains(".onKeyPress(.space)"))
        #expect(!miller.contains(".onKeyPress(.return)"))
        #expect(miller.contains(".onKeyPress(phases: .down)"))
        #expect(miller.contains("matchingKey:"))
        let millerKeyHandler = try slice(miller, from: "private func handleKeyPress", to: "private func performShortcutPlan")
        for call in managedDelegateCalls {
            #expect(!millerKeyHandler.contains(call), "miller: managed \(call) must not be hardcoded in handleKeyPress")
        }
        #expect(millerKeyHandler.contains("stepVertical"))
        #expect(millerKeyHandler.contains("stepHorizontal"))
        #expect(millerKeyHandler.contains("BrowserViewShortcutResolver.action("))
    }
}

import AppKit
import Carbon
import Foundation
import SwiftUI
import Testing
import FolioTerminalAndSystem

// MARK: - P2-10 Regression: custom shortcuts persist and route through ShortcutManager
//
// After saving custom shortcuts in Settings, `ShortcutManager.action(matching:)` (used by the
// local key monitor) and `keyboardShortcut(for:)` (used by the menu bar) must reflect the saved
// overrides, and a fresh manager loaded from the same UserDefaults must resolve them too.
// Conflicts keep `allCases` priority order; the Enter-key preset behavior is unchanged.

@Suite("ShortcutManager routing & persistence (P2-10)")
@MainActor
final class ShortcutRoutingTests {
    private let suiteName: String
    /// `UserDefaults` is not `Sendable`; the suite's `deinit` is nonisolated, so allow cleanup to
    /// remove the isolated test domain without tripping Swift 6 actor-isolation diagnostics.
    nonisolated(unsafe) private let defaults: UserDefaults

    init() {
        suiteName = "ShortcutRoutingTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: Helpers

    private func keyEvent(
        _ keyCode: UInt16,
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
            keyCode: keyCode
        )!
    }

    private func combo(_ keyCode: Int, _ display: String, _ modifiers: KeyModifiers) -> KeyCombo {
        KeyCombo(keyCode: UInt32(keyCode), keyDisplay: display, modifiers: modifiers)
    }

    private var customNewTab: KeyCombo {
        combo(kVK_ANSI_T, "T", [.command, .option])
    }
    private var customCloseTab: KeyCombo {
        combo(kVK_ANSI_W, "W", [.command, .option])
    }
    private var customRenameItem: KeyCombo {
        combo(kVK_ANSI_R, "R", [.command, .option])
    }

    // MARK: Persistence & routing

    @Test("P2-10: custom newTab/closeTab/renameItem persist and a fresh manager routes the new combos")
    func customShortcutsPersistAndRoute() {
        let manager = ShortcutManager(userDefaults: defaults)
        manager.setShortcut(customNewTab, for: .newTab)
        manager.setShortcut(customCloseTab, for: .closeTab)
        manager.setShortcut(customRenameItem, for: .renameItem)
        #expect(manager.isCustomized(.newTab))
        #expect(manager.isCustomized(.closeTab))
        #expect(manager.isCustomized(.renameItem))

        // Custom combos resolve to their actions.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command, .option])) == .newTab)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command, .option])) == .closeTab)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_R), [.command, .option])) == .renameItem)
        // Old default combos no longer match.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == nil)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command])) == nil)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_Return))) == nil)
        // Unrelated irrelevant flags (e.g. Caps Lock) are ignored when matching.
        #expect(
            manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command, .option, .capsLock])) == .newTab
        )

        // A fresh manager loaded from the same UserDefaults suite sees the persisted overrides.
        let reloaded = ShortcutManager(userDefaults: defaults)
        #expect(reloaded.shortcut(for: .newTab) == customNewTab)
        #expect(reloaded.shortcut(for: .closeTab) == customCloseTab)
        #expect(reloaded.shortcut(for: .renameItem) == customRenameItem)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command, .option])) == .newTab)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command, .option])) == .closeTab)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_R), [.command, .option])) == .renameItem)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == nil)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command])) == nil)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Return))) == nil)
    }

    @Test("P2-10: resetShortcut / resetAllToDefaults restore default combos and persist the reset")
    func resetRestoresDefaultCombos() {
        let manager = ShortcutManager(userDefaults: defaults)
        manager.setShortcut(customNewTab, for: .newTab)
        manager.setShortcut(customCloseTab, for: .closeTab)

        manager.resetShortcut(for: .newTab)
        #expect(!manager.isCustomized(.newTab))
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == .newTab)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command, .option])) == nil)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command, .option])) == .closeTab)

        manager.resetAllToDefaults()
        #expect(!manager.isCustomized(.closeTab))
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command])) == .closeTab)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command, .option])) == nil)

        let reloaded = ShortcutManager(userDefaults: defaults)
        #expect(reloaded.customOverrides.isEmpty)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == .newTab)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command])) == .closeTab)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Return))) == .renameItem)
    }

    // MARK: Enter-key preset behavior

    @Test("P2-10: Enter-key preset behavior is unchanged and persisted")
    func enterKeyPresetBehavior() {
        let manager = ShortcutManager(userDefaults: defaults)
        #expect(manager.enterKeyPreset == .macOSClassic)
        // macOS Classic: Return renames, Cmd+O opens, F2 is unbound.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_Return))) == .renameItem)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_O), [.command])) == .openItem)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_F2))) == nil)

        // Switching presets clears explicit overrides on openItem/renameItem so the preset takes effect.
        manager.setShortcut(customRenameItem, for: .renameItem)
        #expect(manager.isCustomized(.renameItem))
        manager.enterKeyPreset = .efficiency
        #expect(!manager.isCustomized(.renameItem))
        #expect(!manager.isCustomized(.openItem))
        // Efficiency: Return opens, F2 renames, Cmd+O is unbound.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_Return))) == .openItem)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_F2))) == .renameItem)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_O), [.command])) == nil)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_R), [.command, .option])) == nil)

        // Preset choice persists across manager reloads.
        let reloaded = ShortcutManager(userDefaults: defaults)
        #expect(reloaded.enterKeyPreset == .efficiency)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Return))) == .openItem)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_F2))) == .renameItem)

        // Switching back restores classic behavior.
        reloaded.enterKeyPreset = .macOSClassic
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Return))) == .renameItem)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_O), [.command])) == .openItem)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_F2))) == nil)
    }

    // MARK: Conflicts & override normalization

    @Test("P2-10: conflicting custom combos resolve by allCases order; setting default removes override")
    func conflictOrderAndNormalization() {
        let manager = ShortcutManager(userDefaults: defaults)

        // closeTab customized to newTab's default Cmd+T: newTab is earlier in allCases → newTab wins.
        let cmdT = combo(kVK_ANSI_T, "T", [.command])
        manager.setShortcut(cmdT, for: .closeTab)
        #expect(manager.isCustomized(.closeTab))
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == .newTab)

        // newTab customized to closeTab's default Cmd+W: newTab is earlier in allCases → newTab wins.
        let cmdW = combo(kVK_ANSI_W, "W", [.command])
        manager.setShortcut(cmdW, for: .newTab)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command])) == .newTab)
        // Cmd+T no longer matches anything (newTab moved to Cmd+W; closeTab still overridden to Cmd+T?
        // both match the same combo but its action was superseded above; Cmd+T should still map to
        // closeTab because its override remains).
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == .closeTab)

        // Setting a combo equal to the action's default removes the override instead of storing it.
        manager.setShortcut(cmdW, for: .closeTab)
        #expect(!manager.isCustomized(.closeTab))
        #expect(manager.shortcut(for: .closeTab) == cmdW)
        // Cmd+T is now unbound again.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_T), [.command])) == nil)
        // Cmd+W still resolves to newTab (earlier in allCases), even though closeTab's default is Cmd+W.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_W), [.command])) == .newTab)
    }

    // MARK: Menu key-equivalent mapping

    @Test("R2-24: rebinding Quick Look / Move to Trash persists; old defaults stop matching and reset restores them")
    func rebindQuickLookAndMoveToTrashPersistAcrossReload() {
        let manager = ShortcutManager(userDefaults: defaults)
        let customQuickLook = combo(kVK_ANSI_P, "P", [.command, .option])
        let customMoveToTrash = combo(kVK_ANSI_E, "E", [.command, .shift])
        manager.setShortcut(customQuickLook, for: .quickLook)
        manager.setShortcut(customMoveToTrash, for: .moveToTrash)

        // New combinations resolve to the rebound actions.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_P), [.command, .option])) == .quickLook)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_ANSI_E), [.command, .shift])) == .moveToTrash)
        // The old hardcoded defaults (Space / Cmd+Delete) must no longer trigger the rebound actions.
        #expect(manager.action(matching: keyEvent(UInt16(kVK_Space))) == nil)
        #expect(manager.action(matching: keyEvent(UInt16(kVK_Delete), [.command])) == nil)

        // Persisted overrides survive a manager reload (app restart).
        let reloaded = ShortcutManager(userDefaults: defaults)
        #expect(reloaded.isCustomized(.quickLook))
        #expect(reloaded.isCustomized(.moveToTrash))
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_P), [.command, .option])) == .quickLook)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_E), [.command, .shift])) == .moveToTrash)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Space))) == nil)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Delete), [.command])) == nil)

        // Resetting restores the original defaults and stops matching the custom combinations.
        reloaded.resetShortcut(for: .quickLook)
        reloaded.resetShortcut(for: .moveToTrash)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Space))) == .quickLook)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_Delete), [.command])) == .moveToTrash)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_P), [.command, .option])) == nil)
        #expect(reloaded.action(matching: keyEvent(UInt16(kVK_ANSI_E), [.command, .shift])) == nil)
    }

    @Test("P2-10: SwiftUI menu key-equivalent mapping covers defaults and returns nil for F2")
    func menuKeyEquivalentMapping() {
        let manager = ShortcutManager(userDefaults: defaults)

        #expect(manager.shortcut(for: .newTab).swiftUIKeyEquivalent == KeyEquivalent("t"))
        #expect(manager.keyboardShortcut(for: .newTab) == KeyboardShortcut("t", modifiers: .command))
        #expect(manager.keyboardShortcut(for: .closeTab) == KeyboardShortcut("w", modifiers: .command))
        #expect(manager.keyboardShortcut(for: .toggleDualPane) == KeyboardShortcut("\\", modifiers: .command))
        #expect(manager.keyboardShortcut(for: .goUp) == KeyboardShortcut(.upArrow, modifiers: .command))
        #expect(manager.keyboardShortcut(for: .moveToTrash) == KeyboardShortcut(.delete, modifiers: .command))
        #expect(manager.keyboardShortcut(for: .quickLook) == KeyboardShortcut(.space, modifiers: []))
        #expect(manager.keyboardShortcut(for: .renameItem) == KeyboardShortcut(.return, modifiers: []))
        #expect(manager.keyboardShortcut(for: .openItem) == KeyboardShortcut("o", modifiers: .command))

        // F2 cannot be represented as a SwiftUI menu key equivalent: menus omit it while the local
        // key monitor still dispatches it dynamically.
        let f2 = KeyCombo(keyCode: UInt32(kVK_F2), keyDisplay: "F2", modifiers: [])
        #expect(f2.swiftUIKeyEquivalent == nil)
        #expect(f2.swiftUIKeyboardShortcut == nil)
        manager.enterKeyPreset = .efficiency
        #expect(manager.shortcut(for: .renameItem).keyCode == UInt32(kVK_F2))
        #expect(manager.keyboardShortcut(for: .renameItem) == nil)
        #expect(manager.keyboardShortcut(for: .openItem) == KeyboardShortcut(.return, modifiers: []))

        // Custom overrides are reflected immediately in the menu mapping.
        manager.setShortcut(customNewTab, for: .newTab)
        #expect(manager.keyboardShortcut(for: .newTab) == KeyboardShortcut("t", modifiers: [.command, .option]))
        #expect(manager.keyboardShortcut(for: .closeTab) == KeyboardShortcut("w", modifiers: .command))
        manager.resetShortcut(for: .newTab)
        #expect(manager.keyboardShortcut(for: .newTab) == KeyboardShortcut("t", modifiers: .command))

        // Forward-delete and function keys are handled as expected.
        let forwardDelete = KeyCombo(keyCode: UInt32(kVK_ForwardDelete), keyDisplay: "⌦", modifiers: [.command])
        #expect(forwardDelete.swiftUIKeyEquivalent == .deleteForward)
        for functionKey in [kVK_F1, kVK_F2, kVK_F5, kVK_F12] {
            let combo = KeyCombo(
                keyCode: UInt32(functionKey),
                keyDisplay: KeyCombo.displayName(forKeyCode: UInt32(functionKey)) ?? "",
                modifiers: []
            )
            #expect(combo.swiftUIKeyEquivalent == nil)
        }
    }
}

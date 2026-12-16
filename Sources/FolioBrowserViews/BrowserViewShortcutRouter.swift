import AppKit
import SwiftUI
import FolioTerminalAndSystem

// MARK: - Shortcut Resolution for Browser Views

/// Resolves the active `ShortcutAction` for a keyboard event or a SwiftUI key press using the
/// injected `ShortcutManager`, so browser views honor customized/unbound shortcuts instead of
/// hardcoded keys.
public enum BrowserViewShortcutResolver {
    /// Resolves the action for an AppKit key-down event through `ShortcutManager`'s own matching
    /// (honoring custom overrides and the active Enter-key preset).
    @MainActor
    public static func action(for event: NSEvent, manager: ShortcutManager = .shared) -> ShortcutAction? {
        manager.action(matching: event)
    }

    /// Resolves the action for a SwiftUI `KeyPress` key/modifier pair (used by Miller's
    /// `.onKeyPress`) by comparing against each action's current `KeyCombo`.
    ///
    /// This is the SwiftUI-key equivalent of `ShortcutManager.action(matching:)`: F2 and other
    /// non-character keys map to `nil` here and are dispatched through the AppKit key monitor.
    @MainActor
    public static func action(
        matchingKey key: KeyEquivalent,
        modifiers: EventModifiers = [],
        manager: ShortcutManager = .shared
    ) -> ShortcutAction? {
        let normalizedModifiers = modifiers.intersection([.command, .option, .control, .shift])
        for action in ShortcutAction.allCases {
            let combo = manager.shortcut(for: action)
            guard combo.modifiers.swiftUIModifiers == normalizedModifiers else { continue }
            guard let equivalent = combo.swiftUIKeyEquivalent else { continue }
            if keyEquivalentsMatch(equivalent, key) {
                return action
            }
        }
        return nil
    }

    private static func keyEquivalentsMatch(_ lhs: KeyEquivalent, _ rhs: KeyEquivalent) -> Bool {
        if lhs == rhs { return true }
        // Letter key equivalents may arrive with different casing depending on Shift; the
        // modifiers check above already distinguishes Shift, so compare characters
        // case-insensitively.
        return lhs.character.lowercased() == rhs.character.lowercased()
    }
}

// MARK: - View-side Shortcut Plans

/// Operation a browser view performs for a configured `ShortcutAction`.
public enum BrowserViewShortcutPlan: Equatable, Sendable {
    case quickLook
    case open
    case renameInline
    case batchRename
    case cut
    case copy
    case paste
    case copyAbsolutePath
    case showInspector
    case moveToTrash
}

/// Pure mapping from a resolved `ShortcutAction` plus the current selection shape to the
/// view-side operation. Shared by the list, grid, and Miller views so custom bindings behave
/// identically in all three.
public enum BrowserViewShortcutRouter {
    /// Returns the view-side plan for `action`, or `nil` when the action is not view-handled
    /// (workspace/menu owned) or requires a selection that is not present.
    public static func plan(
        for action: ShortcutAction,
        selectedCount: Int
    ) -> BrowserViewShortcutPlan? {
        switch action {
        case .quickLook:
            return selectedCount > 0 ? .quickLook : nil
        case .openItem:
            return selectedCount > 0 ? .open : nil
        case .renameItem:
            if selectedCount == 1 { return .renameInline }
            if selectedCount > 1 { return .batchRename }
            return nil
        case .batchRename:
            return selectedCount > 0 ? .batchRename : nil
        case .cutItems:
            return selectedCount > 0 ? .cut : nil
        case .copyItems:
            return selectedCount > 0 ? .copy : nil
        case .pasteItems:
            return .paste
        case .copyAbsolutePath:
            // Matches the historical view fallback: with no selection, copy the current folder path.
            return .copyAbsolutePath
        case .showInspectorInfo:
            return selectedCount > 0 ? .showInspector : nil
        case .moveToTrash:
            return selectedCount > 0 ? .moveToTrash : nil
        default:
            return nil
        }
    }
}

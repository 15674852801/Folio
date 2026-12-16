import Foundation
import FolioCore

/// View-side selection resolved from a locate command.
///
/// `PaneViewModel` has already set `selectedURIs` to the full highlight set before emitting a
/// locate command. Views must scroll to `targetURI`, pulse-highlight it, and apply the *full*
/// selection in their native view — never shrinking a multi-selection down to only the target.
public struct BrowserLocateSelection: Equatable, Sendable {
    /// The item the view must scroll to and pulse-highlight.
    public let targetURI: FileURI
    /// Deduplicated highlight URIs in stable order. Always non-empty and always contains `targetURI`.
    public let highlightURIs: [FileURI]
    /// Full set of URIs to select in the native view (never only `targetURI` when multi-selecting).
    public let selection: Set<FileURI>
    /// True when the pane's current selection binding does not already equal `selection`.
    public let needsBindingSync: Bool

    /// True when the locate highlighted more than one URI.
    public var isMultiSelection: Bool { highlightURIs.count > 1 }

    public init(
        targetURI: FileURI,
        highlightURIs: [FileURI],
        selection: Set<FileURI>,
        needsBindingSync: Bool
    ) {
        self.targetURI = targetURI
        self.highlightURIs = highlightURIs
        self.selection = selection
        self.needsBindingSync = needsBindingSync
    }
}

/// Pure resolver shared by the list, grid, and Miller-column views so all three interpret
/// `.locateItem` / `.locateItems` commands identically: the full highlight set is preserved, the
/// target is always part of the highlighted set, and binding drift is reported instead of being
/// silently overwritten with a single URI.
public enum BrowserLocateSelectionResolver {
    /// Resolves a locate request. `targetURI` is prepended to `highlightURIs` when the caller
    /// omitted it so the item we scroll to is always selected and pulsed too.
    public static func resolve(
        targetURI: FileURI,
        highlightURIs: [FileURI],
        currentSelection: Set<FileURI>
    ) -> BrowserLocateSelection {
        var normalized: [FileURI] = []
        var seen: Set<FileURI> = []
        for uri in highlightURIs where seen.insert(uri).inserted {
            normalized.append(uri)
        }
        if seen.insert(targetURI).inserted {
            normalized.insert(targetURI, at: 0)
        }
        let selection = Set(normalized)
        return BrowserLocateSelection(
            targetURI: targetURI,
            highlightURIs: normalized,
            selection: selection,
            needsBindingSync: selection != currentSelection
        )
    }

    /// Legacy single-item locate: selection intentionally shrinks to just `targetURI`.
    public static func resolveLocateItem(
        targetURI: FileURI,
        currentSelection: Set<FileURI>
    ) -> BrowserLocateSelection {
        resolve(
            targetURI: targetURI,
            highlightURIs: [targetURI],
            currentSelection: currentSelection
        )
    }

    /// Resolves only locate commands; returns `nil` for every other command kind.
    public static func resolve(
        command kind: BrowserViewCommand.Kind,
        currentSelection: Set<FileURI>
    ) -> BrowserLocateSelection? {
        switch kind {
        case .locateItem(let targetURI):
            return resolveLocateItem(targetURI: targetURI, currentSelection: currentSelection)
        case .locateItems(let targetURI, let highlightURIs):
            return resolve(targetURI: targetURI, highlightURIs: highlightURIs, currentSelection: currentSelection)
        default:
            return nil
        }
    }

    /// Maps the resolved highlight set back to `FileItem`s in highlight order (target first), so
    /// delegate callbacks and Quick Look receive every highlighted item rather than just the target.
    public static func highlightedItems(
        from items: [FileItem],
        for selection: BrowserLocateSelection
    ) -> [FileItem] {
        let byURI = Dictionary(items.map { ($0.uri, $0) }, uniquingKeysWith: { first, _ in first })
        return selection.highlightURIs.compactMap { byURI[$0] }
    }
}

// MARK: - Pending Locate Buffering

/// A locate request that arrived before its target was present in the view's displayed items.
public struct BrowserPendingLocate: Equatable, Sendable {
    public let selection: BrowserLocateSelection
    /// The id of the `.locateItem`/`.locateItems` command that created this request.
    public let commandID: UUID

    public init(selection: BrowserLocateSelection, commandID: UUID) {
        self.selection = selection
        self.commandID = commandID
    }
}

/// Buffers a locate command whose target is not yet present in the view's displayed items.
///
/// Large directories can stream in over several updates, so a locate command may arrive while the
/// target has not been displayed yet. Dropping it silently loses the reveal; replaying it forever
/// would resurrect stale requests. This buffer keeps the newest locate request until its target
/// appears, hands it over exactly once, and lets any newer locate command, non-locate command
/// (such as `.reloadChildren`), or directory change invalidate it.
public struct BrowserPendingLocateBuffer: Equatable, Sendable {
    public private(set) var pending: BrowserPendingLocate?
    /// Monotonic token bumped whenever pending state changes.
    public private(set) var generation: UInt64 = 0

    public init() {}

    public var hasPending: Bool { pending != nil }

    /// Handles an incoming locate command. Returns the selection for immediate execution when
    /// `targetPresent` is true (clearing any older pending request); otherwise buffers it,
    /// superseding older pending state, and returns `nil`.
    public mutating func handleLocate(
        _ selection: BrowserLocateSelection,
        commandID: UUID,
        targetPresent: Bool
    ) -> BrowserLocateSelection? {
        generation &+= 1
        if targetPresent {
            pending = nil
            return selection
        }
        pending = BrowserPendingLocate(selection: selection, commandID: commandID)
        return nil
    }

    /// Consumes the buffered request once its target appears in `availableURIs`. Returns `nil`
    /// while the target is still missing, so callers can safely retry on every displayed update.
    /// A consumed request is cleared and can never replay.
    public mutating func takeReady(availableURIs: Set<FileURI>) -> BrowserLocateSelection? {
        guard let current = pending,
              availableURIs.contains(current.selection.targetURI) else { return nil }
        pending = nil
        generation &+= 1
        return current.selection
    }

    /// Invalidates any buffered locate. Called for a newer non-locate command, `.reloadChildren`,
    /// directory change, or navigation.
    public mutating func clear() {
        guard pending != nil else { return }
        pending = nil
        generation &+= 1
    }
}

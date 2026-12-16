import Foundation
import FolioCore

/// Testable request/state coordinator behind `QuickLookController`.
///
/// Owns request dedupe, cancellation, and generation tokens, and drives every `QLPreviewPanel`
/// interaction through injected hooks so the complete request lifecycle can be exercised
/// headlessly (no live panel required).
@MainActor
final class QuickLookRequestCoordinator<PreviewItem> {
    typealias LocalResolver = @MainActor ([FileItem]) -> [PreviewItem]
    typealias Materializer = @MainActor ([FileItem], VFSRouter) async -> [PreviewItem]

    struct Hooks {
        /// Whether the preview panel is currently visible to the user.
        var isPanelVisible: @MainActor () -> Bool
        /// Show/reload the panel with non-empty preview items (`bringFront` orders it to the front).
        var show: @MainActor (_ items: [PreviewItem], _ bringFront: Bool) -> Void
        /// Clear preview content when the selection becomes empty (reload/hide as appropriate).
        var clear: @MainActor () -> Void
        /// Hide/order out the panel (explicit dismissal).
        var hide: @MainActor () -> Void
        /// Materialization progress callback (`true` while loading, `false` when idle/cancelled).
        var progress: @MainActor (_ active: Bool, _ name: String?) -> Void
    }

    private let hooks: Hooks
    private let resolveLocal: LocalResolver
    private let materialize: Materializer

    /// URIs of the active preview request. Reset to `[]` when the selection empties or Quick Look
    /// closes, so an `A -> empty -> A` sequence is not deduped into a no-op.
    private(set) var lastRequestedURIs: [FileURI] = []
    /// Monotonically increasing request token. Materialization results are only applied while the
    /// token still matches, so stale/slow results can never write back over newer state.
    private(set) var generation: UInt64 = 0
    /// In-flight materialization task (internal for test synchronization).
    private(set) var materializationTask: Task<Void, Never>?
    /// True while a remote/archive materialization request is in flight.
    private(set) var isMaterializing: Bool = false

    /// True when a materialization task is already running. Used by `updateSelectionIfVisible`
    /// so a selection change/clear cancels a slow first preview even before the panel is visible.
    var hasInFlightMaterialization: Bool {
        isMaterializing || materializationTask != nil
    }

    init(
        hooks: Hooks,
        resolveLocal: @escaping LocalResolver,
        materialize: @escaping Materializer
    ) {
        self.hooks = hooks
        self.resolveLocal = resolveLocal
        self.materialize = materialize
    }

    /// Toggles Quick Look: dismisses when visible, opens when hidden.
    func toggle(items: [FileItem], router: VFSRouter = .shared) {
        if hooks.isPanelVisible() {
            closePreview()
        } else {
            preview(items: items, router: router)
        }
    }

    /// Opens or replaces Quick Look for `items`, using the synchronous local fast path when all
    /// selected items are local files and materializing archive/remote items asynchronously.
    func preview(items: [FileItem], router: VFSRouter = .shared) {
        guard !items.isEmpty else { return }
        cancelInFlight(resetProgress: false)

        let requestedURIs = items.map(\.uri)
        lastRequestedURIs = requestedURIs
        let requestGeneration = generation

        // Fast path: every selected item is a local file.
        if items.allSatisfy({ $0.uri.isLocal }) {
            let resolved = resolveLocal(items)
            guard !resolved.isEmpty else { return }
            hooks.show(resolved, true)
            return
        }

        // Async path: materialize archive/remote files before showing the panel.
        let nonFolderItems = items.filter { !$0.isDirectory }
        let targets = nonFolderItems.isEmpty ? items : nonFolderItems
        isMaterializing = true
        hooks.progress(true, targets.first?.name)

        materializationTask = Task { [weak self] in
            guard let self else { return }
            let materialized = await self.materialize(targets, router)
            let wasCancelled = Task.isCancelled
            self.applyMaterialized(
                materialized,
                wasCancelled: wasCancelled,
                requestGeneration: requestGeneration,
                requestedURIs: requestedURIs
            )
        }
    }

    /// Live-updates an already visible panel as the selection changes.
    ///
    /// A first remote/archive preview materializes *before* the panel is shown, so the panel can
    /// still be hidden while a request is in flight. While such a request is active we must still
    /// process selection changes: clearing the selection cancels it and a changed selection
    /// supersedes it, otherwise the slow first request would complete and pop up a stale preview.
    /// When the panel is hidden and nothing is in flight, the update remains a no-op.
    func updateSelectionIfVisible(items: [FileItem], router: VFSRouter = .shared) {
        guard hooks.isPanelVisible() || hasInFlightMaterialization else { return }
        guard !items.isEmpty else {
            // Emptying the selection must cancel in-flight work and forget the last request so
            // reselecting the same item re-requests and shows it again.
            clearSelection()
            return
        }
        let uris = items.map(\.uri)
        guard uris != lastRequestedURIs else { return }
        preview(items: items, router: router)
    }

    /// Clears the panel because the selection became empty.
    func clearSelection() {
        cancelInFlight(resetProgress: false)
        lastRequestedURIs = []
        hooks.clear()
    }

    /// Explicitly closes Quick Look. Bumps the request generation so any in-flight materialization
    /// completing after dismissal is ignored, resets dedupe state, and resets progress state.
    func closePreview() {
        cancelInFlight(resetProgress: true)
        lastRequestedURIs = []
        hooks.hide()
    }

    // MARK: - Materialization Completion

    private func applyMaterialized(
        _ materialized: [PreviewItem],
        wasCancelled: Bool,
        requestGeneration: UInt64,
        requestedURIs: [FileURI]
    ) {
        // A cancelled or superseded materialization must never write back into the panel.
        guard !wasCancelled,
              generation == requestGeneration,
              lastRequestedURIs == requestedURIs else { return }

        materializationTask = nil
        isMaterializing = false
        hooks.progress(false, nil)

        if materialized.isEmpty {
            // Everything failed to materialize: do not leave a previous preview on screen.
            hooks.clear()
        } else {
            hooks.show(materialized, true)
        }
    }

    /// Cancels any in-flight materialization and advances the generation token. Progress is reset
    /// when requested (`closePreview` always resets it, matching the historical callback contract)
    /// or when a materialization was actually active.
    private func cancelInFlight(resetProgress: Bool) {
        materializationTask?.cancel()
        materializationTask = nil
        generation &+= 1
        let wasMaterializing = isMaterializing
        isMaterializing = false
        if resetProgress || wasMaterializing {
            hooks.progress(false, nil)
        }
    }
}

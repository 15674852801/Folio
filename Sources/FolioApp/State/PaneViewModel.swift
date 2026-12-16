import Foundation
import AppKit
import Observation
import FolioCore
import FolioDesignSystem
import FolioBrowserViews

public enum PaneSide: String, Codable, Sendable {
    case left
    case right
}

// MARK: - Off-main Listing & Display Pipeline

/// Result of normalizing a fetched directory listing: raw items with Git statuses applied plus a
/// single sorted copy. Both are produced off the main actor so a large directory is sorted once
/// per load cycle instead of being re-sorted on the main thread for every progressive batch.
struct PaneListingSnapshot: Sendable, Equatable {
    let rawItems: [FileItem]
    let sortedRawItems: [FileItem]
    let options: ListOptions
}

/// Result of computing the visible rows from the sorted raw listing (or Spotlight results).
struct PaneDisplaySnapshot: Sendable, Equatable {
    /// Sorted raw items, only populated when the cached sorted mirror was stale and had to be
    /// rebuilt as part of this pass.
    let sortedRawItems: [FileItem]?
    let sortedRawOptions: ListOptions?
    let displayedItems: [FileItem]
    let folderCount: Int
    let fileCount: Int
}

/// Result of overlaying a completed Git status probe onto an existing raw listing and recomputing
/// visible rows, all computed off the main actor for large listings.
struct PaneGitOverlaySnapshot: Sendable, Equatable {
    let listing: PaneListingSnapshot
    let display: PaneDisplaySnapshot
}

/// Pure, `Sendable` helpers shared by the main-actor and off-main paths. Ordering / filtering
/// semantics are identical to the previous on-main implementation: `ListOptions.sort` for
/// folders-first / sort field / direction and `SearchService.fuzzyFilter` for the instant filter.
enum PaneListingPipeline {
    static func applyingGitStatuses(to items: [FileItem], summary: GitRepoSummary?) -> [FileItem] {
        guard let summary, !summary.fileStatuses.isEmpty else { return items }
        var changed = false
        let mapped = items.map { item -> FileItem in
            let status = summary.status(for: item.uri)
            if status == item.gitStatus {
                return item
            }
            changed = true
            return item.withGitStatus(status)
        }
        return changed ? mapped : items
    }

    /// Clears previously applied Git status badges from `items`.
    static func clearingGitStatuses(_ items: [FileItem]) -> [FileItem] {
        guard items.contains(where: { $0.gitStatus != nil }) else { return items }
        return items.map { $0.gitStatus == nil ? $0 : $0.withGitStatus(nil) }
    }

    /// Overlays a completed probe result onto `items`: applies the summary's per-file statuses
    /// (items absent from the summary become clean/nil), and clears all badges when the summary is
    /// nil or carries no statuses (e.g. the directory stopped being a Git work tree).
    static func overlayingGitStatuses(_ items: [FileItem], summary: GitRepoSummary?) -> [FileItem] {
        guard let summary, !summary.fileStatuses.isEmpty else {
            return clearingGitStatuses(items)
        }
        var changed = false
        let mapped = items.map { item -> FileItem in
            let status = summary.status(for: item.uri)
            if status == item.gitStatus {
                return item
            }
            changed = true
            return item.withGitStatus(status)
        }
        return changed ? mapped : items
    }

    static func counts(for items: [FileItem]) -> (folders: Int, files: Int) {
        let folders = items.reduce(0) { $0 + ($1.isDirectory ? 1 : 0) }
        return (folders, items.count - folders)
    }

    /// Normalizes fetched items (Git statuses + one `ListOptions.sort`). Synchronous and pure;
    /// callers decide whether to run it inline (small lists) or via `makeListingSnapshotOffMain`.
    static func makeListingSnapshot(
        fetched: [FileItem],
        gitSummary: GitRepoSummary?,
        options: ListOptions
    ) -> PaneListingSnapshot {
        let raw = applyingGitStatuses(to: fetched, summary: gitSummary)
        return PaneListingSnapshot(
            rawItems: raw,
            sortedRawItems: options.sort(raw),
            options: options
        )
    }

    static func makeListingSnapshotOffMain(
        fetched: [FileItem],
        gitSummary: GitRepoSummary?,
        options: ListOptions
    ) async -> PaneListingSnapshot {
        await Task.detached(priority: .userInitiated) {
            makeListingSnapshot(fetched: fetched, gitSummary: gitSummary, options: options)
        }.value
    }

    /// Computes visible rows. `cachedSortedRaw` is reused whenever `cachedSortedOptions` still
    /// matches `options`, so filter / tag / Spotlight changes never re-sort raw items.
    static func makeDisplaySnapshot(
        rawItems: [FileItem],
        cachedSortedRaw: [FileItem],
        cachedSortedOptions: ListOptions?,
        spotlightResults: [FileItem],
        options: ListOptions,
        filterQuery: String,
        activeTagFilter: TagColor?,
        isSpotlightMode: Bool
    ) -> PaneDisplaySnapshot {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let spotlightActive = isSpotlightMode && !trimmed.isEmpty

        var rebuiltSortedRaw: [FileItem]?
        var rebuiltSortedOptions: ListOptions?
        var source: [FileItem]
        if spotlightActive {
            source = options.sort(spotlightResults)
        } else if cachedSortedOptions == options {
            source = cachedSortedRaw
        } else {
            let sorted = options.sort(rawItems)
            rebuiltSortedRaw = sorted
            rebuiltSortedOptions = options
            source = sorted
        }

        if let tag = activeTagFilter {
            source = source.filter { $0.tags.contains(tag) }
        }

        let nextDisplayed: [FileItem]
        if !trimmed.isEmpty && !isSpotlightMode {
            nextDisplayed = SearchService.fuzzyFilter(items: source, query: trimmed).map(\.item)
        } else {
            nextDisplayed = source
        }
        let (folders, files) = counts(for: nextDisplayed)
        return PaneDisplaySnapshot(
            sortedRawItems: rebuiltSortedRaw,
            sortedRawOptions: rebuiltSortedOptions,
            displayedItems: nextDisplayed,
            folderCount: folders,
            fileCount: files
        )
    }

    static func makeDisplaySnapshotOffMain(
        rawItems: [FileItem],
        cachedSortedRaw: [FileItem],
        cachedSortedOptions: ListOptions?,
        spotlightResults: [FileItem],
        options: ListOptions,
        filterQuery: String,
        activeTagFilter: TagColor?,
        isSpotlightMode: Bool
    ) async -> PaneDisplaySnapshot {
        await Task.detached(priority: .userInitiated) {
            makeDisplaySnapshot(
                rawItems: rawItems,
                cachedSortedRaw: cachedSortedRaw,
                cachedSortedOptions: cachedSortedOptions,
                spotlightResults: spotlightResults,
                options: options,
                filterQuery: filterQuery,
                activeTagFilter: activeTagFilter,
                isSpotlightMode: isSpotlightMode
            )
        }.value
    }

    /// Overlays `gitSummary` onto `rawItems`, re-sorts once, and recomputes visible rows (reusing
    /// the freshly sorted mirror). Pure/Sendable so callers can run it off the main actor.
    static func makeGitOverlaySnapshot(
        rawItems: [FileItem],
        gitSummary: GitRepoSummary?,
        options: ListOptions,
        filterQuery: String,
        activeTagFilter: TagColor?,
        spotlightResults: [FileItem],
        isSpotlightMode: Bool
    ) -> PaneGitOverlaySnapshot {
        let raw = overlayingGitStatuses(rawItems, summary: gitSummary)
        let listing = PaneListingSnapshot(
            rawItems: raw,
            sortedRawItems: options.sort(raw),
            options: options
        )
        let display = makeDisplaySnapshot(
            rawItems: listing.rawItems,
            cachedSortedRaw: listing.sortedRawItems,
            cachedSortedOptions: listing.options,
            spotlightResults: spotlightResults,
            options: options,
            filterQuery: filterQuery,
            activeTagFilter: activeTagFilter,
            isSpotlightMode: isSpotlightMode
        )
        return PaneGitOverlaySnapshot(listing: listing, display: display)
    }

    static func makeGitOverlaySnapshotOffMain(
        rawItems: [FileItem],
        gitSummary: GitRepoSummary?,
        options: ListOptions,
        filterQuery: String,
        activeTagFilter: TagColor?,
        spotlightResults: [FileItem],
        isSpotlightMode: Bool
    ) async -> PaneGitOverlaySnapshot {
        await Task.detached(priority: .userInitiated) {
            makeGitOverlaySnapshot(
                rawItems: rawItems,
                gitSummary: gitSummary,
                options: options,
                filterQuery: filterQuery,
                activeTagFilter: activeTagFilter,
                spotlightResults: spotlightResults,
                isSpotlightMode: isSpotlightMode
            )
        }.value
    }
}

/// Manages the full browsing state for a single pane (navigation history, directory items,
/// debounced diff-based FSEvents watching, async Git probe, instant filter / Spotlight search,
/// selection preservation, and commands).
@MainActor
@Observable
public final class PaneViewModel: Identifiable {
    /// Listings at or below this size are normalized/filtered inline on the main actor; larger
    /// listings are sorted/filtered on a detached task to keep keystrokes and progressive paint
    /// responsive.
    static let inlineDisplayThreshold = 250

    public let id = UUID()
    public let side: PaneSide

    public private(set) var currentURI: FileURI
    /// Monotonic navigation epoch: incremented whenever this pane actually changes directory,
    /// plus reset/tearDown. Async archive materialization records the epoch at request time and
    /// refuses to navigate a pane whose epoch moved on (stale completion).
    public private(set) var navigationEpoch: UInt64 = 0
    /// Monotonic listing-refresh epoch: incremented whenever a reload / quiet watcher refresh
    /// completes. Views (e.g. Inspector) can key derived refresh work on it.
    public private(set) var refreshEpoch: UInt64 = 0
    public private(set) var backStack: [FileURI] = []
    public private(set) var forwardStack: [FileURI] = []

    public private(set) var rawItems: [FileItem] = []
    public private(set) var displayedItems: [FileItem] = []
    public private(set) var displayedFolderCount: Int = 0
    public private(set) var displayedFileCount: Int = 0
    public private(set) var isLoading: Bool = false
    public private(set) var errorMessage: String?
    public private(set) var gitSummary: GitRepoSummary?

    public var selectedURIs: Set<FileURI> = [] {
        didSet {
            if selectedURIs != oldValue {
                selectionEpoch &+= 1
                onSelectionChanged?(selectedItems)
            }
        }
    }

    public var filterFocusTrigger: Int = 0

    public var filterQuery: String = "" {
        didSet {
            guard filterQuery != oldValue else { return }
            if isSpotlightMode {
                runSpotlightSearch()
            } else {
                recomputeDisplayedItems()
            }
        }
    }

    public var isSpotlightMode: Bool = false {
        didSet {
            guard isSpotlightMode != oldValue else { return }
            if isSpotlightMode {
                runSpotlightSearch()
            } else {
                spotlightTask?.cancel()
                spotlightResults = []
                recomputeDisplayedItems()
            }
        }
    }

    public var activeTagFilter: TagColor? = nil {
        didSet {
            if activeTagFilter != oldValue {
                recomputeDisplayedItems()
            }
        }
    }

    public var pendingCommand: BrowserViewCommand?

    /// Cached display options pushed from WorkspaceViewModel so local sorting/filtering stay in sync.
    @ObservationIgnored
    public var listOptions: ListOptions = .default

    @ObservationIgnored
    public var onDirectoryNavigated: ((FileURI) -> Void)?

    /// Notified with URIs discarded from navigation history (back-stack trim / forward-stack clear)
    /// after `currentURI` and the history stacks have been updated. Workspace uses this to release
    /// materialized archive workspaces that are no longer reachable from any live tab or history.
    @ObservationIgnored
    public var onNavigationHistoryTrimmed: (([FileURI]) -> Void)?

    @ObservationIgnored
    public var onRemoteLoadSucceeded: ((FileURI) -> Void)?

    @ObservationIgnored
    public var onSelectionChanged: (([FileItem]) -> Void)?

    @ObservationIgnored
    private let router: VFSRouter

    @ObservationIgnored
    private var loadTask: Task<Void, Never>?

    @ObservationIgnored
    private var watchTask: Task<Void, Never>?

    @ObservationIgnored
    private var watchDebounceTask: Task<Void, Never>?

    @ObservationIgnored
    private var lastWatchRefreshTime: Date = .distantPast

    @ObservationIgnored
    private var gitTask: Task<Void, Never>?

    /// Monotonic Git probe generation: incremented on every probe start, on actual directory
    /// switches, and on tear-down. Probe/overlay results are published only when their captured
    /// generation is still current, so an out-of-order older probe can never overwrite a newer
    /// status (or a clean/nil result).
    @ObservationIgnored
    private var gitProbeGeneration: UInt64 = 0

    @ObservationIgnored
    private var spotlightTask: Task<Void, Never>?

    @ObservationIgnored
    private var spotlightResults: [FileItem] = []

    /// In-flight off-main display recomputation (filter / tag / sort changes on large listings).
    @ObservationIgnored
    private var displayTask: Task<Void, Never>?

    /// Incremented on every reload / watcher refresh so results from a superseded load can never
    /// overwrite a newer load (generation guard).
    @ObservationIgnored
    private var loadGeneration: UInt64 = 0

    /// Incremented whenever visible rows are recomputed so stale off-main filter/sort results are
    /// dropped instead of overwriting newer state.
    @ObservationIgnored
    private var displayGeneration: UInt64 = 0

    /// Sorted mirror of `rawItems` under `rawItemsSortedOptions`, so filter/sort/tag passes reuse
    /// the ordering produced by the load cycle instead of sorting raw items twice.
    @ObservationIgnored
    private var rawItemsSorted: [FileItem] = []

    @ObservationIgnored
    private var rawItemsSortedOptions: ListOptions?

    @ObservationIgnored
    private var pendingHighlightURIs: [FileURI] = []

    /// A locate request waiting until its highlight URIs are actually present in `displayedItems`.
    /// Large listings recompute visible rows off-main, so the locate command must not be emitted
    /// before the rows exist in the view's data source (views would drop it).
    private struct PendingLocateRequest {
        let targetURI: FileURI
        let highlightURIs: [FileURI]
        let token: UUID
    }

    @ObservationIgnored
    private var pendingLocate: PendingLocateRequest?

    @ObservationIgnored
    private var pendingLocateTask: Task<Void, Never>?

    /// How long a pending locate may wait after its listing completes for the targets to appear in
    /// `displayedItems` before it is dropped (e.g. target deleted or filtered out). Injectable for
    /// deterministic timeout tests.
    @ObservationIgnored
    var pendingLocateTimeoutNanoseconds: UInt64 = 1_500_000_000

    /// Incremented whenever a locate command is emitted; lets refresh paths detect that a pending
    /// locate took the command slot and skip `.reloadChildren`.
    @ObservationIgnored
    private var locateCommandSequence: UInt64 = 0

    /// Incremented whenever selection changes so async loads never overwrite newer user clicks.
    @ObservationIgnored
    private var selectionEpoch: UInt64 = 0

    /// Cached metadata for nested expanded tree nodes selected inside `HierarchicalListView`.
    @ObservationIgnored
    private var cachedSelectedItemsByURI: [FileURI: FileItem] = [:]

    /// Number of listing snapshots that actually changed `rawItems` (test/diagnostic hook).
    @ObservationIgnored
    private(set) var appliedListingSnapshotCount: Int = 0

    /// Number of large-listing Git overlays completed off the main actor (test/diagnostic hook).
    @ObservationIgnored
    private(set) var gitOverlayOffMainCount: Int = 0

    /// Injectable Git summary provider (tests can gate/stub probes). Defaults to
    /// `GitStatusActor.shared`.
    @ObservationIgnored
    public var gitSummaryProvider: (@Sendable (FileURI, Bool) async -> GitRepoSummary?)?

    /// Set by `tearDown()`; stops cancelled work from mutating a closed pane.
    @ObservationIgnored
    private var isTornDown: Bool = false

    public init(initialURI: FileURI, side: PaneSide = .left, router: VFSRouter = .shared) {
        self.currentURI = initialURI
        self.side = side
        self.router = router
    }

    deinit {
        loadTask?.cancel()
        watchTask?.cancel()
        watchDebounceTask?.cancel()
        gitTask?.cancel()
        spotlightTask?.cancel()
        displayTask?.cancel()
        pendingLocateTask?.cancel()
    }

    // MARK: - Lifecycle & Test Hooks

    /// Whether `tearDown()` has detached this pane (test / diagnostic hook).
    var isTornDownForTesting: Bool { isTornDown }

    /// Whether `tearDown()` has detached this pane (used by async archive navigation validation).
    public var isDetached: Bool { isTornDown }

    /// Number of async tasks still attached to this pane (test / diagnostic hook). After
    /// `tearDown()` this must be `0`.
    var activeTaskCount: Int {
        [loadTask, watchTask, watchDebounceTask, gitTask, spotlightTask, displayTask, pendingLocateTask]
            .reduce(0) { $0 + ($1 == nil ? 0 : 1) }
    }

    /// Current load-cycle generation token (test hook).
    var loadGenerationForTesting: UInt64 { loadGeneration }

    /// Test hook: attempts to apply a listing snapshot as if it arrived late from an older load
    /// generation. Mirrors the production guard in `reload`/`refreshQuietlyFromWatcher`; returns
    /// `true` only when the generation + target-URI guard accepts it.
    @discardableResult
    func applyLateListingForTesting(
        _ snapshot: PaneListingSnapshot,
        generation: UInt64,
        targetURI: FileURI,
        gitSummaryAtSnapshot: GitRepoSummary? = nil
    ) -> Bool {
        guard !isTornDown, loadGeneration == generation, currentURI == targetURI else { return false }
        return applyLoadedItems(
            snapshot,
            isQuietRefresh: false,
            gitSummaryAtSnapshot: gitSummaryAtSnapshot
        )
    }

    /// Test hook: runs the same quiet watcher-refresh path triggered by FSEvents notifications.
    func refreshFromWatcherForTesting() {
        refreshQuietlyFromWatcher()
    }

    /// Test hook: highlight URIs of a locate request still waiting for its rows to be committed to
    /// `displayedItems` (`nil` when no locate is pending).
    var pendingLocateHighlightsForTesting: [FileURI]? { pendingLocate?.highlightURIs }

    /// Permanently detaches this pane from its directory: cancels and clears every async task,
    /// stops directory watching, and clears all callbacks. The workspace calls this whenever a
    /// tab is closed so the `BrowserTab` <-> pane graph deallocates promptly and FSEvents watchers
    /// are released.
    public func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        loadGeneration &+= 1
        displayGeneration &+= 1
        navigationEpoch &+= 1
        refreshEpoch &+= 1
        gitProbeGeneration &+= 1
        cancelAllTasks()
        onDirectoryNavigated = nil
        onNavigationHistoryTrimmed = nil
        onRemoteLoadSucceeded = nil
        onSelectionChanged = nil
        pendingHighlightURIs = []
        clearPendingLocate()
        pendingCommand = nil
        isLoading = false
        cachedSelectedItemsByURI.removeAll()
    }

    private func cancelAllTasks() {
        loadTask?.cancel()
        watchTask?.cancel()
        watchDebounceTask?.cancel()
        gitTask?.cancel()
        spotlightTask?.cancel()
        displayTask?.cancel()
        pendingLocateTask?.cancel()
        loadTask = nil
        watchTask = nil
        watchDebounceTask = nil
        gitTask = nil
        spotlightTask = nil
        displayTask = nil
        pendingLocateTask = nil
    }

    // MARK: - Computed Properties

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }
    public var canGoUp: Bool { currentURI.deletingLastPathComponent != currentURI }

    public var tabTitle: String {
        if currentURI.isArchive {
            if let inner = currentURI.archiveInnerPath, !inner.isEmpty {
                return (inner as NSString).lastPathComponent
            }
            if let host = currentURI.archiveHostPath {
                return (host as NSString).lastPathComponent
            }
        }
        if currentURI.isRemote {
            if currentURI.path == "/" {
                if let h = currentURI.host, let bm = RemoteBookmarkStore.shared.bookmark(forHost: h) {
                    return bm.name
                }
                return currentURI.host ?? currentURI.scheme.rawValue.uppercased()
            }
            return currentURI.lastPathComponent
        }
        let last = currentURI.lastPathComponent
        return last == "/" ? "Macintosh HD" : last
    }

    public func cacheSelectedItems(_ items: [FileItem]) {
        cachedSelectedItemsByURI.removeAll(keepingCapacity: true)
        for item in items {
            cachedSelectedItemsByURI[item.uri] = item
        }
    }

    public var selectedItems: [FileItem] {
        guard !selectedURIs.isEmpty else { return [] }
        // Defense in depth: a provider may transiently return two entries that resolve to the same
        // URI (e.g. an S3 object `foo` and prefix `foo/` collapsing, or a listing race). Never
        // trap on duplicate keys — keep the first occurrence for lookup.
        let byURI = Dictionary(displayedItems.map { ($0.uri, $0) }, uniquingKeysWith: { first, _ in first })
        var matched: [FileItem] = []
        matched.reserveCapacity(selectedURIs.count)
        for uri in selectedURIs {
            if let item = byURI[uri] {
                matched.append(item)
            } else if let cached = cachedSelectedItemsByURI[uri] {
                matched.append(cached)
            } else if uri.isLocal, let url = uri.localFileURL, let built = LocalFileProvider.buildFileItem(from: url) {
                cachedSelectedItemsByURI[uri] = built
                matched.append(built)
            }
        }
        return matched
    }

    public var primarySelectedItem: FileItem? {
        if let first = displayedItems.first(where: { selectedURIs.contains($0.uri) }) {
            return first
        }
        return selectedItems.first
    }

    public var isReadOnly: Bool {
        !router.capabilities(for: currentURI).contains(.write)
    }

    // MARK: - Navigation

    public func navigate(to uri: FileURI, recordHistory: Bool = true, highlightURI: FileURI? = nil) {
        navigate(to: uri, recordHistory: recordHistory, highlightURIs: highlightURI.map { [$0] } ?? [])
    }

    public func navigate(to uri: FileURI, recordHistory: Bool = true, highlightURIs: [FileURI]) {
        guard !isTornDown else { return }
        let changed = uri != currentURI
        let hasHighlights = !highlightURIs.isEmpty

        // Avoid pointless reload / scroll disturbance when re-clicking the already active folder.
        if !changed && !hasHighlights && !rawItems.isEmpty && errorMessage == nil {
            return
        }

        // Fast-path: already in target folder and locating specific item(s) that are already loaded.
        // Clear any active filter/tag/Spotlight mode so the item is guaranteed visible, then locate immediately.
        if !changed && hasHighlights {
            if isSpotlightMode { isSpotlightMode = false }
            if !filterQuery.isEmpty { filterQuery = "" }
            if activeTagFilter != nil { activeTagFilter = nil }

            if errorMessage == nil && !rawItems.isEmpty {
                let loadedURIs = Set(rawItems.map(\.uri))
                if highlightURIs.allSatisfy({ loadedURIs.contains($0) }) {
                    selectedURIs = Set(highlightURIs)
                    // Fast path: raw items are already loaded. Emit immediately when the current
                    // visible rows already contain every target; otherwise wait for the in-flight
                    // display recompute (e.g. filter being cleared) to commit them.
                    setPendingLocate(for: highlightURIs)
                    armPendingLocateTimeout()
                    _ = tryEmitPendingLocateIfReady()
                    return
                }
            }
        }

        var discardedHistoryURIs: [FileURI] = []
        if recordHistory && changed {
            backStack.append(currentURI)
            if backStack.count > 100 {
                discardedHistoryURIs.append(backStack.removeFirst())
            }
            discardedHistoryURIs.append(contentsOf: forwardStack)
            forwardStack.removeAll()
        }

        currentURI = uri
        pendingHighlightURIs = highlightURIs

        if changed {
            navigationEpoch &+= 1
            gitProbeGeneration &+= 1
            watchDebounceTask?.cancel()
            cachedSelectedItemsByURI.removeAll()
            gitSummary = nil
            if !filterQuery.isEmpty { filterQuery = "" }
            if isSpotlightMode { isSpotlightMode = false }
            if hasHighlights && activeTagFilter != nil { activeTagFilter = nil }
            selectedURIs = Set(highlightURIs)
        } else if hasHighlights {
            selectedURIs = Set(highlightURIs)
        }

        onDirectoryNavigated?(uri)
        if !discardedHistoryURIs.isEmpty {
            onNavigationHistoryTrimmed?(discardedHistoryURIs)
        }
        reload(preserveSelection: !changed && !hasHighlights, isNavigation: changed)
        startWatchingCurrentDirectory()
        probeGitStatus(forceRefresh: false)
    }

    public func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(currentURI)
        navigate(to: previous, recordHistory: false)
    }

    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(currentURI)
        navigate(to: next, recordHistory: false)
    }

    public func goUp() {
        let parent = currentURI.deletingLastPathComponent
        guard parent != currentURI else { return }
        let previousChild = currentURI.isArchive && (currentURI.archiveInnerPath?.isEmpty ?? true)
            ? currentURI.archiveHostPath.map { FileURI.file($0) }
            : currentURI
        navigate(to: parent, recordHistory: true, highlightURI: previousChild)
    }

    public func updateDisplayOptions(_ options: ListOptions) {
        let includeHiddenChanged = listOptions.includeHidden != options.includeHidden
        listOptions = options
        if includeHiddenChanged {
            reload(preserveSelection: true, isNavigation: false)
        } else {
            recomputeDisplayedItems()
        }
    }

    public func sendCommand(_ kind: BrowserViewCommand.Kind) {
        pendingCommand = BrowserViewCommand(kind)
    }

    /// Detaches this pane from a disconnected remote bookmark: cancels in-flight loads,
    /// strips stale remote history entries for that host, frees cached items, and navigates
    /// back to a safe local folder if currently browsing that remote.
    @discardableResult
    public func detachFromRemoteHost(_ hostID: String, fallbackURI: FileURI = .homeDirectory) -> Bool {
        backStack.removeAll { $0.isRemote && $0.host == hostID }
        forwardStack.removeAll { $0.isRemote && $0.host == hostID }

        guard currentURI.isRemote && currentURI.host == hostID else {
            return false
        }

        loadGeneration &+= 1
        cancelAllTasks()
        resetListingState()
        selectedURIs = []
        cachedSelectedItemsByURI.removeAll()
        errorMessage = nil
        isLoading = false

        let destination = backStack.popLast() ?? fallbackURI
        navigate(to: destination, recordHistory: false)
        return true
    }

    // MARK: - Directory Loading & Live Watching

    public func reload(preserveSelection: Bool = true, isNavigation: Bool = false) {
        guard !isTornDown else { return }
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        let shouldShowLoading = isNavigation || rawItems.isEmpty
        if shouldShowLoading {
            isLoading = true
        }
        errorMessage = nil

        let targetURI = currentURI
        let options = listOptions
        let fetchOptions = ListOptions(
            includeHidden: options.includeHidden,
            foldersFirst: options.foldersFirst,
            sortBy: options.sortBy,
            ascending: options.ascending,
            batchSize: 500,
            filterQuery: nil
        )
        let highlights = pendingHighlightURIs
        pendingHighlightURIs = []
        // A locate request is emitted only after its rows are committed; a reload without
        // highlights supersedes any older pending locate, while a highlight reload replaces it.
        if highlights.isEmpty {
            clearPendingLocate()
        } else {
            setPendingLocate(for: highlights)
        }
        let startSelectionEpoch = selectionEpoch
        // Only stream intermediate partial batches on brand-new directory navigation when the view has no rows yet.
        // Never truncate an already populated list mid-refresh (that causes NSScrollView to jump back to top).
        let allowProgressiveFirstPaint = isNavigation || rawItems.isEmpty
        let gitSummaryAtStart = gitSummary

        loadTask = Task { [weak self, router] in
            var accumulated: [FileItem] = []
            var emittedFirstPaint = false
            do {
                for try await batch in router.listDirectory(at: targetURI, options: fetchOptions) {
                    if Task.isCancelled { return }
                    accumulated.append(contentsOf: batch)
                    // Emit at most one progressive snapshot, right after the first non-empty batch,
                    // with its sort performed off-main. Large directories are never re-sorted for
                    // every batch on the main thread; the final pass below publishes the complete
                    // listing exactly once.
                    if allowProgressiveFirstPaint && !emittedFirstPaint && !batch.isEmpty {
                        emittedFirstPaint = true
                        let partial = accumulated
                        let snapshot = await PaneListingPipeline.makeListingSnapshotOffMain(
                            fetched: partial,
                            gitSummary: gitSummaryAtStart,
                            options: options
                        )
                        if Task.isCancelled { return }
                        await MainActor.run {
                            guard let self, !self.isTornDown,
                                  self.loadGeneration == generation,
                                  self.currentURI == targetURI else { return }
                            self.applyLoadedItems(
                                snapshot,
                                isQuietRefresh: false,
                                gitSummaryAtSnapshot: gitSummaryAtStart
                            )
                        }
                    }
                }
                if Task.isCancelled { return }
                let finalItems = accumulated
                let finalSnapshot = await PaneListingPipeline.makeListingSnapshotOffMain(
                    fetched: finalItems,
                    gitSummary: gitSummaryAtStart,
                    options: options
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, !self.isTornDown,
                          self.loadGeneration == generation,
                          self.currentURI == targetURI else { return }
                    self.applyLoadedItems(
                        finalSnapshot,
                        isQuietRefresh: !isNavigation,
                        gitSummaryAtSnapshot: gitSummaryAtStart
                    )
                    if self.isLoading { self.isLoading = false }
                    self.refreshEpoch &+= 1
                    if self.errorMessage != nil { self.errorMessage = nil }
                    if targetURI.isRemote {
                        self.onRemoteLoadSucceeded?(targetURI)
                    }

                    if !highlights.isEmpty {
                        self.selectedURIs = Set(highlights)
                    } else if preserveSelection {
                        // Never overwrite user's latest selection with a stale snapshot, and never wipe
                        // nested expanded tree child selections that still exist on disk.
                        self.pruneDeletedSelectionsOnly()
                    } else if isNavigation && self.selectionEpoch == startSelectionEpoch && self.selectedURIs.isEmpty {
                        // Do not force-select row 0 when navigating if user already clicked something;
                        // leaving empty or preserving user click avoids jarring jumps back to top.
                    }
                    if highlights.isEmpty, self.pendingLocate == nil {
                        // Ask list/Miller views to re-fetch expanded subtrees and open nested columns
                        // after the reload, even when root items did not change. Highlights own the
                        // single command slot, so never emit this alongside a locate command.
                        self.sendCommand(.reloadChildren)
                    }
                    if self.pendingLocate != nil {
                        // The listing is complete: arm the "targets never appeared" timeout and emit
                        // now if the visible rows already contain every target (small/sync display);
                        // large/async display commits emit from `applyDisplaySnapshot`.
                        self.armPendingLocateTimeout()
                        _ = self.tryEmitPendingLocateIfReady()
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, !self.isTornDown,
                          self.loadGeneration == generation,
                          self.currentURI == targetURI else { return }
                    self.resetListingState()
                    self.isLoading = false
                    self.refreshEpoch &+= 1
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    /// Quiet, diff-only refresh triggered by `watchDirectory` events.
    /// Deep subtree FSEvents noise is filtered out by the watcher, and a refresh whose root listing
    /// is unchanged skips all listing/selection `@Observable` writes. It still emits one
    /// `.reloadChildren` command after the refresh so expanded HierarchicalList subtrees and open
    /// Miller nested columns re-fetch even when the root rows did not change.
    private func refreshQuietlyFromWatcher() {
        guard !isLoading, !isTornDown else { return }
        let targetURI = currentURI
        let options = listOptions
        let fetchOptions = ListOptions(
            includeHidden: options.includeHidden,
            foldersFirst: options.foldersFirst,
            sortBy: options.sortBy,
            ascending: options.ascending,
            batchSize: 1000,
            filterQuery: nil
        )
        let gitSummaryAtStart = gitSummary

        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        loadTask = Task { [weak self, router] in
            var accumulated: [FileItem] = []
            do {
                for try await batch in router.listDirectory(at: targetURI, options: fetchOptions) {
                    if Task.isCancelled { return }
                    accumulated.append(contentsOf: batch)
                }
                if Task.isCancelled { return }
                let finalItems = accumulated
                let snapshot = await PaneListingPipeline.makeListingSnapshotOffMain(
                    fetched: finalItems,
                    gitSummary: gitSummaryAtStart,
                    options: options
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, !self.isTornDown,
                          self.loadGeneration == generation,
                          self.currentURI == targetURI else { return }
                    let locateSequenceBefore = self.locateCommandSequence
                    let didChange = self.applyLoadedItems(
                        snapshot,
                        isQuietRefresh: true,
                        gitSummaryAtSnapshot: gitSummaryAtStart
                    )
                    if didChange {
                        self.pruneDeletedSelectionsOnly()
                        // Directory contents changed via FSEvents: drop cached recursive folder sizes
                        // for this directory and all its ancestors so Inspector sizes recompute.
                        Task { [targetURI] in
                            await FolderSizeCalculator.shared.invalidateAffectedDirectories(for: [targetURI])
                        }
                        // Only re-probe Git when directory entries actually changed (breaks git->FSEvents feedback loop).
                        self.probeGitStatus(forceRefresh: true)
                    }
                    // Reload expanded subtrees / open Miller nested columns after the refresh even when
                    // the root listing itself did not change (e.g. a deep change surfaced by an
                    // explicit refresh or a `.directoryReloadNeeded` watcher event).
                    // Never clobber a locate command that was just emitted or is still pending:
                    // locate owns the single command slot once its rows are ready.
                    if self.locateCommandSequence == locateSequenceBefore, self.pendingLocate == nil {
                        self.sendCommand(.reloadChildren)
                    }
                    self.refreshEpoch &+= 1
                }
            } catch {
                // Transient watcher errors should never wipe the user's currently visible directory.
            }
        }
    }

    /// Applies a listing snapshot that was normalized off the main actor. Preserves existing
    /// `gitStatus` (overlaying a newer Git probe that finished meanwhile) and skips all `@Observable`
    /// mutations when nothing meaningfully changed. Returns `true` iff `rawItems` changed.
    @discardableResult
    private func applyLoadedItems(
        _ snapshot: PaneListingSnapshot,
        isQuietRefresh: Bool,
        gitSummaryAtSnapshot: GitRepoSummary?
    ) -> Bool {
        let currentOptions = listOptions
        var raw = snapshot.rawItems
        let gitSummaryChanged = gitSummary != gitSummaryAtSnapshot
        if gitSummaryChanged {
            // A Git probe completed while this snapshot was being prepared off-main; layer the
            // newer statuses on top before publishing.
            raw = PaneListingPipeline.applyingGitStatuses(to: raw, summary: gitSummary)
        }
        // For large listings with a concurrently-completed Git probe, never re-sort synchronously
        // on the main actor: publish the overlaid raw items, invalidate the sorted mirror, and let
        // `recomputeDisplayedItems` rebuild sorted + visible rows off-main.
        if gitSummaryChanged && raw.count > Self.inlineDisplayThreshold {
            if rawItems != raw {
                rawItems = raw
            }
            rawItemsSorted = []
            rawItemsSortedOptions = nil
            appliedListingSnapshotCount += 1
            recomputeDisplayedItems()
            return true
        }
        let sorted = (!gitSummaryChanged && snapshot.options == currentOptions)
            ? snapshot.sortedRawItems
            : currentOptions.sort(raw)

        if isQuietRefresh {
            // Compare sorted output only: reorderings from the provider that do not change the
            // visible order must not trigger observable writes or view reloads.
            if sorted == rawItemsSorted && rawItemsSortedOptions == currentOptions {
                return false
            }
        } else if raw == rawItems, sorted == rawItemsSorted, rawItemsSortedOptions == currentOptions {
            // Progressive first paint already published this content; the final listing is identical.
            return false
        }

        if rawItems != raw {
            rawItems = raw
        }
        appliedListingSnapshotCount += 1
        rawItemsSorted = sorted
        rawItemsSortedOptions = currentOptions
        recomputeDisplayedItems()
        return true
    }

    /// Clears all listing state and cancels any in-flight display recomputation.
    private func resetListingState() {
        displayGeneration &+= 1
        navigationEpoch &+= 1
        clearPendingLocate()
        displayTask?.cancel()
        displayTask = nil
        rawItems = []
        rawItemsSorted = []
        rawItemsSortedOptions = listOptions
        displayedItems = []
        displayedFolderCount = 0
        displayedFileCount = 0
    }

    // MARK: - Pending Locate Delivery

    /// Records a locate request that will be emitted only after every highlight URI is committed to
    /// `displayedItems`. Replaces any older pending request (new reveal supersedes old).
    private func setPendingLocate(for highlightURIs: [FileURI]) {
        pendingLocateTask?.cancel()
        pendingLocateTask = nil
        guard let first = highlightURIs.first else {
            pendingLocate = nil
            return
        }
        pendingLocate = PendingLocateRequest(
            targetURI: first,
            highlightURIs: highlightURIs,
            token: UUID()
        )
    }

    /// Starts the "targets never appeared" timeout for the current pending locate. The timer is
    /// armed when the listing completes (or on the fast path) so a slow directory load cannot
    /// expire a request that is still waiting for its data.
    private func armPendingLocateTimeout() {
        pendingLocateTask?.cancel()
        pendingLocateTask = nil
        guard let pending = pendingLocate else { return }
        let token = pending.token
        let delay = pendingLocateTimeoutNanoseconds
        pendingLocateTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.pendingLocate?.token == token else { return }
                self.clearPendingLocate()
            }
        }
    }

    private func clearPendingLocate() {
        pendingLocateTask?.cancel()
        pendingLocateTask = nil
        pendingLocate = nil
    }

    /// Emits the pending locate command once the visible rows contain every target. Returns `true`
    /// when a command was emitted.
    @discardableResult
    private func tryEmitPendingLocateIfReady() -> Bool {
        guard !isTornDown, !isLoading, let pending = pendingLocate else { return false }
        let displayed = Set(displayedItems.map(\.uri))
        guard pending.highlightURIs.allSatisfy({ displayed.contains($0) }) else { return false }
        clearPendingLocate()
        sendLocateCommand(for: pending.highlightURIs)
        return true
    }

    /// Emits the locate command for highlighted URIs from one place so multi-selection reveals
    /// keep every highlight instead of collapsing to the first item.
    private func sendLocateCommand(for highlightURIs: [FileURI]) {
        guard let first = highlightURIs.first else { return }
        locateCommandSequence &+= 1
        if highlightURIs.count > 1 {
            // Preserve the full highlight set (in reveal order) so all three views select every
            // item instead of shrinking a multi-file reveal down to the first row.
            sendCommand(.locateItems(targetURI: first, highlightURIs: highlightURIs))
        } else {
            sendCommand(.locateItem(first))
        }
    }

    /// Removes only selections whose underlying URI no longer exists, preserving both top-level items
    /// and nested expanded tree-view child items.
    private func pruneDeletedSelectionsOnly() {
        guard !selectedURIs.isEmpty else { return }
        let topLevelURIs = Set(rawItems.map(\.uri))
        var kept: Set<FileURI> = []
        for uri in selectedURIs {
            if topLevelURIs.contains(uri) {
                kept.insert(uri)
            } else if uri.isLocal, let localURL = uri.localFileURL, FileManager.default.fileExists(atPath: localURL.path) {
                kept.insert(uri)
            } else if !uri.isLocal {
                kept.insert(uri)
            }
        }
        if kept != selectedURIs {
            selectedURIs = kept
        }
    }

    private func startWatchingCurrentDirectory() {
        guard !isTornDown else { return }
        watchTask?.cancel()
        watchDebounceTask?.cancel()
        let targetURI = currentURI
        guard targetURI.isLocal else { return }

        watchTask = Task { [weak self, router] in
            for await event in router.watchDirectory(at: targetURI) {
                if Task.isCancelled { return }

                // Ignore events clearly outside this directory (direct children or target dir only).
                switch event {
                case .created(let u), .deleted(let u), .modified(let u):
                    if u != targetURI && u.deletingLastPathComponent != targetURI {
                        continue
                    }
                case .renamed(let from, let to):
                    if from.deletingLastPathComponent != targetURI && to.deletingLastPathComponent != targetURI {
                        continue
                    }
                case .directoryReloadNeeded:
                    break
                }

                await MainActor.run { [weak self] in
                    guard let self, !self.isTornDown, self.currentURI == targetURI else { return }
                    self.watchDebounceTask?.cancel()
                    let elapsed = Date().timeIntervalSince(self.lastWatchRefreshTime)
                    let delayNs: UInt64 = elapsed < 1.5 ? 1_000_000_000 : 450_000_000
                    self.watchDebounceTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: delayNs)
                        if Task.isCancelled { return }
                        await MainActor.run {
                            guard let self, !self.isTornDown, self.currentURI == targetURI else { return }
                            self.lastWatchRefreshTime = Date()
                            self.refreshQuietlyFromWatcher()
                        }
                    }
                }
            }
        }
    }

    private func probeGitStatus(forceRefresh: Bool) {
        guard !isTornDown else { return }
        gitTask?.cancel()
        // Every probe start advances the generation; navigate(changed) and tearDown also advance
        // it, so any earlier in-flight probe/overlay is guaranteed to be stale.
        gitProbeGeneration &+= 1
        let probeGeneration = gitProbeGeneration
        let targetURI = currentURI
        guard targetURI.isLocal else {
            if gitSummary != nil { gitSummary = nil }
            return
        }
        let provider = gitSummaryProvider

        gitTask = Task { [weak self] in
            let summary: GitRepoSummary?
            if let provider {
                summary = await provider(targetURI, forceRefresh)
            } else {
                summary = await GitStatusActor.shared.repoSummary(for: targetURI, forceRefresh: forceRefresh)
            }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, !self.isTornDown,
                      self.currentURI == targetURI,
                      self.gitProbeGeneration == probeGeneration else { return }
                self.applyGitProbeResult(
                    summary: summary,
                    targetURI: targetURI,
                    generation: probeGeneration
                )
            }
        }
    }

    /// Applies a completed Git probe: publishes the newest summary and overlays/clears per-file
    /// badges on the current listing. The latest probe generation always wins (clean/nil included),
    /// small listings update synchronously, and large listings overlay + re-sort + recompute visible
    /// rows off the main actor under the same generation guard.
    private func applyGitProbeResult(summary: GitRepoSummary?, targetURI: FileURI, generation: UInt64) {
        guard !isTornDown, currentURI == targetURI, gitProbeGeneration == generation else { return }
        if gitSummary != summary {
            gitSummary = summary
        }
        scheduleGitStatusOverlay(summary: summary, targetURI: targetURI, generation: generation)
    }

    /// Schedules applying/clearing Git badges for the current listing. Small listings update
    /// synchronously; large listings run the overlay off-main. A no-op (badges already match) is
    /// skipped so clean/nil probes do not perform redundant sorts.
    private func scheduleGitStatusOverlay(summary: GitRepoSummary?, targetURI: FileURI, generation: UInt64) {
        guard !isTornDown, currentURI == targetURI, gitProbeGeneration == generation else { return }
        let raw = rawItems
        let updated = PaneListingPipeline.overlayingGitStatuses(raw, summary: summary)
        guard updated != raw else { return }
        if raw.count <= Self.inlineDisplayThreshold {
            let options = listOptions
            rawItems = updated
            rawItemsSorted = options.sort(updated)
            rawItemsSortedOptions = options
            recomputeDisplayedItems()
            return
        }
        // Large listing: overlay/clear + re-sort + visible-row recomputation off the main actor.
        startGitOverlayOffMain(raw: raw, gitSummary: summary, targetURI: targetURI, generation: generation)
    }

    /// Computes the large-listing Git overlay (status mapping/clearing + one sort + visible rows)
    /// off the main actor. If sort/display options change while it runs, the overlay is restarted
    /// from the unmodified raw listing with the current options. If the listing itself changed, the
    /// overlay is re-scheduled against the current listing (still under the same probe generation)
    /// so Git badges can never be dropped or applied out of order. Any newer probe generation or
    /// directory change discards the result.
    private func startGitOverlayOffMain(
        raw: [FileItem],
        gitSummary: GitRepoSummary?,
        targetURI: FileURI,
        generation: UInt64
    ) {
        let filterQuery = self.filterQuery
        let tag = activeTagFilter
        let spotlight = spotlightResults
        let spotlightMode = isSpotlightMode
        let options = listOptions
        gitOverlayOffMainCount += 1
        Task { [weak self] in
            let overlay = await PaneListingPipeline.makeGitOverlaySnapshotOffMain(
                rawItems: raw,
                gitSummary: gitSummary,
                options: options,
                filterQuery: filterQuery,
                activeTagFilter: tag,
                spotlightResults: spotlight,
                isSpotlightMode: spotlightMode
            )
            await MainActor.run {
                guard let self, !self.isTornDown, self.currentURI == targetURI,
                      self.gitProbeGeneration == generation else { return }
                guard self.rawItems == raw else {
                    // The listing changed while the overlay ran (e.g. a reload completed). Re-apply
                    // this still-current probe result to the current listing instead of dropping it.
                    self.scheduleGitStatusOverlay(
                        summary: gitSummary,
                        targetURI: targetURI,
                        generation: generation
                    )
                    return
                }
                guard self.listOptions == options else {
                    // Options changed (e.g. user switched sort order) while sorting off-main:
                    // restart from the unmodified raw listing with the current options.
                    self.startGitOverlayOffMain(
                        raw: raw,
                        gitSummary: gitSummary,
                        targetURI: targetURI,
                        generation: generation
                    )
                    return
                }
                self.rawItems = overlay.listing.rawItems
                self.rawItemsSorted = overlay.listing.sortedRawItems
                self.rawItemsSortedOptions = overlay.listing.options
                self.appliedListingSnapshotCount += 1
                if self.filterQuery == filterQuery,
                   self.activeTagFilter == tag,
                   self.isSpotlightMode == spotlightMode,
                   self.spotlightResults == spotlight {
                    self.displayGeneration &+= 1
                    self.displayTask?.cancel()
                    self.displayTask = nil
                    self.applyDisplaySnapshot(overlay.display)
                } else {
                    self.recomputeDisplayedItems()
                }
            }
        }
    }

    // MARK: - Filtering & Spotlight Search

    public func recomputeDisplayedItems() {
        guard !isTornDown else { return }
        displayGeneration &+= 1
        let generation = displayGeneration
        displayTask?.cancel()
        displayTask = nil

        let raw = rawItems
        let cachedSorted = rawItemsSorted
        let cachedOptions = rawItemsSortedOptions
        let spotlight = spotlightResults
        let options = listOptions
        let query = filterQuery
        let tag = activeTagFilter
        let spotlightMode = isSpotlightMode

        // Small listings are cheap and stay synchronous (instant filter / first paint); large
        // listings are filtered/sorted off-main, and stale results are dropped by generation.
        let needsOffMainWork = max(raw.count, spotlight.count) > Self.inlineDisplayThreshold
        if needsOffMainWork {
            displayTask = Task { [weak self] in
                let snapshot = await PaneListingPipeline.makeDisplaySnapshotOffMain(
                    rawItems: raw,
                    cachedSortedRaw: cachedSorted,
                    cachedSortedOptions: cachedOptions,
                    spotlightResults: spotlight,
                    options: options,
                    filterQuery: query,
                    activeTagFilter: tag,
                    isSpotlightMode: spotlightMode
                )
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, !self.isTornDown, self.displayGeneration == generation else { return }
                    self.applyDisplaySnapshot(snapshot)
                }
            }
        } else {
            let snapshot = PaneListingPipeline.makeDisplaySnapshot(
                rawItems: raw,
                cachedSortedRaw: cachedSorted,
                cachedSortedOptions: cachedOptions,
                spotlightResults: spotlight,
                options: options,
                filterQuery: query,
                activeTagFilter: tag,
                isSpotlightMode: spotlightMode
            )
            applyDisplaySnapshot(snapshot)
        }
    }

    private func applyDisplaySnapshot(_ snapshot: PaneDisplaySnapshot) {
        if let sorted = snapshot.sortedRawItems,
           let sortedOptions = snapshot.sortedRawOptions,
           sortedOptions == listOptions {
            rawItemsSorted = sorted
            rawItemsSortedOptions = sortedOptions
        }
        if snapshot.displayedItems != displayedItems {
            displayedItems = snapshot.displayedItems
            displayedFolderCount = snapshot.folderCount
            displayedFileCount = snapshot.fileCount
        }
        // A pending locate may now be deliverable (its target rows were just committed).
        _ = tryEmitPendingLocateIfReady()
    }

    private func runSpotlightSearch() {
        guard !isTornDown else { return }
        spotlightTask?.cancel()
        let query = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            spotlightResults = []
            recomputeDisplayedItems()
            return
        }
        let scope = currentURI.isLocal ? currentURI : nil
        spotlightTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            if Task.isCancelled { return }
            for await batch in SearchService.spotlightSearch(query: query, scope: scope, limit: 200) {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, !self.isTornDown, self.isSpotlightMode else { return }
                    if self.spotlightResults != batch {
                        self.spotlightResults = batch
                        self.recomputeDisplayedItems()
                    }
                }
            }
        }
    }
}

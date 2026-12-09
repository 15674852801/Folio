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

/// Manages the full browsing state for a single pane (navigation history, directory items,
/// debounced diff-based FSEvents watching, async Git probe, instant filter / Spotlight search,
/// selection preservation, and commands).
@MainActor
@Observable
public final class PaneViewModel: Identifiable {
    public let id = UUID()
    public let side: PaneSide

    public private(set) var currentURI: FileURI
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

    @ObservationIgnored
    private var spotlightTask: Task<Void, Never>?

    @ObservationIgnored
    private var spotlightResults: [FileItem] = []

    @ObservationIgnored
    private var pendingHighlightURIs: [FileURI] = []

    /// Incremented whenever selection changes so async loads never overwrite newer user clicks.
    @ObservationIgnored
    private var selectionEpoch: UInt64 = 0

    /// Cached metadata for nested expanded tree nodes selected inside `HierarchicalListView`.
    @ObservationIgnored
    private var cachedSelectedItemsByURI: [FileURI: FileItem] = [:]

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
        let byURI = Dictionary(uniqueKeysWithValues: displayedItems.map { ($0.uri, $0) })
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
                    if let firstHighlight = highlightURIs.first {
                        sendCommand(.locateItem(firstHighlight))
                    }
                    return
                }
            }
        }

        if recordHistory && changed {
            backStack.append(currentURI)
            if backStack.count > 100 {
                backStack.removeFirst()
            }
            forwardStack.removeAll()
        }

        currentURI = uri
        pendingHighlightURIs = highlightURIs

        if changed {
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

        loadTask?.cancel()
        watchTask?.cancel()
        watchDebounceTask?.cancel()
        gitTask?.cancel()
        spotlightTask?.cancel()

        rawItems = []
        displayedItems = []
        displayedFolderCount = 0
        displayedFileCount = 0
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
        loadTask?.cancel()
        let shouldShowLoading = isNavigation || rawItems.isEmpty
        if shouldShowLoading {
            isLoading = true
        }
        errorMessage = nil

        let targetURI = currentURI
        let fetchOptions = ListOptions(
            includeHidden: listOptions.includeHidden,
            foldersFirst: listOptions.foldersFirst,
            sortBy: listOptions.sortBy,
            ascending: listOptions.ascending,
            batchSize: 500,
            filterQuery: nil
        )
        let highlights = pendingHighlightURIs
        pendingHighlightURIs = []
        let startSelectionEpoch = selectionEpoch
        // Only stream intermediate partial batches on brand-new directory navigation when the view has no rows yet.
        // Never truncate an already populated list mid-refresh (that causes NSScrollView to jump back to top).
        let allowProgressiveFirstPaint = isNavigation || rawItems.isEmpty

        loadTask = Task { [weak self, router] in
            var accumulated: [FileItem] = []
            do {
                for try await batch in router.listDirectory(at: targetURI, options: fetchOptions) {
                    if Task.isCancelled { return }
                    accumulated.append(contentsOf: batch)
                    if allowProgressiveFirstPaint && (accumulated.count <= 500 || accumulated.count % 1000 == 0) {
                        let snapshot = accumulated
                        await MainActor.run {
                            guard let self, self.currentURI == targetURI else { return }
                            self.applyLoadedItems(snapshot, isQuietRefresh: false)
                        }
                    }
                }
                if Task.isCancelled { return }
                let finalItems = accumulated
                await MainActor.run {
                    guard let self, self.currentURI == targetURI else { return }
                    self.applyLoadedItems(finalItems, isQuietRefresh: !isNavigation)
                    if self.isLoading { self.isLoading = false }
                    if self.errorMessage != nil { self.errorMessage = nil }
                    if targetURI.isRemote {
                        self.onRemoteLoadSucceeded?(targetURI)
                    }

                    if !highlights.isEmpty {
                        self.selectedURIs = Set(highlights)
                        if let firstHighlight = highlights.first {
                            self.sendCommand(.locateItem(firstHighlight))
                        }
                    } else if preserveSelection {
                        // Never overwrite user's latest selection with a stale snapshot, and never wipe
                        // nested expanded tree child selections that still exist on disk.
                        self.pruneDeletedSelectionsOnly()
                    } else if isNavigation && self.selectionEpoch == startSelectionEpoch && self.selectedURIs.isEmpty {
                        // Do not force-select row 0 when navigating if user already clicked something;
                        // leaving empty or preserving user click avoids jarring jumps back to top.
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, self.currentURI == targetURI else { return }
                    self.rawItems = []
                    self.displayedItems = []
                    self.displayedFolderCount = 0
                    self.displayedFileCount = 0
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    /// Quiet, diff-only refresh triggered by `watchDirectory` events.
    /// Completely ignores no-op watcher events (such as deep subtree FSEvents noise) so zero
    /// `@Observable` writes, zero SwiftUI updates, and zero `NSOutlineView` reloads occur when nothing changed.
    private func refreshQuietlyFromWatcher() {
        guard !isLoading else { return }
        let targetURI = currentURI
        let fetchOptions = ListOptions(
            includeHidden: listOptions.includeHidden,
            foldersFirst: listOptions.foldersFirst,
            sortBy: listOptions.sortBy,
            ascending: listOptions.ascending,
            batchSize: 1000,
            filterQuery: nil
        )

        loadTask?.cancel()
        loadTask = Task { [weak self, router] in
            var accumulated: [FileItem] = []
            do {
                for try await batch in router.listDirectory(at: targetURI, options: fetchOptions) {
                    if Task.isCancelled { return }
                    accumulated.append(contentsOf: batch)
                }
                if Task.isCancelled { return }
                let finalItems = accumulated
                await MainActor.run {
                    guard let self, self.currentURI == targetURI else { return }
                    let didChange = self.applyLoadedItems(finalItems, isQuietRefresh: true)
                    if didChange {
                        self.pruneDeletedSelectionsOnly()
                        // Only re-probe Git when directory entries actually changed (breaks git->FSEvents feedback loop).
                        self.probeGitStatus(forceRefresh: true)
                    }
                }
            } catch {
                // Transient watcher errors should never wipe the user's currently visible directory.
            }
        }
    }

    /// Applies newly fetched items while preserving existing `gitStatus` and skipping all `@Observable`
    /// mutations when nothing meaningfully changed. Returns `true` iff `rawItems` changed.
    @discardableResult
    private func applyLoadedItems(_ fetched: [FileItem], isQuietRefresh: Bool) -> Bool {
        let withGit = applyingGitStatuses(to: fetched)
        let sortedNext = listOptions.sort(withGit)
        let sortedPrev = listOptions.sort(rawItems)

        if isQuietRefresh && sortedNext == sortedPrev {
            return false
        }

        if rawItems != withGit {
            rawItems = withGit
        }
        recomputeDisplayedItems()
        return true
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
                    guard let self, self.currentURI == targetURI else { return }
                    self.watchDebounceTask?.cancel()
                    let elapsed = Date().timeIntervalSince(self.lastWatchRefreshTime)
                    let delayNs: UInt64 = elapsed < 1.5 ? 1_000_000_000 : 450_000_000
                    self.watchDebounceTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: delayNs)
                        if Task.isCancelled { return }
                        await MainActor.run {
                            guard let self, self.currentURI == targetURI else { return }
                            self.lastWatchRefreshTime = Date()
                            self.refreshQuietlyFromWatcher()
                        }
                    }
                }
            }
        }
    }

    private func probeGitStatus(forceRefresh: Bool) {
        gitTask?.cancel()
        let targetURI = currentURI
        guard targetURI.isLocal else {
            if gitSummary != nil { gitSummary = nil }
            return
        }

        gitTask = Task { [weak self] in
            let summary = await GitStatusActor.shared.repoSummary(for: targetURI, forceRefresh: forceRefresh)
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.currentURI == targetURI else { return }
                if self.gitSummary != summary {
                    self.gitSummary = summary
                }
                if summary != nil {
                    let updated = self.applyingGitStatuses(to: self.rawItems)
                    if updated != self.rawItems {
                        self.rawItems = updated
                        self.recomputeDisplayedItems()
                    }
                }
            }
        }
    }

    private func applyingGitStatuses(to items: [FileItem]) -> [FileItem] {
        guard let summary = gitSummary, !summary.fileStatuses.isEmpty else { return items }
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

    // MARK: - Filtering & Spotlight Search

    public func recomputeDisplayedItems() {
        var source = isSpotlightMode && !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? spotlightResults
            : rawItems

        if let tag = activeTagFilter {
            source = source.filter { $0.tags.contains(tag) }
        }

        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextDisplayed: [FileItem]
        if !trimmed.isEmpty && !isSpotlightMode {
            let matches = SearchService.fuzzyFilter(items: source, query: trimmed)
            nextDisplayed = matches.map(\.item)
        } else {
            nextDisplayed = listOptions.sort(source)
        }

        if nextDisplayed != displayedItems {
            displayedItems = nextDisplayed
            let folderCount = nextDisplayed.reduce(0) { $0 + ($1.isDirectory ? 1 : 0) }
            displayedFolderCount = folderCount
            displayedFileCount = nextDisplayed.count - folderCount
        }
    }

    private func runSpotlightSearch() {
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
                    guard let self, self.isSpotlightMode else { return }
                    if self.spotlightResults != batch {
                        self.spotlightResults = batch
                        self.recomputeDisplayedItems()
                    }
                }
            }
        }
    }
}

import Foundation
import FolioCore

// MARK: - Hierarchical List Subtree Load State

/// Load state of one expanded directory's children in the hierarchical list view.
///
/// The critical distinction is between `.loaded` (the fetch succeeded — even if the directory is
/// empty) and `.failed` (the fetch failed). A failed fetch must never be cached as a successfully
/// loaded empty directory, otherwise re-expanding or refreshing the node would silently keep
/// showing an empty folder instead of retrying.
public enum SubtreeLoadState: Equatable, Sendable {
    case notLoaded
    case loading
    case loaded
    case failed(message: String?)
}

/// Pure state machine tracking child-load state for directories in the hierarchical list.
///
/// Wired into `HierarchicalListCoordinator`: refresh invalidates all cached subtrees and returns
/// the expanded directories that must be re-fetched; a failed fetch stays retryable on
/// re-expand/refresh; a successfully loaded empty directory stays `.loaded` and is not re-fetched
/// again just because it was expanded a second time.
public struct ExpandedSubtreeCache: Equatable, Sendable {
    private var states: [FileURI: SubtreeLoadState] = [:]

    public init() {}

    public func state(for uri: FileURI) -> SubtreeLoadState {
        states[uri] ?? .notLoaded
    }

    public func isLoaded(_ uri: FileURI) -> Bool {
        state(for: uri) == .loaded
    }

    public func isLoading(_ uri: FileURI) -> Bool {
        state(for: uri) == .loading
    }

    public func isFailed(_ uri: FileURI) -> Bool {
        if case .failed = state(for: uri) { return true }
        return false
    }

    /// A directory needs a fetch unless it is currently loading or already loaded successfully.
    /// Never-loaded and failed directories always need a fetch.
    public func needsLoad(_ uri: FileURI) -> Bool {
        switch state(for: uri) {
        case .notLoaded, .failed:
            return true
        case .loading, .loaded:
            return false
        }
    }

    /// Transitions a directory to `.loading` if a fetch is needed. Returns `true` when the caller
    /// should start a fetch; returns `false` when a load is already in flight or the directory is
    /// already loaded (including a successfully loaded empty directory, which must not loop).
    @discardableResult
    public mutating func beginLoadIfNeeded(_ uri: FileURI) -> Bool {
        guard needsLoad(uri) else { return false }
        states[uri] = .loading
        return true
    }

    public mutating func loadSucceeded(_ uri: FileURI) {
        states[uri] = .loaded
    }

    public mutating func loadFailed(_ uri: FileURI, message: String? = nil) {
        states[uri] = .failed(message: message)
    }

    /// Drops all cached state so the next access re-fetches everything.
    public mutating func invalidateAll() {
        states.removeAll()
    }

    /// Drops cached state for the given directories only.
    public mutating func invalidate(_ uris: some Sequence<FileURI>) {
        for uri in uris {
            states.removeValue(forKey: uri)
        }
    }

    /// Plans a root refresh: all cached subtrees are stale (the root tree is rebuilt from pane
    /// items), so every state is invalidated. Returns the currently expanded directories in
    /// top-down order so the view can re-fetch them and preserve expansion state.
    @discardableResult
    public mutating func invalidateForRefresh(expandedURIs: Set<FileURI>) -> [FileURI] {
        states.removeAll()
        return expandedURIs.sorted { lhs, rhs in
            let lhsDepth = lhs.path.split(separator: "/").count
            let rhsDepth = rhs.path.split(separator: "/").count
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            return lhs.rawValue < rhs.rawValue
        }
    }
}

// MARK: - Hierarchical Child Load Error Row

/// Pure model for the inline error row rendered under an expanded directory whose child fetch
/// failed. Keeps the message, display copy, and retry action title testable without AppKit.
public struct HierarchicalChildErrorRow: Equatable, Sendable {
    public let parentURI: FileURI
    public let message: String
    public let displayText: String
    public let retryTitle: String

    public init(parentURI: FileURI, message: String, retryTitle: String = "重试") {
        self.parentURI = parentURI
        self.message = message
        self.displayText = "无法载入子项目：\(message)"
        self.retryTitle = retryTitle
    }
}

/// Child rows a directory shows for its current child-load state.
public enum HierarchicalTreeChildRow: Equatable, Sendable {
    case item(FileURI)
    case error(HierarchicalChildErrorRow)
}

/// Pure row-model builder for the hierarchical list's child area.
///
/// A failed fetch yields exactly one error row with the failure message and a retry action; a
/// successfully loaded directory yields its children (an empty directory yields nothing, never an
/// error row); loading/not-loaded directories draw their own placeholder/empty rows separately.
public enum HierarchicalTreeRowModel {
    public static let retryActionTitle = "重试"

    /// Error row for a concrete failure message (used when a fetch fails before state is read).
    public static func errorRow(parentURI: FileURI, message: String?) -> HierarchicalChildErrorRow {
        HierarchicalChildErrorRow(
            parentURI: parentURI,
            message: message ?? "未知错误",
            retryTitle: retryActionTitle
        )
    }

    /// Error row for a directory's current load state: only `.failed` yields one.
    public static func errorRow(parentURI: FileURI, state: SubtreeLoadState) -> HierarchicalChildErrorRow? {
        guard case .failed(let message) = state else { return nil }
        return errorRow(parentURI: parentURI, message: message)
    }

    /// Composes the child area for a directory.
    public static func childRows(
        parentURI: FileURI,
        state: SubtreeLoadState,
        loadedChildURIs: [FileURI] = []
    ) -> [HierarchicalTreeChildRow] {
        switch state {
        case .failed(let message):
            return [.error(errorRow(parentURI: parentURI, message: message))]
        case .loaded:
            return loadedChildURIs.map { .item($0) }
        case .notLoaded, .loading:
            return []
        }
    }

    /// Retry transition for a failed directory: clears the failed state so the next
    /// `beginLoadIfNeeded` starts a fresh fetch. Returns whether a fetch is now needed.
    @discardableResult
    public static func prepareRetry(parentURI: FileURI, cache: inout ExpandedSubtreeCache) -> Bool {
        cache.invalidate([parentURI])
        return cache.needsLoad(parentURI)
    }
}

// MARK: - Miller Columns Refresh State

/// Pure snapshot of the open Miller column chain used by `MillerColumnsStore` to plan refreshes
/// and decide whether an existing nested column can be reused or must be retried.
public struct MillerColumnRefreshState: Equatable, Sendable {
    public struct Column: Equatable, Sendable {
        public let id: FileURI
        public let isLoading: Bool
        public let errorMessage: String?
        public let itemCount: Int
        public let selectedURI: FileURI?

        public init(
            id: FileURI,
            isLoading: Bool,
            errorMessage: String?,
            itemCount: Int,
            selectedURI: FileURI?
        ) {
            self.id = id
            self.isLoading = isLoading
            self.errorMessage = errorMessage
            self.itemCount = itemCount
            self.selectedURI = selectedURI
        }

        /// A failed load is an explicit error, never a loaded empty folder.
        public var hasError: Bool { errorMessage != nil }

        /// True when the column finished loading successfully; an empty directory is still loaded.
        public var isLoadedSuccessfully: Bool { !isLoading && !hasError }
    }

    public let rootID: FileURI?
    public let columns: [Column]

    public init(rootID: FileURI? = nil, columns: [Column]) {
        self.rootID = rootID
        self.columns = columns
    }

    /// All columns after the root column. The root column is fed by the pane's `items` property;
    /// every nested column is owned by the Miller view and must be re-fetched on refresh.
    public var nestedColumns: [Column] {
        Array(columns.dropFirst())
    }

    /// Every currently open nested column (including ones that previously failed) is reloaded on
    /// refresh, in chain order.
    public var nestedColumnIDsToReload: [FileURI] {
        nestedColumns.map(\.id)
    }

    /// Nested columns whose last load failed; they must be retried on refresh or re-selection.
    public var failedColumnIDs: [FileURI] {
        nestedColumns.filter(\.hasError).map(\.id)
    }

    public func isColumnLoadedSuccessfully(at index: Int) -> Bool {
        guard columns.indices.contains(index) else { return false }
        return columns[index].isLoadedSuccessfully
    }

    /// A successfully loaded empty directory (`itemCount == 0`, no error, not loading) is loaded.
    public func isEmptyLoadedColumn(at index: Int) -> Bool {
        guard columns.indices.contains(index) else { return false }
        let column = columns[index]
        return column.isLoadedSuccessfully && column.itemCount == 0
    }

    /// Whether the next column after `columnIndex` for `containerURI` can be reused without
    /// restarting its load.
    ///
    /// A column that failed (`errorMessage != nil`) returns `false` so the caller retries instead
    /// of treating failure as an already-open folder. A successfully loaded (possibly empty)
    /// column and a column whose load is already in flight can both be reused; only failure forces
    /// a retry.
    public func canReuseNextColumn(for containerURI: FileURI, afterColumn columnIndex: Int) -> Bool {
        let nextIndex = columnIndex + 1
        guard columns.indices.contains(nextIndex) else { return false }
        let next = columns[nextIndex]
        return next.id == containerURI && !next.hasError
    }
}

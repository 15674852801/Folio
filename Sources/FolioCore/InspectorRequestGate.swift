import Foundation

// MARK: - Inspector Request Gate

/// Identifies one selection/directory generation of Inspector async work.
///
/// The token captures the generation number and the selection identity at the moment the request
/// began. Async work must carry its token and ask `InspectorRequestGate.isCurrent(_:)` before
/// writing any result back; a token from an older generation is always stale, even when the user
/// navigated back to the same URI (A → B → A).
public struct InspectorRequestToken: Hashable, Sendable {
    public let generation: UInt64
    public let selectedURI: FileURI?
    public let directoryURI: FileURI

    public init(generation: UInt64, selectedURI: FileURI?, directoryURI: FileURI) {
        self.generation = generation
        self.selectedURI = selectedURI
        self.directoryURI = directoryURI
    }
}

/// Monotonic generation gate for InspectorView's asynchronous loads.
///
/// Call `begin(selectedURI:directoryURI:)` whenever the selection or current directory changes
/// (and once when the inspector appears). Every async result must be applied only if
/// `isCurrent(token)` is still `true`; stale tokens are rejected. `invalidate()` bumps the
/// generation and clears the current token so in-flight work (for example after `onDisappear`)
/// can no longer write state.
///
/// The gate is a value type so it can live in SwiftUI `@State`; all callers are expected to use
/// it from the same isolation domain (the main actor in InspectorView).
public struct InspectorRequestGate: Sendable {
    public private(set) var current: InspectorRequestToken?
    private var generation: UInt64 = 0

    public init() {}

    /// Starts a new generation for the given selection/directory and returns its token.
    /// Any token issued by an earlier `begin` or invalidated is immediately stale.
    @discardableResult
    public mutating func begin(selectedURI: FileURI?, directoryURI: FileURI) -> InspectorRequestToken {
        generation &+= 1
        let token = InspectorRequestToken(
            generation: generation,
            selectedURI: selectedURI,
            directoryURI: directoryURI
        )
        current = token
        return token
    }

    /// Invalidates the current generation (for example when the inspector disappears). The
    /// generation counter still advances so a subsequent `begin` never reuses an old token.
    public mutating func invalidate() {
        generation &+= 1
        current = nil
    }

    /// True only when `token` is the latest issued generation.
    public func isCurrent(_ token: InspectorRequestToken) -> Bool {
        current == token
    }

    /// True only when `token` is the latest issued generation **and** the selection identity still
    /// matches. The identity check guards against callers that forgot to call `begin` on a
    /// selection change.
    public func isCurrent(
        _ token: InspectorRequestToken,
        selectedURI: FileURI?,
        directoryURI: FileURI
    ) -> Bool {
        guard let current, current == token else { return false }
        return current.selectedURI == selectedURI && current.directoryURI == directoryURI
    }
}

// MARK: - Inspector Load Identity & Refresh Policy

/// Pure identity of one Inspector load.
///
/// `InspectorView` uses this as its `.task(id:)` key so async loads re-run not only when the
/// selection/directory changes, but also when:
/// - the selected item's content fingerprint changes for the same URI (`selectedSize` /
///   `selectedModifiedAt`, for example a file growing in place or a directory's mtime changing), or
/// - the pane's `refreshEpoch` bumps after a refresh/mutation while the URI stays the same.
///
/// Two loads with identical inputs produce an equal key, so re-renders with unchanged inputs do
/// not restart the task.
public struct InspectorLoadKey: Hashable, Sendable {
    public let selectedURI: FileURI?
    public let directoryURI: FileURI
    public let selectedSize: Int64?
    public let selectedModifiedAt: Date?
    public let refreshEpoch: UInt64

    public init(
        selectedURI: FileURI?,
        directoryURI: FileURI,
        selectedSize: Int64? = nil,
        selectedModifiedAt: Date? = nil,
        refreshEpoch: UInt64 = 0
    ) {
        self.selectedURI = selectedURI
        self.directoryURI = directoryURI
        self.selectedSize = selectedSize
        self.selectedModifiedAt = selectedModifiedAt
        self.refreshEpoch = refreshEpoch
    }

    /// Builds the load key from the currently selected item (if any), the current directory and
    /// the pane's refresh epoch.
    public init(item: FileItem?, directoryURI: FileURI, refreshEpoch: UInt64 = 0) {
        self.init(
            selectedURI: item?.uri,
            directoryURI: directoryURI,
            selectedSize: item?.size,
            selectedModifiedAt: item?.modifiedAt,
            refreshEpoch: refreshEpoch
        )
    }

    /// Whether loading `self` after `previous` must bypass the folder-size cache.
    ///
    /// True when the refresh epoch changed (an explicit refresh/mutation happened) or when the
    /// same selected item in the same directory is reloaded with a different content fingerprint
    /// (size or modification date changed). A first load (`previous == nil`) never forces a
    /// refresh, and ordinary navigation to a different URI does not either.
    public func requiresForceRefresh(comparedTo previous: InspectorLoadKey?) -> Bool {
        guard let previous else { return false }
        if refreshEpoch != previous.refreshEpoch {
            return true
        }
        if selectedURI != nil,
           selectedURI == previous.selectedURI,
           directoryURI == previous.directoryURI {
            return selectedSize != previous.selectedSize
                || selectedModifiedAt != previous.selectedModifiedAt
        }
        return false
    }

    /// The refresh actions the Inspector must apply when moving from `previous` to `self`.
    ///
    /// `recomputeDirectorySize` is only true when a refresh hits the same directory view while a
    /// directory size was already displayed or being computed, so that size is recomputed with
    /// `forceRefresh: true` instead of clearing to the manual button.
    public func refreshDirective(
        comparedTo previous: InspectorLoadKey?,
        wasDirectorySizeActive: Bool
    ) -> InspectorRefreshDirective {
        let forceSizeRefresh = requiresForceRefresh(comparedTo: previous)
        let isDirectoryView = selectedURI == nil && previous?.selectedURI == nil
        let isSameDirectory = previous?.directoryURI == directoryURI
        return InspectorRefreshDirective(
            forceSizeRefresh: forceSizeRefresh,
            recomputeDirectorySize: forceSizeRefresh
                && isDirectoryView
                && isSameDirectory
                && wasDirectorySizeActive
        )
    }
}

/// Refresh actions derived from an `InspectorLoadKey` transition.
public struct InspectorRefreshDirective: Equatable, Sendable {
    /// Folder/directory size lookups must bypass the cache (`cachedSize(forceRefresh: true)` /
    /// `size(for:forceRefresh: true)`) so in-place content changes and refresh epochs are
    /// reflected instead of returning a stale cached size.
    public let forceSizeRefresh: Bool
    /// A previously displayed/computed directory size should be recomputed automatically.
    public let recomputeDirectorySize: Bool

    public init(forceSizeRefresh: Bool, recomputeDirectorySize: Bool) {
        self.forceSizeRefresh = forceSizeRefresh
        self.recomputeDirectorySize = recomputeDirectorySize
    }
}

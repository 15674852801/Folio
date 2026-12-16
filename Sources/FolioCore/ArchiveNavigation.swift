import Foundation

// MARK: - Archive Browse Target Resolution

/// Resolves which archives can be browsed directly as virtual folders, and materializes the ones
/// that cannot (remote archive files and archives nested inside another archive).
///
/// `archive://<host>!/<inner>` can only address a *local* archive host. A remote archive such as
/// `sftp://host/bundle.zip` or a nested entry such as `archive:///a/outer.zip!/inner.zip` must be
/// streamed to a local archive file first; navigating to the raw URI would produce an invalid host
/// and a confusing "not found" error.
///
/// Materialized archives live under `TMPDIR/FolioArchiveWorkspaces/<uuid>-<name>`. They are
/// temporary, disposable artifacts (never a cache): the app registers each one as active while a
/// tab/pane references it, releases it when the last referencing tab closes, and calls
/// ``cleanupStaleWorkspaces(in:maxCount:maxAge:recentGracePeriod:now:activeURLs:fileManager:)`` at
/// launch and opportunistically to evict expired or over-capacity *inactive* workspaces. Active
/// workspaces and freshly materialized ones (within the grace period) are never deleted.
public enum ArchiveBrowseTarget {
    /// Managed directory under `TMPDIR` holding materialized remote / nested archives.
    static let workspacesDirectoryName = "FolioArchiveWorkspaces"

    // MARK: Lifecycle Defaults

    /// Default maximum number of materialized workspaces retained. Active and recent workspaces
    /// count toward the budget but are never deleted, so the directory may temporarily exceed it.
    public static let defaultWorkspaceMaxCount = 8

    /// Default age after which an inactive materialized workspace is considered expired (24 hours).
    public static let defaultWorkspaceMaxAge: TimeInterval = 24 * 60 * 60

    /// Default recency window used for capacity eviction: a materialized workspace younger than
    /// this is never evicted just because the directory is over capacity (it protects a
    /// just-closed tab from being evicted immediately and keeps a materialization that is racing
    /// with pane navigation / tab-close bookkeeping). Age expiry is governed by `maxAge`; pass an
    /// explicit `recentGracePeriod` to also protect entries older than `maxAge`.
    public static let defaultWorkspaceRecentGracePeriod: TimeInterval = 15 * 60

    // MARK: Active Workspace Registry

    /// Thread-safe process-wide registry of materialized workspace files that are actively
    /// referenced by open tabs/panes (or by a materialization that has not navigated yet).
    ///
    /// `WorkspaceViewModel` registers on materialization and releases on tab close (keeping any
    /// workspace still referenced by the remaining tabs / history). The registry stores the
    /// originally registered URL so callers can compare against the URL they passed in; matching
    /// for cleanup normalizes symlinked temp paths (e.g. `/var` vs `/private/var`).
    private final class ActiveWorkspaceRegistry: @unchecked Sendable {
        static let shared = ActiveWorkspaceRegistry()

        private let lock = NSLock()
        private var urlsByPath: [String: URL] = [:]

        func register(_ url: URL) {
            let key = ArchiveBrowseTarget.normalizedPath(url)
            lock.withLock {
                urlsByPath[key] = url
            }
        }

        func release(_ url: URL) {
            let key = ArchiveBrowseTarget.normalizedPath(url)
            _ = lock.withLock {
                urlsByPath.removeValue(forKey: key)
            }
        }

        func allURLs() -> Set<URL> {
            lock.withLock { Set(urlsByPath.values) }
        }
    }

    /// Normalized path used for workspace identity / matching. Uses `realpath(3)` so the same
    /// workspace compares equal whether referenced via `/var/...` or `/private/var/...`, or
    /// `/tmp/...` vs `/private/tmp/...` (which `URL.resolvingSymlinksInPath()` does not normalize).
    static func normalizedPath(_ url: URL) -> String {
        ArchiveWorkingCopy.canonicalIdentityPath(url)
    }

    /// Marks a materialized archive workspace as active, protecting it from cleanup.
    public static func registerActiveWorkspace(_ url: URL) {
        ActiveWorkspaceRegistry.shared.register(url)
    }

    /// Releases an active archive workspace reference. The file itself is not deleted; inactive
    /// workspaces are reclaimed by ``cleanupStaleWorkspaces(in:maxCount:maxAge:recentGracePeriod:now:activeURLs:fileManager:)``
    /// once they are expired or over capacity.
    public static func releaseActiveWorkspace(_ url: URL) {
        ActiveWorkspaceRegistry.shared.release(url)
    }

    /// Materialized archive workspaces currently registered as active. Active workspaces are
    /// never deleted by cleanup.
    public static var activeWorkspaceURLs: Set<URL> {
        ActiveWorkspaceRegistry.shared.allURLs()
    }

    // MARK: Stale Workspace Cleanup

    /// Removes expired and over-capacity *inactive* materialized archive workspaces.
    ///
    /// Deterministic and injectable for tests: `directory`, `maxCount`, `maxAge`,
    /// `recentGracePeriod`, `now` and `activeURLs` are all caller-controlled, and modification
    /// dates are read from the file attributes (never from wall-clock sleeps).
    ///
    /// Eviction rules:
    /// - **Active** workspaces (registered in the active registry, or included in `activeURLs`)
    ///   are never deleted.
    /// - **Age expiry**: a non-active workspace with age `>= maxAge` is expired and removed. Age
    ///   expiry is always governed by `maxAge` unless an explicit `recentGracePeriod` is supplied
    ///   and the workspace is younger than that grace window (which lets a caller protect a
    ///   workspace that may still be in use even though it is older than `maxAge`).
    /// - **Capacity**: remaining non-active workspaces younger than the recency window
    ///   (`recentGracePeriod`, defaulting to ``defaultWorkspaceRecentGracePeriod``) are protected
    ///   from capacity eviction. Other workspaces are evicted oldest-first until at most
    ///   `maxCount` entries remain. Active/recent entries count toward the total but can never be
    ///   evicted, so the directory may temporarily hold more than `maxCount` workspaces.
    /// - Only regular files directly inside the managed directory are considered; subdirectories
    ///   and symlinks are never touched.
    ///
    /// - Parameters:
    ///   - directory: Managed workspace directory; defaults to `TMPDIR/FolioArchiveWorkspaces`.
    ///   - maxCount: Maximum number of retained workspaces (clamped to `>= 0`).
    ///   - maxAge: Age after which an inactive workspace expires, in seconds (clamped to `>= 0`).
    ///   - recentGracePeriod: Age below which a workspace is treated as recent, in seconds
    ///     (clamped to `>= 0`). `nil` uses ``defaultWorkspaceRecentGracePeriod`` for capacity
    ///     protection and leaves age expiry governed solely by `maxAge`; an explicit value also
    ///     shields non-active workspaces younger than the window from age expiry.
    ///   - now: Reference time for age calculations, injectable for deterministic tests.
    ///   - activeURLs: Extra active workspace file URLs to protect (in addition to the registry).
    ///   - fileManager: File manager used for scanning and removal.
    /// - Returns: The workspace file URLs that were removed, in eviction order (oldest first).
    @discardableResult
    public static func cleanupStaleWorkspaces(
        in directory: URL? = nil,
        maxCount: Int = ArchiveBrowseTarget.defaultWorkspaceMaxCount,
        maxAge: TimeInterval = ArchiveBrowseTarget.defaultWorkspaceMaxAge,
        recentGracePeriod: TimeInterval? = nil,
        now: Date = Date(),
        activeURLs: Set<URL> = [],
        fileManager: FileManager = .default
    ) -> [URL] {
        let fm = fileManager
        let root = directory ?? fm.temporaryDirectory
            .appendingPathComponent(workspacesDirectoryName, isDirectory: true)

        let activePaths = Set(
            (activeURLs.map(normalizedPath) + ActiveWorkspaceRegistry.shared.allURLs().map(normalizedPath))
        )
        let explicitGrace = recentGracePeriod.map { max(0, $0) }
        let capacityGrace = explicitGrace ?? max(0, ArchiveBrowseTarget.defaultWorkspaceRecentGracePeriod)
        let ageLimit = max(0, maxAge)
        let capacity = max(0, maxCount)

        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey
        ]
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            return []
        }

        struct Candidate {
            let url: URL
            let modified: Date
            let age: TimeInterval
            let isProtectedFromCapacity: Bool
            let isExpired: Bool
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(entries.count)
        for url in entries {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let modified = values.contentModificationDate else {
                continue
            }
            let age = now.timeIntervalSince(modified)
            let isActive = activePaths.contains(normalizedPath(url))
            let isProtectedFromCapacity = isActive || age < capacityGrace
            // Age expiry is driven by `maxAge`. An explicit `recentGracePeriod` may additionally
            // protect a non-active workspace that is still within the recency window.
            let isExpired = !isActive
                && age >= ageLimit
                && (explicitGrace.map { age >= $0 } ?? true)
            candidates.append(Candidate(
                url: url,
                modified: modified,
                age: age,
                isProtectedFromCapacity: isProtectedFromCapacity,
                isExpired: isExpired
            ))
        }

        // Oldest first; path is a deterministic tie-breaker for identical mtimes.
        candidates.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified < rhs.modified }
            return lhs.url.path < rhs.url.path
        }

        var survivors: [Candidate] = []
        var toRemove: [Candidate] = []
        survivors.reserveCapacity(candidates.count)
        for candidate in candidates {
            if candidate.isExpired {
                toRemove.append(candidate)
            } else {
                survivors.append(candidate)
            }
        }

        // Capacity eviction: oldest survivors outside the recency window first. Active/recent
        // workspaces are skipped, so when they alone exceed the budget nothing else is deleted.
        var excess = survivors.count - capacity
        if excess > 0 {
            var kept: [Candidate] = []
            kept.reserveCapacity(survivors.count)
            for candidate in survivors {
                if excess > 0 && !candidate.isProtectedFromCapacity {
                    toRemove.append(candidate)
                    excess -= 1
                } else {
                    kept.append(candidate)
                }
            }
            survivors = kept
        }

        var removed: [URL] = []
        removed.reserveCapacity(toRemove.count)
        for candidate in toRemove {
            if (try? fm.removeItem(at: candidate.url)) != nil {
                removed.append(candidate.url)
            }
        }
        return removed
    }

    // MARK: Target Resolution & Materialization

    /// Archive root URI for a local archive file. Returns `nil` for remote archives and nested
    /// archive entries (they cannot be addressed directly and must be materialized first).
    public static func directArchiveRootURI(for item: FileItem) -> FileURI? {
        guard item.isArchive, let localPath = item.uri.localFileURL?.path else { return nil }
        return FileURI.archive(filePath: localPath, innerPath: "")
    }

    /// Streams any archive source that is not directly addressable (remote archive file or a
    /// nested archive entry) into a uniquely named local temp file, keeping its archive extension
    /// so ZIP / bsdtar detection still works. Returns the local file URL.
    ///
    /// The materialized file is registered as an active workspace, so stale-workspace cleanup
    /// cannot remove it while a tab/pane is using it. On failure or cancellation the partial file
    /// is removed and nothing is registered; `CancellationError` propagates.
    public static func materializeArchiveForBrowsing(uri: FileURI, router: VFSRouter) async throws -> URL {
        // A local file already is its own materialization.
        if uri.isLocal, let localURL = uri.localFileURL {
            return localURL
        }

        try Task.checkCancellation()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory
            .appendingPathComponent(workspacesDirectoryName, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let destination = directory.appendingPathComponent("\(UUID().uuidString)-\(archiveFileName(for: uri))")
        do {
            try await ArchiveWorkingCopy.streamToFile(from: uri, to: destination, router: router)
            registerActiveWorkspace(destination)
            return destination
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    /// Wraps a materialized local archive file as the `archive://...!/` root URI.
    public static func archiveRootURI(forMaterializedArchive url: URL) -> FileURI {
        FileURI.archive(filePath: url.path, innerPath: "")
    }

    /// Safe local filename for a materialized archive, preserving the leaf (including its archive
    /// extension, e.g. `inner.zip` / `备份.tar.gz`) so the materialized file stays recognizable and
    /// ZIP magic detection / archive-tool selection behave exactly like the original. Falls back to
    /// `archive.zip` when the leaf is unusable (empty, `/`, `.`, `..`).
    static func archiveFileName(for uri: FileURI) -> String {
        ArchiveWorkingCopy.safeLeafName(for: uri, fallback: "archive.zip")
    }
}

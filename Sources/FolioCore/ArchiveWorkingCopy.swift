import Foundation
import Darwin

// MARK: - Independent Working Copies for External Apps / Editors

/// Creates independent, writable working copies for non-local files (archive members, remote files)
/// before handing them to external applications or code editors.
///
/// This is deliberately separate from `ArchiveFileProvider`'s `FolioArchiveCache` preview cache:
/// external apps and editors may rewrite the file in place, so every open/editor session gets its
/// own private directory under `TMPDIR/FolioWorkingCopies/<uuid>/<name>`. The shared preview cache
/// stays untouched and its integrity checks keep working.
///
/// **Edits are never written back.** A working copy is a temporary, disposable artifact: saving in
/// the external app only changes `TMPDIR/FolioWorkingCopies/<uuid>/<name>`; the original archive
/// entry or remote file is never updated. The app reclaims old copies with
/// ``cleanupStaleWorkingCopies(in:maxCount:maxAge:modifiedExtremeAge:recentGracePeriod:now:activeURLs:fileManager:)``
/// at launch and opportunistically after external opens, while protecting recent copies (an
/// external editor may still hold them open), copies registered as active for this session via
/// ``registerActiveWorkingCopy(_:)``, and copies that were modified by an external app (retained
/// until an extreme age unless they are still active).
///
/// Every copy produced by ``makeWorkingCopy(for:router:)`` gets a hidden baseline fingerprint
/// sidecar (`.folio-working-copy.json`) recording its original name, size, mtime and SHA-256, so
/// modified-copy protection keeps working after a process restart.
public enum ArchiveWorkingCopy {
    /// Root folder for working copies inside the user's temporary directory.
    static let rootDirectoryName = "FolioWorkingCopies"

    // MARK: Lifecycle Defaults

    /// Default maximum number of working copies retained. Recent and active copies count toward
    /// the budget but are never deleted, so the directory may temporarily exceed it.
    public static let defaultWorkingCopyMaxCount = 30

    /// Default age after which an inactive working copy is considered stale (7 days).
    public static let defaultWorkingCopyMaxAge: TimeInterval = 7 * 24 * 60 * 60

    /// Default recency window used for capacity eviction: a working copy younger than this is
    /// never evicted just because the root is over capacity, because an external editor launched
    /// from Folio may still have it open / rewrite it (1 hour). Age expiry is governed by
    /// `maxAge`; pass an explicit `recentGracePeriod` to also protect copies older than `maxAge`.
    public static let defaultWorkingCopyRecentGracePeriod: TimeInterval = 60 * 60

    /// Default extreme age after which a non-active working copy that was modified by an external
    /// app becomes eligible for age expiry (7 days). Externally modified copies are never evicted
    /// by capacity and survive normal age expiry for this long so edits can still be saved back
    /// manually by the user.
    public static let defaultWorkingCopyModifiedExtremeAge: TimeInterval = 7 * 24 * 60 * 60

    // MARK: Content-Hash Observation (Tests)

    /// Task-local observation hook fired whenever this type computes a SHA-256 content hash for a
    /// working copy (baseline capture or external-modification detection), receiving the payload
    /// file URL being hashed.
    ///
    /// Tests wrap the operation under test with
    /// `ArchiveWorkingCopy.$onContentHashComputed.withValue({ url in ... }) { ... }` to count hash
    /// reads precisely. `@TaskLocal` keeps concurrent test tasks isolated and production leaves it
    /// `nil` (zero overhead); this is deliberately not a process-global mutable `static var`.
    @TaskLocal public static var onContentHashComputed: (@Sendable (URL) -> Void)?

    // MARK: Active Working-Copy Registry

    /// Thread-safe process-wide registry of working copies opened during this session.
    ///
    /// `WorkspaceViewModel` registers a copy right before handing it to an external app/editor
    /// (and unregisters it again if the launch fails). Registered copies are never removed by
    /// cleanup for the rest of the session. Matching normalizes symlinked temp paths (e.g.
    /// `/var` vs `/private/var`, `/tmp` vs `/private/tmp`) through
    /// ``canonicalIdentityPath(_:)``.
    private final class ActiveWorkingCopyRegistry: @unchecked Sendable {
        static let shared = ActiveWorkingCopyRegistry()

        private let lock = NSLock()
        private var urlsByPath: [String: URL] = [:]

        func register(_ url: URL) {
            let key = ArchiveWorkingCopy.normalizedPath(url)
            lock.withLock {
                urlsByPath[key] = url
            }
        }

        func unregister(_ url: URL) {
            let key = ArchiveWorkingCopy.normalizedPath(url)
            _ = lock.withLock {
                urlsByPath.removeValue(forKey: key)
            }
        }

        func allURLs() -> Set<URL> {
            lock.withLock { Set(urlsByPath.values) }
        }

        /// Resets the registry. When `rootPath` is supplied only entries at/under that canonical
        /// path are removed, which lets parallel tests clear their own registrations without
        /// disturbing unrelated ones.
        func reset(underRoot rootPath: String? = nil) {
            lock.withLock {
                guard let rootPath else {
                    urlsByPath.removeAll()
                    return
                }
                urlsByPath = urlsByPath.filter { key, _ in
                    !(key == rootPath || key.hasPrefix(rootPath + "/"))
                }
            }
        }
    }

    /// Marks a working copy (its file URL or its per-copy directory URL) as active for this
    /// session, protecting it from cleanup. If the copy does not yet carry a baseline fingerprint
    /// sidecar (e.g. a manually created directory), a best-effort baseline is captured now so
    /// later external edits are still detected.
    public static func registerActiveWorkingCopy(_ url: URL) {
        ActiveWorkingCopyRegistry.shared.register(url)
        captureBaselineIfNeeded(for: url)
    }

    /// Releases a working copy registered with ``registerActiveWorkingCopy(_:)``. The copy itself
    /// is not deleted; it becomes eligible for the normal age/capacity (or modified-retention)
    /// rules on the next cleanup pass.
    public static func unregisterActiveWorkingCopy(_ url: URL) {
        ActiveWorkingCopyRegistry.shared.unregister(url)
    }

    /// Working copies currently registered as active for this session. Active copies are never
    /// removed by cleanup.
    public static var activeWorkingCopyURLs: Set<URL> {
        ActiveWorkingCopyRegistry.shared.allURLs()
    }

    /// Clears the process-wide active working-copy registry. Test-only helper: production code
    /// unregisters individual URLs as launches fail, so the registry does not leak between tests.
    public static func resetActiveWorkingCopiesForTesting() {
        ActiveWorkingCopyRegistry.shared.reset()
    }

    /// Clears only the active registry entries at/under `rootDirectory` (test hygiene for parallel
    /// suites that use isolated temp roots).
    static func resetActiveWorkingCopiesForTesting(in rootDirectory: URL) {
        ActiveWorkingCopyRegistry.shared.reset(underRoot: canonicalIdentityPath(rootDirectory))
    }

    // MARK: Baseline Fingerprint Metadata

    /// Hidden sidecar written inside each working-copy directory. Cleanup ignores it when
    /// computing a copy's recency and when scanning the managed root, so writing metadata never
    /// keeps a stale copy alive and never turns the sidecar itself into a cleanup candidate.
    static let baselineMetadataFileName = ".folio-working-copy.json"

    /// Files up to this size get a SHA-256 baseline (files larger than this rely on size and mtime,
    /// so cleanup does not have to read very large copies on every pass).
    static let baselineContentHashLimit: Int64 = 64 * 1024 * 1024

    /// Tolerance used when deciding whether a newer file mtime means an external modification.
    /// A file written within ±2s of the recorded baseline mtime is considered unchanged unless its
    /// size or content hash differs; an mtime that was aged *older* is never treated as modified.
    static let baselineModificationTolerance: TimeInterval = 2

    /// Persisted fingerprint of the working copy as originally materialized.
    struct WorkingCopyBaseline: Codable, Equatable, Sendable {
        static let currentVersion = 1

        let version: Int
        let fileName: String
        let size: Int64
        /// Baseline file modification time as seconds since 1970 (matches `Date.timeIntervalSince1970`).
        let baselineModificationDate: TimeInterval
        /// Lowercase hex SHA-256 of the original bytes, or `nil` for files above
        /// ``ArchiveWorkingCopy/baselineContentHashLimit``.
        let sha256: String?
    }

    static func baselineMetadataURL(inCopyDirectory directory: URL) -> URL {
        directory.appendingPathComponent(baselineMetadataFileName, isDirectory: false)
    }

    /// Validates the `fileName` stored in metadata before it is joined to the copy directory, so a
    /// tampered sidecar can never point outside the copy directory.
    static func isSafeBaselineFileName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        guard (name as NSString).lastPathComponent == name else { return false }
        guard !name.contains("/"), !name.contains("\\") else { return false }
        return true
    }

    /// Reads the baseline sidecar stored in `directory`. Missing, unreadable, malformed,
    /// unsupported-version or unsafe metadata yields `nil` (the copy is then treated as a manual
    /// directory / unmodified).
    static func readBaseline(inCopyDirectory directory: URL) -> WorkingCopyBaseline? {
        let metadataURL = baselineMetadataURL(inCopyDirectory: directory)
        guard let data = try? Data(contentsOf: metadataURL),
              let baseline = try? JSONDecoder().decode(WorkingCopyBaseline.self, from: data),
              baseline.version == WorkingCopyBaseline.currentVersion,
              baseline.size >= 0,
              baseline.baselineModificationDate.isFinite,
              isSafeBaselineFileName(baseline.fileName),
              baseline.fileName.caseInsensitiveCompare(baselineMetadataFileName) != .orderedSame else {
            return nil
        }
        return baseline
    }

    /// Captures the current state of `fileURL` as the baseline fingerprint and persists it inside
    /// `directory` as `.folio-working-copy.json`.
    ///
    /// The sidecar write itself is excluded from the copy's recency: writing it updates the
    /// directory mtime, so the previous directory mtime is restored afterwards. That keeps "age
    /// the copy" tests and the launch-time cleanup policy based on the copy payload only.
    @discardableResult
    static func writeBaseline(
        forFileAt fileURL: URL,
        inCopyDirectory directory: URL,
        fileManager fm: FileManager = .default
    ) throws -> WorkingCopyBaseline {
        guard fileURL.lastPathComponent.caseInsensitiveCompare(baselineMetadataFileName) != .orderedSame else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        guard let size = ArchiveFileIdentity.regularFileSize(atPath: fileURL.path),
              let stamp = ArchiveFileStamp.read(atPath: fileURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let hash: String?
        if size <= baselineContentHashLimit {
            Self.onContentHashComputed?(fileURL)
            hash = ArchiveFileHash.sha256Hex(atPath: fileURL.path)
        } else {
            hash = nil
        }
        let baseline = WorkingCopyBaseline(
            version: WorkingCopyBaseline.currentVersion,
            fileName: fileURL.lastPathComponent,
            size: size,
            baselineModificationDate: stamp.modifiedAt.timeIntervalSince1970,
            sha256: hash
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(baseline)
        let previousDirectoryModificationDate = (try? fm.attributesOfItem(atPath: directory.path))?[.modificationDate] as? Date
        try data.write(to: baselineMetadataURL(inCopyDirectory: directory), options: .atomic)
        if let previousDirectoryModificationDate {
            try? fm.setAttributes([.modificationDate: previousDirectoryModificationDate], ofItemAtPath: directory.path)
        }
        return baseline
    }

    /// Returns the sole regular payload file of a working-copy directory, excluding the hidden
    /// metadata sidecar. Used to capture a baseline when an untracked directory is registered as
    /// active; returns `nil` when the directory does not contain exactly one payload file.
    private static func solePayloadFile(in directory: URL, fileManager fm: FileManager) -> URL? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: []) else {
            return nil
        }
        var found: URL?
        for entry in entries {
            if entry.lastPathComponent.caseInsensitiveCompare(baselineMetadataFileName) == .orderedSame { continue }
            guard let values = try? entry.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true else {
                continue
            }
            guard found == nil else { return nil }
            found = entry
        }
        return found
    }

    /// Best-effort baseline capture performed at registration time. Copies produced by
    /// ``makeWorkingCopy(for:router:)`` already carry a sidecar (which is never overwritten).
    private static func captureBaselineIfNeeded(for url: URL) {
        let fm = FileManager.default
        let canonical = URL(fileURLWithPath: canonicalIdentityPath(url))
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: canonical.path, isDirectory: &isDirectory) else { return }
        let directory: URL
        let payload: URL
        if isDirectory.boolValue {
            directory = canonical
            guard let sole = solePayloadFile(in: directory, fileManager: fm) else { return }
            payload = sole
        } else {
            payload = canonical
            directory = canonical.deletingLastPathComponent()
        }
        guard payload.lastPathComponent.caseInsensitiveCompare(baselineMetadataFileName) != .orderedSame else { return }
        let sidecar = baselineMetadataURL(inCopyDirectory: directory)
        // Never overwrite an existing baseline: it records the original materialized content,
        // which may already differ from what is on disk if the user edited the copy.
        guard !fm.fileExists(atPath: sidecar.path) else { return }
        _ = try? writeBaseline(forFileAt: payload, inCopyDirectory: directory, fileManager: fm)
    }

    /// Whether the working copy in `copyDirectory` was modified by an external app / editor.
    ///
    /// Rules (all relative to the persisted baseline):
    /// - current size differs from the baseline size, or
    /// - the current payload file mtime is newer than the baseline mtime by more than
    ///   ``baselineModificationTolerance`` (2s), or
    /// - when both size and mtime are unchanged, the baseline has a SHA-256 and the current
    ///   content hash differs (or cannot be read).
    ///
    /// The cheap metadata checks (`size`, then `mtime`) run first; a full-file SHA-256 is only
    /// computed when both are unchanged. Cleanup additionally calls this only for entries that are
    /// about to be evicted (age or capacity), so active and unaffected copies are never hashed.
    ///
    /// Aging the payload mtime *older* while content and size stay unchanged is not a
    /// modification. A missing or non-regular payload file is treated as unmodified so normal
    /// age/capacity rules apply.
    static func isExternallyModified(
        copyDirectory: URL,
        baseline: WorkingCopyBaseline,
        fileManager fm: FileManager = .default
    ) -> Bool {
        let payloadURL = copyDirectory.appendingPathComponent(baseline.fileName, isDirectory: false)
        guard let currentSize = ArchiveFileIdentity.regularFileSize(atPath: payloadURL.path),
              let currentStamp = ArchiveFileStamp.read(atPath: payloadURL.path) else {
            return false
        }
        if currentSize != baseline.size { return true }
        let currentModificationDate = currentStamp.modifiedAt.timeIntervalSince1970
        if currentModificationDate > baseline.baselineModificationDate + baselineModificationTolerance {
            return true
        }
        if let expectedHash = baseline.sha256 {
            Self.onContentHashComputed?(payloadURL)
            guard let currentHash = ArchiveFileHash.sha256Hex(atPath: payloadURL.path) else { return true }
            if currentHash != expectedHash { return true }
        }
        return false
    }

    /// Returns a local URL that an external app may safely open or edit.
    ///
    /// - Local `file://` URIs return the original file URL (no copy).
    /// - Archive entries and remote URIs are streamed into a fresh working-copy directory.
    ///
    /// The returned file is an independent temporary copy: changes made to it are never written
    /// back to the original archive entry or remote file.
    public static func makeWorkingCopy(for uri: FileURI, router: VFSRouter) async throws -> URL {
        if uri.isLocal, let localURL = uri.localFileURL {
            return localURL
        }

        try Task.checkCancellation()
        let fm = FileManager.default
        let baseDirectory = fm.temporaryDirectory
            .appendingPathComponent(rootDirectoryName, isDirectory: true)
        let copyDirectory = baseDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: copyDirectory, withIntermediateDirectories: true)

        let destination = copyDirectory.appendingPathComponent(safeLeafName(for: uri))
        do {
            try await streamToFile(from: uri, to: destination, router: router)
            // Persist the original fingerprint so cleanup can later tell an untouched stale copy
            // apart from one an external app/editor modified (which is retained until extreme
            // age even across process restarts). A payload that itself occupies the metadata name
            // is left without a sidecar so the payload is never overwritten.
            if destination.lastPathComponent.caseInsensitiveCompare(baselineMetadataFileName) != .orderedSame {
                try writeBaseline(forFileAt: destination, inCopyDirectory: copyDirectory, fileManager: fm)
            }
            return destination
        } catch {
            // Never leave a partial working copy behind on failure / cancellation.
            try? fm.removeItem(at: copyDirectory)
            throw error
        }
    }

    // MARK: Stale Working-Copy Cleanup

    /// Canonical filesystem identity path used for active-reference matching and cleanup.
    ///
    /// `URL.resolvingSymlinksInPath()` does not always resolve the `/tmp` → `/private/tmp` and
    /// `/var` → `/private/var` aliases (Foundation leaves the `/tmp/...` spelling untouched), so
    /// `/tmp/...` and `/private/tmp/...` references to the same workspace/working copy would not
    /// compare equal. `realpath(3)` resolves all existing components; for a not-yet-existing path
    /// we resolve the nearest existing ancestor and append the remaining components.
    static func canonicalIdentityPath(_ url: URL) -> String {
        var candidate = url.standardizedFileURL
        var suffix: [String] = []
        while candidate.path != "/" && !candidate.path.isEmpty {
            if let resolved = realpath(candidate.path, nil) {
                defer { free(resolved) }
                let base = String(cString: resolved)
                return suffix.isEmpty ? base : base + "/" + suffix.reversed().joined(separator: "/")
            }
            let name = candidate.lastPathComponent
            guard !name.isEmpty else { break }
            suffix.append(name)
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        if let resolved = realpath(candidate.path, nil) {
            defer { free(resolved) }
            let base = String(cString: resolved)
            return suffix.isEmpty ? base : base + "/" + suffix.reversed().joined(separator: "/")
        }
        return url.standardizedFileURL.path
    }

    /// Normalized path used for matching working-copy directories against `activeURLs`.
    private static func normalizedPath(_ url: URL) -> String {
        canonicalIdentityPath(url)
    }

    /// Latest modification date of `item` and (for a directory) everything inside it. Using the
    /// newest file mtime means an external editor saving into a working copy refreshes its
    /// recency, so an actively edited copy is never mistaken for stale history.
    private static func latestModificationDate(of item: URL, fileManager fm: FileManager) -> Date? {
        let keys: [URLResourceKey] = [
            .contentModificationDateKey,
            .isDirectoryKey,
            .isSymbolicLinkKey
        ]
        let keySet = Set(keys)
        var latest: Date?
        let rootValues = try? item.resourceValues(forKeys: keySet)
        if let date = rootValues?.contentModificationDate {
            latest = date
        }
        if rootValues?.isDirectory == true, rootValues?.isSymbolicLink != true,
           let enumerator = fm.enumerator(at: item, includingPropertiesForKeys: keys, options: []) {
            while let child = enumerator.nextObject() as? URL {
                // Never let the hidden baseline sidecar refresh a copy's recency.
                if child.lastPathComponent.caseInsensitiveCompare(baselineMetadataFileName) == .orderedSame {
                    continue
                }
                guard let values = try? child.resourceValues(forKeys: keySet),
                      values.isSymbolicLink != true,
                      let date = values.contentModificationDate else {
                    continue
                }
                if latest == nil || date > latest! {
                    latest = date
                }
            }
        }
        return latest
    }

    /// Removes stale and over-capacity external working copies.
    ///
    /// Deterministic and injectable for tests: `rootDirectory`, `maxCount`, `maxAge`,
    /// `recentGracePeriod`, `now` and `activeURLs` are all caller-controlled, and timestamps come
    /// from file attributes (never wall-clock sleeps).
    ///
    /// Eviction rules:
    /// - **Active** copies (their directory or a file inside it is listed in `activeURLs`, or was
    ///   registered via ``registerActiveWorkingCopy(_:)``) are never deleted. Cleanup always
    ///   unions the explicit `activeURLs` with the process-wide active registry.
    /// - **Age expiry**: a non-active copy with age `>= maxAge` is stale and removed. Age expiry is
    ///   always governed by `maxAge` unless an explicit `recentGracePeriod` is supplied and the
    ///   copy is younger than that grace window (which lets a caller protect a copy that may still
    ///   be open in an external editor even though it is older than `maxAge`).
    /// - **Externally modified copies**: a non-active copy whose persisted baseline fingerprint
    ///   shows external changes (size, content hash, or a newer payload mtime — see
    ///   ``isExternallyModified(copyDirectory:baseline:fileManager:)``) is never evicted by
    ///   capacity and only expires once it is older than `max(modifiedExtremeAge, maxAge)`
    ///   (default extreme age: 7 days). Manual directories without baseline metadata and copies
    ///   whose expected payload file is missing are treated as unmodified.
    /// - **Capacity**: remaining non-active copies younger than the recency window
    ///   (`recentGracePeriod`, defaulting to ``defaultWorkingCopyRecentGracePeriod``) are protected
    ///   from capacity eviction. Other copies are evicted oldest-first until at most `maxCount`
    ///   entries remain. Active, recent and modified copies count toward the total but can never
    ///   be capacity-evicted.
    /// - Only top-level entries under the managed root are considered; symlinked entries are
    ///   skipped so cleanup can never follow a link outside the root. The hidden baseline sidecar
    ///   is never a cleanup candidate.
    ///
    /// - Parameters:
    ///   - rootDirectory: Working-copy root; defaults to `TMPDIR/FolioWorkingCopies`.
    ///   - maxCount: Maximum number of retained working copies (clamped to `>= 0`).
    ///   - maxAge: Age after which an unprotected copy is stale, in seconds (clamped to `>= 0`).
    ///   - modifiedExtremeAge: Age after which an externally modified, non-active copy may be
    ///     reclaimed, in seconds (clamped to `>= 0`); the effective limit for modified copies is
    ///     `max(maxAge, modifiedExtremeAge)`.
    ///   - recentGracePeriod: Age below which a copy is treated as recent, in seconds (clamped to
    ///     `>= 0`). `nil` uses ``defaultWorkingCopyRecentGracePeriod`` for capacity protection and
    ///     leaves age expiry governed solely by `maxAge`; an explicit value also shields
    ///     non-active copies younger than the window from age expiry.
    ///   - now: Reference time for age calculations, injectable for deterministic tests.
    ///   - activeURLs: Working-copy file or directory URLs currently in use; never removed.
    ///   - fileManager: File manager used for scanning and removal.
    /// - Returns: The working-copy entries that were removed, in eviction order (oldest first).
    @discardableResult
    public static func cleanupStaleWorkingCopies(
        in rootDirectory: URL? = nil,
        maxCount: Int = ArchiveWorkingCopy.defaultWorkingCopyMaxCount,
        maxAge: TimeInterval = ArchiveWorkingCopy.defaultWorkingCopyMaxAge,
        modifiedExtremeAge: TimeInterval = ArchiveWorkingCopy.defaultWorkingCopyModifiedExtremeAge,
        recentGracePeriod: TimeInterval? = nil,
        now: Date = Date(),
        activeURLs: Set<URL> = [],
        fileManager: FileManager = .default
    ) -> [URL] {
        let fm = fileManager
        let root = rootDirectory ?? fm.temporaryDirectory
            .appendingPathComponent(rootDirectoryName, isDirectory: true)

        // Explicit active URLs and the session-wide active registry both protect copies.
        let activePaths = Set(activeURLs.map(normalizedPath))
            .union(activeWorkingCopyURLs.map(normalizedPath))
        let explicitGrace = recentGracePeriod.map { max(0, $0) }
        let capacityGrace = explicitGrace ?? max(0, ArchiveWorkingCopy.defaultWorkingCopyRecentGracePeriod)
        let ageLimit = max(0, maxAge)
        let extremeAgeLimit = max(0, modifiedExtremeAge)
        let capacity = max(0, maxCount)

        let keys: [URLResourceKey] = [
            .contentModificationDateKey,
            .isDirectoryKey,
            .isSymbolicLinkKey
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
            let isActive: Bool
            let isRecent: Bool
            let baseline: WorkingCopyBaseline?
            var isKnownExternallyModified: Bool = false

            var isProtectedFromCapacity: Bool {
                isActive || isRecent || isKnownExternallyModified
            }
        }

        var candidates: [Candidate] = []
        candidates.reserveCapacity(entries.count)
        for entry in entries {
            // The baseline sidecar is metadata, never a cleanup candidate.
            if entry.lastPathComponent.caseInsensitiveCompare(baselineMetadataFileName) == .orderedSame {
                continue
            }
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true else {
                continue
            }
            let entryPath = normalizedPath(entry)
            let isActive = activePaths.contains { active in
                active == entryPath || active.hasPrefix(entryPath + "/")
            }
            // Active copies are excluded first: no baseline read, no external-modification check
            // and no content hashing. They are always kept and only count toward capacity.
            if isActive {
                guard let modified = values.contentModificationDate else { continue }
                candidates.append(Candidate(
                    url: entry,
                    modified: modified,
                    age: now.timeIntervalSince(modified),
                    isActive: true,
                    isRecent: false,
                    baseline: nil
                ))
                continue
            }
            guard let modified = latestModificationDate(of: entry, fileManager: fm) else {
                continue
            }
            // Reading the small baseline sidecar is cheap metadata; no content hash is computed
            // here. Directories without a readable baseline (manual directories, legacy copies)
            // count as unmodified.
            let baseline = values.isDirectory == true ? readBaseline(inCopyDirectory: entry) : nil
            candidates.append(Candidate(
                url: entry,
                modified: modified,
                age: now.timeIntervalSince(modified),
                isActive: false,
                isRecent: now.timeIntervalSince(modified) < capacityGrace,
                baseline: baseline
            ))
        }

        // Oldest first; path is a deterministic tie-breaker for identical mtimes.
        candidates.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified < rhs.modified }
            return lhs.url.path < rhs.url.path
        }

        // Age expiry: cheap checks first. Only entries whose age actually reaches the expiry
        // threshold are external-modification candidates. Entries past max(maxAge, extremeAge)
        // expire regardless of modification (modified copies use that same effective limit), so
        // they need no hash either.
        let reprieveLimit = max(ageLimit, extremeAgeLimit)
        var survivors: [Candidate] = []
        var toRemove: [Candidate] = []
        survivors.reserveCapacity(candidates.count)
        for candidate in candidates {
            guard !candidate.isActive else {
                survivors.append(candidate)
                continue
            }
            let ageEligible = candidate.age >= ageLimit
                && (explicitGrace.map { candidate.age >= $0 } ?? true)
            guard ageEligible else {
                survivors.append(candidate)
                continue
            }
            if candidate.age >= reprieveLimit {
                toRemove.append(candidate)
                continue
            }
            // Age is past maxAge but still inside the modified-copy reprieve window: only an
            // external modification can retain this entry, so pay for the lazy check now.
            if candidate.baseline.map({
                isExternallyModified(copyDirectory: candidate.url, baseline: $0, fileManager: fm)
            }) ?? false {
                var protected = candidate
                protected.isKnownExternallyModified = true
                survivors.append(protected)
            } else {
                toRemove.append(candidate)
            }
        }

        // Capacity eviction: oldest survivors outside the recency window first. Active, recent and
        // modified copies are never evicted, even when the protected set alone exceeds the budget.
        // External-modification checks are deferred until a candidate is actually about to be
        // evicted: once `excess` reaches 0, the remaining survivors are kept untouched (zero
        // hashing), and active/recent copies are never inspected at all.
        var excess = survivors.count - capacity
        if excess > 0 {
            var kept: [Candidate] = []
            kept.reserveCapacity(survivors.count)
            for candidate in survivors {
                guard excess > 0 else {
                    kept.append(candidate)
                    continue
                }
                if candidate.isProtectedFromCapacity {
                    kept.append(candidate)
                    continue
                }
                if candidate.baseline.map({
                    isExternallyModified(copyDirectory: candidate.url, baseline: $0, fileManager: fm)
                }) ?? false {
                    var protected = candidate
                    protected.isKnownExternallyModified = true
                    kept.append(protected)
                } else {
                    toRemove.append(candidate)
                    excess -= 1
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

    // MARK: Naming & Streaming

    /// Sanitized leaf name preserving the file extension so Finder / Quick Look / editors can infer
    /// the document type. Falls back to `"file"` for root / empty / unsafe names.
    static func safeLeafName(for uri: FileURI, fallback: String = "file") -> String {
        safeLeafName(raw: uri.lastPathComponent, fallback: fallback)
    }

    static func safeLeafName(raw: String, fallback: String = "file") -> String {
        var sanitized = ""
        sanitized.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7F {
                sanitized.append("_")
            } else {
                sanitized.unicodeScalars.append(scalar)
            }
        }
        sanitized = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized.isEmpty || sanitized == "." || sanitized == ".." {
            return fallback
        }
        // APFS/HFS+ limit filenames to 255 UTF-16 units. Our directory name uses a UUID prefix, so
        // budget by UTF-16 units (emoji count double) and keep the extension when truncating.
        let maxUnits = 200
        if sanitized.utf16.count > maxUnits {
            let ext = (sanitized as NSString).pathExtension
            let extSuffix = ext.isEmpty ? "" : "." + ext
            var truncated = ""
            let budget = max(0, maxUnits - extSuffix.utf16.count)
            for character in (sanitized as NSString).deletingPathExtension {
                let units = character.utf16.count
                if truncated.utf16.count + units > budget { break }
                truncated.append(character)
            }
            if truncated.isEmpty {
                sanitized = String(sanitized.prefix(maxUnits))
            } else {
                sanitized = truncated + extSuffix
            }
        }
        return sanitized
    }

    /// Streams `uri` through the VFS router into a brand-new local file at `destination`.
    /// Checks Task cancellation between chunks and on entry; closes both handles on any error.
    static func streamToFile(from uri: FileURI, to destination: URL, router: VFSRouter) async throws {
        try Task.checkCancellation()
        let reader = try await router.openReadStream(at: uri)
        let writer = try LocalFileWriteStream(url: destination)
        var readerClosed = false
        do {
            while true {
                try Task.checkCancellation()
                let chunk = try await reader.read(maxLength: 256 * 1024)
                if chunk.isEmpty { break }
                try await writer.write(chunk)
            }
            try await writer.close()
            try await reader.close()
            readerClosed = true
        } catch {
            if !readerClosed { try? await reader.close() }
            try? await writer.close()
            throw error
        }
    }
}

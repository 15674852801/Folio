import Foundation
import Testing
@testable import FolioCore

// MARK: - R3-19: Active Working-Copy Registry & Modified-Copy Protection
//
// Pins down the working-copy lifecycle rules layered on top of R2-20:
//   * copies registered as active for the session are never removed (even when expired /
//     over capacity), and become eligible again once unregistered;
//   * copies created by `makeWorkingCopy` carry a hidden baseline fingerprint
//     (`.folio-working-copy.json`) so externally modified copies are detected across restarts;
//   * externally modified copies are never capacity-evicted and only expire past an extreme age
//     (`max(maxAge, modifiedExtremeAge)`, default 7 days), while unmodified copies keep the normal
//     age/capacity rules and aging a copy's mtime older (with unchanged content) is not a
//     modification;
//   * the baseline sidecar never affects recency and is never a cleanup candidate.
//
// The suite is serialized and main-actor isolated: the active registry is process-wide, and
// keeping registrations/cleanups on the main actor (the same actor `WorkspaceViewModel` uses)
// ensures a test can never interleave a registry reset with another test's register → cleanup
// critical section.

@Suite("Working-copy active protection & modified retention (R3-19)", .serialized)
@MainActor
struct R3WorkingCopyProtectionTests {

    // MARK: Fixtures

    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTempDir(_ label: String = "R3WorkingCopyProtection") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A copy directory without baseline metadata (a "manual directory" in cleanup terms).
    @discardableResult
    private func createManualCopy(named name: String, in root: URL, modified: Date) throws -> URL {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = dir.appendingPathComponent("document.txt")
        try Data("manual-working-copy".utf8).write(to: payload)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: payload.path)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: dir.path)
        return dir
    }

    private struct BaselineCopy {
        let directory: URL
        let payload: URL
        let baseline: ArchiveWorkingCopy.WorkingCopyBaseline
    }

    /// A copy directory carrying a persisted baseline fingerprint, like `makeWorkingCopy` produces.
    @discardableResult
    private func createBaselineCopy(
        named name: String,
        in root: URL,
        content: String = "baseline-content",
        payloadName: String = "document.txt"
    ) throws -> BaselineCopy {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = dir.appendingPathComponent(payloadName)
        try Data(content.utf8).write(to: payload)
        let baseline = try ArchiveWorkingCopy.writeBaseline(forFileAt: payload, inCopyDirectory: dir)
        return BaselineCopy(directory: dir, payload: payload, baseline: baseline)
    }

    private func setModificationDate(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    /// Ages the payload and the copy directory together (the sidecar keeps its wall-clock mtime,
    /// which must be ignored by cleanup).
    private func ageCopy(_ copy: BaselineCopy, to date: Date) throws {
        try setModificationDate(copy.payload, date)
        try setModificationDate(copy.directory, date)
    }

    /// Rewrites the payload while keeping the copy's mtime at `date` (so only content/size can
    /// trigger modified detection, never the "newer mtime" rule).
    private func overwrite(_ copy: BaselineCopy, with content: String, keepingMtime date: Date) throws {
        try Data(content.utf8).write(to: copy.payload)
        try setModificationDate(copy.payload, date)
        try setModificationDate(copy.directory, date)
    }

    private func remainingNames(in directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names)
    }

    /// `contentsOfDirectory` reports URLs with symlinked temp prefixes resolved (`/private/var/...`)
    /// while test-created URLs keep `/var/...`; normalize the parent so removed entries compare.
    private func canonicalPaths(_ urls: [URL]) -> Set<String> {
        Set(urls.map { url in
            let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            return (parent as NSString).appendingPathComponent(url.lastPathComponent)
        })
    }

    // MARK: - Capacity & active registry

    @Test("R3-19: over-capacity cleanup keeps the active registered copy and evicts the oldest unmodified inactive copies")
    func activeRegisteredCopySurvivesOverCapacityCleanup() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-over-capacity")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow

        // 33 copies older than the 1h recency window but younger than maxAge (24h): the oldest of
        // all is registered active.
        var oldCopies: [(name: String, dir: URL)] = []
        for index in 0..<33 {
            // old-00 is the oldest (6h32m), old-32 the newest old copy (6h).
            let age = TimeInterval(6 * 3600 + (32 - index) * 60) // 6h32m .. 6h
            let name = String(format: "old-%02d", index)
            let dir = try createManualCopy(named: name, in: root, modified: now.addingTimeInterval(-age))
            oldCopies.append((name, dir))
        }
        // Two copies inside the 1h recency grace window.
        let recentA = try createManualCopy(named: "recent-a", in: root, modified: now.addingTimeInterval(-10 * 60))
        let recentB = try createManualCopy(named: "recent-b", in: root, modified: now.addingTimeInterval(-30 * 60))

        // 35 copies total; capacity 30 ⇒ excess 5. Protected from capacity: active (1) + recent (2),
        // so the 5 oldest unmodified inactive copies must be evicted (old-01 .. old-05).
        let active = oldCopies[0].dir
        ArchiveWorkingCopy.registerActiveWorkingCopy(active)
        defer { ArchiveWorkingCopy.unregisterActiveWorkingCopy(active) }
        #expect(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(active))

        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 30,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )

        #expect(fm.fileExists(atPath: active.path), "the active registered copy must never be evicted")
        #expect(fm.fileExists(atPath: recentA.path), "copies inside the recency window must be protected")
        #expect(fm.fileExists(atPath: recentB.path), "copies inside the recency window must be protected")
        let expectedEvicted = oldCopies[1...5].map(\.dir)
        for dir in expectedEvicted {
            #expect(!fm.fileExists(atPath: dir.path), "oldest unmodified inactive copy \(dir.lastPathComponent) must be evicted")
        }
        #expect(fm.fileExists(atPath: oldCopies[6].dir.path), "newest old copies must survive within capacity")
        #expect(canonicalPaths(removed) == canonicalPaths(Array(expectedEvicted)))
        #expect(remainingNames(in: root).count == 30, "capacity 30 must be honored after evicting the excess")
        #expect(remainingNames(in: root).contains(active.lastPathComponent))
    }

    // MARK: - Modified-copy protection

    @Test("R3-19: an externally modified copy is never capacity-evicted and survives normal maxAge, while unmodified old copies are reclaimed")
    func externallyModifiedCopyRetainedUnderCapacityAndMaxAge() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-modified-retained")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow
        let originalDate = now.addingTimeInterval(-3 * 3600)

        // Same-length content rewrite with the mtime kept old: only the SHA-256 baseline can detect
        // it (size is unchanged and the payload is not newer than its baseline mtime).
        let modified = try createBaselineCopy(named: "modified", in: root, content: "original-content")
        try ageCopy(modified, to: originalDate)
        try overwrite(modified, with: "tampered-content", keepingMtime: originalDate)

        let oldestUnmodified = try createBaselineCopy(named: "unmodified-oldest", in: root, content: "unchanged-content")
        try ageCopy(oldestUnmodified, to: now.addingTimeInterval(-5 * 3600))
        let oldUnmodified = try createBaselineCopy(named: "unmodified-old", in: root, content: "unchanged-content")
        try ageCopy(oldUnmodified, to: now.addingTimeInterval(-4 * 3600))
        let newerUnmodified = try createBaselineCopy(named: "unmodified-newer", in: root, content: "unchanged-content")
        try ageCopy(newerUnmodified, to: now.addingTimeInterval(-2 * 3600))

        // Capacity pass: maxCount 2 keeps modified + the newest unmodified copy; the two oldest
        // unmodified copies are evicted oldest-first and the modified copy is never a candidate.
        let capacityRemoved = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 2,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(fm.fileExists(atPath: modified.directory.path), "a modified copy must never be capacity-evicted")
        #expect(fm.fileExists(atPath: newerUnmodified.directory.path))
        #expect(!fm.fileExists(atPath: oldestUnmodified.directory.path), "oldest unmodified copy must be evicted first")
        #expect(!fm.fileExists(atPath: oldUnmodified.directory.path), "second-oldest unmodified copy must be evicted")
        #expect(canonicalPaths(capacityRemoved) == canonicalPaths([oldestUnmodified.directory, oldUnmodified.directory]))

        // Age pass with maxAge 1h (same as the recency grace): the remaining unmodified copy is
        // expired and reclaimed, while the modified copy (age 3h) is retained until extreme age
        // and is never evicted even though maxCount is 0.
        let ageRemoved = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(fm.fileExists(atPath: modified.directory.path), "modified copy must survive maxAge 1h and maxCount 0")
        #expect(try Data(contentsOf: modified.payload) == Data("tampered-content".utf8))
        #expect(!fm.fileExists(atPath: newerUnmodified.directory.path), "unmodified copy beyond maxAge/grace is reclaimed")
        #expect(canonicalPaths(ageRemoved) == canonicalPaths([newerUnmodified.directory]))
    }

    @Test("R3-19: a modified copy is reclaimed only past the extreme age (default 7d) and only when inactive; a registered active modified copy is kept")
    func modifiedCopyReclaimedOnlyAtExtremeAgeAndNonActive() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-modified-extreme")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow

        func makeModifiedCopy(named name: String, age: TimeInterval) throws -> BaselineCopy {
            let copy = try createBaselineCopy(named: name, in: root, content: "original-content")
            let oldDate = now.addingTimeInterval(-age)
            try ageCopy(copy, to: oldDate)
            try overwrite(copy, with: "tampered-content", keepingMtime: oldDate)
            return copy
        }

        let pastExtreme = try makeModifiedCopy(named: "modified-8d", age: 8 * 24 * 3600)
        let withinExtreme = try makeModifiedCopy(named: "modified-2d", age: 2 * 24 * 3600)
        let activePastExtreme = try makeModifiedCopy(named: "modified-active-8d", age: 8 * 24 * 3600)
        ArchiveWorkingCopy.registerActiveWorkingCopy(activePastExtreme.directory)
        defer { ArchiveWorkingCopy.unregisterActiveWorkingCopy(activePastExtreme.directory) }

        // maxAge 1h but the modified extreme age defaults to 7 days: only the 8-day-old inactive
        // copy is expired; the 2-day-old copy and the active copy are retained.
        let firstPass = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(!fm.fileExists(atPath: pastExtreme.directory.path),
                "a non-active modified copy past the 7d extreme age must be reclaimed")
        #expect(fm.fileExists(atPath: withinExtreme.directory.path),
                "a modified copy younger than the extreme age must be retained even at maxCount 0")
        #expect(fm.fileExists(atPath: activePastExtreme.directory.path),
                "an active modified copy must never be reclaimed, regardless of age")
        #expect(canonicalPaths(firstPass) == canonicalPaths([pastExtreme.directory]))

        // Release the active registration: the copy is now non-active and past the extreme age, so
        // the next pass reclaims it while the 2-day-old copy stays.
        ArchiveWorkingCopy.unregisterActiveWorkingCopy(activePastExtreme.directory)
        let secondPass = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(!fm.fileExists(atPath: activePastExtreme.directory.path),
                "a released modified copy past the extreme age becomes eligible")
        #expect(fm.fileExists(atPath: withinExtreme.directory.path))
        #expect(canonicalPaths(secondPass) == canonicalPaths([activePastExtreme.directory]))
    }

    @Test("R3-19: modified-copy expiry uses max(maxAge, modifiedExtremeAge)")
    func modifiedExtremeAgeUsesMaximumOfMaxAgeAndExtremeAge() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-modified-extreme-override")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow
        let eightDaysAgo = now.addingTimeInterval(-8 * 24 * 3600)

        func makeModifiedCopy(named name: String) throws -> BaselineCopy {
            let copy = try createBaselineCopy(named: name, in: root, content: "original-content")
            try ageCopy(copy, to: eightDaysAgo)
            try overwrite(copy, with: "tampered-content", keepingMtime: eightDaysAgo)
            return copy
        }

        // Explicit extreme age above maxAge (30d): the 8-day-old modified copy is retained.
        let retained = try makeModifiedCopy(named: "modified-extreme-30d")
        let removedWithLongExtreme = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 3600,
            modifiedExtremeAge: 30 * 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(fm.fileExists(atPath: retained.directory.path), "modified copy must survive when extreme age is 30d")
        #expect(removedWithLongExtreme.isEmpty)

        // maxAge above the extreme age (10d > 7d): the effective limit is max(10d, 7d) = 10d, so
        // the 8-day-old copy is still retained.
        let removedWithLongMaxAge = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 10 * 24 * 3600,
            modifiedExtremeAge: 7 * 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(fm.fileExists(atPath: retained.directory.path), "effective limit must be max(maxAge, modifiedExtremeAge)")
        #expect(removedWithLongMaxAge.isEmpty)

        // And with the default 7d extreme age and maxAge 1h the 8-day-old modified copy expires.
        let removedDefault = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(!fm.fileExists(atPath: retained.directory.path))
        #expect(canonicalPaths(removedDefault) == canonicalPaths([retained.directory]))
    }

    // MARK: - Registry API

    @Test("R3-19: registered working copies (file or directory URL) are protected until unregistered")
    func registeredActiveCopiesProtectedUntilUnregistered() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-registry")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow
        let oldDate = now.addingTimeInterval(-72 * 3600)

        let activeByFile = try createManualCopy(named: "active-file", in: root, modified: oldDate)
        let activeByDirectory = try createManualCopy(named: "active-dir", in: root, modified: oldDate)
        let inactive = try createManualCopy(named: "inactive", in: root, modified: oldDate)
        let activeFileURL = activeByFile.appendingPathComponent("document.txt")

        ArchiveWorkingCopy.registerActiveWorkingCopy(activeFileURL)
        ArchiveWorkingCopy.registerActiveWorkingCopy(activeByDirectory)
        defer {
            ArchiveWorkingCopy.unregisterActiveWorkingCopy(activeFileURL)
            ArchiveWorkingCopy.unregisterActiveWorkingCopy(activeByDirectory)
        }
        #expect(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(activeFileURL),
                "registry must expose the file URL that was registered")
        #expect(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(activeByDirectory),
                "registry must accept and expose a directory URL")

        // maxCount 0 + maxAge 0 + grace 0 would remove everything unprotected; both active copies
        // must survive and the inactive one must be reclaimed.
        let firstPass = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now
        )
        #expect(fm.fileExists(atPath: activeByFile.path), "a file URL inside a copy protects that copy")
        #expect(fm.fileExists(atPath: activeByDirectory.path), "a directory URL protects that copy")
        #expect(!fm.fileExists(atPath: inactive.path), "unregistered expired copy must be removed")
        #expect(canonicalPaths(firstPass) == canonicalPaths([inactive]))

        ArchiveWorkingCopy.unregisterActiveWorkingCopy(activeFileURL)
        ArchiveWorkingCopy.unregisterActiveWorkingCopy(activeByDirectory)
        #expect(!ArchiveWorkingCopy.activeWorkingCopyURLs.contains(activeFileURL))
        #expect(!ArchiveWorkingCopy.activeWorkingCopyURLs.contains(activeByDirectory))

        let secondPass = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now
        )
        #expect(!fm.fileExists(atPath: activeByFile.path), "unregistered copy becomes eligible for cleanup")
        #expect(!fm.fileExists(atPath: activeByDirectory.path), "unregistered copy becomes eligible for cleanup")
        #expect(canonicalPaths(secondPass) == canonicalPaths([activeByFile, activeByDirectory]))
    }

    @Test("R3-19: registry matching normalizes /tmp and /private/tmp aliases")
    func registryNormalizesTempAliases() throws {
        let fm = FileManager.default
        // Deliberately under /tmp, whose canonical spelling is /private/tmp.
        let root = URL(fileURLWithPath: "/tmp/FolioWorkingCopyAlias-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow
        let copy = try createManualCopy(named: "alias-copy", in: root, modified: now.addingTimeInterval(-72 * 3600))
        let fileURL = copy.appendingPathComponent("document.txt")
        let aliasURL = URL(fileURLWithPath: fileURL.path.replacingOccurrences(of: "/tmp/", with: "/private/tmp/", options: .anchored))
        #expect(aliasURL.path.hasPrefix("/private/tmp/"))

        ArchiveWorkingCopy.registerActiveWorkingCopy(aliasURL)
        defer { ArchiveWorkingCopy.unregisterActiveWorkingCopy(aliasURL) }

        let protected = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now
        )
        #expect(protected.isEmpty, "the /private/tmp alias must protect the copy under /tmp: removed=\(protected)")
        #expect(fm.fileExists(atPath: copy.path))

        // Unregistering via the other spelling releases the same canonical entry.
        ArchiveWorkingCopy.unregisterActiveWorkingCopy(fileURL)
        #expect(!ArchiveWorkingCopy.activeWorkingCopyURLs.contains(aliasURL))
        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now
        )
        #expect(canonicalPaths(removed) == canonicalPaths([copy]))
        #expect(!fm.fileExists(atPath: copy.path))
    }

    @Test("R3-19: resetActiveWorkingCopiesForTesting clears the active registry")
    func resetRegistryClearsActiveSet() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-reset")
        defer { try? fm.removeItem(at: root) }
        defer { ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting() }

        let copy = try createManualCopy(named: "manual-copy", in: root, modified: fixedNow.addingTimeInterval(-60))
        ArchiveWorkingCopy.registerActiveWorkingCopy(copy)
        #expect(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(copy))

        ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting()
        #expect(!ArchiveWorkingCopy.activeWorkingCopyURLs.contains(copy),
                "reset must clear registered active working copies")
    }

    // MARK: - Baseline persistence & detection rules

    @Test("R3-19: makeWorkingCopy persists a baseline sidecar and keeps a same-size modified copy out of normal cleanup")
    func makeWorkingCopyPersistsBaselineAndProtectsModifiedCopy() async throws {
        let fm = FileManager.default
        let base = try makeTempDir("copies-make-baseline")
        defer { try? fm.removeItem(at: base) }

        let sourceDir = base.appendingPathComponent("source", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceName = "note.txt"
        let original = Data("hello-working-copy".utf8)
        try original.write(to: sourceDir.appendingPathComponent(sourceName))
        let zipURL = base.appendingPathComponent("source.zip")
        try runZip(["-q", "-r", zipURL.path, sourceName], cwd: sourceDir)

        let router = VFSRouter(registerDefaults: true)
        let rootURI = FileURI.archive(filePath: zipURL.path, innerPath: "")
        let items = try await router.listAllItems(at: rootURI)
        let item = try #require(items.first { $0.name == sourceName })

        let workingURL = try await ArchiveWorkingCopy.makeWorkingCopy(for: item.uri, router: router)
        let copyDirectory = workingURL.deletingLastPathComponent()
        defer { try? fm.removeItem(at: copyDirectory) }

        // 1. The sidecar was persisted inside the copy directory and records the fingerprint.
        let sidecarURL = copyDirectory.appendingPathComponent(".folio-working-copy.json")
        #expect(fm.fileExists(atPath: sidecarURL.path), "makeWorkingCopy must persist baseline metadata")
        let baseline = try #require(ArchiveWorkingCopy.readBaseline(inCopyDirectory: copyDirectory))
        #expect(baseline.version == 1)
        #expect(baseline.fileName == sourceName)
        #expect(baseline.size == Int64(original.count))
        #expect(baseline.sha256 == ArchiveFileHash.sha256Hex(atPath: workingURL.path), "baseline must record the SHA-256")
        #expect(baseline.sha256 != nil)
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: copyDirectory, baseline: baseline),
                "a freshly materialized copy is not externally modified")

        // 2. Relocate the copy into an isolated root so this test never races other suites over the
        // shared TMPDIR/FolioWorkingCopies root, then simulate an external app rewriting it.
        let isolatedRoot = try makeTempDir("copies-make-baseline-root")
        defer { try? fm.removeItem(at: isolatedRoot) }
        let relocatedDirectory = isolatedRoot.appendingPathComponent("relocated", isDirectory: true)
        try fm.copyItem(at: copyDirectory, to: relocatedDirectory)
        let relocatedPayload = relocatedDirectory.appendingPathComponent(sourceName)
        let now = Date()
        let oldDate = now.addingTimeInterval(-48 * 3600)
        try setModificationDate(relocatedPayload, oldDate)
        try setModificationDate(relocatedDirectory, oldDate)

        // Same-size content rewrite with the old mtime preserved: only the hash can detect it.
        var tampered = original
        tampered[0] ^= 0xFF
        try tampered.write(to: relocatedPayload)
        try setModificationDate(relocatedPayload, oldDate)
        try setModificationDate(relocatedDirectory, oldDate)
        #expect(tampered.count == original.count)

        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: isolatedRoot,
            maxCount: 0,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(removed.isEmpty, "the modified copy must be retained, removed=\(removed)")
        #expect(fm.fileExists(atPath: relocatedPayload.path))
        #expect(try Data(contentsOf: relocatedPayload) == tampered, "external edits must be preserved")
    }

    @Test("R3-19: modification detection uses size, content hash and newer mtime, while aging or tolerance does not count")
    func modificationDetectionRules() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-detection")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let copy = try createBaselineCopy(named: "detect", in: root, content: "baseline-content")
        let baseline = copy.baseline
        let baselineDate = Date(timeIntervalSince1970: baseline.baselineModificationDate)

        // Baseline round-trips through the sidecar.
        #expect(ArchiveWorkingCopy.readBaseline(inCopyDirectory: copy.directory) == baseline)
        #expect(baseline.sha256 == ArchiveFileHash.sha256Hex(atPath: copy.payload.path))
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline))

        // Aging older with unchanged content/size is NOT a modification.
        try ageCopy(copy, to: baselineDate.addingTimeInterval(-3600))
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline),
                "an older mtime with unchanged content must not count as modified")

        // A mtime inside the 2s tolerance is NOT a modification.
        try setModificationDate(copy.payload, baselineDate.addingTimeInterval(1))
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline),
                "a sub-tolerance mtime bump must not count as modified")

        // A mtime newer than baseline + 2s IS a modification even with identical bytes.
        try setModificationDate(copy.payload, baselineDate.addingTimeInterval(10))
        #expect(ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline),
                "a newer payload mtime (same content) must count as modified")

        // Same-size content change with an old mtime: detected by the content hash.
        try overwrite(copy, with: "tampered-content", keepingMtime: baselineDate.addingTimeInterval(-3600))
        #expect(ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline),
                "same-size content tampering with an old mtime must be detected by hash")

        // Size change with an old mtime: detected by size.
        try overwrite(copy, with: "a-much-longer-replacement-content", keepingMtime: baselineDate.addingTimeInterval(-3600))
        #expect(ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline),
                "a size change must count as modified")

        // Restoring the original bytes returns to the unmodified state.
        try overwrite(copy, with: "baseline-content", keepingMtime: baselineDate.addingTimeInterval(-3600))
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline))

        // Missing expected payload is treated as unmodified (normal age/capacity rules).
        try fm.removeItem(at: copy.payload)
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: copy.directory, baseline: baseline),
                "a missing payload must be treated as unmodified")
    }

    @Test("R3-19: sidecar metadata is excluded from recency and cleanup candidates, and invalid metadata is treated as unmodified")
    func sidecarExcludedFromRecencyAndCleanupCandidates() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-sidecar")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow

        // Copy 1: stale payload/dir mtime, but its sidecar was written "now" (wall clock is far newer
        // than the injected reference time). If the sidecar counted toward recency the copy would
        // look fresh and survive; it must be reclaimed by age.
        let stale = try createBaselineCopy(named: "stale-baseline", in: root, content: "stale-baseline-content")
        try ageCopy(stale, to: now.addingTimeInterval(-72 * 3600))
        #expect(stale.baseline.baselineModificationDate > now.timeIntervalSince1970,
                "test precondition: sidecar wall-clock mtime is newer than the injected now")

        // A stray top-level sidecar must never be treated as a cleanup candidate.
        let topLevelSidecar = root.appendingPathComponent(".folio-working-copy.json")
        try Data("{}".utf8).write(to: topLevelSidecar)

        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 10,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(!fm.fileExists(atPath: stale.directory.path), "sidecar recency must not keep an aged copy alive")
        #expect(canonicalPaths(removed) == canonicalPaths([stale.directory]))
        #expect(fm.fileExists(atPath: topLevelSidecar.path), "the sidecar is never a cleanup candidate")

        // Copy 2: corrupt sidecar → treated as a manual / unmodified directory and reclaimed by age.
        let corrupt = try createBaselineCopy(named: "corrupt-sidecar", in: root, content: "corrupt-sidecar-content")
        try ageCopy(corrupt, to: now.addingTimeInterval(-72 * 3600))
        try Data("not-json".utf8).write(to: ArchiveWorkingCopy.baselineMetadataURL(inCopyDirectory: corrupt.directory))
        try setModificationDate(corrupt.directory, now.addingTimeInterval(-72 * 3600))

        // Copy 3: sidecar with an unsafe payload path → ignored (unmodified) and reclaimed.
        let unsafe = try createBaselineCopy(named: "unsafe-sidecar", in: root, content: "unsafe-sidecar-content")
        try ageCopy(unsafe, to: now.addingTimeInterval(-72 * 3600))
        let unsafeJSON = """
        {"version":1,"fileName":"../escape.txt","size":0,"baselineModificationDate":0,"sha256":null}
        """
        try Data(unsafeJSON.utf8).write(to: ArchiveWorkingCopy.baselineMetadataURL(inCopyDirectory: unsafe.directory))
        try setModificationDate(unsafe.directory, now.addingTimeInterval(-72 * 3600))

        let secondPass = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 10,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )
        #expect(canonicalPaths(secondPass) == canonicalPaths([corrupt.directory, unsafe.directory]))
        #expect(!fm.fileExists(atPath: corrupt.directory.path))
        #expect(!fm.fileExists(atPath: unsafe.directory.path))
    }

    @Test("R3-19: large payloads skip the content hash baseline but still track size and newer-mtime modifications")
    func largePayloadSkipsContentHash() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-large")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let dir = root.appendingPathComponent("large-copy", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = dir.appendingPathComponent("large.bin")
        // Sparse file just above the hashing threshold: cheap to create, never read by the baseline.
        let largeSize = ArchiveWorkingCopy.baselineContentHashLimit + 1
        #expect(fm.createFile(atPath: payload.path, contents: nil))
        let handle = try FileHandle(forWritingTo: payload)
        try handle.truncate(atOffset: UInt64(largeSize))
        try handle.close()
        let baseline = try ArchiveWorkingCopy.writeBaseline(forFileAt: payload, inCopyDirectory: dir)
        #expect(baseline.size == largeSize)
        #expect(baseline.sha256 == nil, "files above the hash limit must not record a SHA-256")
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: dir, baseline: baseline))

        // Same-size, older mtime: no hash exists to detect tampering, so it stays unmodified.
        let baselineDate = Date(timeIntervalSince1970: baseline.baselineModificationDate)
        try setModificationDate(payload, baselineDate.addingTimeInterval(-3600))
        #expect(!ArchiveWorkingCopy.isExternallyModified(copyDirectory: dir, baseline: baseline))

        // Size change is still detected without a hash.
        let readHandle = try FileHandle(forWritingTo: payload)
        try readHandle.truncate(atOffset: UInt64(largeSize - 10))
        try readHandle.close()
        try setModificationDate(payload, baselineDate.addingTimeInterval(-3600))
        #expect(ArchiveWorkingCopy.isExternallyModified(copyDirectory: dir, baseline: baseline),
                "a size change must be detected even without a content hash")

        // Newer mtime is still detected without a hash.
        let secondDir = root.appendingPathComponent("large-copy-2", isDirectory: true)
        try fm.createDirectory(at: secondDir, withIntermediateDirectories: true)
        let secondPayload = secondDir.appendingPathComponent("large.bin")
        #expect(fm.createFile(atPath: secondPayload.path, contents: nil))
        let secondHandle = try FileHandle(forWritingTo: secondPayload)
        try secondHandle.truncate(atOffset: UInt64(largeSize))
        try secondHandle.close()
        let secondBaseline = try ArchiveWorkingCopy.writeBaseline(forFileAt: secondPayload, inCopyDirectory: secondDir)
        #expect(secondBaseline.sha256 == nil)
        let secondBaselineDate = Date(timeIntervalSince1970: secondBaseline.baselineModificationDate)
        try setModificationDate(secondPayload, secondBaselineDate.addingTimeInterval(10))
        #expect(ArchiveWorkingCopy.isExternallyModified(copyDirectory: secondDir, baseline: secondBaseline),
                "a newer mtime must be detected even without a content hash")
    }

    // MARK: - ZIP helper

    private func runZip(_ arguments: [String], cwd: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = arguments
        process.currentDirectoryURL = cwd
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw NSError(domain: "R3WorkingCopyProtectionTests", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "zip failed: \(output)"
            ])
        }
    }
}

import Foundation
import Testing
@testable import FolioCore

// MARK: - R2-20: Archive Workspace & Working-Copy Lifecycle
//
// Materialized archive workspaces (`TMPDIR/FolioArchiveWorkspaces/<uuid>-<name>`) and external
// working copies (`TMPDIR/FolioWorkingCopies/<uuid>/<name>`) are temporary, disposable artifacts.
// These tests pin down the deterministic cleanup policy:
//   * active workspaces (registered / live tab refs) and recent copies are never deleted;
//   * inactive workspaces and stale working copies are evicted by age and by capacity;
//   * cleanup never follows symlinks or touches foreign entries;
//   * `materializeArchiveForBrowsing` registers its output as active.

@Suite("Archive workspace & working-copy lifecycle (R2-20)")
struct ArchiveLifecycleTests {

    // MARK: Fixtures

    private func makeTempDir(_ label: String = "ArchiveLifecycleTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func createWorkspaceFile(named name: String, in directory: URL, modified: Date) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("materialized-workspace".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    @discardableResult
    private func createWorkingCopy(named name: String, in root: URL, modified: Date) throws -> URL {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("document.txt")
        try Data("working-copy".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: dir.path)
        return dir
    }

    private func remainingNames(in directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names)
    }

    private func paths(_ urls: [URL]) -> Set<String> {
        // `contentsOfDirectory` reports URLs with symlinked temp prefixes resolved
        // (`/private/var/...`) while test-created URLs keep `/var/...`; normalize the existing
        // parent directory so removed (no longer existing) entries still compare equal.
        Set(urls.map { url in
            let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            return (parent as NSString).appendingPathComponent(url.lastPathComponent)
        })
    }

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
            throw NSError(domain: "ArchiveLifecycleTests", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "zip failed: \(output)"
            ])
        }
    }

    // MARK: - Workspace: active protection

    @Test("R2-20: active workspaces survive age and capacity cleanup while inactive expired ones are removed")
    func activeWorkspaceProtectedFromCleanup() throws {
        let fm = FileManager.default
        let root = try makeTempDir("workspaces-active")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let active = try createWorkspaceFile(named: "active.zip", in: root, modified: now.addingTimeInterval(-48 * 3600))
        let inactiveOld = try createWorkspaceFile(named: "inactive-old.zip", in: root, modified: now.addingTimeInterval(-10 * 3600))
        let inactiveOlder = try createWorkspaceFile(named: "inactive-older.zip", in: root, modified: now.addingTimeInterval(-12 * 3600))

        let removed = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 1,
            maxAge: 3600,
            recentGracePeriod: 0,
            now: now,
            activeURLs: [active]
        )

        #expect(fm.fileExists(atPath: active.path), "explicitly active workspace must never be deleted")
        #expect(!fm.fileExists(atPath: inactiveOld.path), "inactive expired workspace must be removed")
        #expect(!fm.fileExists(atPath: inactiveOlder.path), "inactive expired workspace must be removed")
        #expect(remainingNames(in: root) == ["active.zip"])
        #expect(paths(removed) == paths([inactiveOld, inactiveOlder]))
    }

    @Test("R2-20: registered active workspaces are protected even when expired and over capacity, until released")
    func registeredActiveWorkspaceProtectedUntilReleased() throws {
        let fm = FileManager.default
        let root = try makeTempDir("workspaces-registry")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let registered = try createWorkspaceFile(named: "registered.zip", in: root, modified: now.addingTimeInterval(-72 * 3600))
        let inactive = try createWorkspaceFile(named: "inactive.zip", in: root, modified: now.addingTimeInterval(-72 * 3600))
        ArchiveBrowseTarget.registerActiveWorkspace(registered)
        defer { ArchiveBrowseTarget.releaseActiveWorkspace(registered) }

        // maxCount 0 + maxAge 0 would remove everything unprotected.
        let firstPass = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now
        )
        #expect(fm.fileExists(atPath: registered.path), "registry-active workspace must be protected")
        #expect(!fm.fileExists(atPath: inactive.path), "unregistered expired workspace must be removed")
        #expect(paths(firstPass) == paths([inactive]))

        ArchiveBrowseTarget.releaseActiveWorkspace(registered)
        let secondPass = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now
        )
        #expect(!fm.fileExists(atPath: registered.path), "released workspace becomes eligible for cleanup")
        #expect(paths(secondPass) == paths([registered]))
    }

    @Test("R2-20: over-capacity inactive workspaces are evicted oldest-first while recent ones are grace-protected")
    func overCapacityEvictsOldestInactive() throws {
        let fm = FileManager.default
        let root = try makeTempDir("workspaces-capacity")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let oldest = try createWorkspaceFile(named: "oldest.zip", in: root, modified: now.addingTimeInterval(-5 * 3600))
        let older = try createWorkspaceFile(named: "older.zip", in: root, modified: now.addingTimeInterval(-4 * 3600))
        let middle = try createWorkspaceFile(named: "middle.zip", in: root, modified: now.addingTimeInterval(-2 * 3600))
        let recent = try createWorkspaceFile(named: "recent.zip", in: root, modified: now.addingTimeInterval(-5 * 60))

        // Nothing is age-expired (maxAge 24h); recent.zip is inside the 1h grace window. maxCount 2
        // leaves room for recent.zip + one inactive workspace, so the two oldest are evicted.
        let removed = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 2,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )

        #expect(fm.fileExists(atPath: recent.path), "recent workspace must be grace-protected from capacity eviction")
        #expect(fm.fileExists(atPath: middle.path), "newest inactive workspace should survive within capacity")
        #expect(!fm.fileExists(atPath: oldest.path), "oldest inactive workspace must be evicted first")
        #expect(!fm.fileExists(atPath: older.path), "second-oldest inactive workspace must be evicted")
        #expect(remainingNames(in: root) == ["middle.zip", "recent.zip"])
        #expect(paths(removed) == paths([oldest, older]))
    }

    @Test("R2-20: recent workspaces are protected from age cleanup even when older than maxAge")
    func recentWorkspaceProtectedFromAge() throws {
        let fm = FileManager.default
        let root = try makeTempDir("workspaces-grace")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 30 minutes old: older than maxAge (10 min) but younger than the 1h grace window.
        let recent = try createWorkspaceFile(named: "recent.zip", in: root, modified: now.addingTimeInterval(-30 * 60))
        let expired = try createWorkspaceFile(named: "expired.zip", in: root, modified: now.addingTimeInterval(-2 * 3600))

        let removed = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 10,
            maxAge: 10 * 60,
            recentGracePeriod: 3600,
            now: now
        )

        #expect(fm.fileExists(atPath: recent.path), "recent workspace must be protected from age cleanup")
        #expect(!fm.fileExists(atPath: expired.path), "workspace beyond grace and maxAge must expire")
        #expect(paths(removed) == paths([expired]))
    }

    @Test("R2-20: default grace protects fresh workspaces from capacity eviction while age expiry stays governed by maxAge")
    func defaultGraceProtectsFreshWorkspaceFromCapacity() throws {
        let fm = FileManager.default
        let root = try makeTempDir("workspaces-default-grace")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // Capacity: fresh (30s old) is inside the default recency window; old (2h) is outside it.
        let fresh = try createWorkspaceFile(named: "fresh.zip", in: root, modified: now.addingTimeInterval(-30))
        let old = try createWorkspaceFile(named: "old.zip", in: root, modified: now.addingTimeInterval(-2 * 3600))
        let removedForCapacity = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 1,
            maxAge: 24 * 3600,
            now: now
        )
        #expect(fm.fileExists(atPath: fresh.path), "fresh workspace must be protected from capacity eviction")
        #expect(!fm.fileExists(atPath: old.path), "old unprotected workspace should be evicted over capacity")
        #expect(paths(removedForCapacity) == paths([old]))

        // Age: with maxAge 60s, a 120s-old workspace expires even though it is younger than the
        // default recency window; age expiry is governed by maxAge, not by the grace window.
        let expired = try createWorkspaceFile(named: "expired.zip", in: root, modified: now.addingTimeInterval(-120))
        let removedForAge = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 10,
            maxAge: 60,
            now: now
        )
        #expect(fm.fileExists(atPath: fresh.path), "fresh workspace is younger than maxAge and must stay")
        #expect(!fm.fileExists(atPath: expired.path), "non-active workspace beyond maxAge must expire")
        #expect(paths(removedForAge) == paths([expired]))
    }

    @Test("R2-20: cleanup ignores subdirectories, symlinks and missing directories")
    func cleanupIgnoresForeignEntriesAndMissingRoot() throws {
        let fm = FileManager.default
        let base = try makeTempDir("workspaces-foreign")
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("workspaces", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let stale = try createWorkspaceFile(named: "stale.zip", in: root, modified: now.addingTimeInterval(-48 * 3600))
        let subdirectory = root.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("keep.txt"))
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)

        let removed = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now
        )

        #expect(!fm.fileExists(atPath: stale.path), "regular stale workspace should be removed")
        #expect(fm.fileExists(atPath: subdirectory.path), "subdirectories are not managed workspaces")
        #expect(fm.fileExists(atPath: link.path), "symlinks must never be removed or followed")
        #expect(fm.fileExists(atPath: outside.appendingPathComponent("keep.txt").path), "symlink target must stay intact")
        #expect(paths(removed) == paths([stale]))

        let missing = base.appendingPathComponent("does-not-exist", isDirectory: true)
        #expect(ArchiveBrowseTarget.cleanupStaleWorkspaces(in: missing, maxCount: 0, maxAge: 0, recentGracePeriod: 0, now: now).isEmpty)
    }

    @Test("R2-20: materializeArchiveForBrowsing registers its workspace active and release deactivates it")
    func materializeRegistersActiveWorkspace() async throws {
        let fm = FileManager.default
        let base = try makeTempDir("workspaces-materialize")
        defer { try? fm.removeItem(at: base) }

        // Build outer.zip containing inner.zip; browsing the nested entry materializes inner.zip.
        let innerSource = base.appendingPathComponent("inner-source", isDirectory: true)
        try fm.createDirectory(at: innerSource, withIntermediateDirectories: true)
        try Data("nested-content".utf8).write(to: innerSource.appendingPathComponent("inside.txt"))
        let innerZip = base.appendingPathComponent("inner.zip")
        try runZip(["-q", "-r", innerZip.path, "inside.txt"], cwd: innerSource)

        let outerSource = base.appendingPathComponent("outer-source", isDirectory: true)
        try fm.createDirectory(at: outerSource, withIntermediateDirectories: true)
        try fm.copyItem(at: innerZip, to: outerSource.appendingPathComponent("inner.zip"))
        let outerZip = base.appendingPathComponent("outer-\(UUID().uuidString.prefix(8)).zip")
        try runZip(["-q", "-r", outerZip.path, "inner.zip"], cwd: outerSource)

        let nestedURI = FileURI.archive(filePath: outerZip.path, innerPath: "inner.zip")
        let router = VFSRouter(registerDefaults: true)
        let materialized = try await ArchiveBrowseTarget.materializeArchiveForBrowsing(uri: nestedURI, router: router)
        defer {
            ArchiveBrowseTarget.releaseActiveWorkspace(materialized)
            try? fm.removeItem(at: materialized)
        }

        #expect(materialized.path.contains("FolioArchiveWorkspaces"))
        #expect(fm.fileExists(atPath: materialized.path))
        #expect(ArchiveBrowseTarget.activeWorkspaceURLs.contains(materialized),
                "materialized workspace must be registered active for cleanup protection")

        ArchiveBrowseTarget.releaseActiveWorkspace(materialized)
        #expect(!ArchiveBrowseTarget.activeWorkspaceURLs.contains(materialized),
                "releasing the last reference makes the workspace eligible for cleanup")
        ArchiveBrowseTarget.registerActiveWorkspace(materialized)
    }

    // MARK: - Working copies

    @Test("R2-20: stale working copies are removed by age while fresh copies are kept")
    func staleWorkingCopiesRemovedWhileFreshKept() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-age")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let stale = try createWorkingCopy(named: "stale-copy", in: root, modified: now.addingTimeInterval(-48 * 3600))
        let fresh = try createWorkingCopy(named: "fresh-copy", in: root, modified: now.addingTimeInterval(-5 * 60))

        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 10,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )

        #expect(!fm.fileExists(atPath: stale.path), "stale working copy must be removed")
        #expect(fm.fileExists(atPath: fresh.path), "fresh working copy must be kept")
        #expect(fm.fileExists(atPath: fresh.appendingPathComponent("document.txt").path))
        #expect(remainingNames(in: root) == ["fresh-copy"])
        #expect(paths(removed) == paths([stale]))
    }

    @Test("R2-20: recent working copies are protected from capacity eviction, and oldest unprotected copies are evicted first")
    func workingCopyCapacityEvictsOldestUnprotected() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-capacity")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let old1 = try createWorkingCopy(named: "old-1", in: root, modified: now.addingTimeInterval(-5 * 3600))
        let old2 = try createWorkingCopy(named: "old-2", in: root, modified: now.addingTimeInterval(-4 * 3600))
        let old3 = try createWorkingCopy(named: "old-3", in: root, modified: now.addingTimeInterval(-3 * 3600))
        let recent = try createWorkingCopy(named: "recent", in: root, modified: now.addingTimeInterval(-10 * 60))

        // Nothing is age-expired (maxAge 24h). maxCount 2 keeps recent + the newest old copy.
        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 2,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600,
            now: now
        )

        #expect(fm.fileExists(atPath: recent.path), "recent working copy must be protected")
        #expect(fm.fileExists(atPath: old3.path), "newest unprotected copy survives within capacity")
        #expect(!fm.fileExists(atPath: old1.path), "oldest working copy must be evicted first")
        #expect(!fm.fileExists(atPath: old2.path), "second-oldest working copy must be evicted")
        #expect(remainingNames(in: root) == ["old-3", "recent"])
        #expect(paths(removed) == paths([old1, old2]))
    }

    @Test("R2-20: recent working copies are protected from both age and capacity cleanup while older copies expire")
    func recentWorkingCopiesProtectedFromAgeAndCapacity() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-grace")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // 30 minutes old: older than maxAge (10 min) but inside the 1h recent grace window.
        let recentA = try createWorkingCopy(named: "recent-a", in: root, modified: now.addingTimeInterval(-20 * 60))
        let recentB = try createWorkingCopy(named: "recent-b", in: root, modified: now.addingTimeInterval(-10 * 60))
        let recentC = try createWorkingCopy(named: "recent-c", in: root, modified: now.addingTimeInterval(-30 * 60))
        let old = try createWorkingCopy(named: "old", in: root, modified: now.addingTimeInterval(-3 * 3600))

        // maxCount 0 + maxAge 10min would remove everything unprotected; all recent copies must
        // survive even though they exceed capacity and maxAge.
        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 10 * 60,
            recentGracePeriod: 3600,
            now: now
        )

        for copy in [recentA, recentB, recentC] {
            #expect(fm.fileExists(atPath: copy.path), "recent working copy \(copy.lastPathComponent) must be protected")
        }
        #expect(!fm.fileExists(atPath: old.path), "working copy beyond grace and maxAge must be removed")
        #expect(remainingNames(in: root) == ["recent-a", "recent-b", "recent-c"])
        #expect(paths(removed) == paths([old]))
    }

    @Test("R2-20: default grace protects recent working copies from capacity eviction while age expiry stays governed by maxAge")
    func defaultGraceProtectsRecentWorkingCopyFromCapacity() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-default-grace")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // Capacity: a 30s-old copy is inside the default recency window (1h); a 2h-old copy is not.
        let recent = try createWorkingCopy(named: "recent", in: root, modified: now.addingTimeInterval(-30))
        let old = try createWorkingCopy(named: "old", in: root, modified: now.addingTimeInterval(-2 * 3600))
        let removedForCapacity = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 1,
            maxAge: 24 * 3600,
            now: now
        )
        #expect(fm.fileExists(atPath: recent.path), "recent working copy must be protected from capacity eviction")
        #expect(!fm.fileExists(atPath: old.path), "old unprotected working copy should be evicted over capacity")
        #expect(paths(removedForCapacity) == paths([old]))

        // Age: with maxAge 60s, a 120s-old copy expires even though it is younger than the default
        // recency window; age expiry is governed by maxAge, not by the grace window.
        let expired = try createWorkingCopy(named: "expired", in: root, modified: now.addingTimeInterval(-120))
        let removedForAge = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 10,
            maxAge: 60,
            now: now
        )
        #expect(fm.fileExists(atPath: recent.path), "recent copy is younger than maxAge and must stay")
        #expect(!fm.fileExists(atPath: expired.path), "non-active working copy beyond maxAge must expire")
        #expect(paths(removedForAge) == paths([expired]))
    }

    @Test("R2-20: active working-copy URLs (file or directory) are protected from cleanup")
    func activeWorkingCopyProtected() throws {
        let fm = FileManager.default
        let root = try makeTempDir("copies-active")
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let activeByFile = try createWorkingCopy(named: "active-file", in: root, modified: now.addingTimeInterval(-72 * 3600))
        let activeByDirectory = try createWorkingCopy(named: "active-dir", in: root, modified: now.addingTimeInterval(-72 * 3600))
        let inactive = try createWorkingCopy(named: "inactive", in: root, modified: now.addingTimeInterval(-72 * 3600))

        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: root,
            maxCount: 0,
            maxAge: 0,
            recentGracePeriod: 0,
            now: now,
            activeURLs: [
                activeByFile.appendingPathComponent("document.txt"),
                activeByDirectory
            ]
        )

        #expect(fm.fileExists(atPath: activeByFile.path), "file URL inside a working copy protects that copy")
        #expect(fm.fileExists(atPath: activeByDirectory.path), "directory URL protects that working copy")
        #expect(!fm.fileExists(atPath: inactive.path), "inactive working copy must be removed")
        #expect(remainingNames(in: root) == ["active-dir", "active-file"])
        #expect(paths(removed) == paths([inactive]))
    }

    @Test("R2-20: working copies created by makeWorkingCopy become cleanable once their mtime is stale")
    func makeWorkingCopyOutputIsCleanable() async throws {
        let fm = FileManager.default
        let base = try makeTempDir("copies-make")
        defer { try? fm.removeItem(at: base) }

        let sourceDir = base.appendingPathComponent("source", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceFile = sourceDir.appendingPathComponent("note.txt")
        try Data("hello-working-copy".utf8).write(to: sourceFile)
        let zipURL = base.appendingPathComponent("source.zip")
        try runZip(["-q", "-r", zipURL.path, "note.txt"], cwd: sourceDir)

        let router = VFSRouter(registerDefaults: true)
        let rootURI = FileURI.archive(filePath: zipURL.path, innerPath: "")
        let items = try await router.listAllItems(at: rootURI)
        let item = try #require(items.first { $0.name == "note.txt" })

        let workingURL = try await ArchiveWorkingCopy.makeWorkingCopy(for: item.uri, router: router)
        let copyDirectory = workingURL.deletingLastPathComponent()
        defer { try? fm.removeItem(at: copyDirectory) }

        #expect(copyDirectory.deletingLastPathComponent().lastPathComponent == "FolioWorkingCopies")
        #expect(fm.fileExists(atPath: workingURL.path))
        #expect(fm.fileExists(atPath: copyDirectory.path))

        // Age the copy like history from a previous session, then run cleanup against the real root.
        let staleDate = Date(timeIntervalSinceNow: -72 * 3600)
        try fm.setAttributes([.modificationDate: staleDate], ofItemAtPath: workingURL.path)
        try fm.setAttributes([.modificationDate: staleDate], ofItemAtPath: copyDirectory.path)

        let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            maxCount: 10_000,
            maxAge: 24 * 3600,
            recentGracePeriod: 3600
        )
        #expect(!fm.fileExists(atPath: copyDirectory.path), "stale history working copy must be reclaimed")
        #expect(paths(removed).isSuperset(of: paths([copyDirectory])))
    }

    @Test("R2-20: activeURLs using the /private/tmp spelling protect a /tmp workspace (realpath alias normalization)")
    func activeWorkspaceAliasNormalization() throws {
        let fm = FileManager.default
        // Deliberately under /tmp, whose canonical spelling is /private/tmp.
        let root = URL(fileURLWithPath: "/tmp/FolioWorkspaceAlias-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let workspace = try createWorkspaceFile(
            named: "alias-workspace.zip",
            in: root,
            modified: now.addingTimeInterval(-48 * 3600)
        )
        let aliasURL = URL(fileURLWithPath: workspace.path.replacingOccurrences(of: "/tmp/", with: "/private/tmp/", options: .anchored))
        #expect(aliasURL.path.hasPrefix("/private/tmp/"))

        let protected = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 0,
            maxAge: 60,
            recentGracePeriod: 0,
            now: now,
            activeURLs: [aliasURL]
        )
        #expect(protected.isEmpty, "the /private/tmp alias must protect the /tmp workspace: removed=\(protected)")
        #expect(fm.fileExists(atPath: workspace.path))

        let removed = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: root,
            maxCount: 0,
            maxAge: 60,
            recentGracePeriod: 0,
            now: now,
            activeURLs: []
        )
        #expect(paths(removed) == paths([workspace]))
        #expect(!fm.fileExists(atPath: workspace.path))
    }
}

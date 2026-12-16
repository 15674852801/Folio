import Darwin
import Foundation
import Testing
@testable import FolioCore

// MARK: - Helpers

private func makeTempRoot(_ label: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

/// Appends bytes to an existing file in place: the file's size/mtime change while every parent
/// directory's own mtime stays untouched (the R2-23 stale-cache scenario).
private func appendInPlace(_ url: URL, bytes: Int, fill: UInt8 = 0x7E) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(repeating: fill, count: bytes))
}

private struct ModificationStamp: Equatable {
    let seconds: Int64
    let nanoseconds: Int64
}

private func modificationStamp(of url: URL) -> ModificationStamp? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return ModificationStamp(
        seconds: Int64(info.st_mtimespec.tv_sec),
        nanoseconds: Int64(info.st_mtimespec.tv_nsec)
    )
}

private func waitForInFlight(
    _ calculator: FolderSizeCalculator,
    timeout: Duration = .seconds(5)
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while true {
        if await calculator.inFlightCount > 0 { return true }
        if ContinuousClock.now >= deadline { return false }
        await Task.yield()
    }
}

// MARK: - R2-23 Folder Size Refresh Tests

@Suite("R2 Folder Size Invalidation & ForceRefresh Tests")
struct R2FolderSizeRefreshTests {
    @Test("Deep in-place growth leaves directory mtimes unchanged; forceRefresh recomputes")
    func deepInPlaceGrowthRequiresForceRefresh() async throws {
        let root = try makeTempRoot("R2FolderSizeRefresh")
        defer { try? FileManager.default.removeItem(at: root) }

        let outer = root.appendingPathComponent("outer", isDirectory: true)
        let deep = outer.appendingPathComponent("deep", isDirectory: true)
        try makeDirectory(deep)
        let file = deep.appendingPathComponent("data.bin")
        try Data(repeating: 0x11, count: 16 * 1024).write(to: file)

        let calculator = FolderSizeCalculator()
        let rootURI = FileURI.file(root.path)
        let outerURI = FileURI.file(outer.path)
        let deepURI = FileURI.file(deep.path)
        let fileURI = FileURI.file(file.path)

        let rootBefore = try await calculator.size(for: rootURI)
        let outerBefore = try await calculator.size(for: outerURI)
        let deepBefore = try await calculator.size(for: deepURI)
        #expect(deepBefore >= 16 * 1024)
        #expect(await calculator.cachedSize(for: rootURI) == rootBefore)
        #expect(await calculator.cachedSize(for: outerURI) == outerBefore)
        #expect(await calculator.cachedSize(for: deepURI) == deepBefore)

        let rootStampBefore = modificationStamp(of: root)
        let outerStampBefore = modificationStamp(of: outer)
        let deepStampBefore = modificationStamp(of: deep)

        // Grow the deep file in place. Only the file inode changes; none of the directories
        // (including its direct parent `deep`) gets a new mtime.
        try appendInPlace(file, bytes: 64 * 1024)

        #expect(modificationStamp(of: deep) == deepStampBefore)
        #expect(modificationStamp(of: outer) == outerStampBefore)
        #expect(modificationStamp(of: root) == rootStampBefore)

        // Without invalidation or forceRefresh the cache still reports the old size: this is the
        // staleness R2-23 closes at the Inspector call site via `forceRefresh`.
        #expect(await calculator.cachedSize(for: rootURI) == rootBefore)
        #expect(await calculator.cachedSize(for: deepURI) == deepBefore)
        let nonForced = try await calculator.size(for: rootURI)
        #expect(nonForced == rootBefore)

        // `cachedSize(forceRefresh: true)` bypasses and evicts the entry, returning nil.
        let forcedCached = await calculator.cachedSize(for: deepURI, forceRefresh: true)
        #expect(forcedCached == nil)
        #expect(await calculator.cachedSize(for: deepURI) == nil)

        // `size(forceRefresh: true)` recomputes even though the directory mtime is unchanged.
        let deepAfter = try await calculator.size(for: deepURI, forceRefresh: true)
        #expect(deepAfter > deepBefore)
        #expect(await calculator.cachedSize(for: deepURI) == deepAfter)

        // forceRefresh is scoped to the requested URI; ancestors are not implicitly refreshed.
        #expect(await calculator.cachedSize(for: rootURI) == rootBefore)
        let outerAfter = try await calculator.size(for: outerURI, forceRefresh: true)
        #expect(outerAfter > outerBefore)
        #expect(await calculator.cachedSize(for: outerURI) == outerAfter)
        #expect(await calculator.cachedSize(for: rootURI) == rootBefore)

        // Explicit invalidation of the changed file refreshes the remaining ancestor chain.
        await calculator.invalidate(uri: fileURI)
        #expect(await calculator.cachedSize(for: rootURI) == nil)
        let rootAfter = try await calculator.size(for: rootURI)
        #expect(rootAfter > rootBefore)
        #expect(rootAfter == outerAfter)
        #expect(await calculator.cachedSize(for: rootURI) == rootAfter)
    }

    @Test("invalidate(uri:) bumps invalidationVersion and evicts the URI and all ancestors only")
    func invalidateBumpsVersionAndEvictsAncestors() async throws {
        let root = try makeTempRoot("R2FolderSizeInvalidate")
        defer { try? FileManager.default.removeItem(at: root) }

        let project = root.appendingPathComponent("project", isDirectory: true)
        let deep = project.appendingPathComponent("deep", isDirectory: true)
        let sibling = root.appendingPathComponent("sibling", isDirectory: true)
        for dir in [project, deep, sibling] {
            try makeDirectory(dir)
        }
        let nestedFile = deep.appendingPathComponent("nested.bin")
        try Data(repeating: 0x21, count: 8 * 1024).write(to: nestedFile)
        try Data(repeating: 0x22, count: 128).write(to: sibling.appendingPathComponent("s.txt"))

        let calculator = FolderSizeCalculator()
        let rootURI = FileURI.file(root.path)
        let projectURI = FileURI.file(project.path)
        let deepURI = FileURI.file(deep.path)
        let siblingURI = FileURI.file(sibling.path)

        let versionStart = await calculator.invalidationVersion
        #expect(versionStart == 0)

        let rootBefore = try await calculator.size(for: rootURI)
        let projectBefore = try await calculator.size(for: projectURI)
        let deepBefore = try await calculator.size(for: deepURI)
        let siblingBefore = try await calculator.size(for: siblingURI)
        #expect(await calculator.cachedEntryCount == 4)

        // Grow the nested file in place; no directory mtime changes.
        try appendInPlace(nestedFile, bytes: 40 * 1024)
        #expect(await calculator.cachedSize(for: projectURI) == projectBefore)

        await calculator.invalidate(uri: FileURI.file(nestedFile.path))

        let versionAfter = await calculator.invalidationVersion
        #expect(versionAfter == versionStart &+ 1)

        // The changed file's directory and every ancestor are evicted.
        #expect(await calculator.cachedSize(for: deepURI) == nil)
        #expect(await calculator.cachedSize(for: projectURI) == nil)
        #expect(await calculator.cachedSize(for: rootURI) == nil)
        // The unrelated sibling keeps its cached entry (and is still fresh despite the version
        // bump: invalidation versions are scoped per URI/ancestor).
        #expect(await calculator.cachedSize(for: siblingURI) == siblingBefore)
        let siblingFresh = try await calculator.size(for: siblingURI)
        #expect(siblingFresh == siblingBefore)

        // Recomputing the invalidated chain observes the grown file.
        let deepAfter = try await calculator.size(for: deepURI)
        let projectAfter = try await calculator.size(for: projectURI)
        let rootAfter = try await calculator.size(for: rootURI)
        #expect(deepAfter > deepBefore)
        #expect(projectAfter > projectBefore)
        #expect(rootAfter > rootBefore)
        // `deep` is the only entry under `project`, and `root` also holds the unchanged sibling.
        #expect(projectAfter == deepAfter)
        #expect(rootAfter == projectAfter + siblingBefore)
        #expect(await calculator.cachedSize(for: projectURI) == projectAfter)

        // `invalidate(uri:)` also accepts a directory URI: it bumps invalidationVersion and evicts
        // that directory plus all of its ancestors.
        let versionBeforeDirectoryInvalidate = await calculator.invalidationVersion
        await calculator.invalidate(uri: projectURI)
        let versionAfterDirectoryInvalidate = await calculator.invalidationVersion
        #expect(versionAfterDirectoryInvalidate == versionBeforeDirectoryInvalidate &+ 1)
        #expect(await calculator.cachedSize(for: projectURI) == nil)
        #expect(await calculator.cachedSize(for: rootURI) == nil)
        let projectRecomputed = try await calculator.size(for: projectURI)
        #expect(projectRecomputed == projectAfter)
        #expect(await calculator.cachedSize(for: projectURI) == projectRecomputed)
    }

    @Test("invalidationVersion increments once per batch and clearCache; forceRefresh never bumps it")
    func invalidationVersionSemantics() async throws {
        let root = try makeTempRoot("R2FolderSizeVersion")
        defer { try? FileManager.default.removeItem(at: root) }

        let a = root.appendingPathComponent("a", isDirectory: true)
        let b = root.appendingPathComponent("b", isDirectory: true)
        try makeDirectory(a)
        try makeDirectory(b)
        try Data(repeating: 0x31, count: 1024).write(to: a.appendingPathComponent("a.bin"))
        try Data(repeating: 0x32, count: 1024).write(to: b.appendingPathComponent("b.bin"))

        let calculator = FolderSizeCalculator()
        let aURI = FileURI.file(a.path)
        let bURI = FileURI.file(b.path)

        #expect(await calculator.invalidationVersion == 0)

        await calculator.invalidate(uri: FileURI.file(a.appendingPathComponent("a.bin").path))
        let v1 = await calculator.invalidationVersion
        #expect(v1 == 1)

        // A batch bumps the version exactly once, regardless of how many URIs are affected.
        await calculator.invalidateAffectedDirectories(for: [
            FileURI.file(a.appendingPathComponent("a.bin").path),
            FileURI.file(b.appendingPathComponent("b.bin").path)
        ])
        let v2 = await calculator.invalidationVersion
        #expect(v2 == v1 &+ 1)

        // forceRefresh bypasses/recomputes but is not an invalidation event.
        _ = try await calculator.size(for: aURI)
        _ = try await calculator.size(for: bURI)
        let vBeforeForce = await calculator.invalidationVersion
        _ = try await calculator.size(for: aURI, forceRefresh: true)
        let vAfterForce = await calculator.invalidationVersion
        #expect(vAfterForce == vBeforeForce)
        #expect(await calculator.cachedSize(for: aURI) != nil)

        await calculator.clearCache()
        let v3 = await calculator.invalidationVersion
        #expect(v3 == v2 &+ 1)
        #expect(await calculator.cachedEntryCount == 0)
        #expect(await calculator.cachedSize(for: aURI) == nil)
        #expect(await calculator.cachedSize(for: bURI) == nil)

        // Empty batches still represent an invalidation call; versions stay monotonic.
        await calculator.invalidateAffectedDirectories(for: [])
        let v4 = await calculator.invalidationVersion
        #expect(v4 == v3 &+ 1)
    }

    @Test("Unrelated invalidations keep cached entries fresh; affected directories are rejected")
    func scopedVersionFreshness() async throws {
        let root = try makeTempRoot("R2FolderSizeScoped")
        defer { try? FileManager.default.removeItem(at: root) }

        let treeA = root.appendingPathComponent("tree-a", isDirectory: true)
        let deepA = treeA.appendingPathComponent("deep", isDirectory: true)
        let treeB = root.appendingPathComponent("tree-b", isDirectory: true)
        for dir in [treeA, deepA, treeB] {
            try makeDirectory(dir)
        }
        let fileA = deepA.appendingPathComponent("a.bin")
        let fileB = treeB.appendingPathComponent("b.bin")
        try Data(repeating: 0x41, count: 8 * 1024).write(to: fileA)
        try Data(repeating: 0x42, count: 8 * 1024).write(to: fileB)

        let calculator = FolderSizeCalculator()
        let treeAURI = FileURI.file(treeA.path)
        let treeBURI = FileURI.file(treeB.path)

        let treeABefore = try await calculator.size(for: treeAURI)
        let treeBBefore = try await calculator.size(for: treeBURI)

        // Change + invalidate only tree A.
        try appendInPlace(fileA, bytes: 32 * 1024)
        await calculator.invalidate(uri: FileURI.file(fileA.path))
        #expect(await calculator.cachedSize(for: treeAURI) == nil)
        // tree B is untouched: its entry's URI version is unchanged, so it stays fresh and a
        // non-forced read serves the cached value without recomputing.
        #expect(await calculator.cachedSize(for: treeBURI) == treeBBefore)
        let treeBRead = try await calculator.size(for: treeBURI)
        #expect(treeBRead == treeBBefore)

        // Growing tree B's file in place does not change tree B's mtime; the cached entry is
        // still served until tree B itself is invalidated...
        try appendInPlace(fileB, bytes: 32 * 1024)
        #expect(await calculator.cachedSize(for: treeBURI) == treeBBefore)
        let treeBStale = try await calculator.size(for: treeBURI)
        #expect(treeBStale == treeBBefore)

        // ...at which point tree B's version-scoped entry is rejected and recomputed.
        await calculator.invalidate(uri: FileURI.file(fileB.path))
        #expect(await calculator.cachedSize(for: treeBURI) == nil)
        let treeBAfter = try await calculator.size(for: treeBURI)
        #expect(treeBAfter > treeBBefore)

        // tree A's refreshed size stays fresh across tree B's invalidation.
        let treeAAfter = try await calculator.size(for: treeAURI)
        #expect(treeAAfter > treeABefore)
        #expect(await calculator.cachedSize(for: treeAURI) == treeAAfter)
        await calculator.invalidate(uri: FileURI.file(fileB.path))
        #expect(await calculator.cachedSize(for: treeAURI) == treeAAfter)
    }

    @Test("forceRefresh updates the cached entry so later forced reads reflect new content")
    func forceRefreshUpdatesCachedEntry() async throws {
        let root = try makeTempRoot("R2FolderSizeForceUpdate")
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("dir", isDirectory: true)
        try makeDirectory(dir)
        let file = dir.appendingPathComponent("f.bin")
        try Data(repeating: 0x51, count: 16 * 1024).write(to: file)

        let calculator = FolderSizeCalculator()
        let uri = FileURI.file(dir.path)

        let first = try await calculator.size(for: uri)
        #expect(await calculator.cachedSize(for: uri) == first)

        // Grow the file and force-refresh the directory size.
        try appendInPlace(file, bytes: 48 * 1024)
        let second = try await calculator.size(for: uri, forceRefresh: true)
        #expect(second > first)
        #expect(await calculator.cachedSize(for: uri) == second)
        #expect(await calculator.cachedEntryCount == 1)

        // A non-forced read now serves the refreshed value (the old entry was replaced).
        let cachedRead = try await calculator.size(for: uri)
        #expect(cachedRead == second)

        // Another in-place growth is again invisible to mtime validation until forced.
        try appendInPlace(file, bytes: 48 * 1024)
        #expect(await calculator.cachedSize(for: uri) == second)
        let staleRead = try await calculator.size(for: uri)
        #expect(staleRead == second)
        let third = try await calculator.size(for: uri, forceRefresh: true)
        #expect(third > second)
        #expect(await calculator.cachedSize(for: uri) == third)
    }

    @Test("A computation invalidated while in flight is not cached under its older version")
    func inFlightComputationRejectedAfterInvalidation() async throws {
        let root = try makeTempRoot("R2FolderSizeInFlight")
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("many", isDirectory: true)
        try makeDirectory(dir)
        // Enough entries that enumeration takes long enough to observe the in-flight state.
        let payload = Data(repeating: 0x61, count: 8)
        for index in 0..<1200 {
            let file = dir.appendingPathComponent("f\(index).bin")
            try payload.write(to: file)
        }

        let calculator = FolderSizeCalculator()
        let uri = FileURI.file(dir.path)

        let sizeTask = Task { try await calculator.size(for: uri) }
        let observedInFlight = await waitForInFlight(calculator)
        #expect(observedInFlight)

        let versionBefore = await calculator.invalidationVersion
        await calculator.invalidate(uri: uri)
        let versionAfter = await calculator.invalidationVersion
        #expect(versionAfter == versionBefore &+ 1)
        #expect(await calculator.invalidationVersion == 1)

        let computed = try await sizeTask.value
        #expect(computed > 0)

        // The in-flight computation started under version 0 and was invalidated before it
        // finished: its result must not be accepted as a fresh cache entry.
        #expect(await calculator.cachedSize(for: uri) == nil)
        #expect(await calculator.cachedEntryCount == 0)
        #expect(await calculator.inFlightCount == 0)

        // A computation started after the invalidation is cached and serves fresh hits.
        let afterInvalidation = try await calculator.size(for: uri)
        #expect(afterInvalidation == computed)
        #expect(await calculator.cachedSize(for: uri) == afterInvalidation)
    }
}

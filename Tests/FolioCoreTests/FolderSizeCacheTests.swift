import Foundation
import Testing
@testable import FolioCore

// MARK: - Helpers

private func makeTempRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("FolioFolderSizeTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

private func writeFile(_ url: URL, byteCount: Int) throws {
    let data = Data(repeating: 0x5A, count: byteCount)
    try data.write(to: url, options: .atomic)
}

/// Advances a directory's own mtime deterministically. Filesystem mtime granularity can be
/// coarse on some volumes, so tests force a strictly newer stamp after mutations instead of
/// relying on two rapid syscalls landing in different clock ticks.
private func bumpModificationDate(of url: URL, by seconds: TimeInterval = 30) throws {
    try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(seconds)],
        ofItemAtPath: url.path
    )
}

// MARK: - FolderSizeCalculator Tests

@Suite("FolderSizeCalculator Cache Tests")
struct FolderSizeCacheTests {
    @Test("Adding, renaming, and removing a file invalidates the cached size via directory mtime")
    func mtimeInvalidationOnDirectoryMutations() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("folder", isDirectory: true)
        try makeDirectory(dir)
        try writeFile(dir.appendingPathComponent("a.txt"), byteCount: 64)
        let sub = dir.appendingPathComponent("sub", isDirectory: true)
        try makeDirectory(sub)
        try writeFile(sub.appendingPathComponent("b.txt"), byteCount: 64)

        let calculator = FolderSizeCalculator()
        let uri = FileURI.file(dir.path)

        let initial = try await calculator.size(for: uri)
        #expect(initial > 0)
        let initialCached = await calculator.cachedSize(for: uri)
        #expect(initialCached == initial)
        let initialCount = await calculator.cachedEntryCount
        #expect(initialCount == 1)

        // Add a file: the directory's own mtime changes, so the cache entry is stale.
        let added = dir.appendingPathComponent("c.txt")
        try writeFile(added, byteCount: 64 * 1024)
        try bumpModificationDate(of: dir, by: 30)
        let staleAfterAdd = await calculator.cachedSize(for: uri)
        #expect(staleAfterAdd == nil)
        let afterAdd = try await calculator.size(for: uri)
        #expect(afterAdd > initial)
        let cachedAfterAdd = await calculator.cachedSize(for: uri)
        #expect(cachedAfterAdd == afterAdd)

        // Rename inside the directory: mtime changes and the cache entry is invalidated.
        let renamed = dir.appendingPathComponent("d.txt")
        try FileManager.default.moveItem(at: added, to: renamed)
        try bumpModificationDate(of: dir, by: 60)
        let staleAfterRename = await calculator.cachedSize(for: uri)
        #expect(staleAfterRename == nil)
        let afterRename = try await calculator.size(for: uri)
        #expect(afterRename == afterAdd)
        let cachedAfterRename = await calculator.cachedSize(for: uri)
        #expect(cachedAfterRename == afterRename)

        // Remove the file: mtime changes and the size returns to the initial total.
        try FileManager.default.removeItem(at: renamed)
        try bumpModificationDate(of: dir, by: 90)
        let staleAfterRemove = await calculator.cachedSize(for: uri)
        #expect(staleAfterRemove == nil)
        let afterRemove = try await calculator.size(for: uri)
        #expect(afterRemove == initial)
    }

    @Test("cachedSize returns nil when only the directory mtime changes, and recomputation refreshes")
    func mtimeOnlyChangeIsStale() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("dir", isDirectory: true)
        try makeDirectory(dir)
        try writeFile(dir.appendingPathComponent("file.txt"), byteCount: 2048)

        let calculator = FolderSizeCalculator()
        let uri = FileURI.file(dir.path)

        let initial = try await calculator.size(for: uri)
        #expect(initial > 0)
        let cachedBefore = await calculator.cachedSize(for: uri)
        #expect(cachedBefore == initial)

        // No content change at all, only the directory's own mtime.
        try bumpModificationDate(of: dir, by: 120)
        let stale = await calculator.cachedSize(for: uri)
        #expect(stale == nil)
        let countAfterStale = await calculator.cachedEntryCount
        #expect(countAfterStale == 0)

        let recomputed = try await calculator.size(for: uri)
        #expect(recomputed == initial)
        let cachedAfter = await calculator.cachedSize(for: uri)
        #expect(cachedAfter == initial)
        let countAfterRecompute = await calculator.cachedEntryCount
        #expect(countAfterRecompute == 1)
    }

    @Test("cachedSize returns nil and evicts the entry when the directory disappears")
    func missingDirectoryIsStale() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("vanishing", isDirectory: true)
        try makeDirectory(dir)
        try writeFile(dir.appendingPathComponent("file.txt"), byteCount: 512)

        let calculator = FolderSizeCalculator()
        let uri = FileURI.file(dir.path)

        _ = try await calculator.size(for: uri)
        let cachedBefore = await calculator.cachedSize(for: uri)
        #expect(cachedBefore != nil)

        try FileManager.default.removeItem(at: dir)
        let stale = await calculator.cachedSize(for: uri)
        #expect(stale == nil)
        let remaining = await calculator.cachedEntryCount
        #expect(remaining == 0)
    }

    @Test("invalidate(uri:) drops the URI and all ancestors but leaves unrelated entries cached")
    func invalidateDropsURIAndAncestors() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let base = root.appendingPathComponent("base", isDirectory: true)
        let a = base.appendingPathComponent("a", isDirectory: true)
        let b = a.appendingPathComponent("b", isDirectory: true)
        let c = b.appendingPathComponent("c", isDirectory: true)
        let sibling = base.appendingPathComponent("sibling", isDirectory: true)
        for dir in [base, a, b, c, sibling] {
            try makeDirectory(dir)
        }
        let nestedFile = c.appendingPathComponent("nested.txt")
        try writeFile(nestedFile, byteCount: 4096)
        try writeFile(sibling.appendingPathComponent("s.txt"), byteCount: 128)

        let calculator = FolderSizeCalculator()
        let directoryURIs = [base, a, b, c, sibling].map { FileURI.file($0.path) }
        for uri in directoryURIs {
            _ = try await calculator.size(for: uri)
        }
        let countBefore = await calculator.cachedEntryCount
        #expect(countBefore == 5)

        // A file nested under /base/a/b/c changes. Invalidating its URI must drop the file's
        // directory (/base/a/b/c) and every ancestor (/base/a/b, /base/a, /base, ...), while the
        // unrelated /base/sibling directory remains cached.
        await calculator.invalidate(uri: FileURI.file(nestedFile.path))

        for uri in [directoryURIs[2], directoryURIs[1], directoryURIs[0], directoryURIs[3]] {
            let cached = await calculator.cachedSize(for: uri)
            #expect(cached == nil)
        }
        let siblingCached = await calculator.cachedSize(for: directoryURIs[4])
        #expect(siblingCached != nil)
        let countAfter = await calculator.cachedEntryCount
        #expect(countAfter == 1)

        // Invalidating a directory URI itself also drops that directory and its ancestors.
        _ = try await calculator.size(for: directoryURIs[0]) // base
        _ = try await calculator.size(for: directoryURIs[3]) // c
        let countBeforeSecond = await calculator.cachedEntryCount
        #expect(countBeforeSecond == 3)

        await calculator.invalidate(uri: directoryURIs[3])
        let cAfter = await calculator.cachedSize(for: directoryURIs[3])
        let bAfter = await calculator.cachedSize(for: directoryURIs[2])
        let aAfter = await calculator.cachedSize(for: directoryURIs[1])
        let baseAfter = await calculator.cachedSize(for: directoryURIs[0])
        #expect(cAfter == nil)
        #expect(bAfter == nil)
        #expect(aAfter == nil)
        #expect(baseAfter == nil)
        let siblingStillCached = await calculator.cachedSize(for: directoryURIs[4])
        #expect(siblingStillCached != nil)
    }

    @Test("invalidateAffectedDirectories invalidates parents and ancestors for a mutation batch")
    func invalidateAffectedDirectoriesBatch() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let base = root.appendingPathComponent("base", isDirectory: true)
        let a = base.appendingPathComponent("a", isDirectory: true)
        let c = a.appendingPathComponent("c", isDirectory: true)
        let sibling = base.appendingPathComponent("sibling", isDirectory: true)
        for dir in [base, a, c, sibling] {
            try makeDirectory(dir)
        }
        let file = c.appendingPathComponent("mutated.txt")
        try writeFile(file, byteCount: 1024)
        try writeFile(sibling.appendingPathComponent("s.txt"), byteCount: 64)

        let calculator = FolderSizeCalculator()
        let baseURI = FileURI.file(base.path)
        let aURI = FileURI.file(a.path)
        let cURI = FileURI.file(c.path)
        let siblingURI = FileURI.file(sibling.path)
        for uri in [baseURI, aURI, cURI, siblingURI] {
            _ = try await calculator.size(for: uri)
        }

        await calculator.invalidateAffectedDirectories(for: [FileURI.file(file.path)])

        let cCached = await calculator.cachedSize(for: cURI)
        let aCached = await calculator.cachedSize(for: aURI)
        let baseCached = await calculator.cachedSize(for: baseURI)
        let siblingCached = await calculator.cachedSize(for: siblingURI)
        #expect(cCached == nil)
        #expect(aCached == nil)
        #expect(baseCached == nil)
        #expect(siblingCached != nil)
    }

    @Test("clearCache drops every entry and recomputation still works")
    func clearCacheDropsAll() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let d1 = root.appendingPathComponent("d1", isDirectory: true)
        let d2 = root.appendingPathComponent("d2", isDirectory: true)
        try makeDirectory(d1)
        try makeDirectory(d2)
        try writeFile(d1.appendingPathComponent("a.txt"), byteCount: 128)
        try writeFile(d2.appendingPathComponent("b.txt"), byteCount: 256)

        let calculator = FolderSizeCalculator()
        let u1 = FileURI.file(d1.path)
        let u2 = FileURI.file(d2.path)
        let s1 = try await calculator.size(for: u1)
        let s2 = try await calculator.size(for: u2)
        let countBefore = await calculator.cachedEntryCount
        #expect(countBefore == 2)

        await calculator.clearCache()
        let countAfter = await calculator.cachedEntryCount
        #expect(countAfter == 0)
        let c1 = await calculator.cachedSize(for: u1)
        let c2 = await calculator.cachedSize(for: u2)
        #expect(c1 == nil)
        #expect(c2 == nil)

        let recomputed1 = try await calculator.size(for: u1)
        let recomputed2 = try await calculator.size(for: u2)
        #expect(recomputed1 == s1)
        #expect(recomputed2 == s2)
    }

    @Test("LRU bound evicts the least recently used entry and hits refresh recency")
    func lruBoundEvictsLeastRecentlyUsed() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        var uris: [FileURI] = []
        for index in 1...4 {
            let dir = root.appendingPathComponent("d\(index)", isDirectory: true)
            try makeDirectory(dir)
            try writeFile(dir.appendingPathComponent("file.txt"), byteCount: index * 128)
            uris.append(FileURI.file(dir.path))
        }

        let calculator = FolderSizeCalculator(maxEntries: 2)

        _ = try await calculator.size(for: uris[0]) // [0]
        _ = try await calculator.size(for: uris[1]) // [0, 1]
        let countTwo = await calculator.cachedEntryCount
        #expect(countTwo == 2)

        // Cached hit on 0 refreshes recency: [1, 0].
        let hit = await calculator.cachedSize(for: uris[0])
        #expect(hit != nil)

        _ = try await calculator.size(for: uris[2]) // [0, 2], evicts 1
        let countThree = await calculator.cachedEntryCount
        #expect(countThree <= 2)
        let c0 = await calculator.cachedSize(for: uris[0])
        let c1 = await calculator.cachedSize(for: uris[1])
        let c2 = await calculator.cachedSize(for: uris[2])
        #expect(c0 != nil)
        #expect(c1 == nil)
        #expect(c2 != nil)

        // Cached hit on 0 refreshes recency: hit order before 2 insert is [2, 0]? The hit on 0
        // above happened before inserting 2; accessing c0/c1/c2 above touched 0 and 2 in order
        // 0 then 2, leaving [0, 2]; accessing 1 missed. Insert 3 evicts 0.
        _ = try await calculator.size(for: uris[3]) // evicts 0
        let d0 = await calculator.cachedSize(for: uris[0])
        let d2 = await calculator.cachedSize(for: uris[2])
        let d3 = await calculator.cachedSize(for: uris[3])
        #expect(d0 == nil)
        #expect(d2 != nil)
        #expect(d3 != nil)
        let countFour = await calculator.cachedEntryCount
        #expect(countFour == 2)
    }
}

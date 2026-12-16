import AppKit
import FolioCore
import FolioTransfer
import FolioBrowserViews
@testable import FolioApp
import Foundation
import Testing

// MARK: - P2-10 / item 10 coordination: workspace mutation & refresh paths invalidate folder sizes
//
// `FolderSizeCalculator.invalidate(uri:)` drops the URI and all of its ancestors, and cache hits
// also validate the directory's own mtime. Changes inside a nested directory do not change ancestor
// mtimes, so ancestor folder sizes only refresh when the workspace explicitly invalidates the
// changed paths. These tests prime ancestor caches, perform workspace mutations, and assert the
// ancestor cache entries (whose mtime did not change) were dropped by the wired invalidation.

@Suite("Folder-size cache invalidation wiring (item 10)")
@MainActor
final class FolderSizeInvalidationTests {
    private let tempDir: URL
    private let projectDir: URL
    private let destDir: URL
    private let tempURI: FileURI
    private let projectURI: FileURI
    private let destURI: FileURI
    private let router: VFSRouter
    private let workspace: WorkspaceViewModel

    init() throws {
        tempDir = try makeUniqueTempDir("FolderSizeInvalidationTests")
        projectDir = tempDir.appendingPathComponent("project", isDirectory: true)
        destDir = tempDir.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4096).write(to: projectDir.appendingPathComponent("seed.txt"))

        tempURI = FileURI.fileURL(tempDir)
        projectURI = FileURI.fileURL(projectDir)
        destURI = FileURI.fileURL(destDir)

        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        self.router = router
        self.workspace = WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: projectURI,
            scheduleBackgroundWork: false
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    /// Primes the cache for `uris` by computing their recursive sizes.
    private func primeCaches(_ uris: [FileURI]) async throws {
        for uri in uris {
            _ = try await FolderSizeCalculator.shared.size(for: uri)
        }
    }

    private func isCached(_ uri: FileURI) async -> Bool {
        await FolderSizeCalculator.shared.cachedSize(for: uri) != nil
    }

    private func waitForCacheEviction(_ uri: FileURI, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await FolderSizeCalculator.shared.cachedSize(for: uri) == nil {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await FolderSizeCalculator.shared.cachedSize(for: uri) == nil
    }

    // MARK: Creation

    @Test("item 10: createNewFile invalidates the target directory cache and its ancestor cache")
    func createNewFileInvalidatesAncestorSizes() async throws {
        try await primeCaches([tempURI, projectURI])
        let ancestorCached = await isCached(tempURI)
        let projectCached = await isCached(projectURI)
        #expect(ancestorCached && projectCached, "precondition: both caches primed")

        workspace.createNewFile(in: projectURI, template: .plainText)

        let createdURL = projectDir.appendingPathComponent(NewFileTemplateKind.plainText.defaultFilename)
        let created = await waitForCondition(timeout: 4) {
            FileManager.default.fileExists(atPath: createdURL.path)
        }
        #expect(created, "new file must be created")
        // Creating inside `project` changes project's mtime but NOT `tempDir`'s mtime, so the
        // ancestor cache can only be evicted by the explicit ancestor-aware invalidation wiring.
        let ancestorEvicted = await waitForCacheEviction(tempURI)
        let projectEvicted = await waitForCacheEviction(projectURI)
        #expect(ancestorEvicted, "ancestor folder-size cache must be invalidated after creating a file")
        #expect(projectEvicted, "target directory folder-size cache must be invalidated")
    }

    // MARK: Rename

    @Test("item 10: renameItem invalidates the affected directory and ancestor caches")
    func renameInvalidatesAncestorSizes() async throws {
        try await primeCaches([tempURI, projectURI])
        #expect(await isCached(tempURI))

        let seedURL = projectDir.appendingPathComponent("seed.txt")
        let seedURI = FileURI.fileURL(seedURL)
        let item = try #require(LocalFileProvider.buildFileItem(from: seedURL))

        workspace.renameItem(item, to: "renamed.txt")

        let renamedURL = projectDir.appendingPathComponent("renamed.txt")
        let renamed = await waitForCondition(timeout: 4) {
            FileManager.default.fileExists(atPath: renamedURL.path)
                && !FileManager.default.fileExists(atPath: seedURL.path)
        }
        #expect(renamed, "item must be renamed on disk")
        let ancestorEvicted = await waitForCacheEviction(tempURI)
        let projectEvicted = await waitForCacheEviction(projectURI)
        #expect(ancestorEvicted, "ancestor folder-size cache must be invalidated after rename")
        #expect(projectEvicted)
        // The new path's cache is also dropped so a stale rename-target entry cannot linger.
        let targetEvicted = await waitForCacheEviction(FileURI.fileURL(renamedURL))
        #expect(targetEvicted)
        _ = seedURI
    }

    // MARK: Refresh

    @Test("item 10: reloadAllVisiblePanes invalidates the visible directory and its ancestors")
    func reloadVisiblePanesInvalidatesAncestorSizes() async throws {
        try await primeCaches([tempURI, projectURI])
        #expect(await isCached(tempURI))
        #expect(await isCached(projectURI))

        workspace.reloadAllVisiblePanes()

        let ancestorEvicted = await waitForCacheEviction(tempURI)
        let projectEvicted = await waitForCacheEviction(projectURI)
        #expect(ancestorEvicted, "refresh must invalidate the visible pane's ancestors")
        #expect(projectEvicted)
    }

    // MARK: Transfer completion

    @Test("item 10: a completed move/drop transfer invalidates source, destination and ancestor caches")
    func transferCompletionInvalidatesAncestorSizes() async throws {
        let sourceURL = projectDir.appendingPathComponent("drop-me.txt")
        try Data("move-me".utf8).write(to: sourceURL)
        let sourceURI = FileURI.fileURL(sourceURL)
        try await primeCaches([tempURI, projectURI, destURI])
        #expect(await isCached(tempURI))

        let operation = workspace.handleDrop(sourceURIs: [sourceURI], into: destURI, optionPressed: false)
        #expect(operation == .move)

        let movedURL = destDir.appendingPathComponent("drop-me.txt")
        let moved = await waitForCondition(timeout: 4) {
            FileManager.default.fileExists(atPath: movedURL.path)
                && !FileManager.default.fileExists(atPath: sourceURL.path)
        }
        #expect(moved, "drop must move the file into the destination")
        // Moving a child between sibling folders changes project/dest mtimes but not `tempDir`'s.
        let ancestorEvicted = await waitForCacheEviction(tempURI)
        let sourceEvicted = await waitForCacheEviction(projectURI)
        let destEvicted = await waitForCacheEviction(destURI)
        #expect(ancestorEvicted, "transfer completion must invalidate ancestor folder sizes")
        #expect(sourceEvicted, "source directory cache must be invalidated")
        #expect(destEvicted, "destination directory cache must be invalidated")
    }
}

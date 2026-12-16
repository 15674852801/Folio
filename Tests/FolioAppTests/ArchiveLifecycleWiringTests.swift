import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R2-20 / R2-26 App Wiring
//
// Behavioral coverage for the app-level half of the lifecycle work:
//   * `WorkspaceViewModel.recordClosedTabs` releases materialized archive workspaces that are no
//     longer reachable from any open tab/pane/history entry, while keeping still-referenced ones;
//   * launch-time cleanup (`performStartupTemporaryCleanup`, called from `init` when
//     `scheduleBackgroundWork` is enabled) removes stale workspaces/working copies and keeps fresh
//     ones;
//   * every external-open path (openItem non-local, openInEditor non-local, command-palette editor)
//     opens an independent working copy and shows the same "已以临时副本打开（修改不会写回原压缩包）"
//     toast, while local-path editor opens keep their existing behavior and toast.
//
// No real apps/editors are launched: `workingCopyOpenHandler` replaces `NSWorkspace` /
// `ExternalToolsManager`, and `externalEditorsOverride` supplies the editor list. All work uses
// isolated temp directories and cleanup handlers, so the shared temp roots are never touched.

@Suite("Archive lifecycle app wiring (R2-20/R2-26)")
@MainActor
final class ArchiveLifecycleWiringTests {
    private let base: URL
    private let dirURI: FileURI

    init() throws {
        base = try makeUniqueTempDir("ArchiveLifecycleWiringTests")
        dirURI = FileURI.fileURL(base)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Helpers

    private func makeWorkspace(router: VFSRouter? = nil, initialURI: FileURI? = nil) -> WorkspaceViewModel {
        let resolvedRouter: VFSRouter
        if let router {
            resolvedRouter = router
        } else {
            let localRouter = VFSRouter(registerDefaults: false)
            localRouter.register(LocalFileProvider())
            resolvedRouter = localRouter
        }
        return WorkspaceViewModel(
            router: resolvedRouter,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: resolvedRouter),
            initialDirectoryURI: initialURI ?? dirURI,
            scheduleBackgroundWork: false
        )
    }

    private func makeLocalRouter() -> VFSRouter {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return router
    }

    private func makeArchiveRouter() -> VFSRouter {
        VFSRouter(registerDefaults: true)
    }

    @discardableResult
    private func makeZIP(
        named name: String,
        in directory: URL,
        fileName: String,
        content: String
    ) throws -> URL {
        let stage = try makeUniqueTempDir("ArchiveLifecycleWiringStage")
        defer { try? FileManager.default.removeItem(at: stage) }
        try Data(content.utf8).write(to: stage.appendingPathComponent(fileName))
        let zipURL = directory.appendingPathComponent(name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-q", "-r", zipURL.path, fileName]
        process.currentDirectoryURL = stage
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw NSError(domain: "ArchiveLifecycleWiringTests", code: Int(process.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "zip failed: \(output)"
            ])
        }
        return zipURL
    }

    private func archiveRoot(for zipURL: URL) -> FileURI {
        FileURI.archive(filePath: zipURL.path, innerPath: "")
    }

    private func archiveMember(
        named entryName: String,
        in zipURL: URL,
        router: VFSRouter
    ) async throws -> (root: FileURI, item: FileItem) {
        let root = archiveRoot(for: zipURL)
        let items = try await router.listAllItems(at: root)
        let item = try #require(items.first { $0.name == entryName })
        return (root, item)
    }

    private func readAll(_ stream: any FileReadStream) async throws -> Data {
        var data = Data()
        while true {
            let chunk = try await stream.read(maxLength: 64 * 1024)
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return data
    }

    /// `contentsOfDirectory` reports removed URLs with symlinked temp prefixes resolved
    /// (`/private/var/...`); normalize both sides before comparing paths.
    private func canonicalPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        return (parent as NSString).appendingPathComponent(url.lastPathComponent)
    }

    /// Removes the per-copy working directory (`FolioWorkingCopies/<uuid>`) captured by an opener
    /// and releases its session-active registration so the process-wide registry does not leak
    /// between tests.
    private func removeWorkingCopies(_ urls: [URL]) {
        let fm = FileManager.default
        for url in urls {
            ArchiveWorkingCopy.unregisterActiveWorkingCopy(url)
            let parent = url.deletingLastPathComponent()
            if parent.lastPathComponent != "FolioWorkingCopies" {
                try? fm.removeItem(at: parent)
            }
        }
    }

    // MARK: - Launch-time cleanup

    @Test("R2-20: launch-time cleanup removes stale workspaces/working copies and keeps fresh ones")
    func startupCleanupRemovesStaleAndKeepsFresh() throws {
        let fm = FileManager.default
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let workspacesRoot = base.appendingPathComponent("startup-workspaces", isDirectory: true)
        let copiesRoot = base.appendingPathComponent("startup-copies", isDirectory: true)
        try fm.createDirectory(at: workspacesRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: copiesRoot, withIntermediateDirectories: true)

        // Workspaces: one 48h-old stale, one 5min-old fresh (inside the 15min grace window).
        let staleWorkspace = workspacesRoot.appendingPathComponent("stale.zip")
        let freshWorkspace = workspacesRoot.appendingPathComponent("fresh.zip")
        for (url, age) in [(staleWorkspace, 48 * 3600.0), (freshWorkspace, 5 * 60.0)] {
            try Data("workspace".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }

        // Working copies: one 48h-old stale, one 5min-old fresh.
        func makeCopy(_ name: String, age: TimeInterval) throws -> URL {
            let dir = copiesRoot.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("document.txt")
            try Data("copy".utf8).write(to: file)
            let modified = now.addingTimeInterval(-age)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: dir.path)
            return dir
        }
        let staleCopy = try makeCopy("stale-copy", age: 48 * 3600)
        let freshCopy = try makeCopy("fresh-copy", age: 5 * 60)

        let result = WorkspaceViewModel.performStartupTemporaryCleanup(
            workspaceDirectory: workspacesRoot,
            workingCopiesDirectory: copiesRoot,
            now: now,
            workspaceMaxCount: 10,
            workspaceMaxAge: 24 * 3600,
            workspaceRecentGracePeriod: 3600,
            workingCopyMaxCount: 10,
            workingCopyMaxAge: 24 * 3600,
            workingCopyRecentGracePeriod: 3600
        )

        #expect(result.workspaces.map(canonicalPath) == [canonicalPath(staleWorkspace)])
        #expect(result.workingCopies.map(canonicalPath) == [canonicalPath(staleCopy)])
        #expect(!fm.fileExists(atPath: staleWorkspace.path), "expired workspace must be reclaimed at launch")
        #expect(fm.fileExists(atPath: freshWorkspace.path), "fresh workspace must survive launch cleanup")
        #expect(!fm.fileExists(atPath: staleCopy.path), "stale working copy must be reclaimed at launch")
        #expect(fm.fileExists(atPath: freshCopy.path), "fresh working copy must survive launch cleanup")
        #expect(fm.fileExists(atPath: freshCopy.appendingPathComponent("document.txt").path))
    }

    // MARK: - Tab-close workspace release

    @Test("R2-20: closing tabs releases workspace refs only when no live tab or back/forward history still references them")
    func tabCloseReleasesWorkspacesKeepingLiveRefs() async throws {
        let fm = FileManager.default
        let workspacesRoot = base.appendingPathComponent("tab-workspaces", isDirectory: true)
        try fm.createDirectory(at: workspacesRoot, withIntermediateDirectories: true)
        let wsA = try makeZIP(named: "a-\(UUID().uuidString.prefix(8)).zip", in: workspacesRoot, fileName: "a.txt", content: "A")
        let wsB = try makeZIP(named: "b-\(UUID().uuidString.prefix(8)).zip", in: workspacesRoot, fileName: "b.txt", content: "B")
        ArchiveBrowseTarget.registerActiveWorkspace(wsA)
        ArchiveBrowseTarget.registerActiveWorkspace(wsB)
        defer {
            ArchiveBrowseTarget.releaseActiveWorkspace(wsA)
            ArchiveBrowseTarget.releaseActiveWorkspace(wsB)
        }

        let workspace = makeWorkspace(router: makeArchiveRouter())
        var cleanupLiveSets: [Set<URL>] = []
        workspace.archiveWorkspaceCleanupHandler = { live in cleanupLiveSets.append(live) }

        // tabA shows wsA.
        workspace.openNewTab(uri: archiveRoot(for: wsA))
        let tabA = try #require(workspace.tabs.last)
        // tabB shows wsB, then navigates back to the local dir so wsB is only reachable via history.
        workspace.openNewTab(uri: archiveRoot(for: wsB))
        let tabB = try #require(workspace.tabs.last)
        tabB.leftPane.navigate(to: dirURI, recordHistory: true)
        // tabC also shows wsA, so closing tabA alone must keep wsA active.
        workspace.openNewTab(uri: archiveRoot(for: wsA))
        let tabC = try #require(workspace.tabs.last)

        #expect(workspace.liveArchiveWorkspaceURLs() == [wsA, wsB],
                "current locations and back/forward history must both count as live workspace refs")
        #expect(ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsA))
        #expect(ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsB))

        // Close tabA: wsA is still referenced by tabC, so it stays active.
        workspace.closeTab(id: tabA.id)
        #expect(ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsA), "wsA is still shown by tabC")
        #expect(ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsB), "wsB is still reachable via tabB history")
        #expect(workspace.liveArchiveWorkspaceURLs() == [wsA, wsB])
        #expect(cleanupLiveSets.last == [wsA, wsB], "cleanup must keep workspaces that are still live")

        // Close tabC: no live tab/history references wsA anymore, so it is released.
        workspace.closeTab(id: tabC.id)
        #expect(!ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsA), "wsA must be released once its last tab closes")
        #expect(ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsB), "wsB is kept alive by tabB's back stack")
        #expect(workspace.liveArchiveWorkspaceURLs() == [wsB])
        #expect(cleanupLiveSets.last == [wsB], "cleanup must not treat the closed tab's workspace as live")

        // Close tabB: wsB was only reachable through its history, so it is released too.
        workspace.closeTab(id: tabB.id)
        #expect(!ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsA))
        #expect(!ArchiveBrowseTarget.activeWorkspaceURLs.contains(wsB), "wsB must be released when its tab closes")
        #expect(workspace.liveArchiveWorkspaceURLs().isEmpty)
        #expect(cleanupLiveSets.last?.isEmpty == true)
        #expect(cleanupLiveSets.count == 3, "each tab close should trigger one opportunistic cleanup")
    }

    // MARK: - External-open working-copy toast

    @Test("R2-26: openItem on an archive member opens a working copy, shows the no-writeback toast, and never writes back")
    func openItemNonLocalShowsWorkingCopyToast() async throws {
        let fm = FileManager.default
        let router = makeArchiveRouter()
        let workspace = makeWorkspace(router: router)
        let zipURL = try makeZIP(
            named: "open-item-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "note.txt",
            content: "archived-note"
        )
        let (_, item) = try await archiveMember(named: "note.txt", in: zipURL, router: router)
        #expect(!item.isDirectory && !item.isArchive && item.uri.localFileURL == nil)

        var openedURLs: [URL] = []
        var openedEditorIDs: [String?] = []
        var cleanupCalls = 0
        defer { removeWorkingCopies(openedURLs) }
        workspace.workingCopyOpenHandler = { url, editor in
            openedURLs.append(url)
            openedEditorIDs.append(editor?.id)
            return true
        }
        workspace.workingCopyCleanupHandler = { _ in cleanupCalls += 1 }

        workspace.openItem(item)
        let completed = await waitForCondition {
            workspace.toastMessage == WorkspaceViewModel.workingCopyToast
                && openedURLs.count == 1
                && cleanupCalls >= 1
        }
        #expect(completed, "openItem must show the working-copy toast, got: \(workspace.toastMessage ?? "nil")")
        #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原压缩包）")
        #expect(openedEditorIDs == [nil], "openItem hands the copy to the system default application")
        #expect(cleanupCalls >= 1, "opening a working copy must trigger opportunistic cleanup")

        let workingURL = try #require(openedURLs.first)
        #expect(workingURL.path.contains("/FolioWorkingCopies/"))
        #expect(fm.fileExists(atPath: workingURL.path))
        #expect(try Data(contentsOf: workingURL) == Data("archived-note".utf8))

        // Editing the working copy must never write back to the archive entry.
        try Data("modified-in-working-copy".utf8).write(to: workingURL)
        let originalStream = try await router.openReadStream(at: item.uri)
        let originalBytes = try await readAll(originalStream)
        try await originalStream.close()
        #expect(originalBytes == Data("archived-note".utf8), "working-copy edits must never write back to the archive")
    }

    @Test("R2-26: openInEditor on an archive member shows the same working-copy toast and uses the chosen editor")
    func openInEditorNonLocalShowsWorkingCopyToast() async throws {
        let router = makeArchiveRouter()
        let workspace = makeWorkspace(router: router)
        let zipURL = try makeZIP(
            named: "open-editor-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "editor-note.txt",
            content: "editor-content"
        )
        let (_, item) = try await archiveMember(named: "editor-note.txt", in: zipURL, router: router)

        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        var openedURLs: [URL] = []
        var openedEditorIDs: [String?] = []
        var cleanupCalls = 0
        defer { removeWorkingCopies(openedURLs) }
        workspace.workingCopyOpenHandler = { url, editor in
            openedURLs.append(url)
            openedEditorIDs.append(editor?.id)
            return true
        }
        workspace.workingCopyCleanupHandler = { _ in cleanupCalls += 1 }

        workspace.openInEditor(items: [item], tool: nil)
        let completed = await waitForCondition {
            workspace.toastMessage == WorkspaceViewModel.workingCopyToast
                && openedURLs.count == 1
                && cleanupCalls >= 1
        }
        #expect(completed, "openInEditor must show the working-copy toast, got: \(workspace.toastMessage ?? "nil")")
        #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原压缩包）")
        #expect(openedEditorIDs == ["test-editor"])
        #expect(cleanupCalls >= 1)

        let workingURL = try #require(openedURLs.first)
        #expect(workingURL.path.contains("/FolioWorkingCopies/"))
        #expect(try Data(contentsOf: workingURL) == Data("editor-content".utf8))
        #expect(workspace.toastMessage?.contains("写回原压缩包") == true)
    }

    @Test("R2-26: openInEditor on a local file keeps the existing toast and opens the original path without a copy")
    func openInEditorLocalKeepsExistingBehavior() throws {
        let localFile = base.appendingPathComponent("local-note.txt")
        try Data("local-content".utf8).write(to: localFile)
        let localItem = FileItem(uri: FileURI.fileURL(localFile), name: "local-note.txt", kind: .regularFile)
        let workspace = makeWorkspace(router: makeLocalRouter())

        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        var openedURLs: [URL] = []
        var openedEditorIDs: [String?] = []
        workspace.workingCopyOpenHandler = { url, editor in
            openedURLs.append(url)
            openedEditorIDs.append(editor?.id)
            return true
        }

        workspace.openInEditor(items: [localItem], tool: nil)
        // Local targets are synchronous: no async working-copy preparation is involved.
        #expect(openedURLs.map(\.standardizedFileURL.path) == [localFile.standardizedFileURL.path])
        #expect(openedEditorIDs == ["test-editor"])
        #expect(workspace.toastMessage == "已在 TestEditor 中打开")
        #expect(workspace.toastMessage?.contains("临时副本") == false)
        #expect(!openedURLs[0].path.contains("/FolioWorkingCopies/"), "local files must not be copied")
    }

    @Test("R2-26: command-palette editor on an archive member uses a working copy and shows the no-writeback toast")
    func commandPaletteEditorShowsWorkingCopyToast() async throws {
        let router = makeArchiveRouter()
        let workspace = makeWorkspace(router: router)
        let zipURL = try makeZIP(
            named: "palette-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "palette-note.txt",
            content: "palette-content"
        )
        let root = archiveRoot(for: zipURL)

        workspace.activePane.navigate(to: root, recordHistory: true)
        let loaded = await waitForCondition { workspace.activePane.displayedItems.contains { $0.name == "palette-note.txt" } }
        #expect(loaded, "archive pane must finish loading before selecting a member")
        let item = try #require(workspace.activePane.displayedItems.first { $0.name == "palette-note.txt" })
        workspace.activePane.selectedURIs = [item.uri]
        #expect(workspace.activePane.primarySelectedItem?.uri == item.uri)

        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        var openedURLs: [URL] = []
        var openedEditorIDs: [String?] = []
        var cleanupCalls = 0
        defer { removeWorkingCopies(openedURLs) }
        workspace.workingCopyOpenHandler = { url, editor in
            openedURLs.append(url)
            openedEditorIDs.append(editor?.id)
            return true
        }
        workspace.workingCopyCleanupHandler = { _ in cleanupCalls += 1 }

        let commands = workspace.buildPaletteCommands()
        let editorCommand = try #require(commands.first { $0.id == "ext.ed.test-editor" })
        editorCommand.action()

        let completed = await waitForCondition {
            workspace.toastMessage == WorkspaceViewModel.workingCopyToast
                && openedURLs.count == 1
                && cleanupCalls >= 1
        }
        #expect(completed, "command palette must show the working-copy toast, got: \(workspace.toastMessage ?? "nil")")
        #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原压缩包）")
        #expect(openedEditorIDs == ["test-editor"])
        #expect(cleanupCalls >= 1)

        let workingURL = try #require(openedURLs.first)
        #expect(workingURL.path.contains("/FolioWorkingCopies/"))
        #expect(try Data(contentsOf: workingURL) == Data("palette-content".utf8))
    }

    // MARK: - Source wiring contract

    @Test("R2-20/R2-26 wiring: launch cleanup, shared toast constant and external-open paths are wired in WorkspaceViewModel")
    func sourceWiringContract() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/State/WorkspaceViewModel.swift"),
            encoding: .utf8
        )
        #expect(source.contains("public static let workingCopyToast = \"已以临时副本打开（修改不会写回原压缩包）\""))
        // R5-07: launch-time cleanup runs inside the scheduleBackgroundWork branch of init, but
        // must be dispatched to a detached utility task rather than executed synchronously on the
        // MainActor (which would scan directories and hash eviction candidates on the UI thread).
        #expect(!source.contains("_ = Self.performStartupTemporaryCleanup()"),
                "startup cleanup must not run synchronously in WorkspaceViewModel.init")
        #expect(source.contains("WorkspaceViewModel.performStartupTemporaryCleanup("),
                "init must dispatch the startup cleanup helper")
        #expect(source.contains("Task.detached(priority: .utility)"),
                "startup cleanup must run off the main thread in a detached utility task")
        #expect(source.contains("startupCleanupWorkingCopiesDirectory"),
                "init must expose instance-level startup cleanup directory injection")
        // openItem, openInEditor (success + partial failure) and the palette helper all use the
        // shared working-copy toast constant.
        let toastReferences = source.components(separatedBy: "Self.workingCopyToast").count - 1
        #expect(toastReferences >= 3, "expected shared working-copy toast at openItem/openInEditor/palette, found \(toastReferences)")
        // Tab close releases workspace refs and runs opportunistic cleanup.
        #expect(source.contains("releaseArchiveWorkspacesReferenced(by: removed, remainingTabs: remainingTabs)"))
        #expect(source.contains("cleanupArchiveWorkspacesOpportunistically("))
        // Local openItem path is unchanged (still hands the original local URL to the system).
        #expect(source.contains("if let localURL = item.uri.localFileURL {"))
        #expect(source.contains("NSWorkspace.shared.open(localURL)"))
        // R3-19: every external-open path registers the working copy before launch and unregisters
        // it again when the launch fails; opportunistic cleanup unions the active registry.
        let registerReferences = source.components(separatedBy: "ArchiveWorkingCopy.registerActiveWorkingCopy").count - 1
        #expect(registerReferences >= 3,
                "expected registration before launch at openItem/openInEditor/palette, found \(registerReferences)")
        let unregisterReferences = source.components(separatedBy: "ArchiveWorkingCopy.unregisterActiveWorkingCopy").count - 1
        #expect(unregisterReferences >= 3,
                "expected unregister-on-failure at openItem/openInEditor/palette, found \(unregisterReferences)")
        #expect(source.contains("liveURLs.union(ArchiveWorkingCopy.activeWorkingCopyURLs)"),
                "opportunistic cleanup must union explicit live URLs with the active registry")
        #expect(source.contains("workingCopyActiveURLs ?? ArchiveWorkingCopy.activeWorkingCopyURLs"),
                "startup cleanup must default to the active working-copy registry")
    }
}

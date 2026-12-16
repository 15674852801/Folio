import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R3-19 App Wiring
//
// Behavioral coverage for the app-level half of the working-copy protection work:
//   * `openItem`, `openInEditor` and the command-palette editor register each working copy in
//     `ArchiveWorkingCopy`'s active registry BEFORE handing it to the external app/editor, and
//     unregister it again when the launch fails;
//   * opportunistic cleanup receives `liveURLs ∪ activeWorkingCopyURLs`, so the handler observes
//     the active copy URL that was just opened;
//   * launch-time cleanup (`performStartupTemporaryCleanup`) defaults to the active registry (and
//     supports an explicit `workingCopyActiveURLs` override), preserving active copies while
//     still reclaiming stale unmodified ones.
//
// No real apps/editors are launched: `workingCopyOpenHandler` replaces `NSWorkspace` /
// `ExternalToolsManager`, and `externalEditorsOverride` supplies the editor list. Every test
// unregisters the working copies it opened (or clears its isolated temp root) so the process-wide
// registry does not leak between tests.

@Suite("R3 working-copy active registry app wiring (R3-19)", .serialized)
@MainActor
final class R3WorkingCopyWiringTests {
    private let base: URL
    private let dirURI: FileURI

    init() throws {
        base = try makeUniqueTempDir("R3WorkingCopyWiringTests")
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
        let stage = try makeUniqueTempDir("R3WorkingCopyWiringStage")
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
            throw NSError(domain: "R3WorkingCopyWiringTests", code: Int(process.terminationStatus), userInfo: [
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

    /// `contentsOfDirectory` reports removed URLs with symlinked temp prefixes resolved
    /// (`/private/var/...`); normalize both sides before comparing paths.
    private func canonicalPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        return (parent as NSString).appendingPathComponent(url.lastPathComponent)
    }

    /// Removes the per-copy working directory (`FolioWorkingCopies/<uuid>`) captured by an opener
    /// and releases its session-active registration so the process-wide registry does not leak.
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

    // MARK: - openItem

    @Test("R3-19: openItem registers the working copy before launch and cleanup observes it as active")
    func openItemRegistersBeforeLaunchAndCleanupObservesActiveCopy() async throws {
        let router = makeArchiveRouter()
        let workspace = makeWorkspace(router: router)
        let zipURL = try makeZIP(
            named: "r3-open-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "note.txt",
            content: "r3-archived-note"
        )
        let (_, item) = try await archiveMember(named: "note.txt", in: zipURL, router: router)

        var openedURLs: [URL] = []
        var registeredAtLaunch: [Bool] = []
        var cleanupSets: [Set<URL>] = []
        defer { removeWorkingCopies(openedURLs) }
        workspace.workingCopyOpenHandler = { url, editor in
            openedURLs.append(url)
            registeredAtLaunch.append(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(url))
            #expect(editor == nil, "openItem hands the copy to the system default application")
            return true
        }
        workspace.workingCopyCleanupHandler = { cleanupSets.append($0) }

        workspace.openItem(item)
        let completed = await waitForCondition {
            openedURLs.count == 1
                && cleanupSets.count >= 1
                && workspace.toastMessage == WorkspaceViewModel.workingCopyToast
        }
        #expect(completed, "openItem must open, toast and run cleanup, got: \(workspace.toastMessage ?? "nil")")
        #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原压缩包）")

        let workingURL = try #require(openedURLs.first)
        #expect(registeredAtLaunch == [true], "the copy must be registered active BEFORE launchExternally")
        #expect(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(workingURL),
                "the opened copy stays active for the rest of the session")

        let cleanupSet = try #require(cleanupSets.last)
        #expect(cleanupSet.contains(workingURL),
                "opportunistic cleanup handler must receive liveURLs ∪ activeWorkingCopyURLs, got: \(cleanupSet)")
    }

    @Test("R3-19: a failed launch in openItem unregisters the working copy so it is not kept active")
    func openItemLaunchFailureUnregistersActiveCopy() async throws {
        let router = makeArchiveRouter()
        let workspace = makeWorkspace(router: router)
        let zipURL = try makeZIP(
            named: "r3-open-fail-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "note.txt",
            content: "r3-archived-note"
        )
        let (_, item) = try await archiveMember(named: "note.txt", in: zipURL, router: router)

        var openedURLs: [URL] = []
        var registeredAtLaunch: [Bool] = []
        var cleanupSets: [Set<URL>] = []
        defer { removeWorkingCopies(openedURLs) }
        workspace.workingCopyOpenHandler = { url, _ in
            openedURLs.append(url)
            registeredAtLaunch.append(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(url))
            return false
        }
        workspace.workingCopyCleanupHandler = { cleanupSets.append($0) }

        workspace.openItem(item)
        let completed = await waitForCondition {
            guard openedURLs.count == 1, !cleanupSets.isEmpty else { return false }
            return !ArchiveWorkingCopy.activeWorkingCopyURLs.contains(openedURLs[0])
                && workspace.toastMessage == "无法打开文件：未找到可打开该文件的应用"
        }
        #expect(completed, "failed launch must toast, clean up and unregister, got: \(workspace.toastMessage ?? "nil")")
        #expect(registeredAtLaunch == [true], "registration still happens before the launch attempt")

        let workingURL = try #require(openedURLs.first)
        #expect(!ArchiveWorkingCopy.activeWorkingCopyURLs.contains(workingURL),
                "a failed launch must unregister the copy so cleanup can reclaim it")
        let cleanupSet = try #require(cleanupSets.last)
        #expect(!cleanupSet.contains(workingURL),
                "the failed copy must not be passed to cleanup as active")
    }

    // MARK: - openInEditor

    @Test("R3-19: openInEditor registers each copy before launch and unregisters only failed launches")
    func openInEditorRegistersCopiesAndUnregistersFailedLaunch() async throws {
        let router = makeArchiveRouter()
        let workspace = makeWorkspace(router: router)
        let zipA = try makeZIP(
            named: "r3-editor-a-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "a.txt",
            content: "editor-a-content"
        )
        let zipB = try makeZIP(
            named: "r3-editor-b-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "b.txt",
            content: "editor-b-content"
        )
        let (_, itemA) = try await archiveMember(named: "a.txt", in: zipA, router: router)
        let (_, itemB) = try await archiveMember(named: "b.txt", in: zipB, router: router)

        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        var openedURLs: [URL] = []
        var registeredAtLaunch: [Bool] = []
        var cleanupSets: [Set<URL>] = []
        defer { removeWorkingCopies(openedURLs) }
        workspace.workingCopyOpenHandler = { url, editor in
            openedURLs.append(url)
            registeredAtLaunch.append(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(url))
            #expect(editor?.id == "test-editor")
            // a.txt opens successfully; b.txt fails to launch.
            return url.lastPathComponent == "a.txt"
        }
        workspace.workingCopyCleanupHandler = { cleanupSets.append($0) }

        workspace.openInEditor(items: [itemA, itemB], tool: nil)
        let completed = await waitForCondition {
            guard openedURLs.count == 2, !cleanupSets.isEmpty else { return false }
            return workspace.toastMessage?.contains("无法在 TestEditor 中打开") == true
        }
        #expect(completed, "openInEditor must report the partial failure, got: \(workspace.toastMessage ?? "nil")")
        #expect(registeredAtLaunch == [true, true], "each copy must be registered active before its launch attempt")

        let openedA = try #require(openedURLs.first { $0.lastPathComponent == "a.txt" })
        let openedB = try #require(openedURLs.first { $0.lastPathComponent == "b.txt" })
        #expect(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(openedA),
                "the successfully launched copy stays active")
        #expect(!ArchiveWorkingCopy.activeWorkingCopyURLs.contains(openedB),
                "the failed copy must be unregistered")

        let cleanupSet = try #require(cleanupSets.last)
        #expect(cleanupSet.contains(openedA), "active opened copy must be passed to cleanup")
        #expect(!cleanupSet.contains(openedB), "failed copy must not be passed to cleanup as active")
    }

    // MARK: - Command palette

    @Test("R3-19: the command-palette editor registers the working copy before launch and cleanup observes it")
    func commandPaletteRegistersBeforeLaunchAndCleanupObservesActiveCopy() async throws {
        let router = makeArchiveRouter()
        let workspace = makeWorkspace(router: router)
        let zipURL = try makeZIP(
            named: "r3-palette-\(UUID().uuidString.prefix(8)).zip",
            in: base,
            fileName: "palette-note.txt",
            content: "r3-palette-content"
        )
        let root = archiveRoot(for: zipURL)

        workspace.activePane.navigate(to: root, recordHistory: true)
        let loaded = await waitForCondition {
            workspace.activePane.displayedItems.contains { $0.name == "palette-note.txt" }
        }
        #expect(loaded, "archive pane must finish loading before selecting a member")
        let item = try #require(workspace.activePane.displayedItems.first { $0.name == "palette-note.txt" })
        workspace.activePane.selectedURIs = [item.uri]
        #expect(workspace.activePane.primarySelectedItem?.uri == item.uri)

        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        var openedURLs: [URL] = []
        var registeredAtLaunch: [Bool] = []
        var cleanupSets: [Set<URL>] = []
        defer { removeWorkingCopies(openedURLs) }
        workspace.workingCopyOpenHandler = { url, editor in
            openedURLs.append(url)
            registeredAtLaunch.append(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(url))
            #expect(editor?.id == "test-editor")
            return true
        }
        workspace.workingCopyCleanupHandler = { cleanupSets.append($0) }

        let commands = workspace.buildPaletteCommands()
        let editorCommand = try #require(commands.first { $0.id == "ext.ed.test-editor" })
        editorCommand.action()

        let completed = await waitForCondition {
            openedURLs.count == 1
                && cleanupSets.count >= 1
                && workspace.toastMessage == WorkspaceViewModel.workingCopyToast
        }
        #expect(completed, "command palette must open, toast and clean up, got: \(workspace.toastMessage ?? "nil")")

        let workingURL = try #require(openedURLs.first)
        #expect(registeredAtLaunch == [true], "palette editor path must register before launchExternally")
        #expect(ArchiveWorkingCopy.activeWorkingCopyURLs.contains(workingURL))
        let cleanupSet = try #require(cleanupSets.last)
        #expect(cleanupSet.contains(workingURL),
                "palette-driven cleanup must observe the active copy URL, got: \(cleanupSet)")
    }

    // MARK: - Startup cleanup

    @Test("R3-19: launch cleanup preserves registered active copies and honors injected active URLs")
    func startupCleanupPreservesActiveWorkingCopies() throws {
        let fm = FileManager.default
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        func makeCopy(_ name: String, in root: URL, age: TimeInterval) throws -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("document.txt")
            try Data("copy-\(name)".utf8).write(to: file)
            let modified = now.addingTimeInterval(-age)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
            try fm.setAttributes([.modificationDate: modified], ofItemAtPath: dir.path)
            return dir
        }

        // Phase 1: default (no override) — the active registry protects the registered copy.
        let root1 = base.appendingPathComponent("r3-startup-copies-registry", isDirectory: true)
        try fm.createDirectory(at: root1, withIntermediateDirectories: true)
        let registeredActive = try makeCopy("registered-active", in: root1, age: 48 * 3600)
        let staleUnmodified = try makeCopy("stale-unmodified", in: root1, age: 48 * 3600)
        let unregisteredOld = try makeCopy("unregistered-old", in: root1, age: 48 * 3600)
        let fresh = try makeCopy("fresh", in: root1, age: 5 * 60)

        let registeredFile = registeredActive.appendingPathComponent("document.txt")
        ArchiveWorkingCopy.registerActiveWorkingCopy(registeredFile)
        defer { ArchiveWorkingCopy.unregisterActiveWorkingCopy(registeredFile) }

        let firstResult = WorkspaceViewModel.performStartupTemporaryCleanup(
            workspaceDirectory: base.appendingPathComponent("r3-startup-workspaces-missing", isDirectory: true),
            workingCopiesDirectory: root1,
            now: now,
            workspaceMaxCount: 10,
            workspaceMaxAge: 24 * 3600,
            workspaceRecentGracePeriod: 3600,
            workingCopyMaxCount: 10,
            workingCopyMaxAge: 24 * 3600,
            workingCopyRecentGracePeriod: 3600
        )
        #expect(firstResult.workspaces.isEmpty)
        #expect(Set(firstResult.workingCopies.map(canonicalPath)) == Set([staleUnmodified, unregisteredOld].map(canonicalPath)),
                "stale unmodified copies are reclaimed, got: \(firstResult.workingCopies)")
        #expect(fm.fileExists(atPath: registeredActive.path),
                "a copy registered active in this session must survive launch cleanup")
        #expect(fm.fileExists(atPath: fresh.path), "a fresh copy must survive launch cleanup")
        #expect(!fm.fileExists(atPath: staleUnmodified.path), "stale unmodified copy must be reclaimed")
        #expect(!fm.fileExists(atPath: unregisteredOld.path), "unregistered old copy must be reclaimed")

        // Phase 2: explicit injectable active URLs override the registry default (this copy is not
        // registered anywhere).
        let root2 = base.appendingPathComponent("r3-startup-copies-injected", isDirectory: true)
        try fm.createDirectory(at: root2, withIntermediateDirectories: true)
        let injectedActive = try makeCopy("injected-active", in: root2, age: 48 * 3600)
        let stale2 = try makeCopy("stale", in: root2, age: 48 * 3600)
        let injectedFile = injectedActive.appendingPathComponent("document.txt")
        #expect(!ArchiveWorkingCopy.activeWorkingCopyURLs.contains(injectedFile))

        let secondResult = WorkspaceViewModel.performStartupTemporaryCleanup(
            workspaceDirectory: base.appendingPathComponent("r3-startup-workspaces-missing", isDirectory: true),
            workingCopiesDirectory: root2,
            now: now,
            workspaceMaxCount: 10,
            workspaceMaxAge: 24 * 3600,
            workspaceRecentGracePeriod: 3600,
            workingCopyMaxCount: 10,
            workingCopyMaxAge: 24 * 3600,
            workingCopyRecentGracePeriod: 3600,
            workingCopyActiveURLs: [injectedFile]
        )
        #expect(secondResult.workspaces.isEmpty)
        #expect(Set(secondResult.workingCopies.map(canonicalPath)) == Set([canonicalPath(stale2)]),
                "only the stale copy should be reclaimed, got: \(secondResult.workingCopies)")
        #expect(fm.fileExists(atPath: injectedActive.path),
                "injected active URL must protect its working copy during launch cleanup")
        #expect(!fm.fileExists(atPath: stale2.path))
    }
}

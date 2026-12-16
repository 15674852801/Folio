import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R3-17 archive task ownership + navigation-history workspace release
//
// 1) Reopening the same archive source while an older materialization is still in flight used to
//    let the older task's success/error return clear the *new* task's targets/loading state and
//    release the wrong workspace. Each materialization now carries a unique task ID; a non-owner
//    task only releases its own materialized workspace and returns silently.
// 2) Discarding archive URIs from navigation history (forward-stack clear on a new navigation or
//    back-stack trim beyond 100 entries) now notifies the workspace, which releases the archive
//    workspace only when no live tab/pane current URI or history stack still references it.

@Suite("R3-17 archive task ownership & history release")
@MainActor
final class R3ArchiveOwnershipAndHistoryTests {
    // MARK: Indexed materialization gate

    /// Test seam that suspends each materialization call (`call` index per source URI) until the
    /// test completes it, so old/new tasks for the same source can be interleaved deterministically.
    @MainActor
    private final class IndexedArchiveMaterializationGate {
        private var nextCall: [FileURI: Int] = [:]
        private var waiters: [FileURI: [Int: CheckedContinuation<URL, Error>]] = [:]

        func materialize(_ uri: FileURI) async throws -> URL {
            let call: Int = {
                let current = nextCall[uri] ?? 0
                nextCall[uri] = current + 1
                return current
            }()
            return try await withCheckedThrowingContinuation { continuation in
                waiters[uri, default: [:]][call] = continuation
            }
        }

        func startCount(_ uri: FileURI) -> Int { nextCall[uri] ?? 0 }
        func pendingCount(_ uri: FileURI) -> Int { waiters[uri]?.count ?? 0 }

        func complete(_ uri: FileURI, call: Int, with result: Result<URL, Error>) {
            guard let continuation = waiters[uri]?[call] else { return }
            waiters[uri]?[call] = nil
            continuation.resume(with: result)
        }
    }

    // MARK: Fixtures

    private let base: URL
    private let dirA: URL
    private let dirB: URL
    private let dirAURI: FileURI
    private let dirBURI: FileURI
    private let materializedOldA: URL
    private let materializedA: URL
    private let rootOldA: FileURI
    private let rootA: FileURI
    private let sourceA: FileURI
    private let itemA: FileItem

    init() throws {
        let base = try makeUniqueTempDir("R3ArchiveOwnershipTests")
        let dirA = base.appendingPathComponent("dirA", isDirectory: true)
        let dirB = base.appendingPathComponent("dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: dirB.appendingPathComponent("b.txt"))

        let materializedOldA = base.appendingPathComponent("mat-a-old.zip")
        let materializedA = base.appendingPathComponent("mat-a-new.zip")
        let sourceA = FileURI.remote(scheme: .sftp, host: "archive-host", path: "/archives/a.zip")
        let itemA = FileItem(uri: sourceA, name: "a.zip", kind: .archive, size: 1024)

        self.base = base
        self.dirA = dirA
        self.dirB = dirB
        self.dirAURI = FileURI.fileURL(dirA)
        self.dirBURI = FileURI.fileURL(dirB)
        self.materializedOldA = materializedOldA
        self.materializedA = materializedA
        self.rootOldA = ArchiveBrowseTarget.archiveRootURI(forMaterializedArchive: materializedOldA)
        self.rootA = ArchiveBrowseTarget.archiveRootURI(forMaterializedArchive: materializedA)
        self.sourceA = sourceA
        self.itemA = itemA
    }

    deinit {
        ArchiveBrowseTarget.releaseActiveWorkspace(materializedOldA)
        ArchiveBrowseTarget.releaseActiveWorkspace(materializedA)
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Helpers

    private func makeWorkspace(gate: IndexedArchiveMaterializationGate) -> WorkspaceViewModel {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(ArchiveFileProvider())
        router.register(AppTestMockProvider(scheme: .s3))
        let workspace = WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirAURI,
            scheduleBackgroundWork: false
        )
        workspace.archiveMaterializationHandler = { uri in
            let url = try await gate.materialize(uri)
            // Mimic `ArchiveBrowseTarget.materializeArchiveForBrowsing`, which registers the
            // destination as active before returning; a superseded task must release it.
            ArchiveBrowseTarget.registerActiveWorkspace(url)
            return url
        }
        return workspace
    }

    @discardableResult
    private func navigateAndWait(_ pane: PaneViewModel, to url: URL, count: Int) async -> Bool {
        let uri = FileURI.fileURL(url)
        pane.navigate(to: uri, recordHistory: true)
        return await waitForCondition(timeout: 3) {
            pane.currentURI == uri && pane.displayedItems.count == count && !pane.isLoading
        }
    }

    private func isActiveWorkspace(_ url: URL) -> Bool {
        let targetPath = (url.path as NSString).standardizingPath
        return ArchiveBrowseTarget.activeWorkspaceURLs.contains {
            ($0.path as NSString).standardizingPath == targetPath
        }
    }

    private func waitForArchiveIdle(_ workspace: WorkspaceViewModel, source: FileURI, timeout: TimeInterval = 3) async -> Bool {
        await waitForCondition(timeout: timeout) {
            !workspace.isLoadingArchive.contains(source)
        }
    }

    /// Sets up: tab1 requests archive A (call 0); tab1 closes; tab2 reopens the same source (call 1).
    /// Both materializations are suspended in the gate when this returns.
    private func startReopenedArchiveScenario(
        workspace: WorkspaceViewModel,
        gate: IndexedArchiveMaterializationGate
    ) async -> (tab1ID: UUID, target1: PaneViewModel, tab2ID: UUID, target2: PaneViewModel)? {
        workspace.openNewTab(uri: dirBURI)
        let tab1ID = workspace.activeTabID
        let target1 = workspace.activePane
        workspace.browseArchive(itemA, in: target1)
        let firstPending = await waitForCondition(timeout: 2) {
            gate.pendingCount(self.sourceA) == 1
        }
        guard firstPending else {
            Issue.record("first archive materialization did not start")
            return nil
        }

        workspace.closeTab(id: tab1ID)
        guard target1.isDetached else {
            Issue.record("closing tab1 must tear down its pane")
            return nil
        }
        workspace.openNewTab(uri: dirBURI)
        let tab2ID = workspace.activeTabID
        let target2 = workspace.activePane
        workspace.browseArchive(itemA, in: target2)
        let secondPending = await waitForCondition(timeout: 2) {
            gate.pendingCount(self.sourceA) == 2
        }
        guard secondPending else {
            Issue.record("reopened archive materialization did not start while the old task was suspended")
            return nil
        }
        return (tab1ID, target1, tab2ID, target2)
    }

    // MARK: (a) Superseded task returns

    @Test("R3-17: old task success after close+reopen releases only its own workspace and never clears the new task")
    func supersededTaskSuccessDoesNotClearNewTask() async throws {
        let gate = IndexedArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        guard let scenario = await startReopenedArchiveScenario(workspace: workspace, gate: gate) else { return }

        // The old (cancelled) task returns success first.
        gate.complete(sourceA, call: 0, with: .success(materializedOldA))
        let oldReleased = await waitForCondition(timeout: 2) { !self.isActiveWorkspace(self.materializedOldA) }
        #expect(oldReleased, "superseded task must release its own materialized workspace")
        #expect(workspace.isLoadingArchive.contains(sourceA), "old completion must not clear the new task's loading state")
        #expect(scenario.target1.currentURI == dirBURI)
        #expect(scenario.target2.currentURI == dirBURI, "old completion must not navigate the new tab")
        #expect(workspace.toastMessage?.contains("已以虚拟目录直读") != true, "old completion must not show a success toast")
        #expect(gate.startCount(sourceA) == 2, "old completion must not remove the new task record")

        // The new task completes and navigates normally.
        gate.complete(sourceA, call: 1, with: .success(materializedA))
        let navigated = await waitForCondition(timeout: 3) { scenario.target2.currentURI == self.rootA }
        #expect(navigated, "reopened task must still navigate after the old task's late success")
        #expect(workspace.toastMessage == "已以虚拟目录直读压缩包「a.zip」")
        #expect(isActiveWorkspace(materializedA))
        #expect(!isActiveWorkspace(materializedOldA))
        let idle = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idle)
        #expect(scenario.target1.currentURI == dirBURI)
        #expect(scenario.target2.currentURI == rootA)
    }

    @Test("R3-17: old task failure after close+reopen stays silent and leaves the new task intact")
    func supersededTaskFailureStaysSilent() async throws {
        let gate = IndexedArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        guard let scenario = await startReopenedArchiveScenario(workspace: workspace, gate: gate) else { return }

        // The old (cancelled) task fails after the new task has started.
        gate.complete(sourceA, call: 0, with: .failure(VFSError.ioError("old materialization failed")))
        try? await Task.sleep(nanoseconds: 150_000_000)

        #expect(workspace.isLoadingArchive.contains(sourceA), "old failure must not clear the new task's loading state")
        #expect(workspace.toastMessage?.contains("无法打开压缩包") != true, "superseded task failure must not show an error toast")
        #expect(scenario.target2.currentURI == dirBURI, "old failure must not navigate the new tab")
        #expect(gate.startCount(sourceA) == 2)

        // The new task still succeeds and navigates.
        gate.complete(sourceA, call: 1, with: .success(materializedA))
        let navigated = await waitForCondition(timeout: 3) { scenario.target2.currentURI == self.rootA }
        #expect(navigated, "new task must complete and navigate after the old task's late failure")
        #expect(workspace.toastMessage == "已以虚拟目录直读压缩包「a.zip」")
        #expect(isActiveWorkspace(materializedA))
        let idle = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idle)
        #expect(scenario.target1.currentURI == dirBURI)
    }

    // MARK: (b) Forward-stack clear releases archive workspace

    @Test("R3-17: navigating to a new directory clears forward history and releases the unreferenced archive workspace")
    func clearingForwardStackReleasesArchiveWorkspace() async throws {
        let gate = IndexedArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let pane = workspace.activePane

        workspace.browseArchive(itemA)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)
        gate.complete(sourceA, call: 0, with: .success(materializedA))
        let opened = await waitForCondition(timeout: 3) {
            pane.currentURI == self.rootA && self.isActiveWorkspace(self.materializedA)
        }
        #expect(opened)

        // Back to dirA: the archive URI now lives only in forwardStack, so it stays active.
        pane.goBack()
        let backAtA = await waitForCondition(timeout: 3) {
            pane.currentURI == self.dirAURI && !pane.isLoading
        }
        #expect(backAtA)
        #expect(pane.forwardStack.contains(rootA))
        #expect(isActiveWorkspace(materializedA), "archive reachable through forward history must stay active")

        // Navigating to a new directory clears forwardStack: the archive URI is discarded and the
        // workspace is no longer referenced anywhere, so its active reference is released.
        let moved = await navigateAndWait(pane, to: dirB, count: 1)
        #expect(moved)
        #expect(!pane.forwardStack.contains(rootA))
        let released = await waitForCondition(timeout: 2) { !self.isActiveWorkspace(self.materializedA) }
        #expect(released, "clearing forward history must release the archive workspace when no tab references it")
    }

    // MARK: (c) Back-stack trim beyond 100

    @Test("R3-17: trimming the back stack beyond 100 entries releases the dropped archive workspace")
    func backStackTrimReleasesArchiveWorkspace() async throws {
        let gate = IndexedArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let pane = workspace.activePane

        workspace.browseArchive(itemA)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)
        gate.complete(sourceA, call: 0, with: .success(materializedA))
        let opened = await waitForCondition(timeout: 3) {
            pane.currentURI == self.rootA && self.isActiveWorkspace(self.materializedA)
        }
        #expect(opened)

        // dirB puts rootA into the back stack behind the current directory.
        let moved = await navigateAndWait(pane, to: dirB, count: 1)
        #expect(moved)
        #expect(pane.backStack.contains(rootA))

        // Push 100 more directories: the back stack overflows its 100-entry cap, and rootA is dropped.
        for index in 0..<100 {
            let remoteURI = FileURI.remote(scheme: .s3, host: "history", path: "/d/\(index)")
            pane.navigate(to: remoteURI, recordHistory: true)
        }
        #expect(pane.backStack.count == 100)
        #expect(!pane.backStack.contains(rootA), "the archive URI must be trimmed once the back stack exceeds 100")
        let released = await waitForCondition(timeout: 2) { !self.isActiveWorkspace(self.materializedA) }
        #expect(released, "trimming an archive URI from history must release its workspace when unreferenced")
        #expect(!workspace.isLoadingArchive.contains(sourceA))
    }

    // MARK: (d) Another tab keeps it active

    @Test("R3-17: another tab referencing the archive keeps its workspace active until that tab closes")
    func otherTabReferenceKeepsArchiveWorkspaceActive() async throws {
        let gate = IndexedArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let tab1ID = workspace.activeTabID
        let pane1 = workspace.activePane

        workspace.browseArchive(itemA)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)
        gate.complete(sourceA, call: 0, with: .success(materializedA))
        let opened = await waitForCondition(timeout: 3) {
            pane1.currentURI == self.rootA && self.isActiveWorkspace(self.materializedA)
        }
        #expect(opened)

        // Tab 2 also references the same materialized archive root.
        workspace.openNewTab(uri: rootA)
        let tab2ID = workspace.activeTabID
        let pane2 = workspace.activePane
        let tab2Opened = await waitForCondition(timeout: 3) { pane2.currentURI == self.rootA }
        #expect(tab2Opened)

        // Back on tab 1, trim rootA from its history.
        workspace.switchToTab(id: tab1ID)
        #expect(workspace.activePane.id == pane1.id)
        let moved = await navigateAndWait(pane1, to: dirB, count: 1)
        #expect(moved)
        for index in 0..<100 {
            let remoteURI = FileURI.remote(scheme: .s3, host: "history", path: "/other/\(index)")
            pane1.navigate(to: remoteURI, recordHistory: true)
        }
        #expect(!pane1.backStack.contains(rootA))
        #expect(
            isActiveWorkspace(materializedA),
            "tab 2 still references the archive, so trimming tab 1's history must not release it"
        )

        // Closing the last referencing tab releases the workspace (existing tab-close release logic).
        workspace.closeTab(id: tab2ID)
        let released = await waitForCondition(timeout: 2) { !self.isActiveWorkspace(self.materializedA) }
        #expect(released, "closing the last tab referencing the archive must release its workspace")
        _ = rootOldA
    }
}

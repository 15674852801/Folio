import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R2-17 archive async navigation validation
//
// Remote / nested archive browsing streams the archive to a local workspace and then navigates the
// requesting pane(s). That completion used to navigate every recorded pane unconditionally, even
// if the user had navigated away, closed the tab, or opened a newer archive. Completion now checks
// per-pane liveness, the recorded navigation epoch, and a per-pane request token; stale-only
// completions skip silently and release the unused materialized workspace.

@Suite("R2-17 archive async navigation validation")
@MainActor
final class R2ArchiveNavigationTests {
    // MARK: Injectable materialization gate

    /// Test-only materialization seam: each `browseArchive` request suspends here until the test
    /// completes it, letting tests deterministically interleave navigation/tab-close/re-click.
    @MainActor
    private final class ArchiveMaterializationGate {
        private var waiters: [FileURI: [CheckedContinuation<URL, Error>]] = [:]
        private var started: [FileURI] = []
        private var earlyResults: [FileURI: Result<URL, Error>] = [:]

        func materialize(_ uri: FileURI) async throws -> URL {
            started.append(uri)
            if let early = earlyResults.removeValue(forKey: uri) {
                return try early.get()
            }
            return try await withCheckedThrowingContinuation { continuation in
                waiters[uri, default: []].append(continuation)
            }
        }

        func complete(_ uri: FileURI, with result: Result<URL, Error>) {
            if var pending = waiters.removeValue(forKey: uri), !pending.isEmpty {
                let continuation = pending.removeFirst()
                if !pending.isEmpty {
                    waiters[uri] = pending
                }
                continuation.resume(with: result)
            } else {
                earlyResults[uri] = result
            }
        }

        func pendingCount(_ uri: FileURI) -> Int { waiters[uri]?.count ?? 0 }
        func startCount(_ uri: FileURI) -> Int { started.filter { $0 == uri }.count }
    }

    // MARK: Fixtures

    private let base: URL
    private let dirA: URL
    private let dirB: URL
    private let dirAURI: FileURI
    private let dirBURI: FileURI
    private let materializedA: URL
    private let materializedC: URL
    private let rootA: FileURI
    private let rootC: FileURI
    private let localArchiveURL: URL
    private let localArchiveRoot: FileURI
    private let sourceA: FileURI
    private let sourceC: FileURI
    private let itemA: FileItem
    private let itemC: FileItem
    private let localArchiveItem: FileItem

    init() throws {
        let base = try makeUniqueTempDir("R2ArchiveNavigationTests")
        let dirA = base.appendingPathComponent("dirA", isDirectory: true)
        let dirB = base.appendingPathComponent("dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: dirA.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: dirB.appendingPathComponent("b.txt"))

        let localArchiveURL = base.appendingPathComponent("localB.zip")
        try Data("PK\u{05}\u{06}not-a-real-zip".utf8).write(to: localArchiveURL)
        let materializedA = base.appendingPathComponent("mat-a.zip")
        let materializedC = base.appendingPathComponent("mat-c.zip")

        let sourceA = FileURI.remote(scheme: .sftp, host: "archive-host", path: "/archives/a.zip")
        let sourceC = FileURI.remote(scheme: .sftp, host: "archive-host", path: "/archives/c.zip")
        let itemA = FileItem(uri: sourceA, name: "a.zip", kind: .archive, size: 1024)
        let itemC = FileItem(uri: sourceC, name: "c.zip", kind: .archive, size: 1024)
        let localArchiveItem = FileItem(
            uri: FileURI.fileURL(localArchiveURL),
            name: "localB.zip",
            kind: .archive,
            size: 21
        )

        self.base = base
        self.dirA = dirA
        self.dirB = dirB
        self.dirAURI = FileURI.fileURL(dirA)
        self.dirBURI = FileURI.fileURL(dirB)
        self.materializedA = materializedA
        self.materializedC = materializedC
        self.rootA = ArchiveBrowseTarget.archiveRootURI(forMaterializedArchive: materializedA)
        self.rootC = ArchiveBrowseTarget.archiveRootURI(forMaterializedArchive: materializedC)
        self.localArchiveURL = localArchiveURL
        self.localArchiveRoot = ArchiveBrowseTarget.archiveRootURI(forMaterializedArchive: localArchiveURL)
        self.sourceA = sourceA
        self.sourceC = sourceC
        self.itemA = itemA
        self.itemC = itemC
        self.localArchiveItem = localArchiveItem
    }

    deinit {
        ArchiveBrowseTarget.releaseActiveWorkspace(materializedA)
        ArchiveBrowseTarget.releaseActiveWorkspace(materializedC)
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Helpers

    private func makeWorkspace(gate: ArchiveMaterializationGate) -> WorkspaceViewModel {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(ArchiveFileProvider())
        let workspace = WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirAURI,
            scheduleBackgroundWork: false
        )
        workspace.archiveMaterializationHandler = { uri in
            try await gate.materialize(uri)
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

    private func waitForArchiveIdle(_ workspace: WorkspaceViewModel, source: FileURI, timeout: TimeInterval = 3) async -> Bool {
        await waitForCondition(timeout: timeout) {
            !workspace.isLoadingArchive.contains(source)
        }
    }

    private func isActiveWorkspace(_ url: URL) -> Bool {
        let targetPath = (url.path as NSString).standardizingPath
        return ArchiveBrowseTarget.activeWorkspaceURLs.contains {
            ($0.path as NSString).standardizingPath == targetPath
        }
    }

    // MARK: Scenarios

    @Test("R2-17: navigating away during materialization skips the stale archive and releases its workspace")
    func navigateAwayDuringMaterializationSkipsStalePane() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let pane = workspace.activePane

        workspace.browseArchive(itemA)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)
        #expect(workspace.isLoadingArchive.contains(sourceA))

        let movedToB = await navigateAndWait(pane, to: dirB, count: 1)
        #expect(movedToB)

        gate.complete(sourceA, with: .success(materializedA))
        let idle = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idle)
        let released = await waitForCondition(timeout: 2) { !self.isActiveWorkspace(self.materializedA) }
        #expect(released, "stale-only completion must release the unused materialized workspace")

        #expect(pane.currentURI == dirBURI, "stale completion must never navigate the pane away")
        #expect(pane.displayedItems.count == 1)
        #expect(workspace.toastMessage?.contains("已以虚拟目录直读") != true, "no success toast for stale-only completion")
        #expect(gate.startCount(sourceA) == 1)
    }

    @Test("R2-17: opening a fast local archive after a slow remote archive keeps the local archive")
    func fastLocalArchiveSupersedesSlowRemoteArchive() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let pane = workspace.activePane

        workspace.browseArchive(itemA)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)

        workspace.browseArchive(localArchiveItem)
        let atLocal = await waitForCondition(timeout: 3) { pane.currentURI == self.localArchiveRoot }
        #expect(atLocal)
        #expect(workspace.toastMessage == "已以虚拟目录直读压缩包「localB.zip」")
        #expect(pane.navigationEpoch > 0)

        gate.complete(sourceA, with: .success(materializedA))
        let idle = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idle)
        let released = await waitForCondition(timeout: 2) { !self.isActiveWorkspace(self.materializedA) }
        #expect(released)

        #expect(pane.currentURI == localArchiveRoot, "slow remote archive must not overwrite the fast local archive")
        #expect(
            workspace.toastMessage == "已以虚拟目录直读压缩包「localB.zip」",
            "stale completion must not replace the local archive's toast"
        )
    }

    @Test("R2-17: re-clicking the in-flight archive after navigating away refreshes the expectation and navigates when ready")
    func reclickAfterNavigatingAwayRefreshesExpectation() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let pane = workspace.activePane

        workspace.browseArchive(itemA)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)

        let movedToB = await navigateAndWait(pane, to: dirB, count: 1)
        #expect(movedToB)
        let epochAtRequest = pane.navigationEpoch

        // Re-click A while its materialization is still in flight: the pane's expectation is
        // refreshed to the current epoch/token so it still navigates when the archive is ready.
        workspace.browseArchive(itemA)
        #expect(pane.currentURI == dirBURI)
        #expect(gate.startCount(sourceA) == 1, "dedupe must reuse the single in-flight materialization")
        #expect(gate.pendingCount(sourceA) == 1)

        gate.complete(sourceA, with: .success(materializedA))
        let navigated = await waitForCondition(timeout: 3) { pane.currentURI == self.rootA }
        #expect(navigated, "re-clicked expectation must navigate to the archive root when ready")
        #expect(workspace.toastMessage == "已以虚拟目录直读压缩包「a.zip」")
        #expect(pane.navigationEpoch > epochAtRequest)
        #expect(isActiveWorkspace(materializedA), "workspace stays active while a live pane browses it")
        let idle = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idle)
    }

    @Test("R2-17: valid multi-pane targets still navigate and share one materialization")
    func validMultiPaneTargetsNavigate() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let tab = workspace.activeTab
        let left = tab.leftPane
        let right = tab.rightPane

        // Preload the right pane so toggling dual-pane does not browse ~/Downloads.
        let rightLoaded = await navigateAndWait(right, to: dirB, count: 1)
        #expect(rightLoaded)
        workspace.toggleDualPane()
        #expect(tab.isDualPane)

        workspace.browseArchive(itemA, in: left)
        workspace.browseArchive(itemA, in: right)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)
        #expect(gate.startCount(sourceA) == 1, "same archive from two panes must share one materialization")

        gate.complete(sourceA, with: .success(materializedA))
        let bothNavigated = await waitForCondition(timeout: 3) {
            left.currentURI == self.rootA && right.currentURI == self.rootA
        }
        #expect(bothNavigated, "both valid panes must navigate to the archive root")
        #expect(workspace.toastMessage == "已以虚拟目录直读压缩包「a.zip」")
        #expect(isActiveWorkspace(materializedA))
    }

    @Test("R2-17: a closed tab's pane is not navigated and the unused workspace is released")
    func closedTabDuringMaterializationSkipsPaneAndReleasesWorkspace() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)

        workspace.openNewTab(uri: dirBURI)
        let newTabID = workspace.activeTabID
        let target = workspace.activePane
        workspace.browseArchive(itemA, in: target)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)

        workspace.closeTab(id: newTabID)
        #expect(target.isDetached)
        #expect(workspace.activePane.currentURI == dirAURI)

        // Completing the cancelled materialization must release the workspace and never navigate.
        gate.complete(sourceA, with: .success(materializedA))
        let released = await waitForCondition(timeout: 3) { !self.isActiveWorkspace(self.materializedA) }
        #expect(released, "closed-tab materialization must release its workspace reference")
        #expect(target.currentURI == dirBURI, "closed pane must not be navigated")
        #expect(workspace.activePane.currentURI == dirAURI)
        #expect(workspace.toastMessage?.contains("已以虚拟目录直读") != true)
        #expect(!workspace.isLoadingArchive.contains(sourceA))
    }

    @Test("R2-17: a newer archive request for the same pane supersedes an older in-flight archive")
    func newerArchiveRequestSupersedesOlder() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let pane = workspace.activePane

        workspace.browseArchive(itemA)
        let pendingA = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pendingA)
        workspace.browseArchive(itemC)
        let pendingC = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceC) == 1 }
        #expect(pendingC)

        // Older archive A finishes first: superseded, so it must be skipped and release its workspace.
        gate.complete(sourceA, with: .success(materializedA))
        let idleA = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idleA)
        let releasedA = await waitForCondition(timeout: 2) { !self.isActiveWorkspace(self.materializedA) }
        #expect(releasedA, "superseded archive must release its workspace when skipped")
        #expect(pane.currentURI == dirAURI, "superseded archive must not navigate the pane")
        #expect(workspace.toastMessage?.contains("已以虚拟目录直读压缩包「a.zip」") != true)

        // Newer archive C finishes: its expectation is current, so it navigates.
        gate.complete(sourceC, with: .success(materializedC))
        let navigatedC = await waitForCondition(timeout: 3) { pane.currentURI == self.rootC }
        #expect(navigatedC, "the newest archive request must still navigate when ready")
        #expect(workspace.toastMessage == "已以虚拟目录直读压缩包「c.zip」")
        #expect(isActiveWorkspace(materializedC))
        #expect(gate.startCount(sourceC) == 1)
    }

    @Test("R2-17: with multiple targets, only panes still expecting the archive navigate")
    func partiallyStaleMultiPaneNavigatesOnlyValidTargets() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let tab = workspace.activeTab
        let left = tab.leftPane
        let right = tab.rightPane

        let rightLoaded = await navigateAndWait(right, to: dirB, count: 1)
        #expect(rightLoaded)
        workspace.toggleDualPane()
        #expect(tab.isDualPane)

        workspace.browseArchive(itemA, in: left)
        workspace.browseArchive(itemA, in: right)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)

        // Left pane navigates away while materialization is in flight; right pane keeps waiting.
        let leftMoved = await navigateAndWait(left, to: dirB, count: 1)
        #expect(leftMoved)

        gate.complete(sourceA, with: .success(materializedA))
        let rightNavigated = await waitForCondition(timeout: 3) { right.currentURI == self.rootA }
        #expect(rightNavigated, "the still-valid right pane must navigate")
        #expect(left.currentURI == dirBURI, "the pane that navigated away must keep its new directory")
        #expect(workspace.toastMessage == "已以虚拟目录直读压缩包「a.zip」")
        #expect(isActiveWorkspace(materializedA), "workspace remains active because a live pane opened it")
        let idle = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idle)
    }

    @Test("R2-17: a failed materialization shows an error toast, clears loading state and does not navigate")
    func failedMaterializationReportsErrorWithoutNavigation() async throws {
        let gate = ArchiveMaterializationGate()
        let workspace = makeWorkspace(gate: gate)
        let pane = workspace.activePane

        workspace.browseArchive(itemA)
        let pending = await waitForCondition(timeout: 2) { gate.pendingCount(self.sourceA) == 1 }
        #expect(pending)

        gate.complete(sourceA, with: .failure(VFSError.ioError("boom")))
        let idle = await waitForArchiveIdle(workspace, source: sourceA)
        #expect(idle)
        let failed = await waitForCondition(timeout: 2) {
            workspace.toastMessage?.contains("无法打开压缩包「a.zip」") == true
        }
        #expect(failed, "error/toast handling for failed materialization is preserved")
        #expect(pane.currentURI == dirAURI)
        #expect(!isActiveWorkspace(materializedA))
        #expect(!workspace.isLoadingArchive.contains(sourceA))
    }
}

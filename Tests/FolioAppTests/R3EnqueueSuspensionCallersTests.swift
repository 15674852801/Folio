import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R3-15 Workspace enqueue callers vs. update-relaunch suspension
//
// While an in-app update has suspended new enqueues for its replace/relaunch window,
// `TransferQueueEngine` returns `nil` (or `[]` for duplicate) and creates no job. Workspace callers
// must not show false success toasts or start `refreshAfterJob`: paste distinguishes the paused
// gate from an empty clipboard, duplicate treats `[]` as paused, compress/extract/drop show the
// paused notice and never claim success. After `resumeNewEnqueues()` normal enqueueing resumes.

@Suite("R3-15 Workspace enqueue callers under relaunch suspension")
@MainActor
final class R3EnqueueSuspensionCallersTests {
    private let base: URL
    private let dirA: URL
    private let dirB: URL
    private let dirAURI: FileURI
    private let dirBURI: FileURI
    private let alphaURL: URL
    private let betaURL: URL
    private let alphaURI: FileURI
    private let betaURI: FileURI
    private let workspace: WorkspaceViewModel
    private let pane: PaneViewModel

    init() throws {
        let base = try makeUniqueTempDir("R3EnqueueSuspensionTests")
        let dirA = base.appendingPathComponent("dirA", isDirectory: true)
        let dirB = base.appendingPathComponent("dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let alphaURL = dirA.appendingPathComponent("alpha.txt")
        let betaURL = dirA.appendingPathComponent("beta.txt")
        try Data("alpha".utf8).write(to: alphaURL)
        try Data("beta".utf8).write(to: betaURL)

        self.base = base
        self.dirA = dirA
        self.dirB = dirB
        self.dirAURI = FileURI.fileURL(dirA)
        self.dirBURI = FileURI.fileURL(dirB)
        self.alphaURL = alphaURL
        self.betaURL = betaURL
        self.alphaURI = FileURI.fileURL(alphaURL)
        self.betaURI = FileURI.fileURL(betaURL)

        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let workspace = WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirAURI,
            scheduleBackgroundWork: false
        )
        self.workspace = workspace
        self.pane = workspace.activePane
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Helpers

    private func loadPane() async -> Bool {
        pane.navigate(to: dirAURI, recordHistory: false)
        return await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 2 && !pane.isLoading
        }
    }

    private func suspendForRelaunch() async -> Bool {
        await workspace.transferEngine.trySuspendNewEnqueuesForRelaunchIfIdle()
    }

    private func jobCount() -> Int {
        let snapshot = workspace.transferEngine.snapshot
        return snapshot.activeJobs.count + snapshot.historyJobs.count
    }

    private func archiveItem() -> FileItem {
        let uri = FileURI.archive(
            filePath: base.appendingPathComponent("archive.zip").path,
            innerPath: "readme.txt"
        )
        return FileItem(uri: uri, name: "readme.txt", kind: .regularFile, size: 4)
    }

    // MARK: Suspended callers

    @Test("R3-15: suspended enqueues show the paused notice, never success toasts, and skip refresh")
    func suspendedCallersPausedWithoutSuccessOrRefresh() async throws {
        let loaded = await loadPane()
        #expect(loaded)
        #expect(workspace.toastMessage == nil)

        // Non-suspended empty clipboard still gets the original "nothing to paste" notice.
        workspace.paste(into: dirBURI)
        #expect(workspace.toastMessage == "剪贴板中没有可粘贴的文件")

        let suspended = await suspendForRelaunch()
        #expect(suspended, "idle isolated workspace should suspend for relaunch")
        #expect(!workspace.transferEngine.isAcceptingNewEnqueues)
        #expect(workspace.transferEngine.newEnqueuesSuspendedForRelaunch)

        let pauseNotice = WorkspaceViewModel.updateRelaunchEnqueuePausedToast
        #expect(pauseNotice == "正在准备安装更新，已暂停接受新的传输任务")
        let refreshBefore = pane.refreshEpoch
        let snapshotsBefore = pane.appliedListingSnapshotCount
        let jobsBefore = jobCount()
        #expect(jobsBefore == 0)

        // 1) paste: suspended gate must win over the empty-clipboard interpretation.
        workspace.paste(into: dirBURI)
        #expect(workspace.toastMessage == pauseNotice)
        #expect(workspace.toastMessage != "剪贴板中没有可粘贴的文件")

        // 2) duplicate: [] while suspended -> paused notice, never "正在创建…".
        pane.selectedURIs = [alphaURI, betaURI]
        workspace.duplicateItems(pane.selectedItems)
        #expect(workspace.toastMessage == pauseNotice)
        #expect(workspace.toastMessage?.contains("正在创建") != true)

        // 3) compress: nil -> paused notice, never "正在压缩…".
        workspace.compressToZIP(items: [pane.displayedItems[0]], destinationDirectory: dirBURI)
        #expect(workspace.toastMessage == pauseNotice)
        #expect(workspace.toastMessage?.contains("正在压缩") != true)

        // 4) extract: nil -> paused notice, never "正在解压…".
        workspace.extractArchive(item: archiveItem(), to: dirBURI)
        #expect(workspace.toastMessage == pauseNotice)
        #expect(workspace.toastMessage?.contains("正在解压") != true)

        // 5) handleDrop (move path): nil -> paused notice, never "正在移动…", returns nil.
        let moveResult = workspace.handleDrop(sourceURIs: [alphaURI], into: dirBURI, isCopy: false)
        #expect(moveResult == nil)
        #expect(workspace.toastMessage == pauseNotice)
        #expect(workspace.toastMessage?.contains("正在移动") != true)

        // 6) handleDrop (copy path): nil -> paused notice, never "正在复制…", returns nil.
        let copyResult = workspace.handleDrop(sourceURIs: [alphaURI], into: dirBURI, isCopy: true)
        #expect(copyResult == nil)
        #expect(workspace.toastMessage == pauseNotice)
        #expect(workspace.toastMessage?.contains("正在复制") != true)

        // Option-aware drop entry point reports rejection (nil) and shows the paused notice.
        let optionResult = workspace.handleDrop(sourceURIs: [alphaURI], into: dirBURI, optionPressed: false)
        #expect(optionResult == nil, "a rejected enqueue must not report a successful drop operation")
        #expect(workspace.toastMessage == pauseNotice)

        // No jobs were created and no refresh/reload was triggered by any rejected caller.
        try? await Task.sleep(nanoseconds: 180_000_000)
        #expect(jobCount() == 0, "no transfer job may be created while admissions are suspended")
        #expect(workspace.transferEngine.rejectedEnqueueCount >= 7)
        #expect(pane.refreshEpoch == refreshBefore, "rejected callers must not trigger refreshAfterJob/reload")
        #expect(pane.appliedListingSnapshotCount == snapshotsBefore)
        #expect(FileManager.default.fileExists(atPath: alphaURL.path), "suspended move must not touch the source")
        #expect(!FileManager.default.fileExists(atPath: dirB.appendingPathComponent("alpha.txt").path))
    }

    // MARK: Resume

    @Test("R3-15: after resumeNewEnqueues, paste enqueues normally and refreshes the destination")
    func resumeRestoresEnqueueAndRefresh() async throws {
        let loaded = await loadPane()
        #expect(loaded)
        let suspended = await suspendForRelaunch()
        #expect(suspended)
        workspace.cutboard.copy([alphaURI])
        workspace.paste(into: dirBURI)
        #expect(workspace.toastMessage == WorkspaceViewModel.updateRelaunchEnqueuePausedToast)
        #expect(jobCount() == 0)

        workspace.transferEngine.resumeNewEnqueues()
        #expect(workspace.transferEngine.isAcceptingNewEnqueues)
        #expect(!workspace.transferEngine.newEnqueuesSuspendedForRelaunch)

        workspace.paste(into: dirBURI)
        #expect(workspace.toastMessage == "已加入传输队列")
        let enqueued = await waitForCondition(timeout: 4) {
            let snapshot = workspace.transferEngine.snapshot
            return (snapshot.activeJobs + snapshot.historyJobs).contains { job in
                job.kind == .copy && job.sourceURIs == [self.alphaURI] && job.destinationDirectory == self.dirBURI
            }
        }
        #expect(enqueued, "paste after resume must enqueue a copy job")
        let copied = await waitForCondition(timeout: 4) {
            FileManager.default.fileExists(atPath: self.dirB.appendingPathComponent("alpha.txt").path)
        }
        #expect(copied, "resumed copy job must deliver the file")

        // A second duplicate after resume enqueues normally as well (no false paused notice).
        pane.selectedURIs = [betaURI]
        workspace.duplicateItems(pane.selectedItems)
        #expect(workspace.toastMessage == "正在创建 1 项副本…")
        let duplicated = await waitForCondition(timeout: 4) {
            let snapshot = workspace.transferEngine.snapshot
            return (snapshot.activeJobs + snapshot.historyJobs).contains { job in
                job.kind == .copy && job.sourceURIs == [self.betaURI]
            }
        }
        #expect(duplicated, "duplicate after resume must enqueue normally")
    }
}

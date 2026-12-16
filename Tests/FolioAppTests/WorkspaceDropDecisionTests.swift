import AppKit
import FolioCore
import FolioTransfer
import FolioBrowserViews
@testable import FolioApp
import Foundation
import Testing

// MARK: - P2-06 Regression: workspace drop copy/move decision unified with the browser views
//
// `WorkspaceViewModel` used to trust a screen-snapshot `isCopy` flag from each view. The
// option-aware delegate now routes every drop through `BrowserDropDecision.operation(...)` using
// the router's capabilities and the destination directory's actual writability, then enqueues the
// matching copy or move. Read-only destinations and no-op/self drops are rejected without enqueue.

@Suite("Workspace drop decision & enqueue (P2-06)")
@MainActor
final class WorkspaceDropDecisionTests {
    private let tempDir: URL
    private let dirA: URL
    private let dirB: URL
    private let dirAURI: FileURI
    private let dirBURI: FileURI
    private let writableRemote: FileURI
    private let readOnlyRemote: FileURI
    private let writableProvider: AppTestMockProvider
    private let readOnlyProvider: AppTestMockProvider
    private let router: VFSRouter

    init() throws {
        tempDir = try makeUniqueTempDir("WorkspaceDropTests")
        dirA = tempDir.appendingPathComponent("appA", isDirectory: true)
        dirB = tempDir.appendingPathComponent("appB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        dirAURI = FileURI.fileURL(dirA)
        dirBURI = FileURI.fileURL(dirB)

        writableRemote = FileURI.remote(scheme: .s3, host: "dest-host", path: "/inbox")
        readOnlyRemote = FileURI.remote(scheme: .sftp, host: "readonly-host", path: "/inbox")

        writableProvider = AppTestMockProvider(scheme: .s3, capabilities: .remoteFull)
        readOnlyProvider = AppTestMockProvider(
            scheme: .sftp,
            capabilities: ProviderCapabilities(rawValue: ProviderCapabilities.read.rawValue)
        )
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(writableProvider)
        router.register(readOnlyProvider)
        self.router = router
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Helpers

    private func makeWorkspace() -> WorkspaceViewModel {
        WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: dirAURI,
            scheduleBackgroundWork: false
        )
    }

    private func makeLocalFile(_ name: String, in directory: URL) throws -> (url: URL, uri: FileURI) {
        let url = directory.appendingPathComponent(name)
        try Data("drop-\(name)".utf8).write(to: url)
        return (url, FileURI.fileURL(url))
    }

    private func archiveEntryURI(_ name: String) -> FileURI {
        let archivePath = tempDir.appendingPathComponent("bundle.zip").path
        return FileURI.archive(filePath: archivePath, innerPath: name)
    }

    /// Polls the transfer queue snapshot (active + history) for a job matching `kind`/`source`.
    private func waitForJob(
        _ workspace: WorkspaceViewModel,
        kind: TransferKind,
        source: FileURI,
        timeout: TimeInterval = 4
    ) async -> TransferJobSnapshot? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let snapshot = workspace.transferEngine.snapshot
            let jobs = snapshot.activeJobs + snapshot.historyJobs
            if let match = jobs.first(where: { $0.kind == kind && $0.sourceURIs == [source] }) {
                return match
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    private func jobExists(_ workspace: WorkspaceViewModel, source: FileURI) -> Bool {
        let snapshot = workspace.transferEngine.snapshot
        return (snapshot.activeJobs + snapshot.historyJobs).contains { $0.sourceURIs == [source] }
    }

    // MARK: Decision hook

    @Test("P2-06: dropOperation matches BrowserDropDecision for local, remote, Option and archive sources")
    func dropOperationPolicy() throws {
        let workspace = makeWorkspace()
        let src = try makeLocalFile("src.txt", in: dirA)
        let remoteSource = FileURI.remote(scheme: .s3, host: "dest-host", path: "/outbox/file.bin")
        let archiveSource = archiveEntryURI("readme.txt")

        // Same-volume local -> local: move; holding Option forces copy.
        #expect(workspace.dropOperation(sourceURIs: [src.uri], into: dirBURI, optionPressed: false) == .move)
        #expect(workspace.dropOperation(sourceURIs: [src.uri], into: dirBURI, optionPressed: true) == .copy)

        // Local -> remote is always a copy, even without Option and with a writable destination.
        #expect(workspace.dropOperation(sourceURIs: [src.uri], into: writableRemote, optionPressed: false) == .copy)

        // Archive entries are read-only views into a container: always copy.
        #expect(workspace.dropOperation(sourceURIs: [archiveSource], into: dirBURI, optionPressed: false) == .copy)
        #expect(workspace.dropOperation(sourceURIs: [archiveSource], into: dirBURI, optionPressed: true) == .copy)

        // Remote same-host (writable) -> remote: move; same-host read-only destination: copy decision.
        #expect(workspace.dropOperation(sourceURIs: [remoteSource], into: writableRemote, optionPressed: false) == .move)
        #expect(workspace.dropOperation(sourceURIs: [remoteSource], into: readOnlyRemote, optionPressed: false) == .copy)

        // The decision agrees with the shared browser helper for each case.
        let writable = BrowserDropDecision.destinationIsWritable(dirBURI, using: router)
        #expect(
            BrowserDropDecision.operation(sourceURIs: [src.uri], destinationURI: dirBURI, optionPressed: false, destinationWritable: writable) == .move
        )
    }

    // MARK: Enqueue behavior

    @Test("P2-06: local same-volume drop enqueues a move and moves the file")
    func localSameVolumeDropEnqueuesMove() async throws {
        let workspace = makeWorkspace()
        let src = try makeLocalFile("src.txt", in: dirA)

        let operation = workspace.handleDrop(sourceURIs: [src.uri], into: dirBURI, optionPressed: false)
        #expect(operation == .move)
        let job = await waitForJob(workspace, kind: .move, source: src.uri)
        #expect(job != nil, "a move job must be enqueued for a same-volume drop without Option")
        #expect(job?.destinationDirectory == dirBURI)

        let moved = await waitForCondition(timeout: 4) {
            !FileManager.default.fileExists(atPath: src.url.path)
                && FileManager.default.fileExists(atPath: dirB.appendingPathComponent("src.txt").path)
        }
        #expect(moved, "local same-volume drop with no Option must move the item into the destination")
    }

    @Test("P2-06: Option drop through PaneActionBridge enqueues a copy and keeps the source")
    func optionDropThroughBridgeEnqueuesCopy() async throws {
        let workspace = makeWorkspace()
        let src = try makeLocalFile("opt.txt", in: dirA)
        let bridge = workspace.bridge(for: workspace.activePane)

        bridge.browserHandleDrop(sourceURIs: [src.uri], into: dirBURI, optionPressed: true)

        let job = await waitForJob(workspace, kind: .copy, source: src.uri)
        #expect(job != nil, "Option-drop must enqueue a copy job")
        let copied = await waitForCondition(timeout: 4) {
            FileManager.default.fileExists(atPath: src.url.path)
                && FileManager.default.fileExists(atPath: dirB.appendingPathComponent("opt.txt").path)
        }
        #expect(copied, "Option-drop must copy the item and leave the source in place")
    }

    @Test("P2-06: local -> remote drop enqueues a copy")
    func localToRemoteDropEnqueuesCopy() async throws {
        let workspace = makeWorkspace()
        let src = try makeLocalFile("remote.txt", in: dirA)

        let operation = workspace.handleDrop(sourceURIs: [src.uri], into: writableRemote, optionPressed: false)
        #expect(operation == .copy)
        let job = await waitForJob(workspace, kind: .copy, source: src.uri)
        #expect(job != nil, "local -> remote drop must enqueue a copy job")
        #expect(job?.destinationDirectory == writableRemote)
        #expect(FileManager.default.fileExists(atPath: src.url.path), "copying to remote must never remove the local source")
    }

    @Test("P2-06: archive -> local drop enqueues a copy")
    func archiveToLocalDropEnqueuesCopy() async throws {
        let workspace = makeWorkspace()
        let archiveSource = archiveEntryURI("readme.txt")

        let operation = workspace.handleDrop(sourceURIs: [archiveSource], into: dirBURI, optionPressed: false)
        #expect(operation == .copy)
        let job = await waitForJob(workspace, kind: .copy, source: archiveSource)
        #expect(job != nil, "archive -> local drop must enqueue a copy job")
        #expect(job?.destinationDirectory == dirBURI)
    }

    @Test("P2-06: read-only destination and no-op/self drops are rejected without enqueueing anything")
    func invalidDropsAreRejectedWithoutEnqueue() async throws {
        let workspace = makeWorkspace()
        let src = try makeLocalFile("keep.txt", in: dirA)
        let bridge = workspace.bridge(for: workspace.activePane)

        // Read-only destination (provider lacks .write).
        let readOnlyResult = workspace.handleDrop(sourceURIs: [src.uri], into: readOnlyRemote, optionPressed: false)
        #expect(readOnlyResult == nil)
        #expect(workspace.toastMessage?.contains("只读") == true)
        #expect(!jobExists(workspace, source: src.uri))

        // Dropping a file "into" its own parent as a move is a no-op and must be rejected.
        bridge.browserHandleDrop(sourceURIs: [src.uri], into: dirAURI, optionPressed: false)
        #expect(workspace.toastMessage?.contains("无法将项目移动") == true)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(!jobExists(workspace, source: src.uri), "no transfer may be enqueued for rejected drops")
        #expect(FileManager.default.fileExists(atPath: src.url.path))
        #expect(workspace.transferEngine.historyJobs.isEmpty)
        #expect(workspace.transferEngine.activeJobs.isEmpty)
    }

    // MARK: Connection identity (R2-25)

    @Test("R2-25: cross-bookmark drop is allowed and enqueues a copy; same-bookmark containment is rejected")
    func crossBookmarkDropUsesConnectionIdentity() async throws {
        let workspace = makeWorkspace()
        // Same scheme + same path shape, but different remote hosts (bookmark identities).
        let sourceDir = FileURI.remote(scheme: .s3, host: "bookmark-a", path: "/docs")
        let crossDest = FileURI.remote(scheme: .s3, host: "bookmark-b", path: "/docs/backup")
        let sameBookmarkDest = FileURI.remote(scheme: .s3, host: "bookmark-a", path: "/docs/backup")

        #expect(
            workspace.dropOperation(sourceURIs: [sourceDir], into: crossDest, optionPressed: false) == .copy,
            "different remote bookmarks are different connections, so the drop is a copy rather than self-containment"
        )
        let crossResult = workspace.handleDrop(sourceURIs: [sourceDir], into: crossDest, optionPressed: false)
        #expect(crossResult == .copy)
        let crossJob = await waitForJob(workspace, kind: .copy, source: sourceDir)
        #expect(crossJob != nil, "cross-bookmark drop must enqueue a copy job even though paths share a prefix")
        #expect(crossJob?.destinationDirectory == crossDest)

        // Same bookmark: /docs -> /docs/backup is real self-containment and must be rejected.
        #expect(
            workspace.dropOperation(sourceURIs: [sourceDir], into: sameBookmarkDest, optionPressed: false) == .move
        )
        let rejected = workspace.handleDrop(sourceURIs: [sourceDir], into: sameBookmarkDest, optionPressed: false)
        #expect(rejected == nil)
        #expect(workspace.toastMessage?.contains("无法将项目移动") == true)
        try? await Task.sleep(nanoseconds: 120_000_000)
        let snapshot = workspace.transferEngine.snapshot
        let rejectedJobs = (snapshot.activeJobs + snapshot.historyJobs).filter {
            $0.destinationDirectory == sameBookmarkDest
        }
        #expect(rejectedJobs.isEmpty, "self-contained same-connection drop must not enqueue anything")
    }
}

import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - Item 7 (workspace write-path probe): failed probes must abort creation, never assume "free"
//
// `WorkspaceViewModel.resolveUniqueURI` uses the three-state `router.probeItem` API:
//   * nil  -> the name is positively free, use it;
//   * item -> occupied, try "name 2", "name 3", ... with the throwing keep-both helper;
//   * throw (remote timeout / auth / permission) -> propagate instead of treating the name as free.
// `createNewFile` / `createNewFolder` catch that error, abort before `createFile`/`createDirectory`,
// and show a failure toast.

@Suite("Workspace write-path probe safety (item 7)")
@MainActor
final class WorkspaceWritePathTests {
    private let tempDir: URL

    init() throws {
        tempDir = try makeUniqueTempDir("WorkspaceWritePathTests")
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeRemoteRouter(
        scheme: FileScheme = .sftp
    ) -> (provider: AppTestMockProvider, router: VFSRouter, host: String) {
        let host = "mock-\(scheme.rawValue)-\(UUID().uuidString.prefix(8))"
        let provider = AppTestMockProvider(scheme: scheme)
        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        return (provider, router, host)
    }

    private func makeWorkspace(router: VFSRouter) -> WorkspaceViewModel {
        WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: FileURI.fileURL(tempDir),
            scheduleBackgroundWork: false
        )
    }

    // MARK: - resolveUniqueURI directly

    @Test("item 7: resolveUniqueURI rethrows a failed probe instead of treating the name as free")
    func resolveUniqueURIThrowsOnProbeFailure() async throws {
        let fixture = makeRemoteRouter()
        fixture.provider.setProbeError(VFSError.remoteError("timed out"))
        let baseURI = FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs/note.md")

        do {
            _ = try await WorkspaceViewModel.resolveUniqueURI(
                baseURI: baseURI,
                isDirectory: false,
                router: fixture.router
            )
            Issue.record("Expected the probe error to be rethrown, not treated as 'name is free'")
        } catch let error as VFSError {
            #expect(error == .remoteError("timed out"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        #expect(fixture.provider.createFileCalls.isEmpty)
        #expect(fixture.provider.createDirectoryCalls.isEmpty)
    }

    @Test("item 7: resolveUniqueURI returns the base URI when free and a unique sibling when occupied")
    func resolveUniqueURIThreeState() async throws {
        let fixture = makeRemoteRouter()
        let baseURI = FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs/note.md")

        // notFound -> probeItem returns nil -> name is free.
        let free = try await WorkspaceViewModel.resolveUniqueURI(
            baseURI: baseURI,
            isDirectory: false,
            router: fixture.router
        )
        #expect(free == baseURI)

        // Occupied -> unique keep-both candidate.
        fixture.provider.seedExisting(FileItem(uri: baseURI, name: "note.md", kind: .regularFile))
        let unique = try await WorkspaceViewModel.resolveUniqueURI(
            baseURI: baseURI,
            isDirectory: false,
            router: fixture.router
        )
        #expect(unique == FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs/note 2.md"))

        // Occupied folder -> "新建文件夹 2".
        let folderBase = FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs/新建文件夹")
        fixture.provider.seedExisting(FileItem(uri: folderBase, name: "新建文件夹", kind: .folder))
        let folderUnique = try await WorkspaceViewModel.resolveUniqueURI(
            baseURI: folderBase,
            isDirectory: true,
            router: fixture.router
        )
        #expect(folderUnique.lastPathComponent == "新建文件夹 2")
        #expect(fixture.provider.createFileCalls.isEmpty)
        #expect(fixture.provider.createDirectoryCalls.isEmpty)
    }

    // MARK: - createNewFile / createNewFolder end-to-end abort

    @Test("item 7: createNewFile aborts with a failure toast when the probe fails (no createFile call, no undo entry)")
    func createNewFileAbortsOnProbeFailure() async throws {
        let fixture = makeRemoteRouter()
        fixture.provider.setProbeError(VFSError.remoteError("timed out"))
        let workspace = makeWorkspace(router: fixture.router)
        let remoteDir = FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs")

        workspace.createNewFile(in: remoteDir, template: .markdown)

        let toasted = await waitForCondition { workspace.toastMessage != nil }
        #expect(toasted, "createNewFile should report the failed probe")
        #expect(workspace.toastMessage?.contains("新建文件失败") == true, "got: \(workspace.toastMessage ?? "nil")")
        #expect(workspace.toastMessage?.contains("无法确认目标名称是否可用") == true)
        #expect(fixture.provider.createFileCalls.isEmpty, "a failed probe must never fall through to createFile")
        #expect(!workspace.undoManager.canUndo)
    }

    @Test("item 7: createNewFolder aborts with a failure toast when the probe fails (no createDirectory call, no undo entry)")
    func createNewFolderAbortsOnProbeFailure() async throws {
        let fixture = makeRemoteRouter()
        fixture.provider.setProbeError(VFSError.permissionDenied(FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs")))
        let workspace = makeWorkspace(router: fixture.router)
        let remoteDir = FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs")

        workspace.createNewFolder(in: remoteDir)

        let toasted = await waitForCondition { workspace.toastMessage != nil }
        #expect(toasted, "createNewFolder should report the failed probe")
        #expect(workspace.toastMessage?.contains("新建文件夹失败") == true, "got: \(workspace.toastMessage ?? "nil")")
        #expect(workspace.toastMessage?.contains("无法确认目标名称是否可用") == true)
        #expect(fixture.provider.createDirectoryCalls.isEmpty, "a failed probe must never fall through to createDirectory")
        #expect(!workspace.undoManager.canUndo)
    }

    @Test("item 7: createNewFile still succeeds when the probe positively reports the name is free")
    func createNewFileSucceedsWhenProbeReportsFree() async throws {
        let fixture = makeRemoteRouter()
        let workspace = makeWorkspace(router: fixture.router)
        let remoteDir = FileURI.remote(scheme: .sftp, host: fixture.host, path: "/docs")

        workspace.createNewFile(in: remoteDir, template: .plainText)

        let created = await waitForCondition { !fixture.provider.createFileCalls.isEmpty }
        #expect(created, "a free-name probe should proceed to createFile")
        #expect(fixture.provider.createFileCalls.first?.lastPathComponent == "未命名文本.txt")
        let toasted = await waitForCondition { workspace.toastMessage != nil }
        #expect(toasted)
        #expect(workspace.toastMessage?.contains("已新建") == true)
    }
}

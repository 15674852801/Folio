import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R3-25 source-specific working-copy notices
//
// Opening a temporary working copy used to always announce "修改不会写回原压缩包", even for remote
// files (SFTP/WebDAV/S3/SMB). The notice now reflects the actual non-local source(s): archive
// members, remote files, or a mix. Local URIs are edited in place and contribute no notice.
//
// No real apps/editors are launched or network is touched: `workingCopyMaker` supplies local fake
// copies, `workingCopyOpenHandler` replaces app/editor launches, and each opened copy is
// unregistered afterwards so the process-wide active registry stays clean.

@Suite("R3-25 source-specific working-copy toast", .serialized)
@MainActor
final class R3WorkingCopyToastTests {
    private let base: URL
    private let dirURI: FileURI

    init() throws {
        base = try makeUniqueTempDir("R3WorkingCopyToastTests")
        dirURI = FileURI.fileURL(base)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Fixtures

    private final class CopyRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _uris: [FileURI] = []

        func record(_ uri: FileURI) {
            lock.withLock { _uris.append(uri) }
        }

        var uris: [FileURI] { lock.withLock { _uris } }
    }

    private func makeWorkspace(router: VFSRouter? = nil) -> WorkspaceViewModel {
        let resolvedRouter: VFSRouter
        if let router {
            resolvedRouter = router
        } else {
            let local = VFSRouter(registerDefaults: false)
            local.register(LocalFileProvider())
            resolvedRouter = local
        }
        return WorkspaceViewModel(
            router: resolvedRouter,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: resolvedRouter),
            initialDirectoryURI: dirURI,
            scheduleBackgroundWork: false
        )
    }

    private func archiveMember(_ name: String) -> FileItem {
        let uri = FileURI.archive(
            filePath: base.appendingPathComponent("bundle.zip").path,
            innerPath: name
        )
        return FileItem(uri: uri, name: name, kind: .regularFile, size: 4)
    }

    private func remoteFile(_ scheme: FileScheme, name: String) -> FileItem {
        let uri = FileURI.remote(scheme: scheme, host: "host-\(scheme.rawValue)", path: "/docs/\(name)")
        return FileItem(uri: uri, name: name, kind: .regularFile, size: 4)
    }

    private func localFile(_ name: String) throws -> FileItem {
        let url = base.appendingPathComponent(name)
        try Data("local".utf8).write(to: url)
        return FileItem(uri: FileURI.fileURL(url), name: name, kind: .regularFile, size: 5)
    }

    /// Installs a deterministic working-copy maker (fake local copy under `base`), a launch handler
    /// that succeeds unless `shouldFail` says otherwise, and a no-op cleanup observer. Returns the
    /// recorder and a cleanup closure for opened URLs.
    private func configure(
        _ workspace: WorkspaceViewModel,
        recorder: CopyRecorder,
        shouldFail: @escaping (URL) -> Bool = { _ in false },
        openedURLs: @escaping (URL) -> Void,
        cleanupSets: @escaping (Set<URL>) -> Void
    ) {
        let base = self.base
        workspace.workingCopyMaker = { uri in
            let index = recorder.uris.count + 1
            recorder.record(uri)
            let url = base.appendingPathComponent("copy-\(index)-\(uri.lastPathComponent)")
            try Data("working-copy".utf8).write(to: url)
            return url
        }
        workspace.workingCopyOpenHandler = { url, _ in
            openedURLs(url)
            return !shouldFail(url)
        }
        workspace.workingCopyCleanupHandler = { cleanupSets($0) }
    }

    private func unregister(_ urls: [URL]) {
        for url in urls {
            ArchiveWorkingCopy.unregisterActiveWorkingCopy(url)
        }
    }

    // MARK: Pure helper matrix

    @Test("R3-25: workingCopyToast(for:) distinguishes archive, remote, mixed and local/empty input")
    func toastHelperMatrix() {
        let archiveMember = archiveMember("readme.txt")
        let archiveRoot = FileURI.archive(filePath: base.appendingPathComponent("bundle.zip").path, innerPath: "")
        let remoteSchemes: [FileScheme] = [.sftp, .webdav, .s3, .smb]
        let remotes = remoteSchemes.map { remoteFile($0, name: "report.pdf") }
        let local = FileURI.fileURL(base.appendingPathComponent("local.txt"))

        // Archive-only (member or root) -> archive wording, identical to the legacy constant.
        #expect(WorkspaceViewModel.workingCopyToast == "已以临时副本打开（修改不会写回原压缩包）")
        #expect(WorkspaceViewModel.workingCopyToast(for: [archiveMember.uri]) == WorkspaceViewModel.workingCopyToast)
        #expect(WorkspaceViewModel.workingCopyToast(for: [archiveRoot]) == WorkspaceViewModel.workingCopyToast)
        #expect(WorkspaceViewModel.workingCopyToast(for: [archiveMember.uri, archiveRoot]) == WorkspaceViewModel.workingCopyToast)

        // Remote-only -> remote wording for every supported remote scheme.
        for (scheme, item) in zip(remoteSchemes, remotes) {
            #expect(item.uri.isRemote, "\(scheme.rawValue) must be remote")
            #expect(WorkspaceViewModel.workingCopyToast(for: [item.uri]) == "已以临时副本打开（修改不会写回原远程文件）")
            #expect(WorkspaceViewModel.workingCopyToast(for: [item.uri]) == WorkspaceViewModel.workingCopyRemoteToast)
        }
        #expect(WorkspaceViewModel.workingCopyToast(for: remotes.map(\.uri)) == "已以临时副本打开（修改不会写回原远程文件）")

        // Archive + remote mix -> mixed wording.
        #expect(
            WorkspaceViewModel.workingCopyToast(for: [archiveMember.uri, remotes[0].uri])
                == "已以临时副本打开（修改不会写回原压缩包或远程文件）"
        )
        #expect(WorkspaceViewModel.workingCopyToast(for: [archiveMember.uri, remotes[0].uri]) == WorkspaceViewModel.workingCopyMixedToast)
        #expect(
            WorkspaceViewModel.workingCopyToast(for: [remotes[0].uri, archiveRoot, remotes[1].uri])
                == "已以临时副本打开（修改不会写回原压缩包或远程文件）"
        )

        // Local URIs are ignored: they never turn archive/remote wording into mixed.
        #expect(WorkspaceViewModel.workingCopyToast(for: [local, archiveMember.uri]) == WorkspaceViewModel.workingCopyToast)
        #expect(WorkspaceViewModel.workingCopyToast(for: [local, remotes[0].uri]) == WorkspaceViewModel.workingCopyRemoteToast)
        #expect(
            WorkspaceViewModel.workingCopyToast(for: [local, archiveMember.uri, remotes[0].uri])
                == WorkspaceViewModel.workingCopyMixedToast
        )

        // Empty / local-only fallback -> legacy archive constant.
        #expect(WorkspaceViewModel.workingCopyToast(for: []) == WorkspaceViewModel.workingCopyToast)
        #expect(WorkspaceViewModel.workingCopyToast(for: [local]) == WorkspaceViewModel.workingCopyToast)
    }

    // MARK: openItem integration

    @Test("R3-25: openItem announces archive wording for archive members and remote wording for remote files")
    func openItemUsesSourceSpecificNotice() async throws {
        // Archive member.
        do {
            let workspace = makeWorkspace()
            let recorder = CopyRecorder()
            var openedURLs: [URL] = []
            var cleanupSets: [Set<URL>] = []
            defer { unregister(openedURLs) }
            configure(
                workspace,
                recorder: recorder,
                openedURLs: { openedURLs.append($0) },
                cleanupSets: { cleanupSets.append($0) }
            )
            let item = archiveMember("readme.txt")
            workspace.openItem(item)
            let completed = await waitForCondition(timeout: 3) {
                openedURLs.count == 1 && !cleanupSets.isEmpty && workspace.toastMessage != nil
            }
            #expect(completed)
            #expect(recorder.uris == [item.uri])
            #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原压缩包）")
            #expect(workspace.toastMessage == WorkspaceViewModel.workingCopyToast)
        }

        // Remote file for each supported remote scheme.
        for scheme in [FileScheme.sftp, .webdav, .s3, .smb] {
            let workspace = makeWorkspace()
            let recorder = CopyRecorder()
            var openedURLs: [URL] = []
            var cleanupSets: [Set<URL>] = []
            defer { unregister(openedURLs) }
            configure(
                workspace,
                recorder: recorder,
                openedURLs: { openedURLs.append($0) },
                cleanupSets: { cleanupSets.append($0) }
            )
            let item = remoteFile(scheme, name: "report.pdf")
            workspace.openItem(item)
            let completed = await waitForCondition(timeout: 3) {
                openedURLs.count == 1 && !cleanupSets.isEmpty && workspace.toastMessage != nil
            }
            #expect(completed, "openItem for \(scheme.rawValue) did not complete, toast: \(workspace.toastMessage ?? "nil")")
            #expect(recorder.uris == [item.uri])
            #expect(
                workspace.toastMessage == "已以临时副本打开（修改不会写回原远程文件）",
                "\(scheme.rawValue) working copy must use the remote wording"
            )
            #expect(workspace.toastMessage == WorkspaceViewModel.workingCopyRemoteToast)
        }
    }

    // MARK: openInEditor integration

    @Test("R3-25: openInEditor announces archive wording for archive members")
    func openInEditorArchiveNotice() async throws {
        let workspace = makeWorkspace()
        let recorder = CopyRecorder()
        var openedURLs: [URL] = []
        var cleanupSets: [Set<URL>] = []
        defer { unregister(openedURLs) }
        configure(
            workspace,
            recorder: recorder,
            openedURLs: { openedURLs.append($0) },
            cleanupSets: { cleanupSets.append($0) }
        )
        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        let item = archiveMember("readme.txt")

        workspace.openInEditor(items: [item], tool: nil)
        let completed = await waitForCondition(timeout: 3) {
            openedURLs.count == 1 && !cleanupSets.isEmpty && workspace.toastMessage != nil
        }
        #expect(completed)
        #expect(recorder.uris == [item.uri])
        #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原压缩包）")
    }

    @Test("R3-25: openInEditor announces remote wording for each remote scheme")
    func openInEditorRemoteNotice() async throws {
        for scheme in [FileScheme.sftp, .webdav, .s3, .smb] {
            let workspace = makeWorkspace()
            let recorder = CopyRecorder()
            var openedURLs: [URL] = []
            var cleanupSets: [Set<URL>] = []
            defer { unregister(openedURLs) }
            configure(
                workspace,
                recorder: recorder,
                openedURLs: { openedURLs.append($0) },
                cleanupSets: { cleanupSets.append($0) }
            )
            workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
            let item = remoteFile(scheme, name: "report.pdf")

            workspace.openInEditor(items: [item], tool: nil)
            let completed = await waitForCondition(timeout: 3) {
                openedURLs.count == 1 && !cleanupSets.isEmpty && workspace.toastMessage != nil
            }
            #expect(completed, "openInEditor for \(scheme.rawValue) did not complete, toast: \(workspace.toastMessage ?? "nil")")
            #expect(recorder.uris == [item.uri])
            #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原远程文件）")
        }
    }

    @Test("R3-25: openInEditor with archive + remote + local selection announces mixed wording and ignores locals")
    func openInEditorMixedNotice() async throws {
        let workspace = makeWorkspace()
        let recorder = CopyRecorder()
        var openedURLs: [URL] = []
        var cleanupSets: [Set<URL>] = []
        defer { unregister(openedURLs) }
        configure(
            workspace,
            recorder: recorder,
            openedURLs: { openedURLs.append($0) },
            cleanupSets: { cleanupSets.append($0) }
        )
        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        let archive = archiveMember("readme.txt")
        let remote = remoteFile(.sftp, name: "report.pdf")
        let local = try localFile("local.txt")

        workspace.openInEditor(items: [archive, remote, local], tool: nil)
        let completed = await waitForCondition(timeout: 3) {
            openedURLs.count == 3 && !cleanupSets.isEmpty && workspace.toastMessage != nil
        }
        #expect(completed, "expected 1 local open + 2 working-copy launches, got: \(workspace.toastMessage ?? "nil")")
        // Local file is opened in place (no working copy); archive + remote are copied.
        #expect(Set(recorder.uris) == Set([archive.uri, remote.uri]))
        #expect(recorder.uris.count == 2, "local items must never be materialized as working copies")
        #expect(openedURLs.contains(local.uri.localFileURL!))
        #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原压缩包或远程文件）")
        #expect(workspace.toastMessage == WorkspaceViewModel.workingCopyMixedToast)
    }

    @Test("R3-25: openInEditor partial failure prefixes the source-specific working-copy notice")
    func openInEditorPartialFailureUsesSourceSpecificPrefix() async throws {
        // Mixed selection where the remote copy fails to launch: prefix must be the mixed notice.
        do {
            let workspace = makeWorkspace()
            let recorder = CopyRecorder()
            var openedURLs: [URL] = []
            var cleanupSets: [Set<URL>] = []
            defer { unregister(openedURLs) }
            configure(
                workspace,
                recorder: recorder,
                shouldFail: { $0.lastPathComponent.contains("report.pdf") },
                openedURLs: { openedURLs.append($0) },
                cleanupSets: { cleanupSets.append($0) }
            )
            workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
            let archive = archiveMember("readme.txt")
            let remote = remoteFile(.webdav, name: "report.pdf")

            workspace.openInEditor(items: [archive, remote], tool: nil)
            let completed = await waitForCondition(timeout: 3) {
                openedURLs.count == 2 && !cleanupSets.isEmpty && workspace.toastMessage != nil
            }
            #expect(completed)
            let expectedPrefix = "已以临时副本打开（修改不会写回原压缩包或远程文件）"
            #expect(
                workspace.toastMessage == "\(expectedPrefix)；无法在 TestEditor 中打开",
                "partial failure must prefix the mixed working-copy notice, got: \(workspace.toastMessage ?? "nil")"
            )
        }

        // Pure remote selection where one of two remote copies fails: prefix must be the remote notice.
        do {
            let workspace = makeWorkspace()
            let recorder = CopyRecorder()
            var openedURLs: [URL] = []
            var cleanupSets: [Set<URL>] = []
            defer { unregister(openedURLs) }
            configure(
                workspace,
                recorder: recorder,
                shouldFail: { $0.lastPathComponent.contains("second.pdf") },
                openedURLs: { openedURLs.append($0) },
                cleanupSets: { cleanupSets.append($0) }
            )
            workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
            let first = remoteFile(.s3, name: "first.pdf")
            let second = remoteFile(.s3, name: "second.pdf")

            workspace.openInEditor(items: [first, second], tool: nil)
            let completed = await waitForCondition(timeout: 3) {
                openedURLs.count == 2 && !cleanupSets.isEmpty && workspace.toastMessage != nil
            }
            #expect(completed)
            let expectedPrefix = "已以临时副本打开（修改不会写回原远程文件）"
            #expect(
                workspace.toastMessage == "\(expectedPrefix)；无法在 TestEditor 中打开",
                "partial failure must prefix the remote working-copy notice, got: \(workspace.toastMessage ?? "nil")"
            )
        }
    }

    // MARK: Command palette helper

    @Test("R3-25: command-palette editor on a remote file uses the remote working-copy notice")
    func paletteRemoteEditorUsesRemoteNotice() async throws {
        let host = "palette-\(UUID().uuidString.prefix(8))"
        let remoteRoot = FileURI.remote(scheme: .s3, host: host, path: "/")
        let provider = AppTestMockProvider(scheme: .s3)
        let remoteItem = FileItem(
            uri: remoteRoot.appendingPathComponent("notes.md", isDirectory: false),
            name: "notes.md",
            kind: .regularFile,
            size: 6
        )
        provider.setListedItems([remoteItem], for: remoteRoot)
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(provider)

        let workspace = makeWorkspace(router: router)
        workspace.externalEditorsOverride = [.init(id: "test-editor", name: "TestEditor")]
        let pane = workspace.activePane
        pane.navigate(to: remoteRoot, recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 1 && !pane.isLoading
        }
        #expect(loaded)
        pane.selectedURIs = [remoteItem.uri]
        #expect(pane.primarySelectedItem?.uri == remoteItem.uri)

        let recorder = CopyRecorder()
        var openedURLs: [URL] = []
        var cleanupSets: [Set<URL>] = []
        defer { unregister(openedURLs) }
        configure(
            workspace,
            recorder: recorder,
            openedURLs: { openedURLs.append($0) },
            cleanupSets: { cleanupSets.append($0) }
        )

        let commands = workspace.buildPaletteCommands()
        let editorCommand = try #require(commands.first { $0.id == "ext.ed.test-editor" })
        editorCommand.action()

        let completed = await waitForCondition(timeout: 3) {
            openedURLs.count == 1 && !cleanupSets.isEmpty && workspace.toastMessage != nil
        }
        #expect(completed, "palette remote editor did not complete, toast: \(workspace.toastMessage ?? "nil")")
        #expect(recorder.uris == [remoteItem.uri])
        #expect(workspace.toastMessage == "已以临时副本打开（修改不会写回原远程文件）")
        #expect(workspace.toastMessage == WorkspaceViewModel.workingCopyRemoteToast)
    }
}

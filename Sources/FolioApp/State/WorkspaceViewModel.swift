import Foundation
import AppKit
import SwiftUI
import Observation
import FolioCore
import FolioDesignSystem
import FolioTransfer
import FolioBrowserViews
import FolioTerminalAndSystem

// MARK: - Tab & Closed-Tab Models

@MainActor
@Observable
public final class BrowserTab: Identifiable {
    public let id = UUID()
    public let leftPane: PaneViewModel
    public let rightPane: PaneViewModel
    public var isDualPane: Bool
    public var activeSide: PaneSide = .left

    public var activePane: PaneViewModel {
        (isDualPane && activeSide == .right) ? rightPane : leftPane
    }

    public var inactivePane: PaneViewModel {
        activeSide == .left ? rightPane : leftPane
    }

    public var title: String {
        activePane.tabTitle
    }

    public init(
        leftURI: FileURI,
        rightURI: FileURI? = nil,
        isDualPane: Bool = false,
        router: VFSRouter = .shared
    ) {
        self.leftPane = PaneViewModel(initialURI: leftURI, side: .left, router: router)
        self.rightPane = PaneViewModel(initialURI: rightURI ?? leftURI, side: .right, router: router)
        self.isDualPane = isDualPane
    }
}

public struct ClosedTabSnapshot: Sendable {
    public let leftURI: FileURI
    public let rightURI: FileURI
    public let isDualPane: Bool
}

// MARK: - Pane Delegate Bridge

@MainActor
public final class PaneActionBridge: BrowserActionDelegate {
    private weak var workspace: WorkspaceViewModel?
    private weak var pane: PaneViewModel?

    public init(workspace: WorkspaceViewModel, pane: PaneViewModel) {
        self.workspace = workspace
        self.pane = pane
    }

    public var availableTerminals: [ExternalToolDescriptor] {
        ExternalToolsManager.shared.installedTerminals.map {
            ExternalToolDescriptor(id: $0.id, name: $0.name, appURL: $0.appURL, symbolName: "terminal")
        }
    }

    public var availableEditors: [ExternalToolDescriptor] {
        ExternalToolsManager.shared.installedEditors.map {
            ExternalToolDescriptor(id: $0.id, name: $0.name, appURL: $0.appURL, symbolName: "chevron.left.forwardslash.chevron.right")
        }
    }

    public var canPaste: Bool {
        (workspace?.cutboard ?? CutboardState.shared).resolvePastePayload() != nil
    }

    public var isReadOnlyDirectory: Bool {
        pane?.isReadOnly ?? false
    }

    public func browserDidFocusPane() {
        guard let workspace, let pane else { return }
        workspace.focusPane(pane)
    }

    public func browserDidSelect(items: [FileItem]) {
        guard let workspace, let pane else { return }
        pane.cacheSelectedItems(items)
        workspace.focusPane(pane)
        QuickLookController.shared.updateSelectionIfVisible(items: items, router: workspace.router)
    }

    public func browserOpen(item: FileItem) {
        guard let workspace, let pane else { return }
        workspace.focusPane(pane)
        workspace.openItem(item, in: pane)
    }

    public func browserOpen(items: [FileItem], withApplication appURL: URL) {
        let urls = items.compactMap(\.uri.localFileURL)
        guard !urls.isEmpty else { return }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config)
    }

    public func browserOpenInNewTab(uri: FileURI) {
        workspace?.openInNewTab(uri: uri)
    }

    public func browserOpenInOtherPane(uri: FileURI) {
        workspace?.openInOtherPane(uri: uri)
    }

    public func browserBrowseArchive(item: FileItem) {
        guard let workspace, let pane else { return }
        workspace.focusPane(pane)
        workspace.browseArchive(item, in: pane)
    }

    public func browserCopyAbsolutePath(items: [FileItem], shellEscaped: Bool) {
        workspace?.copyAbsolutePaths(items.map(\.uri), shellEscaped: shellEscaped)
    }

    public func browserOpenInTerminal(directoryURI: FileURI, tool: ExternalToolDescriptor?) {
        workspace?.openInTerminal(directoryURI: directoryURI, tool: tool)
    }

    public func browserOpenInEditor(items: [FileItem], tool: ExternalToolDescriptor?) {
        workspace?.openInEditor(items: items, tool: tool)
    }

    public func browserCreateNewFolder(in parentURI: FileURI) {
        guard let workspace, let pane else { return }
        workspace.createNewFolder(in: parentURI, targetPane: pane)
    }

    public func browserCreateNewFile(in parentURI: FileURI, template: NewFileTemplateKind) {
        guard let workspace, let pane else { return }
        workspace.createNewFile(in: parentURI, template: template, targetPane: pane)
    }

    public func browserCut(items: [FileItem]) {
        workspace?.cutItems(items)
    }

    public func browserCopy(items: [FileItem]) {
        workspace?.copyItems(items)
    }

    public func browserPaste(into destinationURI: FileURI) {
        workspace?.paste(into: destinationURI)
    }

    public func browserDuplicate(items: [FileItem]) {
        workspace?.duplicateItems(items)
    }

    public func browserTrash(items: [FileItem]) {
        workspace?.trashItems(items)
    }

    public func browserDeletePermanently(items: [FileItem]) {
        workspace?.deletePermanently(items)
    }

    public func browserRename(item: FileItem, to newName: String) {
        workspace?.renameItem(item, to: newName)
    }

    public func browserRequestBatchRename(items: [FileItem]) {
        workspace?.openBatchRename(for: items)
    }

    public func browserQuickLook(items: [FileItem]) {
        guard let workspace else { return }
        QuickLookController.shared.togglePreview(for: items, router: workspace.router)
    }

    public func browserShowInspector(for item: FileItem) {
        guard let workspace, let pane else { return }
        workspace.focusPane(pane)
        pane.selectedURIs = [item.uri]
        workspace.showInspector = true
    }

    public func browserCompressToZIP(items: [FileItem], destinationDirectory: FileURI) {
        workspace?.compressToZIP(items: items, destinationDirectory: destinationDirectory)
    }

    public func browserExtractArchive(item: FileItem, to destinationDirectory: FileURI) {
        workspace?.extractArchive(item: item, to: destinationDirectory)
    }

    public func browserToggleTag(_ tag: TagColor, on items: [FileItem]) {
        workspace?.toggleTag(tag, on: items)
    }

    public func browserChangeSort(field: SortField, ascending: Bool) {
        workspace?.changeSort(field: field, ascending: ascending)
    }

    public func browserToggleTreeGuides() {
        workspace?.showTreeGuides.toggle()
    }

    public func browserToggleGroupByKind() {
        workspace?.groupByKind.toggle()
    }

    public func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool) {
        _ = workspace?.handleDrop(sourceURIs: sourceURIs, into: destinationURI, isCopy: isCopy)
    }

    public func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, optionPressed: Bool) {
        _ = workspace?.handleDrop(sourceURIs: sourceURIs, into: destinationURI, optionPressed: optionPressed)
    }
}

// MARK: - WorkspaceViewModel

@MainActor
@Observable
public final class WorkspaceViewModel {
    public static let shared = WorkspaceViewModel()

    private enum PrefKey {
        static let appearance = "folio.pref.appearance"
        static let density = "folio.pref.density"
        static let viewMode = "folio.pref.viewMode"
        static let showTreeGuides = "folio.pref.showTreeGuides"
        static let groupByKind = "folio.pref.groupByKind"
        static let showPathBar = "folio.pref.showPathBar"
        static let foldersFirst = "folio.pref.foldersFirst"
        static let showHiddenFiles = "folio.pref.showHiddenFiles"
        static let dimFileExtension = "folio.pref.dimFileExtension"
        static let doubleClickOpensArchive = "folio.pref.doubleClickOpensArchive"
        static let gridIconSize = "folio.pref.gridIconSize"
        static let favorites = "folio.pref.favorites"
    }

    // Core Services
    public let router: VFSRouter
    public let transferEngine: TransferQueueEngine
    public let conflictResolver: ConflictResolver
    public let cutboard: CutboardState
    public let undoManager: UndoTransactionManager
    public let terminalSession: PTYTerminalSession
    public let externalTools: ExternalToolsManager
    public let systemIntegration: SystemIntegrationManager
    public let shortcutManager: ShortcutManager
    public let updateManager: GitHubUpdateManager

    /// Lazily resolved so isolated workspaces (tests) never construct `GlobalHotkeyManager.shared`,
    /// whose initializer registers the Carbon global hotkey.
    @ObservationIgnored
    private var resolvedGlobalHotkey: GlobalHotkeyManager?

    /// Native global summon hotkey manager. Resolved on first access.
    public var globalHotkey: GlobalHotkeyManager {
        if let resolvedGlobalHotkey { return resolvedGlobalHotkey }
        let manager = GlobalHotkeyManager.shared
        resolvedGlobalHotkey = manager
        return manager
    }

    // Multi-Tab State
    public var tabs: [BrowserTab] = []
    public var activeTabID: UUID
    public private(set) var closedTabs: [ClosedTabSnapshot] = []

    // Layout & Panels
    public var viewMode: BrowserViewMode {
        didSet { UserDefaults.standard.set(viewMode.rawValue, forKey: PrefKey.viewMode) }
    }
    public var showSidebar: Bool = true
    public var showInspector: Bool = true
    public var showTerminal: Bool = false {
        didSet {
            if showTerminal {
                if !terminalSession.isRunning {
                    let dir = activePane.currentURI.localFileURL ?? FileManager.default.homeDirectoryForCurrentUser
                    terminalSession.start(in: dir)
                } else {
                    terminalSession.syncDirectory(to: activePane.currentURI)
                }
            }
        }
    }
    public var gridIconSize: CGFloat {
        didSet { UserDefaults.standard.set(Double(gridIconSize), forKey: PrefKey.gridIconSize) }
    }

    // Display Preferences
    public var appearance: AppearancePreference {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: PrefKey.appearance)
            NSApp?.appearance = appearance.nsAppearance
        }
    }
    public var density: DensityMode {
        didSet { UserDefaults.standard.set(density.rawValue, forKey: PrefKey.density) }
    }
    public var showTreeGuides: Bool {
        didSet { UserDefaults.standard.set(showTreeGuides, forKey: PrefKey.showTreeGuides) }
    }
    public var groupByKind: Bool {
        didSet { UserDefaults.standard.set(groupByKind, forKey: PrefKey.groupByKind) }
    }
    public var showPathBar: Bool {
        didSet { UserDefaults.standard.set(showPathBar, forKey: PrefKey.showPathBar) }
    }
    public var foldersFirst: Bool {
        didSet {
            UserDefaults.standard.set(foldersFirst, forKey: PrefKey.foldersFirst)
            syncOptionsToAllPanes()
        }
    }
    public var showHiddenFiles: Bool {
        didSet {
            UserDefaults.standard.set(showHiddenFiles, forKey: PrefKey.showHiddenFiles)
            syncOptionsToAllPanes()
        }
    }
    public var dimFileExtension: Bool {
        didSet { UserDefaults.standard.set(dimFileExtension, forKey: PrefKey.dimFileExtension) }
    }
    public var doubleClickOpensArchive: Bool {
        didSet { UserDefaults.standard.set(doubleClickOpensArchive, forKey: PrefKey.doubleClickOpensArchive) }
    }
    public var sortBy: SortField = .name {
        didSet { syncOptionsToAllPanes() }
    }
    public var sortAscending: Bool = true {
        didSet { syncOptionsToAllPanes() }
    }

    // Sidebar Data
    public var sidebarTreeRoots: [SidebarTreeNode] = []
    public var favorites: [FavoriteItem] = []
    public var volumes: [MountedVolume] = []
    public var systemCloudDrives: [CloudDriveItem] = []
    public var hiddenSystemCloudDrives: [CloudDriveItem] = []
    public var customCloudDrives: [CloudDriveItem] = []
    public var remoteBookmarks: [RemoteBookmark] = []
    public var connectedRemoteIDs: Set<UUID> = []

    /// Convenience accessor for iCloud Drive URI among detected system cloud drives.
    public var iCloudURI: FileURI? {
        systemCloudDrives.first(where: { $0.kind == .iCloud })?.uri
    }

    // Modals, Popovers & Toast
    public var showCommandPalette: Bool = false
    public var showGoToPath: Bool = false
    public var goToPathPaneID: UUID? = nil
    public var goToPathSessionID: UUID = UUID()
    public var showTransferPopover: Bool = false
    public var batchRenameTargetItems: [FileItem]? = nil
    public var showCloudDriveSheet: Bool = false
    public var editingCloudDrive: CloudDriveItem? = nil
    public var showRemoteSheet: Bool = false
    public var showUpdateSheet: Bool = false
    public var showPostUpdatePermissionSheet: Bool = false
    public var editingRemoteBookmark: RemoteBookmark? = nil
    public var toastMessage: String? = nil
    /// Archive source URIs currently being materialized for browsing (remote archive files or
    /// nested archive entries). Exposed so views/observers can reflect the async loading state.
    public private(set) var isLoadingArchive: Set<FileURI> = []

    @ObservationIgnored
    private var paneBridges: [UUID: PaneActionBridge] = [:]

    @ObservationIgnored
    private var archiveBrowseTasks: [FileURI: ArchiveBrowseTaskRecord] = [:]

    /// A single in-flight archive materialization, tagged with a unique task ID so an older
    /// materialization that finishes after the same source was reopened cannot clear or navigate
    /// the newer task's state.
    private struct ArchiveBrowseTaskRecord {
        let id: UUID
        let task: Task<Void, Never>
    }

    /// A pane waiting for an in-flight archive materialization, together with the pane's navigation
    /// epoch and request token captured when it asked for (or last re-clicked) this archive. A
    /// completed materialization only navigates panes whose expectations are still current.
    private final class PendingArchiveTarget {
        weak var pane: PaneViewModel?
        let paneID: UUID
        let navigationEpoch: UInt64
        let token: UUID

        init(pane: PaneViewModel, navigationEpoch: UInt64, token: UUID) {
            self.pane = pane
            self.paneID = pane.id
            self.navigationEpoch = navigationEpoch
            self.token = token
        }
    }

    @ObservationIgnored
    private var archiveBrowseTargets: [FileURI: [PendingArchiveTarget]] = [:]

    /// Current archive-browse request token per pane. A newer archive request for the same pane
    /// replaces this token so older in-flight materializations skip that pane.
    @ObservationIgnored
    private var currentArchiveTokenByPaneID: [UUID: UUID] = [:]

    @ObservationIgnored
    private var volumeWatchTask: Task<Void, Never>?

    @ObservationIgnored
    private var cloudWatchTask: Task<Void, Never>?

    @ObservationIgnored
    private var toastDismissTask: Task<Void, Never>?

    /// Registered by SwiftUI `@Environment(\.openWindow)` so closing the last browser window
    /// still allows Global Hotkey, Dock reopen, and NSFileViewer reveal to recreate it.
    @ObservationIgnored
    public var openMainWindowHandler: (@MainActor () -> Void)?

    /// Injectable confirmation for items that cannot be moved to a Trash (remote VFS providers or
    /// mounted volumes without a Trash). Returning `false` must cancel the entire request without
    /// touching any item. Defaults to the native `NSAlert` prompt.
    @ObservationIgnored
    public var confirmPermanentDeleteHandler: (([FileURI], String) async -> Bool)?

    /// Injectable confirmation for the explicit "立即永久删除…" menu action. Defaults to `NSAlert`.
    @ObservationIgnored
    public var confirmDeletePermanentlyHandler: (([FileItem]) async -> Bool)?

    /// Injectable Quick Look presenter used by shortcut/menu dispatch. Defaults to
    /// `QuickLookController.shared`; headless tests can replace it to verify dispatch without
    /// creating a real `QLPreviewPanel` in a process that has no running AppKit event loop.
    @ObservationIgnored
    public var quickLookPresenter: (([FileItem]) -> Void)?

    /// Test seam: when set, replaces `NSWorkspace` / `ExternalToolsManager` launches made by
    /// `openItem` (non-local), `openInEditor` and the command palette. Receives the local URL to
    /// open and the chosen editor descriptor (`nil` for the system default application).
    /// Production leaves this `nil` so real apps/editors are launched normally.
    @ObservationIgnored
    public var workingCopyOpenHandler: ((URL, ExternalToolDescriptor?) -> Bool)?

    /// Test seam: when set, replaces `ArchiveWorkingCopy.makeWorkingCopy(for:router:)` for
    /// external opens / editor opens of non-local items. Receives the source URI and returns a
    /// local working-copy URL. Production leaves this `nil`.
    @ObservationIgnored
    public var workingCopyMaker: ((FileURI) async throws -> URL)?

    /// Test seam: when set, supplies the editor list used by `openInEditor` and the command
    /// palette instead of `ExternalToolsManager` discovery. Production leaves this `nil`.
    @ObservationIgnored
    public var externalEditorsOverride: [ExternalToolDescriptor]?

    /// Test seam: when set, receives the materialized archive workspaces still reachable from open
    /// tabs/panes instead of running the production opportunistic workspace cleanup. This lets
    /// headless tests verify tab-close release/cleanup bookkeeping without touching the shared
    /// temp directory. Production leaves this `nil`.
    @ObservationIgnored
    public var archiveWorkspaceCleanupHandler: ((Set<URL>) -> Void)?

    /// Test seam: when set, replaces `ArchiveBrowseTarget.materializeArchiveForBrowsing` for async
    /// (remote / nested) archive opens. Receives the source archive URI and returns the local
    /// archive file URL to browse. Production leaves this `nil`.
    @ObservationIgnored
    public var archiveMaterializationHandler: ((FileURI) async throws -> URL)?

    /// Test seam: when set, receives the active working-copy URLs (live URLs plus the session-wide
    /// active registry) instead of running the production opportunistic working-copy cleanup.
    /// Production leaves this `nil`.
    @ObservationIgnored
    public var workingCopyCleanupHandler: ((Set<URL>) -> Void)?

    /// Test seam: when set, is invoked from the detached production cleanup task after the real
    /// stale-working-copy scan finishes, receiving the active URL set and the removed URLs. Lets
    /// tests observe that the real disk cleanup runs off the main thread and completed.
    /// Production leaves this `nil`.
    @ObservationIgnored
    public var workingCopyCleanupObserver: (@Sendable (Set<URL>, [URL]) -> Void)?

    /// Test seam: when set, the real (detached) opportunistic working-copy cleanup scans this
    /// isolated root instead of the shared temporary directory. Production leaves this `nil`.
    @ObservationIgnored
    public var workingCopyCleanupRootDirectory: URL?

    /// When `false`, launch-time side effects (sidebar volume/cloud watchers, initial directory
    /// load, PTY/global hotkey wiring, update check) are skipped. Production always uses `true`.
    @ObservationIgnored
    private let schedulesBackgroundWork: Bool

    // MARK: - Init

    /// Creates a workspace. The defaults preserve production behavior (`WorkspaceViewModel.shared`).
    /// Tests can inject isolated services and pass `scheduleBackgroundWork: false`; a matching
    /// `TransferQueueEngine` is then built on the injected router/cutboard/undo manager.
    public init(
        router: VFSRouter = .shared,
        cutboard: CutboardState = .shared,
        undoManager: UndoTransactionManager = .shared,
        transferEngine: TransferQueueEngine? = nil,
        conflictResolver: ConflictResolver = .shared,
        initialDirectoryURI: FileURI? = nil,
        scheduleBackgroundWork: Bool = true,
        shortcutManager: ShortcutManager = .shared,
        startupCleanupWorkspaceDirectory: URL? = nil,
        startupCleanupWorkingCopiesDirectory: URL? = nil,
        startupCleanupWorkingCopyMaxCount: Int = ArchiveWorkingCopy.defaultWorkingCopyMaxCount,
        startupCleanupWorkingCopyMaxAge: TimeInterval = ArchiveWorkingCopy.defaultWorkingCopyMaxAge,
        startupCleanupWorkingCopyRecentGracePeriod: TimeInterval? = nil,
        startupCleanupObserver: (@Sendable (_ workspaces: [URL], _ workingCopies: [URL]) -> Void)? = nil,
        startupCleanupHashObserver: (@Sendable (URL) -> Void)? = nil
    ) {
        self.router = router
        self.conflictResolver = conflictResolver
        self.cutboard = cutboard
        self.undoManager = undoManager
        self.schedulesBackgroundWork = scheduleBackgroundWork
        if let transferEngine {
            self.transferEngine = transferEngine
        } else if router === VFSRouter.shared,
                  cutboard === CutboardState.shared,
                  undoManager === UndoTransactionManager.shared,
                  conflictResolver === ConflictResolver.shared {
            self.transferEngine = .shared
        } else {
            // Isolated dependency graph: wire an engine that consumes the injected cutboard and
            // records moves into the injected undo manager instead of the process-wide singletons.
            self.transferEngine = TransferQueueEngine(
                router: router,
                conflictResolver: conflictResolver,
                undoManager: undoManager,
                cutboard: cutboard
            )
        }
        self.externalTools = .shared
        self.systemIntegration = .shared
        self.shortcutManager = shortcutManager
        self.updateManager = .shared

        let defaults = UserDefaults.standard
        self.appearance = AppearancePreference(rawValue: defaults.string(forKey: PrefKey.appearance) ?? "") ?? .system
        self.density = DensityMode(rawValue: defaults.string(forKey: PrefKey.density) ?? "") ?? .standard
        self.viewMode = BrowserViewMode(rawValue: defaults.string(forKey: PrefKey.viewMode) ?? "") ?? .list
        self.showTreeGuides = defaults.object(forKey: PrefKey.showTreeGuides) as? Bool ?? true
        self.groupByKind = defaults.object(forKey: PrefKey.groupByKind) as? Bool ?? true
        self.showPathBar = defaults.object(forKey: PrefKey.showPathBar) as? Bool ?? true
        self.foldersFirst = defaults.object(forKey: PrefKey.foldersFirst) as? Bool ?? true
        self.showHiddenFiles = defaults.object(forKey: PrefKey.showHiddenFiles) as? Bool ?? false
        self.dimFileExtension = defaults.object(forKey: PrefKey.dimFileExtension) as? Bool ?? true
        self.doubleClickOpensArchive = defaults.object(forKey: PrefKey.doubleClickOpensArchive) as? Bool ?? true
        let savedGrid = defaults.double(forKey: PrefKey.gridIconSize)
        self.gridIconSize = savedGrid >= 48 ? CGFloat(savedGrid) : 104

        let startURI = initialDirectoryURI ?? Self.resolveInitialDirectoryURI()
        let downloadsURI = FileURI.file(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path)

        let firstTab = BrowserTab(leftURI: startURI, rightURI: downloadsURI, isDualPane: false, router: router)
        self.tabs = [firstTab]
        self.activeTabID = firstTab.id
        self.terminalSession = PTYTerminalSession(
            initialDirectory: startURI.localFileURL ?? FileManager.default.homeDirectoryForCurrentUser
        )

        configureTabPanes(firstTab)
        if scheduleBackgroundWork {
            // R5-07: reclaim expired / over-capacity temporary artifacts left behind by earlier
            // sessions (materialized archive workspaces and external working copies). Everything
            // the background scan needs is snapshotted on the MainActor first, then the scan and
            // any candidate SHA-256 reads run in a detached utility task; launch never blocks on
            // directory enumeration or full-file hashes. `@TaskLocal` hash observation is bound
            // inside the worker so tests can verify every hash ran off the main thread.
            let startupActiveWorkingCopies = ArchiveWorkingCopy.activeWorkingCopyURLs
            let startupWorkspacesDirectory = startupCleanupWorkspaceDirectory
            let startupWorkingCopiesDirectory = startupCleanupWorkingCopiesDirectory
            let startupWorkingCopyMaxCountValue = startupCleanupWorkingCopyMaxCount
            let startupWorkingCopyMaxAgeValue = startupCleanupWorkingCopyMaxAge
            let startupWorkingCopyGrace = startupCleanupWorkingCopyRecentGracePeriod
            let startupObserver = startupCleanupObserver
            let startupHashObserver = startupCleanupHashObserver
            Task.detached(priority: .utility) {
                let runCleanup: @Sendable () -> Void = {
                    let result = WorkspaceViewModel.performStartupTemporaryCleanup(
                        workspaceDirectory: startupWorkspacesDirectory,
                        workingCopiesDirectory: startupWorkingCopiesDirectory,
                        workingCopyMaxCount: startupWorkingCopyMaxCountValue,
                        workingCopyMaxAge: startupWorkingCopyMaxAgeValue,
                        workingCopyRecentGracePeriod: startupWorkingCopyGrace,
                        workingCopyActiveURLs: startupActiveWorkingCopies
                    )
                    startupObserver?(result.workspaces, result.workingCopies)
                }
                if let startupHashObserver {
                    ArchiveWorkingCopy.$onContentHashComputed.withValue({ url in
                        startupHashObserver(url)
                    }) {
                        runCleanup()
                    }
                } else {
                    runCleanup()
                }
            }

            loadSidebarData(initialURI: startURI)
            wireGlobalCallbacks()

            // Kick off initial directory load
            firstTab.leftPane.navigate(to: startURI, recordHistory: false)

            // Silently check GitHub Releases 3s after launch & present post-update FDA re-auth guidance
            // when macOS invalidated ad-hoc TCC permissions across an upgrade (disabled during headless diagnostics).
            let launchArgs = ProcessInfo.processInfo.arguments
            let isDiagnosticLaunch = launchArgs.contains("--snapshot") || launchArgs.contains("--dump-tree")
            if !isDiagnosticLaunch {
                if systemIntegration.shouldPresentPostUpdatePermissionSheet {
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 550_000_000)
                        guard let self, self.systemIntegration.shouldPresentPostUpdatePermissionSheet else { return }
                        self.showPostUpdatePermissionSheet = true
                    }
                }

                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard let self else { return }
                    await self.updateManager.checkForUpdates(userInitiated: false)
                }
            }
        }
    }

    public func openUpdateSheet(checkImmediately: Bool = false) {
        summonOrOpenMainWindow()
        showUpdateSheet = true
        if checkImmediately {
            Task { [weak self] in
                guard let self else { return }
                await self.updateManager.checkForUpdates(userInitiated: true)
            }
        }
    }

    public func openPostUpdatePermissionSheet() {
        summonOrOpenMainWindow()
        _ = systemIntegration.refreshFullDiskAccessStatus()
        showPostUpdatePermissionSheet = true
    }

    public func dismissPostUpdatePermissionSheet() {
        systemIntegration.dismissPostUpdatePermissionSheet()
        showPostUpdatePermissionSheet = false
    }

    public func handleAppDidBecomeActiveForPermissions() {
        guard systemIntegration.needsPostUpdatePermissionAttention || showPostUpdatePermissionSheet else {
            return
        }
        let wasAttentionNeeded = systemIntegration.needsPostUpdatePermissionAttention
        let status = systemIntegration.refreshFullDiskAccessStatus()
        if status.isGranted {
            showPostUpdatePermissionSheet = false
            if wasAttentionNeeded {
                showToast("完全磁盘访问权限已恢复生效")
            }
        }
    }

    // MARK: - Active Tab / Pane Accessors

    public var activeTab: BrowserTab {
        tabs.first(where: { $0.id == activeTabID }) ?? tabs[0]
    }

    public var activePane: PaneViewModel {
        activeTab.activePane
    }

    public var goToPathTargetPane: PaneViewModel {
        if let id = goToPathPaneID {
            for tab in tabs {
                if tab.leftPane.id == id { return tab.leftPane }
                if tab.isDualPane && tab.rightPane.id == id { return tab.rightPane }
            }
        }
        return activePane
    }

    // MARK: - Go To Path & File Locate

    private func resignTextFirstResponderIfNeeded() {
        // Headless test/diagnostic processes may not have an NSApplication instance yet.
        guard let application = NSApp,
              let keyWindow = application.keyWindow,
              let responder = keyWindow.firstResponder,
              (responder is NSTextView) || (responder is NSTextField) else {
            return
        }
        keyWindow.makeFirstResponder(nil)
    }

    public func openGoToPath(for pane: PaneViewModel? = nil) {
        if showCommandPalette {
            resignTextFirstResponderIfNeeded()
        }
        withAnimation(FolioMotion.panelSpring) {
            if showCommandPalette {
                showCommandPalette = false
            }
            if let pane {
                focusPane(pane)
                goToPathPaneID = pane.id
            } else {
                goToPathPaneID = activePane.id
            }
            goToPathSessionID = UUID()
            showGoToPath = true
        }
    }

    public func closeGoToPath() {
        resignTextFirstResponderIfNeeded()
        withAnimation(FolioMotion.panelSpring) {
            showGoToPath = false
            goToPathPaneID = nil
        }
    }

    public func closeCommandPalette() {
        resignTextFirstResponderIfNeeded()
        withAnimation(FolioMotion.panelSpring) {
            showCommandPalette = false
        }
    }

    public func toggleCommandPalette() {
        if showCommandPalette || showGoToPath {
            resignTextFirstResponderIfNeeded()
        }
        withAnimation(FolioMotion.panelSpring) {
            if !showCommandPalette && showGoToPath {
                showGoToPath = false
                goToPathPaneID = nil
            }
            showCommandPalette.toggle()
        }
    }

    @discardableResult
    public func performPathJump(
        rawInput: String,
        targetPane: PaneViewModel? = nil,
        allowFallbackToAncestor: Bool = false
    ) -> Bool {
        let pane = targetPane ?? goToPathTargetPane
        focusPane(pane)
        let resolution = PathJumpResolver.resolve(rawInput, baseDirectoryURI: pane.currentURI)

        switch resolution.kind {
        case .directory:
            guard let dest = resolution.destinationDirectoryURI ?? resolution.targetURI else {
                return false
            }
            if pane.isSpotlightMode { pane.isSpotlightMode = false }
            if !pane.filterQuery.isEmpty { pane.filterQuery = "" }
            if pane.activeTagFilter != nil { pane.activeTagFilter = nil }
            pane.navigate(to: dest, recordHistory: true)
            let name = Self.displayNameForPathJump(resolution: resolution, fallbackURI: dest)
            showToast("已前往目录「\(name)」")
            return true

        case .file:
            guard let dest = resolution.destinationDirectoryURI,
                  let highlight = resolution.highlightItemURI ?? resolution.targetURI else {
                return false
            }
            var enabledHidden = false
            if resolution.requiresShowingHiddenFiles && !showHiddenFiles {
                showHiddenFiles = true
                enabledHidden = true
            }
            pane.navigate(to: dest, recordHistory: true, highlightURI: highlight)
            let name = Self.displayNameForPathJump(resolution: resolution, fallbackURI: highlight)
            if enabledHidden {
                showToast("已开启显示隐藏文件，并定位高亮「\(name)」")
            } else {
                showToast("已定位并高亮「\(name)」")
            }
            return true

        case .remote:
            guard let uri = resolution.targetURI ?? resolution.destinationDirectoryURI else {
                return false
            }
            showToast("正在连接远程路径「\(uri.displayPath)」…")
            let router = self.router
            Task { [weak self, weak pane] in
                do {
                    let meta = try await router.metadata(for: uri)
                    guard let self, let pane else { return }
                    if meta.isDirectory {
                        pane.navigate(to: uri, recordHistory: true)
                        self.showToast("已前往远程目录「\(meta.name)」")
                    } else {
                        var enabledHidden = false
                        if (meta.isHidden || meta.name.hasPrefix(".")) && !self.showHiddenFiles {
                            self.showHiddenFiles = true
                            enabledHidden = true
                        }
                        let parent = uri.deletingLastPathComponent
                        pane.navigate(to: parent, recordHistory: true, highlightURI: uri)
                        if enabledHidden {
                            self.showToast("已开启显示隐藏文件，并定位远程文件「\(meta.name)」")
                        } else {
                            self.showToast("已定位远程文件「\(meta.name)」")
                        }
                    }
                } catch {
                    guard let pane else { return }
                    pane.navigate(to: uri, recordHistory: true)
                }
            }
            return true

        case .notFound:
            if allowFallbackToAncestor, let ancestor = resolution.destinationDirectoryURI {
                if pane.isSpotlightMode { pane.isSpotlightMode = false }
                if !pane.filterQuery.isEmpty { pane.filterQuery = "" }
                if pane.activeTagFilter != nil { pane.activeTagFilter = nil }
                pane.navigate(to: ancestor, recordHistory: true)
                let ancestorName = Self.displayNameForDirectory(ancestor)
                showToast("目标不存在，已前往最近上级目录「\(ancestorName)」")
                return true
            }
            return false
        }
    }

    private static func displayNameForPathJump(resolution: PathJumpResolution, fallbackURI: FileURI) -> String {
        if !resolution.displayName.isEmpty {
            return resolution.displayName
        }
        return displayNameForDirectory(fallbackURI)
    }

    private static func displayNameForDirectory(_ uri: FileURI) -> String {
        if uri.isLocal && uri.path == "/" {
            let rootName = FileManager.default.displayName(atPath: "/")
            return rootName.isEmpty ? "Macintosh HD" : rootName
        }
        let last = uri.lastPathComponent
        return last == "/" ? "Macintosh HD" : last
    }

    public var displayOptions: BrowserDisplayOptions {
        BrowserDisplayOptions(
            density: density,
            showTreeGuides: showTreeGuides,
            groupByKind: groupByKind,
            foldersFirst: foldersFirst,
            sortBy: sortBy,
            ascending: sortAscending,
            includeHidden: showHiddenFiles,
            dimFileExtension: dimFileExtension,
            enterOpensItem: shortcutManager.enterOpensItem,
            showGitStatus: true,
            showColorTags: true,
            showHierarchyToolbar: false
        )
    }

    public var currentVolumeFreeSpaceText: String? {
        let curPath = activePane.currentURI.isLocal ? activePane.currentURI.path : "/"
        let sorted = volumes.sorted { $0.uri.path.count > $1.uri.path.count }
        if let matched = sorted.first(where: { vol in
            let vp = vol.uri.path
            return curPath == vp || curPath.hasPrefix(vp == "/" ? "/" : vp + "/")
        }) {
            guard let free = matched.formattedAvailableSpace else { return nil }
            return "\(matched.name) 剩余 \(free)"
        }
        return volumes.first?.formattedAvailableSpace.map { "可用 \($0)" }
    }

    public func bridge(for pane: PaneViewModel) -> PaneActionBridge {
        if let existing = paneBridges[pane.id] {
            return existing
        }
        let bridge = PaneActionBridge(workspace: self, pane: pane)
        paneBridges[pane.id] = bridge
        return bridge
    }

    // MARK: - Temporary Artifact Lifecycle (Archive Workspaces & Working Copies)

    /// Reclaims expired or over-capacity temporary artifacts left behind by earlier sessions:
    /// materialized archive workspaces under `TMPDIR/FolioArchiveWorkspaces` and external working
    /// copies under `TMPDIR/FolioWorkingCopies`. Production launches this from `init` inside a
    /// detached utility task when `scheduleBackgroundWork` is enabled, so the launch scan and any
    /// candidate SHA-256 reads never run on the MainActor. The injectable roots/parameters keep
    /// the policy deterministic in tests; the function itself is `nonisolated` and can be called
    /// from any executor (existing unit tests call it synchronously).
    ///
    /// At launch no tab references a workspace yet, and age expiry follows the `maxAge` defaults
    /// (24h for workspaces, 7d for working copies), so this only removes genuinely stale history.
    /// Working copies registered as active for the session (``ArchiveWorkingCopy/activeWorkingCopyURLs``)
    /// are always protected, and externally modified copies are retained until the extreme age
    /// limit; `workingCopyActiveURLs` overrides the registry lookup for deterministic tests.
    @discardableResult
    public nonisolated static func performStartupTemporaryCleanup(
        workspaceDirectory: URL? = nil,
        workingCopiesDirectory: URL? = nil,
        now: Date = Date(),
        workspaceMaxCount: Int = ArchiveBrowseTarget.defaultWorkspaceMaxCount,
        workspaceMaxAge: TimeInterval = ArchiveBrowseTarget.defaultWorkspaceMaxAge,
        workspaceRecentGracePeriod: TimeInterval? = nil,
        workingCopyMaxCount: Int = ArchiveWorkingCopy.defaultWorkingCopyMaxCount,
        workingCopyMaxAge: TimeInterval = ArchiveWorkingCopy.defaultWorkingCopyMaxAge,
        workingCopyRecentGracePeriod: TimeInterval? = nil,
        workingCopyActiveURLs: Set<URL>? = nil
    ) -> (workspaces: [URL], workingCopies: [URL]) {
        let workspaces = ArchiveBrowseTarget.cleanupStaleWorkspaces(
            in: workspaceDirectory,
            maxCount: workspaceMaxCount,
            maxAge: workspaceMaxAge,
            recentGracePeriod: workspaceRecentGracePeriod,
            now: now
        )
        let activeWorkingCopies = workingCopyActiveURLs ?? ArchiveWorkingCopy.activeWorkingCopyURLs
        let workingCopies = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
            in: workingCopiesDirectory,
            maxCount: workingCopyMaxCount,
            maxAge: workingCopyMaxAge,
            recentGracePeriod: workingCopyRecentGracePeriod,
            now: now,
            activeURLs: activeWorkingCopies
        )
        return (workspaces, workingCopies)
    }

    /// Materialized archive workspace file URLs referenced by `tabs`: the current location and the
    /// back/forward history of both panes, so a workspace reachable through history stays active.
    static func materializedArchiveWorkspaceURLs(in tabs: [BrowserTab]) -> Set<URL> {
        var urls: Set<URL> = []
        func collect(_ uri: FileURI) {
            guard uri.isArchive, let hostPath = uri.archiveHostPath, !hostPath.isEmpty else { return }
            urls.insert(URL(fileURLWithPath: hostPath))
        }
        for tab in tabs {
            for pane in [tab.leftPane, tab.rightPane] {
                collect(pane.currentURI)
                pane.backStack.forEach(collect)
                pane.forwardStack.forEach(collect)
            }
        }
        return urls
    }

    /// Materialized archive workspaces currently reachable from open tabs/panes (current locations
    /// and back/forward history). Active registry entries are released when a tab closes and no
    /// remaining tab/history entry references its workspace.
    public func liveArchiveWorkspaceURLs() -> Set<URL> {
        Self.materializedArchiveWorkspaceURLs(in: tabs)
    }

    /// Releases active registry entries that were only referenced by `removedTabs`; workspaces
    /// still referenced by a remaining tab, pane, or history entry stay active.
    private func releaseArchiveWorkspacesReferenced(by removedTabs: [BrowserTab], remainingTabs: [BrowserTab]) {
        let live = Self.materializedArchiveWorkspaceURLs(in: remainingTabs)
        for url in Self.materializedArchiveWorkspaceURLs(in: removedTabs) where !live.contains(url) {
            ArchiveBrowseTarget.releaseActiveWorkspace(url)
        }
    }

    /// Releases active archive workspace references for archive URIs dropped from a pane's
    /// navigation history (back-stack trim or forward-stack clear). A workspace still referenced by
    /// any live tab/pane current URI or history stack (including another tab) stays active.
    private func releaseArchiveWorkspacesDiscardedFromHistory(_ discardedURIs: [FileURI]) {
        guard !discardedURIs.isEmpty else { return }
        let livePaths = Set(Self.materializedArchiveWorkspaceURLs(in: tabs).map {
            ($0.path as NSString).standardizingPath
        })
        for uri in discardedURIs where uri.isArchive {
            guard let hostPath = uri.archiveHostPath, !hostPath.isEmpty else { continue }
            let url = URL(fileURLWithPath: hostPath)
            let path = (url.path as NSString).standardizingPath
            guard !livePaths.contains(path) else { continue }
            ArchiveBrowseTarget.releaseActiveWorkspace(url)
        }
    }

    /// Opportunistically evicts expired / over-capacity archive workspaces that are inactive.
    /// Active workspaces are the union of the registry (kept in sync by materialization and tab
    /// close) and live tab references. `archiveWorkspaceCleanupHandler` lets tests observe the live
    /// set without touching the shared temp directory.
    private func cleanupArchiveWorkspacesOpportunistically(liveURLs: Set<URL>? = nil) {
        let live = liveURLs ?? Self.materializedArchiveWorkspaceURLs(in: tabs)
        if let archiveWorkspaceCleanupHandler {
            archiveWorkspaceCleanupHandler(live)
            return
        }
        let active = ArchiveBrowseTarget.activeWorkspaceURLs.union(live)
        ArchiveBrowseTarget.cleanupStaleWorkspaces(activeURLs: active)
    }

    /// Opportunistically evicts stale / over-capacity external working copies. Copies opened in
    /// this session are registered in `ArchiveWorkingCopy`'s active registry and passed to cleanup
    /// together with any explicit live URLs, so they are never reclaimed while the session may
    /// still hold them in an external app/editor. Recent and externally modified copies are
    /// protected by the cleanup policy itself.
    ///
    /// The active URL set (and test seams) are snapshotted on the MainActor. The real disk scan
    /// and any content hashing run in a detached utility task so opening a working copy never
    /// blocks the UI thread on directory enumeration or full-file hashes.
    /// `workingCopyCleanupHandler` lets tests observe the active set without touching the shared
    /// temp directory (called on the MainActor, preserving existing test semantics).
    private func cleanupWorkingCopiesOpportunistically(liveURLs: Set<URL> = []) {
        let active = liveURLs.union(ArchiveWorkingCopy.activeWorkingCopyURLs)
        let handler = workingCopyCleanupHandler
        let root = workingCopyCleanupRootDirectory
        let observer = workingCopyCleanupObserver
        if let handler {
            handler(active)
            return
        }
        Task.detached(priority: .utility) {
            let removed = ArchiveWorkingCopy.cleanupStaleWorkingCopies(
                in: root,
                activeURLs: active
            )
            observer?(active, removed)
        }
    }

    // MARK: - Tab & Dual-Pane Management

    public func openNewTab(uri: FileURI? = nil, highlightURIs: [FileURI] = []) {
        let target = uri ?? activePane.currentURI
        let rightDefault = FileURI.file(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path)
        let tab = BrowserTab(leftURI: target, rightURI: rightDefault, isDualPane: false, router: router)
        configureTabPanes(tab)
        tabs.append(tab)
        activeTabID = tab.id
        tab.leftPane.navigate(to: target, recordHistory: false, highlightURIs: highlightURIs)
        syncTerminalToActivePane()
    }

    public func openInNewTab(uri: FileURI) {
        openNewTab(uri: uri)
        showToast("已在新标签页打开「\(uri.lastPathComponent)」")
    }

    public func switchToTab(id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        activeTabID = id
        syncTerminalToActivePane()
    }

    public func switchToTab(index: Int) {
        guard tabs.indices.contains(index) else { return }
        switchToTab(id: tabs[index].id)
    }

    public func selectPreviousTab() {
        guard tabs.count > 1, let idx = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        let prev = (idx - 1 + tabs.count) % tabs.count
        switchToTab(index: prev)
    }

    public func selectNextTab() {
        guard tabs.count > 1, let idx = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        let next = (idx + 1) % tabs.count
        switchToTab(index: next)
    }

    private static let maxClosedTabs = 50

    public var canCloseAllTabs: Bool {
        tabs.count > 1 || activeTab.isDualPane || activeTab.leftPane.currentURI != .homeDirectory
    }

    public func canCloseTabsToRight(of tabID: UUID) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return false }
        return idx < tabs.count - 1
    }

    private func recordClosedTabs(_ removed: [BrowserTab]) {
        let removedPaneIDs = Set(removed.flatMap { [$0.leftPane.id, $0.rightPane.id] })
        for tab in removed {
            closedTabs.append(ClosedTabSnapshot(
                leftURI: tab.leftPane.currentURI,
                rightURI: tab.rightPane.currentURI,
                isDualPane: tab.isDualPane
            ))
            // Detach both panes before dropping the tab: cancels in-flight loads/git/spotlight
            // tasks, stops directory watching, clears callbacks, and removes the action bridges so
            // nothing keeps a closed BrowserTab / PaneViewModel graph alive.
            tab.leftPane.tearDown()
            tab.rightPane.tearDown()
            paneBridges.removeValue(forKey: tab.leftPane.id)
            paneBridges.removeValue(forKey: tab.rightPane.id)
        }
        // Never retain closed panes as archive-materialization targets; cancel materialization
        // that no longer has any live target pane.
        if !removedPaneIDs.isEmpty {
            for paneID in removedPaneIDs {
                currentArchiveTokenByPaneID.removeValue(forKey: paneID)
            }
            var emptiedSources: [FileURI] = []
            var updatedTargets: [FileURI: [PendingArchiveTarget]] = [:]
            for (sourceURI, targets) in archiveBrowseTargets {
                let remaining = targets.filter { record in
                    !removedPaneIDs.contains(record.paneID) && record.pane != nil
                }
                if remaining.isEmpty {
                    emptiedSources.append(sourceURI)
                } else if remaining.count != targets.count {
                    updatedTargets[sourceURI] = remaining
                }
            }
            for sourceURI in emptiedSources {
                archiveBrowseTargets.removeValue(forKey: sourceURI)
                if let record = archiveBrowseTasks.removeValue(forKey: sourceURI) {
                    record.task.cancel()
                }
                isLoadingArchive.remove(sourceURI)
            }
            for (sourceURI, targets) in updatedTargets {
                archiveBrowseTargets[sourceURI] = targets
            }
        }
        let overflow = closedTabs.count - Self.maxClosedTabs
        if overflow > 0 {
            closedTabs.removeFirst(overflow)
        }

        // Materialized archive workspaces are disposable: release active references that were
        // only reachable from the closed tabs (keeping workspaces still referenced by a remaining
        // tab, pane, or back/forward history entry), then opportunistically evict expired /
        // over-capacity inactive workspaces.
        let removedTabIDs = Set(removed.map(\.id))
        let remainingTabs = tabs.filter { !removedTabIDs.contains($0.id) }
        releaseArchiveWorkspacesReferenced(by: removed, remainingTabs: remainingTabs)
        cleanupArchiveWorkspacesOpportunistically(
            liveURLs: Self.materializedArchiveWorkspaceURLs(in: remainingTabs)
        )
    }

    public func closeTab(id: UUID) {
        guard tabs.count > 1, let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: idx)
        recordClosedTabs([removed])

        if activeTabID == id {
            let nextIdx = max(0, idx - 1)
            activeTabID = tabs[nextIdx].id
            syncTerminalToActivePane()
        }
    }

    public func closeActiveTab() {
        closeTab(id: activeTabID)
    }

    public func closeOtherTabs(keeping keepTabID: UUID? = nil) {
        let targetID = keepTabID ?? activeTabID
        guard tabs.count > 1, let keptTab = tabs.first(where: { $0.id == targetID }) else { return }
        let removed = tabs.filter { $0.id != targetID }
        guard !removed.isEmpty else { return }
        recordClosedTabs(removed)
        tabs = [keptTab]
        activeTabID = keptTab.id
        syncTerminalToActivePane()
        showToast("已关闭 \(removed.count) 个其他标签页")
    }

    public func closeTabsToRight(of tabID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }), idx < tabs.count - 1 else { return }
        let removed = Array(tabs[(idx + 1)...])
        tabs.removeSubrange((idx + 1)...)
        recordClosedTabs(removed)
        if !tabs.contains(where: { $0.id == activeTabID }) {
            activeTabID = tabID
            syncTerminalToActivePane()
        }
        showToast("已关闭右侧 \(removed.count) 个标签页")
    }

    public func closeAllTabs() {
        guard canCloseAllTabs else { return }
        let closedCount = tabs.count
        recordClosedTabs(tabs)
        let downloadsURI = FileURI.file(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path)
        let freshTab = BrowserTab(leftURI: .homeDirectory, rightURI: downloadsURI, isDualPane: false, router: router)
        configureTabPanes(freshTab)
        tabs = [freshTab]
        activeTabID = freshTab.id
        freshTab.leftPane.navigate(to: .homeDirectory, recordHistory: false)
        syncTerminalToActivePane()
        showToast("已关闭全部标签页（\(closedCount) 个）")
    }

    public func reopenClosedTab() {
        guard let snap = closedTabs.popLast() else {
            showToast("没有可恢复的已关闭标签页")
            return
        }
        let tab = BrowserTab(leftURI: snap.leftURI, rightURI: snap.rightURI, isDualPane: snap.isDualPane, router: router)
        configureTabPanes(tab)
        tabs.append(tab)
        activeTabID = tab.id
        tab.leftPane.navigate(to: snap.leftURI, recordHistory: false)
        if snap.isDualPane {
            tab.rightPane.navigate(to: snap.rightURI, recordHistory: false)
        }
        syncTerminalToActivePane()
        showToast("已恢复标签页「\(tab.title)」")
    }

    public func toggleDualPane() {
        let tab = activeTab
        tab.isDualPane.toggle()
        if tab.isDualPane {
            if tab.rightPane.rawItems.isEmpty {
                tab.rightPane.navigate(to: tab.rightPane.currentURI, recordHistory: false)
            }
        } else {
            tab.activeSide = .left
        }
        syncTerminalToActivePane()
    }

    public func toggleActivePaneSide() {
        guard activeTab.isDualPane else { return }
        activeTab.activeSide = activeTab.activeSide == .left ? .right : .left
        syncTerminalToActivePane()
    }

    public func focusPane(_ pane: PaneViewModel) {
        guard let tab = tabs.first(where: { $0.leftPane.id == pane.id || $0.rightPane.id == pane.id }) else { return }
        activeTabID = tab.id
        let newSide: PaneSide = (tab.rightPane.id == pane.id && tab.isDualPane) ? .right : .left
        if tab.activeSide != newSide {
            tab.activeSide = newSide
            syncTerminalToActivePane()
        }
    }

    public func openInOtherPane(uri: FileURI) {
        let tab = activeTab
        if !tab.isDualPane {
            tab.isDualPane = true
        }
        let targetSide: PaneSide = tab.activeSide == .left ? .right : .left
        let targetPane = targetSide == .left ? tab.leftPane : tab.rightPane
        tab.activeSide = targetSide
        targetPane.navigate(to: uri, recordHistory: true)
        syncTerminalToActivePane()
        showToast("已在双栏另一侧打开「\(uri.lastPathComponent)」")
    }

    // MARK: - Window Summon & External NSFileViewer Reveal Support

    /// Brings an existing main browser window (visible or minimized in the Dock) to front,
    /// or reopens the SwiftUI `main-browser` Window scene when the user previously closed
    /// the window while Folio stayed alive in the Dock.
    @discardableResult
    public func summonOrOpenMainWindow() -> Bool {
        // Headless (unit test / diagnostic) processes may not have an NSApplication instance yet.
        guard let application = NSApp else { return false }
        application.unhide(nil)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        application.activate()

        if let win = MainBrowserWindowMatcher.selectBestWindow(from: application.windows) {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            win.orderFrontRegardless()
            application.activate()
            return true
        }

        if let openMainWindowHandler {
            openMainWindowHandler()
            DispatchQueue.main.async {
                NSApp.unhide(nil)
                NSRunningApplication.current.activate(options: [.activateAllWindows])
                NSApp.activate()
                if let win = MainBrowserWindowMatcher.selectBestWindow(from: NSApp.windows) {
                    if win.isMiniaturized {
                        win.deminiaturize(nil)
                    }
                    win.makeKeyAndOrderFront(nil)
                    win.orderFrontRegardless()
                    NSApp.activate()
                }
            }
            return true
        }
        return false
    }

    public func openOrFocusTabForExternalReveal(uri: FileURI, highlightURIs: [FileURI] = []) {
        var matched: (tab: BrowserTab, side: PaneSide)?
        if activeTab.activePane.currentURI == uri {
            matched = (activeTab, activeTab.activePane.side)
        } else if let tab = tabs.first(where: { $0.activePane.currentURI == uri }) {
            matched = (tab, tab.activePane.side)
        } else {
            for tab in tabs {
                if tab.leftPane.currentURI == uri {
                    matched = (tab, .left)
                    break
                }
                if tab.isDualPane && tab.rightPane.currentURI == uri {
                    matched = (tab, .right)
                    break
                }
            }
        }

        if let (matchedTab, matchedSide) = matched {
            activeTabID = matchedTab.id
            matchedTab.activeSide = matchedSide
            syncTerminalToActivePane()
            if !highlightURIs.isEmpty {
                let matchedPane = matchedSide == .right ? matchedTab.rightPane : matchedTab.leftPane
                if matchedPane.isSpotlightMode {
                    matchedPane.isSpotlightMode = false
                }
                if !matchedPane.filterQuery.isEmpty {
                    matchedPane.filterQuery = ""
                }
                if matchedPane.activeTagFilter != nil {
                    matchedPane.activeTagFilter = nil
                }
                matchedPane.navigate(to: uri, recordHistory: false, highlightURIs: highlightURIs)
            }
        } else {
            openNewTab(uri: uri, highlightURIs: highlightURIs)
        }
    }

    public func revealExternalURLs(_ urls: [URL]) {
        let fileURLs = urls.filter(\.isFileURL).map(\.standardizedFileURL)
        guard !fileURLs.isEmpty else { return }
        summonOrOpenMainWindow()

        enum RevealGroup {
            case folder(FileURI)
            case files(parent: FileURI, items: [FileURI])
        }

        var groups: [RevealGroup] = []
        var parentGroupIndex: [FileURI: Int] = [:]

        for url in fileURLs {
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            let isPackage = exists && isDir.boolValue && NSWorkspace.shared.isFilePackage(atPath: url.path)
            let openAsFolder = exists && isDir.boolValue && !isPackage

            if !openAsFolder && url.lastPathComponent.hasPrefix(".") && !showHiddenFiles {
                showHiddenFiles = true
            }

            if openAsFolder {
                groups.append(.folder(FileURI.fileURL(url)))
            } else {
                let parent = FileURI.fileURL(url.deletingLastPathComponent())
                let fileURI = FileURI.fileURL(url)
                if let existingIdx = parentGroupIndex[parent],
                   case .files(let existingParent, var existingItems) = groups[existingIdx] {
                    if !existingItems.contains(fileURI) {
                        existingItems.append(fileURI)
                    }
                    groups[existingIdx] = .files(parent: existingParent, items: existingItems)
                } else {
                    parentGroupIndex[parent] = groups.count
                    groups.append(.files(parent: parent, items: [fileURI]))
                }
            }
        }

        for group in groups {
            switch group {
            case .folder(let folderURI):
                openOrFocusTabForExternalReveal(uri: folderURI)
            case .files(let parent, let items):
                openOrFocusTabForExternalReveal(uri: parent, highlightURIs: items)
            }
        }
    }

    // MARK: - Core File Operations

    /// Notice shown whenever an external app/editor opens a materialized temporary working copy:
    /// edits are applied only to that temporary copy and are never written back to the original
    /// archive entry or remote file.
    public static let workingCopyToast = "已以临时副本打开（修改不会写回原压缩包）"
    /// Working-copy notice for remote files (SFTP/WebDAV/S3/SMB): edits stay in the temporary copy.
    public static let workingCopyRemoteToast = "已以临时副本打开（修改不会写回原远程文件）"
    /// Working-copy notice for selections mixing archive members and remote files.
    public static let workingCopyMixedToast = "已以临时副本打开（修改不会写回原压缩包或远程文件）"
    /// Notice shown when a new transfer enqueue is rejected because an in-app update has paused
    /// admissions for its replace/relaunch window (no job is created, no success toast/refresh).
    public static let updateRelaunchEnqueuePausedToast = "正在准备安装更新，已暂停接受新的传输任务"

    /// Source-specific working-copy notice. Archive members, remote files, and mixed selections
    /// get distinct wording; local URIs are edited in place and ignored. Empty/local-only input
    /// falls back to the archive-only constant.
    public static func workingCopyToast(for uris: [FileURI]) -> String {
        var hasArchive = false
        var hasRemote = false
        for uri in uris {
            if uri.isArchive {
                hasArchive = true
            } else if uri.isRemote {
                hasRemote = true
            }
        }
        switch (hasArchive, hasRemote) {
        case (true, true):
            return workingCopyMixedToast
        case (false, true):
            return workingCopyRemoteToast
        default:
            return workingCopyToast
        }
    }

    public func openItem(_ item: FileItem, in pane: PaneViewModel? = nil) {
        let targetPane = pane ?? activePane
        if item.isDirectory {
            targetPane.navigate(to: item.uri, recordHistory: true)
            return
        }
        if item.isArchive && doubleClickOpensArchive {
            browseArchive(item, in: targetPane)
            return
        }
        if let localURL = item.uri.localFileURL {
            NSWorkspace.shared.open(localURL)
        } else {
            // Archive members and remote files are streamed into an independent working copy
            // (never the shared read-only preview cache) before handing them to the system. The
            // copy is temporary: edits made by the external app are never written back to the
            // original archive/remote file, so the success toast states this explicitly.
            Task {
                do {
                    let workingURL = try await self.makeWorkingCopy(for: item.uri)
                    // Register before handing the copy to the external app so a cleanup pass
                    // triggered by a concurrent open cannot reclaim the copy that was just opened.
                    ArchiveWorkingCopy.registerActiveWorkingCopy(workingURL)
                    if self.launchExternally(url: workingURL, editor: nil) {
                        self.showToast(Self.workingCopyToast(for: [item.uri]))
                    } else {
                        ArchiveWorkingCopy.unregisterActiveWorkingCopy(workingURL)
                        self.showToast("无法打开文件：未找到可打开该文件的应用")
                    }
                } catch {
                    self.showToast("无法打开文件：\(error.localizedDescription)")
                }
                self.cleanupWorkingCopiesOpportunistically()
            }
        }
    }

    public func browseArchive(_ item: FileItem, in pane: PaneViewModel? = nil) {
        let targetPane = pane ?? activePane

        // 1) Local archive file: addressable directly as `archive://<host>!/`, no copy needed.
        if item.uri.isLocal, let localPath = item.uri.localFileURL?.path {
            let archiveURI = FileURI.archive(filePath: localPath, innerPath: "")
            // A direct local archive open is a newer request for this pane and supersedes any
            // in-flight remote archive expectation for it.
            currentArchiveTokenByPaneID.removeValue(forKey: targetPane.id)
            targetPane.navigate(to: archiveURI, recordHistory: true)
            showToast("已以虚拟目录直读压缩包「\(item.name)」")
            return
        }

        // 2) Remote archive file or archive nested inside another archive: raw
        //    `archive://outer!/inner.zip` / remote archive URIs are NOT addressable by the archive
        //    provider, so stream the archive to a managed local file first and browse that root.
        guard item.isArchive else { return }
        let sourceURI = item.uri

        if archiveBrowseTasks[sourceURI] != nil {
            // Deduplicate concurrent clicks on the same archive: reuse the in-flight materialization
            // and refresh this pane's expectation (current navigation epoch + fresh request token)
            // so a re-click after navigating away still navigates when the archive is ready.
            registerArchiveTarget(pane: targetPane, for: sourceURI)
            showToast("正在加载压缩包「\(item.name)」…")
            return
        }

        registerArchiveTarget(pane: targetPane, for: sourceURI)
        isLoadingArchive.insert(sourceURI)
        showToast("正在加载压缩包「\(item.name)」…")

        let materializationHandler = archiveMaterializationHandler
        let router = self.router
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let materializedURL: URL
                if let materializationHandler {
                    materializedURL = try await materializationHandler(sourceURI)
                } else {
                    materializedURL = try await ArchiveBrowseTarget.materializeArchiveForBrowsing(
                        uri: sourceURI,
                        router: router
                    )
                }
                // Ownership check BEFORE touching any shared task/target/loading state: a newer
                // task for the same source supersedes this one, so release only this task's own
                // materialized workspace and leave the new task untouched.
                guard self.isCurrentArchiveTask(sourceURI: sourceURI, taskID: taskID) else {
                    ArchiveBrowseTarget.releaseActiveWorkspace(materializedURL)
                    return
                }
                let rootURI = ArchiveBrowseTarget.archiveRootURI(forMaterializedArchive: materializedURL)
                // Registered by `materializeArchiveForBrowsing`; registering again makes the
                // app-level ownership explicit and idempotent (test seams may not register).
                ArchiveBrowseTarget.registerActiveWorkspace(materializedURL)
                let targets = self.archiveBrowseTargets.removeValue(forKey: sourceURI) ?? []
                self.archiveBrowseTasks.removeValue(forKey: sourceURI)
                self.isLoadingArchive.remove(sourceURI)
                if Task.isCancelled {
                    // The requesting tab(s) closed while materializing: no pane will ever reference
                    // this workspace, so drop its active reference (stale cleanup reclaims it).
                    self.consumeArchiveTokens(for: targets)
                    ArchiveBrowseTarget.releaseActiveWorkspace(materializedURL)
                    return
                }
                let validTargets = self.validArchiveTargets(for: targets)
                // Consume this archive's expectations. Skipped panes that already moved on to a
                // newer archive expectation keep their newer token.
                self.consumeArchiveTokens(for: targets)
                guard !validTargets.isEmpty else {
                    // Every requesting pane navigated away, was superseded by a newer archive
                    // request, or was closed while materializing: skip stale panes silently and
                    // release the unused workspace reference (no success toast).
                    ArchiveBrowseTarget.releaseActiveWorkspace(materializedURL)
                    return
                }
                for target in validTargets {
                    guard let pane = target.pane else { continue }
                    pane.navigate(to: rootURI, recordHistory: true)
                }
                self.showToast("已以虚拟目录直读压缩包「\(item.name)」")
                self.cleanupArchiveWorkspacesOpportunistically()
            } catch {
                // A superseded task's failure must stay silent and must not clear the newer task's
                // targets/loading state or surface a stale error toast.
                guard self.isCurrentArchiveTask(sourceURI: sourceURI, taskID: taskID) else { return }
                let targets = self.archiveBrowseTargets.removeValue(forKey: sourceURI) ?? []
                self.archiveBrowseTasks.removeValue(forKey: sourceURI)
                self.isLoadingArchive.remove(sourceURI)
                self.consumeArchiveTokens(for: targets)
                // A cancellation caused by closing the tab that requested the archive browse must
                // not surface a failure toast (the user deliberately closed the tab).
                if Task.isCancelled { return }
                self.showToast("无法打开压缩包「\(item.name)」：\(error.localizedDescription)")
            }
        }
        archiveBrowseTasks[sourceURI] = ArchiveBrowseTaskRecord(id: taskID, task: task)
    }

    /// Whether `taskID` is still the registered owner of the in-flight materialization for
    /// `sourceURI`. A closed tab, newer task, or completed task all make an older task non-owner.
    private func isCurrentArchiveTask(sourceURI: FileURI, taskID: UUID) -> Bool {
        archiveBrowseTasks[sourceURI]?.id == taskID
    }

    /// Registers (or refreshes) `pane`'s expectation for an in-flight archive materialization:
    /// records the pane's current navigation epoch and installs a fresh request token as the
    /// pane's current archive expectation, superseding any older in-flight archive request.
    private func registerArchiveTarget(pane: PaneViewModel, for sourceURI: FileURI) {
        let token = UUID()
        let target = PendingArchiveTarget(
            pane: pane,
            navigationEpoch: pane.navigationEpoch,
            token: token
        )
        var targets = archiveBrowseTargets[sourceURI] ?? []
        targets.removeAll { $0.paneID == pane.id }
        targets.append(target)
        archiveBrowseTargets[sourceURI] = targets
        currentArchiveTokenByPaneID[pane.id] = token
    }

    /// Clears this archive request's token from panes that still point at it. Panes whose current
    /// token belongs to a newer archive request are left untouched.
    private func consumeArchiveTokens(for targets: [PendingArchiveTarget]) {
        for target in targets where currentArchiveTokenByPaneID[target.paneID] == target.token {
            currentArchiveTokenByPaneID.removeValue(forKey: target.paneID)
        }
    }

    /// Pending targets that are still valid when a materialization completes: the pane must still
    /// be alive in `tabs`, not torn down, at the recorded navigation epoch, and this request's
    /// token must still be the pane's current archive expectation.
    private func validArchiveTargets(for targets: [PendingArchiveTarget]) -> [PendingArchiveTarget] {
        let livePaneIDs = Set(tabs.flatMap { [$0.leftPane.id, $0.rightPane.id] })
        return targets.filter { target in
            guard let pane = target.pane,
                  livePaneIDs.contains(target.paneID),
                  pane.id == target.paneID,
                  !pane.isDetached,
                  pane.navigationEpoch == target.navigationEpoch,
                  currentArchiveTokenByPaneID[target.paneID] == target.token else {
                return false
            }
            return true
        }
    }

    public func copyAbsolutePaths(_ uris: [FileURI], shellEscaped: Bool) {
        let targets = uris.isEmpty ? [activePane.currentURI] : uris
        cutboard.copyPaths(targets, shellEscaped: shellEscaped)
        if targets.count == 1 {
            let text = shellEscaped ? targets[0].shellEscapedPath : targets[0].displayPath
            showToast("已复制\(shellEscaped ? " Shell " : "绝对")路径：\(text)")
        } else {
            showToast("已复制 \(targets.count) 项\(shellEscaped ? " Shell " : "绝对")路径")
        }
    }

    public func cutItems(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        let uris = items.map(\.uri)
        // Validate BEFORE touching the cutboard: read-only archive entries (and any other
        // non-movable provider) must never enter ghost-cut state, and a rejected cut must leave
        // any existing cut/copy state untouched.
        guard router.canCut(uris: uris) else {
            showToast(Self.uncuttableSelectionToast(for: items, router: router))
            return
        }
        cutboard.cut(uris)
        showToast("已剪切 \(items.count) 项 · 切至目标目录按 ⌘V 移动，Esc 取消")
    }

    /// Whether the active pane's current selection can enter cut (move) state.
    /// Read-only archive entries (and mixed selections containing them) are not movable.
    public var canCutSelection: Bool {
        canCut(activePane.selectedItems)
    }

    /// Whether every given item can be cut/moved. Empty selections are not cuttable.
    public func canCut(_ items: [FileItem]) -> Bool {
        router.canCut(uris: items.map(\.uri))
    }

    /// User-facing explanation for a rejected cut, distinguishing an archive-only selection from
    /// a mixed selection that contains non-movable items.
    static func uncuttableSelectionToast(for items: [FileItem], router: VFSRouter) -> String {
        let blocked = items.filter { !router.capabilities(for: $0.uri).contains(.move) }
        let archiveOnly = !blocked.isEmpty
            && blocked.count == items.count
            && blocked.allSatisfy { $0.uri.isArchive }
        if archiveOnly {
            return "只读压缩包内文件不支持剪切，请使用复制"
        }
        return "所选项目中包含不支持移动/剪切的项目（如只读压缩包），请使用复制"
    }

    public func copyItems(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        cutboard.copy(items.map(\.uri))
        showToast("已复制 \(items.count) 项到剪贴板")
    }

    public func paste(into destinationURI: FileURI? = nil) {
        let targetDir = destinationURI ?? activePane.currentURI
        guard router.capabilities(for: targetDir).contains(.write) else {
            showToast("当前目录为只读文件系统，无法粘贴")
            return
        }
        guard let jobID = transferEngine.pasteFromCutboard(to: targetDir) else {
            if transferEngine.isAcceptingNewEnqueues {
                showToast("剪贴板中没有可粘贴的文件")
            } else {
                showToast(Self.updateRelaunchEnqueuePausedToast)
            }
            return
        }
        let isMove = cutboard.isCutting
        showToast(isMove ? "正在移动剪切项…" : "已加入传输队列")
        refreshAfterJob(jobID)
    }

    public func cancelCut() {
        guard cutboard.isCutting else { return }
        cutboard.cancelCut()
        showToast("已取消剪切")
    }

    public func duplicateItems(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        let jobIDs = transferEngine.enqueueDuplicate(sources: items.map(\.uri))
        guard !jobIDs.isEmpty else {
            if !transferEngine.isAcceptingNewEnqueues {
                showToast(Self.updateRelaunchEnqueuePausedToast)
            }
            return
        }
        showToast("正在创建 \(items.count) 项副本…")
        for id in jobIDs {
            refreshAfterJob(id)
        }
    }

    public func createNewFolder(in parentURI: FileURI? = nil, targetPane: PaneViewModel? = nil) {
        let pane = targetPane ?? activePane
        let dir = parentURI ?? pane.currentURI
        guard router.capabilities(for: dir).contains(.createDirectory) else {
            showToast("当前目录不支持新建文件夹")
            return
        }
        let router = self.router
        Task {
            let baseURI = dir.appendingPathComponent("新建文件夹", isDirectory: true)
            let finalURI: FileURI
            do {
                finalURI = try await Self.resolveUniqueURI(baseURI: baseURI, isDirectory: true, router: router)
            } catch {
                // A failed existence probe (timeout, auth, permission) must abort creation instead
                // of assuming the candidate name is free and potentially overwriting an item.
                await MainActor.run {
                    self.showToast("新建文件夹失败：无法确认目标名称是否可用（\(error.localizedDescription)）")
                }
                return
            }
            do {
                try await self.undoManager.performCreateDirectory(at: finalURI)
                await MainActor.run {
                    self.invalidateFolderSizes(for: [finalURI])
                    self.reloadVisiblePanes(matching: dir)
                    pane.selectedURIs = [finalURI]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        pane.sendCommand(.beginInlineRename(finalURI))
                    }
                    self.showToast("已新建文件夹「\(finalURI.lastPathComponent)」")
                }
            } catch {
                await MainActor.run {
                    self.showToast("新建文件夹失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func createNewFile(in parentURI: FileURI? = nil, template: NewFileTemplateKind, targetPane: PaneViewModel? = nil) {
        let pane = targetPane ?? activePane
        let dir = parentURI ?? pane.currentURI
        guard router.capabilities(for: dir).contains(.write) else {
            showToast("当前目录为只读，无法新建文件")
            return
        }
        let router = self.router
        Task {
            let baseURI = dir.appendingPathComponent(template.defaultFilename, isDirectory: false)
            let finalURI: FileURI
            do {
                finalURI = try await Self.resolveUniqueURI(baseURI: baseURI, isDirectory: false, router: router)
            } catch {
                // Never treat a failed probe as "name is free": abort and tell the user why.
                await MainActor.run {
                    self.showToast("新建文件失败：无法确认目标名称是否可用（\(error.localizedDescription)）")
                }
                return
            }
            do {
                try await self.undoManager.performCreateFile(at: finalURI, contents: template.defaultContents)
                if template == .shellScript, let local = finalURI.localFileURL {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: local.path)
                }
                await MainActor.run {
                    self.invalidateFolderSizes(for: [finalURI])
                    self.reloadVisiblePanes(matching: dir)
                    pane.selectedURIs = [finalURI]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        pane.sendCommand(.beginInlineRename(finalURI))
                    }
                    self.showToast("已新建「\(finalURI.lastPathComponent)」")
                }
            } catch {
                await MainActor.run {
                    self.showToast("新建文件失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// Resolves a collision-free URI for a new file/folder using the three-state `probeItem` API.
    /// A probe failure throws so callers abort creation instead of mistaking a timeout/auth error
    /// for "name is free" and overwriting an existing item.
    nonisolated static func resolveUniqueURI(baseURI: FileURI, isDirectory: Bool, router: VFSRouter) async throws -> FileURI {
        if try await router.probeItem(at: baseURI) == nil {
            return baseURI
        }
        return try await ConflictResolver.uniqueKeepBothURIThrowing(for: baseURI, isDirectory: isDirectory) { candidate in
            try await router.probeItem(at: candidate) != nil
        }
    }

    public func renameItem(_ item: FileItem, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.name else { return }
        let destURI = item.uri.deletingLastPathComponent.appendingPathComponent(trimmed, isDirectory: item.isDirectory)
        Task {
            do {
                try await self.undoManager.performRename(from: item.uri, to: destURI)
                await MainActor.run {
                    self.invalidateFolderSizes(for: [item.uri, destURI])
                    self.reloadAllVisiblePanes()
                    self.activePane.selectedURIs = [destURI]
                    self.showToast("已重命名为「\(trimmed)」")
                }
            } catch {
                await MainActor.run {
                    self.showToast("重命名失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func trashItems(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        Task { [weak self] in
            _ = await self?.trashItemsAsync(items)
        }
    }

    /// Async-testable entry point for Cmd+Delete / "移至废纸篓".
    ///
    /// Delegates to `TrashCoordinator`: items on storage with a Trash are moved to the macOS Trash
    /// (undoable); items on remote VFS providers or mounted volumes without a Trash NEVER silently
    /// fall back to permanent deletion — the user must confirm an explicit permanent-delete prompt,
    /// and declining performs zero operations and shows no success toast.
    ///
    /// - Returns the coordinator outcome for `.completed` / `.cancelled`, or `nil` when the request
    ///   failed (a failure toast has already been shown).
    @discardableResult
    public func trashItemsAsync(_ items: [FileItem]) async -> TrashOutcome? {
        guard !items.isEmpty else { return .empty }
        let uris = items.map(\.uri)
        let uniqueCount = Set(uris).count
        let coordinator = TrashCoordinator(router: router, undoManager: undoManager)
        do {
            let outcome = try await coordinator.trash(uris: uris) { [weak self] unsupportedURIs, volumeName in
                guard let self else { return false }
                return await self.confirmPermanentDeletion(for: unsupportedURIs, volumeName: volumeName)
            }
            switch outcome {
            case .empty:
                return .empty
            case .cancelled:
                // User declined the permanent-delete prompt: nothing was touched, so do not reload
                // and never show a "moved to Trash" / "deleted" success toast.
                return .cancelled
            case .completed(let records, let permanentlyDeletedCount):
                invalidateFolderSizes(for: uris)
                reloadAllVisiblePanes()
                let trashedCount = max(0, uniqueCount - permanentlyDeletedCount)
                showToast(Self.trashOutcomeToast(
                    trashedCount: trashedCount,
                    permanentlyDeletedCount: permanentlyDeletedCount,
                    hasUndoRecords: !records.isEmpty
                ))
                return outcome
            }
        } catch TrashCoordinatorError.partialPermanentDeletion(let deletedCount, let underlying) {
            // Some unsupported items were already permanently deleted before a later delete failed.
            invalidateFolderSizes(for: uris)
            reloadAllVisiblePanes()
            let partial = TrashCoordinatorError.partialPermanentDeletion(
                deletedCount: deletedCount,
                underlying: underlying
            )
            showToast(partial.errorDescription ?? "已永久删除 \(deletedCount) 项，但后续删除失败：\(underlying)")
            return nil
        } catch is CancellationError {
            invalidateFolderSizes(for: uris)
            reloadAllVisiblePanes()
            return nil
        } catch {
            invalidateFolderSizes(for: uris)
            reloadAllVisiblePanes()
            showToast("移至废纸篓失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// Builds an accurate toast for a completed trash request: "已移至废纸篓" is used only for items
    /// that were actually trashed, "已永久删除" only for explicitly confirmed permanent deletions,
    /// and the ⌘Z undo hint appears only when Trash records exist.
    static func trashOutcomeToast(
        trashedCount: Int,
        permanentlyDeletedCount: Int,
        hasUndoRecords: Bool
    ) -> String {
        if trashedCount == 0 && permanentlyDeletedCount == 0 {
            return "未删除任何项目"
        }
        if trashedCount == 0 {
            return "已永久删除 \(permanentlyDeletedCount) 项"
        }
        if permanentlyDeletedCount == 0 {
            return hasUndoRecords
                ? "已移至废纸篓（\(trashedCount) 项，按 ⌘Z 可撤销）"
                : "已移至废纸篓（\(trashedCount) 项）"
        }
        let base = "已永久删除 \(permanentlyDeletedCount) 项，已移至废纸篓 \(trashedCount) 项"
        return hasUndoRecords ? "\(base)（废纸篓项目可按 ⌘Z 撤销）" : base
    }

    private func confirmPermanentDeletion(for uris: [FileURI], volumeName: String) async -> Bool {
        if let handler = confirmPermanentDeleteHandler {
            return await handler(uris, volumeName)
        }
        return Self.presentPermanentDeleteAlert(for: uris, volumeName: volumeName)
    }

    /// Text used by the permanent-delete confirmation for items whose storage has no Trash.
    static func permanentDeleteConfirmationText(
        for uris: [FileURI],
        volumeName: String
    ) -> (message: String, informative: String) {
        let target = uris.count == 1
            ? "「\(uris[0].lastPathComponent)」"
            : "这 \(uris.count) 个项目"
        let message = "「\(volumeName)」不支持废纸篓，是否立即永久删除\(target)？"
        let informative = "该位置没有可用的系统废纸篓（远程文件系统或不支持废纸篓的宗卷）。选择「立即删除」将直接永久删除项目，无法通过 ⌘Z 撤销；选择「取消」不会删除任何内容。"
        return (message, informative)
    }

    private static func presentPermanentDeleteAlert(for uris: [FileURI], volumeName: String) -> Bool {
        let text = permanentDeleteConfirmationText(for: uris, volumeName: volumeName)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.message
        alert.informativeText = text.informative
        alert.addButton(withTitle: "立即删除")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func deletePermanently(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        Task { [weak self] in
            _ = await self?.deletePermanentlyAsync(items)
        }
    }

    /// Async-testable entry point for the explicit "立即永久删除…" action. Always asks for
    /// confirmation first; returns the number of deleted items, or `nil` when cancelled / nothing
    /// was deleted.
    @discardableResult
    public func deletePermanentlyAsync(_ items: [FileItem]) async -> Int? {
        guard !items.isEmpty else { return 0 }
        guard await confirmDeletePermanently(for: items) else { return nil }

        var deletedCount = 0
        do {
            for item in items {
                try await router.deletePermanently(itemAt: item.uri)
                deletedCount += 1
            }
            invalidateFolderSizes(for: items.map(\.uri))
            reloadAllVisiblePanes()
            showToast("已永久删除 \(deletedCount) 项")
            return deletedCount
        } catch {
            invalidateFolderSizes(for: items.map(\.uri))
            reloadAllVisiblePanes()
            if deletedCount > 0 {
                showToast("已永久删除 \(deletedCount) 项，但后续删除失败：\(error.localizedDescription)")
            } else {
                showToast("永久删除失败：\(error.localizedDescription)")
            }
            return deletedCount > 0 ? deletedCount : nil
        }
    }

    private func confirmDeletePermanently(for items: [FileItem]) async -> Bool {
        if let handler = confirmDeletePermanentlyHandler {
            return await handler(items)
        }
        let text = Self.deletePermanentlyConfirmationText(for: items)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = text.message
        alert.informativeText = text.informative
        alert.addButton(withTitle: "永久删除")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Text used by the explicit "立即永久删除…" confirmation.
    static func deletePermanentlyConfirmationText(for items: [FileItem]) -> (message: String, informative: String) {
        let message = items.count == 1
            ? "确定要立即永久删除「\(items[0].name)」吗？"
            : "确定要立即永久删除这 \(items.count) 个项目吗？"
        return (message, "此操作不可撤销，文件不会进入废纸篓。")
    }

    public func performUndo() {
        guard undoManager.canUndo else {
            showToast("没有可撤销的文件操作")
            return
        }
        Task {
            do {
                if let tx = try await self.undoManager.undo() {
                    await MainActor.run {
                        self.reloadAllVisiblePanes()
                        self.showToast("已撤销：\(tx.title)")
                    }
                }
            } catch {
                await MainActor.run {
                    self.showToast("撤销失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func performRedo() {
        guard undoManager.canRedo else {
            showToast("没有可重做的文件操作")
            return
        }
        Task {
            do {
                if let tx = try await self.undoManager.redo() {
                    await MainActor.run {
                        self.reloadAllVisiblePanes()
                        self.showToast("已重做：\(tx.title)")
                    }
                }
            } catch {
                await MainActor.run {
                    self.showToast("重做失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func openBatchRename(for items: [FileItem]? = nil) {
        let targets = items ?? activePane.selectedItems
        let effective = targets.isEmpty ? activePane.displayedItems : targets
        guard !effective.isEmpty else {
            showToast("请先选择要批量重命名的项目")
            return
        }
        batchRenameTargetItems = effective
    }

    public func compressToZIP(items: [FileItem], destinationDirectory: FileURI) {
        guard !items.isEmpty else { return }
        guard let destURL = destinationDirectory.localFileURL else {
            showToast("压缩仅支持本地目标目录，无法写入「\(destinationDirectory.displayPath)」")
            return
        }
        let baseName = items.count == 1 ? items[0].baseName : "归档"
        // Pick a collision-free destination up front: existing ZIPs/folders/symlinks and any of
        // the source items themselves are treated as occupied (e.g. compressing `归档.zip` into
        // its own folder yields `归档 2.zip`, never overwriting the source).
        let zipURL = ArchiveNaming.uniqueArchiveFileURL(
            baseName: baseName,
            in: destURL,
            excluding: items.compactMap(\.uri.localFileURL)
        )
        let zipURI = FileURI.fileURL(zipURL)
        guard let jobID = transferEngine.enqueueCompress(sources: items.map(\.uri), to: zipURI) else {
            showEnqueueRejectedToast()
            return
        }
        showToast("正在压缩为 \(zipURL.lastPathComponent)…")
        refreshAfterJob(jobID)
    }

    public func extractArchive(item: FileItem, to destinationDirectory: FileURI) {
        guard let destURL = destinationDirectory.localFileURL else {
            // Never extract into a read-only archive or remote directory.
            showToast("解压仅支持本地目标目录，无法写入「\(destinationDirectory.displayPath)」")
            return
        }
        // Existing extraction destinations are never overwritten: request a unique sibling
        // directory (`name 2`, `name 3`, ...) and let the engine report the actual destination.
        let targetURL = ArchiveNaming.uniqueExtractionDirectoryURL(baseName: item.baseName, in: destURL)
        let targetURI = FileURI.fileURL(targetURL)
        guard let jobID = transferEngine.enqueueExtract(archiveURI: item.uri, to: targetURI) else {
            showEnqueueRejectedToast()
            return
        }
        showToast("正在解压「\(item.name)」到「\(targetURL.lastPathComponent)」…")
        refreshAfterJob(jobID)
    }

    // MARK: - Archive Filename Encoding Override

    /// Current manual filename-encoding override for the archive at `uri` (`.auto` for non-archive
    /// URIs or when the automatic detection should be used).
    public func archiveEncodingOverride(for uri: FileURI) -> ArchiveFilenameEncodingOverride {
        guard uri.isArchive else { return .auto }
        return router.archiveEncodingOverride(for: uri)
    }

    /// Sets a manual filename-encoding override for the archive host of `uri` and refreshes every
    /// pane (across all tabs) currently browsing that same archive host. Panes viewing inner
    /// folders return to the archive root so the whole listing is re-decoded with the new codec.
    public func setArchiveEncodingOverride(_ override: ArchiveFilenameEncodingOverride, for uri: FileURI) {
        guard uri.isArchive, let hostPath = uri.archiveHostPath, !hostPath.isEmpty else { return }
        router.setArchiveEncodingOverride(override, for: uri)

        let canonicalHost = ArchiveEncodingRegistry.canonicalPath(hostPath)
        let archiveRoot = FileURI.archive(filePath: hostPath, innerPath: "")

        for tab in tabs {
            for pane in [tab.leftPane, tab.rightPane] {
                guard pane.currentURI.isArchive,
                      let paneHost = pane.currentURI.archiveHostPath,
                      ArchiveEncodingRegistry.canonicalPath(paneHost) == canonicalHost else { continue }
                if pane.currentURI == archiveRoot {
                    // `navigate` intentionally no-ops when re-clicking the current non-empty folder,
                    // so force a reload to re-decode the listing with the new encoding.
                    pane.reload(preserveSelection: true)
                } else {
                    pane.navigate(to: archiveRoot, recordHistory: false)
                }
            }
        }

        showToast("归档编码已切换为 \(override.displayName)")
    }

    public func toggleTag(_ tag: TagColor, on items: [FileItem]) {
        guard !items.isEmpty else { return }
        let localItems = items.filter { $0.uri.isLocal }
        guard !localItems.isEmpty else { return }
        var updatedCount = 0
        for item in localItems {
            if (try? FinderTagManager.toggleTag(tag, for: item.uri)) != nil {
                updatedCount += 1
            }
        }
        if updatedCount > 0 {
            reloadAllVisiblePanes()
            showToast("已更新「\(tag.localizedName)」标签")
        } else {
            showToast("当前卷宗不支持写入 macOS 原生标签")
        }
    }

    public func changeSort(field: SortField, ascending: Bool) {
        sortBy = field
        sortAscending = ascending
    }

    // MARK: - Configurable Shortcut Dispatch

    /// Single dispatch path shared by the menu bar (`FolioApp`) and `MainBrowserView`'s local key
    /// monitor. Both resolve events through `ShortcutManager` (honoring custom overrides and the
    /// Enter-key preset) and then call this method, so menus and keyboard handling can never
    /// diverge. Returns `true` when the action was applicable/handled; `false` lets the local
    /// monitor pass the event through (e.g. Quick Look with no selection).
    @discardableResult
    public func performShortcut(_ action: ShortcutAction) -> Bool {
        switch action {
        case .newTab:
            openNewTab()
            return true
        case .closeTab:
            guard tabs.count > 1 else { return false }
            closeActiveTab()
            return true
        case .reopenClosedTab:
            guard !closedTabs.isEmpty else { return false }
            reopenClosedTab()
            return true
        case .toggleDualPane:
            withAnimation(FolioMotion.panelSpring) {
                toggleDualPane()
            }
            return true
        case .switchPaneFocus:
            guard activeTab.isDualPane else { return false }
            withAnimation(FolioMotion.snappySpring) {
                toggleActivePaneSide()
            }
            return true

        case .viewList:
            withAnimation(FolioMotion.snappySpring) { viewMode = .list }
            return true
        case .viewGrid:
            withAnimation(FolioMotion.snappySpring) { viewMode = .grid }
            return true
        case .viewColumns:
            withAnimation(FolioMotion.snappySpring) { viewMode = .columns }
            return true
        case .toggleSidebar:
            withAnimation(FolioMotion.panelSpring) { showSidebar.toggle() }
            return true
        case .toggleInspector:
            withAnimation(FolioMotion.panelSpring) { showInspector.toggle() }
            return true
        case .toggleTerminal:
            withAnimation(FolioMotion.panelSpring) { showTerminal.toggle() }
            return true
        case .commandPalette:
            toggleCommandPalette()
            return true
        case .toggleHiddenFiles:
            showHiddenFiles.toggle()
            return true

        case .goBack:
            guard activePane.canGoBack else { return false }
            activePane.goBack()
            return true
        case .goForward:
            guard activePane.canGoForward else { return false }
            activePane.goForward()
            return true
        case .goUp:
            guard activePane.canGoUp else { return false }
            activePane.goUp()
            return true
        case .focusAddressBar, .goToFolder:
            openGoToPath()
            return true
        case .filterCurrentFolder:
            activePane.isSpotlightMode = false
            activePane.filterFocusTrigger += 1
            return true
        case .spotlightSearch:
            activePane.isSpotlightMode = true
            activePane.filterFocusTrigger += 1
            return true

        case .openItem:
            guard let item = activePane.primarySelectedItem else { return false }
            openItem(item)
            return true
        case .renameItem:
            let selection = activePane.selectedItems
            if selection.count > 1 {
                // Multi-selection rename unifies with the three browser views' batch-rename
                // action: open the visual batch rename sheet targeting every selected item
                // instead of renaming only one.
                openBatchRename()
                return true
            }
            guard let item = activePane.primarySelectedItem ?? selection.first else { return false }
            activePane.sendCommand(.beginInlineRename(item.uri))
            return true
        case .batchRename:
            openBatchRename()
            return true
        case .cutItems:
            let selection = activePane.selectedItems
            guard canCut(selection) else { return false }
            cutItems(selection)
            return true
        case .copyItems:
            let selection = activePane.selectedItems
            guard !selection.isEmpty else { return false }
            copyItems(selection)
            return true
        case .pasteItems:
            paste()
            return true
        case .copyAbsolutePath:
            copyAbsolutePaths(activePane.selectedItems.map(\.uri), shellEscaped: false)
            return true
        case .openInTerminal:
            // Default behavior: toggle the embedded synced terminal drawer. (External terminal opens
            // remain explicit menu/context-menu/toolbar actions.)
            withAnimation(FolioMotion.panelSpring) { showTerminal.toggle() }
            return true
        case .newFile:
            createNewFile(template: .markdown)
            return true
        case .newFolder:
            createNewFolder()
            return true
        case .quickLook:
            let selection = activePane.selectedItems
            guard !selection.isEmpty else { return false }
            if let quickLookPresenter {
                quickLookPresenter(selection)
            } else {
                QuickLookController.shared.togglePreview(for: selection, router: router)
            }
            return true
        case .showInspectorInfo:
            showInspector = true
            return true
        case .moveToTrash:
            let selection = activePane.selectedItems
            guard !selection.isEmpty else { return false }
            trashItems(selection)
            return true
        case .undo:
            guard undoManager.canUndo else { return false }
            performUndo()
            return true
        case .redo:
            guard undoManager.canRedo else { return false }
            performRedo()
            return true
        }
    }

    /// Enqueues a copy or move for a drop. Returns the enqueued job ID, or `nil` when nothing was
    /// enqueued (empty input, or the update-relaunch admission gate rejected the job — in which
    /// case the paused notice is shown and no success toast/refresh occurs).
    @discardableResult
    public func handleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool) -> UUID? {
        guard !sourceURIs.isEmpty else { return nil }
        let jobID: UUID
        if isCopy {
            guard let enqueued = transferEngine.enqueueCopy(sources: sourceURIs, to: destinationURI) else {
                showEnqueueRejectedToast()
                return nil
            }
            jobID = enqueued
            showToast("正在复制 \(sourceURIs.count) 项到「\(destinationURI.lastPathComponent)」…")
        } else {
            guard let enqueued = transferEngine.enqueueMove(sources: sourceURIs, to: destinationURI, consumeCutboard: false) else {
                showEnqueueRejectedToast()
                return nil
            }
            jobID = enqueued
            showToast("正在移动 \(sourceURIs.count) 项到「\(destinationURI.lastPathComponent)」…")
        }
        refreshAfterJob(jobID)
        return jobID
    }

    /// Pure decision hook for drag-and-drop: resolves copy vs. move from the shared
    /// `BrowserDropDecision` policy using the router's capabilities and the destination
    /// directory's actual writability (local `stat`-backed check or provider `.write`).
    public func dropOperation(
        sourceURIs: [FileURI],
        into destinationURI: FileURI,
        optionPressed: Bool
    ) -> BrowserDropOperation {
        BrowserDropDecision.operation(
            sourceURIs: sourceURIs,
            destinationURI: destinationURI,
            optionPressed: optionPressed,
            destinationWritable: BrowserDropDecision.destinationIsWritable(destinationURI, using: router)
        )
    }

    /// Option-aware drag-and-drop entry point used by `PaneActionBridge`/all browser views.
    /// Resolves the operation through the shared `BrowserDropDecision` helper, rejects drops into
    /// a read-only destination or a no-op/self target, and enqueues the corresponding copy or move.
    @discardableResult
    public func handleDrop(
        sourceURIs: [FileURI],
        into destinationURI: FileURI,
        optionPressed: Bool
    ) -> BrowserDropOperation? {
        guard !sourceURIs.isEmpty else { return nil }
        let destinationWritable = BrowserDropDecision.destinationIsWritable(destinationURI, using: router)
        guard destinationWritable else {
            showToast("目标目录为只读文件系统，无法放入项目")
            return nil
        }
        let operation = BrowserDropDecision.operation(
            sourceURIs: sourceURIs,
            destinationURI: destinationURI,
            optionPressed: optionPressed,
            destinationWritable: destinationWritable
        )
        guard BrowserFormatters.isValidDrop(
            sourceURIs: sourceURIs,
            into: destinationURI,
            operation: operation
        ) else {
            showToast(operation == .move
                ? "无法将项目移动到自身或其子目录"
                : "无法将项目复制到自身或其子目录")
            return nil
        }
        // If the update-relaunch admission gate rejected the enqueue, no job was created and the
        // paused notice was shown: report the drop as not accepted (nil) instead of success.
        let jobID = handleDrop(
            sourceURIs: sourceURIs,
            into: destinationURI,
            isCopy: operation == .copy
        )
        return jobID == nil ? nil : operation
    }

    // MARK: - Developer Tools & Terminal

    public func openInTerminal(directoryURI: FileURI, tool: ExternalToolDescriptor?) {
        let dir = directoryURI.isLocal ? directoryURI : activePane.currentURI
        if let tool, let app = externalTools.installedTerminals.first(where: { $0.id == tool.id }) {
            _ = externalTools.openInTerminal(uri: dir, app: app)
            showToast("已在 \(app.name) 中打开")
            return
        }
        if tool == nil {
            // Default action: open embedded synced terminal drawer (or fallback to external)
            if !showTerminal {
                showTerminal = true
            }
            terminalSession.syncDirectory(to: dir)
            return
        }
        if externalTools.openInTerminal(uri: dir) {
            showToast("已在默认终端中打开")
        }
    }

    /// Editors offered by `openInEditor` and the command palette. In production this mirrors
    /// `ExternalToolsManager.installedEditors`; tests may inject `externalEditorsOverride`.
    private var editorDescriptors: [ExternalToolDescriptor] {
        if let externalEditorsOverride { return externalEditorsOverride }
        return externalTools.installedEditors.map {
            ExternalToolDescriptor(
                id: $0.id,
                name: $0.name,
                appURL: $0.appURL,
                symbolName: "chevron.left.forwardslash.chevron.right"
            )
        }
    }

    /// Resolves the editor for an explicit tool descriptor, falling back to the configured default
    /// editor (matching the previous `installedEditors.first(id) ?? defaultEditor` behavior).
    private func resolvedEditorDescriptor(for tool: ExternalToolDescriptor?) -> ExternalToolDescriptor? {
        let descriptors = editorDescriptors
        if let tool, let match = descriptors.first(where: { $0.id == tool.id }) {
            return match
        }
        if let defaultID = externalTools.defaultEditor?.id,
           let match = descriptors.first(where: { $0.id == defaultID }) {
            return match
        }
        return descriptors.first
    }

    /// Opens a local URL with the system default app (`editor == nil`) or with the chosen editor.
    /// The injectable `workingCopyOpenHandler` replaces real app launches in headless tests.
    @discardableResult
    private func launchExternally(url: URL, editor: ExternalToolDescriptor?) -> Bool {
        if let workingCopyOpenHandler {
            return workingCopyOpenHandler(url, editor)
        }
        if let editor {
            let app = externalTools.installedEditors.first(where: { $0.id == editor.id })
            return externalTools.openInEditor(url: url, app: app)
        }
        return NSWorkspace.shared.open(url)
    }

    /// Materializes a working copy for a non-local URI (or returns the local URL unchanged),
    /// routing through the instance `workingCopyMaker` test seam when set.
    private func makeWorkingCopy(for uri: FileURI) async throws -> URL {
        if let workingCopyMaker {
            return try await workingCopyMaker(uri)
        }
        return try await ArchiveWorkingCopy.makeWorkingCopy(for: uri, router: router)
    }

    public func openInEditor(items: [FileItem], tool: ExternalToolDescriptor?) {
        guard let editor = resolvedEditorDescriptor(for: tool) else {
            showToast("未检测到已安装的代码编辑器")
            return
        }
        let targets = items.isEmpty ? [activePane.currentURI] : items.map(\.uri)
        let localTargets = targets.filter(\.isLocal)
        let nonLocalTargets = targets.filter { !$0.isLocal }

        // Local targets keep the existing synchronous behavior (edited in place, no copy notice).
        for uri in localTargets {
            guard let localURL = uri.localFileURL else { continue }
            _ = launchExternally(url: localURL, editor: editor)
        }
        guard !nonLocalTargets.isEmpty else {
            showToast("已在 \(editor.name) 中打开")
            return
        }

        // Archive members / remote files must be materialized into independent working copies so
        // the editor never writes into the shared read-only preview cache. Those copies are
        // temporary: edits are never written back to the original archive/remote file, which the
        // working-copy toast states explicitly.
        let pendingLabel = nonLocalTargets.count == 1
            ? nonLocalTargets[0].lastPathComponent
            : "\(nonLocalTargets.count) 个文件"
        let workingCopyNotice = Self.workingCopyToast(for: nonLocalTargets)
        showToast("正在准备「\(pendingLabel)」的工作副本…")
        Task {
            var openedCount = 0
            var failureMessage: String?
            for uri in nonLocalTargets {
                do {
                    let workingURL = try await self.makeWorkingCopy(for: uri)
                    ArchiveWorkingCopy.registerActiveWorkingCopy(workingURL)
                    if self.launchExternally(url: workingURL, editor: editor) {
                        openedCount += 1
                    } else {
                        ArchiveWorkingCopy.unregisterActiveWorkingCopy(workingURL)
                        failureMessage = "无法在 \(editor.name) 中打开"
                    }
                } catch {
                    failureMessage = error.localizedDescription
                }
            }
            if openedCount == nonLocalTargets.count {
                self.showToast(workingCopyNotice)
            } else if openedCount > 0 {
                self.showToast("\(workingCopyNotice)；\(failureMessage ?? "部分文件失败")")
            } else if !localTargets.isEmpty {
                self.showToast("已在 \(editor.name) 中打开（\(failureMessage ?? "部分文件失败")）")
            } else {
                self.showToast("无法在编辑器中打开：\(failureMessage ?? "未知错误")")
            }
            self.cleanupWorkingCopiesOpportunistically()
        }
    }

    /// Materializes a fresh working copy for a non-local URI and opens it in `editor`. The copy is
    /// temporary (edits never write back to the original archive/remote file), so success is
    /// announced with the shared working-copy notice.
    private func openWorkingCopyInEditor(uri: FileURI, editor: ExternalToolDescriptor) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let workingURL = try await self.makeWorkingCopy(for: uri)
                ArchiveWorkingCopy.registerActiveWorkingCopy(workingURL)
                if self.launchExternally(url: workingURL, editor: editor) {
                    self.showToast(Self.workingCopyToast(for: [uri]))
                } else {
                    ArchiveWorkingCopy.unregisterActiveWorkingCopy(workingURL)
                    self.showToast("无法在 \(editor.name) 中打开")
                }
            } catch {
                self.showToast("无法在 \(editor.name) 中打开：\(error.localizedDescription)")
            }
            self.cleanupWorkingCopiesOpportunistically()
        }
    }

    public func syncTerminalToActivePane() {
        guard showTerminal else { return }
        terminalSession.syncDirectory(to: activePane.currentURI)
    }

    // MARK: - Volumes, Cloud Drives, Favorites & Remote Bookmarks

    public func refreshCloudDrives(showFeedback: Bool = false) {
        let allDetected = CloudDriveManager.discoverSystemCloudDrives()
        applyDiscoveredSystemCloudDrives(allDetected)
        customCloudDrives = CustomCloudDriveStore.shared.allDrives()
        if showFeedback {
            let count = systemCloudDrives.count + customCloudDrives.count
            showToast("已刷新云盘列表（显示 \(count) 个云空间）")
        }
    }

    private func applyDiscoveredSystemCloudDrives(_ allDetected: [CloudDriveItem]) {
        let hiddenIDs = HiddenSystemCloudDriveStore.shared.hiddenIDs()
        let visible = allDetected.filter { !hiddenIDs.contains($0.id) }
        let hidden = allDetected.filter { hiddenIDs.contains($0.id) }
        if systemCloudDrives != visible {
            systemCloudDrives = visible
        }
        if hiddenSystemCloudDrives != hidden {
            hiddenSystemCloudDrives = hidden
        }
    }

    public func hideSystemCloudDrive(_ drive: CloudDriveItem) {
        do {
            try HiddenSystemCloudDriveStore.shared.hide(id: drive.id)
            applyDiscoveredSystemCloudDrives(CloudDriveManager.discoverSystemCloudDrives())
            showToast("已从侧边栏移除「\(drive.name)」（不删除本地文件，可在「+」中恢复）")
        } catch {
            showToast("移除云盘失败：\(error.localizedDescription)")
        }
    }

    public func restoreSystemCloudDrive(_ drive: CloudDriveItem) {
        do {
            try HiddenSystemCloudDriveStore.shared.unhide(id: drive.id)
            applyDiscoveredSystemCloudDrives(CloudDriveManager.discoverSystemCloudDrives())
            showToast("已恢复「\(drive.name)」到侧边栏")
        } catch {
            showToast("恢复云盘失败：\(error.localizedDescription)")
        }
    }

    public func restoreAllHiddenSystemCloudDrives() {
        do {
            try HiddenSystemCloudDriveStore.shared.clearAll()
            applyDiscoveredSystemCloudDrives(CloudDriveManager.discoverSystemCloudDrives())
            showToast("已恢复全部已隐藏的系统云盘")
        } catch {
            showToast("恢复失败：\(error.localizedDescription)")
        }
    }

    public func saveCustomCloudDrive(_ drive: CloudDriveItem) {
        do {
            try CustomCloudDriveStore.shared.upsert(drive)
            customCloudDrives = CustomCloudDriveStore.shared.allDrives()
            if drive.isAvailable {
                activePane.activeTagFilter = nil
                activePane.navigate(to: drive.uri, recordHistory: true)
                showToast("已添加云盘「\(drive.name)」")
            } else {
                showToast("已保存云盘「\(drive.name)」（当前路径尚未挂载）")
            }
        } catch {
            showToast("保存自定义云盘失败：\(error.localizedDescription)")
        }
    }

    public func deleteCustomCloudDrive(_ drive: CloudDriveItem) {
        do {
            try CustomCloudDriveStore.shared.remove(id: drive.id)
            customCloudDrives = CustomCloudDriveStore.shared.allDrives()
            showToast("已移除云盘「\(drive.name)」")
        } catch {
            showToast("移除云盘失败：\(error.localizedDescription)")
        }
    }

    public func ejectVolume(_ volume: MountedVolume) {
        Task {
            do {
                try await VolumeManager.eject(volumeURI: volume.uri)
                await MainActor.run {
                    self.volumes = VolumeManager.mountedVolumes()
                    self.syncConnectedSMBRemotes()
                    self.showToast("已安全推出「\(volume.name)」")
                }
            } catch {
                await MainActor.run {
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    public func saveRemoteBookmark(_ bookmark: RemoteBookmark, secret: String?) {
        do {
            try RemoteBookmarkStore.shared.upsert(bookmark, secret: secret)
            remoteBookmarks = RemoteBookmarkStore.shared.allBookmarks()
            activePane.navigate(to: bookmark.rootURI, recordHistory: true)
            showToast("已保存并连接「\(bookmark.name)」")
        } catch {
            showToast("保存远程连接失败：\(error.localizedDescription)")
        }
    }

    public func deleteRemoteBookmark(_ bookmark: RemoteBookmark) {
        if connectedRemoteIDs.contains(bookmark.id) {
            disconnectRemoteBookmark(bookmark, silent: true)
        }
        do {
            try RemoteBookmarkStore.shared.remove(id: bookmark.id)
            remoteBookmarks = RemoteBookmarkStore.shared.allBookmarks()
            showToast("已删除远程连接「\(bookmark.name)」")
        } catch {
            showToast("删除失败：\(error.localizedDescription)")
        }
    }

    /// Disconnects a remote bookmark: cancels active jobs & pane loads, leaves remote panes cleanly,
    /// tears down pooled TCP/TLS URLSessions, unmounts SMB shares, and clears temporary caches.
    public func disconnectRemoteBookmark(_ bookmark: RemoteBookmark, silent: Bool = false) {
        let hostID = bookmark.id.uuidString

        // 1. Cancel any active/queued transfer jobs referencing this remote bookmark.
        for job in transferEngine.activeJobs {
            let matchesSource = job.sourceURIs.contains { $0.isRemote && $0.host == hostID }
            let matchesDest = job.destinationDirectory.isRemote && job.destinationDirectory.host == hostID
            if matchesSource || matchesDest {
                transferEngine.cancel(jobID: job.id)
            }
        }

        // 2. Detach all panes across all tabs browsing this remote and free their item buffers.
        var detachedAny = false
        for tab in tabs {
            if tab.leftPane.detachFromRemoteHost(hostID, fallbackURI: .homeDirectory) {
                detachedAny = true
            }
            if tab.rightPane.detachFromRemoteHost(hostID, fallbackURI: .homeDirectory) {
                detachedAny = true
            }
        }
        if detachedAny && QuickLookController.shared.isPanelVisible {
            QuickLookController.shared.closePreview()
        }

        connectedRemoteIDs.remove(bookmark.id)

        // 3. Tear down network sessions, unmount SMB volume, and purge temp caches asynchronously.
        let router = self.router
        Task { [weak self] in
            await router.disconnectRemote(bookmark: bookmark)
            await MainActor.run {
                guard let self else { return }
                self.volumes = VolumeManager.mountedVolumes()
                self.syncExternalVolumeTreeNodes()
                if !silent {
                    self.showToast("已断开「\(bookmark.name)」并释放连接资源")
                }
            }
        }
    }

    public func disconnectAllRemoteBookmarks() {
        let targets = remoteBookmarks.filter { connectedRemoteIDs.contains($0.id) }
        guard !targets.isEmpty else {
            showToast("当前没有已连接的远程服务器")
            return
        }
        for bookmark in targets {
            disconnectRemoteBookmark(bookmark, silent: true)
        }
        showToast("已断开全部 \(targets.count) 个远程连接并释放资源")
    }

    private func markRemoteConnected(for uri: FileURI) {
        guard uri.isRemote, let host = uri.host else { return }
        if let uuid = UUID(uuidString: host), remoteBookmarks.contains(where: { $0.id == uuid }) {
            connectedRemoteIDs.insert(uuid)
        } else if let matched = remoteBookmarks.first(where: { $0.host == host || $0.name == host }) {
            connectedRemoteIDs.insert(matched.id)
        }
    }

    private func syncConnectedSMBRemotes() {
        for bm in remoteBookmarks where bm.protocolType == .smb {
            if RemoteFileProvider.mountedSMBVolumeURL(for: bm) != nil {
                connectedRemoteIDs.insert(bm.id)
            } else {
                // Only clear SMB connected bit if no pane is actively viewing it
                let stillOpen = tabs.contains {
                    ($0.leftPane.currentURI.isRemote && $0.leftPane.currentURI.host == bm.id.uuidString) ||
                    ($0.rightPane.currentURI.isRemote && $0.rightPane.currentURI.host == bm.id.uuidString)
                }
                if !stillOpen {
                    connectedRemoteIDs.remove(bm.id)
                }
            }
        }
    }

    public func addCurrentDirectoryToFavorites() {
        let uri = activePane.currentURI
        guard !favorites.contains(where: { $0.uri == uri }) else {
            showToast("当前目录已在收藏夹中")
            return
        }
        favorites.append(FavoriteItem(title: activePane.tabTitle, uri: uri))
        persistFavorites()
        showToast("已添加到收藏夹：「\(activePane.tabTitle)」")
    }

    public func removeFavorite(_ fav: FavoriteItem) {
        favorites.removeAll { $0.id == fav.id }
        persistFavorites()
    }

    // MARK: - Command Palette Catalog (Cmd+K)

    public func buildPaletteCommands() -> [PaletteCommand] {
        var list: [PaletteCommand] = [
            PaletteCommand(
                id: "cmd.goToPath",
                title: "前往路径 / 定位文件…",
                subtitle: "输入或粘贴任意本地/远程路径，文件自动打开上级并高亮定位",
                category: "路径",
                symbolName: "location.circle",
                shortcutHint: "⌘⇧G"
            ) { [weak self] in
                self?.openGoToPath()
            },

            PaletteCommand(
                id: "cmd.dualPane",
                title: activeTab.isDualPane ? "切换回单栏布局" : "一键开启左右双栏布局",
                category: "布局",
                symbolName: "rectangle.split.2x1",
                shortcutHint: "⌘\\"
            ) { [weak self] in self?.toggleDualPane() },

            PaletteCommand(
                id: "cmd.copyPath",
                title: "复制当前选中项的完整绝对路径",
                subtitle: activePane.primarySelectedItem?.uri.displayPath ?? activePane.currentURI.displayPath,
                category: "路径",
                symbolName: "doc.on.doc",
                shortcutHint: "⌘⌥C"
            ) { [weak self] in
                guard let self else { return }
                let items = self.activePane.selectedItems
                self.copyAbsolutePaths(items.map(\.uri), shellEscaped: false)
            },

            PaletteCommand(
                id: "cmd.terminal",
                title: showTerminal ? "收起底部内嵌同步终端" : "展开底部内嵌同步终端",
                category: "开发",
                symbolName: "terminal",
                shortcutHint: "⌃`"
            ) { [weak self] in self?.showTerminal.toggle() },

            PaletteCommand(
                id: "cmd.batchRename",
                title: "打开可视化批量重命名面板",
                category: "文件",
                symbolName: "pencil.and.list.clipboard",
                shortcutHint: "⌘⇧R"
            ) { [weak self] in self?.openBatchRename() },

            PaletteCommand(
                id: "cmd.newTab",
                title: "新建标签页",
                category: "标签",
                symbolName: "plus.square.on.square",
                shortcutHint: "⌘T"
            ) { [weak self] in self?.openNewTab() },

            PaletteCommand(
                id: "cmd.newFolder",
                title: "在当前目录新建文件夹",
                category: "文件",
                symbolName: "folder.badge.plus",
                shortcutHint: "⌘⇧N"
            ) { [weak self] in self?.createNewFolder() },

            PaletteCommand(
                id: "cmd.viewList",
                title: "切换到 Windows 层级详情列表视图",
                category: "视图",
                symbolName: "list.bullet.indent",
                shortcutHint: "⌘⌥1"
            ) { [weak self] in self?.viewMode = .list },

            PaletteCommand(
                id: "cmd.viewGrid",
                title: "切换到图标网格视图",
                category: "视图",
                symbolName: "square.grid.2x2",
                shortcutHint: "⌘⌥2"
            ) { [weak self] in self?.viewMode = .grid },

            PaletteCommand(
                id: "cmd.viewColumns",
                title: "切换到分栏视图 (Miller Columns)",
                category: "视图",
                symbolName: "rectangle.split.3x1",
                shortcutHint: "⌘⌥3"
            ) { [weak self] in self?.viewMode = .columns },

            PaletteCommand(
                id: "cmd.toggleGuides",
                title: showTreeGuides ? "隐藏树状层级引导线" : "显示树状层级引导线",
                category: "视图",
                symbolName: "list.bullet.indent"
            ) { [weak self] in self?.showTreeGuides.toggle() },

            PaletteCommand(
                id: "cmd.toggleGroup",
                title: groupByKind ? "关闭按类型分组 (文件夹/文件)" : "开启按类型分组 (文件夹/文件)",
                category: "视图",
                symbolName: "rectangle.3.group"
            ) { [weak self] in self?.groupByKind.toggle() },

            PaletteCommand(
                id: "cmd.togglePathBar",
                title: showPathBar ? "隐藏底部完整路径栏" : "显示底部完整路径栏",
                category: "视图",
                symbolName: "arrow.triangle.turn.up.right.diamond",
                shortcutHint: "⌘⌥P"
            ) { [weak self] in self?.showPathBar.toggle() },

            PaletteCommand(
                id: "cmd.hidden",
                title: showHiddenFiles ? "隐藏点文件与隐藏项" : "显示隐藏文件 (点文件)",
                category: "视图",
                symbolName: "eye",
                shortcutHint: "⌘⇧."
            ) { [weak self] in self?.showHiddenFiles.toggle() },

            PaletteCommand(
                id: "cmd.density",
                title: density == .standard ? "切换为紧凑密度" : "切换为标准密度",
                category: "外观",
                symbolName: "arrow.up.and.down.text.horizontal"
            ) { [weak self] in
                guard let self else { return }
                self.density = self.density == .standard ? .compact : .standard
            },

            PaletteCommand(
                id: "cmd.theme",
                title: "切换浅色 / 深色 / 跟随系统主题",
                subtitle: "当前：\(appearance.localizedTitle)",
                category: "外观",
                symbolName: "circle.lefthalf.filled"
            ) { [weak self] in
                guard let self else { return }
                let all = AppearancePreference.allCases
                if let idx = all.firstIndex(of: self.appearance) {
                    self.appearance = all[(idx + 1) % all.count]
                }
            },

            PaletteCommand(
                id: "cmd.addCloudDrive",
                title: "添加自定义云盘 / 同步目录…",
                subtitle: "Google Drive、OneDrive、115、rclone 或任意挂载目录",
                category: "云盘",
                symbolName: "cloud.fill"
            ) { [weak self] in
                self?.editingCloudDrive = nil
                self?.showCloudDriveSheet = true
            },

            PaletteCommand(
                id: "cmd.refreshCloudDrives",
                title: "重新扫描系统已安装的云盘",
                subtitle: "检测 iCloud Drive 与 ~/Library/CloudStorage",
                category: "云盘",
                symbolName: "arrow.clockwise.icloud"
            ) { [weak self] in
                self?.refreshCloudDrives(showFeedback: true)
            },

            PaletteCommand(
                id: "cmd.addRemote",
                title: "添加远程连接 (SFTP / WebDAV / S3 / SMB)…",
                category: "远程",
                symbolName: "network.badge.shield.half.filled"
            ) { [weak self] in
                self?.editingRemoteBookmark = nil
                self?.showRemoteSheet = true
            },

            PaletteCommand(
                id: "cmd.addFav",
                title: "将当前目录添加到侧边栏收藏夹",
                subtitle: activePane.currentURI.displayPath,
                category: "收藏",
                symbolName: "star"
            ) { [weak self] in self?.addCurrentDirectoryToFavorites() },

            PaletteCommand(
                id: "cmd.checkUpdates",
                title: "检查软件更新…",
                subtitle: "当前 v\(updateManager.currentVersionString) · GitHub Releases",
                category: "应用",
                symbolName: "arrow.triangle.2.circlepath"
            ) { [weak self] in self?.openUpdateSheet(checkImmediately: true) },

            PaletteCommand(
                id: "cmd.changelog",
                title: "查看版本更新说明 (CHANGELOG)",
                subtitle: "Folio v\(updateManager.currentVersionString) 更新日志与历史版本",
                category: "应用",
                symbolName: "doc.text.magnifyingglass"
            ) { [weak self] in self?.openUpdateSheet(checkImmediately: false) }
        ]

        // Conditional Tab Management Commands
        if tabs.count > 1 {
            list.append(PaletteCommand(
                id: "cmd.closeTab",
                title: "关闭当前标签页",
                category: "标签",
                symbolName: "xmark.square",
                shortcutHint: "⌘W"
            ) { [weak self] in self?.closeActiveTab() })

            list.append(PaletteCommand(
                id: "cmd.closeOtherTabs",
                title: "关闭其他标签页",
                subtitle: "保留当前标签页，关闭其余 \(tabs.count - 1) 个",
                category: "标签",
                symbolName: "xmark.rectangle"
            ) { [weak self] in self?.closeOtherTabs() })
        }

        if canCloseTabsToRight(of: activeTabID) {
            list.append(PaletteCommand(
                id: "cmd.closeTabsToRight",
                title: "关闭右侧标签页",
                category: "标签",
                symbolName: "arrow.right.square"
            ) { [weak self] in
                guard let self else { return }
                self.closeTabsToRight(of: self.activeTabID)
            })
        }

        if canCloseAllTabs {
            list.append(PaletteCommand(
                id: "cmd.closeAllTabs",
                title: "关闭全部标签页",
                subtitle: "重置为单个个人目录标签页（可按 ⌘⇧T 恢复）",
                category: "标签",
                symbolName: "xmark.circle"
            ) { [weak self] in self?.closeAllTabs() })
        }

        if !closedTabs.isEmpty {
            list.append(PaletteCommand(
                id: "cmd.reopenClosedTab",
                title: "恢复已关闭的标签页",
                subtitle: "最近关闭 \(closedTabs.count) 个标签页",
                category: "标签",
                symbolName: "arrow.uturn.backward.circle",
                shortcutHint: "⌘⇧T"
            ) { [weak self] in self?.reopenClosedTab() })
        }

        // Quick-jump to Favorites
        for fav in favorites {
            list.append(PaletteCommand(
                id: "fav.\(fav.id)",
                title: "前往收藏：\(fav.title)",
                subtitle: fav.uri.displayPath,
                category: "快速跳转",
                symbolName: fav.symbolName
            ) { [weak self] in
                self?.activePane.navigate(to: fav.uri, recordHistory: true)
            })
        }

        // Quick-jump to Cloud Drives
        for drive in systemCloudDrives + customCloudDrives {
            list.append(PaletteCommand(
                id: "cloud.\(drive.id)",
                title: "前往云盘：\(drive.name)",
                subtitle: drive.uri.displayPath,
                category: "位置与云盘",
                symbolName: drive.symbolName
            ) { [weak self] in
                self?.activePane.activeTagFilter = nil
                self?.activePane.navigate(to: drive.uri, recordHistory: true)
            })
        }

        // Restore hidden system cloud drives if any
        if !hiddenSystemCloudDrives.isEmpty {
            list.append(PaletteCommand(
                id: "cmd.restoreHiddenCloudDrives",
                title: "恢复已隐藏的系统云盘（\(hiddenSystemCloudDrives.count) 个）",
                subtitle: hiddenSystemCloudDrives.map(\.name).joined(separator: "、"),
                category: "云盘",
                symbolName: "arrow.uturn.backward.circle"
            ) { [weak self] in
                self?.restoreAllHiddenSystemCloudDrives()
            })
        }

        // Disconnect active remote connections
        if !connectedRemoteIDs.isEmpty {
            list.append(PaletteCommand(
                id: "cmd.disconnectAllRemotes",
                title: "断开全部远程连接并释放资源（\(connectedRemoteIDs.count) 个）",
                category: "远程 VFS",
                symbolName: "eject.circle"
            ) { [weak self] in
                self?.disconnectAllRemoteBookmarks()
            })
        }

        // Quick-jump to Remote Bookmarks
        for bm in remoteBookmarks {
            let isConnected = connectedRemoteIDs.contains(bm.id)
            list.append(PaletteCommand(
                id: "remote.\(bm.id.uuidString)",
                title: isConnected ? "打开远程：\(bm.name)" : "连接远程：\(bm.name)",
                subtitle: "\(bm.protocolType.rawValue)://\(bm.host)\(bm.basePath)",
                category: "远程 VFS",
                symbolName: FolioIcons.symbolName(for: bm.protocolType.fileScheme)
            ) { [weak self] in
                self?.activePane.navigate(to: bm.rootURI, recordHistory: true)
            })
            if isConnected {
                list.append(PaletteCommand(
                    id: "remote.disconnect.\(bm.id.uuidString)",
                    title: "断开远程连接：\(bm.name)",
                    subtitle: "释放连接池、缓存与挂载资源",
                    category: "远程 VFS",
                    symbolName: "eject"
                ) { [weak self] in
                    self?.disconnectRemoteBookmark(bm)
                })
            }
        }

        // External Editors & Terminals
        for term in externalTools.installedTerminals {
            list.append(PaletteCommand(
                id: "ext.term.\(term.id)",
                title: "在 \(term.name) 中打开当前目录",
                category: "外部工具",
                symbolName: "terminal"
            ) { [weak self] in
                guard let self else { return }
                _ = self.externalTools.openInTerminal(uri: self.activePane.currentURI, app: term)
            })
        }
        for editor in editorDescriptors {
            list.append(PaletteCommand(
                id: "ext.ed.\(editor.id)",
                title: "在 \(editor.name) 中打开选中项或当前目录",
                category: "外部工具",
                symbolName: "chevron.left.forwardslash.chevron.right"
            ) { [weak self] in
                guard let self else { return }
                let target = self.activePane.primarySelectedItem?.uri ?? self.activePane.currentURI
                if let localURL = target.localFileURL {
                    _ = self.launchExternally(url: localURL, editor: editor)
                } else {
                    // Archive members / remote files are not local paths: edit an independent
                    // working copy (never the shared preview cache), matching openItem/openInEditor,
                    // and announce that edits never write back to the original archive/remote file.
                    self.openWorkingCopyInEditor(uri: target, editor: editor)
                }
            })
        }

        return list
    }

    // MARK: - Toast & Helpers

    public func showToast(_ message: String) {
        toastDismissTask?.cancel()
        toastMessage = message
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if Task.isCancelled { return }
            await MainActor.run {
                if self?.toastMessage == message {
                    self?.toastMessage = nil
                }
            }
        }
    }

    /// Shows the rejection notice for an enqueue that returned `nil`/`[]`: the update-relaunch
    /// suspension notice while admissions are paused, or a generic retry hint otherwise.
    private func showEnqueueRejectedToast() {
        if transferEngine.isAcceptingNewEnqueues {
            showToast("暂时无法加入传输队列，请稍后重试")
        } else {
            showToast(Self.updateRelaunchEnqueuePausedToast)
        }
    }

    /// Drops cached recursive folder sizes for every affected directory and its ancestors.
    /// Fire-and-forget on `FolderSizeCalculator`'s actor so mutation/refresh paths stay non-blocking.
    private func invalidateFolderSizes(for uris: [FileURI]) {
        let targets = uris.filter(\.isLocal)
        guard !targets.isEmpty else { return }
        Task {
            await FolderSizeCalculator.shared.invalidateAffectedDirectories(for: targets)
        }
    }

    /// Directories currently displayed in the active tab (for folder-size invalidation).
    private var visiblePaneDirectoryURIs: [FileURI] {
        var uris = [activeTab.leftPane.currentURI]
        if activeTab.isDualPane {
            uris.append(activeTab.rightPane.currentURI)
        }
        return uris
    }

    public func reloadAllVisiblePanes() {
        invalidateFolderSizes(for: visiblePaneDirectoryURIs)
        activeTab.leftPane.reload(preserveSelection: true)
        if activeTab.isDualPane {
            activeTab.rightPane.reload(preserveSelection: true)
        }
    }

    public func reloadVisiblePanes(matching directoryURI: FileURI) {
        invalidateFolderSizes(for: [directoryURI])
        if activeTab.leftPane.currentURI == directoryURI {
            activeTab.leftPane.reload(preserveSelection: true)
        }
        if activeTab.isDualPane && activeTab.rightPane.currentURI == directoryURI {
            activeTab.rightPane.reload(preserveSelection: true)
        }
    }

    private func refreshAfterJob(_ jobID: UUID) {
        Task { [weak self] in
            guard let self else { return }
            let finished = await self.transferEngine.waitForJob(jobID)
            // Invalidate source directories, the destination, and any resulting paths so folder
            // sizes for affected dirs and all their ancestors are recomputed.
            var affected: [FileURI] = []
            if let finished {
                affected.append(contentsOf: finished.sourceURIs.map { $0.deletingLastPathComponent })
                affected.append(finished.destinationDirectory)
                affected.append(contentsOf: finished.resultingDestinations)
            }
            await MainActor.run {
                self.invalidateFolderSizes(for: affected)
                self.reloadAllVisiblePanes()
                if let finished, case .failed(let msg) = finished.status {
                    self.showToast("\(finished.kind.localizedTitle)失败：\(msg)")
                }
            }
        }
    }

    private func configureTabPanes(_ tab: BrowserTab) {
        let opts = currentListOptions
        tab.leftPane.listOptions = opts
        tab.rightPane.listOptions = opts
        // Capture only the pane IDs (never the owning `BrowserTab`): a strong `tab` capture here
        // would form a BrowserTab -> PaneViewModel -> closure -> BrowserTab cycle and leak panes
        // plus directory watchers after the tab is closed.
        let leftPaneID = tab.leftPane.id
        let rightPaneID = tab.rightPane.id
        tab.leftPane.onDirectoryNavigated = { [weak self] uri in
            guard let self else { return }
            // Navigating this pane supersedes any in-flight archive expectation recorded for it.
            self.currentArchiveTokenByPaneID.removeValue(forKey: leftPaneID)
            guard self.currentActivePaneID == leftPaneID else { return }
            if self.showTerminal {
                self.terminalSession.syncDirectory(to: uri)
            }
        }
        tab.leftPane.onRemoteLoadSucceeded = { [weak self] uri in
            self?.markRemoteConnected(for: uri)
        }
        tab.leftPane.onNavigationHistoryTrimmed = { [weak self] discarded in
            self?.releaseArchiveWorkspacesDiscardedFromHistory(discarded)
        }
        tab.rightPane.onDirectoryNavigated = { [weak self] uri in
            guard let self else { return }
            // Navigating this pane supersedes any in-flight archive expectation recorded for it.
            self.currentArchiveTokenByPaneID.removeValue(forKey: rightPaneID)
            guard self.currentActivePaneID == rightPaneID else { return }
            if self.showTerminal {
                self.terminalSession.syncDirectory(to: uri)
            }
        }
        tab.rightPane.onRemoteLoadSucceeded = { [weak self] uri in
            self?.markRemoteConnected(for: uri)
        }
        tab.rightPane.onNavigationHistoryTrimmed = { [weak self] discarded in
            self?.releaseArchiveWorkspacesDiscardedFromHistory(discarded)
        }
    }

    /// Active pane ID resolved without force-unwrapping `tabs[0]`, so stale pane callbacks fired
    /// during teardown can never trap (nil when no tab is active).
    private var currentActivePaneID: UUID? {
        tabs.first(where: { $0.id == activeTabID })?.activePane.id
    }

    private var currentListOptions: ListOptions {
        ListOptions(
            includeHidden: showHiddenFiles,
            foldersFirst: foldersFirst,
            sortBy: sortBy,
            ascending: sortAscending
        )
    }

    private func syncOptionsToAllPanes() {
        let opts = currentListOptions
        for tab in tabs {
            tab.leftPane.updateDisplayOptions(opts)
            tab.rightPane.updateDisplayOptions(opts)
        }
    }

    private func loadSidebarData(initialURI: FileURI) {
        volumes = VolumeManager.mountedVolumes()
        applyDiscoveredSystemCloudDrives(CloudDriveManager.discoverSystemCloudDrives())
        customCloudDrives = CustomCloudDriveStore.shared.allDrives()
        remoteBookmarks = RemoteBookmarkStore.shared.allBookmarks()
        syncConnectedSMBRemotes()

        // Load or seed Favorites
        if let data = UserDefaults.standard.data(forKey: PrefKey.favorites),
           let decoded = try? JSONDecoder().decode([FavoriteItem].self, from: data),
           !decoded.isEmpty {
            favorites = decoded
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            var defaults: [FavoriteItem] = []
            if initialURI.path != home.path {
                defaults.append(FavoriteItem(title: initialURI.lastPathComponent, uri: initialURI, symbolName: "folder.fill"))
            }
            defaults.append(FavoriteItem(title: "个人目录", uri: FileURI.fileURL(home), symbolName: "house.fill"))
            defaults.append(FavoriteItem(title: "桌面", uri: FileURI.fileURL(home.appendingPathComponent("Desktop")), symbolName: "menubar.dock.rectangle"))
            defaults.append(FavoriteItem(title: "下载", uri: FileURI.fileURL(home.appendingPathComponent("Downloads")), symbolName: "arrow.down.circle.fill"))
            defaults.append(FavoriteItem(title: "文稿", uri: FileURI.fileURL(home.appendingPathComponent("Documents")), symbolName: "doc.text.fill"))
            defaults.append(FavoriteItem(title: "应用程序", uri: FileURI.file("/Applications"), symbolName: "square.grid.2x2.fill"))
            favorites = defaults
        }

        rebuildSidebarTreeRoots(initialURI: initialURI)

        volumeWatchTask = Task { [weak self] in
            for await updated in VolumeManager.observeVolumeChanges() {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self else { return }
                    if self.volumes != updated {
                        self.volumes = updated
                        self.syncExternalVolumeTreeNodes()
                    }
                    self.applyDiscoveredSystemCloudDrives(CloudDriveManager.discoverSystemCloudDrives())
                    self.syncConnectedSMBRemotes()
                }
            }
        }

        cloudWatchTask = Task { [weak self] in
            for await detected in CloudDriveManager.observeCloudStorageChanges() {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self else { return }
                    self.applyDiscoveredSystemCloudDrives(detected)
                }
            }
        }
    }

    private func rebuildSidebarTreeRoots(initialURI: FileURI) {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        let homeURI = FileURI.fileURL(homeURL)
        var roots: [SidebarTreeNode] = []

        // If started in a specific project folder outside home (e.g. external SSD), show it at top & expanded
        if !initialURI.path.hasPrefix(homeURI.path) && initialURI.path != "/" {
            let projectNode = SidebarTreeNode(uri: initialURI, name: initialURI.lastPathComponent, symbolName: "folder.fill")
            projectNode.isExpanded = true
            projectNode.loadChildren(includeHidden: showHiddenFiles)
            roots.append(projectNode)
        }

        let homeNode = SidebarTreeNode(uri: homeURI, name: homeURL.lastPathComponent, symbolName: "house.fill")
        homeNode.isExpanded = roots.isEmpty
        if homeNode.isExpanded {
            homeNode.loadChildren(includeHidden: showHiddenFiles)
        }
        roots.append(homeNode)

        for vol in volumes where vol.isExternal || vol.isRemovable {
            let volNode = SidebarTreeNode(
                uri: vol.uri,
                name: vol.name,
                symbolName: "externaldrive.fill",
                isVolumeRoot: true
            )
            roots.append(volNode)
        }

        sidebarTreeRoots = roots
    }

    private func syncExternalVolumeTreeNodes() {
        let externalURIs = Set(volumes.filter { $0.isExternal || $0.isRemovable }.map(\.uri))
        sidebarTreeRoots.removeAll { $0.isVolumeRoot && !externalURIs.contains($0.uri) }
        for vol in volumes where vol.isExternal || vol.isRemovable {
            if !sidebarTreeRoots.contains(where: { $0.uri == vol.uri }) {
                sidebarTreeRoots.append(SidebarTreeNode(
                    uri: vol.uri,
                    name: vol.name,
                    symbolName: "externaldrive.fill",
                    isVolumeRoot: true
                ))
            }
        }
    }

    private func persistFavorites() {
        if let data = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(data, forKey: PrefKey.favorites)
        }
    }

    private func wireGlobalCallbacks() {
        terminalSession.onDirectoryChangedFromTerminal = { [weak self] newURI in
            guard let self else { return }
            if self.activePane.currentURI != newURI {
                self.activePane.navigate(to: newURI, recordHistory: true)
            }
        }

        globalHotkey.onTrigger = { [weak self] in
            self?.summonOrOpenMainWindow()
        }
        globalHotkey.start()

        QuickLookController.shared.onMaterializationStateChanged = { [weak self] loading, name in
            if loading, let name {
                self?.showToast("正在提取预览「\(name)」…")
            }
        }
    }

    private static func resolveInitialDirectoryURI() -> FileURI {
        // Honor optional directory path argument passed on launch
        // (skipping diagnostic flags such as --snapshot, --dump-tree, --view, --demo-tabs, --select-first, --show-update-sheet, --show-permission-sheet)
        let args = Array(ProcessInfo.processInfo.arguments.dropFirst())
        let flagsWithValue: Set<String> = ["--snapshot", "--dump-tree", "--view", "--demo-tabs"]
        let standaloneFlags: Set<String> = ["--light", "--dark", "--dual", "--select-first", "--show-update-sheet", "--show-permission-sheet"]
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if flagsWithValue.contains(arg) {
                idx += 2
                continue
            }
            if standaloneFlags.contains(arg) || arg.hasPrefix("-") {
                idx += 1
                continue
            }
            var isDir: ObjCBool = false
            let expanded = (arg as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                return FileURI.file(expanded)
            }
            idx += 1
        }
        let cwd = FileManager.default.currentDirectoryPath
        if cwd != "/" && FileManager.default.fileExists(atPath: cwd) {
            return FileURI.file(cwd)
        }
        return FileURI.homeDirectory
    }
}

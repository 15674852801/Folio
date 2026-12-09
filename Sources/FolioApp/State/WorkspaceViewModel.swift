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
        CutboardState.shared.resolvePastePayload() != nil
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
        workspace?.handleDrop(sourceURIs: sourceURIs, into: destinationURI, isCopy: isCopy)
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
    public let globalHotkey: GlobalHotkeyManager
    public let updateManager: GitHubUpdateManager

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

    @ObservationIgnored
    private var paneBridges: [UUID: PaneActionBridge] = [:]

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

    // MARK: - Init

    public init(router: VFSRouter = .shared) {
        self.router = router
        self.transferEngine = .shared
        self.conflictResolver = .shared
        self.cutboard = .shared
        self.undoManager = .shared
        self.externalTools = .shared
        self.systemIntegration = .shared
        self.shortcutManager = .shared
        self.globalHotkey = .shared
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

        let startURI = Self.resolveInitialDirectoryURI()
        let downloadsURI = FileURI.file(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path)

        let firstTab = BrowserTab(leftURI: startURI, rightURI: downloadsURI, isDualPane: false, router: router)
        self.tabs = [firstTab]
        self.activeTabID = firstTab.id
        self.terminalSession = PTYTerminalSession(
            initialDirectory: startURI.localFileURL ?? FileManager.default.homeDirectoryForCurrentUser
        )

        configureTabPanes(firstTab)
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
        guard let keyWindow = NSApp.keyWindow,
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
        for tab in removed {
            closedTabs.append(ClosedTabSnapshot(
                leftURI: tab.leftPane.currentURI,
                rightURI: tab.rightPane.currentURI,
                isDualPane: tab.isDualPane
            ))
            paneBridges.removeValue(forKey: tab.leftPane.id)
            paneBridges.removeValue(forKey: tab.rightPane.id)
        }
        let overflow = closedTabs.count - Self.maxClosedTabs
        if overflow > 0 {
            closedTabs.removeFirst(overflow)
        }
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
            Task {
                do {
                    let tempURL = try await router.materializeToLocalTemp(uri: item.uri)
                    await MainActor.run {
                        _ = NSWorkspace.shared.open(tempURL)
                    }
                } catch {
                    await MainActor.run {
                        self.showToast("无法打开文件：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    public func browseArchive(_ item: FileItem, in pane: PaneViewModel? = nil) {
        let targetPane = pane ?? activePane
        if let localPath = item.uri.localFileURL?.path {
            let archiveURI = FileURI.archive(filePath: localPath, innerPath: "")
            targetPane.navigate(to: archiveURI, recordHistory: true)
            showToast("已以虚拟目录直读压缩包「\(item.name)」")
        } else if item.uri.isArchive {
            targetPane.navigate(to: item.uri, recordHistory: true)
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
        cutboard.cut(items.map(\.uri))
        showToast("已剪切 \(items.count) 项 · 切至目标目录按 ⌘V 移动，Esc 取消")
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
            showToast("剪贴板中没有可粘贴的文件")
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
            let finalURI = await Self.resolveUniqueURI(baseURI: baseURI, isDirectory: true, router: router)
            do {
                try await self.undoManager.performCreateDirectory(at: finalURI)
                await MainActor.run {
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
            let finalURI = await Self.resolveUniqueURI(baseURI: baseURI, isDirectory: false, router: router)
            do {
                try await self.undoManager.performCreateFile(at: finalURI, contents: template.defaultContents)
                if template == .shellScript, let local = finalURI.localFileURL {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: local.path)
                }
                await MainActor.run {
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

    private nonisolated static func resolveUniqueURI(baseURI: FileURI, isDirectory: Bool, router: VFSRouter) async -> FileURI {
        if !(await router.exists(at: baseURI)) {
            return baseURI
        }
        return await ConflictResolver.uniqueKeepBothURI(for: baseURI, isDirectory: isDirectory) { candidate in
            await router.exists(at: candidate)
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
        Task {
            do {
                let records = try await self.undoManager.performTrash(uris: items.map(\.uri))
                await MainActor.run {
                    self.reloadAllVisiblePanes()
                    if records.count == items.count {
                        self.showToast("已移至废纸篓（\(items.count) 项，按 ⌘Z 可撤销）")
                    } else {
                        self.showToast("已移至废纸篓（\(items.count) 项）")
                    }
                }
            } catch TransferError.trashNotSupportedOnVolume(let volumeName, let unsupportedURIs) {
                await MainActor.run {
                    self.reloadAllVisiblePanes()
                    self.confirmAndDeleteFromTrashlessVolume(
                        uris: unsupportedURIs,
                        volumeName: volumeName
                    )
                }
            } catch {
                await MainActor.run {
                    self.showToast("移至废纸篓失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func confirmAndDeleteFromTrashlessVolume(uris: [FileURI], volumeName: String) {
        guard !uris.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = uris.count == 1
            ? "宗卷「\(volumeName)」不支持废纸篓，是否立即删除「\(uris[0].lastPathComponent)」？"
            : "宗卷「\(volumeName)」不支持废纸篓，是否立即删除这 \(uris.count) 个项目？"
        alert.informativeText = "该挂载卷宗没有系统废纸篓。选择「立即删除」将直接从挂载盘中删除项目，无法通过 ⌘Z 撤销（部分网盘可在其网页端回收站中找回）。"
        alert.addButton(withTitle: "立即删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            do {
                for uri in uris {
                    try await self.router.deletePermanently(itemAt: uri)
                }
                await MainActor.run {
                    self.reloadAllVisiblePanes()
                    self.showToast("已从「\(volumeName)」删除 \(uris.count) 项")
                }
            } catch {
                await MainActor.run {
                    self.showToast("删除失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func deletePermanently(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = items.count == 1
            ? "确定要立即永久删除「\(items[0].name)」吗？"
            : "确定要立即永久删除这 \(items.count) 个项目吗？"
        alert.informativeText = "此操作不可撤销，文件不会进入废纸篓。"
        alert.addButton(withTitle: "永久删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            do {
                for item in items {
                    try await self.router.deletePermanently(itemAt: item.uri)
                }
                await MainActor.run {
                    self.reloadAllVisiblePanes()
                    self.showToast("已永久删除 \(items.count) 项")
                }
            } catch {
                await MainActor.run {
                    self.showToast("永久删除失败：\(error.localizedDescription)")
                }
            }
        }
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
        let baseName = items.count == 1 ? items[0].baseName : "归档"
        let zipURI = destinationDirectory.appendingPathComponent("\(baseName).zip")
        let jobID = transferEngine.enqueueCompress(sources: items.map(\.uri), to: zipURI)
        showToast("正在压缩为 \(zipURI.lastPathComponent)…")
        refreshAfterJob(jobID)
    }

    public func extractArchive(item: FileItem, to destinationDirectory: FileURI) {
        let targetDir = destinationDirectory.appendingPathComponent(item.baseName, isDirectory: true)
        let jobID = transferEngine.enqueueExtract(archiveURI: item.uri, to: targetDir)
        showToast("正在解压「\(item.name)」…")
        refreshAfterJob(jobID)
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

    public func handleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool) {
        guard !sourceURIs.isEmpty else { return }
        let jobID: UUID
        if isCopy {
            jobID = transferEngine.enqueueCopy(sources: sourceURIs, to: destinationURI)
            showToast("正在复制 \(sourceURIs.count) 项到「\(destinationURI.lastPathComponent)」…")
        } else {
            jobID = transferEngine.enqueueMove(sources: sourceURIs, to: destinationURI, consumeCutboard: false)
            showToast("正在移动 \(sourceURIs.count) 项到「\(destinationURI.lastPathComponent)」…")
        }
        refreshAfterJob(jobID)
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

    public func openInEditor(items: [FileItem], tool: ExternalToolDescriptor?) {
        let chosenApp = tool.flatMap { desc in externalTools.installedEditors.first(where: { $0.id == desc.id }) }
            ?? externalTools.defaultEditor
        guard let app = chosenApp else {
            showToast("未检测到已安装的代码编辑器")
            return
        }
        let targets = items.isEmpty ? [activePane.currentURI] : items.map(\.uri)
        for uri in targets {
            _ = externalTools.openInEditor(uri: uri, app: app)
        }
        showToast("已在 \(app.name) 中打开")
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
        for editor in externalTools.installedEditors {
            list.append(PaletteCommand(
                id: "ext.ed.\(editor.id)",
                title: "在 \(editor.name) 中打开选中项或当前目录",
                category: "外部工具",
                symbolName: "chevron.left.forwardslash.chevron.right"
            ) { [weak self] in
                guard let self else { return }
                let target = self.activePane.primarySelectedItem?.uri ?? self.activePane.currentURI
                _ = self.externalTools.openInEditor(uri: target, app: editor)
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

    public func reloadAllVisiblePanes() {
        activeTab.leftPane.reload(preserveSelection: true)
        if activeTab.isDualPane {
            activeTab.rightPane.reload(preserveSelection: true)
        }
    }

    public func reloadVisiblePanes(matching directoryURI: FileURI) {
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
            await MainActor.run {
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
        tab.leftPane.onDirectoryNavigated = { [weak self] uri in
            guard let self, self.activePane.id == tab.leftPane.id else { return }
            if self.showTerminal {
                self.terminalSession.syncDirectory(to: uri)
            }
        }
        tab.leftPane.onRemoteLoadSucceeded = { [weak self] uri in
            self?.markRemoteConnected(for: uri)
        }
        tab.rightPane.onDirectoryNavigated = { [weak self] uri in
            guard let self, self.activePane.id == tab.rightPane.id else { return }
            if self.showTerminal {
                self.terminalSession.syncDirectory(to: uri)
            }
        }
        tab.rightPane.onRemoteLoadSucceeded = { [weak self] uri in
            self?.markRemoteConnected(for: uri)
        }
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

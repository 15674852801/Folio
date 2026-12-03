import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem
import FolioTransfer
import FolioBrowserViews
import FolioTerminalAndSystem

/// Complete Folio Main Browser Window with full-bleed behind-window vibrancy,
/// floating glass islands in the unified 46pt top chrome bar, spring-animated Liquid Glass
/// tab & view-mode switchers, elevated rounded content canvas card, and zero-jank AppKit views.
public struct MainBrowserView: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable public var workspace: WorkspaceViewModel

    @Namespace private var viewModeNamespace
    @Namespace private var tabNamespace

    @State private var sidebarWidth: CGFloat = 256
    @State private var terminalHeight: CGFloat = 190
    @State private var dualSplitRatio: CGFloat = 0.5
    @State private var keyEventMonitor: Any?

    public init(workspace: WorkspaceViewModel) {
        self.workspace = workspace
    }

    public var body: some View {
        ZStack {
            // Full-bleed translucent macOS vibrancy backdrop (allows wallpaper tint & Liquid Glass depth)
            FolioWindowBackdrop()

            VStack(spacing: 0) {
                integratedTopBar
                mainSplitBody
            }

            // Cmd+K Global Command Palette Overlay
            if workspace.showCommandPalette {
                CommandPaletteView(
                    commands: workspace.buildPaletteCommands(),
                    onDismiss: {
                        withAnimation(FolioMotion.panelSpring) {
                            workspace.showCommandPalette = false
                        }
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                .zIndex(50)
            }

            // Floating Toast Notification Pill
            if let toast = workspace.toastMessage {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Circle()
                            .fill(FolioColors.accent)
                            .frame(width: 7, height: 7)
                        Text(toast)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(FolioColors.textPrimary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .folioSurface(.popoverPanel, cornerRadius: 999)
                    .padding(.bottom, 42)
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(60)
            }
        }
        .ignoresSafeArea(.all, edges: .top)
        .environment(\.folioDensity, workspace.density)
        .preferredColorScheme(workspace.appearance.colorScheme)
        .animation(FolioMotion.panelSpring, value: workspace.showCommandPalette)
        .animation(FolioMotion.snappySpring, value: workspace.toastMessage)
        .sheet(isPresented: Binding(
            get: { workspace.batchRenameTargetItems != nil },
            set: { if !$0 { workspace.batchRenameTargetItems = nil } }
        )) {
            if let targets = workspace.batchRenameTargetItems {
                BatchRenameSheet(
                    items: targets,
                    router: workspace.router,
                    undoManager: workspace.undoManager,
                    onCompleted: { pairs in
                        workspace.reloadAllVisiblePanes()
                        workspace.showToast("批量重命名完成（\(pairs.count) 项），支持 ⌘Z 一键撤销")
                    }
                )
            }
        }
        .sheet(isPresented: $workspace.showCloudDriveSheet) {
            CloudDriveSheet(
                drive: workspace.editingCloudDrive,
                hiddenSystemDrives: workspace.hiddenSystemCloudDrives,
                onRestoreSystemDrive: { drive in
                    workspace.restoreSystemCloudDrive(drive)
                },
                onSave: { drive in
                    workspace.saveCustomCloudDrive(drive)
                },
                onDelete: { drive in
                    workspace.deleteCustomCloudDrive(drive)
                }
            )
        }
        .sheet(isPresented: $workspace.showRemoteSheet) {
            RemoteConnectionSheet(
                bookmark: workspace.editingRemoteBookmark,
                onSave: { bookmark, secret in
                    workspace.saveRemoteBookmark(bookmark, secret: secret)
                },
                onDelete: { bookmark in
                    workspace.deleteRemoteBookmark(bookmark)
                }
            )
        }
        .sheet(isPresented: $workspace.showUpdateSheet) {
            UpdateSheet(updateManager: workspace.updateManager)
        }
        .sheet(isPresented: $workspace.showPostUpdatePermissionSheet) {
            PostUpdatePermissionSheet(
                systemIntegration: workspace.systemIntegration,
                prompt: workspace.systemIntegration.makeCurrentPermissionGuidePrompt(),
                onDismissForThisVersion: {
                    workspace.dismissPostUpdatePermissionSheet()
                },
                onPermissionRestored: {
                    workspace.showPostUpdatePermissionSheet = false
                    workspace.showToast("完全磁盘访问权限已恢复生效")
                }
            )
        }
        .sheet(item: Binding(
            get: { workspace.conflictResolver.activePrompt },
            set: { _ in }
        )) { prompt in
            ConflictResolutionSheet(
                prompt: prompt,
                pendingCount: workspace.conflictResolver.pendingCount,
                onResolve: { resolution, applyToAll in
                    workspace.conflictResolver.resolve(promptID: prompt.id, with: resolution, applyToAll: applyToAll)
                },
                onCancelJob: { jobID in
                    workspace.transferEngine.cancel(jobID: jobID)
                }
            )
        }
        .onAppear {
            let openMain = openWindow
            workspace.openMainWindowHandler = {
                openMain(id: "main-browser")
            }
            installKeyboardMonitor()
            NSApp?.appearance = workspace.appearance.nsAppearance
            AppDelegate.configureMainWindowChrome()
            DispatchQueue.main.async {
                AppDelegate.configureMainWindowChrome()
            }
        }
        .onDisappear {
            removeKeyboardMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            workspace.handleAppDidBecomeActiveForPermissions()
        }
    }

    // MARK: - 1. Unified 46pt Floating Glass-Island Top Chrome Bar

    private var integratedTopBar: some View {
        HStack(spacing: 10) {
            // Clearance aligned horizontally with macOS traffic lights
            Color.clear
                .frame(width: 72, height: 1)
                .allowsHitTesting(false)

            // Island 1: Sidebar Toggle + History Navigation (Back / Forward / Up)
            GlassIslandContainer(spacing: 1, horizontalPadding: 4, verticalPadding: 3) {
                Button {
                    withAnimation(FolioMotion.panelSpring) {
                        workspace.showSidebar.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: workspace.showSidebar, horizontalPadding: 4, verticalPadding: 3))
                .help("显示 / 隐藏左侧栏 (⌘⌥S)")

                Rectangle()
                    .fill(FolioColors.borderSubtle)
                    .frame(width: 0.5, height: 14)
                    .padding(.horizontal, 2)

                navIconButton(
                    symbol: "chevron.left",
                    enabled: workspace.activePane.canGoBack,
                    help: "后退 (⌘[)"
                ) {
                    workspace.activePane.goBack()
                }
                navIconButton(
                    symbol: "chevron.right",
                    enabled: workspace.activePane.canGoForward,
                    help: "前进 (⌘])"
                ) {
                    workspace.activePane.goForward()
                }
                navIconButton(
                    symbol: "chevron.up",
                    enabled: workspace.activePane.canGoUp,
                    help: "返回上级目录 (⌘↑)"
                ) {
                    workspace.activePane.goUp()
                }
            }

            // Island 2: Fluid Multi-Tab Strip with Matched-Geometry Active Capsule
            tabsStrip

            // Island 3: Fluid Spring-Sliding 3-View Segmented Switcher
            viewModeIsland

            // Subtle Post-Update Permission Pill (0pt footprint unless FDA was lost after update)
            if workspace.systemIntegration.needsPostUpdatePermissionAttention {
                postUpdatePermissionBadgeButton
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            }

            // Subtle Unread Update Badge Pill (0pt footprint when up-to-date)
            if workspace.updateManager.hasUnreadAvailableUpdate {
                updateAvailableBadgeButton
                    .transition(.scale(scale: 0.92).combined(with: .opacity))
            }

            // Island 4: Unified Right Efficiency Controls Island
            rightControlsIsland
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: 46)
        .background(FolioColors.toolbarBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 0.5)
        }
    }

    private func navIconButton(symbol: String, enabled: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .frame(width: 20, height: 20)
        }
        .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 3, verticalPadding: 3))
        .disabled(!enabled)
        .help(help)
    }

    private var tabsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(workspace.tabs) { tab in
                    TopTabChip(
                        tab: tab,
                        isActive: tab.id == workspace.activeTabID,
                        canClose: workspace.tabs.count > 1,
                        namespace: tabNamespace,
                        onSelect: {
                            withAnimation(FolioMotion.snappySpring) {
                                workspace.switchToTab(id: tab.id)
                            }
                        },
                        onClose: {
                            withAnimation(FolioMotion.snappySpring) {
                                workspace.closeTab(id: tab.id)
                            }
                        }
                    )
                }

                // Subtle borderless "+" button
                Button {
                    withAnimation(FolioMotion.snappySpring) {
                        workspace.openNewTab()
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 3, verticalPadding: 2))
                .help("新建标签页 (⌘T)")
            }
            .padding(.horizontal, 2)
        }
        .folioScrollEdgeSafe()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var viewModeIsland: some View {
        GlassIslandContainer(spacing: 2, horizontalPadding: 3, verticalPadding: 3) {
            ForEach(BrowserViewMode.allCases) { mode in
                let isSelected = workspace.viewMode == mode
                Button {
                    withAnimation(FolioMotion.snappySpring) {
                        workspace.viewMode = mode
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode.symbolName)
                            .font(.system(size: 11, weight: .medium))
                        Text(mode.localizedTitle)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    }
                    .foregroundStyle(isSelected ? Color.white : FolioColors.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background {
                        if isSelected {
                            Capsule(style: .continuous)
                                .fill(FolioColors.selectedSolid)
                                .overlay(
                                    Capsule(style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: [FolioColors.selectedSolidTopHighlight, .clear],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                        )
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(FolioColors.selectedSolidTopHighlight, lineWidth: 0.75)
                                )
                                .shadow(color: FolioColors.accent.opacity(0.24), radius: 4, y: 1)
                                .matchedGeometryEffect(id: "activeViewModePill", in: viewModeNamespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("切换\(mode.localizedTitle)视图")
            }
        }
    }

    private var postUpdatePermissionBadgeButton: some View {
        Button {
            workspace.openPostUpdatePermissionSheet()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("权限待重授")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(FolioColors.gitModified)
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(
                Capsule(style: .continuous)
                    .fill(FolioColors.gitModified.opacity(0.14))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(FolioColors.gitModified.opacity(0.36), lineWidth: 0.7)
                    )
            )
        }
        .buttonStyle(.plain)
        .help("检测到更新后完全磁盘访问权限失效，点击查看 3 步快速重新授权引导")
    }

    private var updateAvailableBadgeButton: some View {
        let tag = workspace.updateManager.availableUpdate?.tagName ?? ""
        return Button {
            workspace.openUpdateSheet(checkImmediately: false)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(FolioColors.gitAdded)
                    .frame(width: 6.5, height: 6.5)
                Text("发现新版本")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(FolioColors.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(
                Capsule(style: .continuous)
                    .fill(FolioColors.accentSoft)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.7)
                    )
            )
        }
        .buttonStyle(.plain)
        .help(tag.isEmpty ? "发现 Folio 新版本，点击查看更新详情" : "发现 Folio \(tag)，点击查看更新说明并一键升级")
    }

    private var rightControlsIsland: some View {
        GlassIslandContainer(spacing: 2, horizontalPadding: 4, verticalPadding: 3) {
            // Dual-Pane Toggle (Cmd+\)
            Button {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.toggleDualPane()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11.5, weight: .medium))
                    Text("双栏")
                        .font(.system(size: 11.5, weight: workspace.activeTab.isDualPane ? .semibold : .medium))
                }
            }
            .buttonStyle(ToolbarIconButtonStyle(isActive: workspace.activeTab.isDualPane, horizontalPadding: 8, verticalPadding: 4))
            .help("一键切换单栏 / 左右双栏 (⌘\\)")

            // Live Transfer Queue Pill
            transferQueueButton

            // Embedded Synced Terminal Toggle
            Button {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showTerminal.toggle()
                }
            } label: {
                Image(systemName: "terminal")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 22, height: 20)
            }
            .buttonStyle(ToolbarIconButtonStyle(isActive: workspace.showTerminal, horizontalPadding: 4, verticalPadding: 3))
            .help("展开 / 收起底部内嵌同步终端 (⌃` / ⌘J)")

            // Right Inspector Toggle
            Button {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showInspector.toggle()
                }
            } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: 22, height: 20)
            }
            .buttonStyle(ToolbarIconButtonStyle(isActive: workspace.showInspector, horizontalPadding: 4, verticalPadding: 3))
            .help("显示 / 隐藏右侧 Inspector 预览 (⌘⌥I)")

            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(width: 0.5, height: 14)
                .padding(.horizontal, 1)

            // Cmd+K Global Command Palette Button
            Button {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showCommandPalette.toggle()
                }
            } label: {
                HStack(spacing: 2.5) {
                    Image(systemName: "command")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("K")
                        .font(FolioTypography.monoPath(11))
                }
            }
            .buttonStyle(ToolbarIconButtonStyle(isActive: workspace.showCommandPalette, horizontalPadding: 7, verticalPadding: 4))
            .help("打开全局命令面板 (⌘K)")
        }
    }

    private var transferQueueButton: some View {
        let engine = workspace.transferEngine
        let hasActive = engine.hasActiveJobs
        let pct = Int((engine.overallProgress * 100).rounded())

        return Button {
            workspace.showTransferPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                if hasActive {
                    TransferPulseDot(isRunning: engine.hasRunningJobs)
                    Text("\(pct)%")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                } else {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 20, height: 20)
                }
            }
        }
        .buttonStyle(ToolbarIconButtonStyle(isActive: hasActive || workspace.showTransferPopover, horizontalPadding: hasActive ? 8 : 4, verticalPadding: 3))
        .help("文件传输任务队列")
        .popover(isPresented: $workspace.showTransferPopover, arrowEdge: .bottom) {
            TransferQueuePopover(
                engine: workspace.transferEngine,
                onRevealDestination: { destURI in
                    workspace.showTransferPopover = false
                    workspace.activePane.navigate(to: destURI, recordHistory: true)
                }
            )
        }
    }

    // MARK: - 2. Floating Depth Body (Vibrancy Sidebar + Elevated Rounded Canvas Card + Floating Inspector)

    private var mainSplitBody: some View {
        HStack(spacing: 0) {
            // Left Translucent Sidebar (floats directly over FolioWindowBackdrop vibrancy)
            if workspace.showSidebar {
                SidebarView(
                    currentURI: workspace.activePane.currentURI,
                    activeTagFilter: workspace.activePane.activeTagFilter,
                    showHiddenFiles: workspace.showHiddenFiles,
                    treeRoots: workspace.sidebarTreeRoots,
                    favorites: workspace.favorites,
                    volumes: workspace.volumes,
                    systemCloudDrives: workspace.systemCloudDrives,
                    hiddenSystemCloudDrives: workspace.hiddenSystemCloudDrives,
                    customCloudDrives: workspace.customCloudDrives,
                    remoteBookmarks: workspace.remoteBookmarks,
                    connectedRemoteIDs: workspace.connectedRemoteIDs,
                    onNavigate: { uri in
                        workspace.activePane.activeTagFilter = nil
                        workspace.activePane.navigate(to: uri, recordHistory: true)
                    },
                    onOpenInNewTab: { uri in
                        workspace.openInNewTab(uri: uri)
                    },
                    onOpenInOtherPane: { uri in
                        workspace.openInOtherPane(uri: uri)
                    },
                    onEjectVolume: { vol in
                        workspace.ejectVolume(vol)
                    },
                    onToggleTagFilter: { tag in
                        if workspace.activePane.activeTagFilter == tag {
                            workspace.activePane.activeTagFilter = nil
                        } else {
                            workspace.activePane.activeTagFilter = tag
                        }
                    },
                    onAddCloudDrive: {
                        workspace.editingCloudDrive = nil
                        workspace.showCloudDriveSheet = true
                    },
                    onEditCloudDrive: { drive in
                        workspace.editingCloudDrive = drive
                        workspace.showCloudDriveSheet = true
                    },
                    onDeleteCloudDrive: { drive in
                        workspace.deleteCustomCloudDrive(drive)
                    },
                    onHideSystemCloudDrive: { drive in
                        workspace.hideSystemCloudDrive(drive)
                    },
                    onRestoreAllHiddenCloudDrives: {
                        workspace.restoreAllHiddenSystemCloudDrives()
                    },
                    onRefreshCloudDrives: {
                        workspace.refreshCloudDrives(showFeedback: true)
                    },
                    onAddRemote: {
                        workspace.editingRemoteBookmark = nil
                        workspace.showRemoteSheet = true
                    },
                    onEditRemote: { bookmark in
                        workspace.editingRemoteBookmark = bookmark
                        workspace.showRemoteSheet = true
                    },
                    onDeleteRemote: { bookmark in
                        workspace.deleteRemoteBookmark(bookmark)
                    },
                    onDisconnectRemote: { bookmark in
                        workspace.disconnectRemoteBookmark(bookmark)
                    },
                    onRemoveFavorite: { fav in
                        workspace.removeFavorite(fav)
                    }
                )
                .frame(width: sidebarWidth)
                .transition(.move(edge: .leading).combined(with: .opacity))

                SidebarResizeHandle(
                    width: $sidebarWidth,
                    minWidth: 210,
                    maxWidth: 360,
                    defaultWidth: 256
                )
            }

            // Center Main Content Workspace: opaque clean canvas (zero clipShape/shadow over NSViewRepresentable
            // to prevent macOS 27 NSHostingView offscreen layer reordering, and zero dirty outer border gaps).
            VStack(spacing: 0) {
                panesContainer

                if workspace.showTerminal {
                    terminalResizeHandle
                    EmbeddedTerminalView(
                        session: workspace.terminalSession,
                        activePaneURI: workspace.activePane.currentURI,
                        onNavigatePane: { uri in
                            workspace.activePane.navigate(to: uri, recordHistory: true)
                        },
                        onClose: {
                            withAnimation(FolioMotion.panelSpring) {
                                workspace.showTerminal = false
                            }
                        }
                    )
                    .frame(height: terminalHeight)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                bottomStatusBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Right Collapsible Inspector Panel
            if workspace.showInspector {
                InspectorView(
                    item: workspace.activePane.primarySelectedItem,
                    currentDirectoryURI: workspace.activePane.currentURI,
                    currentDirectoryFolderCount: workspace.activePane.displayedFolderCount,
                    currentDirectoryFileCount: workspace.activePane.displayedFileCount,
                    selectedCount: workspace.activePane.selectedURIs.count,
                    router: workspace.router,
                    onCopyAbsolutePath: { uri in
                        workspace.copyAbsolutePaths([uri], shellEscaped: false)
                    },
                    onOpenInNewTab: { uri in
                        workspace.openInNewTab(uri: uri)
                    },
                    onQuickLook: { item in
                        QuickLookController.shared.togglePreview(for: [item], router: workspace.router)
                    },
                    onToggleTag: { item, tag in
                        workspace.toggleTag(tag, on: [item])
                    },
                    onOpenArchiveOrFolder: { item in
                        workspace.openItem(item)
                    },
                    onToast: { msg in
                        workspace.showToast(msg)
                    }
                )
                .frame(width: 274)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 3. Single / Dual Panes Container

    private var panesContainer: some View {
        let tab = workspace.activeTab
        return GeometryReader { geo in
            if tab.isDualPane {
                DualPaneSplitView(
                    workspace: workspace,
                    leftPane: tab.leftPane,
                    rightPane: tab.rightPane,
                    isLeftActive: tab.activeSide == .left,
                    isRightActive: tab.activeSide == .right,
                    dualSplitRatio: $dualSplitRatio,
                    totalWidth: geo.size.width
                )
            } else {
                BrowserPaneColumnView(
                    workspace: workspace,
                    pane: tab.leftPane,
                    isActive: true,
                    isDualPane: false
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var terminalResizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: 5)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let next = terminalHeight - value.translation.height
                        terminalHeight = min(max(next, 110), 420)
                    }
            )
    }

    // MARK: - 4. Crisp Minimal Bottom Status Bar (Integrated Inside Elevated Canvas)

    private var bottomStatusBar: some View {
        let pane = workspace.activePane
        let totalCount = pane.displayedItems.count
        let selectedItems = pane.selectedItems
        let selectedBytes: Int64 = selectedItems.compactMap(\.size).reduce(0, +)

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Text("共 \(totalCount) 项")
                Text("·")
                if selectedItems.isEmpty {
                    Text("未选中")
                } else if selectedItems.count == 1 {
                    Text("已选「\(selectedItems[0].name)」")
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("已选 \(selectedItems.count) 项")
                }
                if selectedBytes > 0 {
                    Text("·")
                    Text(FolioFormatters.formattedByteCount(selectedBytes))
                }
                if workspace.activeTab.isDualPane {
                    Text("·")
                    Text("焦点：\(workspace.activeTab.activeSide == .left ? "左栏" : "右栏")")
                        .foregroundStyle(FolioColors.accent)
                }
            }
            .font(FolioTypography.statusBar)
            .foregroundStyle(FolioColors.textSecondary)

            Spacer(minLength: 8)

            // True Cmd+X Ghost Cut Status Banner with Cancel button
            if let cutBanner = workspace.cutboard.statusBannerText {
                HStack(spacing: 6) {
                    Image(systemName: "scissors")
                        .font(.system(size: 10))
                    Text(cutBanner)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                    Button("取消") {
                        workspace.cancelCut()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .underline()
                    .buttonStyle(.plain)
                }
                .foregroundStyle(FolioColors.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 2)
                .background(Capsule().fill(FolioColors.accentSoft))
                .transition(.scale.combined(with: .opacity))
            }

            // Grid Zoom Slider (shown in Icon Grid View)
            if workspace.viewMode == .grid {
                HStack(spacing: 5) {
                    Image(systemName: "photo")
                        .font(.system(size: 9.5))
                        .foregroundStyle(FolioColors.textTertiary)
                    Slider(value: $workspace.gridIconSize, in: 48...160)
                        .controlSize(.mini)
                        .frame(width: 84)
                    Image(systemName: "photo")
                        .font(.system(size: 12.5))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .transition(.opacity)
            }

            if let diskText = workspace.currentVolumeFreeSpaceText {
                Text(diskText)
                    .font(FolioTypography.statusBar)
                    .foregroundStyle(FolioColors.textTertiary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(FolioColors.canvas)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 0.5)
        }
    }

    // MARK: - 5. Local Keyboard Shortcut Monitor

    private func installKeyboardMonitor() {
        removeKeyboardMonitor()
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Only intercept when a main browser window is key (avoid stealing keys from Settings/Sheets)
            guard let keyWindow = NSApp.keyWindow,
                  keyWindow.sheetParent == nil,
                  keyWindow.attachedSheet == nil else {
                return event
            }

            let responder = keyWindow.firstResponder
            let isEditingText = (responder is NSTextView) || (responder is NSTextField)
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            // Escape closes Command Palette or cancels ghost cut state
            if event.keyCode == 53 && mods.isEmpty {
                if workspace.showCommandPalette {
                    withAnimation(FolioMotion.panelSpring) {
                        workspace.showCommandPalette = false
                    }
                    return nil
                }
                if !isEditingText && workspace.cutboard.isCutting {
                    workspace.cancelCut()
                    return nil
                }
            }

            // Ctrl+` toggles embedded synced terminal even while inside text/terminal views
            if mods == [.control] && event.keyCode == 50 {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showTerminal.toggle()
                }
                return nil
            }

            // Cmd+1..9 switches tabs directly
            if mods == [.command], let chars = event.charactersIgnoringModifiers, let digit = Int(chars), (1...9).contains(digit) {
                withAnimation(FolioMotion.snappySpring) {
                    workspace.switchToTab(index: digit - 1)
                }
                return nil
            }

            // Skip bare-key shortcuts while user is typing in path input, filter box, rename field, or PTY terminal
            if isEditingText {
                return event
            }

            // Tab switches focus between left & right panes in Dual-Pane mode
            if event.keyCode == 48 && mods.isEmpty && workspace.activeTab.isDualPane {
                withAnimation(FolioMotion.snappySpring) {
                    workspace.toggleActivePaneSide()
                }
                return nil
            }

            // '/' focuses instant directory filter
            if mods.isEmpty && event.charactersIgnoringModifiers == "/" {
                workspace.activePane.isSpotlightMode = false
                workspace.activePane.filterFocusTrigger += 1
                return nil
            }

            // Space toggles Quick Look
            if event.keyCode == 49 && mods.isEmpty {
                let selected = workspace.activePane.selectedItems
                if !selected.isEmpty {
                    QuickLookController.shared.togglePreview(for: selected, router: workspace.router)
                    return nil
                }
            }

            // Enter / F2 honoring ShortcutManager's Enter-key preset
            if event.keyCode == 36 && mods.isEmpty { // Return
                let selected = workspace.activePane.selectedItems
                if let first = selected.first {
                    if workspace.shortcutManager.enterOpensItem {
                        workspace.openItem(first)
                    } else {
                        workspace.activePane.sendCommand(.beginInlineRename(first.uri))
                    }
                    return nil
                }
            }

            if event.keyCode == 120 && mods.isEmpty { // F2
                if let first = workspace.activePane.primarySelectedItem {
                    workspace.activePane.sendCommand(.beginInlineRename(first.uri))
                    return nil
                }
            }

            // Cmd+Delete moves selected items to Trash (Cmd+Opt+Delete deletes permanently)
            if event.keyCode == 51 && mods == [.command] {
                let selected = workspace.activePane.selectedItems
                if !selected.isEmpty {
                    workspace.trashItems(selected)
                    return nil
                }
            }
            if event.keyCode == 51 && mods == [.command, .option] {
                let selected = workspace.activePane.selectedItems
                if !selected.isEmpty {
                    workspace.deletePermanently(selected)
                    return nil
                }
            }

            return event
        }
    }

    private func removeKeyboardMonitor() {
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }
    }
}

// MARK: - Refined Interactive Top Tab Chip (Borderless Rest + Matched-Geometry Active Capsule)

private struct TopTabChip: View {
    let tab: BrowserTab
    let isActive: Bool
    let canClose: Bool
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false
    @State private var isCloseHovering = false

    var body: some View {
        HStack(spacing: 5) {
            if tab.activePane.currentURI.isArchive {
                Image(systemName: "doc.zipper")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(FolioColors.archiveBadge)
            } else if tab.activePane.currentURI.isRemote {
                Image(systemName: FolioIcons.symbolName(for: tab.activePane.currentURI.scheme))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(FolioColors.remoteBadge)
            } else {
                Image(systemName: "folder.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(isActive ? FolioColors.accent : FolioColors.textTertiary)
            }

            Text(tab.title)
                .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? FolioColors.textPrimary : (isHovering ? FolioColors.textPrimary : FolioColors.textSecondary))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 136)

            if canClose {
                let showClose = isHovering || isActive
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(isCloseHovering ? FolioColors.textPrimary : FolioColors.textTertiary)
                        .frame(width: 15, height: 15)
                        .background(
                            Circle()
                                .fill(isCloseHovering ? FolioColors.hover : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .opacity(showClose ? 1 : 0)
                .scaleEffect(showClose ? 1 : 0.75)
                .animation(FolioMotion.microSpring, value: showClose)
                .onHover { isCloseHovering = $0 }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
            if isActive {
                Capsule(style: .continuous)
                    .fill(FolioColors.glassIslandFill)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.9)
                    )
                    .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
                    .matchedGeometryEffect(id: "activeTabPill", in: namespace)
            } else if isHovering {
                Capsule(style: .continuous)
                    .fill(FolioColors.hover)
            }
        }
        .contentShape(Capsule())
        .animation(FolioMotion.microSpring, value: isHovering)
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onSelect)
    }
}

// MARK: - Transfer Active Pulse Indicator

private struct TransferPulseDot: View {
    let isRunning: Bool
    @State private var pulsing = false

    var body: some View {
        ZStack {
            if isRunning {
                Circle()
                    .fill(FolioColors.gitAdded.opacity(0.35))
                    .frame(width: 11, height: 11)
                    .scaleEffect(pulsing ? 1.35 : 0.8)
                    .opacity(pulsing ? 0 : 0.9)
                    .animation(.easeOut(duration: 1.1).repeatForever(autoreverses: false), value: pulsing)
            }
            Circle()
                .fill(isRunning ? FolioColors.gitAdded : FolioColors.gitModified)
                .frame(width: 6.5, height: 6.5)
        }
        .onAppear { pulsing = true }
    }
}

// MARK: - Standalone Pane Column & Dual-Pane Split (Avoids Local @Bindable in Release SIL)

private struct DualPaneSplitView: View {
    @Bindable var workspace: WorkspaceViewModel
    let leftPane: PaneViewModel
    let rightPane: PaneViewModel
    let isLeftActive: Bool
    let isRightActive: Bool
    @Binding var dualSplitRatio: CGFloat
    let totalWidth: CGFloat

    var body: some View {
        let leftWidth = max(260, min(totalWidth - 260, totalWidth * dualSplitRatio))
        HStack(spacing: 0) {
            BrowserPaneColumnView(
                workspace: workspace,
                pane: leftPane,
                isActive: isLeftActive,
                isDualPane: true
            )
            .frame(width: leftWidth)

            DualPaneSplitDivider(
                dualSplitRatio: $dualSplitRatio,
                leftWidth: leftWidth,
                totalWidth: totalWidth
            )

            BrowserPaneColumnView(
                workspace: workspace,
                pane: rightPane,
                isActive: isRightActive,
                isDualPane: true
            )
            .frame(maxWidth: .infinity)
        }
    }
}

private struct BrowserPaneColumnView: View {
    @Bindable var workspace: WorkspaceViewModel
    @Bindable var pane: PaneViewModel
    let isActive: Bool
    let isDualPane: Bool

    var body: some View {
        let bridge = workspace.bridge(for: pane)
        let cutURIs = workspace.cutboard.cutSet

        VStack(spacing: 0) {
            // 2pt Accent Top Glow Bar (visible cleanly in Dual-Pane mode for crystal-clear active focus)
            if isDualPane {
                FolioPaneFocusBar(isActive: isActive)
            }

            // Dedicated Top Pane Toolbar (Current Folder + Git Pill + Hierarchy Controls + Copy Path + Filter)
            PaneToolbarView(
                currentURI: pane.currentURI,
                gitSummary: pane.gitSummary,
                filterQuery: $pane.filterQuery,
                isSpotlightMode: $pane.isSpotlightMode,
                filterFieldFocusTrigger: pane.filterFocusTrigger,
                isActivePane: isActive,
                isDualPane: isDualPane,
                isListMode: workspace.viewMode == .list,
                showTreeGuides: workspace.showTreeGuides,
                groupByKind: workspace.groupByKind,
                onExpandAll: {
                    pane.sendCommand(.expandAll)
                },
                onCollapseAll: {
                    pane.sendCommand(.collapseAll)
                },
                onToggleTreeGuides: {
                    workspace.showTreeGuides.toggle()
                },
                onToggleGroupByKind: {
                    workspace.groupByKind.toggle()
                },
                onNavigate: { uri in
                    pane.navigate(to: uri, recordHistory: true)
                },
                onCopyCurrentPath: {
                    workspace.copyAbsolutePaths([pane.currentURI], shellEscaped: false)
                },
                onActivatePane: {
                    workspace.focusPane(pane)
                }
            )

            // Active Filter / Tag Banner if active
            if pane.activeTagFilter != nil || pane.isSpotlightMode {
                HStack(spacing: 8) {
                    if let tag = pane.activeTagFilter {
                        HStack(spacing: 5) {
                            Circle().fill(FolioColors.tagColor(tag)).frame(width: 8, height: 8)
                            Text("标签筛选：\(tag.localizedName)")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(FolioColors.accent)
                        Button("清除筛选") {
                            pane.activeTagFilter = nil
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.plain)
                        .foregroundStyle(FolioColors.textSecondary)
                    }
                    if pane.isSpotlightMode {
                        Label("Spotlight 全局检索模式", systemImage: "sparkle.magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(FolioColors.accent)
                        Button("退出 Spotlight") {
                            pane.isSpotlightMode = false
                            pane.filterQuery = ""
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.plain)
                        .foregroundStyle(FolioColors.textSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(FolioColors.accentSoft.opacity(0.55))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(FolioColors.borderSubtle).frame(height: 0.5)
                }
            }

            // Main File View Area (stable view identity — zero dynamic .id() to preserve scroll position)
            ZStack {
                if let errorMsg = pane.errorMessage {
                    FolioEmptyStateView(
                        icon: "exclamationmark.triangle",
                        title: "无法打开此位置",
                        subtitle: errorMsg,
                        actionTitle: "重试",
                        action: { pane.reload(preserveSelection: false) }
                    )
                } else {
                    switch workspace.viewMode {
                    case .list:
                        HierarchicalListView(
                            directoryURI: pane.currentURI,
                            items: pane.displayedItems,
                            selectedURIs: $pane.selectedURIs,
                            cutURIs: cutURIs,
                            isPaneActive: isActive,
                            isDualPane: isDualPane,
                            options: workspace.displayOptions,
                            command: pane.pendingCommand,
                            router: workspace.router,
                            delegate: bridge
                        )
                    case .grid:
                        IconGridView(
                            directoryURI: pane.currentURI,
                            items: pane.displayedItems,
                            selectedURIs: $pane.selectedURIs,
                            cutURIs: cutURIs,
                            iconSize: workspace.gridIconSize,
                            isPaneActive: isActive,
                            options: workspace.displayOptions,
                            command: pane.pendingCommand,
                            router: workspace.router,
                            delegate: bridge
                        )
                    case .columns:
                        MillerColumnsView(
                            directoryURI: pane.currentURI,
                            items: pane.displayedItems,
                            selectedURIs: $pane.selectedURIs,
                            cutURIs: cutURIs,
                            isPaneActive: isActive,
                            options: workspace.displayOptions,
                            command: pane.pendingCommand,
                            router: workspace.router,
                            delegate: bridge
                        )
                    }
                }

                if pane.isLoading && pane.displayedItems.isEmpty {
                    ProgressView("正在加载目录…")
                        .controlSize(.small)
                        .padding(14)
                        .folioSurface(.popoverPanel, cornerRadius: 10)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Native macOS Finder-Style Full Path Bar (Full Width, Zero Middle Ellipsis, Real Icons)
            if workspace.showPathBar || pane.isEditingPath {
                FinderPathBarView(
                    currentURI: pane.currentURI,
                    selectedItem: pane.selectedURIs.count == 1 ? pane.primarySelectedItem : nil,
                    isEditingPath: $pane.isEditingPath,
                    showHiddenFiles: workspace.showHiddenFiles,
                    isActivePane: isActive,
                    isDualPane: isDualPane,
                    onNavigate: { uri in
                        if uri == pane.currentURI {
                            pane.selectedURIs = []
                        } else {
                            pane.navigate(to: uri, recordHistory: true)
                        }
                    },
                    onOpenSelectedItem: {
                        if let item = pane.primarySelectedItem {
                            workspace.openItem(item, in: pane)
                        }
                    },
                    onQuickLookSelectedItem: {
                        if let item = pane.primarySelectedItem {
                            QuickLookController.shared.togglePreview(for: [item], router: workspace.router)
                        }
                    },
                    onOpenInNewTab: { uri in
                        workspace.openInNewTab(uri: uri)
                    },
                    onOpenInOtherPane: { uri in
                        workspace.openInOtherPane(uri: uri)
                    },
                    onCopyPath: { uri, shellEscaped in
                        workspace.copyAbsolutePaths([uri], shellEscaped: shellEscaped)
                    },
                    onOpenInTerminal: { uri in
                        workspace.openInTerminal(directoryURI: uri, tool: nil)
                    },
                    onActivatePane: {
                        workspace.focusPane(pane)
                    }
                )
            }
        }
    }
}

// MARK: - Dual-Pane Split Divider (Standalone View to Keep Release SIL Clean)

private struct DualPaneSplitDivider: View {
    @Binding var dualSplitRatio: CGFloat
    let leftWidth: CGFloat
    let totalWidth: CGFloat

    @State private var isHovering = false
    @State private var dragStartLeftWidth: CGFloat?

    var body: some View {
        Rectangle()
            .fill(isHovering ? FolioColors.accent.opacity(0.45) : FolioColors.borderSubtle)
            .frame(width: isHovering ? 1.5 : 1)
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering && !isHovering {
                    NSCursor.resizeLeftRight.push()
                } else if !hovering && isHovering {
                    NSCursor.pop()
                }
                isHovering = hovering
            }
            .onTapGesture(count: 2) {
                withAnimation(FolioMotion.snappySpring) {
                    dualSplitRatio = 0.5
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartLeftWidth == nil {
                            dragStartLeftWidth = leftWidth
                        }
                        let base = dragStartLeftWidth ?? leftWidth
                        let proposed = (base + value.translation.width) / max(1, totalWidth)
                        dualSplitRatio = min(max(proposed, 0.25), 0.75)
                    }
                    .onEnded { _ in
                        dragStartLeftWidth = nil
                    }
            )
            .help("拖拽调整双栏比例 · 双击恢复等宽")
    }
}

// MARK: - Resizable Sidebar Edge Handle (5pt hit area, zero layout gap, double-click reset)

private struct SidebarResizeHandle: View {
    @Binding var width: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let defaultWidth: CGFloat

    @State private var isHovering = false
    @State private var isDragging = false
    @State private var dragStartWidth: CGFloat?

    var body: some View {
        ZStack {
            Color.clear
            Rectangle()
                .fill((isHovering || isDragging) ? FolioColors.accent.opacity(0.35) : Color.clear)
                .frame(width: 1.5)
                .animation(FolioMotion.microSpring, value: isHovering || isDragging)
        }
        .frame(width: 5)
        .padding(.horizontal, -2.5)
        .contentShape(Rectangle())
        .zIndex(5)
        .onHover { hovering in
            if hovering && !isHovering {
                NSCursor.resizeLeftRight.push()
            } else if !hovering && isHovering {
                NSCursor.pop()
            }
            isHovering = hovering
        }
        .onTapGesture(count: 2) {
            withAnimation(FolioMotion.snappySpring) {
                width = defaultWidth
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = width
                        isDragging = true
                    }
                    let proposed = (dragStartWidth ?? width) + value.translation.width
                    width = min(max(proposed, minWidth), maxWidth)
                }
                .onEnded { _ in
                    dragStartWidth = nil
                    isDragging = false
                }
        )
        .help("拖拽调整侧栏宽度 · 双击恢复默认宽度")
    }
}

// MARK: - macOS 26+ Scroll Edge Effect Suppression

extension View {
    /// Suppresses macOS 26/27 Tahoe automatic scroll edge pockets that can render solid white overlays
    /// over scrollable sidebars, tab strips, and inspector views under custom hidden-titlebar chrome.
    @ViewBuilder
    func folioScrollEdgeSafe() -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .all)
        } else {
            self
        }
    }
}

import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem
import FolioTransfer
import FolioBrowserViews
import FolioTerminalAndSystem

@main
public struct FolioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var workspace = WorkspaceViewModel.shared

    public init() {}

    public var body: some Scene {
        WindowGroup("Folio", id: "main-browser") {
            MainBrowserView(workspace: workspace)
                .frame(minWidth: 880, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .handlesExternalEvents(matching: [])
        .commands {
            FolioMenuCommands(workspace: workspace)
        }

        Settings {
            SettingsView(workspace: workspace)
        }

        MenuBarExtra(
            "Folio",
            systemImage: "folder.badge.gearshape",
            isInserted: Binding(
                get: { workspace.showMenuBarExtra },
                set: { workspace.showMenuBarExtra = $0 }
            )
        ) {
            FolioMenuBarQuickLauncher(workspace: workspace)
        }
        .menuBarExtraStyle(.menu)
    }
}

// MARK: - Lightweight MenuBarExtra Quick Launcher

private struct FolioMenuBarQuickLauncher: View {
    @Environment(\.openWindow) private var openWindow
    let workspace: WorkspaceViewModel

    private func ensureMainWindow() {
        let openMain = openWindow
        workspace.openMainWindowHandler = {
            openMain(id: "main-browser")
        }
        workspace.summonOrOpenMainWindow()
    }

    var body: some View {
        Button("显示 Folio 主窗口") {
            ensureMainWindow()
        }

        Button("新建标签页") {
            ensureMainWindow()
            workspace.openNewTab()
        }

        if workspace.transferEngine.hasActiveJobs {
            Divider()
            let pct = Int((workspace.transferEngine.overallProgress * 100).rounded())
            Text("传输进行中：\(workspace.transferEngine.activeCount) 项 (\(pct)%)")
        }

        Divider()

        Menu("收藏夹快速跳转") {
            ForEach(workspace.favorites) { fav in
                Button(fav.title) {
                    ensureMainWindow()
                    workspace.openNewTab(uri: fav.uri)
                }
            }
        }

        if !workspace.volumes.isEmpty {
            Menu("位置与卷宗") {
                ForEach(workspace.volumes) { vol in
                    Button(vol.name) {
                        ensureMainWindow()
                        workspace.openNewTab(uri: vol.uri)
                    }
                }
            }
        }

        if !workspace.remoteBookmarks.isEmpty {
            Menu("远程连接") {
                ForEach(workspace.remoteBookmarks) { bm in
                    Button("\(bm.name) (\(bm.protocolType.rawValue.uppercased()))") {
                        ensureMainWindow()
                        workspace.openNewTab(uri: bm.rootURI)
                    }
                }
            }
        }

        Divider()

        if let update = workspace.updateManager.availableUpdate, workspace.updateManager.hasUnreadAvailableUpdate {
            Button("发现新版本 \(update.tagName)…") {
                ensureMainWindow()
                workspace.openUpdateSheet(checkImmediately: false)
            }
        } else {
            Button("检查更新…") {
                ensureMainWindow()
                workspace.openUpdateSheet(checkImmediately: true)
            }
        }

        Button("退出 Folio") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }
}

// MARK: - Complete Native macOS MenuBar Commands

private struct FolioMenuCommands: Commands {
    @Bindable var workspace: WorkspaceViewModel

    var body: some Commands {
        // App Menu Additions (Check for Updates & Release Notes)
        CommandGroup(after: .appInfo) {
            Divider()

            Button("检查更新…") {
                workspace.openUpdateSheet(checkImmediately: true)
            }

            Button("版本更新说明…") {
                workspace.openUpdateSheet(checkImmediately: false)
            }
        }

        // File Menu Additions (Tabs, New Folder/File, Open, Batch Rename, Trash)
        CommandGroup(after: .newItem) {
            Button("新建标签页") {
                workspace.openNewTab()
            }
            .keyboardShortcut("t", modifiers: .command)

            Button("关闭标签页") {
                workspace.closeActiveTab()
            }
            .keyboardShortcut("w", modifiers: .command)
            .disabled(workspace.tabs.count <= 1)

            Button("恢复已关闭的标签页") {
                workspace.reopenClosedTab()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(workspace.closedTabs.isEmpty)

            Divider()

            Button("新建文件夹") {
                workspace.createNewFolder()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Menu("新建文件") {
                ForEach(NewFileTemplateKind.allCases) { tpl in
                    Button(tpl.localizedTitle) {
                        workspace.createNewFile(template: tpl)
                    }
                }
            }

            Button("快速新建 Markdown 文档") {
                workspace.createNewFile(template: .markdown)
            }
            .keyboardShortcut("n", modifiers: [.command, .option])

            Divider()

            Button("打开选中项") {
                if let item = workspace.activePane.primarySelectedItem {
                    workspace.openItem(item)
                }
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("显示简介 / 展开 Inspector") {
                workspace.showInspector = true
            }
            .keyboardShortcut("i", modifiers: .command)

            Button("制作副本") {
                workspace.duplicateItems(workspace.activePane.selectedItems)
            }
            .keyboardShortcut("d", modifiers: .command)

            Button("批量重命名…") {
                workspace.openBatchRename()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Divider()

            Button("移至废纸篓") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.trashItems(workspace.activePane.selectedItems)
                }
            }
            .keyboardShortcut(.delete, modifiers: .command)
        }

        // Undo / Redo & True Cmd+X Cut / Copy / Paste / Copy Absolute Path
        // Routes standard text-editing actions to the active NSTextView/NSTextField (including embedded terminal & sheets)
        // when text input has focus, and executes file operations only when the browser window is active.
        CommandGroup(replacing: .undoRedo) {
            Button(workspace.undoManager.undoActionTitle ?? "撤销") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                } else if isBrowserWindowFocused(), workspace.undoManager.canUndo {
                    workspace.performUndo()
                }
            }
            .keyboardShortcut("z", modifiers: .command)

            Button(workspace.undoManager.redoActionTitle ?? "重做") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                } else if isBrowserWindowFocused(), workspace.undoManager.canRedo {
                    workspace.performRedo()
                }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .pasteboard) {
            Button("剪切") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.cutItems(workspace.activePane.selectedItems)
                }
            }
            .keyboardShortcut("x", modifiers: .command)

            Button("复制") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.copyItems(workspace.activePane.selectedItems)
                }
            }
            .keyboardShortcut("c", modifiers: .command)

            Button("粘贴") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.paste()
                }
            }
            .keyboardShortcut("v", modifiers: .command)

            Button("全选") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.activePane.sendCommand(.selectAll)
                }
            }
            .keyboardShortcut("a", modifiers: .command)

            Divider()

            Button("复制绝对路径") {
                let items = workspace.activePane.selectedItems
                workspace.copyAbsolutePaths(items.map(\.uri), shellEscaped: false)
            }
            .keyboardShortcut("c", modifiers: [.command, .option])

            Button("复制 Shell 转义路径") {
                let items = workspace.activePane.selectedItems
                workspace.copyAbsolutePaths(items.map(\.uri), shellEscaped: true)
            }
            .keyboardShortcut("c", modifiers: [.command, .option, .shift])
        }

        // View Menu (3 Views, Dual-Pane, Sidebar, Inspector, Terminal, Hidden Files, Density, Tree Guides)
        CommandMenu("视图") {
            Button("列表视图（Windows 层级详情）") {
                withAnimation(FolioMotion.snappySpring) {
                    workspace.viewMode = .list
                }
            }
            .keyboardShortcut("1", modifiers: [.command, .option])

            Button("图标网格视图") {
                withAnimation(FolioMotion.snappySpring) {
                    workspace.viewMode = .grid
                }
            }
            .keyboardShortcut("2", modifiers: [.command, .option])

            Button("分栏视图 (Miller Columns)") {
                withAnimation(FolioMotion.snappySpring) {
                    workspace.viewMode = .columns
                }
            }
            .keyboardShortcut("3", modifiers: [.command, .option])

            Divider()

            Button(workspace.activeTab.isDualPane ? "切回单栏模式" : "切换左右双栏模式") {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.toggleDualPane()
                }
            }
            .keyboardShortcut("\\", modifiers: .command)

            Button(workspace.showSidebar ? "隐藏左侧栏" : "显示左侧栏") {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showSidebar.toggle()
                }
            }
            .keyboardShortcut("s", modifiers: [.command, .option])

            Button(workspace.showInspector ? "隐藏右侧 Inspector" : "显示右侧 Inspector") {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showInspector.toggle()
                }
            }
            .keyboardShortcut("i", modifiers: [.command, .option])

            Button(workspace.showTerminal ? "收起底部同步终端" : "展开底部同步终端") {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showTerminal.toggle()
                }
            }
            .keyboardShortcut("j", modifiers: .command)

            Button(workspace.showPathBar ? "隐藏路径栏" : "显示路径栏") {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showPathBar.toggle()
                }
            }
            .keyboardShortcut("p", modifiers: [.command, .option])

            Divider()

            Button(workspace.showHiddenFiles ? "隐藏点文件" : "显示隐藏文件") {
                workspace.showHiddenFiles.toggle()
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])

            Button(workspace.showTreeGuides ? "隐藏树状层级引导线" : "显示树状层级引导线") {
                workspace.showTreeGuides.toggle()
            }

            Button(workspace.groupByKind ? "关闭按类型分组" : "开启按类型分组") {
                workspace.groupByKind.toggle()
            }

            Button("全部展开子目录") {
                workspace.activePane.sendCommand(.expandAll)
            }

            Button("全部折叠子目录") {
                workspace.activePane.sendCommand(.collapseAll)
            }

            Divider()

            Picker("界面密度", selection: $workspace.density) {
                ForEach(DensityMode.allCases) { mode in
                    Text(mode.localizedTitle).tag(mode)
                }
            }

            Picker("外观主题", selection: $workspace.appearance) {
                ForEach(AppearancePreference.allCases) { pref in
                    Text(pref.localizedTitle).tag(pref)
                }
            }
        }

        // Go / Navigation Menu
        CommandMenu("前往") {
            Button("后退") {
                workspace.activePane.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!workspace.activePane.canGoBack)

            Button("前进") {
                workspace.activePane.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!workspace.activePane.canGoForward)

            Button("返回上级目录") {
                workspace.activePane.goUp()
            }
            .keyboardShortcut(.upArrow, modifiers: .command)
            .disabled(!workspace.activePane.canGoUp)

            Divider()

            Button("编辑路径地址栏") {
                workspace.activePane.isEditingPath = true
            }
            .keyboardShortcut("l", modifiers: .command)

            Button("前往文件夹…") {
                workspace.activePane.isEditingPath = true
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])

            Button("当前目录瞬时过滤") {
                workspace.activePane.isSpotlightMode = false
                workspace.activePane.filterFocusTrigger += 1
            }
            .keyboardShortcut("f", modifiers: .command)

            Button("Spotlight 全局搜索") {
                workspace.activePane.isSpotlightMode = true
                workspace.activePane.filterFocusTrigger += 1
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])

            Divider()

            Button("全局命令面板…") {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showCommandPalette.toggle()
                }
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("连接远程服务器…") {
                workspace.editingRemoteBookmark = nil
                workspace.showRemoteSheet = true
            }
            .keyboardShortcut("k", modifiers: [.command, .shift])

            Divider()

            Button("上一个标签页") {
                workspace.selectPreviousTab()
            }
            .keyboardShortcut("[", modifiers: [.command, .shift])

            Button("下一个标签页") {
                workspace.selectNextTab()
            }
            .keyboardShortcut("]", modifiers: [.command, .shift])

            Divider()

            Button("个人目录") {
                workspace.activePane.navigate(to: .homeDirectory, recordHistory: true)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])

            Button("桌面") {
                let desktop = FileURI.file(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop").path)
                workspace.activePane.navigate(to: desktop, recordHistory: true)
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])

            Button("下载") {
                let downloads = FileURI.file(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path)
                workspace.activePane.navigate(to: downloads, recordHistory: true)
            }
            .keyboardShortcut("l", modifiers: [.command, .option])
        }
    }

    @MainActor
    private func isTextEditingFirstResponder() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return (responder is NSTextView) || (responder is NSTextField)
    }

    @MainActor
    private func isBrowserWindowFocused() -> Bool {
        guard let keyWindow = NSApp.keyWindow else { return false }
        return keyWindow.sheetParent == nil && keyWindow.attachedSheet == nil && !workspace.showCommandPalette
    }
}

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
        Window("Folio", id: "main-browser") {
            MainBrowserView(workspace: workspace)
                .frame(minWidth: 880, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .defaultLaunchBehavior(.presented)
        .handlesExternalEvents(matching: [])
        .commands {
            FolioMenuCommands(workspace: workspace)
        }

        Settings {
            SettingsView(workspace: workspace)
        }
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
                workspace.performShortcut(.newTab)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .newTab))

            Button("关闭标签页") {
                workspace.performShortcut(.closeTab)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .closeTab))
            .disabled(workspace.tabs.count <= 1)

            Button("关闭其他标签页") {
                workspace.closeOtherTabs()
            }
            .disabled(workspace.tabs.count <= 1)

            Button("关闭右侧标签页") {
                workspace.closeTabsToRight(of: workspace.activeTabID)
            }
            .disabled(!workspace.canCloseTabsToRight(of: workspace.activeTabID))

            Button("关闭全部标签页") {
                workspace.closeAllTabs()
            }
            .disabled(!workspace.canCloseAllTabs)

            Button("恢复已关闭的标签页") {
                workspace.performShortcut(.reopenClosedTab)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .reopenClosedTab))
            .disabled(workspace.closedTabs.isEmpty)

            Divider()

            Button("新建文件夹") {
                workspace.performShortcut(.newFolder)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .newFolder))

            Menu("新建文件") {
                ForEach(NewFileTemplateKind.allCases) { tpl in
                    Button(tpl.localizedTitle) {
                        workspace.createNewFile(template: tpl)
                    }
                }
            }

            Button("快速新建 Markdown 文档") {
                workspace.performShortcut(.newFile)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .newFile))

            Divider()

            Button("打开选中项") {
                // In Efficiency preset, openItem defaults to bare Return. Forward Return to the
                // first responder while editing text (inline rename, overlay input, sheets) so the
                // menu key equivalent can never steal Return from text editing.
                if isTextEditingFirstResponder(),
                   workspace.shortcutManager.shortcut(for: .openItem).modifiers.isEmpty {
                    NSApp.sendAction(#selector(NSResponder.insertNewline(_:)), to: nil, from: nil)
                } else {
                    workspace.performShortcut(.openItem)
                }
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .openItem))

            Button("显示简介 / 展开 Inspector") {
                workspace.performShortcut(.showInspectorInfo)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .showInspectorInfo))

            Button("制作副本") {
                workspace.duplicateItems(workspace.activePane.selectedItems)
            }
            .keyboardShortcut("d", modifiers: .command)

            Button("批量重命名…") {
                workspace.performShortcut(.batchRename)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .batchRename))

            Divider()

            Button("移至废纸篓") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSResponder.deleteToBeginningOfLine(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.performShortcut(.moveToTrash)
                }
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .moveToTrash))
        }

        // Undo / Redo & True Cmd+X Cut / Copy / Paste / Copy Absolute Path
        // Routes standard text-editing actions to the active NSTextView/NSTextField (including embedded terminal & sheets)
        // when text input has focus, and executes file operations only when the browser window is active.
        CommandGroup(replacing: .undoRedo) {
            Button(workspace.undoManager.undoActionTitle ?? "撤销") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.performShortcut(.undo)
                }
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .undo))

            Button(workspace.undoManager.redoActionTitle ?? "重做") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.performShortcut(.redo)
                }
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .redo))
        }

        CommandGroup(replacing: .pasteboard) {
            Button("剪切") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.performShortcut(.cutItems)
                }
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .cutItems))
            // Keep the shortcut alive for text editing (terminal / sheets / rename fields) and only
            // disable the file-cut action when the browser window itself has focus and the current
            // selection cannot be cut (e.g. read-only archive entries). The action path in
            // `WorkspaceViewModel.cutItems` also rejects non-movable selections.
            .disabled(isBrowserWindowFocused() && !isTextEditingFirstResponder() && !workspace.canCutSelection)

            Button("复制") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.performShortcut(.copyItems)
                }
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .copyItems))

            Button("粘贴") {
                if isTextEditingFirstResponder() {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                } else if isBrowserWindowFocused() {
                    workspace.performShortcut(.pasteItems)
                }
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .pasteItems))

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
                workspace.performShortcut(.copyAbsolutePath)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .copyAbsolutePath))

            Button("复制 Shell 转义路径") {
                let items = workspace.activePane.selectedItems
                workspace.copyAbsolutePaths(items.map(\.uri), shellEscaped: true)
            }
            .keyboardShortcut("c", modifiers: [.command, .option, .shift])
        }

        // View Menu (3 Views, Dual-Pane, Sidebar, Inspector, Terminal, Hidden Files, Density, Tree Guides)
        CommandMenu("视图") {
            Button("列表视图（Windows 层级详情）") {
                workspace.performShortcut(.viewList)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .viewList))

            Button("图标网格视图") {
                workspace.performShortcut(.viewGrid)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .viewGrid))

            Button("分栏视图 (Miller Columns)") {
                workspace.performShortcut(.viewColumns)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .viewColumns))

            Divider()

            Button(workspace.activeTab.isDualPane ? "切回单栏模式" : "切换左右双栏模式") {
                workspace.performShortcut(.toggleDualPane)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .toggleDualPane))

            Button(workspace.showSidebar ? "隐藏左侧栏" : "显示左侧栏") {
                workspace.performShortcut(.toggleSidebar)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .toggleSidebar))

            Button(workspace.showInspector ? "隐藏右侧 Inspector" : "显示右侧 Inspector") {
                workspace.performShortcut(.toggleInspector)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .toggleInspector))

            Button(workspace.showTerminal ? "收起底部同步终端" : "展开底部同步终端") {
                workspace.performShortcut(.toggleTerminal)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .toggleTerminal))

            Button(workspace.showPathBar ? "隐藏路径栏" : "显示路径栏") {
                withAnimation(FolioMotion.panelSpring) {
                    workspace.showPathBar.toggle()
                }
            }
            .keyboardShortcut("p", modifiers: [.command, .option])

            Divider()

            Button(workspace.showHiddenFiles ? "隐藏点文件" : "显示隐藏文件") {
                workspace.performShortcut(.toggleHiddenFiles)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .toggleHiddenFiles))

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
                workspace.performShortcut(.goBack)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .goBack))
            .disabled(!workspace.activePane.canGoBack)

            Button("前进") {
                workspace.performShortcut(.goForward)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .goForward))
            .disabled(!workspace.activePane.canGoForward)

            Button("返回上级目录") {
                workspace.performShortcut(.goUp)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .goUp))
            .disabled(!workspace.activePane.canGoUp)

            Divider()

            Button("前往路径 / 编辑路径…") {
                workspace.performShortcut(.focusAddressBar)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .focusAddressBar))

            Button("前往路径…") {
                workspace.performShortcut(.goToFolder)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .goToFolder))

            Button("当前目录瞬时过滤") {
                workspace.performShortcut(.filterCurrentFolder)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .filterCurrentFolder))

            Button("Spotlight 全局搜索") {
                workspace.performShortcut(.spotlightSearch)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .spotlightSearch))

            Divider()

            Button("全局命令面板…") {
                workspace.performShortcut(.commandPalette)
            }
            .keyboardShortcut(workspace.shortcutManager.keyboardShortcut(for: .commandPalette))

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
        return keyWindow.sheetParent == nil
            && keyWindow.attachedSheet == nil
            && !workspace.showCommandPalette
            && !workspace.showGoToPath
    }
}

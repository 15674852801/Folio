import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem
import FolioTerminalAndSystem

/// Full Folio Preferences window (`Cmd+,`) covering Appearance, Keyboard Shortcuts,
/// External Developer Tools, and macOS System Integration (`NSFileViewer` & Full Disk Access).
public struct SettingsView: View {
    @Bindable public var workspace: WorkspaceViewModel

    public init(workspace: WorkspaceViewModel) {
        self.workspace = workspace
    }

    public var body: some View {
        TabView {
            AppearanceSettingsTab(workspace: workspace)
                .tabItem {
                    Label("外观与浏览", systemImage: "paintbrush")
                }

            KeyboardSettingsTab(shortcutManager: workspace.shortcutManager)
                .tabItem {
                    Label("快捷键", systemImage: "keyboard")
                }

            ExternalToolsSettingsTab(
                externalTools: workspace.externalTools,
                systemIntegration: workspace.systemIntegration
            )
            .tabItem {
                Label("外部工具", systemImage: "terminal")
            }

            SystemIntegrationSettingsTab(
                workspace: workspace,
                systemIntegration: workspace.systemIntegration,
                globalHotkey: workspace.globalHotkey
            )
            .tabItem {
                Label("系统接管", systemImage: "gearshape.2")
            }
        }
        .frame(width: 620, height: 470)
        .onAppear {
            workspace.systemIntegration.refreshAllStatus()
        }
    }
}

// MARK: - Tab 1: Appearance & Browsing

private struct AppearanceSettingsTab: View {
    @Bindable var workspace: WorkspaceViewModel

    var body: some View {
        Form {
            Section("主题与材质") {
                Picker("外观模式", selection: $workspace.appearance) {
                    ForEach(AppearancePreference.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Picker("界面信息密度", selection: $workspace.density) {
                    ForEach(DensityMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent("当前系统材质层级") {
                    Text(FolioMaterialTier.current.localizedDescription)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(FolioColors.accent)
                }
            }

            Section("列表与浏览行为") {
                Toggle("列表视图显示 Windows 风格树状层级引导线 (├─ / └─)", isOn: $workspace.showTreeGuides)
                Toggle("列表视图默认按类型分组（文件夹 / 文件）", isOn: $workspace.groupByKind)
                Toggle("始终保持文件夹置顶排序", isOn: $workspace.foldersFirst)
                Toggle("略微弱化文件扩展名对比度以突出主文件名", isOn: $workspace.dimFileExtension)
                Toggle("显示隐藏文件（以 . 开头的点文件）", isOn: $workspace.showHiddenFiles)
                Toggle("双击 ZIP / TAR / 7z 压缩包时直接作为虚拟文件夹直读浏览", isOn: $workspace.doubleClickOpensArchive)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Tab 2: Keyboard & Enter-Key Preset

private struct KeyboardSettingsTab: View {
    @Bindable var shortcutManager: ShortcutManager
    @State private var recordingAction: ShortcutAction?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Enter-Key Preset Banner
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Enter 键行为预设", systemImage: "return")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button("全部恢复默认") {
                        shortcutManager.resetAllToDefaults()
                    }
                    .controlSize(.small)
                }

                Picker("", selection: $shortcutManager.enterKeyPreset) {
                    ForEach(EnterKeyPreset.allCases) { preset in
                        Text(preset.localizedTitle).tag(preset)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(FolioColors.canvasAlt)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(FolioColors.borderSubtle, lineWidth: 1)
                    )
            )

            // Categorized Custom Shortcuts List
            List {
                ForEach(ShortcutCategory.allCases) { category in
                    Section(category.localizedTitle) {
                        ForEach(ShortcutAction.allCases.filter { $0.category == category }) { action in
                            HStack {
                                Text(action.localizedTitle)
                                    .font(.system(size: 12.5))

                                Spacer()

                                if shortcutManager.isCustomized(action) {
                                    Button("还原") {
                                        shortcutManager.resetShortcut(for: action)
                                    }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 11))
                                    .foregroundStyle(FolioColors.textTertiary)
                                }

                                ShortcutRecorderButton(
                                    combo: shortcutManager.shortcut(for: action),
                                    isRecording: recordingAction == action,
                                    onToggleRecord: {
                                        recordingAction = (recordingAction == action) ? nil : action
                                    },
                                    onRecorded: { newCombo in
                                        shortcutManager.setShortcut(newCombo, for: action)
                                        recordingAction = nil
                                    }
                                )
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(16)
    }
}

private struct ShortcutRecorderButton: View {
    let combo: KeyCombo
    let isRecording: Bool
    let onToggleRecord: () -> Void
    let onRecorded: (KeyCombo) -> Void

    @State private var eventMonitor: Any?

    var body: some View {
        Button {
            onToggleRecord()
        } label: {
            Text(isRecording ? "请按下快捷键…" : combo.displayString)
                .font(FolioTypography.monoPath(11.5))
                .foregroundStyle(isRecording ? .white : FolioColors.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isRecording ? FolioColors.accent : FolioColors.hover)
                )
        }
        .buttonStyle(.plain)
        .onChange(of: isRecording) { _, recording in
            if recording {
                installMonitor()
            } else {
                removeMonitor()
            }
        }
        .onDisappear {
            removeMonitor()
        }
    }

    private func installMonitor() {
        removeMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { // Escape cancels recording
                DispatchQueue.main.async { onToggleRecord() }
                return nil
            }
            if let captured = KeyCombo(event: event) {
                DispatchQueue.main.async { onRecorded(captured) }
                return nil
            }
            return event
        }
    }

    private func removeMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}

// MARK: - Tab 3: External Developer Tools

private struct ExternalToolsSettingsTab: View {
    @Bindable var externalTools: ExternalToolsManager
    @Bindable var systemIntegration: SystemIntegrationManager

    var body: some View {
        Form {
            Section("外部终端与代码编辑器联动") {
                if externalTools.installedTerminals.isEmpty {
                    Text("未检测到可用的外部终端应用")
                        .foregroundStyle(FolioColors.textTertiary)
                } else {
                    Picker("默认外部终端", selection: $externalTools.defaultTerminalID) {
                        ForEach(externalTools.installedTerminals) { tool in
                            HStack(spacing: 6) {
                                Image(nsImage: externalTools.icon(for: tool, size: 16))
                                Text(tool.name)
                            }
                            .tag(tool.id)
                        }
                    }
                }

                if externalTools.installedEditors.isEmpty {
                    Text("未检测到 Cursor / VS Code / Xcode / Zed 等编辑器")
                        .foregroundStyle(FolioColors.textTertiary)
                } else {
                    Picker("默认代码编辑器", selection: $externalTools.defaultEditorID) {
                        ForEach(externalTools.installedEditors) { tool in
                            HStack(spacing: 6) {
                                Image(nsImage: externalTools.icon(for: tool, size: 16))
                                Text(tool.name)
                            }
                            .tag(tool.id)
                        }
                    }
                }

                HStack {
                    Text("已扫描到 \(externalTools.installedTerminals.count) 个终端、\(externalTools.installedEditors.count) 个编辑器")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioColors.textSecondary)
                    Spacer()
                    Button("重新扫描已安装应用") {
                        externalTools.rescanInstalledTools()
                    }
                    .controlSize(.small)
                }
            }

            Section("右键「新建文件」模板") {
                LabeledContent("自定义模板目录") {
                    Button("在文件管理器中打开") {
                        systemIntegration.openCustomTemplatesFolder()
                    }
                    .controlSize(.small)
                }
                Text("将任意模板文件放入 \(systemIntegration.customTemplatesDirectory.path) 即可自动出现在右键菜单中。")
                    .font(.system(size: 11))
                    .foregroundStyle(FolioColors.textTertiary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Tab 4: System Integration (NSFileViewer, FDA, Global Hotkey, MenuBar)

private struct SystemIntegrationSettingsTab: View {
    @Bindable var workspace: WorkspaceViewModel
    @Bindable var systemIntegration: SystemIntegrationManager
    @Bindable var globalHotkey: GlobalHotkeyManager

    @State private var statusAlertMessage: String?

    var body: some View {
        Form {
            Section("替代系统默认文件查看器 (NSFileViewer)") {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(systemIntegration.isDefaultFileViewer ? FolioColors.gitAdded : FolioColors.textTertiary)
                                .frame(width: 8, height: 8)
                            Text(systemIntegration.isDefaultFileViewer ? "当前已由 Folio 接管系统默认查看器" : "当前为系统默认 Apple Finder")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        Text("启用后，从 Chrome / VS Code / Raycast / 微信点击「在访达中显示」时，将直接拉起 Folio 并精准定位该文件。")
                            .font(.system(size: 11))
                            .foregroundStyle(FolioColors.textSecondary)
                    }
                    Spacer()
                }

                HStack(spacing: 10) {
                    Button("一键设为默认文件管理器") {
                        do {
                            try systemIntegration.enableAsDefaultFileViewer()
                            statusAlertMessage = "已写入 NSFileViewer = com.folio.filemanager（重启相关应用后即刻生效）"
                        } catch {
                            statusAlertMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(systemIntegration.isDefaultFileViewer)

                    Button("恢复系统默认 Finder") {
                        do {
                            try systemIntegration.restoreAppleFinder()
                            statusAlertMessage = "已安全恢复系统默认 Apple Finder"
                        } catch {
                            statusAlertMessage = error.localizedDescription
                        }
                    }
                    .disabled(!systemIntegration.isDefaultFileViewer)
                }

                if let msg = statusAlertMessage {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(FolioColors.accent)
                }
            }

            Section("完全磁盘访问权限 (Full Disk Access)") {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Image(systemName: systemIntegration.hasFullDiskAccess ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                                .foregroundStyle(systemIntegration.hasFullDiskAccess ? FolioColors.gitAdded : FolioColors.gitModified)
                            Text("权限状态：\(systemIntegration.fullDiskAccessStatus.localizedTitle)")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        Text("非沙盒模式下授予完全磁盘访问权限后，可顺畅浏览 ~/Library、外置卷与废纸篓目录。")
                            .font(.system(size: 11))
                            .foregroundStyle(FolioColors.textSecondary)
                    }
                    Spacer()
                    Button("重新检测") {
                        _ = systemIntegration.refreshFullDiskAccessStatus()
                    }
                    .controlSize(.small)

                    if !systemIntegration.hasFullDiskAccess {
                        Button("前往系统设置授权") {
                            _ = systemIntegration.openFullDiskAccessSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }

            Section("全局呼出热键与菜单栏常驻") {
                Toggle("启用全局呼出热键（随时唤起 Folio 主窗口）", isOn: $globalHotkey.isEnabled)

                if globalHotkey.isEnabled {
                    Picker("热键预设", selection: Binding(
                        get: {
                            GlobalHotkeyPreset.allCases.first(where: { $0.keyCombo == globalHotkey.hotkey }) ?? .optionSpace
                        },
                        set: { preset in
                            globalHotkey.applyPreset(preset)
                        }
                    )) {
                        ForEach(GlobalHotkeyPreset.allCases) { preset in
                            Text(preset.localizedTitle).tag(preset)
                        }
                    }

                    if let err = globalHotkey.lastRegistrationError {
                        Text("热键注册提示：\(err)")
                            .font(.system(size: 11))
                            .foregroundStyle(FolioColors.gitModified)
                    }
                }

                Toggle("在顶部菜单栏显示 Folio 快捷启动图标", isOn: $workspace.showMenuBarExtra)
            }
        }
        .formStyle(.grouped)
    }
}

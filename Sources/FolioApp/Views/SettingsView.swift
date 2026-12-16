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

            AboutAndUpdatesSettingsTab(
                workspace: workspace,
                updateManager: workspace.updateManager
            )
            .tabItem {
                Label("关于与更新", systemImage: "arrow.triangle.2.circlepath")
            }
        }
        .frame(width: 660, height: 500)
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
                Toggle("在面板底部显示原生 Finder 风格完整路径栏 (⌘⌥P)", isOn: $workspace.showPathBar)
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

// MARK: - Tab 4: System Integration (NSFileViewer, FDA, Global Hotkey)

private struct SystemIntegrationSettingsTab: View {
    @Bindable var workspace: WorkspaceViewModel
    @Bindable var systemIntegration: SystemIntegrationManager
    @Bindable var globalHotkey: GlobalHotkeyManager

    @State private var statusAlertMessage: String?
    @State private var showLocalPermissionGuide = false

    /// Objective inline permission hint shared with `PostUpdatePermissionSheet`'s detected-state
    /// vocabulary. `SettingsView` never hardcodes a specific upgrade path or promises future
    /// authorization persistence; ad-hoc vs Developer ID builds and recorded version changes are
    /// reflected by `PostUpdatePermissionSettingsHint`.
    private var permissionSettingsHint: PostUpdatePermissionSettingsHint {
        PostUpdatePermissionSettingsHint.make(
            prompt: systemIntegration.makeCurrentPermissionGuidePrompt(),
            isAdHocSigned: systemIntegration.isCurrentBundleAdHocSigned,
            needsAttention: systemIntegration.needsPostUpdatePermissionAttention
        )
    }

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
                            statusAlertMessage = "已写入 NSFileViewer = \(workspace.systemIntegration.bundleIdentifier)（重启相关应用后即刻生效）"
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

                if systemIntegration.needsPostUpdatePermissionAttention {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.system(size: 13.5))
                            .foregroundStyle(FolioColors.gitModified)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(permissionSettingsHint.title)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(FolioColors.textPrimary)
                            Text(permissionSettingsHint.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(FolioColors.textSecondary)
                        }
                        Spacer()
                        Button("查看 3 步引导") {
                            showLocalPermissionGuide = true
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(FolioColors.gitModified.opacity(0.09))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(FolioColors.gitModified.opacity(0.32), lineWidth: 0.75)
                            )
                    )
                } else if !systemIntegration.hasFullDiskAccess {
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(permissionSettingsHint.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(FolioColors.textPrimary)
                            Text(permissionSettingsHint.detail)
                                .font(.system(size: 11))
                                .foregroundStyle(FolioColors.textSecondary)
                        }
                        Spacer(minLength: 6)
                        Button("定位 Folio.app") {
                            _ = systemIntegration.revealCurrentAppInFinder()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("全局呼出热键") {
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
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            _ = systemIntegration.refreshFullDiskAccessStatus()
        }
        .sheet(isPresented: $showLocalPermissionGuide) {
            PostUpdatePermissionSheet(
                systemIntegration: systemIntegration,
                prompt: systemIntegration.makeCurrentPermissionGuidePrompt(),
                onDismissForThisVersion: {
                    systemIntegration.dismissPostUpdatePermissionSheet()
                    showLocalPermissionGuide = false
                },
                onPermissionRestored: {
                    showLocalPermissionGuide = false
                    workspace.showToast("完全磁盘访问权限已恢复生效")
                }
            )
        }
    }
}

// MARK: - Tab 5: About & GitHub Auto-Updates

private struct AboutAndUpdatesSettingsTab: View {
    @Bindable var workspace: WorkspaceViewModel
    @Bindable var updateManager: GitHubUpdateManager
    @State private var showLocalUpdateSheet = false

    private var repositoryURL: URL {
        URL(string: "https://github.com/\(updateManager.repositorySlug)") ?? updateManager.releasesPageURL
    }

    var body: some View {
        Form {
            Section("关于 Folio") {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: Color.black.opacity(0.14), radius: 4, y: 1.5)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Folio")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(FolioColors.textPrimary)

                            Text("v\(updateManager.currentVersionString)")
                                .font(FolioTypography.monoPath(11))
                                .foregroundStyle(FolioColors.accent)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(FolioColors.accentSoft))

                            Text(GitHubReleaseInfo.currentArchitecture)
                                .font(FolioTypography.monoPath(10.5))
                                .foregroundStyle(FolioColors.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(FolioColors.hover))
                        }

                        Text("Build \(updateManager.currentBuildNumber) · 原生 macOS 现代化全能文件管理器")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(FolioColors.textSecondary)

                        HStack(spacing: 4) {
                            Image(systemName: "link")
                                .font(.system(size: 10.5))
                            Button("github.com/\(updateManager.repositorySlug)") {
                                NSWorkspace.shared.open(repositoryURL)
                            }
                            .buttonStyle(.plain)
                            .underline()
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioColors.accent)
                    }

                    Spacer()
                }
                .padding(.vertical, 4)
            }

            if let available = updateManager.availableUpdate {
                Section("发现新版本") {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .frame(width: 32, height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(FolioColors.selectedSolid)
                            )

                        VStack(alignment: .leading, spacing: 2) {
                            Text("新版本 \(available.tagName) 已发布")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(FolioColors.textPrimary)
                            Text("支持内置 SHA-256 校验与一键安全原地热替换重启。")
                                .font(.system(size: 11))
                                .foregroundStyle(FolioColors.textSecondary)
                        }

                        Spacer()

                        Button("查看详情并更新") {
                            showLocalUpdateSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("软件更新") {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(updateStatusSummary)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(FolioColors.textPrimary)
                        Text(lastCheckedSummary)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(FolioColors.textTertiary)
                    }
                    Spacer()

                    Button("查看版本说明 / 更新弹窗") {
                        showLocalUpdateSheet = true
                    }
                    .controlSize(.small)

                    Button {
                        Task {
                            await updateManager.checkForUpdates(userInitiated: true)
                        }
                    } label: {
                        if updateManager.state == .checking {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.65)
                                Text("检查中…")
                            }
                        } else {
                            Text("立即检查更新")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(updateManager.state.isBusy)
                }

                Toggle("启动时自动检查 GitHub 新版本（每 24 小时一次）", isOn: $updateManager.autoCheckEnabled)
                Toggle("包含预发布测试版 (Pre-release)", isOn: $updateManager.includePrereleases)

                if let skipped = updateManager.skippedVersionTag {
                    LabeledContent("已跳过的版本") {
                        HStack(spacing: 8) {
                            Text(skipped)
                                .font(FolioTypography.monoPath(11.5))
                                .foregroundStyle(FolioColors.textSecondary)
                            Button("清除跳过记录") {
                                updateManager.clearSkippedVersion()
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showLocalUpdateSheet) {
            UpdateSheet(updateManager: updateManager, workspace: workspace)
        }
    }

    private var updateStatusSummary: String {
        switch updateManager.state {
        case .idle:
            return "当前版本 v\(updateManager.currentVersionString)，可随时通过 GitHub Releases 检查更新"
        case .checking:
            return "正在连接 GitHub Releases 检查新版本…"
        case .upToDate(let current, _, _):
            return "已是最新版本（v\(current.description)）"
        case .updateAvailable(let release):
            return "发现可用更新：\(release.tagName)"
        case .downloading(let release, let progress, _, _, _):
            return "正在下载 \(release.tagName)（\(Int((progress * 100).rounded()))%）…"
        case .verifying(let release):
            return "正在校验 \(release.tagName) SHA-256 摘要…"
        case .extracting(let release):
            return "正在解压 \(release.tagName) 安装包…"
        case .installing(let release):
            return "正在替换并重启至 \(release.tagName)…"
        case .failed(let message, _):
            return "更新检查失败：\(message)"
        }
    }

    private var lastCheckedSummary: String {
        if let date = updateManager.lastCheckedAt {
            return "上次检查时间：\(FolioFormatters.formattedDate(date))"
        }
        return "尚未检查过 GitHub Releases"
    }
}

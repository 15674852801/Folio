import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem
import FolioTerminalAndSystem

/// Pure, testable presentation state for the transfer-coordination dialog / notice in
/// `UpdateSheet`.
///
/// Extracted from the view's `@State` so the R2-14 flow can be verified without rendering
/// SwiftUI: a deferred install (`.needsUserDecision`) re-presents the wait / cancel / postpone
/// dialog, `.postponed` keeps transfers untouched, and `.blocked` surfaces the coordinator's
/// guidance notice.
struct UpdateCoordinationPresentationState: Equatable {
    var coordinationActivity: UpdateRestartTransferActivity?
    var pendingInstallRelease: GitHubReleaseInfo?
    var isShowingTransferCoordinationDialog: Bool = false
    var coordinationNotice: String?

    mutating func apply(_ result: UpdateInstallResolution, release: GitHubReleaseInfo) {
        switch result {
        case .needsUserDecision(let activity):
            coordinationActivity = activity
            pendingInstallRelease = release
            coordinationNotice = nil
            isShowingTransferCoordinationDialog = true
        case .proceeded:
            coordinationActivity = nil
            pendingInstallRelease = nil
            coordinationNotice = nil
            isShowingTransferCoordinationDialog = false
        case .postponed:
            coordinationActivity = nil
            pendingInstallRelease = nil
            coordinationNotice = "已暂缓更新，当前传输任务未受影响；可随时重新点击「立即下载并更新」。"
            isShowingTransferCoordinationDialog = false
        case .blocked(let activity, let reason):
            coordinationActivity = activity
            pendingInstallRelease = nil
            coordinationNotice = reason
            isShowingTransferCoordinationDialog = false
        }
    }
}

/// High-craft native Software Update & Release Notes sheet (`560×490pt`).
/// Pure GPU opaque palette — zero `NSVisualEffectView`, zero `CABackdropLayer`, zero `SDFLayer`.
public struct UpdateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable public var updateManager: GitHubUpdateManager

    /// Workspace whose transfer queue must be drained before an in-app update may replace the
    /// app and terminate the process. `nil` resolves `WorkspaceViewModel.shared` lazily.
    public var workspace: WorkspaceViewModel?
    /// Optional injected coordinator (tests/previews). Production builds one from `workspace`.
    public var coordinator: UpdateRestartCoordinator?

    private enum NotesTab: String, CaseIterable, Identifiable {
        case latest = "当前 / 最新说明"
        case history = "历史版本"
        var id: String { rawValue }
    }

    @State private var selectedTab: NotesTab = .latest
    @State private var coordination = UpdateCoordinationPresentationState()
    @State private var isCoordinatingTransfer = false

    public init(
        updateManager: GitHubUpdateManager = .shared,
        workspace: WorkspaceViewModel? = nil,
        coordinator: UpdateRestartCoordinator? = nil
    ) {
        self.updateManager = updateManager
        self.workspace = workspace
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(spacing: 0) {
            heroHeader

            VStack(spacing: 12) {
                progressOrErrorBanner
                notesSection
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FolioColors.canvas)

            if let coordinationNotice = coordination.coordinationNotice {
                coordinationNoticeBar(coordinationNotice)
            }

            bottomActionBar
        }
        .frame(width: 560, height: 490)
        .background(FolioColors.canvas)
        .confirmationDialog(
            "有传输任务正在进行",
            isPresented: $coordination.isShowingTransferCoordinationDialog,
            titleVisibility: .visible,
            presenting: coordination.pendingInstallRelease
        ) { release in
            Button("等待传输完成后再更新") {
                Task { @MainActor in
                    await applyCoordinationChoice(.waitForTransfers, release: release)
                }
            }
            Button("取消传输并立即更新", role: .destructive) {
                Task { @MainActor in
                    await applyCoordinationChoice(.cancelTransfersAndUpdate, release: release)
                }
            }
            Button("暂不更新", role: .cancel) {
                Task { @MainActor in
                    await applyCoordinationChoice(.postpone, release: release)
                }
            }
        } message: { _ in
            Text(
                coordination.coordinationActivity?.summaryText
                    ?? "立即安装更新并重启会中断当前正在进行的传输任务。请选择如何处理这些任务。"
            )
        }
    }

    // MARK: - Update / Transfer Coordination

    /// Resolves the coordinator that gates install/restart on the active transfer queue.
    @MainActor
    private func resolvedCoordinator() -> UpdateRestartCoordinator {
        if let coordinator { return coordinator }
        let workspace = workspace ?? WorkspaceViewModel.shared
        return UpdateRestartCoordinator(
            transferEngine: workspace.transferEngine,
            install: { [updateManager] release, preInstallGate in
                await updateManager.downloadAndInstallUpdate(release, preInstallGate: preInstallGate)
            }
        )
    }

    @MainActor
    private func beginInstall(_ release: GitHubReleaseInfo) async {
        guard !isCoordinatingTransfer else { return }
        coordination.coordinationNotice = nil
        let result = await resolvedCoordinator().requestInstall(release)
        handleInstallResolution(result, release: release)
    }

    @MainActor
    private func applyCoordinationChoice(_ choice: UpdateRestartChoice, release: GitHubReleaseInfo) async {
        guard !isCoordinatingTransfer else { return }
        switch choice {
        case .waitForTransfers:
            coordination.coordinationNotice = "正在等待传输任务完成，完成后将自动继续更新…"
        case .cancelTransfersAndUpdate:
            coordination.coordinationNotice = "正在安全取消传输任务并等待清理完成，随后将立即更新…"
        case .postpone:
            coordination.coordinationNotice = nil
        }
        isCoordinatingTransfer = true
        let result = await resolvedCoordinator().resolve(choice, release: release)
        isCoordinatingTransfer = false
        handleInstallResolution(result, release: release)
    }

    @MainActor
    private func handleInstallResolution(_ result: UpdateInstallResolution, release: GitHubReleaseInfo) {
        coordination.apply(result, release: release)
    }

    private func coordinationNoticeBar(_ message: String) -> some View {
        HStack(spacing: 8) {
            if isCoordinatingTransfer {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
            } else {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(FolioColors.gitModified)
            }
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(FolioColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FolioColors.canvasAlt)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 0.5)
        }
    }

    // MARK: - 1. Hero Header

    private var heroHeader: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: Color.black.opacity(0.14), radius: 5, y: 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Folio")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(FolioColors.textPrimary)

                    Text(GitHubReleaseInfo.currentArchitecture)
                        .font(FolioTypography.monoPath(10.5))
                        .foregroundStyle(FolioColors.textSecondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(FolioColors.hover)
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                                )
                        )
                }

                Text("当前版本 v\(updateManager.currentVersionString) (Build \(updateManager.currentBuildNumber))")
                    .font(.system(size: 12, weight: .regular).monospacedDigit())
                    .foregroundStyle(FolioColors.textSecondary)
            }

            Spacer(minLength: 8)

            statusBadge
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(FolioColors.toolbarBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 0.5)
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch updateManager.state {
        case .idle:
            statusPill(
                text: "v\(updateManager.currentVersionString) 就绪",
                icon: "checkmark.seal",
                foreground: FolioColors.textSecondary,
                background: FolioColors.hover,
                border: FolioColors.borderSubtle
            )
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.72)
                Text("正在检查…")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(FolioColors.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(FolioColors.accentSoft)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.6)
                    )
            )
        case .upToDate:
            statusPill(
                text: "已是最新版本",
                icon: "checkmark.circle.fill",
                foreground: FolioColors.gitAdded,
                background: FolioColors.gitAdded.opacity(0.14),
                border: FolioColors.gitAdded.opacity(0.32)
            )
        case .updateAvailable(let release):
            statusPill(
                text: "发现新版本 \(release.tagName)",
                icon: "sparkles",
                foreground: Color.white,
                background: FolioColors.selectedSolid,
                border: FolioColors.selectedSolidTopHighlight
            )
        case .downloading, .verifying, .extracting, .installing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.72)
                Text("正在下载与安装")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(FolioColors.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(FolioColors.accentSoft)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.6)
                    )
            )
        case .failed:
            statusPill(
                text: "检查失败",
                icon: "exclamationmark.triangle.fill",
                foreground: FolioColors.gitDeleted,
                background: FolioColors.gitDeleted.opacity(0.13),
                border: FolioColors.gitDeleted.opacity(0.32)
            )
        }
    }

    private func statusPill(
        text: String,
        icon: String,
        foreground: Color,
        background: Color,
        border: Color
    ) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text(text)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(background)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(border, lineWidth: 0.6)
                )
        )
    }

    // MARK: - 2. Download / Verify / Install Progress & Error Card

    @ViewBuilder
    private var progressOrErrorBanner: some View {
        switch updateManager.state {
        case .downloading(let release, let progress, let receivedBytes, let totalBytes, let bytesPerSecond):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(FolioColors.accent)
                    Text("正在下载 \(release.tagName)…")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(FolioColors.textPrimary)
                    Spacer()
                    if totalBytes > 0 {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(FolioColors.accent)
                    }
                    Button("取消") {
                        updateManager.cancelDownload()
                    }
                    .controlSize(.small)
                }

                if totalBytes > 0 {
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(FolioColors.accent)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(FolioColors.accent)
                }

                HStack(spacing: 8) {
                    Text(
                        totalBytes > 0
                            ? "\(FolioFormatters.formattedByteCount(receivedBytes)) / \(FolioFormatters.formattedByteCount(totalBytes))"
                            : "已下载 \(FolioFormatters.formattedByteCount(receivedBytes))"
                    )
                    Spacer()
                    if bytesPerSecond > 0 {
                        Text(FolioFormatters.formattedSpeed(bytesPerSecond: bytesPerSecond))
                    }
                }
                .font(.system(size: 11, weight: .regular).monospacedDigit())
                .foregroundStyle(FolioColors.textSecondary)
            }
            .padding(12)
            .background(bannerCardBackground(borderColor: FolioColors.selectedActiveBorder))

        case .verifying(let release):
            stageProgressCard(
                title: "正在校验 \(release.tagName) 安装包 SHA-256 完整性…",
                subtitle: "核对官方 SHA256SUMS.txt 摘要，确保文件未经篡改",
                symbol: "checkmark.shield.fill"
            )

        case .extracting(let release):
            stageProgressCard(
                title: "正在解压并验证 \(release.tagName) 应用包…",
                subtitle: "校验 Bundle ID 与可执行文件完整性",
                symbol: "shippingbox.fill"
            )

        case .installing(let release):
            stageProgressCard(
                title: "正在安全原地替换并重启至 \(release.tagName)…",
                subtitle: "自动备份旧版本，替换完成后将重新启动 Folio",
                symbol: "arrow.triangle.2.circlepath.circle.fill"
            )

        case .failed(let message, let canOpenReleasePage):
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(FolioColors.gitDeleted)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 4) {
                    Text("更新遇到问题")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(FolioColors.textPrimary)
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                if canOpenReleasePage {
                    Button("前往 GitHub Releases") {
                        updateManager.openReleasesPage(for: updateManager.availableUpdate)
                    }
                    .controlSize(.small)
                }
            }
            .padding(12)
            .background(bannerCardBackground(borderColor: FolioColors.gitDeleted.opacity(0.35)))

        case .updateAvailable:
            if SystemIntegrationManager.shared.hasFullDiskAccess
                && SystemIntegrationManager.shared.isCurrentBundleAdHocSigned {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(FolioColors.gitModified)
                    Text("开源未公证版更新重启后，需在「完全磁盘访问权限」中先点「−」移除旧项再点「+」添加新版，重启后将自动引导。")
                        .font(.system(size: 11))
                        .foregroundStyle(FolioColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(FolioColors.gitModified.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(FolioColors.gitModified.opacity(0.28), lineWidth: 0.7)
                        )
                )
            }

        default:
            EmptyView()
        }
    }

    private func stageProgressCard(title: String, subtitle: String, symbol: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image(systemName: symbol)
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioColors.accent)
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(FolioColors.textPrimary)
                }
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(FolioColors.textSecondary)
            }
            Spacer()
        }
        .padding(12)
        .background(bannerCardBackground(borderColor: FolioColors.selectedActiveBorder))
    }

    private func bannerCardBackground(borderColor: Color) -> some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(FolioColors.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.75)
            )
    }

    // MARK: - 3. Release Notes & History Section

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker("", selection: $selectedTab) {
                    ForEach(NotesTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 230)

                Spacer()

                if let checked = updateManager.lastCheckedAt {
                    Text("上次检查：\(FolioFormatters.formattedDate(checked))")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(FolioColors.textTertiary)
                }
            }

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .latest:
                        latestReleaseNotesContent
                    case .history:
                        releaseHistoryContent
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .folioScrollEdgeSafe()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(FolioColors.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.75)
                    )
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var latestReleaseNotesContent: some View {
        if let release = updateManager.availableUpdate {
            releaseHeaderRow(release: release, highlightTag: "新版本可用")
            let bodyText = release.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            ReleaseNotesMarkdownView(
                markdown: bodyText.isEmpty ? updateManager.bundledChangelogMarkdown : bodyText
            )
        } else if let latest = updateManager.latestFetchedRelease,
                  !latest.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            releaseHeaderRow(release: latest, highlightTag: latest.version == updateManager.currentVersion ? "当前版本" : nil)
            ReleaseNotesMarkdownView(markdown: latest.releaseNotes)
        } else {
            HStack(spacing: 8) {
                Text("当前版本说明")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(FolioColors.textPrimary)
                Text("v\(updateManager.currentVersionString)")
                    .font(FolioTypography.monoPath(11))
                    .foregroundStyle(FolioColors.accent)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(FolioColors.accentSoft))
                Spacer()
            }
            ReleaseNotesMarkdownView(markdown: updateManager.bundledChangelogMarkdown)
        }
    }

    @ViewBuilder
    private var releaseHistoryContent: some View {
        if updateManager.releaseHistory.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FolioColors.textTertiary)
                Text("当前展示本地内置更新日志（点击「检查更新」可同步 GitHub 历史版本）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FolioColors.textSecondary)
            }
            .padding(.bottom, 2)
            ReleaseNotesMarkdownView(markdown: updateManager.bundledChangelogMarkdown)
        } else {
            ForEach(Array(updateManager.releaseHistory.enumerated()), id: \.element.id) { index, release in
                VStack(alignment: .leading, spacing: 8) {
                    releaseHeaderRow(
                        release: release,
                        highlightTag: release.version == updateManager.currentVersion ? "当前安装" : nil,
                        showOpenLink: true
                    )
                    let notes = release.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !notes.isEmpty {
                        ReleaseNotesMarkdownView(markdown: notes)
                    } else {
                        Text("该版本未附带详细说明。")
                            .font(.system(size: 12))
                            .foregroundStyle(FolioColors.textTertiary)
                    }
                }
                if index < updateManager.releaseHistory.count - 1 {
                    Rectangle()
                        .fill(FolioColors.borderSubtle)
                        .frame(height: 0.75)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    private func releaseHeaderRow(
        release: GitHubReleaseInfo,
        highlightTag: String? = nil,
        showOpenLink: Bool = false
    ) -> some View {
        HStack(spacing: 8) {
            Text(release.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(FolioColors.textPrimary)
                .lineLimit(1)

            Text(release.tagName)
                .font(FolioTypography.monoPath(10.5))
                .foregroundStyle(FolioColors.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(FolioColors.accentSoft))

            if release.isPrerelease {
                Text("Pre-release")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FolioColors.gitModified)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(FolioColors.gitModified.opacity(0.15)))
            }

            if let highlightTag {
                Text(highlightTag)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FolioColors.gitAdded)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(FolioColors.gitAdded.opacity(0.14)))
            }

            Spacer(minLength: 6)

            if let date = release.publishedAt {
                Text(FolioFormatters.formattedDate(date))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(FolioColors.textTertiary)
            }

            if showOpenLink {
                Button {
                    updateManager.openReleasesPage(for: release)
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioColors.textSecondary)
                }
                .buttonStyle(.plain)
                .help("在浏览器中查看此版本")
            }
        }
    }

    // MARK: - 4. Bottom Action Bar

    private var bottomActionBar: some View {
        HStack(spacing: 10) {
            Button {
                updateManager.openReleasesPage(for: updateManager.availableUpdate)
            } label: {
                Label("打开 GitHub Releases", systemImage: "arrow.up.right.square")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .foregroundStyle(FolioColors.accent)

            Spacer()

            if case .updateAvailable(let release) = updateManager.state {
                Button("跳过此版本") {
                    updateManager.skipVersion(release)
                }
                .controlSize(.regular)
                .disabled(isCoordinatingTransfer)

                Button {
                    Task { @MainActor in
                        await beginInstall(release)
                    }
                } label: {
                    Label("立即下载并更新", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isCoordinatingTransfer)
            } else if case .downloading = updateManager.state {
                Button("取消下载") {
                    updateManager.cancelDownload()
                }
                .controlSize(.regular)
            } else {
                Button {
                    Task {
                        await updateManager.checkForUpdates(userInitiated: true)
                    }
                } label: {
                    Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(updateManager.state.isBusy)
            }

            Button("关闭") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .controlSize(.regular)
            .disabled(isCoordinatingTransfer)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(FolioColors.toolbarBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 0.5)
        }
    }
}

// MARK: - Lightweight Pure-SwiftUI Release Notes Markdown Renderer

/// Clean, readable Markdown renderer tailored for `CHANGELOG.md` and GitHub Release Notes:
/// handles `#`/`##`/`###` headings, bullet & nested bullet lists, ordered lists, blockquotes,
/// horizontal rules, fenced code blocks, and inline Markdown (`**bold**`, `` `code` ``, links).
public struct ReleaseNotesMarkdownView: View {
    public let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }

    public var body: some View {
        let blocks = Self.parseBlocks(from: markdown)
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                renderBlock(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private enum MarkdownBlock {
        case heading(level: Int, text: String)
        case bullet(indent: Int, text: String)
        case ordered(number: String, text: String)
        case quote(text: String)
        case codeBlock(lines: [String])
        case divider
        case paragraph(text: String)
    }

    @ViewBuilder
    private func renderBlock(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            if level == 1 {
                Text(inlineMarkdown(text))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(FolioColors.textPrimary)
                    .padding(.top, 4)
            } else if level == 2 {
                VStack(alignment: .leading, spacing: 5) {
                    Text(inlineMarkdown(text))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(FolioColors.textPrimary)
                    Rectangle()
                        .fill(FolioColors.borderSubtle)
                        .frame(height: 0.5)
                }
                .padding(.top, 6)
            } else {
                Text(inlineMarkdown(text))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(FolioColors.accent)
                    .padding(.top, 5)
            }

        case .bullet(let indent, let text):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle()
                    .fill(indent > 0 ? FolioColors.textTertiary : FolioColors.accent.opacity(0.85))
                    .frame(width: indent > 0 ? 4 : 5, height: indent > 0 ? 4 : 5)
                    .offset(y: -2)
                Text(inlineMarkdown(text))
                    .font(.system(size: 12.5))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(indent) * 14 + 2)

        case .ordered(let number, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(number).")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(FolioColors.accent)
                Text(inlineMarkdown(text))
                    .font(.system(size: 12.5))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 2)

        case .quote(let text):
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(FolioColors.accent.opacity(0.65))
                    .frame(width: 2.5)
                Text(inlineMarkdown(text))
                    .font(.system(size: 12))
                    .foregroundStyle(FolioColors.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(FolioColors.toolbarBackground)
            )

        case .codeBlock(let lines):
            Text(lines.joined(separator: "\n"))
                .font(FolioTypography.monoPath(11))
                .foregroundStyle(FolioColors.textPrimary)
                .textSelection(.enabled)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(FolioColors.toolbarBackground)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                        )
                )

        case .divider:
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 0.75)
                .padding(.vertical, 4)

        case .paragraph(let text):
            Text(inlineMarkdown(text))
                .font(.system(size: 12.5))
                .foregroundStyle(FolioColors.textSecondary)
                .lineSpacing(2.5)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inlineMarkdown(_ source: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return parsed
        }
        return AttributedString(source)
    }

    private static func parseBlocks(from raw: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        let lines = raw.components(separatedBy: .newlines)
        var inCodeBlock = false
        var codeBuffer: [String] = []

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inCodeBlock {
                    blocks.append(.codeBlock(lines: codeBuffer))
                    codeBuffer.removeAll()
                    inCodeBlock = false
                } else {
                    inCodeBlock = true
                }
                continue
            }

            if inCodeBlock {
                codeBuffer.append(rawLine)
                continue
            }

            if trimmed.isEmpty {
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.divider)
                continue
            }

            if trimmed.hasPrefix("### ") {
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
                continue
            }
            if trimmed.hasPrefix("## ") {
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
                continue
            }
            if trimmed.hasPrefix("# ") {
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
                continue
            }

            if trimmed.hasPrefix("> ") {
                blocks.append(.quote(text: String(trimmed.dropFirst(2))))
                continue
            }

            // Bullet items (- , * , • ), preserving single level of indentation
            let leadingSpaces = rawLine.prefix(while: { $0 == " " || $0 == "\t" }).count
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                let content = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                blocks.append(.bullet(indent: leadingSpaces >= 2 ? 1 : 0, text: content))
                continue
            }

            // Ordered list items ("1. ", "2. ", etc.)
            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed[..<dotIdx].allSatisfy(\.isNumber) {
                let afterDot = trimmed.index(after: dotIdx)
                if afterDot < trimmed.endIndex && trimmed[afterDot] == " " {
                    let num = String(trimmed[..<dotIdx])
                    let content = String(trimmed[trimmed.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
                    blocks.append(.ordered(number: num, text: content))
                    continue
                }
            }

            blocks.append(.paragraph(text: trimmed))
        }

        if inCodeBlock && !codeBuffer.isEmpty {
            blocks.append(.codeBlock(lines: codeBuffer))
        }
        return blocks
    }
}

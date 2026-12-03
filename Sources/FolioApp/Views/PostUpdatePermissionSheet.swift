import AppKit
import SwiftUI
import FolioCore
import FolioDesignSystem
import FolioTerminalAndSystem

/// High-craft native guidance sheet displayed when macOS invalidates Full Disk Access (TCC)
/// after an ad-hoc signed Folio update (either in-app hot update or manual DMG replacement).
/// Uses 100% opaque FolioColors surfaces for glitch-free rendering across macOS 15–27.
public struct PostUpdatePermissionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable public var systemIntegration: SystemIntegrationManager

    public let prompt: PostUpdatePermissionPrompt
    public let onDismissForThisVersion: () -> Void
    public let onPermissionRestored: () -> Void

    @State private var didOpenSettings = false
    @State private var recheckAttemptedWhileDenied = false
    @State private var copiedPathFeedback = false

    public init(
        systemIntegration: SystemIntegrationManager = .shared,
        prompt: PostUpdatePermissionPrompt,
        onDismissForThisVersion: @escaping () -> Void,
        onPermissionRestored: @escaping () -> Void
    ) {
        self.systemIntegration = systemIntegration
        self.prompt = prompt
        self.onDismissForThisVersion = onDismissForThisVersion
        self.onPermissionRestored = onPermissionRestored
    }

    private var isGranted: Bool {
        systemIntegration.hasFullDiskAccess
    }

    private var headerTitle: String {
        if isGranted {
            return "完全磁盘访问权限已恢复生效"
        }
        if let prev = prompt.previousVersion, !prev.isEmpty, prev != prompt.currentVersion {
            return "已更新至 v\(prompt.currentVersion)，需重新授予磁盘权限"
        }
        return "检测到应用更新，需重新授予磁盘权限"
    }

    private var versionSubtitle: String {
        if let prev = prompt.previousVersion, !prev.isEmpty, prev != prompt.currentVersion {
            let via = prompt.triggeredByInAppUpdate ? "内置热更新" : "版本升级"
            return "\(via) v\(prev) → v\(prompt.currentVersion) (Build \(prompt.currentBuild))"
        }
        return "当前版本 v\(prompt.currentVersion) (Build \(prompt.currentBuild))"
    }

    public var body: some View {
        VStack(spacing: 0) {
            heroHeader

            VStack(alignment: .leading, spacing: 12) {
                explanationBanner
                stepsCard
                appPathStrip

                if recheckAttemptedWhileDenied && !isGranted {
                    relaunchHintBanner
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(FolioColors.canvas)

            bottomActionBar
        }
        .frame(width: 548)
        .fixedSize(horizontal: false, vertical: true)
        .background(FolioColors.canvas)
        .animation(FolioMotion.snappySpring, value: isGranted)
        .animation(FolioMotion.snappySpring, value: recheckAttemptedWhileDenied)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard !isGranted else { return }
            let status = systemIntegration.refreshFullDiskAccessStatus()
            if status.isGranted {
                onPermissionRestored()
                dismiss()
            } else if didOpenSettings {
                recheckAttemptedWhileDenied = true
            }
        }
    }

    // MARK: - 1. Hero Header

    private var heroHeader: some View {
        HStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .shadow(color: Color.black.opacity(0.14), radius: 4, y: 1.5)

                Image(systemName: isGranted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isGranted ? FolioColors.gitAdded : FolioColors.gitModified)
                    .padding(2)
                    .background(
                        Circle()
                            .fill(FolioColors.toolbarBackground)
                    )
                    .offset(x: 4, y: 4)
            }

            VStack(alignment: .leading, spacing: 3.5) {
                Text(headerTitle)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineLimit(2)

                Text(versionSubtitle)
                    .font(.system(size: 11.5, weight: .regular).monospacedDigit())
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

    private var statusBadge: some View {
        let fg = isGranted ? FolioColors.gitAdded : FolioColors.gitModified
        return HStack(spacing: 5) {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
            Text(isGranted ? "已恢复生效" : "待重新授权")
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule(style: .continuous)
                .fill(fg.opacity(0.14))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(fg.opacity(0.34), lineWidth: 0.65)
                )
        )
    }

    // MARK: - 2. Explanation Banner

    private var explanationBanner: some View {
        let accentColor = isGranted ? FolioColors.gitAdded : FolioColors.gitModified
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: isGranted ? "checkmark.seal.fill" : "info.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(accentColor)
                .padding(.top, 1)

            Text(
                isGranted
                    ? "macOS 已确认当前新版 Folio 的完全磁盘访问权限，您可以顺畅访问外置移动硬盘、~/Library 与废纸篓，不会再反复弹窗。"
                    : "开源未公证版本在更新后二进制签名哈希会变化，macOS 会使旧的「完全磁盘访问权限」自动失效——即使系统设置里 Folio 的开关看起来仍处于开启状态。"
            )
            .font(.system(size: 12))
            .foregroundStyle(FolioColors.textSecondary)
            .lineSpacing(2.5)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(accentColor.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(accentColor.opacity(0.28), lineWidth: 0.75)
                )
        )
    }

    // MARK: - 3. Step-by-Step Guide Card

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text("3 步完成重新授权（约 10 秒）")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(FolioColors.textPrimary)

            stepRow(
                number: "1",
                title: "打开系统「完全磁盘访问权限」设置",
                detail: "点击右下角按钮一键直达 macOS 隐私与安全性页面。"
            )
            stepRow(
                number: "2",
                title: "先彻底移除旧的 Folio 条目（关键）",
                detail: "如果列表中已有 Folio，先选中它并点击左下角「−」号删除（仅关闭再打开开关通常无效）。"
            )
            stepRow(
                number: "3",
                title: "重新添加当前新版并按提示重启",
                detail: "点击左下角「+」号选择（或直接拖入）下方的 Folio.app，勾选开启并在系统弹窗中点击「退出并重新打开」。"
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FolioColors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.75)
                )
        )
    }

    private func stepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(Color.white)
                .frame(width: 20, height: 20)
                .background(
                    Circle()
                        .fill(FolioColors.accent)
                )
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(FolioColors.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(FolioColors.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 4. App Location Helper Strip

    private var appPathStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "app.dashed")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(FolioColors.textSecondary)

            Text(prompt.displayAppPath)
                .font(FolioTypography.monoPath(11.5))
                .foregroundStyle(FolioColors.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 6)

            Button {
                _ = systemIntegration.copyCurrentAppPathToPasteboard()
                copiedPathFeedback = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    copiedPathFeedback = false
                }
            } label: {
                Label(copiedPathFeedback ? "已复制" : "复制路径", systemImage: copiedPathFeedback ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
            }
            .controlSize(.small)

            Button {
                _ = systemIntegration.revealCurrentAppInFinder()
            } label: {
                Label("在访达中显示", systemImage: "folder")
                    .font(.system(size: 11, weight: .medium))
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(FolioColors.canvasAlt)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.75)
                )
        )
    }

    // MARK: - 5. Relaunch Hint Banner

    private var relaunchHintBanner: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 13.5))
                .foregroundStyle(FolioColors.accent)

            Text("权限尚未生效：若刚在系统设置中勾选开启并点了「稍后」，重启 Folio 后新权限才会生效。")
                .font(.system(size: 11.5))
                .foregroundStyle(FolioColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 6)

            if prompt.isAppBundle {
                Button("立即重启 Folio") {
                    _ = systemIntegration.relaunchCurrentApplication()
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(FolioColors.accentSoft.opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.7)
                )
        )
    }

    // MARK: - 6. Bottom Action Bar

    private var bottomActionBar: some View {
        HStack(spacing: 10) {
            if !isGranted {
                Button("本次暂不提示") {
                    onDismissForThisVersion()
                    dismiss()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(FolioColors.textSecondary)
            }

            Spacer()

            if isGranted {
                Button("完成") {
                    onPermissionRestored()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .controlSize(.regular)
            } else {
                Button {
                    let status = systemIntegration.refreshFullDiskAccessStatus()
                    if status.isGranted {
                        onPermissionRestored()
                        dismiss()
                    } else {
                        recheckAttemptedWhileDenied = true
                    }
                } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                }
                .controlSize(.regular)

                Button {
                    didOpenSettings = true
                    _ = systemIntegration.openFullDiskAccessSettings()
                } label: {
                    Label("前往完全磁盘访问权限", systemImage: "lock.shield.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .controlSize(.regular)
            }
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

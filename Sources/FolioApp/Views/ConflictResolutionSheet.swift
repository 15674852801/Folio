import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem
import FolioTransfer

/// Conflict resolution dialog displayed when `ConflictResolver.shared.activePrompt` is non-nil.
public struct ConflictResolutionSheet: View {
    public let prompt: ConflictPrompt
    public let pendingCount: Int
    public let onResolve: (ConflictResolution, Bool) -> Void
    public let onCancelJob: (UUID) -> Void

    @State private var applyToAll: Bool = false

    public init(
        prompt: ConflictPrompt,
        pendingCount: Int,
        onResolve: @escaping (ConflictResolution, Bool) -> Void,
        onCancelJob: @escaping (UUID) -> Void
    ) {
        self.prompt = prompt
        self.pendingCount = pendingCount
        self.onResolve = onResolve
        self.onCancelJob = onCancelJob
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(FolioColors.gitModified)

                VStack(alignment: .leading, spacing: 2) {
                    Text(prompt.isFolderConflict ? "目标位置已存在同名文件夹" : "目标位置已存在同名文件")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(FolioColors.textPrimary)
                    Text("「\(prompt.fileName)」已存在于目标目录中，请选择处理方式：")
                        .font(.system(size: 12))
                        .foregroundStyle(FolioColors.textSecondary)
                        .lineLimit(2)
                }

                Spacer()
            }

            // Side-by-side Source vs Destination comparison
            HStack(spacing: 10) {
                comparisonCard(
                    badge: "源文件（即将移入）",
                    badgeColor: FolioColors.accent,
                    uri: prompt.sourceURI,
                    item: prompt.sourceItem
                )
                comparisonCard(
                    badge: "目标现有文件",
                    badgeColor: FolioColors.gitModified,
                    uri: prompt.destinationURI,
                    item: prompt.destinationItem
                )
            }

            HStack {
                Toggle("对本次任务剩余的所有冲突全部应用此选择", isOn: $applyToAll)
                    .font(.system(size: 12))
                Spacer()
                if pendingCount > 1 {
                    Text("还有 \(pendingCount - 1) 项待处理")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(FolioColors.textTertiary)
                }
            }

            Divider().overlay(FolioColors.borderSubtle)

            HStack(spacing: 8) {
                Button("取消任务", role: .destructive) {
                    onCancelJob(prompt.jobID)
                }

                Spacer()

                ForEach(prompt.availableResolutions) { resolution in
                    if resolution == .replace || resolution == .mergeFolder {
                        Button(resolution.localizedTitle) {
                            onResolve(resolution, applyToAll)
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button(resolution.localizedTitle) {
                            onResolve(resolution, applyToAll)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 560)
        .background(FolioColors.canvas)
    }

    private func comparisonCard(badge: String, badgeColor: Color, uri: FileURI, item: FileItem?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(badge)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(badgeColor.opacity(0.14)))

            HStack(spacing: 8) {
                if let item {
                    Image(nsImage: FolioIcons.nsIcon(for: item, size: 32))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 32, height: 32)
                } else {
                    Image(systemName: prompt.isFolderConflict ? "folder.fill" : "doc.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(FolioColors.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(item?.name ?? uri.lastPathComponent)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(FolioFormatters.formattedByteCount(item?.size))
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(FolioColors.textSecondary)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("修改时间：\(FolioFormatters.formattedDate(item?.modifiedAt))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(FolioColors.textSecondary)
                Text(uri.displayPath)
                    .font(FolioTypography.monoPath(10))
                    .foregroundStyle(FolioColors.textTertiary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FolioColors.canvasAlt)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 1)
                )
        )
    }
}

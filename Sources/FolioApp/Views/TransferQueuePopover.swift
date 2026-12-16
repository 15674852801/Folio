import SwiftUI
import FolioCore
import FolioDesignSystem
import FolioTransfer

/// Popover showing live transfer jobs (progress, bytes/sec sparkline, ETA, pause/resume/cancel)
/// and recently completed history wired directly to `TransferQueueEngine`.
public struct TransferQueuePopover: View {
    public let engine: TransferQueueEngine
    public let onRevealDestination: (FileURI) -> Void

    public init(
        engine: TransferQueueEngine = .shared,
        onRevealDestination: @escaping (FileURI) -> Void
    ) {
        self.engine = engine
        self.onRevealDestination = onRevealDestination
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack {
                HStack(spacing: 6) {
                    Text("传输任务队列")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(FolioColors.textPrimary)
                    if engine.activeCount > 0 {
                        Text("\(engine.activeCount) 进行中")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(FolioColors.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(FolioColors.accentSoft))
                    }
                }

                Spacer()

                if engine.totalBytesPerSecond > 0 {
                    Text(FolioFormatters.formattedSpeed(bytesPerSecond: engine.totalBytesPerSecond))
                        .font(FolioTypography.metadata())
                        .foregroundStyle(FolioColors.textSecondary)
                }

                if !engine.historyJobs.isEmpty {
                    Button("清空历史") {
                        engine.clearHistory()
                    }
                    .font(.system(size: 11))
                    .buttonStyle(.plain)
                    .foregroundStyle(FolioColors.textSecondary)
                }
            }

            Divider().overlay(FolioColors.borderSubtle)

            if engine.activeJobs.isEmpty && engine.historyJobs.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.up.arrow.down.circle")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(FolioColors.textTertiary)
                    Text("暂无文件传输任务")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(FolioColors.textSecondary)
                    Text("支持跨卷移动、压缩包单文件提取、SFTP/WebDAV/S3 断点传输")
                        .font(.system(size: 11))
                        .foregroundStyle(FolioColors.textTertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 8) {
                        ForEach(engine.activeJobs) { job in
                            activeJobCard(job)
                        }

                        if !engine.activeJobs.isEmpty && !engine.historyJobs.isEmpty {
                            HStack {
                                Text("近期完成")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(FolioColors.textTertiary)
                                Spacer()
                            }
                            .padding(.top, 4)
                        }

                        ForEach(engine.historyJobs.prefix(12)) { job in
                            historyJobCard(job)
                        }
                    }
                }
                .frame(maxHeight: 340)
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private func activeJobCard(_ job: TransferJobSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: job.kind.symbolName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(FolioColors.accent)

                Text(job.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if job.isPausable {
                    Button(job.status.isPaused ? "继续" : "暂停") {
                        engine.togglePause(jobID: job.id)
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(FolioColors.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FolioColors.accentSoft))
                    .buttonStyle(.plain)
                } else {
                    // Subprocess-backed compress / non-ZIP extract cannot be suspended; show a
                    // non-interactive affordance instead of a pause button that would do nothing.
                    HStack(spacing: 3) {
                        Image(systemName: "pause.circle")
                            .font(.system(size: 9.5, weight: .medium))
                        Text("不可暂停")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(FolioColors.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FolioColors.hover.opacity(0.6)))
                    .help("外部压缩/解压进程不支持暂停，可随时取消")
                }

                Button {
                    engine.cancel(jobID: job.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(FolioColors.textTertiary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("取消此任务")
            }

            // Progress Bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(FolioColors.borderSubtle)
                    Capsule()
                        .fill(job.status.isPaused ? FolioColors.textTertiary : FolioColors.accent)
                        .frame(width: max(4, geo.size.width * job.progress))
                }
            }
            .frame(height: 5)

            // Mini Speed Sparkline if samples exist
            if job.speedSamples.count >= 2 {
                TransferSpeedSparkline(samples: job.speedSamples)
                    .frame(height: 18)
            }

            HStack {
                Text(job.formattedByteProgress)
                if let current = job.currentItemName {
                    Text("· \(current)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if job.status.isPaused, job.isPausable {
                    Text("已暂停")
                } else if job.status == .waitingForConflict {
                    Text("等待冲突确认")
                        .foregroundStyle(FolioColors.gitModified)
                } else {
                    Text("\(job.formattedSpeed) · \(job.formattedETA)")
                }
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundStyle(FolioColors.textSecondary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FolioColors.hover.opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 1)
                )
        )
    }

    private func historyJobCard(_ job: TransferJobSnapshot) -> some View {
        HStack(spacing: 8) {
            Image(systemName: job.kind.symbolName)
                .font(.system(size: 12))
                .foregroundStyle(statusColor(job.status))

            VStack(alignment: .leading, spacing: 2) {
                Text(job.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(job.errorMessage ?? "\(job.formattedByteProgress) · \(job.destinationDirectory.displayPath)")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(FolioColors.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            Text(job.status.localizedLabel)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(statusColor(job.status))

            if case .completed = job.status {
                Button {
                    // Prefer the actual committed destination (auto-uniqued on conflict).
                    onRevealDestination(job.resultingDestinations.first ?? job.destinationDirectory)
                } label: {
                    Image(systemName: "arrow.right.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(FolioColors.textSecondary)
                }
                .buttonStyle(.plain)
                .help("打开目标目录")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(FolioColors.canvasAlt)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.75)
                )
        )
    }

    private func statusColor(_ status: TransferJobStatus) -> Color {
        switch status {
        case .completed: return FolioColors.gitAdded
        case .failed: return FolioColors.gitDeleted
        case .cancelled: return FolioColors.textTertiary
        default: return FolioColors.accent
        }
    }
}

private struct TransferSpeedSparkline: View {
    let samples: [Double]

    var body: some View {
        GeometryReader { geo in
            let maxVal = max(samples.max() ?? 1, 1)
            Path { path in
                for (i, sample) in samples.enumerated() {
                    let x = geo.size.width * CGFloat(i) / CGFloat(max(1, samples.count - 1))
                    let y = geo.size.height * (1.0 - CGFloat(sample / maxVal))
                    if i == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
            }
            .stroke(FolioColors.accent.opacity(0.75), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        }
    }
}

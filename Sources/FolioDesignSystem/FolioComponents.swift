import SwiftUI
import Foundation
import FolioCore

/// Consistent tabular date & byte formatting matching Folio's design system.
public enum FolioFormatters {
    private static let lock = NSLock()

    private static let todayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "今天 HH:mm"
        return f
    }()

    private static let yesterdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "昨天 HH:mm"
        return f
    }()

    private static let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy/MM/dd HH:mm"
        return f
    }()

    public static func formattedDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        return lock.withLock {
            let cal = Calendar.current
            if cal.isDateInToday(date) {
                return todayFormatter.string(from: date)
            }
            if cal.isDateInYesterday(date) {
                return yesterdayFormatter.string(from: date)
            }
            return fullDateFormatter.string(from: date)
        }
    }

    public static func formattedByteCount(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    public static func formattedSpeed(bytesPerSecond: Double) -> String {
        let rounded = max(0, Int64(bytesPerSecond))
        return "\(ByteCountFormatter.string(fromByteCount: rounded, countStyle: .file))/s"
    }
}

/// Clean subtle empty-directory / error state placeholder view.
public struct FolioEmptyStateView: View {
    public let icon: String
    public let title: String
    public let subtitle: String?
    public let actionTitle: String?
    public let action: (() -> Void)?

    public init(
        icon: String = "folder",
        title: String,
        subtitle: String? = nil,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(FolioColors.textTertiary)
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(FolioColors.textSecondary)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(FolioColors.textTertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(GlassCapsuleStyle(isActive: true, horizontalPadding: 14, verticalPadding: 6))
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

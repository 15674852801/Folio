import SwiftUI
import AppKit

/// Standard vs Compact UI density mode.
public enum DensityMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case standard
    case compact

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .standard: return "标准"
        case .compact: return "紧凑"
        }
    }

    public var metrics: DensityMetrics {
        DensityMetrics.for(self)
    }
}

/// All layout spacing & sizing tokens driven by `DensityMode`.
public struct DensityMetrics: Sendable, Equatable {
    public let rowHeight: CGFloat
    public let rowHorizontalInset: CGFloat
    public let rowCornerRadius: CGFloat
    public let listIconSize: CGFloat
    public let itemFontSize: CGFloat
    public let metaFontSize: CGFloat
    public let sidebarRowHeight: CGFloat
    public let sidebarFontSize: CGFloat
    public let sidebarIconSize: CGFloat
    public let sidebarSectionFontSize: CGFloat
    public let gridSpacing: CGFloat
    public let toolbarHeight: CGFloat
    public let treeIndentPerLevel: CGFloat

    public init(
        rowHeight: CGFloat,
        rowHorizontalInset: CGFloat,
        rowCornerRadius: CGFloat,
        listIconSize: CGFloat,
        itemFontSize: CGFloat,
        metaFontSize: CGFloat,
        sidebarRowHeight: CGFloat,
        sidebarFontSize: CGFloat = 13.5,
        sidebarIconSize: CGFloat = 16.0,
        sidebarSectionFontSize: CGFloat = 12.0,
        gridSpacing: CGFloat,
        toolbarHeight: CGFloat,
        treeIndentPerLevel: CGFloat
    ) {
        self.rowHeight = rowHeight
        self.rowHorizontalInset = rowHorizontalInset
        self.rowCornerRadius = rowCornerRadius
        self.listIconSize = listIconSize
        self.itemFontSize = itemFontSize
        self.metaFontSize = metaFontSize
        self.sidebarRowHeight = sidebarRowHeight
        self.sidebarFontSize = sidebarFontSize
        self.sidebarIconSize = sidebarIconSize
        self.sidebarSectionFontSize = sidebarSectionFontSize
        self.gridSpacing = gridSpacing
        self.toolbarHeight = toolbarHeight
        self.treeIndentPerLevel = treeIndentPerLevel
    }

    public static let standard = DensityMetrics(
        rowHeight: 32,
        rowHorizontalInset: 6,
        rowCornerRadius: 7,
        listIconSize: 18,
        itemFontSize: 13,
        metaFontSize: 12,
        sidebarRowHeight: 34,
        sidebarFontSize: 13.5,
        sidebarIconSize: 16.0,
        sidebarSectionFontSize: 12.0,
        gridSpacing: 14,
        toolbarHeight: 44,
        treeIndentPerLevel: 20
    )

    public static let compact = DensityMetrics(
        rowHeight: 25,
        rowHorizontalInset: 4,
        rowCornerRadius: 6,
        listIconSize: 15,
        itemFontSize: 12,
        metaFontSize: 11.5,
        sidebarRowHeight: 28,
        sidebarFontSize: 12.5,
        sidebarIconSize: 14.5,
        sidebarSectionFontSize: 11.0,
        gridSpacing: 8,
        toolbarHeight: 38,
        treeIndentPerLevel: 18
    )

    public static func `for`(_ mode: DensityMode) -> DensityMetrics {
        switch mode {
        case .standard: return .standard
        case .compact: return .compact
        }
    }
}

/// Appearance preference supporting System, Light, and Dark modes.
public enum AppearancePreference: String, CaseIterable, Codable, Sendable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    @MainActor
    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Runtime material capability tier detected at launch.
public enum FolioMaterialTier: String, Sendable {
    case liquidGlass
    case sequoiaFrosted

    public static var current: FolioMaterialTier {
        if #available(macOS 26.0, *) {
            return .liquidGlass
        }
        return .sequoiaFrosted
    }

    public var localizedDescription: String {
        switch self {
        case .liquidGlass: return "macOS 26+ Liquid Glass"
        case .sequoiaFrosted: return "macOS 15 精修毛玻璃"
        }
    }
}

// MARK: - SwiftUI Environment Keys

private struct FolioDensityKey: EnvironmentKey {
    static let defaultValue: DensityMode = .standard
}

public extension EnvironmentValues {
    var folioDensity: DensityMode {
        get { self[FolioDensityKey.self] }
        set { self[FolioDensityKey.self] = newValue }
    }

    var folioMetrics: DensityMetrics {
        folioDensity.metrics
    }
}

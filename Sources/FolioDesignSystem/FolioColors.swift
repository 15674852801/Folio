import SwiftUI
import AppKit
import FolioCore

/// Semantic Light/Dark adaptive color tokens for both SwiftUI (`Color`) and AppKit (`NSColor`).
/// Uses 100% opaque surface fills to prevent macOS 26/27 WindowServer backdrop/portal blanking
/// while maintaining luminous Apple Craft/Notes-grade visual hierarchy.
public enum FolioColors {
    // MARK: - Dynamic NSColor Helpers

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua ? dark : light
        }
    }

    private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
        NSColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
    }

    // MARK: - AppKit NSColor Tokens (100% Opaque Surfaces + Subtle Semantic Overlays)

    public static let nsCanvas = dynamic(
        light: rgba(255, 255, 255, 1.0),
        dark: rgba(28, 30, 38, 1.0)
    )

    public static let nsCanvasAlt = dynamic(
        light: rgba(248, 249, 252, 1.0),
        dark: rgba(32, 34, 43, 1.0)
    )

    public static let nsCanvasElevatedBorder = dynamic(
        light: rgba(15, 23, 42, 0.08),
        dark: rgba(255, 255, 255, 0.09)
    )

    /// Crisp pearlescent chrome base (#F4F5F8 light, velvet #16181E dark).
    public static let nsChromeTint = dynamic(
        light: rgba(244, 245, 248, 1.0),
        dark: rgba(22, 24, 30, 1.0)
    )

    /// Clean opaque card surface for Inspector info cards & popovers.
    public static let nsCardBackground = dynamic(
        light: rgba(255, 255, 255, 1.0),
        dark: rgba(35, 38, 48, 1.0)
    )

    public static let nsSidebarBackground = dynamic(
        light: rgba(244, 245, 248, 1.0),
        dark: rgba(22, 24, 30, 1.0)
    )

    public static let nsInspectorBackground = dynamic(
        light: rgba(244, 245, 248, 1.0),
        dark: rgba(22, 24, 30, 1.0)
    )

    public static let nsToolbarBackground = dynamic(
        light: rgba(244, 245, 248, 1.0),
        dark: rgba(22, 24, 30, 1.0)
    )

    /// Crisp elevated white toolbar island surface over #F4F5F8 chrome (and #262934 over #16181E dark chrome).
    public static let nsGlassIslandFill = dynamic(
        light: rgba(255, 255, 255, 1.0),
        dark: rgba(38, 41, 52, 1.0)
    )

    public static let nsTerminalBackground = dynamic(
        light: rgba(248, 249, 252, 1.0),
        dark: rgba(20, 21, 26, 1.0)
    )

    public static let nsHover = dynamic(
        light: rgba(15, 23, 42, 0.06),
        dark: rgba(255, 255, 255, 0.08)
    )

    public static let nsSelectedActive = dynamic(
        light: NSColor.controlAccentColor.withAlphaComponent(0.24),
        dark: NSColor.controlAccentColor.withAlphaComponent(0.36)
    )

    public static let nsSelectedActiveBorder = dynamic(
        light: NSColor.controlAccentColor.withAlphaComponent(0.55),
        dark: NSColor.controlAccentColor.withAlphaComponent(0.68)
    )

    public static let nsSelectedTopHighlight = dynamic(
        light: rgba(255, 255, 255, 0.72),
        dark: rgba(255, 255, 255, 0.14)
    )

    public static let nsSelectedInactive = dynamic(
        light: rgba(15, 23, 42, 0.135),
        dark: rgba(255, 255, 255, 0.17)
    )

    /// High-contrast solid accent selection capsule (for prominent sidebar/primary selections).
    public static let nsSelectedSolid = dynamic(
        light: NSColor.controlAccentColor,
        dark: NSColor.controlAccentColor
    )

    /// Subtle top sheen inside solid accent capsules for dimensional polish.
    public static let nsSelectedSolidTopHighlight = dynamic(
        light: rgba(255, 255, 255, 0.24),
        dark: rgba(255, 255, 255, 0.20)
    )

    /// Crisp subtle rim on solid accent capsules.
    public static let nsSelectedSolidBorder = dynamic(
        light: rgba(255, 255, 255, 0.22),
        dark: rgba(255, 255, 255, 0.20)
    )

    /// Sharp foreground text color over tinted `nsSelectedActive` selection capsules.
    public static let nsSelectedText = dynamic(
        light: rgba(0, 64, 168, 1.0),
        dark: rgba(255, 255, 255, 1.0)
    )

    /// Secondary metadata text color over tinted `nsSelectedActive` selection capsules.
    public static let nsSelectedMetaText = dynamic(
        light: rgba(24, 62, 128, 0.82),
        dark: rgba(232, 240, 255, 0.84)
    )

    public static let nsBorderSubtle = dynamic(
        light: rgba(15, 23, 42, 0.08),
        dark: rgba(255, 255, 255, 0.08)
    )

    public static let nsBorderStrong = dynamic(
        light: rgba(15, 23, 42, 0.14),
        dark: rgba(255, 255, 255, 0.15)
    )

    public static let nsGlassHighlight = dynamic(
        light: rgba(255, 255, 255, 0.90),
        dark: rgba(255, 255, 255, 0.16)
    )

    public static let nsTreeGuide = dynamic(
        light: rgba(15, 23, 42, 0.13),
        dark: rgba(255, 255, 255, 0.14)
    )

    public static let nsTreeGuideHighlighted = dynamic(
        light: NSColor.controlAccentColor.withAlphaComponent(0.55),
        dark: NSColor.controlAccentColor.withAlphaComponent(0.72)
    )

    public static let nsTextPrimary = dynamic(
        light: rgba(26, 28, 32, 1.0),
        dark: rgba(244, 245, 248, 1.0)
    )

    public static let nsTextSecondary = dynamic(
        light: rgba(102, 106, 115, 1.0),
        dark: rgba(156, 160, 170, 1.0)
    )

    public static let nsTextTertiary = dynamic(
        light: rgba(140, 144, 154, 1.0),
        dark: rgba(108, 112, 124, 1.0)
    )

    public static let nsAccent = NSColor.controlAccentColor

    public static let nsAccentSoft = dynamic(
        light: NSColor.controlAccentColor.withAlphaComponent(0.19),
        dark: NSColor.controlAccentColor.withAlphaComponent(0.29)
    )

    public static let nsArchiveBadge = dynamic(
        light: rgba(175, 82, 222, 1.0),
        dark: rgba(191, 90, 242, 1.0)
    )

    public static let nsRemoteBadge = dynamic(
        light: rgba(0, 163, 137, 1.0),
        dark: rgba(42, 200, 176, 1.0)
    )

    public static let nsGitModified = dynamic(
        light: rgba(217, 119, 6, 1.0),
        dark: rgba(245, 158, 11, 1.0)
    )

    public static let nsGitAdded = dynamic(
        light: rgba(22, 163, 74, 1.0),
        dark: rgba(34, 197, 94, 1.0)
    )

    public static let nsGitDeleted = dynamic(
        light: rgba(220, 38, 38, 1.0),
        dark: rgba(248, 113, 113, 1.0)
    )

    public static let nsGitConflict = dynamic(
        light: rgba(192, 38, 211, 1.0),
        dark: rgba(232, 121, 249, 1.0)
    )

    public static let nsGitUntracked = dynamic(
        light: rgba(37, 99, 235, 1.0),
        dark: rgba(96, 165, 250, 1.0)
    )

    // MARK: - SwiftUI Color Tokens

    public static var canvas: Color { Color(nsColor: nsCanvas) }
    public static var canvasAlt: Color { Color(nsColor: nsCanvasAlt) }
    public static var canvasElevatedBorder: Color { Color(nsColor: nsCanvasElevatedBorder) }
    public static var chromeTint: Color { Color(nsColor: nsChromeTint) }
    public static var cardBackground: Color { Color(nsColor: nsCardBackground) }
    public static var sidebarBackground: Color { Color(nsColor: nsSidebarBackground) }
    public static var inspectorBackground: Color { Color(nsColor: nsInspectorBackground) }
    public static var toolbarBackground: Color { Color(nsColor: nsToolbarBackground) }
    public static var glassIslandFill: Color { Color(nsColor: nsGlassIslandFill) }
    public static var terminalBackground: Color { Color(nsColor: nsTerminalBackground) }

    public static var hover: Color { Color(nsColor: nsHover) }
    public static var selectedActive: Color { Color(nsColor: nsSelectedActive) }
    public static var selectedActiveBorder: Color { Color(nsColor: nsSelectedActiveBorder) }
    public static var selectedTopHighlight: Color { Color(nsColor: nsSelectedTopHighlight) }
    public static var selectedInactive: Color { Color(nsColor: nsSelectedInactive) }
    public static var selectedSolid: Color { Color(nsColor: nsSelectedSolid) }
    public static var selectedSolidTopHighlight: Color { Color(nsColor: nsSelectedSolidTopHighlight) }
    public static var selectedSolidBorder: Color { Color(nsColor: nsSelectedSolidBorder) }
    public static var selectedText: Color { Color(nsColor: nsSelectedText) }
    public static var selectedMetaText: Color { Color(nsColor: nsSelectedMetaText) }

    public static var borderSubtle: Color { Color(nsColor: nsBorderSubtle) }
    public static var borderStrong: Color { Color(nsColor: nsBorderStrong) }
    public static var glassHighlight: Color { Color(nsColor: nsGlassHighlight) }
    public static var treeGuide: Color { Color(nsColor: nsTreeGuide) }
    public static var treeGuideHighlighted: Color { Color(nsColor: nsTreeGuideHighlighted) }

    public static var textPrimary: Color { Color(nsColor: nsTextPrimary) }
    public static var textSecondary: Color { Color(nsColor: nsTextSecondary) }
    public static var textTertiary: Color { Color(nsColor: nsTextTertiary) }

    public static var accent: Color { Color(nsColor: nsAccent) }
    public static var accentSoft: Color { Color(nsColor: nsAccentSoft) }

    public static var archiveBadge: Color { Color(nsColor: nsArchiveBadge) }
    public static var remoteBadge: Color { Color(nsColor: nsRemoteBadge) }

    public static var gitModified: Color { Color(nsColor: nsGitModified) }
    public static var gitAdded: Color { Color(nsColor: nsGitAdded) }
    public static var gitDeleted: Color { Color(nsColor: nsGitDeleted) }
    public static var gitConflict: Color { Color(nsColor: nsGitConflict) }
    public static var gitUntracked: Color { Color(nsColor: nsGitUntracked) }

    // MARK: - Tag & Git Status Mappers

    public static func nsTagColor(_ tag: TagColor) -> NSColor {
        switch tag {
        case .red: return NSColor.systemRed
        case .orange: return NSColor.systemOrange
        case .yellow: return NSColor.systemYellow
        case .green: return NSColor.systemGreen
        case .blue: return NSColor.systemBlue
        case .purple: return NSColor.systemPurple
        case .gray: return NSColor.systemGray
        }
    }

    public static func tagColor(_ tag: TagColor) -> Color {
        Color(nsColor: nsTagColor(tag))
    }

    public static func nsGitColor(for status: GitFileStatus) -> NSColor {
        switch status {
        case .modified, .renamed, .copied: return nsGitModified
        case .added: return nsGitAdded
        case .deleted: return nsGitDeleted
        case .conflict: return nsGitConflict
        case .untracked: return nsGitUntracked
        case .clean, .ignored: return nsTextTertiary
        }
    }

    public static func gitColor(for status: GitFileStatus) -> Color {
        Color(nsColor: nsGitColor(for: status))
    }
}

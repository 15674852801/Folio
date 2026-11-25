import SwiftUI
import AppKit
import FolioCore

/// Typography scale with tabular numerals (`monospacedDigit`) for aligned file metadata.
public enum FolioTypography {
    // MARK: - SwiftUI Fonts

    public static func itemName(_ mode: DensityMode = .standard) -> Font {
        .system(size: mode.metrics.itemFontSize, weight: .regular)
    }

    public static func itemNameMedium(_ mode: DensityMode = .standard) -> Font {
        .system(size: mode.metrics.itemFontSize, weight: .medium)
    }

    public static func metadata(_ mode: DensityMode = .standard) -> Font {
        .system(size: mode.metrics.metaFontSize, weight: .regular).monospacedDigit()
    }

    public static func monoPath(_ size: CGFloat = 12) -> Font {
        .system(size: size, weight: .regular, design: .monospaced)
    }

    public static var sectionHeader: Font {
        .system(size: 12, weight: .semibold)
    }

    public static func sectionHeader(_ mode: DensityMode) -> Font {
        .system(size: mode.metrics.sidebarSectionFontSize, weight: .semibold)
    }

    public static var badge: Font {
        .system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit()
    }

    public static var statusBar: Font {
        .system(size: 11.5, weight: .regular).monospacedDigit()
    }

    public static var sidebarItem: Font {
        .system(size: 13.5, weight: .regular)
    }

    public static var sidebarItemActive: Font {
        .system(size: 13.5, weight: .semibold)
    }

    public static func sidebarItem(_ mode: DensityMode) -> Font {
        .system(size: mode.metrics.sidebarFontSize, weight: .regular)
    }

    public static func sidebarItemActive(_ mode: DensityMode) -> Font {
        .system(size: mode.metrics.sidebarFontSize, weight: .semibold)
    }

    // MARK: - AppKit NSFonts (for NSOutlineView / NSCollectionView)

    public static func nsItemFont(_ mode: DensityMode = .standard, medium: Bool = false) -> NSFont {
        NSFont.systemFont(
            ofSize: mode.metrics.itemFontSize,
            weight: medium ? .medium : .regular
        )
    }

    public static func nsMetaTabularFont(_ mode: DensityMode = .standard) -> NSFont {
        NSFont.monospacedDigitSystemFont(
            ofSize: mode.metrics.metaFontSize,
            weight: .regular
        )
    }

    public static func nsMonoFont(_ size: CGFloat = 12) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

/// Consistent SF Symbols and native macOS file icons across local, archive, and remote items.
public enum FolioIcons {
    public static func symbolName(for item: FileItem) -> String {
        switch item.kind {
        case .folder:
            let lower = item.name.lowercased()
            if lower == "desktop" { return "menubar.dock.rectangle" }
            if lower == "downloads" { return "arrow.down.circle.fill" }
            if lower == "documents" { return "doc.text.fill" }
            if lower == "applications" { return "square.grid.2x2.fill" }
            return "folder.fill"
        case .volume:
            return "externaldrive.fill"
        case .archive:
            return "doc.zipper"
        case .application:
            return "app.dashed"
        case .package:
            return "shippingbox.fill"
        case .symlink, .alias:
            return "link.circle.fill"
        case .regularFile, .unknown:
            return symbolName(forExtension: item.fileExtension)
        }
    }

    public static func symbolName(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "swift", "rs", "go", "py", "js", "ts", "tsx", "jsx", "c", "cpp", "h", "hpp", "java", "kt", "rb", "php", "sh", "zsh":
            return "chevron.left.forwardslash.chevron.right"
        case "md", "markdown", "txt", "rtf":
            return "doc.text.fill"
        case "json", "yaml", "yml", "toml", "xml", "plist":
            return "curlybraces"
        case "html", "css", "scss":
            return "globe"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "tiff", "psd", "fig":
            return "photo.fill"
        case "mp4", "mov", "mkv", "avi", "webm":
            return "film.fill"
        case "mp3", "wav", "flac", "aac", "m4a":
            return "music.note"
        case "pdf":
            return "doc.richtext.fill"
        case "zip", "tar", "gz", "tgz", "7z", "rar", "xz", "bz2":
            return "doc.zipper"
        case "dmg", "pkg", "iso":
            return "opticaldiscdrive.fill"
        default:
            return "doc.fill"
        }
    }

    public static func nsSymbolColor(for item: FileItem) -> NSColor {
        switch item.kind {
        case .folder:
            return .systemBlue
        case .volume:
            return .systemGray
        case .archive:
            return FolioColors.nsArchiveBadge
        case .application:
            return .systemIndigo
        case .package:
            return .systemBrown
        case .symlink, .alias:
            return .systemTeal
        case .regularFile, .unknown:
            switch item.fileExtension.lowercased() {
            case "swift": return .systemOrange
            case "md", "markdown": return .systemBlue
            case "json", "yaml", "yml", "toml": return .systemTeal
            case "html", "css", "scss": return .systemCyan
            case "png", "jpg", "jpeg", "heic", "gif", "svg", "webp", "psd", "fig": return .systemPink
            case "mp4", "mov", "mkv", "avi", "webm": return .systemPurple
            case "mp3", "wav", "flac", "m4a", "aac": return .systemRed
            case "pdf": return .systemRed
            case "sh", "zsh", "py", "rs", "go", "ts", "js": return .systemGreen
            default: return FolioColors.nsTextSecondary
            }
        }
    }

    public static func nsPaletteColors(for item: FileItem) -> [NSColor] {
        let primary = nsSymbolColor(for: item)
        switch item.kind {
        case .folder:
            return [NSColor(srgbRed: 0.24, green: 0.64, blue: 0.99, alpha: 1.0), NSColor.systemBlue]
        case .archive:
            return [FolioColors.nsArchiveBadge, FolioColors.nsArchiveBadge.withAlphaComponent(0.62)]
        case .symlink, .alias:
            return [.white, .systemTeal]
        case .volume:
            return [.systemGray, .secondaryLabelColor]
        case .package:
            return [.systemBrown, .systemOrange]
        default:
            return [primary, primary.withAlphaComponent(0.58)]
        }
    }

    public static func symbolColor(for item: FileItem) -> Color {
        Color(nsColor: nsSymbolColor(for: item))
    }

    /// Renders a multi-tone palette/hierarchical SF Symbol `NSImage` for AppKit views (never flat gray wireframe).
    @MainActor
    public static func nsSymbolIcon(
        named symbol: String,
        paletteColors: [NSColor],
        size: CGFloat = 18,
        weight: NSFont.Weight = .medium
    ) -> NSImage {
        let sizeConfig = NSImage.SymbolConfiguration(pointSize: max(12, size - 2), weight: weight)
        let colorConfig: NSImage.SymbolConfiguration = paletteColors.count >= 2
            ? NSImage.SymbolConfiguration(paletteColors: paletteColors)
            : NSImage.SymbolConfiguration(hierarchicalColor: paletteColors.first ?? FolioColors.nsAccent)
        let combined = sizeConfig.applying(colorConfig)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: symbol)?
            .withSymbolConfiguration(combined)
            ?? NSImage(size: NSSize(width: size, height: size))
        image.isTemplate = false
        image.size = NSSize(width: size, height: size)
        return image
    }

    /// Returns a crisp `NSImage` for AppKit views: real macOS workspace icon for local paths,
    /// or rich palette-tinted hierarchical SF Symbol for virtual archive/remote items.
    @MainActor
    public static func nsIcon(for item: FileItem, size: CGFloat = 18) -> NSImage {
        if let localURL = item.uri.localFileURL, FileManager.default.fileExists(atPath: localURL.path) {
            let icon = NSWorkspace.shared.icon(forFile: localURL.path)
            icon.size = NSSize(width: size, height: size)
            return icon
        }
        return nsSymbolIcon(
            named: symbolName(for: item),
            paletteColors: nsPaletteColors(for: item),
            size: size,
            weight: .medium
        )
    }

    public static func symbolName(for scheme: FileScheme) -> String {
        switch scheme {
        case .file: return "folder.fill"
        case .archive: return "doc.zipper"
        case .sftp: return "server.rack"
        case .webdav: return "globe"
        case .s3: return "externaldrive.connected.to.line.below.fill"
        case .smb: return "network"
        }
    }
}

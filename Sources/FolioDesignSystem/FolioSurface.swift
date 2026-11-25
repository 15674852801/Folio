import SwiftUI
import AppKit
import FolioCore

// MARK: - Unified Spring Motion Presets

/// Shared spring animation presets for fluid, tactile macOS interactions across Folio.
public enum FolioMotion {
    /// Crisp interactive control transitions (segmented pill slide, tab switch, hover elevation).
    public static let snappySpring = Animation.spring(response: 0.25, dampingFraction: 0.82)
    /// Structural layout transitions (sidebar, inspector, dual-pane split, terminal drawer, command palette).
    public static let panelSpring = Animation.spring(response: 0.34, dampingFraction: 0.86)
    /// Tactile micro-feedback (button press scale, chevron rotation, badge pop).
    public static let microSpring = Animation.spring(response: 0.18, dampingFraction: 0.72)
    /// Subtle opacity crossfades.
    public static let smoothFade = Animation.easeOut(duration: 0.16)
}

// MARK: - Opaque Clean Window Chrome Backdrop & Safe Window Configurator

/// Pure opaque window chrome backdrop (#F4F5F8 light pearl, #16181E dark velvet).
/// Uses zero `NSVisualEffectView` or `CABackdropLayer` so macOS 26/27 WindowServer compositing stays 100% crisp.
public struct FolioWindowBackdrop: View {
    public init() {}

    public var body: some View {
        FolioColors.chromeTint
            .ignoresSafeArea()
    }
}

/// Safely configures the hosting `NSWindow` for full-size-content-view chrome with hidden titlebar
/// while preserving native window opacity and layer backing (`wantsLayer = true`).
public struct FolioWindowConfigurator: NSViewRepresentable {
    public var allowBackgroundDrag: Bool

    public init(allowBackgroundDrag: Bool = true) {
        self.allowBackgroundDrag = allowBackgroundDrag
    }

    public func makeNSView(context: Context) -> WindowConfiguratorView {
        let view = WindowConfiguratorView()
        view.wantsLayer = true
        view.allowBackgroundDrag = allowBackgroundDrag
        return view
    }

    public func updateNSView(_ nsView: WindowConfiguratorView, context: Context) {
        nsView.allowBackgroundDrag = allowBackgroundDrag
        nsView.applyWindowConfigurationIfNeeded()
    }

    public final class WindowConfiguratorView: NSView {
        var allowBackgroundDrag: Bool = true
        private weak var configuredWindow: NSWindow?

        public override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            self.wantsLayer = true
        }

        public required init?(coder: NSCoder) {
            super.init(coder: coder)
            self.wantsLayer = true
        }

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyWindowConfigurationIfNeeded()
        }

        func applyWindowConfigurationIfNeeded() {
            guard let window else { return }
            if configuredWindow !== window {
                configuredWindow = window
                if !window.styleMask.contains(.fullSizeContentView) {
                    window.styleMask.insert(.fullSizeContentView)
                }
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.titlebarSeparatorStyle = .none
            }
            if window.isMovableByWindowBackground != allowBackgroundDrag {
                window.isMovableByWindowBackground = allowBackgroundDrag
            }
        }
    }
}

/// Explicit layer-backed draggable blank area for unified titlebars (retained for compatibility).
public struct FolioWindowDragArea: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> DragAreaNSView {
        let view = DragAreaNSView()
        view.wantsLayer = true
        return view
    }

    public func updateNSView(_ nsView: DragAreaNSView, context: Context) {}

    public final class DragAreaNSView: NSView {
        public override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            self.wantsLayer = true
        }

        public required init?(coder: NSCoder) {
            super.init(coder: coder)
            self.wantsLayer = true
        }

        public override var mouseDownCanMoveWindow: Bool { true }

        public override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

// MARK: - Unified Pure-GPU Surface System (Zero SDFLayer / Zero CABackdropLayer)

public enum FolioSurfaceStyle: Sendable {
    case canvas
    case elevatedCanvas
    case sidebar
    case inspector
    case floatingBar
    case glassIsland
    case capsule
    case popoverPanel
    case terminal
}

/// Layer-backed `NSVisualEffectView` wrapper retained for compatibility (not used inside `FolioSurface`
/// or `FolioWindowBackdrop` to prevent macOS 26/27 Tahoe backdrop blanking).
public struct VisualEffectBackground: NSViewRepresentable {
    public let material: NSVisualEffectView.Material
    public let blendingMode: NSVisualEffectView.BlendingMode
    public let isEmphasized: Bool

    public init(
        material: NSVisualEffectView.Material = .sidebar,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        isEmphasized: Bool = false
    ) {
        self.material = material
        self.blendingMode = blendingMode
        self.isEmphasized = isEmphasized
    }

    public func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.wantsLayer = true
        view.material = material
        view.blendingMode = blendingMode
        view.isEmphasized = isEmphasized
        view.state = .followsWindowActiveState
        return view
    }

    public func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.isEmphasized = isEmphasized
    }
}

public extension View {
    /// Applies Folio's crisp pure-GPU layered surfaces (100% opaque fills + delicate specular borders
    /// + subtle elevation shadows; zero `.glassEffect` SDFLayers and zero `.ultraThinMaterial` CABackdropLayers).
    @ViewBuilder
    func folioSurface(
        _ style: FolioSurfaceStyle,
        cornerRadius: CGFloat = 12,
        isInteractive: Bool = false
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let capsule = Capsule(style: .continuous)
        switch style {
        case .canvas, .elevatedCanvas:
            self.background(FolioColors.canvas)
        case .sidebar:
            self.background(FolioColors.sidebarBackground)
        case .inspector:
            self.background(FolioColors.inspectorBackground)
        case .floatingBar:
            self
                .background(FolioColors.glassIslandFill, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [FolioColors.glassHighlight, FolioColors.borderSubtle],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.6
                    )
                )
                .shadow(color: .black.opacity(0.06), radius: 6, y: 1.5)
        case .glassIsland:
            if cornerRadius >= 100 {
                self
                    .background(FolioColors.glassIslandFill, in: capsule)
                    .overlay(
                        capsule.strokeBorder(FolioColors.borderSubtle, lineWidth: 0.6)
                    )
                    .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
            } else {
                self
                    .background(FolioColors.glassIslandFill, in: shape)
                    .overlay(
                        shape.strokeBorder(FolioColors.borderSubtle, lineWidth: 0.6)
                    )
                    .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
            }
        case .capsule:
            self
                .background(FolioColors.glassIslandFill, in: capsule)
                .overlay(
                    capsule.strokeBorder(FolioColors.borderSubtle, lineWidth: 0.6)
                )
                .shadow(color: .black.opacity(0.045), radius: 4, y: 1)
        case .popoverPanel:
            self
                .background(FolioColors.cardBackground, in: shape)
                .overlay(
                    shape.strokeBorder(FolioColors.borderStrong, lineWidth: 0.7)
                )
                .shadow(color: .black.opacity(0.18), radius: 22, y: 10)
        case .terminal:
            self.background(FolioColors.terminalBackground)
        }
    }

    /// Shorthand for wrapping grouped toolbar controls in a single crisp elevated island.
    @ViewBuilder
    func glassIsland(cornerRadius: CGFloat = 999, isInteractive: Bool = false) -> some View {
        self.folioSurface(.glassIsland, cornerRadius: cornerRadius, isInteractive: isInteractive)
    }
}

// MARK: - Lightweight Borderless Toolbar Icon Button Style & Glass Island Container

/// Refined, whisper-light toolbar button: borderless at rest, soft surface on hover,
/// delicate accent capsule when active, and crisp `0.94` spring press response.
public struct ToolbarIconButtonStyle: ButtonStyle {
    public var isActive: Bool
    public var horizontalPadding: CGFloat
    public var verticalPadding: CGFloat
    public var cornerRadius: CGFloat
    public var isCapsule: Bool

    public init(
        isActive: Bool = false,
        horizontalPadding: CGFloat = 7,
        verticalPadding: CGFloat = 5,
        cornerRadius: CGFloat = 7,
        isCapsule: Bool = true
    ) {
        self.isActive = isActive
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.cornerRadius = cornerRadius
        self.isCapsule = isCapsule
    }

    public func makeBody(configuration: Configuration) -> some View {
        ToolbarIconButtonBody(
            configuration: configuration,
            isActive: isActive,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            cornerRadius: cornerRadius,
            isCapsule: isCapsule
        )
    }
}

private struct ToolbarIconButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isActive: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let cornerRadius: CGFloat
    let isCapsule: Bool

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.system(size: 12.5, weight: isActive ? .semibold : .medium))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background {
                if isCapsule {
                    Capsule(style: .continuous)
                        .fill(backgroundColor)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(borderColor, lineWidth: 0.5)
                        )
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(backgroundColor)
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(borderColor, lineWidth: 0.5)
                        )
                }
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1.0 : 0.42)
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(FolioMotion.microSpring, value: configuration.isPressed)
            .animation(FolioMotion.microSpring, value: isHovering)
            .animation(FolioMotion.snappySpring, value: isActive)
            .onHover { isHovering = $0 }
    }

    private var foregroundColor: Color {
        if isActive { return FolioColors.accent }
        return isHovering ? FolioColors.textPrimary : FolioColors.textSecondary
    }

    private var backgroundColor: Color {
        if isActive {
            return isHovering ? FolioColors.accent.opacity(0.26) : FolioColors.accentSoft
        }
        return isHovering ? FolioColors.hover : Color.clear
    }

    private var borderColor: Color {
        if isActive { return FolioColors.accent.opacity(0.32) }
        return isHovering ? FolioColors.borderSubtle : Color.clear
    }
}

/// Grouped floating toolbar island for control clusters (one shared elevated surface, lightweight inner buttons).
public struct GlassIslandContainer<Content: View>: View {
    private let spacing: CGFloat
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private let cornerRadius: CGFloat
    private let content: () -> Content

    public init(
        spacing: CGFloat = 2,
        horizontalPadding: CGFloat = 4,
        verticalPadding: CGFloat = 3,
        cornerRadius: CGFloat = 999,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.spacing = spacing
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.cornerRadius = cornerRadius
        self.content = content
    }

    public var body: some View {
        HStack(spacing: spacing) {
            content()
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .glassIsland(cornerRadius: cornerRadius, isInteractive: false)
    }
}

// MARK: - Glass Capsule Button Style & Container (Refined Single-Layer)

public struct GlassCapsuleStyle: ButtonStyle {
    public var isActive: Bool
    public var horizontalPadding: CGFloat
    public var verticalPadding: CGFloat

    public init(
        isActive: Bool = false,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 5
    ) {
        self.isActive = isActive
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
    }

    public func makeBody(configuration: Configuration) -> some View {
        GlassCapsuleButtonBody(
            configuration: configuration,
            isActive: isActive,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding
        )
    }
}

private struct GlassCapsuleButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isActive: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .font(.system(size: 12, weight: isActive ? .semibold : .medium))
            .foregroundStyle(isActive ? FolioColors.accent : FolioColors.textPrimary)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background {
                if isActive {
                    Capsule(style: .continuous)
                        .fill(FolioColors.accentSoft)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(FolioColors.accent.opacity(0.26), lineWidth: 0.55)
                        )
                } else {
                    Capsule(style: .continuous)
                        .fill(isHovering ? FolioColors.hover : FolioColors.glassIslandFill)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.55)
                        )
                }
            }
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .animation(FolioMotion.microSpring, value: configuration.isPressed)
            .animation(FolioMotion.microSpring, value: isHovering)
            .onHover { isHovering = $0 }
    }
}

/// Reusable floating capsule container for toolbar clusters, breadcrumbs, or status pills.
public struct GlassCapsuleContainer<Content: View>: View {
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private let content: () -> Content

    public init(
        horizontalPadding: CGFloat = 6,
        verticalPadding: CGFloat = 3,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.content = content
    }

    public var body: some View {
        HStack(spacing: 3) {
            content()
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .folioSurface(.glassIsland, cornerRadius: 999, isInteractive: false)
    }
}

// MARK: - Reusable Semantic Badges & Dots

/// Compact overlapping macOS Finder color tag dots.
public struct FolioTagDotsView: View {
    public let tags: [TagColor]
    public let size: CGFloat

    public init(tags: [TagColor], size: CGFloat = 7) {
        self.tags = tags
        self.size = size
    }

    public var body: some View {
        if !tags.isEmpty {
            HStack(spacing: -2) {
                ForEach(tags.prefix(3)) { tag in
                    Circle()
                        .fill(FolioColors.tagColor(tag))
                        .frame(width: size, height: size)
                        .overlay(
                            Circle()
                                .strokeBorder(FolioColors.canvas.opacity(0.85), lineWidth: 0.8)
                        )
                }
            }
        }
    }
}

/// Interactive single-row color tag dot picker for Inspector and Context Menu popovers.
public struct FolioTagPickerStrip: View {
    public let selectedTags: Set<TagColor>
    public let onToggle: (TagColor) -> Void

    public init(selectedTags: [TagColor], onToggle: @escaping (TagColor) -> Void) {
        self.selectedTags = Set(selectedTags)
        self.onToggle = onToggle
    }

    public var body: some View {
        HStack(spacing: 8) {
            ForEach(TagColor.allCases) { tag in
                TagDotButton(
                    tag: tag,
                    isSelected: selectedTags.contains(tag),
                    action: { onToggle(tag) }
                )
            }
        }
    }
}

private struct TagDotButton: View {
    let tag: TagColor
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(FolioColors.tagColor(tag))
                    .frame(width: 14, height: 14)
                if isSelected {
                    Circle()
                        .strokeBorder(Color.white, lineWidth: 1.5)
                        .frame(width: 10, height: 10)
                }
            }
            .padding(2)
            .background(
                Circle()
                    .strokeBorder(
                        isSelected ? FolioColors.tagColor(tag).opacity(0.65) : Color.clear,
                        lineWidth: 1.5
                    )
            )
            .scaleEffect(isHovering ? 1.15 : 1.0)
            .animation(FolioMotion.microSpring, value: isHovering)
            .animation(FolioMotion.microSpring, value: isSelected)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(tag.localizedName)
    }
}

/// Pill badge displaying a file's Git status (`M`, `A`, `?`, etc.).
public struct FolioGitBadge: View {
    public let status: GitFileStatus

    public init(status: GitFileStatus) {
        self.status = status
    }

    public var body: some View {
        if status != .clean && !status.shortCode.isEmpty {
            Text(status.shortCode)
                .font(FolioTypography.badge)
                .foregroundStyle(FolioColors.gitColor(for: status))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    Capsule(style: .continuous)
                        .fill(FolioColors.gitColor(for: status).opacity(0.14))
                )
                .help(status.localizedLabel)
        }
    }
}

/// Colored pill badge identifying virtual archive or remote protocol paths (`ZIP`, `SFTP`, `WebDAV`, `S3`, `SMB`).
public struct FolioVFSBadge: View {
    public let scheme: FileScheme

    public init(scheme: FileScheme) {
        self.scheme = scheme
    }

    private var tint: Color {
        switch scheme {
        case .archive: return FolioColors.archiveBadge
        case .sftp, .webdav, .s3, .smb: return FolioColors.remoteBadge
        case .file: return FolioColors.accent
        }
    }

    public var body: some View {
        if let title = scheme.displayBadge {
            HStack(spacing: 3) {
                Image(systemName: FolioIcons.symbolName(for: scheme))
                    .font(.system(size: 9.5, weight: .semibold))
                Text(title)
                    .font(FolioTypography.badge)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.14))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(tint.opacity(0.28), lineWidth: 0.5)
            )
        }
    }
}

/// Small subtle iCloud sync state indicator.
public struct FolioICloudBadge: View {
    public let status: ICloudStatus

    public init(status: ICloudStatus) {
        self.status = status
    }

    public var body: some View {
        switch status {
        case .notApplicable, .current:
            EmptyView()
        case .notDownloaded:
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 11))
                .foregroundStyle(FolioColors.textSecondary)
                .help(status.localizedLabel)
        case .downloading:
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 11))
                .foregroundStyle(FolioColors.accent)
                .help(status.localizedLabel)
        case .uploading:
            Image(systemName: "icloud.and.arrow.up")
                .font(.system(size: 11))
                .foregroundStyle(FolioColors.accent)
                .help(status.localizedLabel)
        case .error:
            Image(systemName: "exclamationmark.icloud")
                .font(.system(size: 11))
                .foregroundStyle(FolioColors.gitDeleted)
                .help(status.localizedLabel)
        }
    }
}

/// Active-pane 2pt soft accent top glow bar for dual-pane clarity.
public struct FolioPaneFocusBar: View {
    public let isActive: Bool

    public init(isActive: Bool) {
        self.isActive = isActive
    }

    public var body: some View {
        Rectangle()
            .fill(
                LinearGradient(
                    colors: isActive
                        ? [.clear, FolioColors.accent.opacity(0.85), FolioColors.accent.opacity(0.85), .clear]
                        : [.clear, .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(height: 2)
            .animation(FolioMotion.snappySpring, value: isActive)
    }
}

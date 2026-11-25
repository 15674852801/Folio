import AppKit
import QuartzCore
import FolioDesignSystem

/// Custom `NSTableRowView` for `HierarchicalListView` that renders:
/// - Crisp Windows-style 1px vertical & branch (`├─` / `└─`) tree guide lines
/// - Subtle accent highlighting of branch lines on hover or selection
/// - Folio's refined 8pt continuous rounded-capsule selection with 0.5pt top inner specular glow
/// - Smooth GPU-faded hover capsule layer
/// - Ghost cut visual feedback (50% content opacity + 1px dashed accent outline)
/// - Drop target folder highlight ring
@MainActor
public final class TreeGuideRowView: NSTableRowView {
    public var showTreeGuides: Bool = true {
        didSet { if oldValue != showTreeGuides { needsDisplay = true } }
    }

    /// For each ancestor depth `0 ..< (depth - 1)`, `true` indicates more siblings follow below.
    public var ancestorContinuationFlags: [Bool] = [] {
        didSet { if oldValue != ancestorContinuationFlags { needsDisplay = true } }
    }

    /// Logical tree nesting depth (`0` for root rows, `>= 1` for expanded descendants).
    public var depth: Int = 0 {
        didSet { if oldValue != depth { needsDisplay = true } }
    }

    /// `true` when this node is the last sibling under its parent (draws `└─` instead of `├─`).
    public var isLastChild: Bool = false {
        didSet { if oldValue != isLastChild { needsDisplay = true } }
    }

    public var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                updateHoverLayer(animated: true)
                needsDisplay = true
            }
        }
    }

    public var isPaneActive: Bool = true {
        didSet { if oldValue != isPaneActive { needsDisplay = true } }
    }

    public var isCutGhost: Bool = false {
        didSet {
            if oldValue != isCutGhost {
                applyGhostAlpha()
                needsDisplay = true
            }
        }
    }

    public var isGroupHeaderRow: Bool = false {
        didSet {
            if oldValue != isGroupHeaderRow {
                updateHoverLayer(animated: false)
                needsDisplay = true
            }
        }
    }

    public var isDropTargetHighlighted: Bool = false {
        didSet {
            if oldValue != isDropTargetHighlighted {
                updateHoverLayer(animated: false)
                needsDisplay = true
            }
        }
    }

    public var densityMetrics: DensityMetrics = .standard {
        didSet {
            if oldValue != densityMetrics {
                layoutHoverLayer()
                needsDisplay = true
            }
        }
    }

    /// Horizontal origin matching the Name column's leading content inset.
    public var guideOriginX: CGFloat {
        densityMetrics.rowHorizontalInset + 8
    }

    private var effectiveCornerRadius: CGFloat {
        min(max(densityMetrics.rowCornerRadius + 1, 7), 8)
    }

    private let hoverCapsuleLayer: CALayer = {
        let layer = CALayer()
        layer.cornerCurve = .continuous
        layer.opacity = 0
        layer.zPosition = -10
        return layer
    }()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(hoverCapsuleLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Disable AppKit's opaque blue selection inversion so Folio's translucent rounded capsule shines.
    public override var isEmphasized: Bool {
        get { false }
        set {}
    }

    public override var isSelected: Bool {
        didSet {
            updateHoverLayer(animated: false)
            needsDisplay = true
        }
    }

    public override func layout() {
        super.layout()
        layoutHoverLayer()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshDynamicLayerColors()
        needsDisplay = true
    }

    public override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        subview.alphaValue = isCutGhost ? 0.48 : 1.0
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        showTreeGuides = true
        ancestorContinuationFlags = []
        depth = 0
        isLastChild = false
        isHovered = false
        isPaneActive = true
        isCutGhost = false
        isGroupHeaderRow = false
        isDropTargetHighlighted = false
        updateHoverLayer(animated: false)
        applyGhostAlpha()
    }

    private func applyGhostAlpha() {
        let targetAlpha: CGFloat = isCutGhost ? 0.48 : 1.0
        for subview in subviews {
            subview.alphaValue = targetAlpha
        }
    }

    private var capsuleRect: NSRect {
        let insetX = densityMetrics.rowHorizontalInset
        return bounds.insetBy(dx: insetX, dy: 1.0)
    }

    private func layoutHoverLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverCapsuleLayer.frame = capsuleRect
        hoverCapsuleLayer.cornerRadius = effectiveCornerRadius
        refreshDynamicLayerColors()
        CATransaction.commit()
    }

    private func refreshDynamicLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hoverCapsuleLayer.backgroundColor = FolioColors.nsHover.cgColor
        }
    }

    private func updateHoverLayer(animated: Bool) {
        let shouldShow = isHovered && !isSelected && !isGroupHeaderRow && !isDropTargetHighlighted
        let targetOpacity: Float = shouldShow ? 1.0 : 0.0
        guard hoverCapsuleLayer.opacity != targetOpacity else { return }

        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(shouldShow ? 0.11 : 0.16)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        refreshDynamicLayerColors()
        hoverCapsuleLayer.opacity = targetOpacity
        CATransaction.commit()
    }

    public override func drawBackground(in dirtyRect: NSRect) {
        guard !isGroupHeaderRow else { return }

        if isDropTargetHighlighted {
            let rect = capsuleRect
            let radius = effectiveCornerRadius
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            FolioColors.nsAccentSoft.setFill()
            path.fill()
            FolioColors.nsAccent.withAlphaComponent(0.78).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    public override func drawSelection(in dirtyRect: NSRect) {
        guard !isGroupHeaderRow, selectionHighlightStyle != .none else { return }
        let rect = capsuleRect
        let radius = effectiveCornerRadius
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        if isPaneActive {
            FolioColors.nsSelectedActive.setFill()
            path.fill()

            // Crisp 0.5pt subtle specular top highlight catching light along the upper capsule edge
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                path.addClip()
                let topY = rect.minY + 0.75
                ctx.setStrokeColor(FolioColors.nsSelectedTopHighlight.cgColor)
                ctx.setLineWidth(0.5)
                ctx.move(to: CGPoint(x: rect.minX + radius * 0.45, y: topY))
                ctx.addLine(to: CGPoint(x: rect.maxX - radius * 0.45, y: topY))
                ctx.strokePath()
                ctx.restoreGState()
            }

            // Crisp 1.0pt accent capsule border
            let borderPath = NSBezierPath(
                roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: max(1, radius - 0.5),
                yRadius: max(1, radius - 0.5)
            )
            FolioColors.nsSelectedActiveBorder.setStroke()
            borderPath.lineWidth = 1.0
            borderPath.stroke()

            // Bold 3pt solid Accent focus bar inset on the leading edge of the selected capsule
            let barRect = NSRect(
                x: rect.minX + 3,
                y: rect.minY + 5,
                width: 3,
                height: max(8, rect.height - 10)
            )
            let barPath = NSBezierPath(roundedRect: barRect, xRadius: 1.5, yRadius: 1.5)
            FolioColors.nsAccent.setFill()
            barPath.fill()
        } else {
            FolioColors.nsSelectedInactive.setFill()
            path.fill()

            let borderPath = NSBezierPath(
                roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                xRadius: max(1, radius - 0.5),
                yRadius: max(1, radius - 0.5)
            )
            FolioColors.nsBorderStrong.setStroke()
            borderPath.lineWidth = 0.75
            borderPath.stroke()
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // Ghost cut dashed accent outline
        if isCutGhost && !isGroupHeaderRow {
            let rect = capsuleRect.insetBy(dx: 0.5, dy: 0.5)
            let radius = max(1, effectiveCornerRadius - 0.5)
            let dashed = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            let pattern: [CGFloat] = [4.0, 3.0]
            dashed.setLineDash(pattern, count: pattern.count, phase: 0)
            dashed.lineWidth = 1.0
            FolioColors.nsAccent.withAlphaComponent(0.72).setStroke()
            dashed.stroke()
        }

        // Windows-style 1px hierarchical tree guide lines
        if showTreeGuides && depth > 0 && !isGroupHeaderRow {
            drawTreeGuides()
        }
    }

    private func drawTreeGuides() {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let step = densityMetrics.treeIndentPerLevel
        let originX = guideOriginX
        let rowHeight = bounds.height
        let midY = floor(bounds.midY) + 0.5

        ctx.setLineWidth(1.0)
        ctx.setShouldAntialias(false)

        let normalColor = FolioColors.nsTreeGuide.cgColor
        let highlightedColor = FolioColors.nsTreeGuideHighlighted.cgColor

        // 1. Ancestor vertical continuation rails
        if !ancestorContinuationFlags.isEmpty {
            ctx.setStrokeColor(normalColor)
            for (level, hasContinuation) in ancestorContinuationFlags.enumerated() where hasContinuation {
                let x = floor(originX + CGFloat(level) * step + step * 0.45) + 0.5
                ctx.move(to: CGPoint(x: x, y: 0))
                ctx.addLine(to: CGPoint(x: x, y: rowHeight))
            }
            ctx.strokePath()
        }

        // 2. Own branch (`├─` or `└─`), softly highlighted in accent color when hovered or selected
        let branchLevel = depth - 1
        let branchX = floor(originX + CGFloat(branchLevel) * step + step * 0.45) + 0.5
        let armEndX = floor(originX + CGFloat(branchLevel + 1) * step) - 1.0

        let branchColor = (isHovered || isSelected) ? highlightedColor : normalColor
        ctx.setStrokeColor(branchColor)

        // Vertical stem (full height for ├─, top-to-midY for └─)
        ctx.move(to: CGPoint(x: branchX, y: 0))
        ctx.addLine(to: CGPoint(x: branchX, y: isLastChild ? midY : rowHeight))

        // Horizontal connector arm
        ctx.move(to: CGPoint(x: branchX, y: midY))
        ctx.addLine(to: CGPoint(x: max(branchX + 4, armEndX), y: midY))

        ctx.strokePath()
    }
}

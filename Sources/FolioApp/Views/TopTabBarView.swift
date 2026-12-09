import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

// MARK: - Top Tab Bar View

/// Redesigned overflow-aware Top Tab Bar for Folio's 46pt unified top chrome:
/// - Smooth horizontally scrollable tab strip (`ScrollPosition` + `.onScrollGeometryChange` + `.folioScrollEdgeSafe()`)
/// - Persistent slim bottom horizontal scrollbar when overflowing (completely hidden when fitting),
///   hover-thickening 3.5pt -> 5pt, draggable thumb + clickable track, backed by AppKit `mouseDownCanMoveWindow = false`
/// - Soft leading/trailing overflow edge fade masks strictly on offscreen side(s)
/// - Right-pinned `+` (New Tab) and `⌄` (All Tabs Popover with search & batch close) outside the `ScrollView`
/// - Physical-direction-aware mouse wheel horizontal scroll, trackpad swipe support, and middle-click close
/// - Automatic active-tab scroll-into-view on launch, tab switch, new tab, close fallback, reopen, and resize
public struct TopTabBarView: View {
    @Bindable public var workspace: WorkspaceViewModel

    @Namespace private var tabNamespace

    @State private var scrollPosition = ScrollPosition(x: 0)
    @State private var scrollMetrics = TabScrollMetrics.zero
    @State private var tabFrames: [UUID: TabHorizontalSpan] = [:]
    @State private var showTabsPopover = false

    @State private var isDraggingScrollbar = false
    @State private var dragPreviewOffsetX: CGFloat?

    @State private var needsScrollToActiveTab = true
    @State private var hasCompletedInitialScroll = false

    @State private var eventBridge = TabStripEventBridge()

    private static let contentCoordinateSpace = "folioTopTabStripContentSpace"

    public init(workspace: WorkspaceViewModel) {
        self.workspace = workspace
    }

    private var displayedOffsetX: CGFloat {
        dragPreviewOffsetX ?? scrollMetrics.offsetX
    }

    private var isOverflowing: Bool {
        scrollMetrics.isOverflowing
    }

    private var fadeLeading: Bool {
        isOverflowing && displayedOffsetX > 1
    }

    private var fadeTrailing: Bool {
        isOverflowing && displayedOffsetX < scrollMetrics.maxOffset - 1
    }

    public var body: some View {
        HStack(spacing: 4) {
            scrollableTabArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            rightPinnedControls
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            syncBridgeCallbacks()
            eventBridge.install()
            requestScrollToActiveTab(animated: false)
            // Retry on next runloop ticks so initial layout frames and ScrollGeometry are populated
            DispatchQueue.main.async {
                performPendingActiveTabScrollIfReady(animated: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                ensureActiveTabVisibleIfNeeded(animated: false)
            }
        }
        .onDisappear {
            eventBridge.uninstall()
        }
        .onChange(of: workspace.activeTabID) { _, _ in
            requestScrollToActiveTab(animated: hasCompletedInitialScroll)
        }
        .onChange(of: workspace.tabs.count) { _, _ in
            requestScrollToActiveTab(animated: hasCompletedInitialScroll)
            DispatchQueue.main.async {
                clampScrollOffsetIfNeeded(animated: false)
                performPendingActiveTabScrollIfReady(animated: hasCompletedInitialScroll)
            }
        }
    }

    // MARK: - Scrollable Tab Strip + Persistent Slim Bottom Scrollbar

    private var scrollableTabArea: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(workspace.tabs) { tab in
                        TopTabChip(
                            tab: tab,
                            isActive: tab.id == workspace.activeTabID,
                            canClose: workspace.tabs.count > 1,
                            canCloseToRight: workspace.canCloseTabsToRight(of: tab.id),
                            canCloseAll: workspace.canCloseAllTabs,
                            namespace: tabNamespace,
                            onSelect: {
                                withAnimation(FolioMotion.snappySpring) {
                                    workspace.switchToTab(id: tab.id)
                                }
                            },
                            onClose: {
                                withAnimation(FolioMotion.snappySpring) {
                                    workspace.closeTab(id: tab.id)
                                }
                            },
                            onCloseOthers: {
                                withAnimation(FolioMotion.snappySpring) {
                                    workspace.closeOtherTabs(keeping: tab.id)
                                }
                            },
                            onCloseToRight: {
                                withAnimation(FolioMotion.snappySpring) {
                                    workspace.closeTabsToRight(of: tab.id)
                                }
                            },
                            onCloseAll: {
                                withAnimation(FolioMotion.snappySpring) {
                                    workspace.closeAllTabs()
                                }
                            }
                        )
                        .background(
                            GeometryReader { geo in
                                let frame = geo.frame(in: .named(Self.contentCoordinateSpace))
                                Color.clear.preference(
                                    key: TabFramesPreferenceKey.self,
                                    value: [tab.id: TabHorizontalSpan(minX: frame.minX, maxX: frame.maxX)]
                                )
                            }
                        )
                    }
                }
                .padding(.horizontal, 2)
                .frame(height: isOverflowing ? 35 : 46, alignment: .center)
                .coordinateSpace(name: Self.contentCoordinateSpace)
            }
            .scrollPosition($scrollPosition)
            .folioScrollEdgeSafe()
            .onScrollGeometryChange(for: TabScrollMetrics.self) { geo in
                let offset = max(0, geo.contentOffset.x + geo.contentInsets.leading)
                let viewport = max(0, geo.containerSize.width)
                let content = max(0, geo.contentSize.width)
                return TabScrollMetrics(offsetX: offset, contentWidth: content, viewportWidth: viewport)
            } action: { oldMetrics, newMetrics in
                handleScrollMetricsChange(from: oldMetrics, to: newMetrics)
            }
            .onPreferenceChange(TabFramesPreferenceKey.self) { frames in
                tabFrames = frames
                eventBridge.tabFrames = frames
                if needsScrollToActiveTab {
                    performPendingActiveTabScrollIfReady(animated: hasCompletedInitialScroll)
                }
            }
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(
                        colors: [fadeLeading ? .clear : .black, .black],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 16)

                    Rectangle()
                        .fill(Color.black)

                    LinearGradient(
                        colors: [.black, fadeTrailing ? .clear : .black],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 16)
                }
            }
            .animation(.easeOut(duration: 0.14), value: fadeLeading)
            .animation(.easeOut(duration: 0.14), value: fadeTrailing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: isOverflowing ? 35 : 46)
            .background(
                PassiveAnchorRepresentable { view in
                    eventBridge.chipsAnchorView = view
                }
            )

            if isOverflowing {
                TabHorizontalScrollbar(
                    offsetX: scrollMetrics.offsetX,
                    contentWidth: scrollMetrics.contentWidth,
                    viewportWidth: scrollMetrics.viewportWidth,
                    isDragging: $isDraggingScrollbar,
                    dragPreviewOffsetX: $dragPreviewOffsetX,
                    onDragScroll: { nextOffset in
                        eventBridge.resetWheelAccumulator()
                        applyScrollOffset(nextOffset, animated: false)
                    },
                    onTrackJump: { targetOffset in
                        eventBridge.resetWheelAccumulator()
                        applyScrollOffset(targetOffset, animated: true, duration: 0.16)
                    }
                )
            }
        }
        .background(
            PassiveAnchorRepresentable { view in
                eventBridge.scrollAreaAnchorView = view
            }
        )
    }

    // MARK: - Right-Pinned Fixed Controls (+ and All Tabs ⌄)

    private var rightPinnedControls: some View {
        HStack(spacing: 2) {
            // Subtle divider shown when tabs overflow; constant width prevents layout jitter
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(width: 1, height: 16)
                .padding(.horizontal, 2)
                .opacity(isOverflowing ? 1 : 0)
                .animation(.easeOut(duration: 0.14), value: isOverflowing)

            Button {
                withAnimation(FolioMotion.snappySpring) {
                    workspace.openNewTab()
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 3, verticalPadding: 2))
            .help("新建标签页 (⌘T)")

            Button {
                showTabsPopover.toggle()
            } label: {
                HStack(spacing: 3) {
                    if workspace.tabs.count >= 4 {
                        Text("\(workspace.tabs.count)")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .frame(minWidth: 22, minHeight: 22)
                .padding(.horizontal, workspace.tabs.count >= 4 ? 3 : 0)
            }
            .buttonStyle(ToolbarIconButtonStyle(isActive: showTabsPopover, horizontalPadding: 4, verticalPadding: 2))
            .help("全部标签页（共 \(workspace.tabs.count) 个）")
            .popover(isPresented: $showTabsPopover, arrowEdge: .bottom) {
                TabOverviewPopover(
                    workspace: workspace,
                    onDismiss: {
                        showTabsPopover = false
                    }
                )
            }
        }
    }

    // MARK: - Scroll Geometry & Auto-Scroll Engine

    private func handleScrollMetricsChange(from oldMetrics: TabScrollMetrics, to newMetrics: TabScrollMetrics) {
        scrollMetrics = newMetrics
        eventBridge.scrollMetrics = newMetrics
        if !isDraggingScrollbar {
            eventBridge.liveOffsetX = newMetrics.offsetX
        }

        let viewportChanged = abs(newMetrics.viewportWidth - oldMetrics.viewportWidth) > 0.5
        let contentShrank = newMetrics.contentWidth < oldMetrics.contentWidth - 0.5

        if (viewportChanged || contentShrank) && !isDraggingScrollbar {
            clampScrollOffsetIfNeeded(animated: false)
        }

        if viewportChanged {
            needsScrollToActiveTab = true
        }

        if needsScrollToActiveTab {
            performPendingActiveTabScrollIfReady(animated: hasCompletedInitialScroll && !viewportChanged)
        }
    }

    private func requestScrollToActiveTab(animated: Bool) {
        needsScrollToActiveTab = true
        eventBridge.resetWheelAccumulator()
        performPendingActiveTabScrollIfReady(animated: animated)
    }

    private func performPendingActiveTabScrollIfReady(animated: Bool) {
        guard needsScrollToActiveTab else { return }
        guard scrollMetrics.viewportWidth > 1 else { return }
        guard let span = tabFrames[workspace.activeTabID] else { return }

        let maxMeasuredTabX = tabFrames.values.map(\.maxX).max() ?? span.maxX
        let contentReady = scrollMetrics.contentWidth >= span.maxX - 2
        let effectiveContentWidth = max(scrollMetrics.contentWidth, maxMeasuredTabX + 2)
        let effectiveMaxOffset = max(0, effectiveContentWidth - scrollMetrics.viewportWidth)

        if effectiveMaxOffset <= 0.5 {
            if scrollMetrics.offsetX > 0.5 {
                applyScrollOffset(0, animated: animated)
            }
            if contentReady {
                needsScrollToActiveTab = false
                hasCompletedInitialScroll = true
            }
            return
        }

        let currentOffset = scrollMetrics.offsetX
        let viewportWidth = scrollMetrics.viewportWidth
        let edgePadding: CGFloat = 16

        let targetOffset: CGFloat?
        if span.minX - edgePadding < currentOffset {
            targetOffset = max(0, span.minX - edgePadding)
        } else if span.maxX + edgePadding > currentOffset + viewportWidth {
            targetOffset = min(effectiveMaxOffset, span.maxX + edgePadding - viewportWidth)
        } else {
            targetOffset = nil
        }

        if let targetOffset {
            applyScrollOffset(targetOffset, animated: animated, maxAllowedOffset: effectiveMaxOffset)
        }

        if contentReady {
            needsScrollToActiveTab = false
            hasCompletedInitialScroll = true
        }
    }

    private func ensureActiveTabVisibleIfNeeded(animated: Bool) {
        guard scrollMetrics.viewportWidth > 1,
              let span = tabFrames[workspace.activeTabID] else {
            return
        }
        let visibleStart = scrollMetrics.offsetX
        let visibleEnd = scrollMetrics.offsetX + scrollMetrics.viewportWidth
        if span.minX < visibleStart + 2 || span.maxX > visibleEnd - 2 {
            needsScrollToActiveTab = true
            performPendingActiveTabScrollIfReady(animated: animated)
        }
    }

    private func clampScrollOffsetIfNeeded(animated: Bool) {
        guard scrollMetrics.viewportWidth > 1 else { return }
        let maxOffset = scrollMetrics.maxOffset
        if scrollMetrics.offsetX > maxOffset + 0.5 {
            applyScrollOffset(maxOffset, animated: animated)
        }
    }

    private func applyScrollOffset(
        _ offset: CGFloat,
        animated: Bool,
        duration: Double = 0.20,
        maxAllowedOffset: CGFloat? = nil
    ) {
        let upperBound = max(0, maxAllowedOffset ?? scrollMetrics.maxOffset)
        let clamped = min(max(0, offset), upperBound)
        eventBridge.liveOffsetX = clamped
        if animated {
            withAnimation(.easeOut(duration: duration)) {
                scrollPosition.scrollTo(x: clamped)
            }
        } else {
            scrollPosition.scrollTo(x: clamped)
        }
    }

    // MARK: - Event Bridge Wiring (Mouse Wheel + Middle-Click)

    private func syncBridgeCallbacks() {
        eventBridge.scrollMetrics = scrollMetrics
        eventBridge.tabFrames = tabFrames
        eventBridge.onApplyScroll = { nextOffset, animated, duration in
            needsScrollToActiveTab = false
            applyScrollOffset(nextOffset, animated: animated, duration: duration)
        }
        eventBridge.onMiddleCloseTab = { tabID in
            guard workspace.tabs.count > 1 else { return }
            withAnimation(FolioMotion.snappySpring) {
                workspace.closeTab(id: tabID)
            }
        }
    }
}

// MARK: - Tab Geometry Models

private struct TabScrollMetrics: Equatable, Sendable {
    let offsetX: CGFloat
    let contentWidth: CGFloat
    let viewportWidth: CGFloat

    static let zero = TabScrollMetrics(offsetX: 0, contentWidth: 0, viewportWidth: 0)

    var maxOffset: CGFloat {
        max(0, contentWidth - viewportWidth)
    }

    var isOverflowing: Bool {
        contentWidth > viewportWidth + 1 && viewportWidth > 1
    }
}

private struct TabHorizontalSpan: Equatable, Sendable {
    let minX: CGFloat
    let maxX: CGFloat
}

private struct TabFramesPreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: TabHorizontalSpan] = [:]

    static func reduce(value: inout [UUID: TabHorizontalSpan], nextValue: () -> [UUID: TabHorizontalSpan]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct TabScrollbarGeometry: Sendable {
    let trackWidth: CGFloat
    let contentWidth: CGFloat
    let viewportWidth: CGFloat
    let offsetX: CGFloat
    let minThumbWidth: CGFloat = 28

    var maxOffset: CGFloat {
        max(0, contentWidth - viewportWidth)
    }

    var isOverflowing: Bool {
        contentWidth > viewportWidth + 1 && trackWidth > 1 && viewportWidth > 1
    }

    var thumbWidth: CGFloat {
        guard isOverflowing else { return 0 }
        let ratio = min(1, max(0, viewportWidth / contentWidth))
        return min(trackWidth, max(minThumbWidth, trackWidth * ratio))
    }

    var scrollableTrackWidth: CGFloat {
        max(0, trackWidth - thumbWidth)
    }

    var thumbOriginX: CGFloat {
        guard isOverflowing, maxOffset > 0 else { return 0 }
        let progress = min(1, max(0, offsetX / maxOffset))
        return scrollableTrackWidth * progress
    }

    func offsetForThumbCenter(at pointerXInTrack: CGFloat) -> CGFloat {
        guard isOverflowing, scrollableTrackWidth > 0, maxOffset > 0 else { return 0 }
        let desiredOrigin = pointerXInTrack - thumbWidth * 0.5
        let progress = min(1, max(0, desiredOrigin / scrollableTrackWidth))
        return progress * maxOffset
    }

    func offsetForDrag(startOffsetX: CGFloat, pointerDeltaX: CGFloat) -> CGFloat {
        guard isOverflowing, scrollableTrackWidth > 0, maxOffset > 0 else { return 0 }
        let deltaOffset = (pointerDeltaX / scrollableTrackWidth) * maxOffset
        return min(max(0, startOffsetX + deltaOffset), maxOffset)
    }
}

// MARK: - Refined Interactive Top Tab Chip

private struct TopTabChip: View {
    let tab: BrowserTab
    let isActive: Bool
    let canClose: Bool
    let canCloseToRight: Bool
    let canCloseAll: Bool
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onClose: () -> Void
    let onCloseOthers: () -> Void
    let onCloseToRight: () -> Void
    let onCloseAll: () -> Void

    @State private var isHovering = false
    @State private var isCloseHovering = false

    var body: some View {
        HStack(spacing: 5) {
            if tab.activePane.currentURI.isArchive {
                Image(systemName: "doc.zipper")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(FolioColors.archiveBadge)
            } else if tab.activePane.currentURI.isRemote {
                Image(systemName: FolioIcons.symbolName(for: tab.activePane.currentURI.scheme))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(FolioColors.remoteBadge)
            } else {
                Image(systemName: "folder.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(isActive ? FolioColors.accent : FolioColors.textTertiary)
            }

            Text(tab.title)
                .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? FolioColors.textPrimary : (isHovering ? FolioColors.textPrimary : FolioColors.textSecondary))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 136)

            if canClose {
                let showClose = isHovering || isActive
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(isCloseHovering ? FolioColors.textPrimary : FolioColors.textTertiary)
                        .frame(width: 15, height: 15)
                        .background(
                            Circle()
                                .fill(isCloseHovering ? FolioColors.hover : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .opacity(showClose ? 1 : 0)
                .scaleEffect(showClose ? 1 : 0.75)
                .animation(FolioMotion.microSpring, value: showClose)
                .onHover { isCloseHovering = $0 }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
            if isActive {
                Capsule(style: .continuous)
                    .fill(FolioColors.glassIslandFill)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.9)
                    )
                    .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
                    .matchedGeometryEffect(id: "activeTabPill", in: namespace)
            } else if isHovering {
                Capsule(style: .continuous)
                    .fill(FolioColors.hover)
            }
        }
        .contentShape(Capsule())
        .animation(FolioMotion.microSpring, value: isHovering)
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onSelect)
        .help(tab.activePane.currentURI.displayPath)
        .contextMenu {
            Button("关闭标签页") {
                onClose()
            }
            .disabled(!canClose)

            Button("关闭其他标签页") {
                onCloseOthers()
            }
            .disabled(!canClose)

            Button("关闭右侧标签页") {
                onCloseToRight()
            }
            .disabled(!canCloseToRight)

            Divider()

            Button("关闭全部标签页") {
                onCloseAll()
            }
            .disabled(!canCloseAll)
        }
    }
}

// MARK: - Persistent Slim Bottom Horizontal Scrollbar (AppKit Non-Window-Dragging Surface)

private struct TabHorizontalScrollbar: View {
    let offsetX: CGFloat
    let contentWidth: CGFloat
    let viewportWidth: CGFloat
    @Binding var isDragging: Bool
    @Binding var dragPreviewOffsetX: CGFloat?
    let onDragScroll: (CGFloat) -> Void
    let onTrackJump: (CGFloat) -> Void

    @State private var isHovering = false

    private let horizontalInset: CGFloat = 4

    var body: some View {
        let isEmphasized = isHovering || isDragging
        let barHeight: CGFloat = isEmphasized ? 5.0 : 3.5

        GeometryReader { geo in
            let trackWidth = max(0, geo.size.width - horizontalInset * 2)
            let effectiveOffset = dragPreviewOffsetX ?? offsetX
            let geom = TabScrollbarGeometry(
                trackWidth: trackWidth,
                contentWidth: contentWidth,
                viewportWidth: viewportWidth,
                offsetX: effectiveOffset
            )

            ZStack(alignment: .leading) {
                // Visual slim rail + capsule thumb (pure GPU fills, non-hit-testing)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(isEmphasized ? FolioColors.borderStrong.opacity(0.75) : FolioColors.borderSubtle.opacity(0.65))
                        .frame(width: trackWidth, height: barHeight)

                    if geom.thumbWidth > 0 {
                        Capsule(style: .continuous)
                            .fill(thumbColor)
                            .frame(width: geom.thumbWidth, height: barHeight)
                            .offset(x: geom.thumbOriginX)
                    }
                }
                .padding(.horizontal, horizontalInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.bottom, 2)
                .allowsHitTesting(false)
                .animation(FolioMotion.microSpring, value: isEmphasized)

                // Dedicated AppKit mouse surface overriding `mouseDownCanMoveWindow = false`
                // so clicking the track or dragging the thumb NEVER drags the NSWindow.
                TabScrollbarMouseSurface(
                    horizontalInset: horizontalInset,
                    contentWidth: contentWidth,
                    viewportWidth: viewportWidth,
                    offsetX: effectiveOffset,
                    onHoverChanged: { hovering in
                        isHovering = hovering
                    },
                    onDragStateChanged: { dragging in
                        isDragging = dragging
                        if !dragging {
                            dragPreviewOffsetX = nil
                        }
                    },
                    onDragScroll: { nextOffset in
                        dragPreviewOffsetX = nextOffset
                        onDragScroll(nextOffset)
                    },
                    onTrackJump: { jumpedOffset in
                        onTrackJump(jumpedOffset)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: 11)
    }

    private var thumbColor: Color {
        if isDragging {
            return FolioColors.textSecondary.opacity(0.95)
        } else if isHovering {
            return FolioColors.textSecondary.opacity(0.78)
        } else {
            return FolioColors.textTertiary.opacity(0.72)
        }
    }
}

private struct TabScrollbarMouseSurface: NSViewRepresentable {
    let horizontalInset: CGFloat
    let contentWidth: CGFloat
    let viewportWidth: CGFloat
    let offsetX: CGFloat
    let onHoverChanged: (Bool) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onDragScroll: (CGFloat) -> Void
    let onTrackJump: (CGFloat) -> Void

    func makeNSView(context: Context) -> TabScrollbarNSView {
        let view = TabScrollbarNSView()
        applyProperties(to: view)
        return view
    }

    func updateNSView(_ nsView: TabScrollbarNSView, context: Context) {
        applyProperties(to: nsView)
    }

    private func applyProperties(to view: TabScrollbarNSView) {
        view.horizontalInset = horizontalInset
        view.contentWidth = contentWidth
        view.viewportWidth = viewportWidth
        view.offsetX = offsetX
        view.onHoverChanged = onHoverChanged
        view.onDragStateChanged = onDragStateChanged
        view.onDragScroll = onDragScroll
        view.onTrackJump = onTrackJump
    }
}

private final class TabScrollbarNSView: NSView {
    var horizontalInset: CGFloat = 4
    var contentWidth: CGFloat = 0
    var viewportWidth: CGFloat = 0
    var offsetX: CGFloat = 0

    var onHoverChanged: ((Bool) -> Void)?
    var onDragStateChanged: ((Bool) -> Void)?
    var onDragScroll: ((CGFloat) -> Void)?
    var onTrackJump: ((CGFloat) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var isDraggingThumb = false
    private var dragStartPointerX: CGFloat = 0
    private var dragStartOffsetX: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        self.wantsLayer = true
    }

    override var isFlipped: Bool { true }

    /// CRITICAL: Prevents `window.isMovableByWindowBackground = true` from hijacking scrollbar drags.
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        let geom = currentGeometry()
        guard geom.isOverflowing else { return }

        let pointerXInTrack = localPoint.x - horizontalInset
        let thumbMinX = geom.thumbOriginX
        let thumbMaxX = thumbMinX + geom.thumbWidth
        let hitSlop: CGFloat = 3

        isDraggingThumb = true
        onDragStateChanged?(true)

        if pointerXInTrack >= thumbMinX - hitSlop && pointerXInTrack <= thumbMaxX + hitSlop {
            dragStartPointerX = pointerXInTrack
            dragStartOffsetX = geom.offsetX
        } else {
            let jumpedOffset = geom.offsetForThumbCenter(at: pointerXInTrack)
            dragStartPointerX = pointerXInTrack
            dragStartOffsetX = jumpedOffset
            onTrackJump?(jumpedOffset)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingThumb else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        let pointerXInTrack = localPoint.x - horizontalInset
        let geom = currentGeometry()
        guard geom.isOverflowing else { return }

        let deltaX = pointerXInTrack - dragStartPointerX
        let nextOffset = geom.offsetForDrag(startOffsetX: dragStartOffsetX, pointerDeltaX: deltaX)
        onDragScroll?(nextOffset)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDraggingThumb else { return }
        isDraggingThumb = false
        onDragStateChanged?(false)
        let localPoint = convert(event.locationInWindow, from: nil)
        onHoverChanged?(bounds.contains(localPoint))
    }

    private func currentGeometry() -> TabScrollbarGeometry {
        let trackWidth = max(0, bounds.width - horizontalInset * 2)
        return TabScrollbarGeometry(
            trackWidth: trackWidth,
            contentWidth: contentWidth,
            viewportWidth: viewportWidth,
            offsetX: offsetX
        )
    }
}

// MARK: - Passive Anchor & Local NSEvent Monitor (Wheel Horizontal Scroll + Middle-Click Close)

private struct PassiveAnchorRepresentable: NSViewRepresentable {
    let onAttach: (NSView) -> Void

    func makeNSView(context: Context) -> PassiveAnchorNSView {
        let view = PassiveAnchorNSView()
        onAttach(view)
        return view
    }

    func updateNSView(_ nsView: PassiveAnchorNSView, context: Context) {
        onAttach(nsView)
    }
}

private final class PassiveAnchorNSView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        self.wantsLayer = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
private final class TabStripEventBridge {
    weak var scrollAreaAnchorView: NSView?
    weak var chipsAnchorView: NSView?

    var scrollMetrics: TabScrollMetrics = .zero
    var tabFrames: [UUID: TabHorizontalSpan] = [:]
    var liveOffsetX: CGFloat = 0

    var onApplyScroll: ((CGFloat, Bool, Double) -> Void)?
    var onMiddleCloseTab: ((UUID) -> Void)?

    private var eventMonitor: Any?
    private var middleMouseDownTabID: UUID?
    private var wheelTargetOffsetX: CGFloat = 0
    private var lastWheelTimestamp: TimeInterval = 0

    func install() {
        uninstall()
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .otherMouseDown, .otherMouseUp]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handleEvent(event)
        }
    }

    func uninstall() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        middleMouseDownTabID = nil
        lastWheelTimestamp = 0
    }

    func resetWheelAccumulator() {
        lastWheelTimestamp = 0
    }

    private func handleEvent(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .scrollWheel:
            return handleScrollWheel(event)
        case .otherMouseDown:
            return handleOtherMouseDown(event)
        case .otherMouseUp:
            return handleOtherMouseUp(event)
        default:
            return event
        }
    }

    private func handleScrollWheel(_ event: NSEvent) -> NSEvent? {
        guard let anchor = scrollAreaAnchorView,
              let anchorWindow = anchor.window,
              event.window === anchorWindow,
              anchorWindow.attachedSheet == nil else {
            return event
        }

        let localPoint = anchor.convert(event.locationInWindow, from: nil)
        guard anchor.bounds.contains(localPoint) else {
            return event
        }

        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        if event.hasPreciseScrollingDeltas {
            // Trackpad / Magic Mouse precise scrolling:
            // - Horizontal swipe: let SwiftUI ScrollView handle smoothly without double-scrolling.
            // - Vertical swipe over the tab strip: translate smoothly into horizontal scroll.
            if abs(dx) >= abs(dy) {
                resetWheelAccumulator()
                return event
            }
            guard scrollMetrics.isOverflowing else { return event }
            resetWheelAccumulator()
            let nextOffset = min(max(0, liveOffsetX - dy), scrollMetrics.maxOffset)
            onApplyScroll?(nextOffset, false, 0)
            return nil
        } else {
            // Traditional notched mouse wheel:
            // Respect dedicated horizontal tilt/thumb wheels natively.
            if abs(dx) > abs(dy) {
                resetWheelAccumulator()
                return event
            }
            guard scrollMetrics.isOverflowing else { return event }

            // Physical wheel direction independent of macOS Natural Scrolling preference:
            // physicalDeltaY < 0 (wheel rolled DOWN) -> scroll RIGHT (increase offsetX)
            // physicalDeltaY > 0 (wheel rolled UP)   -> scroll LEFT  (decrease offsetX)
            let physicalDeltaY = event.isDirectionInvertedFromDevice ? -dy : dy
            guard physicalDeltaY != 0 else { return event }

            let step = min(max(abs(physicalDeltaY) * 28, 40), 240)
            let deltaOffset = physicalDeltaY < 0 ? step : -step

            let now = event.timestamp
            let baseOffset = (now - lastWheelTimestamp < 0.22) ? wheelTargetOffsetX : liveOffsetX
            let nextOffset = min(max(0, baseOffset + deltaOffset), scrollMetrics.maxOffset)
            wheelTargetOffsetX = nextOffset
            lastWheelTimestamp = now

            onApplyScroll?(nextOffset, true, 0.12)
            return nil
        }
    }

    private func handleOtherMouseDown(_ event: NSEvent) -> NSEvent? {
        guard event.buttonNumber == 2 else { return event }
        guard let tabID = tabID(atWindowPoint: event.locationInWindow, in: event.window) else {
            middleMouseDownTabID = nil
            return event
        }
        middleMouseDownTabID = tabID
        return nil
    }

    private func handleOtherMouseUp(_ event: NSEvent) -> NSEvent? {
        guard event.buttonNumber == 2 else { return event }
        let downTabID = middleMouseDownTabID
        middleMouseDownTabID = nil

        guard let downTabID,
              let upTabID = tabID(atWindowPoint: event.locationInWindow, in: event.window),
              upTabID == downTabID else {
            return event
        }
        onMiddleCloseTab?(upTabID)
        return nil
    }

    private func tabID(atWindowPoint windowPoint: NSPoint, in eventWindow: NSWindow?) -> UUID? {
        guard let anchor = chipsAnchorView,
              let anchorWindow = anchor.window,
              eventWindow === anchorWindow,
              anchorWindow.attachedSheet == nil else {
            return nil
        }

        let localPoint = anchor.convert(windowPoint, from: nil)
        guard anchor.bounds.contains(localPoint) else { return nil }

        let contentX = localPoint.x + scrollMetrics.offsetX
        for (id, span) in tabFrames {
            if contentX >= span.minX && contentX <= span.maxX {
                return id
            }
        }
        return nil
    }
}

// MARK: - All-Tabs Overview Popover (`⌄`)

private struct TabOverviewPopover: View {
    @Bindable var workspace: WorkspaceViewModel
    let onDismiss: () -> Void

    @State private var searchQuery = ""

    private var filteredTabs: [BrowserTab] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return workspace.tabs }
        return workspace.tabs.filter { tab in
            if tab.title.localizedCaseInsensitiveContains(query) {
                return true
            }
            if tab.activePane.currentURI.displayPath.localizedCaseInsensitiveContains(query) {
                return true
            }
            if tab.isDualPane && tab.inactivePane.currentURI.displayPath.localizedCaseInsensitiveContains(query) {
                return true
            }
            return false
        }
    }

    var body: some View {
        let matches = filteredTabs
        let showSearch = workspace.tabs.count >= 5 || !searchQuery.isEmpty

        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 6) {
                Text("全部标签页")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(FolioColors.textPrimary)

                Text(searchQuery.isEmpty ? "\(workspace.tabs.count)" : "\(matches.count)/\(workspace.tabs.count)")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(FolioColors.accent)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 1.5)
                    .background(Capsule(style: .continuous).fill(FolioColors.accentSoft))

                Spacer()
            }

            // Instant search / filter field (shown cleanly when 5+ tabs are open)
            if showSearch {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(FolioColors.textTertiary)

                    TextField("搜索标签页名称或路径…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(FolioColors.textPrimary)

                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(FolioColors.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .help("清空搜索")
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(FolioColors.canvasAlt)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.75)
                        )
                )
            }

            Divider().overlay(FolioColors.borderSubtle)

            // Scrollable Tab List
            if matches.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(FolioColors.textTertiary)
                    Text("未找到匹配的标签页")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(FolioColors.textSecondary)
                    Button("清空搜索") {
                        searchQuery = ""
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(FolioColors.accent)
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                let estimatedHeight = min(CGFloat(360), CGFloat(matches.count) * 48 + 4)
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 4) {
                        ForEach(matches) { tab in
                            TabOverviewRow(
                                tab: tab,
                                isActive: tab.id == workspace.activeTabID,
                                canClose: workspace.tabs.count > 1,
                                onSelect: {
                                    withAnimation(FolioMotion.snappySpring) {
                                        workspace.switchToTab(id: tab.id)
                                    }
                                    onDismiss()
                                },
                                onClose: {
                                    withAnimation(FolioMotion.snappySpring) {
                                        workspace.closeTab(id: tab.id)
                                    }
                                }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
                .folioScrollEdgeSafe()
                .frame(height: estimatedHeight)
            }

            Divider().overlay(FolioColors.borderSubtle)

            // Footer Batch Actions (direct execute without confirmation alert)
            HStack(spacing: 8) {
                Button {
                    withAnimation(FolioMotion.snappySpring) {
                        workspace.closeOtherTabs()
                    }
                    onDismiss()
                } label: {
                    Text("关闭其他标签页")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(PopoverFooterActionStyle(isDestructive: false))
                .disabled(workspace.tabs.count <= 1)

                Spacer()

                Button {
                    withAnimation(FolioMotion.snappySpring) {
                        workspace.closeAllTabs()
                    }
                    onDismiss()
                } label: {
                    Text("关闭全部标签页")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(PopoverFooterActionStyle(isDestructive: true))
                .disabled(!workspace.canCloseAllTabs)
            }
        }
        .padding(14)
        .frame(width: 350)
    }
}

private struct TabOverviewRow: View {
    let tab: BrowserTab
    let isActive: Bool
    let canClose: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false
    @State private var isCloseHovering = false

    private static let homeDirectoryPath: String = {
        FileManager.default.homeDirectoryForCurrentUser.path
    }()

    var body: some View {
        let uri = tab.activePane.currentURI
        HStack(spacing: 9) {
            tabIcon(for: uri)
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(tab.title)
                        .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(FolioColors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if tab.isDualPane {
                        Text("双栏")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(FolioColors.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule(style: .continuous).fill(FolioColors.accentSoft))
                    }
                }

                Text(abbreviatedDisplayPath(for: uri))
                    .font(.system(size: 10.5))
                    .foregroundStyle(FolioColors.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }

            Spacer(minLength: 4)

            if isActive {
                Circle()
                    .fill(FolioColors.accent)
                    .frame(width: 6, height: 6)
            }

            if canClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isCloseHovering ? FolioColors.textPrimary : FolioColors.textTertiary)
                        .frame(width: 18, height: 18)
                        .background(
                            Circle()
                                .fill(isCloseHovering ? FolioColors.hover : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .opacity(isHovering ? 1 : 0)
                .scaleEffect(isHovering ? 1 : 0.85)
                .animation(FolioMotion.microSpring, value: isHovering)
                .onHover { isCloseHovering = $0 }
                .help("关闭标签页")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackgroundColor)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(rowBorderColor, lineWidth: 0.75)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onHover { isHovering = $0 }
        .onTapGesture(perform: onSelect)
        .help(uri.displayPath)
    }

    private var rowBackgroundColor: Color {
        if isActive {
            return FolioColors.accentSoft.opacity(0.65)
        }
        return isHovering ? FolioColors.hover : Color.clear
    }

    private var rowBorderColor: Color {
        if isActive {
            return FolioColors.selectedActiveBorder.opacity(0.55)
        }
        return isHovering ? FolioColors.borderSubtle : Color.clear
    }

    @ViewBuilder
    private func tabIcon(for uri: FileURI) -> some View {
        if uri.isArchive {
            Image(systemName: "doc.zipper")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(FolioColors.archiveBadge)
        } else if uri.isRemote {
            Image(systemName: FolioIcons.symbolName(for: uri.scheme))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(FolioColors.remoteBadge)
        } else {
            Image(systemName: "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(isActive ? FolioColors.accent : FolioColors.textSecondary)
        }
    }

    private func abbreviatedDisplayPath(for uri: FileURI) -> String {
        let raw = uri.displayPath
        let home = Self.homeDirectoryPath
        guard !home.isEmpty else { return raw }

        if raw == home {
            return "~"
        }
        if raw.hasPrefix(home + "/") {
            return "~" + String(raw.dropFirst(home.count))
        }
        return raw
    }
}

private struct PopoverFooterActionStyle: ButtonStyle {
    let isDestructive: Bool

    func makeBody(configuration: Configuration) -> some View {
        PopoverFooterActionBody(configuration: configuration, isDestructive: isDestructive)
    }
}

private struct PopoverFooterActionBody: View {
    let configuration: ButtonStyle.Configuration
    let isDestructive: Bool

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(isEnabled ? 1.0 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(FolioMotion.microSpring, value: isHovering)
            .animation(FolioMotion.microSpring, value: configuration.isPressed)
            .onHover { isHovering = $0 }
    }

    private var foregroundColor: Color {
        if isDestructive {
            return isEnabled ? FolioColors.gitDeleted : FolioColors.textTertiary
        }
        return isHovering ? FolioColors.textPrimary : FolioColors.textSecondary
    }

    private var backgroundColor: Color {
        guard isEnabled && isHovering else { return Color.clear }
        return isDestructive ? FolioColors.gitDeleted.opacity(0.12) : FolioColors.hover
    }
}

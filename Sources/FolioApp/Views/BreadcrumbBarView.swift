import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

/// Sleek unified pane header bar combining:
/// - Scheme badge (`ZIP`, `SFTP`, `WebDAV`, `S3`, `SMB`)
/// - Compact, semantic macOS breadcrumbs (external drive / Home / Macintosh HD start icons,
///   tight natural-width segments via `CappedWidthLayout` with zero empty voids,
///   and lightweight `chevron.right` buttons with lazy native `NSMenu` sibling dropdowns)
/// - `Cmd+L` / click-to-edit `SF Mono` path input supporting `~/` expansion & Tab autocomplete
/// - Compact icon-only Windows hierarchy controls (Expand All, Collapse All, Tree Guides, Group by Kind) in List mode
/// - Async Git branch + dirty count pill
/// - Quick Copy Path button & smoothly expanding instant filter / Spotlight search pill
public struct BreadcrumbBarView: View {
    public let currentURI: FileURI
    public let gitSummary: GitRepoSummary?
    @Binding public var isEditingPath: Bool
    @Binding public var filterQuery: String
    @Binding public var isSpotlightMode: Bool
    public let filterFieldFocusTrigger: Int
    public let showHiddenFiles: Bool
    public let isActivePane: Bool
    public let isDualPane: Bool

    // Integrated list-hierarchy controls (eliminates redundant 28pt text bar)
    public let isListMode: Bool
    public let showTreeGuides: Bool
    public let groupByKind: Bool
    public let onExpandAll: () -> Void
    public let onCollapseAll: () -> Void
    public let onToggleTreeGuides: () -> Void
    public let onToggleGroupByKind: () -> Void

    public let onNavigate: (FileURI) -> Void
    public let onOpenInNewTab: (FileURI) -> Void
    public let onCopyCurrentPath: () -> Void
    public let onActivatePane: () -> Void

    @State private var pathDraft: String = ""
    @FocusState private var isPathInputFocused: Bool
    @FocusState private var isFilterFocused: Bool

    private static let rootVolumeDisplayName: String = {
        let name = FileManager.default.displayName(atPath: "/")
        return name.isEmpty ? "Macintosh HD" : name
    }()

    public init(
        currentURI: FileURI,
        gitSummary: GitRepoSummary?,
        isEditingPath: Binding<Bool>,
        filterQuery: Binding<String>,
        isSpotlightMode: Binding<Bool>,
        filterFieldFocusTrigger: Int,
        showHiddenFiles: Bool,
        isActivePane: Bool,
        isDualPane: Bool = false,
        isListMode: Bool = false,
        showTreeGuides: Bool = true,
        groupByKind: Bool = true,
        onExpandAll: @escaping () -> Void = {},
        onCollapseAll: @escaping () -> Void = {},
        onToggleTreeGuides: @escaping () -> Void = {},
        onToggleGroupByKind: @escaping () -> Void = {},
        onNavigate: @escaping (FileURI) -> Void,
        onOpenInNewTab: @escaping (FileURI) -> Void,
        onCopyCurrentPath: @escaping () -> Void,
        onActivatePane: @escaping () -> Void
    ) {
        self.currentURI = currentURI
        self.gitSummary = gitSummary
        self._isEditingPath = isEditingPath
        self._filterQuery = filterQuery
        self._isSpotlightMode = isSpotlightMode
        self.filterFieldFocusTrigger = filterFieldFocusTrigger
        self.showHiddenFiles = showHiddenFiles
        self.isActivePane = isActivePane
        self.isDualPane = isDualPane
        self.isListMode = isListMode
        self.showTreeGuides = showTreeGuides
        self.groupByKind = groupByKind
        self.onExpandAll = onExpandAll
        self.onCollapseAll = onCollapseAll
        self.onToggleTreeGuides = onToggleTreeGuides
        self.onToggleGroupByKind = onToggleGroupByKind
        self.onNavigate = onNavigate
        self.onOpenInNewTab = onOpenInNewTab
        self.onCopyCurrentPath = onCopyCurrentPath
        self.onActivatePane = onActivatePane
    }

    public var body: some View {
        let iconPadX: CGFloat = isDualPane ? 4 : 5
        HStack(spacing: isDualPane ? 4 : 6) {
            if isEditingPath {
                editablePathField
                    .frame(minWidth: 64, maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(0)
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))
            } else {
                breadcrumbStrip
                    .frame(minWidth: 64, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .layoutPriority(0)
                    .transition(.opacity)
            }

            HStack(spacing: isDualPane ? 3 : 4) {
                if let git = gitSummary, !isDualPane {
                    gitBranchPill(git)
                }

                // Integrated compact hierarchy icons in List View (saves 28pt vertical height)
                if isListMode {
                    HStack(spacing: 1) {
                        Button {
                            onActivatePane()
                            onExpandAll()
                        } label: {
                            Image(systemName: "rectangle.expand.vertical")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: iconPadX, verticalPadding: 4, cornerRadius: 6, isCapsule: false))
                        .help("全部展开子目录")

                        Button {
                            onActivatePane()
                            onCollapseAll()
                        } label: {
                            Image(systemName: "rectangle.compress.vertical")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: iconPadX, verticalPadding: 4, cornerRadius: 6, isCapsule: false))
                        .help("全部折叠子目录")

                        Button {
                            onActivatePane()
                            onToggleTreeGuides()
                        } label: {
                            Image(systemName: "list.bullet.indent")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(ToolbarIconButtonStyle(isActive: showTreeGuides, horizontalPadding: iconPadX, verticalPadding: 4, cornerRadius: 6, isCapsule: false))
                        .help(showTreeGuides ? "层级引导线：开（点击关闭）" : "层级引导线：关（点击开启）")

                        Button {
                            onActivatePane()
                            onToggleGroupByKind()
                        } label: {
                            Image(systemName: "rectangle.3.group")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(ToolbarIconButtonStyle(isActive: groupByKind, horizontalPadding: iconPadX, verticalPadding: 4, cornerRadius: 6, isCapsule: false))
                        .help(groupByKind ? "按类型分组：开（点击关闭）" : "按类型分组：关（点击开启）")
                    }

                    Rectangle()
                        .fill(FolioColors.borderSubtle)
                        .frame(width: 0.5, height: 13)
                        .padding(.horizontal, isDualPane ? 1 : 2)
                }

                Button {
                    onActivatePane()
                    onCopyCurrentPath()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: iconPadX, verticalPadding: 4, cornerRadius: 6, isCapsule: false))
                .help("复制当前目录绝对路径 (⌘⌥C)")

                searchFilterCapsule
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.horizontal, isDualPane ? 8 : 10)
        .frame(height: 34)
        .background(FolioColors.canvas)
        .clipped()
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 0.5)
        }
        .animation(FolioMotion.snappySpring, value: isEditingPath)
        .onChange(of: isEditingPath) { _, editing in
            if editing {
                pathDraft = currentURI.isLocal ? currentURI.path : currentURI.rawValue
                DispatchQueue.main.async {
                    isPathInputFocused = true
                }
            }
        }
        .onChange(of: filterFieldFocusTrigger) { _, _ in
            if isActivePane {
                DispatchQueue.main.async {
                    isFilterFocused = true
                }
            }
        }
    }

    // MARK: - Semantic Breadcrumbs with Lazy Native Sibling Menus

    private var breadcrumbStrip: some View {
        let items = displayBreadcrumbItems
        return HStack(spacing: 1) {
            FolioVFSBadge(scheme: currentURI.scheme)

            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                let isLast = idx == items.count - 1
                switch item.kind {
                case .segment(let crumb, let iconName, let iconColor):
                    BreadcrumbSegmentButton(
                        crumb: crumb,
                        iconName: iconName,
                        iconColor: iconColor,
                        isLast: isLast,
                        isCompact: isDualPane,
                        onTap: {
                            onActivatePane()
                            if NSEvent.modifierFlags.contains(.command) {
                                onOpenInNewTab(crumb.uri)
                            } else {
                                onNavigate(crumb.uri)
                            }
                        }
                    )

                case .collapsedEllipsis(let hiddenAncestors, let directParent):
                    BreadcrumbCollapsedButton(
                        hiddenAncestors: hiddenAncestors,
                        directParent: directParent,
                        isDualPane: isDualPane,
                        onNavigate: { target in
                            onActivatePane()
                            onNavigate(target)
                        }
                    )
                }

                if !isLast,
                   let parentURI = item.chevronParentURI,
                   let nextChildURI = items[idx + 1].targetURI {
                    BreadcrumbSiblingChevronButton(
                        parentURI: parentURI,
                        currentChildURI: nextChildURI,
                        showHiddenFiles: showHiddenFiles,
                        onSelect: { target in
                            onActivatePane()
                            onNavigate(target)
                        }
                    )
                }
            }

            // Clicking trailing empty space enters editable SF Mono path mode
            Color.clear
                .frame(minWidth: 6, maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    onActivatePane()
                    isEditingPath = true
                }
                .help("点击空白处或按 ⌘L 直接编辑完整路径")
        }
        .frame(minWidth: 64, maxWidth: .infinity, alignment: .leading)
    }

    /// Transforms raw path components into semantic macOS breadcrumbs (external drive / Home / Macintosh HD)
    /// and collapses excessive depth cleanly for single-pane (>4 levels) and dual-pane (`… › current`) layouts.
    private var displayBreadcrumbItems: [DisplayBreadcrumbItem] {
        let semantic = buildSemanticSegments()
        guard !semantic.isEmpty else { return [] }

        if isDualPane {
            if semantic.count <= 1 {
                return semantic
            }
            if let last = semantic.last, semantic.count >= 2 {
                let ancestors = semantic.dropLast().compactMap(\.component)
                if let directParent = ancestors.last {
                    let ellipsis = DisplayBreadcrumbItem(
                        id: "dual-ellipsis-\(directParent.id)",
                        kind: .collapsedEllipsis(hiddenAncestors: ancestors, fallbackParent: directParent)
                    )
                    return [ellipsis, last]
                }
            }
            return [semantic.last!]
        }

        // Single-pane: show up to 4 semantic segments; if >4, collapse middle segments into a clickable `···` menu.
        if semantic.count <= 4 {
            return semantic
        }

        let first = semantic[0]
        let tail = Array(semantic.suffix(2))
        let middleComponents = semantic[1..<(semantic.count - 2)].compactMap(\.component)
        if let lastHidden = middleComponents.last {
            let ellipsis = DisplayBreadcrumbItem(
                id: "mid-ellipsis-\(lastHidden.id)",
                kind: .collapsedEllipsis(hiddenAncestors: middleComponents, fallbackParent: lastHidden)
            )
            return [first, ellipsis] + tail
        }
        return [first] + tail
    }

    private func buildSemanticSegments() -> [DisplayBreadcrumbItem] {
        let raw = currentURI.breadcrumbs
        guard !raw.isEmpty else { return [] }

        // Local filesystem semantic start icons (visual presentation only; Cmd+L editing always uses full absolute path).
        if currentURI.isLocal {
            // 1. External volume: /Volumes/<VolumeName>/... -> orange externaldrive.fill + <VolumeName>
            if raw.count >= 3 && raw[0].title == "/" && raw[1].title == "Volumes" {
                let volumeCrumb = raw[2]
                var result: [DisplayBreadcrumbItem] = [
                    DisplayBreadcrumbItem(
                        id: "vol-\(volumeCrumb.id)",
                        kind: .segment(volumeCrumb, iconName: "externaldrive.fill", iconColor: Color(nsColor: .systemOrange))
                    )
                ]
                for comp in raw.dropFirst(3) {
                    result.append(DisplayBreadcrumbItem(
                        id: comp.id,
                        kind: .segment(comp, iconName: nil, iconColor: nil)
                    ))
                }
                return result
            }

            // 2. Current user home directory: /Users/<username>/... -> blue house.fill + <username>
            let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
            if let localPath = currentURI.localFileURL?.standardizedFileURL.path,
               (localPath == homePath || localPath.hasPrefix(homePath + "/")),
               let homeIdx = raw.firstIndex(where: { $0.uri.localFileURL?.standardizedFileURL.path == homePath }) {
                let homeCrumb = raw[homeIdx]
                var result: [DisplayBreadcrumbItem] = [
                    DisplayBreadcrumbItem(
                        id: "home-\(homeCrumb.id)",
                        kind: .segment(homeCrumb, iconName: "house.fill", iconColor: FolioColors.accent)
                    )
                ]
                for comp in raw.dropFirst(homeIdx + 1) {
                    result.append(DisplayBreadcrumbItem(
                        id: comp.id,
                        kind: .segment(comp, iconName: nil, iconColor: nil)
                    ))
                }
                return result
            }

            // 3. System root `/` -> internaldrive.fill + Macintosh HD (or localized root volume name)
            if raw[0].title == "/" {
                let rootDisplay = BreadcrumbComponent(
                    title: Self.rootVolumeDisplayName,
                    uri: raw[0].uri,
                    isArchiveBoundary: false
                )
                var result: [DisplayBreadcrumbItem] = [
                    DisplayBreadcrumbItem(
                        id: "root-\(rootDisplay.id)",
                        kind: .segment(rootDisplay, iconName: "internaldrive.fill", iconColor: FolioColors.textSecondary)
                    )
                ]
                for comp in raw.dropFirst(1) {
                    result.append(DisplayBreadcrumbItem(
                        id: comp.id,
                        kind: .segment(comp, iconName: nil, iconColor: nil)
                    ))
                }
                return result
            }
        }

        // Archive / Remote paths: preserve components and highlight archive boundaries with doc.zipper.
        return raw.map { comp in
            DisplayBreadcrumbItem(
                id: comp.id,
                kind: .segment(
                    comp,
                    iconName: comp.isArchiveBoundary ? "doc.zipper" : nil,
                    iconColor: comp.isArchiveBoundary ? FolioColors.archiveBadge : nil
                )
            )
        }
    }

    // MARK: - Editable SF Mono Path Input (Cmd+L)

    private var editablePathField: some View {
        HStack(spacing: 6) {
            FolioVFSBadge(scheme: currentURI.scheme)

            TextField("输入路径，支持 ~/ 展开、archive://、sftp://、s3://…", text: $pathDraft)
                .textFieldStyle(.plain)
                .font(FolioTypography.monoPath(11.5))
                .foregroundStyle(FolioColors.textPrimary)
                .focused($isPathInputFocused)
                .onSubmit {
                    commitPathEdit()
                }
                .onKeyPress(.escape) {
                    isEditingPath = false
                    return .handled
                }
                .onKeyPress(.tab) {
                    autocompletePathDraft()
                    return .handled
                }

            Button {
                commitPathEdit()
            } label: {
                Image(systemName: "return")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(FolioColors.accent)
            }
            .buttonStyle(.plain)

            Button {
                isEditingPath = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(FolioColors.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(FolioColors.canvas)
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(FolioColors.accent.opacity(0.85), lineWidth: 1.1)
                )
                .shadow(color: FolioColors.accent.opacity(0.12), radius: 4, y: 1)
        )
        .frame(maxWidth: .infinity)
    }

    private func commitPathEdit() {
        let trimmed = pathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingPath = false
        guard !trimmed.isEmpty else { return }

        if let parsed = FileURI(trimmed) {
            var isDir: ObjCBool = false
            if parsed.isLocal,
               let local = parsed.localFileURL,
               FileURI.isArchiveFilename(local.lastPathComponent),
               FileManager.default.fileExists(atPath: local.path, isDirectory: &isDir),
               !isDir.boolValue {
                onNavigate(FileURI.archive(filePath: local.path, innerPath: ""))
            } else {
                onNavigate(parsed)
            }
        }
    }

    private func autocompletePathDraft() {
        let expanded = (pathDraft as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return }
        let parentDir = (expanded as NSString).deletingLastPathComponent
        let prefix = (expanded as NSString).lastPathComponent.lowercased()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parentDir) else { return }
        if let match = names.sorted().first(where: { $0.lowercased().hasPrefix(prefix) }) {
            let completed = (parentDir as NSString).appendingPathComponent(match)
            pathDraft = completed
        }
    }

    // MARK: - Git Pill & Filter / Spotlight Capsule

    private func gitBranchPill(_ git: GitRepoSummary) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 9, weight: .semibold))
            Text(git.branch)
                .font(FolioTypography.monoPath(10.5))
                .lineLimit(1)
            if git.changedCount > 0 {
                Text("●\(git.changedCount)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
            }
        }
        .foregroundStyle(git.isDirty ? FolioColors.gitModified : FolioColors.gitAdded)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(
            Capsule(style: .continuous)
                .fill((git.isDirty ? FolioColors.gitModified : FolioColors.gitAdded).opacity(0.13))
        )
        .help(git.isDirty ? "Git 分支 \(git.branch)：\(git.changedCount) 处未提交变更" : "Git 分支 \(git.branch)：工作区干净")
    }

    private var searchFilterCapsule: some View {
        let isExpanded = isFilterFocused || !filterQuery.isEmpty
        return HStack(spacing: 5) {
            Button {
                isSpotlightMode.toggle()
                isFilterFocused = true
            } label: {
                Image(systemName: isSpotlightMode ? "sparkle.magnifyingglass" : "magnifyingglass")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isSpotlightMode ? FolioColors.accent : FolioColors.textTertiary)
            }
            .buttonStyle(.plain)
            .help(isSpotlightMode ? "当前为 Spotlight 全局搜索（点击切回目录瞬时过滤）" : "当前为目录瞬时过滤（点击或按 ⌘⇧F 切换 Spotlight 全局搜索）")

            TextField(isSpotlightMode ? "Spotlight…" : "过滤…", text: $filterQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(FolioColors.textPrimary)
                .focused($isFilterFocused)
                .frame(width: isExpanded ? (isDualPane ? 72 : 136) : (isDualPane ? 46 : 74))
                .animation(FolioMotion.snappySpring, value: isExpanded)
                .onKeyPress(.escape) {
                    filterQuery = ""
                    isSpotlightMode = false
                    isFilterFocused = false
                    return .handled
                }

            if !filterQuery.isEmpty {
                Button {
                    filterQuery = ""
                    isSpotlightMode = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .buttonStyle(.plain)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, isDualPane ? 6.5 : 7.5)
        .padding(.vertical, 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(isExpanded ? FolioColors.canvas : FolioColors.hover.opacity(0.55))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            isSpotlightMode
                                ? FolioColors.accent.opacity(0.55)
                                : (isExpanded ? FolioColors.borderStrong : FolioColors.borderSubtle),
                            lineWidth: 0.6
                        )
                )
        )
        .animation(FolioMotion.snappySpring, value: isExpanded)
    }
}

// MARK: - Display Breadcrumb Item Model

private struct DisplayBreadcrumbItem: Identifiable {
    enum Kind {
        case segment(BreadcrumbComponent, iconName: String?, iconColor: Color?)
        case collapsedEllipsis(hiddenAncestors: [BreadcrumbComponent], fallbackParent: BreadcrumbComponent)
    }

    let id: String
    let kind: Kind

    var component: BreadcrumbComponent? {
        if case .segment(let comp, _, _) = kind { return comp }
        return nil
    }

    var targetURI: FileURI? {
        switch kind {
        case .segment(let comp, _, _): return comp.uri
        case .collapsedEllipsis(_, let fallbackParent): return fallbackParent.uri
        }
    }

    var chevronParentURI: FileURI? {
        switch kind {
        case .segment(let comp, _, _): return comp.uri
        case .collapsedEllipsis(_, let fallbackParent): return fallbackParent.uri
        }
    }
}

// MARK: - Tight Non-Greedy Capped-Width Layout

/// Wraps a single label at its exact natural width up to `maxWidth` (and shrinks gracefully if the
/// parent proposes less), completely eliminating SwiftUI `.frame(maxWidth:)` greedy empty gaps.
private struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let ideal = subview.sizeThatFits(.unspecified)
        let cap: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            cap = min(maxWidth, max(0, proposedWidth))
        } else {
            cap = maxWidth
        }
        let targetWidth = min(ideal.width, cap)
        let fitted = subview.sizeThatFits(ProposedViewSize(width: targetWidth, height: proposal.height))
        return CGSize(width: min(fitted.width, targetWidth), height: fitted.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

// MARK: - Interactive Breadcrumb Segment Chip

private struct BreadcrumbSegmentButton: View {
    let crumb: BreadcrumbComponent
    let iconName: String?
    let iconColor: Color?
    let isLast: Bool
    var isCompact: Bool = false
    let onTap: () -> Void

    @State private var isHovering = false

    private var maxLabelWidth: CGFloat {
        if isCompact {
            return isLast ? 140 : 72
        }
        return isLast ? 240 : 180
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 4.5) {
                if let iconName {
                    Image(systemName: iconName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(iconColor ?? FolioColors.textSecondary)
                }

                CappedWidthLayout(maxWidth: maxLabelWidth) {
                    Text(crumb.title)
                        .font(.system(size: 12.5, weight: isLast ? .semibold : .regular))
                        .foregroundStyle(
                            isLast
                                ? FolioColors.textPrimary
                                : (isHovering ? FolioColors.textPrimary : FolioColors.textSecondary)
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, isLast ? (isCompact ? 6 : 7) : (isCompact ? 5 : 6))
            .padding(.vertical, 3)
            .background {
                if isLast {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovering ? FolioColors.hover : FolioColors.hover.opacity(0.85))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                        )
                } else {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovering ? FolioColors.hover : Color.clear)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .animation(FolioMotion.microSpring, value: isHovering)
        }
        .buttonStyle(.plain)
        .layoutPriority(isLast ? 1 : 0)
        .onHover { isHovering = $0 }
        .help(isLast ? "\(crumb.title) · ⌘点击在新标签页打开" : "点击进入「\(crumb.title)」 · ⌘点击在新标签页打开")
    }
}

// MARK: - Collapsed Middle / Ancestor Ellipsis Button

private struct BreadcrumbCollapsedButton: View {
    let hiddenAncestors: [BreadcrumbComponent]
    let directParent: BreadcrumbComponent
    let isDualPane: Bool
    let onNavigate: (FileURI) -> Void

    @State private var isHovering = false

    var body: some View {
        Button {
            if isDualPane || hiddenAncestors.count <= 1 {
                onNavigate(directParent.uri)
            } else {
                let event = NSApp.currentEvent
                let entries = hiddenAncestors.map { (title: $0.title, uri: $0.uri, isCurrent: false) }
                BreadcrumbNativeMenuPresenter.shared.present(
                    entries: entries,
                    emptyTitle: "无上级目录",
                    event: event,
                    onSelect: onNavigate
                )
            }
        } label: {
            Text(isDualPane ? "…" : "···")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isHovering ? FolioColors.textPrimary : FolioColors.textSecondary)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, isDualPane ? 4.5 : 5.5)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovering ? FolioColors.hover : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .animation(FolioMotion.microSpring, value: isHovering)
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .onHover { isHovering = $0 }
        .help(
            isDualPane || hiddenAncestors.count <= 1
                ? "返回上级目录「\(directParent.title)」"
                : "查看已收拢的 \(hiddenAncestors.count) 级目录"
        )
    }
}

// MARK: - Lightweight Chevron Button with Lazy Native NSMenu Sibling Dropdown

private struct BreadcrumbSiblingChevronButton: View {
    let parentURI: FileURI
    let currentChildURI: FileURI
    let showHiddenFiles: Bool
    let onSelect: (FileURI) -> Void

    @State private var isHovering = false

    var body: some View {
        Button {
            openSiblingMenu()
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(
                    isHovering
                        ? FolioColors.textSecondary
                        : FolioColors.textTertiary.opacity(0.65)
                )
                .frame(width: 16, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovering ? FolioColors.hover : Color.clear)
                )
                .contentShape(Rectangle())
                .animation(FolioMotion.microSpring, value: isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help("展开同级目录列表")
    }

    private func openSiblingMenu() {
        let targetParent = parentURI
        let activeChild = currentChildURI
        let includeHidden = showHiddenFiles
        let anchorWindow = NSApp.currentEvent?.window ?? NSApp.keyWindow
        let anchorLocation = NSApp.currentEvent?.locationInWindow

        Task.detached(priority: .userInitiated) {
            let entries = Self.loadSiblingFolders(
                in: targetParent,
                activeChild: activeChild,
                includeHidden: includeHidden
            )
            await MainActor.run {
                BreadcrumbNativeMenuPresenter.shared.present(
                    entries: entries,
                    emptyTitle: "无同级子文件夹",
                    window: anchorWindow,
                    locationInWindow: anchorLocation,
                    onSelect: onSelect
                )
            }
        }
    }

    private nonisolated static func loadSiblingFolders(
        in parentURI: FileURI,
        activeChild: FileURI,
        includeHidden: Bool
    ) -> [(title: String, uri: FileURI, isCurrent: Bool)] {
        guard parentURI.isLocal, let url = parentURI.localFileURL else { return [] }
        let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .nameKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: options
        ) else {
            return []
        }

        var folders: [(title: String, uri: FileURI, isCurrent: Bool)] = []
        folders.reserveCapacity(min(urls.count, 60))
        for childURL in urls {
            let vals = try? childURL.resourceValues(forKeys: Set(keys))
            guard vals?.isDirectory == true && vals?.isPackage != true else { continue }
            let uri = FileURI.fileURL(childURL)
            let name = vals?.name ?? childURL.lastPathComponent
            folders.append((title: name, uri: uri, isCurrent: uri == activeChild))
        }
        folders.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        if folders.count > 60 {
            return Array(folders.prefix(60))
        }
        return folders
    }
}

// MARK: - Native AppKit NSMenu Presenter (Lazy, Zero Black PopUpButton Chrome)

@MainActor
private final class BreadcrumbNativeMenuPresenter: NSObject {
    static let shared = BreadcrumbNativeMenuPresenter()

    private var activeCallback: ((FileURI) -> Void)?

    private lazy var folderMenuIcon: NSImage = {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .systemBlue))
        let img = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
            ?? NSImage(size: NSSize(width: 14, height: 14))
        img.isTemplate = false
        img.size = NSSize(width: 14, height: 14)
        return img
    }()

    func present(
        entries: [(title: String, uri: FileURI, isCurrent: Bool)],
        emptyTitle: String,
        event: NSEvent?,
        onSelect: @escaping (FileURI) -> Void
    ) {
        present(
            entries: entries,
            emptyTitle: emptyTitle,
            window: event?.window ?? NSApp.keyWindow,
            locationInWindow: event?.locationInWindow,
            onSelect: onSelect
        )
    }

    func present(
        entries: [(title: String, uri: FileURI, isCurrent: Bool)],
        emptyTitle: String,
        window: NSWindow?,
        locationInWindow: NSPoint?,
        onSelect: @escaping (FileURI) -> Void
    ) {
        guard let window, let contentView = window.contentView else { return }

        let menu = NSMenu(title: "")
        menu.autoenablesItems = false
        activeCallback = onSelect

        if entries.isEmpty {
            let emptyItem = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for entry in entries {
                let item = NSMenuItem(
                    title: entry.title,
                    action: #selector(handleMenuSelection(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.uri
                item.image = folderMenuIcon
                item.state = entry.isCurrent ? .on : .off
                item.isEnabled = true
                menu.addItem(item)
            }
        }

        let winPt = locationInWindow ?? window.mouseLocationOutsideOfEventStream
        let viewPt = contentView.convert(winPt, from: nil)
        let popupPt = contentView.isFlipped
            ? NSPoint(x: max(4, viewPt.x - 8), y: viewPt.y + 12)
            : NSPoint(x: max(4, viewPt.x - 8), y: viewPt.y - 12)
        menu.popUp(positioning: nil, at: popupPt, in: contentView)
    }

    @objc private func handleMenuSelection(_ sender: NSMenuItem) {
        guard let uri = sender.representedObject as? FileURI else { return }
        activeCallback?(uri)
    }
}

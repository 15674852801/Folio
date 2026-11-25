import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

/// Sleek unified pane header bar combining:
/// - Scheme badge (`ZIP`, `SFTP`, `WebDAV`, `S3`, `SMB`)
/// - Interactive breadcrumbs with sibling folder dropdowns on `>` chevrons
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

    // MARK: - Breadcrumbs with Sibling Dropdowns

    private var breadcrumbStrip: some View {
        HStack(spacing: 2) {
            FolioVFSBadge(scheme: currentURI.scheme)

            let allCrumbs = currentURI.breadcrumbs
            if isDualPane && allCrumbs.count > 1, let parentCrumb = allCrumbs.dropLast().last, let currentCrumb = allCrumbs.last {
                BreadcrumbSegmentButton(
                    crumb: BreadcrumbComponent(title: "…", uri: parentCrumb.uri, isArchiveBoundary: false),
                    isLast: false,
                    isCompact: true,
                    onTap: {
                        onActivatePane()
                        onNavigate(parentCrumb.uri)
                    }
                )
                .help("返回上级目录「\(parentCrumb.title)」")

                BreadcrumbSiblingMenuButton(
                    parentURI: parentCrumb.uri,
                    currentChildURI: currentCrumb.uri,
                    showHiddenFiles: showHiddenFiles,
                    onSelect: { target in
                        onActivatePane()
                        onNavigate(target)
                    }
                )

                BreadcrumbSegmentButton(
                    crumb: currentCrumb,
                    isLast: true,
                    isCompact: true,
                    onTap: {
                        onActivatePane()
                        if NSEvent.modifierFlags.contains(.command) {
                            onOpenInNewTab(currentCrumb.uri)
                        } else {
                            onNavigate(currentCrumb.uri)
                        }
                    }
                )
            } else {
                let crumbs = visibleBreadcrumbs
                ForEach(Array(crumbs.enumerated()), id: \.element.id) { idx, crumb in
                    let isLast = idx == crumbs.count - 1
                    BreadcrumbSegmentButton(
                        crumb: crumb,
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

                    if !isLast {
                        BreadcrumbSiblingMenuButton(
                            parentURI: crumb.uri,
                            currentChildURI: crumbs[idx + 1].uri,
                            showHiddenFiles: showHiddenFiles,
                            onSelect: { target in
                                onActivatePane()
                                onNavigate(target)
                            }
                        )
                    }
                }
            }

            // Clicking trailing empty space enters editable SF Mono path mode
            Color.clear
                .frame(minWidth: 4, maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    onActivatePane()
                    isEditingPath = true
                }
                .help("点击空白处或按 ⌘L 直接编辑完整路径")
        }
        .frame(minWidth: 64, maxWidth: .infinity, alignment: .leading)
    }

    private var visibleBreadcrumbs: [BreadcrumbComponent] {
        let all = currentURI.breadcrumbs
        if isDualPane {
            let maxSegments = (isFilterFocused || !filterQuery.isEmpty) ? 1 : 2
            if all.count <= maxSegments { return all }
            return Array(all.suffix(maxSegments))
        }
        if all.count <= 5 { return all }
        return [all[0]] + Array(all.suffix(4))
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
                .frame(width: isExpanded ? (isDualPane ? 86 : 136) : (isDualPane ? 46 : 74))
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

// MARK: - Interactive Breadcrumb Segment Chip

private struct BreadcrumbSegmentButton: View {
    let crumb: BreadcrumbComponent
    let isLast: Bool
    var isCompact: Bool = false
    let onTap: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 3) {
                if crumb.isArchiveBoundary {
                    Image(systemName: "doc.zipper")
                        .font(.system(size: 10))
                        .foregroundStyle(FolioColors.archiveBadge)
                }
                Text(crumb.title)
                    .font(.system(size: 12, weight: isLast ? .semibold : .regular))
                    .foregroundStyle(isLast || isHovering ? FolioColors.textPrimary : FolioColors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: isCompact ? (isLast ? 104 : 72) : 136, alignment: .leading)
            }
            .padding(.horizontal, isCompact ? 4 : 5.5)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering ? FolioColors.hover : Color.clear)
            )
            .animation(FolioMotion.microSpring, value: isHovering)
        }
        .buttonStyle(.plain)
        .layoutPriority(isLast ? 1 : 0)
        .onHover { isHovering = $0 }
        .help("点击进入 · ⌘点击在新标签页打开")
    }
}

// MARK: - Breadcrumb Sibling Chevron Menu

private struct BreadcrumbSiblingMenuButton: View {
    let parentURI: FileURI
    let currentChildURI: FileURI
    let showHiddenFiles: Bool
    let onSelect: (FileURI) -> Void

    @State private var siblings: [FileItem] = []
    @State private var isHovering = false

    var body: some View {
        Menu {
            if siblings.isEmpty {
                Text("正在加载同级目录…")
            } else {
                ForEach(siblings) { folder in
                    Button {
                        onSelect(folder.uri)
                    } label: {
                        HStack {
                            Text(folder.name)
                            if folder.uri == currentChildURI {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(isHovering ? FolioColors.textPrimary : FolioColors.textTertiary.opacity(0.8))
                .frame(width: 14, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isHovering ? FolioColors.hover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovering = $0 }
        .onAppear {
            loadSiblings()
        }
        .onChange(of: parentURI) { _, _ in
            loadSiblings()
        }
    }

    private func loadSiblings() {
        let target = parentURI
        let includeHidden = showHiddenFiles
        Task.detached(priority: .utility) {
            guard target.isLocal, let url = target.localFileURL else { return }
            let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
            let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .nameKey]
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: keys,
                options: options
            ) else { return }

            let folders = urls.compactMap { childURL -> FileItem? in
                let vals = try? childURL.resourceValues(forKeys: Set(keys))
                guard vals?.isDirectory == true && vals?.isPackage != true else { return nil }
                return FileItem(
                    uri: FileURI.fileURL(childURL),
                    name: vals?.name ?? childURL.lastPathComponent,
                    kind: .folder
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .prefix(40)

            await MainActor.run {
                self.siblings = Array(folders)
            }
        }
    }
}

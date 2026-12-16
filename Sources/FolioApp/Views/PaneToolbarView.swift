import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

/// Clean, dedicated per-pane top toolbar (separated from the Finder-style bottom Path Bar):
/// - Left: VFS scheme badge, current folder title chip with native macOS icon & Finder-style parent hierarchy jump menu,
///   plus async Git branch + dirty count pill
/// - Right: Compact Windows hierarchy controls (Expand All, Collapse All, Tree Guides, Group by Kind) in List mode,
///   quick Copy Path button, and smoothly expanding instant filter / Spotlight search capsule
public struct PaneToolbarView: View {
    public let currentURI: FileURI
    public let gitSummary: GitRepoSummary?
    @Binding public var filterQuery: String
    @Binding public var isSpotlightMode: Bool
    public let filterFieldFocusTrigger: Int
    public let isActivePane: Bool
    public let isDualPane: Bool

    public let isListMode: Bool
    public let showTreeGuides: Bool
    public let groupByKind: Bool
    /// Manual filename-encoding override for the archive currently being browsed (`.auto` by
    /// default). Only rendered when `currentURI.isArchive` and `onChangeArchiveEncoding` is set.
    public let archiveEncoding: ArchiveFilenameEncodingOverride?
    public let onChangeArchiveEncoding: ((ArchiveFilenameEncodingOverride) -> Void)?
    public let onExpandAll: () -> Void
    public let onCollapseAll: () -> Void
    public let onToggleTreeGuides: () -> Void
    public let onToggleGroupByKind: () -> Void

    public let onNavigate: (FileURI) -> Void
    public let onCopyCurrentPath: () -> Void
    public let onOpenGoToPath: () -> Void
    public let onActivatePane: () -> Void

    @FocusState private var isFilterFocused: Bool
    @State private var isTitleHovering = false

    private static let rootVolumeDisplayName: String = {
        let name = FileManager.default.displayName(atPath: "/")
        return name.isEmpty ? "Macintosh HD" : name
    }()

    public init(
        currentURI: FileURI,
        gitSummary: GitRepoSummary?,
        filterQuery: Binding<String>,
        isSpotlightMode: Binding<Bool>,
        filterFieldFocusTrigger: Int,
        isActivePane: Bool,
        isDualPane: Bool = false,
        isListMode: Bool = false,
        showTreeGuides: Bool = true,
        groupByKind: Bool = true,
        archiveEncoding: ArchiveFilenameEncodingOverride? = nil,
        onChangeArchiveEncoding: ((ArchiveFilenameEncodingOverride) -> Void)? = nil,
        onExpandAll: @escaping () -> Void = {},
        onCollapseAll: @escaping () -> Void = {},
        onToggleTreeGuides: @escaping () -> Void = {},
        onToggleGroupByKind: @escaping () -> Void = {},
        onNavigate: @escaping (FileURI) -> Void,
        onCopyCurrentPath: @escaping () -> Void,
        onOpenGoToPath: @escaping () -> Void = {},
        onActivatePane: @escaping () -> Void
    ) {
        self.currentURI = currentURI
        self.gitSummary = gitSummary
        self._filterQuery = filterQuery
        self._isSpotlightMode = isSpotlightMode
        self.filterFieldFocusTrigger = filterFieldFocusTrigger
        self.isActivePane = isActivePane
        self.isDualPane = isDualPane
        self.isListMode = isListMode
        self.showTreeGuides = showTreeGuides
        self.groupByKind = groupByKind
        self.archiveEncoding = archiveEncoding
        self.onChangeArchiveEncoding = onChangeArchiveEncoding
        self.onExpandAll = onExpandAll
        self.onCollapseAll = onCollapseAll
        self.onToggleTreeGuides = onToggleTreeGuides
        self.onToggleGroupByKind = onToggleGroupByKind
        self.onNavigate = onNavigate
        self.onCopyCurrentPath = onCopyCurrentPath
        self.onOpenGoToPath = onOpenGoToPath
        self.onActivatePane = onActivatePane
    }

    private var currentDirectoryTitle: String {
        if currentURI.isLocal, let localPath = currentURI.localFileURL?.path {
            if localPath == "/" {
                return Self.rootVolumeDisplayName
            }
            let display = FileManager.default.displayName(atPath: localPath)
            return display.isEmpty ? currentURI.lastPathComponent : display
        }
        if currentURI.isArchive {
            if let inner = currentURI.archiveInnerPath, !inner.isEmpty {
                return (inner as NSString).lastPathComponent
            }
            if let host = currentURI.archiveHostPath {
                return (host as NSString).lastPathComponent
            }
        }
        if currentURI.isRemote {
            if currentURI.path == "/" {
                if let host = currentURI.host,
                   let bm = RemoteBookmarkStore.shared.bookmark(forHost: host) {
                    return bm.name
                }
                return currentURI.host ?? currentURI.scheme.rawValue.uppercased()
            }
            return currentURI.lastPathComponent
        }
        return currentURI.lastPathComponent
    }

    public var body: some View {
        let iconPadX: CGFloat = isDualPane ? 4 : 5.5
        HStack(spacing: isDualPane ? 6 : 8) {
            // Left: Current Directory Identity Chip (with Finder-style parent jump menu) + Git Branch Pill.
            // ViewThatFits ensures the folder title is never crushed in narrow dual-pane columns while
            // still showing the Git pill whenever horizontal space permits.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    FolioVFSBadge(scheme: currentURI.scheme)
                    currentDirectoryTitleButton(allowTruncation: false)
                    if let git = gitSummary {
                        gitBranchPill(git)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                HStack(spacing: 6) {
                    FolioVFSBadge(scheme: currentURI.scheme)
                    currentDirectoryTitleButton(allowTruncation: true)
                    if let git = gitSummary, !isDualPane {
                        gitBranchPill(git)
                    }
                }

                HStack(spacing: 6) {
                    FolioVFSBadge(scheme: currentURI.scheme)
                    currentDirectoryTitleButton(allowTruncation: true)
                }
            }
            .frame(minWidth: 72, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(0)

            // Right: List Hierarchy Controls + Copy Path + Filter / Spotlight Capsule
            HStack(spacing: isDualPane ? 3 : 4) {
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

                Button {
                    onActivatePane()
                    onOpenGoToPath()
                } label: {
                    Image(systemName: "location.circle")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: iconPadX, verticalPadding: 4, cornerRadius: 6, isCapsule: false))
                .help("前往路径 / 定位文件 (⌘⇧G)")

                if currentURI.isArchive, let onChangeArchiveEncoding {
                    archiveEncodingMenu(
                        current: archiveEncoding ?? .auto,
                        onChange: onChangeArchiveEncoding
                    )
                }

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
        .onAppear {
            // Prevent macOS SwiftUI initial key-view loop from auto-focusing the filter box on window open.
            DispatchQueue.main.async {
                if filterQuery.isEmpty && filterFieldFocusTrigger == 0 {
                    isFilterFocused = false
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

    // MARK: - Current Directory Title Chip (Click to Jump Ancestors)

    private func currentDirectoryTitleButton(allowTruncation: Bool) -> some View {
        let icon = PathBarIconCache.shared.icon(forDirectoryURI: currentURI)
        return Button {
            onActivatePane()
            presentParentHierarchyMenu()
        } label: {
            HStack(spacing: 5) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 15, height: 15)

                Text(currentDirectoryTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isActivePane ? FolioColors.textPrimary : FolioColors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: !allowTruncation, vertical: false)

                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(FolioColors.textTertiary)
                    .opacity(isTitleHovering ? 1 : 0.45)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isTitleHovering ? FolioColors.hover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .animation(FolioMotion.microSpring, value: isTitleHovering)
        }
        .buttonStyle(.plain)
        .onHover { isTitleHovering = $0 }
        .help("\(currentURI.displayPath)\n点击展开上级目录层级菜单")
    }

    private func presentParentHierarchyMenu() {
        let segments = currentURI.finderPathSegments(
            selectedURI: nil,
            rootVolumeName: Self.rootVolumeDisplayName,
            localizedDirectoryName: { path in
                FileManager.default.displayName(atPath: path)
            },
            remoteHostDisplayName: { host in
                RemoteBookmarkStore.shared.bookmark(forHost: host)?.name ?? host
            }
        )
        // Present top-down from current folder up to root volume (native macOS Finder title menu order)
        let entries = segments.reversed().map { seg in
            (title: seg.title, uri: seg.uri, isCurrent: seg.uri == currentURI)
        }
        PathBarNativeMenuPresenter.shared.present(
            entries: entries,
            emptyTitle: "无上级目录",
            window: NSApp.currentEvent?.window ?? NSApp.keyWindow,
            locationInWindow: NSApp.currentEvent?.locationInWindow,
            onSelect: onNavigate
        )
    }

    // MARK: - Git Pill & Filter / Spotlight Capsule

    /// Compact menu to override the filename encoding used to decode this archive's member names.
    /// Lives in the right-hand control cluster so it stays available in narrow dual-pane toolbars
    /// without stealing width from the folder title.
    private func archiveEncodingMenu(
        current: ArchiveFilenameEncodingOverride,
        onChange: @escaping (ArchiveFilenameEncodingOverride) -> Void
    ) -> some View {
        Menu {
            ForEach(ArchiveFilenameEncodingOverride.allCases) { option in
                Button {
                    onActivatePane()
                    onChange(option)
                } label: {
                    if option == current {
                        Label(option.displayName, systemImage: "checkmark")
                    } else {
                        Text(option.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "textformat.abc")
                    .font(.system(size: 10.5, weight: .medium))
                Text(current.shortDisplayName)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(current == .auto ? FolioColors.textSecondary : FolioColors.accent)
            .padding(.horizontal, isDualPane ? 4.5 : 5.5)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(current == .auto ? Color.clear : FolioColors.accentSoft)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .help("归档文件名编码：\(current.displayName)（文件名乱码时可手动切换）")
    }

    private func gitBranchPill(_ git: GitRepoSummary) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 9, weight: .semibold))
            Text(git.branch)
                .font(FolioTypography.monoPath(10.5))
                .lineLimit(1)
                .truncationMode(.tail)
            if git.changedCount > 0 {
                Text("●\(git.changedCount)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .fixedSize(horizontal: true, vertical: false)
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
                .frame(width: isExpanded ? (isDualPane ? 80 : 164) : (isDualPane ? 48 : 88))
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
        .padding(.horizontal, isDualPane ? 6.5 : 8)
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

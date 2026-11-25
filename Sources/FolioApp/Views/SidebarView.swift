import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

// MARK: - Sidebar Directory Tree Model

@MainActor
@Observable
public final class SidebarTreeNode: Identifiable {
    public let id: String
    public let uri: FileURI
    public let name: String
    public let symbolName: String
    public let isVolumeRoot: Bool
    public var isExpanded: Bool = false
    public var isLoading: Bool = false
    public var hasLoadedChildren: Bool = false
    public var children: [SidebarTreeNode] = []

    public init(
        uri: FileURI,
        name: String,
        symbolName: String = "folder.fill",
        isVolumeRoot: Bool = false
    ) {
        self.id = uri.rawValue
        self.uri = uri
        self.name = name
        self.symbolName = symbolName
        self.isVolumeRoot = isVolumeRoot
    }

    public func toggleExpand(includeHidden: Bool = false) {
        isExpanded.toggle()
        if isExpanded && !hasLoadedChildren {
            loadChildren(includeHidden: includeHidden)
        }
    }

    public func loadChildren(includeHidden: Bool = false) {
        guard !isLoading else { return }
        isLoading = true
        let targetURI = uri
        Task { [weak self] in
            let loaded: [SidebarTreeNode] = await Task.detached(priority: .userInitiated) {
                guard let url = targetURI.localFileURL else { return [] }
                let fm = FileManager.default
                let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isHiddenKey, .nameKey]
                let options: FileManager.DirectoryEnumerationOptions = includeHidden ? [] : [.skipsHiddenFiles]
                guard let urls = try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: keys,
                    options: options
                ) else {
                    return []
                }
                var folders: [(name: String, uri: FileURI)] = []
                for childURL in urls {
                    let vals = try? childURL.resourceValues(forKeys: Set(keys))
                    if vals?.isDirectory == true && vals?.isPackage != true {
                        let childName = vals?.name ?? childURL.lastPathComponent
                        folders.append((childName, FileURI.fileURL(childURL)))
                    }
                }
                folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return await MainActor.run {
                    folders.prefix(120).map { entry in
                        SidebarTreeNode(uri: entry.uri, name: entry.name)
                    }
                }
            }.value
            guard let self else { return }
            self.children = loaded
            self.hasLoadedChildren = true
            self.isLoading = false
        }
    }
}

public struct FavoriteItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var title: String
    public var uri: FileURI
    public var symbolName: String

    public init(title: String, uri: FileURI, symbolName: String = "folder.fill") {
        self.id = uri.rawValue
        self.title = title
        self.uri = uri
        self.symbolName = symbolName
    }
}

// MARK: - Sidebar View (Translucent Floating Directly Over Behind-Window Vibrancy)

public struct SidebarView: View {
    @Environment(\.folioMetrics) private var metrics

    public let currentURI: FileURI
    public let activeTagFilter: TagColor?
    public let showHiddenFiles: Bool
    public let treeRoots: [SidebarTreeNode]
    public let favorites: [FavoriteItem]
    public let volumes: [MountedVolume]
    public let iCloudURI: FileURI?
    public let remoteBookmarks: [RemoteBookmark]

    public let onNavigate: (FileURI) -> Void
    public let onOpenInNewTab: (FileURI) -> Void
    public let onOpenInOtherPane: (FileURI) -> Void
    public let onEjectVolume: (MountedVolume) -> Void
    public let onToggleTagFilter: (TagColor) -> Void
    public let onAddRemote: () -> Void
    public let onEditRemote: (RemoteBookmark) -> Void
    public let onDeleteRemote: (RemoteBookmark) -> Void
    public let onRemoveFavorite: (FavoriteItem) -> Void

    @State private var isTreeSectionExpanded = true
    @State private var isFavoritesExpanded = true
    @State private var isVolumesExpanded = true
    @State private var isRemotesExpanded = true
    @State private var isTagsExpanded = true

    public init(
        currentURI: FileURI,
        activeTagFilter: TagColor?,
        showHiddenFiles: Bool,
        treeRoots: [SidebarTreeNode],
        favorites: [FavoriteItem],
        volumes: [MountedVolume],
        iCloudURI: FileURI?,
        remoteBookmarks: [RemoteBookmark],
        onNavigate: @escaping (FileURI) -> Void,
        onOpenInNewTab: @escaping (FileURI) -> Void,
        onOpenInOtherPane: @escaping (FileURI) -> Void,
        onEjectVolume: @escaping (MountedVolume) -> Void,
        onToggleTagFilter: @escaping (TagColor) -> Void,
        onAddRemote: @escaping () -> Void,
        onEditRemote: @escaping (RemoteBookmark) -> Void,
        onDeleteRemote: @escaping (RemoteBookmark) -> Void,
        onRemoveFavorite: @escaping (FavoriteItem) -> Void
    ) {
        self.currentURI = currentURI
        self.activeTagFilter = activeTagFilter
        self.showHiddenFiles = showHiddenFiles
        self.treeRoots = treeRoots
        self.favorites = favorites
        self.volumes = volumes
        self.iCloudURI = iCloudURI
        self.remoteBookmarks = remoteBookmarks
        self.onNavigate = onNavigate
        self.onOpenInNewTab = onOpenInNewTab
        self.onOpenInOtherPane = onOpenInOtherPane
        self.onEjectVolume = onEjectVolume
        self.onToggleTagFilter = onToggleTagFilter
        self.onAddRemote = onAddRemote
        self.onEditRemote = onEditRemote
        self.onDeleteRemote = onDeleteRemote
        self.onRemoveFavorite = onRemoveFavorite
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                directoryTreeSection
                favoritesSection
                volumesSection
                remotesSection
                tagsSection
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 14)
        }
        .folioScrollEdgeSafe()
        .frame(minWidth: 185, idealWidth: 214, maxWidth: 280)
        .background(FolioColors.sidebarBackground)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(width: 0.5)
        }
    }

    // MARK: - Section 1: Windows-Style Expandable Directory Tree

    private var directoryTreeSection: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            SidebarSectionHeader(title: "目录树", isExpanded: $isTreeSectionExpanded)
            if isTreeSectionExpanded {
                ForEach(treeRoots) { root in
                    SidebarTreeNodeRow(
                        node: root,
                        depth: 0,
                        currentURI: currentURI,
                        activeTagFilter: activeTagFilter,
                        showHiddenFiles: showHiddenFiles,
                        onNavigate: onNavigate,
                        onOpenInNewTab: onOpenInNewTab,
                        onOpenInOtherPane: onOpenInOtherPane
                    )
                }
            }
        }
    }

    // MARK: - Section 2: Favorites

    private var favoritesSection: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            SidebarSectionHeader(title: "收藏夹", isExpanded: $isFavoritesExpanded)
            if isFavoritesExpanded {
                ForEach(favorites) { fav in
                    let isActive = currentURI == fav.uri && activeTagFilter == nil
                    SidebarRowButton(
                        title: fav.title,
                        symbolName: fav.symbolName,
                        symbolColor: isActive ? FolioColors.accent : Color(nsColor: .systemBlue),
                        isActive: isActive,
                        onTap: { handleSidebarNavigation(fav.uri) },
                        trailing: { EmptyView() }
                    )
                    .contextMenu {
                        Button("在新标签页中打开") { onOpenInNewTab(fav.uri) }
                        Button("在双栏另一侧打开") { onOpenInOtherPane(fav.uri) }
                        Divider()
                        Button("复制绝对路径") { copyToPasteboard(fav.uri.displayPath) }
                        Divider()
                        Button("从收藏夹移除", role: .destructive) { onRemoveFavorite(fav) }
                    }
                }
            }
        }
    }

    // MARK: - Section 3: Volumes & Cloud

    private var volumesSection: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            SidebarSectionHeader(title: "位置与云盘", isExpanded: $isVolumesExpanded)
            if isVolumesExpanded {
                ForEach(volumes) { vol in
                    let isActive = currentURI == vol.uri && activeTagFilter == nil
                    SidebarRowButton(
                        title: vol.name,
                        symbolName: vol.isNetworkVolume
                            ? "externaldrive.connected.to.line.below.fill"
                            : (vol.isExternal ? "externaldrive.fill" : "internaldrive.fill"),
                        symbolColor: vol.isExternal ? Color(nsColor: .systemOrange) : FolioColors.textSecondary,
                        isActive: isActive,
                        onTap: { handleSidebarNavigation(vol.uri) },
                        trailing: {
                            HStack(spacing: 4) {
                                if let free = vol.formattedAvailableSpace, !vol.isEjectable {
                                    Text(free)
                                        .font(.system(size: 10, weight: .regular).monospacedDigit())
                                        .foregroundStyle(FolioColors.textTertiary)
                                }
                                if vol.isEjectable || vol.isRemovable {
                                    Button {
                                        onEjectVolume(vol)
                                    } label: {
                                        Image(systemName: "eject.fill")
                                            .font(.system(size: 9.5))
                                            .frame(width: 18, height: 18)
                                    }
                                    .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 2, verticalPadding: 2))
                                    .help("安全推出 \(vol.name)")
                                }
                            }
                        }
                    )
                    .contextMenu {
                        Button("在新标签页中打开") { onOpenInNewTab(vol.uri) }
                        Button("在双栏另一侧打开") { onOpenInOtherPane(vol.uri) }
                        if vol.isEjectable || vol.isRemovable {
                            Divider()
                            Button("安全推出「\(vol.name)」") { onEjectVolume(vol) }
                        }
                    }
                }

                if let cloudURI = iCloudURI {
                    let isActive = currentURI == cloudURI && activeTagFilter == nil
                    SidebarRowButton(
                        title: "iCloud Drive",
                        symbolName: "icloud.fill",
                        symbolColor: Color(nsColor: .systemCyan),
                        isActive: isActive,
                        onTap: { handleSidebarNavigation(cloudURI) },
                        trailing: { EmptyView() }
                    )
                    .contextMenu {
                        Button("在新标签页中打开") { onOpenInNewTab(cloudURI) }
                        Button("在双栏另一侧打开") { onOpenInOtherPane(cloudURI) }
                    }
                }
            }
        }
    }

    // MARK: - Section 4: Remote Connections (VFS)

    private var remotesSection: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            HStack(spacing: 4) {
                SidebarSectionHeader(title: "远程连接", isExpanded: $isRemotesExpanded)

                Button {
                    onAddRemote()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 3, verticalPadding: 2))
                .help("添加远程连接 (SFTP / WebDAV / S3 / SMB)")
                .padding(.trailing, 4)
            }

            if isRemotesExpanded {
                if remoteBookmarks.isEmpty {
                    Button {
                        onAddRemote()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(FolioColors.remoteBadge)
                            Text("添加 SFTP / WebDAV / S3…")
                                .font(.system(size: 11.5))
                                .foregroundStyle(FolioColors.textTertiary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .frame(height: metrics.sidebarRowHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(FolioColors.borderSubtle, style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(remoteBookmarks) { bookmark in
                        let isActive = currentURI.isRemote && currentURI.host == bookmark.id.uuidString && activeTagFilter == nil
                        SidebarRowButton(
                            title: bookmark.name,
                            symbolName: FolioIcons.symbolName(for: bookmark.protocolType.fileScheme),
                            symbolColor: FolioColors.remoteBadge,
                            isActive: isActive,
                            onTap: { handleSidebarNavigation(bookmark.rootURI) },
                            trailing: {
                                Text(bookmark.protocolType.rawValue.uppercased())
                                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                                    .foregroundStyle(FolioColors.remoteBadge)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(FolioColors.remoteBadge.opacity(0.13)))
                            }
                        )
                        .contextMenu {
                            Button("连接") { onNavigate(bookmark.rootURI) }
                            Button("在新标签页中连接") { onOpenInNewTab(bookmark.rootURI) }
                            Button("在双栏另一侧连接") { onOpenInOtherPane(bookmark.rootURI) }
                            Divider()
                            Button("编辑连接…") { onEditRemote(bookmark) }
                            Button("删除连接", role: .destructive) { onDeleteRemote(bookmark) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 5: Native macOS Color Tags

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            SidebarSectionHeader(
                title: activeTagFilter != nil ? "原生标签 · 已筛选" : "原生标签",
                isExpanded: $isTagsExpanded
            )
            if isTagsExpanded {
                ForEach(TagColor.allCases) { tag in
                    let isSelected = activeTagFilter == tag
                    SidebarTagRow(
                        tag: tag,
                        isSelected: isSelected,
                        height: metrics.sidebarRowHeight,
                        onTap: { onToggleTagFilter(tag) }
                    )
                }
            }
        }
    }

    // MARK: - Helpers

    private func handleSidebarNavigation(_ uri: FileURI) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) && flags.contains(.option) {
            onOpenInOtherPane(uri)
        } else if flags.contains(.command) {
            onOpenInNewTab(uri)
        } else {
            onNavigate(uri)
        }
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

// MARK: - Refined Collapsible Section Header

private struct SidebarSectionHeader: View {
    let title: String
    @Binding var isExpanded: Bool
    @State private var isHovering = false

    var body: some View {
        Button {
            withAnimation(FolioMotion.snappySpring) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(FolioTypography.sectionHeader)
                    .foregroundStyle(isHovering ? FolioColors.textSecondary : FolioColors.textTertiary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(FolioColors.textTertiary.opacity(isHovering ? 0.9 : 0.6))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(FolioMotion.microSpring, value: isExpanded)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Recursive Tree Row with Smooth Rotating Disclosure Chevron

private struct SidebarTreeNodeRow: View {
    @Environment(\.folioMetrics) private var metrics
    @Bindable var node: SidebarTreeNode

    let depth: Int
    let currentURI: FileURI
    let activeTagFilter: TagColor?
    let showHiddenFiles: Bool
    let onNavigate: (FileURI) -> Void
    let onOpenInNewTab: (FileURI) -> Void
    let onOpenInOtherPane: (FileURI) -> Void

    @State private var isHovering = false
    @State private var isChevronHovering = false

    private var isActive: Bool {
        currentURI == node.uri && activeTagFilter == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                // Indentation & subtle vertical tree guide hairlines
                if depth > 0 {
                    HStack(spacing: 0) {
                        ForEach(0..<depth, id: \.self) { _ in
                            Rectangle()
                                .fill(isHovering ? FolioColors.treeGuideHighlighted.opacity(0.6) : FolioColors.treeGuide.opacity(0.75))
                                .frame(width: 0.75)
                                .padding(.leading, 7)
                                .padding(.trailing, 6)
                        }
                    }
                }

                // Smoothly rotating disclosure chevron (expands without changing active pane path)
                Button {
                    withAnimation(FolioMotion.snappySpring) {
                        node.toggleExpand(includeHidden: showHiddenFiles)
                    }
                } label: {
                    Group {
                        if node.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.6)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(isChevronHovering ? FolioColors.textPrimary : FolioColors.textTertiary)
                                .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                                .animation(FolioMotion.microSpring, value: node.isExpanded)
                        }
                    }
                    .frame(width: 17, height: 17)
                    .background(
                        Circle()
                            .fill(isChevronHovering ? FolioColors.hover : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isChevronHovering = $0 }
                .help(node.isExpanded ? "折叠子目录" : "展开子目录")

                // Folder icon & label (clicking navigates)
                Button {
                    let flags = NSEvent.modifierFlags
                    if flags.contains(.command) && flags.contains(.option) {
                        onOpenInOtherPane(node.uri)
                    } else if flags.contains(.command) {
                        onOpenInNewTab(node.uri)
                    } else {
                        onNavigate(node.uri)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: node.symbolName)
                            .font(.system(size: 13))
                            .foregroundStyle(
                                isActive
                                    ? FolioColors.accent
                                    : (node.isVolumeRoot ? Color(nsColor: .systemOrange) : Color(nsColor: .systemBlue))
                            )
                            .frame(width: 15)
                        Text(node.name)
                            .font(isActive ? FolioTypography.sidebarItemActive : FolioTypography.sidebarItem)
                            .foregroundStyle(isActive ? FolioColors.accent : FolioColors.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .frame(height: metrics.sidebarRowHeight)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? FolioColors.selectedActive : (isHovering ? FolioColors.hover : Color.clear))
                    .overlay {
                        if isActive {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.6)
                        }
                    }
            }
            .animation(FolioMotion.microSpring, value: isHovering)
            .animation(FolioMotion.snappySpring, value: isActive)
            .onHover { isHovering = $0 }
            .contextMenu {
                Button("进入此目录") { onNavigate(node.uri) }
                Button("在新标签页中打开") { onOpenInNewTab(node.uri) }
                Button("在双栏另一侧打开") { onOpenInOtherPane(node.uri) }
                Divider()
                Button("复制绝对路径") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(node.uri.displayPath, forType: .string)
                }
                Button("刷新子节点") {
                    node.hasLoadedChildren = false
                    node.isExpanded = true
                    node.loadChildren(includeHidden: showHiddenFiles)
                }
            }

            if node.isExpanded {
                VStack(alignment: .leading, spacing: 1) {
                    if node.children.isEmpty && node.hasLoadedChildren {
                        Text("空文件夹")
                            .font(.system(size: 11))
                            .foregroundStyle(FolioColors.textTertiary)
                            .padding(.leading, CGFloat((depth + 1) * 14 + 24))
                            .padding(.vertical, 2)
                    } else {
                        ForEach(node.children) { child in
                            SidebarTreeNodeRow(
                                node: child,
                                depth: depth + 1,
                                currentURI: currentURI,
                                activeTagFilter: activeTagFilter,
                                showHiddenFiles: showHiddenFiles,
                                onNavigate: onNavigate,
                                onOpenInNewTab: onOpenInNewTab,
                                onOpenInOtherPane: onOpenInOtherPane
                            )
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

// MARK: - Reusable Sidebar Rows

private struct SidebarRowButton<Trailing: View>: View {
    @Environment(\.folioMetrics) private var metrics
    let title: String
    let symbolName: String
    let symbolColor: Color
    let isActive: Bool
    let onTap: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 7) {
                Image(systemName: symbolName)
                    .font(.system(size: 13.5))
                    .foregroundStyle(symbolColor)
                    .frame(width: 17)
                Text(title)
                    .font(isActive ? FolioTypography.sidebarItemActive : FolioTypography.sidebarItem)
                    .foregroundStyle(isActive ? FolioColors.accent : FolioColors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                trailing()
            }
            .padding(.horizontal, 8)
            .frame(height: metrics.sidebarRowHeight)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? FolioColors.selectedActive : (isHovering ? FolioColors.hover : Color.clear))
                    .overlay {
                        if isActive {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.6)
                        }
                    }
            }
            .animation(FolioMotion.microSpring, value: isHovering)
            .animation(FolioMotion.snappySpring, value: isActive)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct SidebarTagRow: View {
    let tag: TagColor
    let isSelected: Bool
    let height: CGFloat
    let onTap: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Circle()
                    .fill(FolioColors.tagColor(tag))
                    .frame(width: 10, height: 10)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(isSelected ? 0.9 : 0.25), lineWidth: 1)
                    )
                    .scaleEffect(isHovering ? 1.12 : 1.0)
                Text(tag.localizedName)
                    .font(isSelected ? FolioTypography.sidebarItemActive : FolioTypography.sidebarItem)
                    .foregroundStyle(isSelected ? FolioColors.accent : FolioColors.textPrimary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(FolioColors.accent)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: height)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? FolioColors.selectedActive : (isHovering ? FolioColors.hover : Color.clear))
            }
            .animation(FolioMotion.microSpring, value: isHovering)
            .animation(FolioMotion.snappySpring, value: isSelected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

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
    @Environment(\.folioDensity) private var density
    @Environment(\.folioMetrics) private var metrics

    public let currentURI: FileURI
    public let activeTagFilter: TagColor?
    public let showHiddenFiles: Bool
    public let treeRoots: [SidebarTreeNode]
    public let favorites: [FavoriteItem]
    public let volumes: [MountedVolume]
    public let systemCloudDrives: [CloudDriveItem]
    public let hiddenSystemCloudDrives: [CloudDriveItem]
    public let customCloudDrives: [CloudDriveItem]
    public let remoteBookmarks: [RemoteBookmark]
    public let connectedRemoteIDs: Set<UUID>

    public let onNavigate: (FileURI) -> Void
    public let onOpenInNewTab: (FileURI) -> Void
    public let onOpenInOtherPane: (FileURI) -> Void
    public let onEjectVolume: (MountedVolume) -> Void
    public let onToggleTagFilter: (TagColor) -> Void
    public let onAddCloudDrive: () -> Void
    public let onEditCloudDrive: (CloudDriveItem) -> Void
    public let onDeleteCloudDrive: (CloudDriveItem) -> Void
    public let onHideSystemCloudDrive: (CloudDriveItem) -> Void
    public let onRestoreAllHiddenCloudDrives: () -> Void
    public let onRefreshCloudDrives: () -> Void
    public let onAddRemote: () -> Void
    public let onEditRemote: (RemoteBookmark) -> Void
    public let onDeleteRemote: (RemoteBookmark) -> Void
    public let onDisconnectRemote: (RemoteBookmark) -> Void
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
        systemCloudDrives: [CloudDriveItem],
        hiddenSystemCloudDrives: [CloudDriveItem] = [],
        customCloudDrives: [CloudDriveItem],
        remoteBookmarks: [RemoteBookmark],
        connectedRemoteIDs: Set<UUID> = [],
        onNavigate: @escaping (FileURI) -> Void,
        onOpenInNewTab: @escaping (FileURI) -> Void,
        onOpenInOtherPane: @escaping (FileURI) -> Void,
        onEjectVolume: @escaping (MountedVolume) -> Void,
        onToggleTagFilter: @escaping (TagColor) -> Void,
        onAddCloudDrive: @escaping () -> Void,
        onEditCloudDrive: @escaping (CloudDriveItem) -> Void,
        onDeleteCloudDrive: @escaping (CloudDriveItem) -> Void,
        onHideSystemCloudDrive: @escaping (CloudDriveItem) -> Void = { _ in },
        onRestoreAllHiddenCloudDrives: @escaping () -> Void = {},
        onRefreshCloudDrives: @escaping () -> Void,
        onAddRemote: @escaping () -> Void,
        onEditRemote: @escaping (RemoteBookmark) -> Void,
        onDeleteRemote: @escaping (RemoteBookmark) -> Void,
        onDisconnectRemote: @escaping (RemoteBookmark) -> Void = { _ in },
        onRemoveFavorite: @escaping (FavoriteItem) -> Void
    ) {
        self.currentURI = currentURI
        self.activeTagFilter = activeTagFilter
        self.showHiddenFiles = showHiddenFiles
        self.treeRoots = treeRoots
        self.favorites = favorites
        self.volumes = volumes
        self.systemCloudDrives = systemCloudDrives
        self.hiddenSystemCloudDrives = hiddenSystemCloudDrives
        self.customCloudDrives = customCloudDrives
        self.remoteBookmarks = remoteBookmarks
        self.connectedRemoteIDs = connectedRemoteIDs
        self.onNavigate = onNavigate
        self.onOpenInNewTab = onOpenInNewTab
        self.onOpenInOtherPane = onOpenInOtherPane
        self.onEjectVolume = onEjectVolume
        self.onToggleTagFilter = onToggleTagFilter
        self.onAddCloudDrive = onAddCloudDrive
        self.onEditCloudDrive = onEditCloudDrive
        self.onDeleteCloudDrive = onDeleteCloudDrive
        self.onHideSystemCloudDrive = onHideSystemCloudDrive
        self.onRestoreAllHiddenCloudDrives = onRestoreAllHiddenCloudDrives
        self.onRefreshCloudDrives = onRefreshCloudDrives
        self.onAddRemote = onAddRemote
        self.onEditRemote = onEditRemote
        self.onDeleteRemote = onDeleteRemote
        self.onDisconnectRemote = onDisconnectRemote
        self.onRemoveFavorite = onRemoveFavorite
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                directoryTreeSection
                favoritesSection
                volumesSection
                remotesSection
                tagsSection
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .folioScrollEdgeSafe()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FolioColors.sidebarBackground)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(width: 0.5)
        }
    }

    // MARK: - Section 1: Windows-Style Expandable Directory Tree

    private var directoryTreeSection: some View {
        VStack(alignment: .leading, spacing: 3) {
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
        VStack(alignment: .leading, spacing: 3) {
            SidebarSectionHeader(title: "收藏夹", isExpanded: $isFavoritesExpanded)
            if isFavoritesExpanded {
                ForEach(favorites) { fav in
                    let isActive = currentURI == fav.uri && activeTagFilter == nil
                    SidebarRowButton(
                        title: fav.title,
                        symbolName: fav.symbolName,
                        symbolColor: Color(nsColor: .systemBlue),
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
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                SidebarSectionHeader(title: "位置与云盘", isExpanded: $isVolumesExpanded)

                Button {
                    onAddCloudDrive()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 3, verticalPadding: 2))
                .help("添加自定义云盘 / 同步目录（如 Google Drive、OneDrive、115、rclone 等）")
                .padding(.trailing, 4)
            }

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
                                        .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                                        .foregroundStyle(isActive ? Color.white.opacity(0.85) : FolioColors.textTertiary)
                                }
                                if vol.isEjectable || vol.isRemovable {
                                    Button {
                                        onEjectVolume(vol)
                                    } label: {
                                        Image(systemName: "eject.fill")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(isActive ? Color.white.opacity(0.92) : FolioColors.textSecondary)
                                            .frame(width: 20, height: 20)
                                    }
                                    .buttonStyle(.plain)
                                    .help("安全推出 \(vol.name)")
                                }
                            }
                        }
                    )
                    .contextMenu {
                        Button("在新标签页中打开") { onOpenInNewTab(vol.uri) }
                        Button("在双栏另一侧打开") { onOpenInOtherPane(vol.uri) }
                        Divider()
                        Button("复制绝对路径") { copyToPasteboard(vol.uri.displayPath) }
                        if !hiddenSystemCloudDrives.isEmpty {
                            Divider()
                            Button("恢复已隐藏的系统云盘（\(hiddenSystemCloudDrives.count)）") {
                                onRestoreAllHiddenCloudDrives()
                            }
                        }
                        if vol.isEjectable || vol.isRemovable {
                            Divider()
                            Button("安全推出「\(vol.name)」") { onEjectVolume(vol) }
                        }
                    }
                }

                // System Auto-Detected Cloud Drives (iCloud Drive + ~/Library/CloudStorage + classic sync folders)
                ForEach(systemCloudDrives) { drive in
                    let isActive = currentURI == drive.uri && activeTagFilter == nil
                    SidebarRowButton(
                        title: drive.name,
                        symbolName: drive.symbolName,
                        symbolColor: cloudDriveColor(for: drive.kind),
                        isActive: isActive,
                        onTap: { handleSidebarNavigation(drive.uri) },
                        trailing: { EmptyView() }
                    )
                    .help(cloudDriveTooltip(drive))
                    .contextMenu {
                        Button("在新标签页中打开") { onOpenInNewTab(drive.uri) }
                        Button("在双栏另一侧打开") { onOpenInOtherPane(drive.uri) }
                        Divider()
                        Button("复制绝对路径") { copyToPasteboard(drive.uri.displayPath) }
                        Button("重新扫描系统云盘") { onRefreshCloudDrives() }
                        if !hiddenSystemCloudDrives.isEmpty {
                            Button("恢复已隐藏的系统云盘（\(hiddenSystemCloudDrives.count)）") {
                                onRestoreAllHiddenCloudDrives()
                            }
                        }
                        Divider()
                        Button("从侧边栏移除", role: .destructive) { onHideSystemCloudDrive(drive) }
                    }
                }

                // User-Added Custom Cloud Drives / Sync Directories
                ForEach(customCloudDrives) { drive in
                    let isActive = currentURI == drive.uri && activeTagFilter == nil
                    let available = drive.isAvailable
                    SidebarRowButton(
                        title: drive.name,
                        symbolName: drive.symbolName,
                        symbolColor: available ? cloudDriveColor(for: drive.kind) : FolioColors.textTertiary,
                        isActive: isActive,
                        onTap: { handleSidebarNavigation(drive.uri) },
                        trailing: {
                            if !available {
                                Text("未挂载")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(isActive ? Color.white.opacity(0.9) : FolioColors.textTertiary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        Capsule().fill(
                                            isActive ? Color.white.opacity(0.2) : FolioColors.hover
                                        )
                                    )
                            }
                        }
                    )
                    .help(available ? drive.uri.displayPath : "\(drive.uri.displayPath)（当前未挂载或路径不存在）")
                    .contextMenu {
                        Button("在新标签页中打开") { onOpenInNewTab(drive.uri) }
                        Button("在双栏另一侧打开") { onOpenInOtherPane(drive.uri) }
                        Divider()
                        Button("复制绝对路径") { copyToPasteboard(drive.uri.displayPath) }
                        Divider()
                        Button("编辑云盘…") { onEditCloudDrive(drive) }
                        Button("移除云盘", role: .destructive) { onDeleteCloudDrive(drive) }
                    }
                }
            }
        }
    }

    private func cloudDriveColor(for kind: CloudDriveKind) -> Color {
        switch kind {
        case .iCloud: return Color(nsColor: .systemCyan)
        case .googleDrive: return Color(nsColor: .systemGreen)
        case .oneDrive: return Color(nsColor: .systemBlue)
        case .dropbox: return Color(nsColor: .systemIndigo)
        case .box: return Color(nsColor: .systemBlue)
        case .pCloud: return Color(nsColor: .systemTeal)
        case .jianguoyun: return Color(nsColor: .systemOrange)
        case .baiduNetdisk: return Color(nsColor: .systemBlue)
        case .aliyunDrive: return Color(nsColor: .systemIndigo)
        case .cloud115: return Color(nsColor: .systemBlue)
        case .quark: return Color(nsColor: .systemPurple)
        case .custom: return Color(nsColor: .systemTeal)
        }
    }

    private func cloudDriveTooltip(_ drive: CloudDriveItem) -> String {
        if let sub = drive.subtitle, !sub.isEmpty {
            return "\(drive.name) (\(sub))\n\(drive.uri.displayPath)"
        }
        return drive.uri.displayPath
    }

    // MARK: - Section 4: Remote Connections (VFS)

    private var remotesSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                SidebarSectionHeader(title: "远程连接", isExpanded: $isRemotesExpanded)

                Button {
                    onAddRemote()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 18, height: 18)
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
                        HStack(spacing: 7) {
                            Image(systemName: "plus.circle")
                                .font(.system(size: 14.5))
                                .foregroundStyle(FolioColors.remoteBadge)
                            Text("添加 SFTP / WebDAV / S3…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(FolioColors.textSecondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .frame(height: metrics.sidebarRowHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(FolioColors.borderStrong, style: StrokeStyle(lineWidth: 0.75, dash: [3.5, 3.5]))
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(remoteBookmarks) { bookmark in
                        let isActive = currentURI.isRemote && currentURI.host == bookmark.id.uuidString && activeTagFilter == nil
                        let isConnected = connectedRemoteIDs.contains(bookmark.id) || isActive
                        SidebarRowButton(
                            title: bookmark.name,
                            symbolName: FolioIcons.symbolName(for: bookmark.protocolType.fileScheme),
                            symbolColor: FolioColors.remoteBadge,
                            isActive: isActive,
                            onTap: { handleSidebarNavigation(bookmark.rootURI) },
                            trailing: {
                                HStack(spacing: 5) {
                                    if isConnected {
                                        Circle()
                                            .fill(isActive ? Color.white : FolioColors.gitAdded)
                                            .frame(width: 6, height: 6)
                                            .help("已连接")
                                    }
                                    Text(bookmark.protocolType.rawValue.uppercased())
                                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                                        .foregroundStyle(isActive ? Color.white : FolioColors.remoteBadge)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule().fill(
                                                isActive
                                                    ? Color.white.opacity(0.22)
                                                    : FolioColors.remoteBadge.opacity(0.14)
                                            )
                                        )
                                    if isConnected {
                                        Button {
                                            onDisconnectRemote(bookmark)
                                        } label: {
                                            Image(systemName: "eject.fill")
                                                .font(.system(size: 10))
                                                .foregroundStyle(isActive ? Color.white.opacity(0.92) : FolioColors.textSecondary)
                                                .frame(width: 18, height: 18)
                                        }
                                        .buttonStyle(.plain)
                                        .help("断开「\(bookmark.name)」连接并释放资源")
                                    }
                                }
                            }
                        )
                        .contextMenu {
                            Button(isConnected ? "打开" : "连接") { onNavigate(bookmark.rootURI) }
                            Button(isConnected ? "在新标签页中打开" : "在新标签页中连接") { onOpenInNewTab(bookmark.rootURI) }
                            Button(isConnected ? "在双栏另一侧打开" : "在双栏另一侧连接") { onOpenInOtherPane(bookmark.rootURI) }
                            if isConnected {
                                Divider()
                                Button("断开连接（释放资源）") { onDisconnectRemote(bookmark) }
                            }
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
        VStack(alignment: .leading, spacing: 3) {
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

// MARK: - Shared High-Contrast Saturated Selection Capsule (Pure GPU SwiftUI, Zero Backdrop Layers)

private struct SidebarSelectedRowBackground: View {
    let isActive: Bool
    let isHovering: Bool

    var body: some View {
        if isActive {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(FolioColors.selectedSolid)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [FolioColors.selectedSolidTopHighlight, .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(FolioColors.selectedSolidTopHighlight, lineWidth: 0.75)
                )
                .shadow(color: FolioColors.accent.opacity(0.24), radius: 5, y: 1.5)
        } else {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isHovering ? FolioColors.hover : Color.clear)
        }
    }
}

// MARK: - Refined Collapsible Section Header

private struct SidebarSectionHeader: View {
    @Environment(\.folioDensity) private var density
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
                    .font(FolioTypography.sectionHeader(density))
                    .foregroundStyle(isHovering ? FolioColors.textPrimary : FolioColors.textSecondary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FolioColors.textSecondary.opacity(isHovering ? 1.0 : 0.7))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(FolioMotion.microSpring, value: isExpanded)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - Recursive Tree Row with Smooth Rotating Disclosure Chevron

private struct SidebarTreeNodeRow: View {
    @Environment(\.folioDensity) private var density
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
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                // Indentation & subtle vertical tree guide hairlines
                if depth > 0 {
                    HStack(spacing: 0) {
                        ForEach(0..<depth, id: \.self) { _ in
                            Rectangle()
                                .fill(
                                    isActive
                                        ? Color.white.opacity(0.35)
                                        : (isHovering ? FolioColors.treeGuideHighlighted.opacity(0.65) : FolioColors.treeGuide.opacity(0.8))
                                )
                                .frame(width: 0.75)
                                .padding(.leading, 8)
                                .padding(.trailing, 7)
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
                                .scaleEffect(0.65)
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(
                                    isActive
                                        ? (isChevronHovering ? Color.white : Color.white.opacity(0.88))
                                        : (isChevronHovering ? FolioColors.textPrimary : FolioColors.textTertiary)
                                )
                                .rotationEffect(.degrees(node.isExpanded ? 90 : 0))
                                .animation(FolioMotion.microSpring, value: node.isExpanded)
                        }
                    }
                    .frame(width: 18, height: 18)
                    .background(
                        Circle()
                            .fill(
                                isChevronHovering
                                    ? (isActive ? Color.white.opacity(0.22) : FolioColors.hover)
                                    : Color.clear
                            )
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
                    HStack(spacing: 9) {
                        Image(systemName: node.symbolName)
                            .font(.system(size: metrics.sidebarIconSize))
                            .foregroundStyle(
                                isActive
                                    ? Color.white
                                    : (node.isVolumeRoot ? Color(nsColor: .systemOrange) : Color(nsColor: .systemBlue))
                            )
                            .frame(width: 20)
                        Text(node.name)
                            .font(isActive ? FolioTypography.sidebarItemActive(density) : FolioTypography.sidebarItem(density))
                            .foregroundStyle(isActive ? Color.white : FolioColors.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .frame(height: metrics.sidebarRowHeight)
            .background {
                SidebarSelectedRowBackground(isActive: isActive, isHovering: isHovering)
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
                VStack(alignment: .leading, spacing: 2.5) {
                    if node.children.isEmpty && node.hasLoadedChildren {
                        Text("空文件夹")
                            .font(.system(size: 11.5))
                            .foregroundStyle(FolioColors.textTertiary)
                            .padding(.leading, CGFloat((depth + 1) * 16 + 26))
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
    @Environment(\.folioDensity) private var density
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
            HStack(spacing: 9) {
                Image(systemName: symbolName)
                    .font(.system(size: metrics.sidebarIconSize))
                    .foregroundStyle(isActive ? Color.white : symbolColor)
                    .frame(width: 20)
                Text(title)
                    .font(isActive ? FolioTypography.sidebarItemActive(density) : FolioTypography.sidebarItem(density))
                    .foregroundStyle(isActive ? Color.white : FolioColors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                trailing()
            }
            .padding(.horizontal, 10)
            .frame(height: metrics.sidebarRowHeight)
            .background {
                SidebarSelectedRowBackground(isActive: isActive, isHovering: isHovering)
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
    @Environment(\.folioDensity) private var density
    let tag: TagColor
    let isSelected: Bool
    let height: CGFloat
    let onTap: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 9) {
                Circle()
                    .fill(FolioColors.tagColor(tag))
                    .frame(width: 12, height: 12)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                Color.white.opacity(isSelected ? 0.96 : 0.25),
                                lineWidth: isSelected ? 1.5 : 1.0
                            )
                    )
                    .frame(width: 20)
                    .scaleEffect(isHovering ? 1.12 : 1.0)
                Text(tag.localizedName)
                    .font(isSelected ? FolioTypography.sidebarItemActive(density) : FolioTypography.sidebarItem(density))
                    .foregroundStyle(isSelected ? Color.white : FolioColors.textPrimary)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.white)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: height)
            .background {
                SidebarSelectedRowBackground(isActive: isSelected, isHovering: isHovering)
            }
            .animation(FolioMotion.microSpring, value: isHovering)
            .animation(FolioMotion.snappySpring, value: isSelected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

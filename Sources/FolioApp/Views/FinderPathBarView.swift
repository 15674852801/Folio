import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FolioCore
import FolioDesignSystem

/// Native macOS Finder-style bottom Path Bar (sits directly above the status bar in each pane):
/// - Displays the complete path with ZERO middle omission (`···` / `…`) across single & dual panes
/// - External volumes start directly at the volume (`T9 › super › filework`);
///   system volume paths expand completely from the root volume (`Macintosh HD › 用户 › zhangchao › …`)
/// - Appends the single selected file/folder at the tail with its real native macOS icon
/// - Renders real `NSWorkspace` native icons on every segment (volumes, Home, Desktop, Downloads, custom folders, files)
/// - Horizontally scrollable with automatic scroll-to-tail on navigation/selection change
/// - Interactive sibling-folder dropdown chevrons (`›`), right-click Finder context menu, and `⌘L` / click-empty-space `SF Mono` inline path editing
public struct FinderPathBarView: View {
    public let currentURI: FileURI
    public let selectedItem: FileItem?
    @Binding public var isEditingPath: Bool
    public let showHiddenFiles: Bool
    public let isActivePane: Bool
    public let isDualPane: Bool

    public let onNavigate: (FileURI) -> Void
    public let onOpenSelectedItem: () -> Void
    public let onQuickLookSelectedItem: () -> Void
    public let onOpenInNewTab: (FileURI) -> Void
    public let onOpenInOtherPane: (FileURI) -> Void
    public let onCopyPath: (FileURI, Bool) -> Void
    public let onOpenInTerminal: (FileURI) -> Void
    public let onActivatePane: () -> Void

    @State private var pathDraft: String = ""
    @FocusState private var isPathInputFocused: Bool

    private static let rootVolumeDisplayName: String = {
        let name = FileManager.default.displayName(atPath: "/")
        return name.isEmpty ? "Macintosh HD" : name
    }()

    public init(
        currentURI: FileURI,
        selectedItem: FileItem?,
        isEditingPath: Binding<Bool>,
        showHiddenFiles: Bool,
        isActivePane: Bool,
        isDualPane: Bool = false,
        onNavigate: @escaping (FileURI) -> Void,
        onOpenSelectedItem: @escaping () -> Void = {},
        onQuickLookSelectedItem: @escaping () -> Void = {},
        onOpenInNewTab: @escaping (FileURI) -> Void,
        onOpenInOtherPane: @escaping (FileURI) -> Void = { _ in },
        onCopyPath: @escaping (FileURI, Bool) -> Void = { _, _ in },
        onOpenInTerminal: @escaping (FileURI) -> Void = { _ in },
        onActivatePane: @escaping () -> Void
    ) {
        self.currentURI = currentURI
        self.selectedItem = selectedItem
        self._isEditingPath = isEditingPath
        self.showHiddenFiles = showHiddenFiles
        self.isActivePane = isActivePane
        self.isDualPane = isDualPane
        self.onNavigate = onNavigate
        self.onOpenSelectedItem = onOpenSelectedItem
        self.onQuickLookSelectedItem = onQuickLookSelectedItem
        self.onOpenInNewTab = onOpenInNewTab
        self.onOpenInOtherPane = onOpenInOtherPane
        self.onCopyPath = onCopyPath
        self.onOpenInTerminal = onOpenInTerminal
        self.onActivatePane = onActivatePane
    }

    private var segments: [FinderPathSegment] {
        currentURI.finderPathSegments(
            selectedURI: selectedItem?.uri,
            selectedIsDirectory: selectedItem?.isDirectory ?? true,
            rootVolumeName: Self.rootVolumeDisplayName,
            localizedDirectoryName: { path in
                FileManager.default.displayName(atPath: path)
            },
            remoteHostDisplayName: { host in
                RemoteBookmarkStore.shared.bookmark(forHost: host)?.name ?? host
            }
        )
    }

    private var displayScheme: FileScheme {
        selectedItem?.uri.scheme ?? currentURI.scheme
    }

    private var scrollIdentity: String {
        "\(currentURI.rawValue)|\(selectedItem?.uri.rawValue ?? "")"
    }

    public var body: some View {
        Group {
            if isEditingPath {
                editablePathField
                    .padding(.horizontal, isDualPane ? 8 : 10)
                    .transition(.opacity.combined(with: .scale(scale: 0.995)))
            } else {
                finderPathStrip
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 28)
        .background(FolioColors.canvas)
        .clipped()
        .overlay(alignment: .top) {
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
    }

    // MARK: - Complete Un-truncated Finder Path Strip

    private var finderPathStrip: some View {
        let items = segments
        return HStack(spacing: 4) {
            if displayScheme != .file {
                FolioVFSBadge(scheme: displayScheme)
                    .padding(.leading, isDualPane ? 8 : 10)
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 1) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { idx, segment in
                            let isTail = (idx == items.count - 1)
                            let icon = PathBarIconCache.shared.icon(
                                for: segment,
                                selectedItem: isTail ? selectedItem : nil
                            )

                            FinderPathSegmentChip(
                                segment: segment,
                                icon: icon,
                                isTail: isTail,
                                isActivePane: isActivePane,
                                onPrimaryTap: {
                                    onActivatePane()
                                    if segment.isNavigableContainer {
                                        if NSEvent.modifierFlags.contains([.command, .option]) {
                                            onOpenInOtherPane(segment.uri)
                                        } else if NSEvent.modifierFlags.contains(.command) {
                                            onOpenInNewTab(segment.uri)
                                        } else {
                                            onNavigate(segment.uri)
                                        }
                                    } else {
                                        onOpenSelectedItem()
                                    }
                                },
                                onOpen: {
                                    onActivatePane()
                                    if segment.isNavigableContainer {
                                        onNavigate(segment.uri)
                                    } else {
                                        onOpenSelectedItem()
                                    }
                                },
                                onQuickLook: {
                                    onActivatePane()
                                    onQuickLookSelectedItem()
                                },
                                onOpenInNewTab: {
                                    onActivatePane()
                                    onOpenInNewTab(segment.uri)
                                },
                                onOpenInOtherPane: {
                                    onActivatePane()
                                    onOpenInOtherPane(segment.uri)
                                },
                                onCopyPath: { shellEscaped in
                                    onActivatePane()
                                    onCopyPath(segment.uri, shellEscaped)
                                },
                                onOpenInTerminal: {
                                    onActivatePane()
                                    onOpenInTerminal(segment.uri)
                                }
                            )
                            .id(segment.id)

                            if !isTail {
                                let nextSegment = items[idx + 1]
                                if segment.uri.isLocal && segment.isNavigableContainer && nextSegment.isNavigableContainer {
                                    PathBarSiblingChevronButton(
                                        parentURI: segment.uri,
                                        currentChildURI: nextSegment.uri,
                                        showHiddenFiles: showHiddenFiles,
                                        onSelect: { target in
                                            onActivatePane()
                                            onNavigate(target)
                                        }
                                    )
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 8.5, weight: .medium))
                                        .foregroundStyle(FolioColors.textTertiary.opacity(0.65))
                                        .frame(width: 14, height: 18)
                                }
                            }
                        }

                        // Small trailing spacer so the tail chip never hugs the right border tightly
                        Color.clear
                            .frame(width: 8, height: 26)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onActivatePane()
                                isEditingPath = true
                            }
                            .help("点击空白处或按 ⌘L 直接编辑完整路径")
                            .id("finder-path-tail-spacer")
                    }
                    .padding(.leading, displayScheme == .file ? (isDualPane ? 8 : 10) : 2)
                    .padding(.trailing, 4)
                    .frame(minHeight: 28, alignment: .center)
                }
                .folioScrollEdgeSafe()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(
                    // Clicking remaining trailing empty area beyond scroll content also edits path
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onActivatePane()
                            isEditingPath = true
                        }
                        .help("点击空白处或按 ⌘L 直接编辑完整路径")
                )
                .onAppear {
                    scrollToTail(proxy: proxy, animated: false)
                }
                .onChange(of: scrollIdentity) { _, _ in
                    scrollToTail(proxy: proxy, animated: true)
                }
                .onChange(of: isDualPane) { _, _ in
                    scrollToTail(proxy: proxy, animated: false)
                }
            }
        }
    }

    private func scrollToTail(proxy: ScrollViewProxy, animated: Bool) {
        let perform = {
            if animated {
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo("finder-path-tail-spacer", anchor: .trailing)
                }
            } else {
                proxy.scrollTo("finder-path-tail-spacer", anchor: .trailing)
            }
        }
        perform()
        DispatchQueue.main.async {
            perform()
        }
    }

    // MARK: - Inline Editable SF Mono Path Input (Cmd+L / Click Empty Area)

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
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FolioColors.accent)
            }
            .buttonStyle(.plain)
            .help("前往路径 (Return)")

            Button {
                isEditingPath = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(FolioColors.textTertiary)
            }
            .buttonStyle(.plain)
            .help("取消编辑 (Esc)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(FolioColors.canvas)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(FolioColors.accent.opacity(0.85), lineWidth: 1.0)
                )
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
            pathDraft = (parentDir as NSString).appendingPathComponent(match)
        }
    }
}

// MARK: - Finder Path Segment Chip (Real Native Icon + Un-truncated Name + Context Menu)

private struct FinderPathSegmentChip: View {
    let segment: FinderPathSegment
    let icon: NSImage
    let isTail: Bool
    let isActivePane: Bool
    let onPrimaryTap: () -> Void
    let onOpen: () -> Void
    let onQuickLook: () -> Void
    let onOpenInNewTab: () -> Void
    let onOpenInOtherPane: () -> Void
    let onCopyPath: (Bool) -> Void
    let onOpenInTerminal: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onPrimaryTap) {
            HStack(spacing: 4) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 15, height: 15)

                Text(segment.title)
                    .font(.system(size: 11.5, weight: isTail ? .semibold : .regular))
                    .foregroundStyle(
                        isTail
                            ? (isActivePane ? FolioColors.textPrimary : FolioColors.textSecondary)
                            : (isHovering ? FolioColors.textPrimary : FolioColors.textSecondary)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isHovering ? FolioColors.hover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .animation(FolioMotion.microSpring, value: isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(tooltipText)
        .contextMenu {
            if segment.isNavigableContainer {
                Button("打开「\(segment.title)」") {
                    onOpen()
                }
                Button("在新标签页中打开") {
                    onOpenInNewTab()
                }
                Button("在双栏另一侧打开") {
                    onOpenInOtherPane()
                }
                Divider()
                Button("复制绝对路径") {
                    onCopyPath(false)
                }
                Button("复制 Shell 转义路径") {
                    onCopyPath(true)
                }
                if segment.uri.isLocal {
                    Divider()
                    Button("在终端中打开") {
                        onOpenInTerminal()
                    }
                }
            } else {
                Button("打开「\(segment.title)」") {
                    onOpen()
                }
                Button("快速查看 (Quick Look)") {
                    onQuickLook()
                }
                Divider()
                Button("复制绝对路径") {
                    onCopyPath(false)
                }
                Button("复制 Shell 转义路径") {
                    onCopyPath(true)
                }
            }
        }
    }

    private var tooltipText: String {
        if segment.isNavigableContainer {
            return "\(segment.uri.displayPath)\n点击跳转 · ⌘点击新标签页打开 · 右键更多操作"
        }
        return "\(segment.uri.displayPath)\n点击打开 · 右键复制路径或快速查看"
    }
}

// MARK: - Lightweight Sibling Chevron Dropdown (Native NSMenu)

private struct PathBarSiblingChevronButton: View {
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
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(
                    isHovering
                        ? FolioColors.textPrimary
                        : FolioColors.textTertiary.opacity(0.65)
                )
                .frame(width: 14, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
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
                PathBarNativeMenuPresenter.shared.present(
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

// MARK: - Cached Native macOS Path Icon Resolver

@MainActor
final class PathBarIconCache {
    static let shared = PathBarIconCache()

    private let cache = NSCache<NSString, NSImage>()
    private lazy var genericFolderIcon: NSImage = {
        let icon = NSWorkspace.shared.icon(for: .folder)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }()

    private init() {
        cache.countLimit = 256
    }

    func icon(for segment: FinderPathSegment, selectedItem: FileItem? = nil) -> NSImage {
        if let selectedItem, selectedItem.uri == segment.uri {
            return cachedLocalOrFallback(uri: selectedItem.uri) {
                FolioIcons.nsIcon(for: selectedItem, size: 16)
            }
        }

        switch segment.role {
        case .rootVolume, .externalVolume, .folder:
            if segment.uri.isLocal {
                return cachedLocalOrFallback(uri: segment.uri) {
                    genericFolderIcon
                }
            }
            return genericFolderIcon

        case .archiveBoundary:
            if let hostPath = segment.uri.archiveHostPath,
               FileManager.default.fileExists(atPath: hostPath) {
                return cachedFileIcon(atPath: hostPath)
            }
            return FolioIcons.nsSymbolIcon(
                named: "doc.zipper",
                paletteColors: [FolioColors.nsArchiveBadge, FolioColors.nsArchiveBadge.withAlphaComponent(0.62)],
                size: 16,
                weight: .medium
            )

        case .remoteHost:
            return FolioIcons.nsSymbolIcon(
                named: FolioIcons.symbolName(for: segment.uri.scheme),
                paletteColors: [FolioColors.nsRemoteBadge, FolioColors.nsRemoteBadge.withAlphaComponent(0.62)],
                size: 16,
                weight: .medium
            )

        case .file:
            if segment.uri.isLocal {
                return cachedLocalOrFallback(uri: segment.uri) {
                    NSWorkspace.shared.icon(for: .data)
                }
            }
            let ext = segment.uri.pathExtension
            if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
                let icon = NSWorkspace.shared.icon(for: utType)
                icon.size = NSSize(width: 16, height: 16)
                return icon
            }
            let fallback = NSWorkspace.shared.icon(for: .data)
            fallback.size = NSSize(width: 16, height: 16)
            return fallback
        }
    }

    func icon(forDirectoryURI uri: FileURI) -> NSImage {
        if uri.isLocal, let path = uri.localFileURL?.path, FileManager.default.fileExists(atPath: path) {
            return cachedFileIcon(atPath: path)
        }
        if uri.isArchive {
            if (uri.archiveInnerPath ?? "").isEmpty,
               let hostPath = uri.archiveHostPath,
               FileManager.default.fileExists(atPath: hostPath) {
                return cachedFileIcon(atPath: hostPath)
            }
            return genericFolderIcon
        }
        if uri.isRemote {
            if uri.path == "/" {
                return FolioIcons.nsSymbolIcon(
                    named: FolioIcons.symbolName(for: uri.scheme),
                    paletteColors: [FolioColors.nsRemoteBadge, FolioColors.nsRemoteBadge.withAlphaComponent(0.62)],
                    size: 16,
                    weight: .medium
                )
            }
            return genericFolderIcon
        }
        return genericFolderIcon
    }

    private func cachedLocalOrFallback(uri: FileURI, fallback: () -> NSImage) -> NSImage {
        if let localPath = uri.localFileURL?.path, FileManager.default.fileExists(atPath: localPath) {
            return cachedFileIcon(atPath: localPath)
        }
        return fallback()
    }

    private func cachedFileIcon(atPath path: String) -> NSImage {
        let key = path as NSString
        if let existing = cache.object(forKey: key) {
            return existing
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 16, height: 16)
        cache.setObject(icon, forKey: key)
        return icon
    }
}

// MARK: - Native AppKit NSMenu Presenter (Sibling Folders & Parent Hierarchy Menu)

@MainActor
final class PathBarNativeMenuPresenter: NSObject {
    static let shared = PathBarNativeMenuPresenter()

    private var activeCallback: ((FileURI) -> Void)?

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
                let icon = PathBarIconCache.shared.icon(forDirectoryURI: entry.uri)
                let copy = (icon.copy() as? NSImage) ?? icon
                copy.size = NSSize(width: 15, height: 15)
                item.image = copy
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

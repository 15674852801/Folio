import SwiftUI
import AppKit
import PDFKit
import AVFoundation
import FolioCore
import FolioDesignSystem

// MARK: - Rich Inspector Preview Loader

private enum InspectorPreviewContent: Sendable {
    case idle
    case loading
    case image(NSImage, pixelSize: CGSize)
    case code(text: String, language: String)
    case markdown(raw: String)
    case pdf(url: URL, pageCount: Int)
    case media(url: URL, durationSeconds: Double, dimensions: CGSize?, isVideo: Bool)
    case generic(symbol: String, subtitle: String)
}

private enum InspectorDateFormatters {
    static let full: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "yyyy/MM/dd HH:mm"
        return df
    }()
}

// MARK: - Inspector View

public struct InspectorView: View {
    public let item: FileItem?
    public let currentDirectoryURI: FileURI
    public let currentDirectoryFolderCount: Int
    public let currentDirectoryFileCount: Int
    public let selectedCount: Int
    /// Pane refresh epoch (`PaneViewModel.refreshEpoch`), bumped after refreshes/mutations. It is
    /// part of the load identity so a same-URI refresh re-runs async loads with `forceRefresh`.
    public let refreshEpoch: UInt64
    public let router: VFSRouter

    public let onCopyAbsolutePath: (FileURI) -> Void
    public let onOpenInNewTab: (FileURI) -> Void
    public let onQuickLook: (FileItem) -> Void
    public let onToggleTag: (FileItem, TagColor) -> Void
    public let onOpenArchiveOrFolder: (FileItem) -> Void
    public let onToast: (String) -> Void

    @State private var previewContent: InspectorPreviewContent = .idle
    @State private var renderMarkdownRich = true
    @State private var sha256Hash: String?
    @State private var isComputingHash = false
    @State private var computedFolderSize: Int64?
    @State private var isComputingFolderSize = false
    @State private var currentDirectoryItem: FileItem?
    @State private var computedDirectorySize: Int64?
    @State private var isComputingDirectorySize = false
    @State private var directorySizeTask: Task<Void, Never>?
    /// Monotonic selection/directory generation; async results are applied only when their
    /// token is still current, so stale loads can never overwrite a newer selection.
    @State private var requestGate = InspectorRequestGate()
    /// Key of the most recent load that actually started; used to derive whether a key change
    /// requires a forced folder-size refresh.
    @State private var lastLoadKey: InspectorLoadKey?
    @State private var isPlayingAudio = false
    @State private var audioPlayer: AVPlayer?

    public init(
        item: FileItem?,
        currentDirectoryURI: FileURI,
        currentDirectoryFolderCount: Int = 0,
        currentDirectoryFileCount: Int = 0,
        selectedCount: Int,
        refreshEpoch: UInt64 = 0,
        router: VFSRouter = .shared,
        onCopyAbsolutePath: @escaping (FileURI) -> Void,
        onOpenInNewTab: @escaping (FileURI) -> Void,
        onQuickLook: @escaping (FileItem) -> Void,
        onToggleTag: @escaping (FileItem, TagColor) -> Void,
        onOpenArchiveOrFolder: @escaping (FileItem) -> Void,
        onToast: @escaping (String) -> Void
    ) {
        self.item = item
        self.currentDirectoryURI = currentDirectoryURI
        self.currentDirectoryFolderCount = currentDirectoryFolderCount
        self.currentDirectoryFileCount = currentDirectoryFileCount
        self.selectedCount = selectedCount
        self.refreshEpoch = refreshEpoch
        self.router = router
        self.onCopyAbsolutePath = onCopyAbsolutePath
        self.onOpenInNewTab = onOpenInNewTab
        self.onQuickLook = onQuickLook
        self.onToggleTag = onToggleTag
        self.onOpenArchiveOrFolder = onOpenArchiveOrFolder
        self.onToast = onToast
    }

    /// Full load identity: selection, current directory, same-URI content fingerprint, and pane
    /// refresh epoch. Any change re-runs `.task(id:)` and opens a new request generation.
    private var loadKey: InspectorLoadKey {
        InspectorLoadKey(item: item, directoryURI: currentDirectoryURI, refreshEpoch: refreshEpoch)
    }

    public var body: some View {
        let activeDirectoryItem = currentDirectoryItem?.uri == currentDirectoryURI ? currentDirectoryItem : nil

        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 11) {
                headerBar

                if let item {
                    previewCard(for: item)
                        .transition(.opacity)
                    titleAndMetaSection(for: item)
                    quickActionsRow(for: item)
                    absolutePathCard(for: item.uri)
                    if item.uri.isLocal {
                        tagPickerCard(for: item)
                    }
                    metadataAndHashCard(for: item)
                } else {
                    currentDirectoryHeaderCard(dirItem: activeDirectoryItem)
                    quickActionsRow(copyURI: currentDirectoryURI, openInNewTabURI: currentDirectoryURI)
                    absolutePathCard(for: currentDirectoryURI, title: "当前目录绝对路径")
                    if let dirItem = activeDirectoryItem,
                       dirItem.uri.isLocal,
                       dirItem.uri.path != "/",
                       dirItem.isWritable {
                        tagPickerCard(for: dirItem) {
                            refreshCurrentDirectoryLocalMetadata(for: dirItem.uri)
                        }
                    }
                    currentDirectoryMetadataCard(dirItem: activeDirectoryItem)
                    selectionPreviewHintCard
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 14)
        }
        .folioScrollEdgeSafe()
        .frame(minWidth: 244, idealWidth: 274, maxWidth: 340)
        .background(FolioColors.inspectorBackground)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(width: 0.5)
        }
        .animation(FolioMotion.smoothFade, value: item?.uri ?? currentDirectoryURI)
        .task(id: loadKey) {
            stopAudioPlayback()
            directorySizeTask?.cancel()
            directorySizeTask = nil

            let key = loadKey
            let previousKey = lastLoadKey
            let wasDirectorySizeActive = computedDirectorySize != nil || isComputingDirectorySize
            let directive = key.refreshDirective(
                comparedTo: previousKey,
                wasDirectorySizeActive: wasDirectorySizeActive
            )
            lastLoadKey = key

            // New selection/directory/refresh generation: every result carrying an older token is
            // stale, including results for the same URI started before a refresh epoch bump.
            let token = requestGate.begin(selectedURI: key.selectedURI, directoryURI: key.directoryURI)
            sha256Hash = nil
            isComputingHash = false
            computedFolderSize = nil
            isComputingFolderSize = false
            computedDirectorySize = nil
            isComputingDirectorySize = false
            currentDirectoryItem = nil

            if let item {
                await loadPreview(for: item, token: token)
                guard isCurrent(token) else { return }
                await loadFolderSizeIfNeeded(
                    for: item,
                    token: token,
                    forceRefresh: directive.forceSizeRefresh
                )
            } else {
                previewContent = .idle
                await loadCurrentDirectoryMetadata(
                    for: currentDirectoryURI,
                    token: token,
                    forceRefresh: directive.forceSizeRefresh,
                    recomputeDirectorySize: directive.recomputeDirectorySize
                )
            }
        }
        .onDisappear {
            stopAudioPlayback()
            directorySizeTask?.cancel()
            directorySizeTask = nil
            // Invalidate in-flight results so nothing writes state while the inspector is away.
            requestGate.invalidate()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack {
            Text("检查器与增强预览")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(FolioColors.textSecondary)
            Spacer()
            if let item {
                Button {
                    onQuickLook(item)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "eye")
                            .font(.system(size: 10))
                        Text("Space")
                            .font(FolioTypography.monoPath(10))
                    }
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 6, verticalPadding: 3))
                .help("调用 macOS 原生 Quick Look 预览")
            } else {
                Text("当前目录")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(FolioColors.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(FolioColors.accentSoft)
                    )
            }
        }
    }

    // MARK: - Rich Preview Box

    @ViewBuilder
    private func previewCard(for item: FileItem) -> some View {
        switch previewContent {
        case .idle, .loading:
            ZStack {
                previewContainerShape
                ProgressView()
                    .controlSize(.small)
            }
            .frame(height: 152)

        case .image(let nsImage, let pixelSize):
            ZStack(alignment: .bottomLeading) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 164)
                    .padding(6)
                    .frame(maxWidth: .infinity, minHeight: 148)
                    .background(FolioColors.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.6)
                    )

                if pixelSize.width > 0 && pixelSize.height > 0 {
                    Text("\(Int(pixelSize.width)) × \(Int(pixelSize.height))")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.black.opacity(0.56)))
                        .padding(8)
                }
            }

        case .code(let text, let language):
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(language.uppercased())
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(FolioColors.accent)
                    Spacer()
                    Text("\(text.components(separatedBy: .newlines).count) 行")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(FolioColors.canvasAlt)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(FolioColors.borderSubtle).frame(height: 1)
                }

                ScrollView([.vertical, .horizontal], showsIndicators: true) {
                    Text(SyntaxHighlighter.highlight(text, language: language))
                        .font(FolioTypography.monoPath(11))
                        .lineSpacing(2.5)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
            }
            .frame(height: 168)
            .background(FolioColors.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
            )

        case .markdown(let raw):
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("MARKDOWN")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(FolioColors.accent)
                    Spacer()
                    Button {
                        renderMarkdownRich.toggle()
                    } label: {
                        Text(renderMarkdownRich ? "看源码" : "看渲染")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(FolioColors.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(FolioColors.hover))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(FolioColors.canvasAlt)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(FolioColors.borderSubtle).frame(height: 1)
                }

                ScrollView(.vertical, showsIndicators: true) {
                    if renderMarkdownRich {
                        MarkdownRenderedPreview(raw: raw)
                            .padding(9)
                    } else {
                        Text(raw)
                            .font(FolioTypography.monoPath(11))
                            .foregroundStyle(FolioColors.textSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                }
            }
            .frame(height: 168)
            .background(FolioColors.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
            )

        case .pdf(let url, let pageCount):
            ZStack(alignment: .bottomTrailing) {
                InspectorPDFThumbnailView(url: url)
                    .frame(height: 168)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(FolioColors.borderSubtle, lineWidth: 1)
                    )
                Text("\(pageCount) 页 PDF")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.black.opacity(0.6)))
                    .padding(8)
            }

        case .media(let url, let durationSeconds, let dims, let isVideo):
            VStack(spacing: 8) {
                Image(systemName: isVideo ? "film.fill" : "waveform")
                    .font(.system(size: 34))
                    .foregroundStyle(isVideo ? Color(nsColor: .systemPurple) : Color(nsColor: .systemPink))
                Text(formatDuration(durationSeconds) + (dims.map { " · \(Int($0.width))×\(Int($0.height))" } ?? ""))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(FolioColors.textSecondary)
                Button {
                    toggleAudioPlayback(url: url)
                } label: {
                    Label(isPlayingAudio ? "暂停试听" : "快捷播放", systemImage: isPlayingAudio ? "pause.fill" : "play.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(GlassCapsuleStyle(isActive: isPlayingAudio, horizontalPadding: 12, verticalPadding: 4))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 142)
            .background(FolioColors.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
            )

        case .generic(let symbol, let subtitle):
            VStack(spacing: 8) {
                if item.uri.isLocal, let localURL = item.uri.localFileURL {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: localURL.path))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 56, height: 56)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 40))
                        .foregroundStyle(FolioIcons.symbolColor(for: item))
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(FolioColors.textTertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 136)
            .background(FolioColors.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
            )
        }
    }

    private var previewContainerShape: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(FolioColors.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
            )
    }

    // MARK: - Title & Summary

    private func titleAndMetaSection(for item: FileItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                if let git = item.gitStatus {
                    FolioGitBadge(status: git)
                }
            }

            HStack(spacing: 5) {
                Text(displaySizeText(for: item))
                Text("·")
                Text(item.typeDescription)
                if selectedCount > 1 {
                    Text("· 已选 \(selectedCount) 项")
                        .foregroundStyle(FolioColors.accent)
                }
            }
            .font(FolioTypography.metadata())
            .foregroundStyle(FolioColors.textSecondary)

            if let mod = item.modifiedAt {
                Text("修改于 \(InspectorDateFormatters.full.string(from: mod))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(FolioColors.textTertiary)
            }
        }
    }

    private func displaySizeText(for item: FileItem) -> String {
        if let size = item.size {
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        if let folderSize = computedFolderSize {
            return ByteCountFormatter.string(fromByteCount: folderSize, countStyle: .file)
        }
        if isComputingFolderSize {
            return "计算中…"
        }
        return "—"
    }

    // MARK: - Quick Actions

    private func quickActionsRow(for item: FileItem) -> some View {
        let targetURI: FileURI
        if item.isDirectory {
            targetURI = item.uri
        } else if item.isArchive, let local = item.uri.localFileURL {
            targetURI = FileURI.archive(filePath: local.path, innerPath: "")
        } else {
            targetURI = currentDirectoryURI
        }
        return quickActionsRow(copyURI: item.uri, openInNewTabURI: targetURI)
    }

    private func quickActionsRow(copyURI: FileURI, openInNewTabURI: FileURI) -> some View {
        HStack(spacing: 6) {
            Button {
                onCopyAbsolutePath(copyURI)
            } label: {
                Label("复制绝对路径", systemImage: "doc.on.doc")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(GlassCapsuleStyle(isActive: true, horizontalPadding: 8, verticalPadding: 6))

            Button {
                onOpenInNewTab(openInNewTabURI)
            } label: {
                Label("新标签打开", systemImage: "plus.square.on.square")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(GlassCapsuleStyle(isActive: false, horizontalPadding: 8, verticalPadding: 6))
        }
    }

    // MARK: - Absolute Path Box

    private func absolutePathCard(for uri: FileURI, title: String = "完整绝对路径") -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(FolioColors.textTertiary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(uri.shellEscapedPath, forType: .string)
                    onToast("已复制 Shell 转义路径")
                } label: {
                    Text("Shell 转义")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(FolioColors.accent)
                }
                .buttonStyle(.plain)
            }
            Text(uri.displayPath)
                .font(FolioTypography.monoPath(11))
                .foregroundStyle(FolioColors.textSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(FolioColors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                )
        )
    }

    // MARK: - Native Tag Picker

    private func tagPickerCard(for item: FileItem, afterToggle: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("原生彩色标签（点击切换）")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(FolioColors.textTertiary)

            FolioTagPickerStrip(selectedTags: item.tags) { tag in
                onToggleTag(item, tag)
                afterToggle?()
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(FolioColors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                )
        )
    }

    // MARK: - Metadata, POSIX Permissions, SHA-256 & VFS Info

    private func metadataAndHashCard(for item: FileItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            metaRow(label: "权限", value: item.formattedPermissions, isMono: true)
            if let owner = item.ownerName, !owner.isEmpty {
                metaRow(label: "所有者", value: "\(owner)\(item.groupName.map { ":\($0)" } ?? "")", isMono: true)
            }
            if let created = item.createdAt {
                metaRow(label: "创建时间", value: InspectorDateFormatters.full.string(from: created), isMono: false)
            }
            if let target = item.symlinkTarget {
                metaRow(label: "链接目标", value: target, isMono: true)
            }
            if item.iCloudStatus != .notApplicable {
                metaRow(label: "iCloud", value: item.iCloudStatus.localizedLabel, isMono: false)
            }
            metaRow(label: "来源引擎", value: "\(item.uri.scheme.rawValue.uppercased()) VFS", isMono: true)

            if !item.isDirectory {
                Divider()
                    .background(FolioColors.borderSubtle)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("SHA-256")
                            .font(.system(size: 11))
                            .foregroundStyle(FolioColors.textTertiary)
                        Spacer()
                        if isComputingHash {
                            ProgressView()
                                .controlSize(.mini)
                        } else if let hash = sha256Hash {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(hash, forType: .string)
                                onToast("已复制 SHA-256 哈希")
                            } label: {
                                Text("复制哈希")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(FolioColors.accent)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                computeSHA256(for: item)
                            } label: {
                                Text("计算 SHA-256")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(FolioColors.accent)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if let hash = sha256Hash {
                        Text(hash)
                            .font(FolioTypography.monoPath(10))
                            .foregroundStyle(FolioColors.textSecondary)
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                }
            }

            if item.isArchive {
                Button {
                    onOpenArchiveOrFolder(item)
                } label: {
                    Label("以虚拟文件夹直读浏览压缩包", systemImage: "doc.zipper")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(GlassCapsuleStyle(isActive: false, horizontalPadding: 10, verticalPadding: 5))
                .padding(.top, 2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(FolioColors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                )
        )
    }

    private func metaRow(label: String, value: String, isMono: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(FolioColors.textTertiary)
            Spacer(minLength: 8)
            Text(value)
                .font(isMono ? FolioTypography.monoPath(11) : FolioTypography.metadata())
                .foregroundStyle(FolioColors.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    // MARK: - Current Directory Fallback (No Item Selected)

    private func currentDirectoryHeaderCard(dirItem: FileItem?) -> some View {
        let totalCount = currentDirectoryFolderCount + currentDirectoryFileCount
        let typeLabel: String = {
            if let desc = dirItem?.typeDescription, !desc.isEmpty {
                return desc
            }
            if currentDirectoryURI.isArchive {
                return "压缩包目录"
            }
            if currentDirectoryURI.isRemote {
                return currentDirectoryURI.scheme.rawValue.uppercased()
            }
            return "文件夹"
        }()

        return HStack(spacing: 11) {
            currentDirectoryIconView
                .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                Text(currentDirectoryDisplayName(dirItem: dirItem))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineLimit(2)
                    .textSelection(.enabled)

                HStack(spacing: 5) {
                    Text(totalCount == 0 ? "空目录" : "共 \(totalCount) 项")
                    Text("·")
                    Text(typeLabel)
                }
                .font(FolioTypography.metadata())
                .foregroundStyle(FolioColors.textSecondary)
                .lineLimit(1)

                if let mod = dirItem?.modifiedAt {
                    Text("修改于 \(InspectorDateFormatters.full.string(from: mod))")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(FolioColors.textTertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(FolioColors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                )
        )
    }

    @ViewBuilder
    private var currentDirectoryIconView: some View {
        if currentDirectoryURI.isLocal, let localURL = currentDirectoryURI.localFileURL {
            Image(nsImage: NSWorkspace.shared.icon(forFile: localURL.path))
                .resizable()
                .scaledToFit()
        } else if currentDirectoryURI.isArchive {
            Image(systemName: "doc.zipper")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(FolioColors.archiveBadge)
        } else if currentDirectoryURI.isRemote {
            Image(systemName: FolioIcons.symbolName(for: currentDirectoryURI.scheme))
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(FolioColors.remoteBadge)
        } else {
            Image(systemName: "folder.fill")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(FolioColors.accent)
        }
    }

    private func currentDirectoryDisplayName(dirItem: FileItem?) -> String {
        if currentDirectoryURI.isLocal {
            if currentDirectoryURI.path == "/" {
                let rootName = FileManager.default.displayName(atPath: "/")
                return rootName.isEmpty ? "Macintosh HD" : rootName
            }
            return dirItem?.name ?? currentDirectoryURI.lastPathComponent
        }
        if currentDirectoryURI.isArchive {
            if let inner = currentDirectoryURI.archiveInnerPath, !inner.isEmpty {
                return (inner as NSString).lastPathComponent
            }
            if let host = currentDirectoryURI.archiveHostPath {
                return (host as NSString).lastPathComponent
            }
            return "压缩包"
        }
        if currentDirectoryURI.isRemote {
            if currentDirectoryURI.path == "/" {
                if let host = currentDirectoryURI.host,
                   let bookmark = RemoteBookmarkStore.shared.bookmark(forHost: host) {
                    return bookmark.name
                }
                return currentDirectoryURI.host ?? currentDirectoryURI.scheme.rawValue.uppercased()
            }
            return currentDirectoryURI.lastPathComponent
        }
        return currentDirectoryURI.lastPathComponent
    }

    private func currentDirectoryMetadataCard(dirItem: FileItem?) -> some View {
        let totalCount = currentDirectoryFolderCount + currentDirectoryFileCount
        let countDetail: String = {
            if totalCount == 0 {
                return "空目录"
            }
            if currentDirectoryFolderCount > 0 && currentDirectoryFileCount > 0 {
                return "\(currentDirectoryFolderCount) 文件夹、\(currentDirectoryFileCount) 文件"
            }
            if currentDirectoryFolderCount > 0 {
                return "\(currentDirectoryFolderCount) 个文件夹"
            }
            return "\(currentDirectoryFileCount) 个文件"
        }()

        return VStack(alignment: .leading, spacing: 7) {
            metaRow(label: "包含项目", value: countDetail, isMono: false)
            if let dirItem {
                metaRow(label: "权限", value: dirItem.formattedPermissions, isMono: true)
                if let owner = dirItem.ownerName, !owner.isEmpty {
                    metaRow(label: "所有者", value: "\(owner)\(dirItem.groupName.map { ":\($0)" } ?? "")", isMono: true)
                }
                if let created = dirItem.createdAt {
                    metaRow(label: "创建时间", value: InspectorDateFormatters.full.string(from: created), isMono: false)
                }
                if let target = dirItem.symlinkTarget {
                    metaRow(label: "链接目标", value: target, isMono: true)
                }
                if dirItem.iCloudStatus != .notApplicable {
                    metaRow(label: "iCloud", value: dirItem.iCloudStatus.localizedLabel, isMono: false)
                }
            }
            metaRow(label: "来源引擎", value: "\(currentDirectoryURI.scheme.rawValue.uppercased()) VFS", isMono: true)

            if currentDirectoryURI.isLocal {
                Divider()
                    .background(FolioColors.borderSubtle)
                HStack {
                    Text("目录大小")
                        .font(.system(size: 11))
                        .foregroundStyle(FolioColors.textTertiary)
                    Spacer()
                    if isComputingDirectorySize {
                        ProgressView()
                            .controlSize(.mini)
                    } else if let size = computedDirectorySize {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(FolioTypography.metadata())
                            .foregroundStyle(FolioColors.textPrimary)
                            .textSelection(.enabled)
                    } else {
                        Button {
                            computeCurrentDirectorySize()
                        } label: {
                            Text("计算目录大小")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(FolioColors.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(FolioColors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                )
        )
    }

    private var selectionPreviewHintCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 13))
                .foregroundStyle(FolioColors.textTertiary)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("选择任意文件或文件夹")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(FolioColors.textSecondary)
                Text("可实时预览图片、代码高亮、Markdown、PDF、权限与 SHA-256")
                    .font(.system(size: 10.5))
                    .foregroundStyle(FolioColors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(FolioColors.canvasAlt)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(FolioColors.borderSubtle, lineWidth: 0.5)
                )
        )
    }

    // MARK: - Async Loaders

    /// True when `token` still belongs to the latest selection/directory generation. Every
    /// async completion must pass this check before writing any `@State`.
    private func isCurrent(_ token: InspectorRequestToken) -> Bool {
        requestGate.isCurrent(token)
    }

    private func loadPreview(for item: FileItem?, token: InspectorRequestToken) async {
        guard isCurrent(token), !Task.isCancelled else { return }
        guard let item else {
            previewContent = .idle
            return
        }
        if item.isDirectory {
            previewContent = .generic(symbol: FolioIcons.symbolName(for: item), subtitle: "文件夹 · \(item.uri.scheme.rawValue.uppercased())")
            return
        }
        if item.isArchive {
            previewContent = .generic(symbol: "doc.zipper", subtitle: "压缩包 · 双击直读内容")
            return
        }

        previewContent = .loading
        let ext = item.fileExtension.lowercased()
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "ico"]
        let markdownExts: Set<String> = ["md", "markdown"]
        let codeExts: Set<String> = [
            "swift", "rs", "go", "py", "js", "ts", "tsx", "jsx", "c", "cpp", "cc", "h", "hpp",
            "java", "kt", "rb", "php", "sh", "zsh", "bash", "json", "yaml", "yml", "toml",
            "xml", "plist", "html", "css", "scss", "sql", "txt", "log", "conf", "ini", "env", "dockerfile"
        ]
        let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm"]
        let audioExts: Set<String> = ["mp3", "m4a", "wav", "aac", "flac", "aiff"]

        // Avoid auto-downloading huge remote files just for preview
        if !item.uri.isLocal, let size = item.size, size > 12 * 1024 * 1024 {
            previewContent = .generic(symbol: FolioIcons.symbolName(for: item), subtitle: "远程文件较大（按 Space 按需预览）")
            return
        }

        do {
            let localURL: URL
            if let direct = item.uri.localFileURL {
                localURL = direct
            } else if imageExts.contains(ext) || markdownExts.contains(ext) || codeExts.contains(ext) || ext == "pdf" {
                localURL = try await router.materializeToLocalTemp(uri: item.uri)
            } else {
                previewContent = .generic(symbol: FolioIcons.symbolName(for: item), subtitle: item.typeDescription)
                return
            }

            // Materializing a remote file suspends; re-check before doing further work or writes.
            guard isCurrent(token), !Task.isCancelled else { return }

            if imageExts.contains(ext) {
                let loaded = await Task.detached(priority: .userInitiated) { () -> (NSImage, CGSize)? in
                    guard let img = NSImage(contentsOf: localURL) else { return nil }
                    let rep = img.representations.first
                    let pxSize = CGSize(width: rep?.pixelsWide ?? Int(img.size.width), height: rep?.pixelsHigh ?? Int(img.size.height))
                    return (img, pxSize)
                }.value
                guard isCurrent(token), !Task.isCancelled else { return }
                if let (img, pxSize) = loaded {
                    previewContent = .image(img, pixelSize: pxSize)
                } else {
                    previewContent = .generic(symbol: "photo", subtitle: item.typeDescription)
                }
            } else if ext == "pdf" {
                let pages = await Task.detached(priority: .userInitiated) {
                    PDFDocument(url: localURL)?.pageCount ?? 0
                }.value
                guard isCurrent(token), !Task.isCancelled else { return }
                if pages > 0 {
                    previewContent = .pdf(url: localURL, pageCount: pages)
                } else {
                    previewContent = .generic(symbol: "doc.richtext", subtitle: "PDF 文稿")
                }
            } else if markdownExts.contains(ext) {
                let text = await readTextPrefix(url: localURL, maxBytes: 48 * 1024)
                guard isCurrent(token), !Task.isCancelled else { return }
                previewContent = .markdown(raw: text)
            } else if codeExts.contains(ext) || item.name.lowercased() == "dockerfile" || item.name.lowercased() == "makefile" {
                let text = await readTextPrefix(url: localURL, maxBytes: 48 * 1024)
                guard isCurrent(token), !Task.isCancelled else { return }
                previewContent = .code(text: text, language: ext.isEmpty ? "text" : ext)
            } else if videoExts.contains(ext) || audioExts.contains(ext) {
                let isVideo = videoExts.contains(ext)
                let asset = AVURLAsset(url: localURL)
                let duration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
                var dims: CGSize?
                if isVideo, let track = try? await asset.loadTracks(withMediaType: .video).first {
                    dims = try? await track.load(.naturalSize)
                }
                guard isCurrent(token), !Task.isCancelled else { return }
                previewContent = .media(
                    url: localURL,
                    durationSeconds: duration.isFinite ? duration : 0,
                    dimensions: dims,
                    isVideo: isVideo
                )
            } else {
                previewContent = .generic(symbol: FolioIcons.symbolName(for: item), subtitle: item.typeDescription)
            }
        } catch {
            guard isCurrent(token), !Task.isCancelled else { return }
            previewContent = .generic(symbol: FolioIcons.symbolName(for: item), subtitle: item.typeDescription)
        }
    }

    private func loadCurrentDirectoryMetadata(
        for uri: FileURI,
        token: InspectorRequestToken,
        forceRefresh: Bool,
        recomputeDirectorySize: Bool
    ) async {
        guard isCurrent(token), !Task.isCancelled else { return }
        if uri.isLocal, let localURL = uri.localFileURL {
            let loaded = await Task.detached(priority: .userInitiated) {
                LocalFileProvider.buildFileItem(from: localURL)
            }.value
            guard isCurrent(token), !Task.isCancelled else { return }
            currentDirectoryItem = loaded

            if recomputeDirectorySize {
                // The refresh epoch changed while a directory size was displayed/computed for
                // this directory: recompute with `forceRefresh` under the new token instead of
                // clearing to the manual button or serving a stale cached value.
                computeCurrentDirectorySize(forceRefresh: true, token: token)
                return
            }

            // On a forced refresh the cached size must not be served; passing forceRefresh also
            // evicts any stale entry so the next read recomputes.
            if let cached = await FolderSizeCalculator.shared.cachedSize(for: uri, forceRefresh: forceRefresh) {
                guard isCurrent(token), !Task.isCancelled else { return }
                computedDirectorySize = cached
            }
        } else if uri.isArchive {
            let loaded = try? await router.metadata(for: uri)
            guard isCurrent(token), !Task.isCancelled else { return }
            currentDirectoryItem = loaded
        } else {
            currentDirectoryItem = nil
        }
    }

    private func refreshCurrentDirectoryLocalMetadata(for uri: FileURI) {
        guard uri == currentDirectoryURI, uri.isLocal, let localURL = uri.localFileURL else { return }
        if let updated = LocalFileProvider.buildFileItem(from: localURL) {
            currentDirectoryItem = updated
        }
    }

    /// Computes the current directory's recursive size. Manual button invocations use the
    /// current request token without forcing; a refresh-epoch change calls this with
    /// `forceRefresh: true` and the new generation's token.
    private func computeCurrentDirectorySize(
        forceRefresh: Bool = false,
        token: InspectorRequestToken? = nil
    ) {
        let targetURI = currentDirectoryURI
        guard targetURI.isLocal,
              let token = token ?? requestGate.current,
              token.directoryURI == targetURI else { return }
        directorySizeTask?.cancel()
        isComputingDirectorySize = true
        directorySizeTask = Task {
            let computed = try? await FolderSizeCalculator.shared.size(for: targetURI, forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                // Only apply/clear flags when this is still the active selection generation;
                // a cancelled/deselected task must not flip the spinner of a newer selection.
                guard self.requestGate.isCurrent(token) else { return }
                self.computedDirectorySize = computed
                self.isComputingDirectorySize = false
            }
        }
    }

    private func loadFolderSizeIfNeeded(
        for item: FileItem?,
        token: InspectorRequestToken,
        forceRefresh: Bool
    ) async {
        guard isCurrent(token), !Task.isCancelled else { return }
        guard let item, item.isDirectory, item.uri.isLocal, item.size == nil else { return }
        // `forceRefresh` (epoch bump or same-URI size/mtime change) bypasses the cache entirely so
        // deep in-place changes that did not touch the directory's own mtime are recomputed.
        let cached: Int64? = forceRefresh
            ? nil
            : await FolderSizeCalculator.shared.cachedSize(for: item.uri)
        if let cached {
            guard isCurrent(token), !Task.isCancelled else { return }
            computedFolderSize = cached
            return
        }
        guard isCurrent(token), !Task.isCancelled else { return }
        isComputingFolderSize = true
        let computed = try? await FolderSizeCalculator.shared.size(for: item.uri, forceRefresh: forceRefresh)
        // Stale tasks return without touching `isComputingFolderSize`: the newer generation
        // owns the flag (its prefix already reset it).
        guard isCurrent(token), !Task.isCancelled else { return }
        if let computed {
            computedFolderSize = computed
        }
        isComputingFolderSize = false
    }

    private func computeSHA256(for item: FileItem) {
        guard let token = requestGate.current,
              token.selectedURI == item.uri,
              token.directoryURI == currentDirectoryURI else { return }
        isComputingHash = true
        let targetURI = item.uri
        Task {
            do {
                let digest = try await FileHashCalculator.sha256(for: targetURI, router: router)
                await MainActor.run {
                    guard self.item?.uri == targetURI, self.requestGate.isCurrent(token) else { return }
                    self.sha256Hash = digest
                    self.isComputingHash = false
                }
            } catch {
                await MainActor.run {
                    guard self.item?.uri == targetURI, self.requestGate.isCurrent(token) else { return }
                    self.isComputingHash = false
                    self.onToast("计算 SHA-256 失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func readTextPrefix(url: URL, maxBytes: Int) async -> String {
        await Task.detached(priority: .userInitiated) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
            if let utf8 = String(data: data, encoding: .utf8) {
                return utf8
            }
            return String(decoding: data, as: UTF8.self)
        }.value
    }

    private func toggleAudioPlayback(url: URL) {
        if isPlayingAudio {
            stopAudioPlayback()
        } else {
            let player = AVPlayer(url: url)
            audioPlayer = player
            player.play()
            isPlayingAudio = true
        }
    }

    private func stopAudioPlayback() {
        audioPlayer?.pause()
        audioPlayer = nil
        isPlayingAudio = false
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

// MARK: - PDFKit Thumbnail Bridge

private struct InspectorPDFThumbnailView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePage
        view.displaysPageBreaks = false
        view.backgroundColor = .clear
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document?.documentURL != url {
            nsView.document = PDFDocument(url: url)
        }
    }
}

// MARK: - Lightweight Markdown Rendered View

private struct MarkdownRenderedPreview: View {
    let raw: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(raw.components(separatedBy: .newlines).prefix(60).enumerated()), id: \.offset) { _, line in
                renderLine(line)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func renderLine(_ line: String) -> some View {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("### ") {
            Text(trimmed.dropFirst(4))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(FolioColors.textPrimary)
        } else if trimmed.hasPrefix("## ") {
            Text(trimmed.dropFirst(3))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(FolioColors.textPrimary)
        } else if trimmed.hasPrefix("# ") {
            Text(trimmed.dropFirst(2))
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(FolioColors.textPrimary)
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            HStack(alignment: .top, spacing: 5) {
                Text("•")
                    .foregroundStyle(FolioColors.accent)
                inlineMarkdown(String(trimmed.dropFirst(2)))
            }
            .font(.system(size: 11.5))
        } else if trimmed.isEmpty {
            Spacer().frame(height: 3)
        } else {
            inlineMarkdown(line)
                .font(.system(size: 11.5))
        }
    }

    private func inlineMarkdown(_ text: String) -> Text {
        if let attr = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attr).foregroundStyle(FolioColors.textSecondary)
        }
        return Text(text).foregroundStyle(FolioColors.textSecondary)
    }
}

// MARK: - Native Syntax Highlighter (Zero External Dependencies)

private enum SyntaxHighlighter {
    private static let keywords: Set<String> = [
        "import", "struct", "class", "actor", "enum", "protocol", "extension", "func", "let", "var",
        "public", "private", "internal", "fileprivate", "open", "static", "final", "override",
        "async", "await", "throws", "try", "catch", "throw", "return", "guard", "if", "else",
        "switch", "case", "default", "for", "in", "while", "repeat", "break", "continue", "self",
        "Self", "init", "deinit", "nil", "true", "false", "where", "some", "any", "mutating",
        "const", "function", "export", "from", "def", "lambda", "yield", "async", "package",
        "type", "interface", "fn", "pub", "impl", "match", "use", "mod", "crate"
    ]

    static func highlight(_ source: String, language: String) -> AttributedString {
        let previewText = String(source.prefix(4000))
        var result = AttributedString()
        let lines = previewText.components(separatedBy: .newlines)

        for (lineIdx, line) in lines.enumerated() {
            if lineIdx > 0 {
                result.append(AttributedString("\n"))
            }
            result.append(highlightLine(line, language: language))
        }
        return result
    }

    private static func highlightLine(_ line: String, language: String) -> AttributedString {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("//") || (["py", "sh", "zsh", "bash", "yaml", "yml", "toml"].contains(language) && trimmed.hasPrefix("#")) {
            var comment = AttributedString(line)
            comment.foregroundColor = FolioColors.textTertiary
            return comment
        }

        var output = AttributedString()
        var current = ""
        var inString = false
        var quoteChar: Character = "\""
        var escaped = false

        func flushPlain() {
            guard !current.isEmpty else { return }
            var token = AttributedString(current)
            if keywords.contains(current) {
                token.foregroundColor = Color(nsColor: .systemPink)
            } else if current.hasPrefix("@") {
                token.foregroundColor = Color(nsColor: .systemPurple)
            } else if Double(current) != nil {
                token.foregroundColor = Color(nsColor: .systemBlue)
            } else if let first = current.first, first.isUppercase, current.count > 1 {
                token.foregroundColor = Color(nsColor: .systemTeal)
            } else {
                token.foregroundColor = FolioColors.textPrimary
            }
            output.append(token)
            current = ""
        }

        for ch in line {
            if inString {
                current.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == quoteChar {
                    var strAttr = AttributedString(current)
                    strAttr.foregroundColor = Color(nsColor: .systemOrange)
                    output.append(strAttr)
                    current = ""
                    inString = false
                }
            } else if ch == "\"" || ch == "'" {
                flushPlain()
                inString = true
                quoteChar = ch
                current.append(ch)
            } else if ch.isLetter || ch.isNumber || ch == "_" || ch == "@" {
                current.append(ch)
            } else {
                flushPlain()
                var punct = AttributedString(String(ch))
                punct.foregroundColor = FolioColors.textSecondary
                output.append(punct)
            }
        }

        if inString {
            var strAttr = AttributedString(current)
            strAttr.foregroundColor = Color(nsColor: .systemOrange)
            output.append(strAttr)
        } else {
            flushPlain()
        }

        return output
    }
}

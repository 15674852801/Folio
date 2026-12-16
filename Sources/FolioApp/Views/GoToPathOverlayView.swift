import SwiftUI
import AppKit
import FolioCore
import FolioDesignSystem

/// Minimal centered floating overlay for `⌘⇧G` / `⌘L` Go-To-Path & File-Locate.
/// Styled to match `CommandPaletteView` with Liquid Glass surface, SF Mono input,
/// automatic select-all on open, clipboard path detection, live path-type banner,
/// nonexistent-path nearest-ancestor fallback, and real-time local path completions.
public struct GoToPathOverlayView: View {
    public let currentDirectoryURI: FileURI
    public let showHiddenFiles: Bool
    /// Executes the jump. Returns `true` when navigation/location succeeded and overlay should dismiss.
    public let onExecute: (String, Bool) -> Bool
    public let onDismiss: () -> Void

    @State private var draft: String
    @State private var hasUserEdited: Bool = false
    @State private var clipboardCandidate: PathJumpResolution?
    @State private var resolution: PathJumpResolution
    @State private var suggestionController = PathSuggestionController()
    @State private var selectedRowIndex: Int? = nil
    @State private var errorShakeTrigger: CGFloat = 0
    @State private var appearedAt: Date = Date()

    public init(
        currentDirectoryURI: FileURI,
        showHiddenFiles: Bool,
        onExecute: @escaping (String, Bool) -> Bool,
        onDismiss: @escaping () -> Void
    ) {
        self.currentDirectoryURI = currentDirectoryURI
        self.showHiddenFiles = showHiddenFiles
        self.onExecute = onExecute
        self.onDismiss = onDismiss

        // Show a decoded, human-readable path for archive/remote locations too (never `archive://`
        // or percent-encoded `rawValue`); for local file URIs `displayPath` is the POSIX path.
        // Archive display paths (`/path/foo.zip!/inner`) are resolved by PathJumpResolver as their
        // host archive, matching explicit `archive://` URI semantics.
        let initialPath = currentDirectoryURI.displayPath
        self._draft = State(initialValue: initialPath)
        self._resolution = State(
            initialValue: PathJumpResolver.resolve(initialPath, baseDirectoryURI: currentDirectoryURI)
        )
    }

    private enum OverlayRow: Identifiable, Equatable {
        case clipboard(PathJumpResolution)
        case nearestAncestor(uri: FileURI, name: String)
        case completion(PathCompletionCandidate)

        var id: String {
            switch self {
            case .clipboard:
                return "row.clipboard"
            case .nearestAncestor(let uri, _):
                return "row.ancestor.\(uri.rawValue)"
            case .completion(let candidate):
                return "row.comp.\(candidate.id)"
            }
        }
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Debounced, off-main path completions for the current draft (see `PathSuggestionController`).
    private var completions: [PathCompletionCandidate] {
        suggestionController.candidates
    }

    private var visibleRows: [OverlayRow] {
        var rows: [OverlayRow] = []

        if let clip = clipboardCandidate,
           (!hasUserEdited || trimmedDraft.isEmpty),
           resolution.targetURI != clip.targetURI {
            rows.append(.clipboard(clip))
        }

        if !trimmedDraft.isEmpty,
           resolution.kind == .notFound,
           let ancestor = resolution.destinationDirectoryURI {
            rows.append(.nearestAncestor(uri: ancestor, name: Self.directoryDisplayName(for: ancestor)))
        }

        if !trimmedDraft.isEmpty {
            for candidate in completions {
                rows.append(.completion(candidate))
            }
        }

        return rows
    }

    public var body: some View {
        let rows = visibleRows
        ZStack(alignment: .top) {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture {
                    // Guard against the second click of a rapid double-click on the path bar immediately closing the overlay.
                    guard Date().timeIntervalSince(appearedAt) > 0.25 else { return }
                    onDismiss()
                }

            VStack(spacing: 0) {
                headerInputBar
                if !trimmedDraft.isEmpty {
                    liveRecognitionBanner
                }
                resultsSection(rows: rows)
                footerBar(completionCount: completions.count)
            }
            .frame(width: 560)
            .folioSurface(.popoverPanel, cornerRadius: 16)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.top, 64)
        }
        .onAppear {
            appearedAt = Date()
            let pbText = NSPasteboard.general.string(forType: .string)
            clipboardCandidate = PathJumpResolver.resolveClipboardCandidate(
                pbText,
                currentDirectoryURI: currentDirectoryURI
            )
            refreshResolutionAndCompletions()
        }
        .onChange(of: draft) { _, _ in
            selectedRowIndex = nil
            refreshResolutionAndCompletions()
        }
        .onDisappear {
            // Cancel pending debounce / in-flight disk enumeration when the overlay closes.
            suggestionController.cancel()
        }
    }

    // MARK: - 1. Input Header (SF Mono AppKit NSTextField with Select-All & Tab/Arrows)

    private var headerInputBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "location.circle")
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(FolioColors.accent)

            GoToPathTextField(
                text: $draft,
                placeholder: "输入或粘贴路径（支持 ~/、相对路径、远程 VFS）…",
                onUserEdited: {
                    hasUserEdited = true
                },
                onMoveUp: {
                    moveSelection(delta: -1)
                },
                onMoveDown: {
                    moveSelection(delta: 1)
                },
                onTab: {
                    performTabAutocomplete()
                },
                onSubmit: {
                    submitCurrentSelection()
                },
                onCancel: {
                    onDismiss()
                }
            )
            .frame(height: 22)

            if !draft.isEmpty {
                Button {
                    draft = ""
                    hasUserEdited = true
                    selectedRowIndex = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .buttonStyle(.plain)
                .help("清空输入")
            }

            Text("ESC")
                .font(FolioTypography.monoPath(10))
                .foregroundStyle(FolioColors.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(FolioColors.hover)
                )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 1)
        }
    }

    // MARK: - 2. Live Path Recognition Banner

    private var liveRecognitionBanner: some View {
        let style = bannerPresentation
        let notes = resolution.input.cleaningNotes
        let needsHiddenPill = (resolution.kind == .file && resolution.requiresShowingHiddenFiles && !showHiddenFiles)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: style.symbol)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(style.tint)

                Text(style.message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FolioColors.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)

                Spacer(minLength: 4)
            }

            if !notes.isEmpty || needsHiddenPill {
                HStack(spacing: 5) {
                    ForEach(notes, id: \.self) { note in
                        Text(note)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(FolioColors.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(FolioColors.hover)
                            )
                    }
                    if needsHiddenPill {
                        Text("将自动显示隐藏文件")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(FolioColors.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(FolioColors.accentSoft)
                            )
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(style.background)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(style.border)
                .frame(height: 0.75)
        }
        .modifier(HorizontalShakeEffect(animatableData: resolution.kind == .notFound ? errorShakeTrigger : 0))
    }

    private var bannerPresentation: (symbol: String, tint: Color, background: Color, border: Color, message: String) {
        switch resolution.kind {
        case .directory:
            let dirName = resolution.displayName.isEmpty
                ? Self.directoryDisplayName(for: resolution.destinationDirectoryURI)
                : resolution.displayName
            return (
                symbol: "folder.fill",
                tint: FolioColors.gitAdded,
                background: FolioColors.gitAdded.opacity(0.09),
                border: FolioColors.gitAdded.opacity(0.22),
                message: "识别为文件夹 · 回车将直接进入「\(dirName)」"
            )

        case .file:
            let parentName = Self.directoryDisplayName(for: resolution.destinationDirectoryURI)
            let fileName = resolution.displayName.isEmpty
                ? (resolution.highlightItemURI?.lastPathComponent ?? resolution.input.cleaned)
                : resolution.displayName
            return (
                symbol: "scope",
                tint: FolioColors.accent,
                background: FolioColors.accentSoft.opacity(0.5),
                border: FolioColors.selectedActiveBorder.opacity(0.4),
                message: "识别为文件 · 回车将打开「\(parentName)」并高亮选中「\(fileName)」"
            )

        case .remote:
            let scheme = resolution.targetURI?.scheme ?? .sftp
            return (
                symbol: FolioIcons.symbolName(for: scheme),
                tint: FolioColors.remoteBadge,
                background: FolioColors.remoteBadge.opacity(0.10),
                border: FolioColors.remoteBadge.opacity(0.26),
                message: "远程路径 · 回车将连接并前往"
            )

        case .notFound:
            let targetName = resolution.displayName.isEmpty ? resolution.input.cleaned : resolution.displayName
            return (
                symbol: "exclamationmark.triangle.fill",
                tint: FolioColors.gitDeleted,
                background: FolioColors.gitDeleted.opacity(0.10),
                border: FolioColors.gitDeleted.opacity(0.28),
                message: "路径不存在：\(targetName)"
            )
        }
    }

    // MARK: - 3. Clipboard / Nearest Ancestor / Live Completions List

    private func resultsSection(rows: [OverlayRow]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if rows.isEmpty {
                        emptyStatePlaceholder
                    } else {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                            let isSelected = (selectedRowIndex == idx)

                            // Subtle section header before the first completion item when preceded by clipboard/ancestor
                            if case .completion = row, idx > 0, !isCompletionRow(rows[idx - 1]) {
                                sectionDividerLabel("路径补全候选")
                                    .padding(.top, 4)
                            }

                            rowView(row, index: idx, isSelected: isSelected)
                                .id(row.id)
                        }
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 310)
            .onChange(of: selectedRowIndex) { _, newIdx in
                if let newIdx, rows.indices.contains(newIdx) {
                    proxy.scrollTo(rows[newIdx].id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func rowView(_ row: OverlayRow, index: Int, isSelected: Bool) -> some View {
        switch row {
        case .clipboard(let clip):
            clipboardRow(clip, index: index, isSelected: isSelected)
        case .nearestAncestor(let uri, let name):
            nearestAncestorRow(uri: uri, name: name, index: index, isSelected: isSelected)
        case .completion(let candidate):
            completionRow(candidate, index: index, isSelected: isSelected)
        }
    }

    private func clipboardRow(_ clip: PathJumpResolution, index: Int, isSelected: Bool) -> some View {
        let badge = clipboardBadge(for: clip.kind)
        let targetDisplayPath = clip.targetURI?.displayPath ?? clip.input.cleaned
        let iconImage: NSImage? = clip.targetURI.map { uri in
            PathBarIconCache.shared.icon(forURI: uri, isDirectory: clip.kind == .directory)
        }

        return Button {
            executeClipboard(clip)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text("📋 来自剪贴板")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(FolioColors.accent)
                    Spacer()
                    Text(badge.title)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badge.tint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(badge.tint.opacity(0.14))
                        )
                }

                HStack(spacing: 9) {
                    if let iconImage {
                        Image(nsImage: iconImage)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 14))
                            .foregroundStyle(FolioColors.accent)
                            .frame(width: 18, height: 18)
                    }

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(clip.displayName.isEmpty ? targetDisplayPath : clip.displayName)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(FolioColors.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(targetDisplayPath)
                            .font(FolioTypography.monoPath(10.5))
                            .foregroundStyle(FolioColors.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 6)

                    if isSelected {
                        Text("↵")
                            .font(FolioTypography.monoPath(11))
                            .foregroundStyle(FolioColors.accent)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(rowSelectionBackground(isSelected: isSelected, highlightedFill: FolioColors.accentSoft.opacity(0.32)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                selectedRowIndex = index
            }
        }
    }

    private func nearestAncestorRow(uri: FileURI, name: String, index: Int, isSelected: Bool) -> some View {
        let folderIcon = PathBarIconCache.shared.icon(forDirectoryURI: uri)

        return Button {
            executeFallbackToAncestor()
        } label: {
            HStack(spacing: 10) {
                Image(nsImage: folderIcon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text("前往最近存在的上级目录「\(name)」")
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(FolioColors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(uri.displayPath)
                        .font(FolioTypography.monoPath(10.5))
                        .foregroundStyle(FolioColors.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                Text("前往上级 ↵")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isSelected ? FolioColors.accent : FolioColors.gitModified)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isSelected ? FolioColors.accentSoft : FolioColors.gitModified.opacity(0.14))
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(rowSelectionBackground(isSelected: isSelected, highlightedFill: FolioColors.gitModified.opacity(0.08)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                selectedRowIndex = index
            }
        }
    }

    private func completionRow(_ candidate: PathCompletionCandidate, index: Int, isSelected: Bool) -> some View {
        let icon = PathBarIconCache.shared.icon(forLocalPath: candidate.path, isDirectory: candidate.isDirectory)

        return Button {
            executeCompletion(candidate)
        } label: {
            HStack(spacing: 9) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 16, height: 16)
                    .opacity(candidate.isHidden ? 0.58 : 1.0)

                Text(candidate.name)
                    .font(.system(size: 13, weight: isSelected ? .semibold : (candidate.isDirectory ? .medium : .regular)))
                    .foregroundStyle(candidate.isHidden ? FolioColors.textSecondary : FolioColors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 8)

                if candidate.isHidden {
                    Text("隐藏")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(FolioColors.textTertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule(style: .continuous).fill(FolioColors.hover))
                }

                Text(candidate.isDirectory ? "文件夹" : "文件")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isSelected ? FolioColors.accent : FolioColors.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(isSelected ? FolioColors.accentSoft : FolioColors.hover)
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background(rowSelectionBackground(isSelected: isSelected, highlightedFill: Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                selectedRowIndex = index
            }
        }
    }

    private func rowSelectionBackground(isSelected: Bool, highlightedFill: Color) -> some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(isSelected ? FolioColors.selectedActive : highlightedFill)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(FolioColors.selectedActiveBorder, lineWidth: 0.75)
                }
            }
    }

    private func sectionDividerLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(FolioColors.textTertiary)
            .padding(.horizontal, 10)
            .padding(.bottom, 2)
    }

    private var emptyStatePlaceholder: some View {
        VStack(spacing: 6) {
            Image(systemName: trimmedDraft.isEmpty ? "location.circle" : "folder.badge.questionmark")
                .font(.system(size: 20))
                .foregroundStyle(FolioColors.textTertiary)
            Text(trimmedDraft.isEmpty
                 ? "输入或粘贴任意本地 / 远程路径（支持 ~/、相对路径、引号与转义字符）"
                 : "当前前缀没有本地补全候选")
                .font(.system(size: 12))
                .foregroundStyle(FolioColors.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .padding(.horizontal, 16)
    }

    // MARK: - 4. Footer Hints (Minimal & Pure)

    private func footerBar(completionCount: Int) -> some View {
        HStack(spacing: 14) {
            Label("↑↓ 选择", systemImage: "arrow.up.arrow.down")
            Label("Tab 补全", systemImage: "arrow.right.to.line")
            Label("↵ 前往 / 定位", systemImage: "return")
            Spacer()
            if completionCount > 0 {
                Text("\(completionCount) 个候选")
                    .monospacedDigit()
            } else {
                Text("Esc 关闭")
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(FolioColors.textTertiary)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(FolioColors.canvasAlt)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(FolioColors.borderSubtle)
                .frame(height: 1)
        }
    }

    // MARK: - Actions & Keyboard Handling

    private func refreshResolutionAndCompletions() {
        resolution = PathJumpResolver.resolve(draft, baseDirectoryURI: currentDirectoryURI)
        // Disk enumeration and candidate ranking are debounced (~60ms) and run off the main
        // thread; stale results from superseded keystrokes are dropped by generation.
        suggestionController.request(
            query: draft,
            baseDirectoryURI: currentDirectoryURI,
            includeHidden: showHiddenFiles
        )
    }

    private func moveSelection(delta: Int) {
        let rows = visibleRows
        guard !rows.isEmpty else {
            selectedRowIndex = nil
            return
        }
        if let current = selectedRowIndex {
            if delta > 0 {
                selectedRowIndex = (current + 1) % rows.count
            } else if current == 0 {
                // Arrow up from top row returns focus directly to the input line.
                selectedRowIndex = nil
            } else {
                selectedRowIndex = current - 1
            }
        } else {
            selectedRowIndex = delta > 0 ? 0 : (rows.count - 1)
        }
    }

    private func performTabAutocomplete() {
        let rows = visibleRows
        if let idx = selectedRowIndex, rows.indices.contains(idx) {
            switch rows[idx] {
            case .completion(let candidate):
                applyCompletion(candidate)
                return
            case .clipboard(let clip):
                let filled = clip.targetURI?.displayPath ?? clip.input.cleaned
                let withSlash = (clip.kind == .directory && filled != "/" && !filled.hasSuffix("/"))
                    ? filled + "/"
                    : filled
                draft = withSlash
                hasUserEdited = true
                selectedRowIndex = nil
                return
            case .nearestAncestor(let uri, _):
                let base = uri.displayPath
                draft = (base != "/" && !base.hasSuffix("/")) ? base + "/" : base
                hasUserEdited = true
                selectedRowIndex = nil
                return
            }
        }

        if let firstCandidate = completions.first {
            applyCompletion(firstCandidate)
        } else if resolution.kind == .directory,
                  let dirURI = resolution.destinationDirectoryURI,
                  dirURI.isLocal,
                  dirURI.path != "/",
                  !draft.hasSuffix("/") {
            draft = dirURI.path + "/"
            hasUserEdited = true
        }
    }

    private func applyCompletion(_ candidate: PathCompletionCandidate) {
        if candidate.isDirectory {
            if candidate.path == "/" {
                draft = "/"
            } else {
                draft = candidate.path.hasSuffix("/") ? candidate.path : candidate.path + "/"
            }
        } else {
            draft = candidate.path
        }
        hasUserEdited = true
        selectedRowIndex = nil
    }

    private func submitCurrentSelection() {
        let rows = visibleRows
        if let idx = selectedRowIndex, rows.indices.contains(idx) {
            switch rows[idx] {
            case .clipboard(let clip):
                executeClipboard(clip)
            case .nearestAncestor:
                executeFallbackToAncestor()
            case .completion(let candidate):
                executeCompletion(candidate)
            }
            return
        }

        guard !trimmedDraft.isEmpty else {
            triggerErrorShake()
            return
        }

        if resolution.kind == .notFound {
            triggerErrorShake()
            return
        }

        if onExecute(draft, false) {
            onDismiss()
        } else {
            triggerErrorShake()
        }
    }

    private func executeClipboard(_ clip: PathJumpResolution) {
        let payload = clip.targetURI?.isLocal == true
            ? (clip.targetURI?.path ?? clip.input.raw)
            : clip.input.raw
        if onExecute(payload, false) {
            onDismiss()
        } else {
            triggerErrorShake()
        }
    }

    private func executeFallbackToAncestor() {
        if onExecute(draft, true) {
            onDismiss()
        } else {
            triggerErrorShake()
        }
    }

    private func executeCompletion(_ candidate: PathCompletionCandidate) {
        if onExecute(candidate.path, false) {
            onDismiss()
        } else {
            triggerErrorShake()
        }
    }

    private func triggerErrorShake() {
        withAnimation(.easeInOut(duration: 0.34)) {
            errorShakeTrigger += 1
        }
    }

    private func isCompletionRow(_ row: OverlayRow) -> Bool {
        if case .completion = row { return true }
        return false
    }

    private func clipboardBadge(for kind: PathJumpTargetKind) -> (title: String, tint: Color) {
        switch kind {
        case .file:
            return ("定位文件", FolioColors.accent)
        case .directory:
            return ("进入目录", FolioColors.gitAdded)
        case .remote:
            return ("远程位置", FolioColors.remoteBadge)
        case .notFound:
            return ("路径", FolioColors.textSecondary)
        }
    }

    private static func directoryDisplayName(for uri: FileURI?) -> String {
        guard let uri else { return "目录" }
        if uri.isLocal && uri.path == "/" {
            let root = FileManager.default.displayName(atPath: "/")
            return root.isEmpty ? "Macintosh HD" : root
        }
        let last = uri.lastPathComponent
        return last == "/" ? "Macintosh HD" : last
    }
}

// MARK: - AppKit NSTextField Wrapper (Reliable Select-All on Open + Tab / Arrows / Enter / Esc)

private struct GoToPathTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let onUserEdited: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onTab: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> FocusSelectAllTextField {
        let field = FocusSelectAllTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = FolioTypography.nsMonoFont(13.5)
        field.textColor = FolioColors.nsTextPrimary
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: FolioTypography.nsMonoFont(13.5),
                .foregroundColor: FolioColors.nsTextTertiary
            ]
        )
        field.stringValue = text
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let coordinator = context.coordinator
        field.onDidMoveToWindow = { [weak field, weak coordinator] in
            guard let field, let coordinator else { return }
            coordinator.focusAndSelectAllIfNeeded(field)
        }
        Task { @MainActor [weak field, weak coordinator] in
            guard let field, let coordinator else { return }
            coordinator.focusAndSelectAllIfNeeded(field)
        }
        return field
    }

    func updateNSView(_ nsView: FocusSelectAllTextField, context: Context) {
        context.coordinator.parent = self
        if !context.coordinator.isUpdatingFromAppKit && nsView.stringValue != text {
            nsView.stringValue = text
            if let editor = nsView.currentEditor() {
                editor.string = text
                let endRange = NSRange(location: (text as NSString).length, length: 0)
                editor.selectedRange = endRange
                editor.scrollRangeToVisible(endRange)
            }
        }
        if !context.coordinator.didInitialFocus && nsView.window != nil {
            context.coordinator.focusAndSelectAllIfNeeded(nsView)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: GoToPathTextField
        var didInitialFocus = false
        var isFocusingScheduled = false
        var isUpdatingFromAppKit = false

        init(parent: GoToPathTextField) {
            self.parent = parent
        }

        func focusAndSelectAllIfNeeded(_ field: NSTextField) {
            guard !didInitialFocus, !isFocusingScheduled, let window = field.window else { return }
            isFocusingScheduled = true
            Task { @MainActor [weak self, weak field, weak window] in
                guard let self else { return }
                self.isFocusingScheduled = false
                guard !self.didInitialFocus, let field, let window else { return }
                let becameFirstResponder = window.makeFirstResponder(field)
                if let editor = field.currentEditor() {
                    editor.selectAll(nil)
                    self.didInitialFocus = true
                } else if becameFirstResponder {
                    field.selectText(nil)
                    if field.currentEditor() != nil {
                        self.didInitialFocus = true
                    }
                }
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            isUpdatingFromAppKit = true
            parent.text = field.stringValue
            parent.onUserEdited()
            isUpdatingFromAppKit = false
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMoveUp()
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMoveDown()
                return true
            case #selector(NSResponder.insertTab(_:)):
                parent.onTab()
                return true
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}

private final class FocusSelectAllTextField: NSTextField {
    var onDidMoveToWindow: (@MainActor () -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onDidMoveToWindow?()
        }
    }
}

// MARK: - Subtle Horizontal Error Shake

private struct HorizontalShakeEffect: GeometryEffect {
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = 7.0 * sin(animatableData * .pi * 4.0)
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}

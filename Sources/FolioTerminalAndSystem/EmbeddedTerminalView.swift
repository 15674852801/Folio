import AppKit
import FolioCore
import FolioDesignSystem
import SwiftUI

/// Collapsible embedded synced PTY terminal view backed by a real interactive `zsh` session.
///
/// Features:
/// - Real macOS `zsh` PTY via `PTYTerminalSession`
/// - ANSI SGR color & cursor rendering in a monospace interactive `NSTextView`
/// - Bidirectional directory sync with the active file pane (with visual toggle badge)
/// - Quick-command buttons (`git status`, `ls -la`), Ctrl+C interrupt, Clear, Copy/Paste, Restart
public struct EmbeddedTerminalView: View {
    @Bindable public var session: PTYTerminalSession
    public var activePaneURI: FileURI?
    public var onNavigatePane: ((FileURI) -> Void)?
    public var onClose: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var quickInputText: String = ""
    @State private var historyCursor: Int?

    public init(
        session: PTYTerminalSession,
        activePaneURI: FileURI? = nil,
        onNavigatePane: ((FileURI) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.session = session
        self.activePaneURI = activePaneURI
        self.onNavigatePane = onNavigatePane
        self.onClose = onClose
    }

    private var abbreviatedPath: String {
        let path = session.currentDirectory.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()
                .overlay(FolioColors.borderSubtle)

            TerminalTextViewRepresentable(
                session: session,
                isDark: colorScheme == .dark
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
                .overlay(FolioColors.borderSubtle)

            quickCommandInputBar
        }
        .folioSurface(.terminal, cornerRadius: 0)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(FolioColors.borderStrong)
                .frame(height: 1)
        }
        .onAppear {
            wireCallbacks()
            if !session.isRunning {
                let initialDir = activePaneURI?.localFileURL ?? session.currentDirectory
                session.start(in: initialDir)
            }
        }
        .onChange(of: activePaneURI) { _, newURI in
            guard let newURI else { return }
            session.syncDirectory(to: newURI)
        }
    }

    // MARK: - Subviews

    private var headerBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(FolioColors.accent)

                Text("zsh · 内嵌同步终端")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(FolioColors.textPrimary)

                Button {
                    session.isDirectorySyncEnabled.toggle()
                    if session.isDirectorySyncEnabled, let uri = activePaneURI {
                        session.syncDirectory(to: uri)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(session.isDirectorySyncEnabled ? FolioColors.accent : FolioColors.textTertiary)
                            .frame(width: 6, height: 6)
                        Text(session.isDirectorySyncEnabled ? "自动跟随目录" : "同步已暂停")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(session.isDirectorySyncEnabled ? FolioColors.accent : FolioColors.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(session.isDirectorySyncEnabled ? FolioColors.accentSoft : FolioColors.hover)
                    )
                }
                .buttonStyle(.plain)
                .help("开启后文件区切换目录时，终端空闲时自动跟随 cd")

                if session.hasForegroundProcess {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(FolioColors.gitModified)
                            .frame(width: 6, height: 6)
                        Text("运行中")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(FolioColors.gitModified)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(FolioColors.gitModified.opacity(0.14))
                    )
                }

                Text(abbreviatedPath)
                    .font(FolioTypography.monoPath(11))
                    .foregroundStyle(FolioColors.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                quickActionButton("git status") {
                    session.sendCommand("git status")
                }

                quickActionButton("ls -la") {
                    session.sendCommand("ls -la")
                }

                Divider()
                    .frame(height: 12)
                    .overlay(FolioColors.borderSubtle)

                Button {
                    session.sendInterrupt()
                } label: {
                    Text("Ctrl+C")
                        .font(FolioTypography.monoPath(10.5))
                        .foregroundStyle(session.hasForegroundProcess ? FolioColors.gitDeleted : FolioColors.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(session.hasForegroundProcess ? FolioColors.gitDeleted.opacity(0.14) : FolioColors.hover)
                        )
                }
                .buttonStyle(.plain)
                .help("发送中断信号 (Ctrl+C)")

                Button {
                    session.clearScreen()
                } label: {
                    Image(systemName: "eraser")
                        .font(.system(size: 11))
                        .foregroundStyle(FolioColors.textSecondary)
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help("清屏")

                if !session.isRunning {
                    Button {
                        session.restart(in: activePaneURI?.localFileURL)
                    } label: {
                        Label("重启", systemImage: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(FolioColors.accent)
                    }
                    .buttonStyle(.plain)
                }

                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(FolioColors.textSecondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("关闭终端面板")
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
    }

    private var quickCommandInputBar: some View {
        HStack(spacing: 6) {
            Text("❯")
                .font(FolioTypography.monoPath(11.5))
                .foregroundStyle(FolioColors.accent)

            TextField("输入命令回车执行，或直接点击上方终端区域交互输入…", text: $quickInputText)
                .textFieldStyle(.plain)
                .font(FolioTypography.monoPath(11.5))
                .foregroundStyle(FolioColors.textPrimary)
                .onSubmit {
                    submitQuickInput()
                }
                .onKeyPress(.upArrow) {
                    navigateHistory(direction: -1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    navigateHistory(direction: 1)
                    return .handled
                }

            if !quickInputText.isEmpty {
                Button {
                    submitQuickInput()
                } label: {
                    Image(systemName: "return")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(FolioColors.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
    }

    private func quickActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(FolioTypography.monoPath(10.5))
                .foregroundStyle(FolioColors.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(FolioColors.hover)
                )
        }
        .buttonStyle(.plain)
    }

    private func wireCallbacks() {
        session.onDirectoryChangedFromTerminal = { uri in
            onNavigatePane?(uri)
        }
    }

    private func submitQuickInput() {
        let cmd = quickInputText
        quickInputText = ""
        historyCursor = nil
        if !session.isRunning {
            session.start(in: activePaneURI?.localFileURL)
        }
        session.sendCommand(cmd)
    }

    private func navigateHistory(direction: Int) {
        let history = session.commandHistory
        guard !history.isEmpty else { return }
        if direction < 0 {
            let next = (historyCursor ?? history.count) - 1
            if next >= 0 {
                historyCursor = next
                quickInputText = history[next]
            }
        } else {
            guard let current = historyCursor else { return }
            let next = current + 1
            if next < history.count {
                historyCursor = next
                quickInputText = history[next]
            } else {
                historyCursor = nil
                quickInputText = ""
            }
        }
    }
}

// MARK: - Interactive AppKit Terminal NSTextView Bridge

private struct TerminalTextViewRepresentable: NSViewRepresentable {
    let session: PTYTerminalSession
    let isDark: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = FolioTerminalTextView()
        textView.session = session
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = true
        textView.usesFontPanel = false
        textView.usesFindBar = true
        textView.textContainerInset = NSSize(width: 10, height: 6)
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        textView.font = FolioTypography.nsMonoFont(12)

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.lastVersion = UInt64.max
        context.coordinator.lastIsDark = !isDark
        updateContent(textView: textView, coordinator: context.coordinator)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        textView.session = session
        updateContent(textView: textView, coordinator: context.coordinator)
        textView.reportGeometryToPTY(scrollView: scrollView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    private func updateContent(textView: FolioTerminalTextView, coordinator: Coordinator) {
        let version = session.outputVersion
        guard version != coordinator.lastVersion || isDark != coordinator.lastIsDark else {
            return
        }
        coordinator.lastVersion = version
        coordinator.lastIsDark = isDark

        let previousSelection = textView.selectedRange()
        let hadSelection = previousSelection.length > 0
        let font = FolioTypography.nsMonoFont(12)
        let rendered = session.renderedAttributedString(font: font, isDark: isDark)

        if let storage = textView.textStorage {
            storage.beginEditing()
            storage.setAttributedString(rendered)
            storage.endEditing()
        }

        if hadSelection,
           previousSelection.location + previousSelection.length <= rendered.length {
            textView.setSelectedRange(previousSelection)
        } else {
            let endLoc = rendered.length
            textView.setSelectedRange(NSRange(location: endLoc, length: 0))
            textView.scrollToEndOfDocument(nil)
        }
    }

    @MainActor
    final class Coordinator {
        weak var textView: FolioTerminalTextView?
        var lastVersion: UInt64 = 0
        var lastIsDark: Bool = false
    }
}

/// Interactive AppKit `NSTextView` forwarding keyboard strokes directly to the PTY
/// while preserving native text selection, Copy (`Cmd+C`), Paste (`Cmd+V`), and context menu.
@MainActor
private final class FolioTerminalTextView: NSTextView {
    weak var session: PTYTerminalSession?

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let session else {
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Command shortcuts handled locally or bubbled up to Folio app menus
        if flags.contains(.command) {
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if chars == "c", selectedRange().length > 0 {
                copy(nil)
                return
            }
            if chars == "v" {
                pasteFromClipboard()
                return
            }
            if chars == "a" {
                selectAll(nil)
                return
            }
            // Bubble other Cmd shortcuts (Cmd+K, Cmd+J, Cmd+W, etc.) to the app responder chain.
            nextResponder?.keyDown(with: event)
            return
        }

        // Control key combinations (Ctrl+A .. Ctrl+Z, Ctrl+C interrupt, Ctrl+D EOF, Ctrl+L clear)
        if flags.contains(.control),
           let raw = event.charactersIgnoringModifiers?.lowercased(),
           let scalar = raw.unicodeScalars.first {
            let value = scalar.value
            if value >= 97 && value <= 122 { // a...z -> 0x01...0x1A
                let ctrlByte = UInt8(value - 96)
                session.sendData(Data([ctrlByte]))
                return
            }
            if raw == "`" || raw == "~" {
                nextResponder?.keyDown(with: event)
                return
            }
        }

        // Special navigation & editing keys
        switch event.keyCode {
        case 36, 76: // Return / Keypad Enter
            session.sendInput("\r")
            return
        case 51: // Backspace / Delete
            session.sendInput("\u{7F}")
            return
        case 117: // Forward Delete
            session.sendInput("\u{1B}[3~")
            return
        case 48: // Tab (zsh completion)
            session.sendInput("\t")
            return
        case 53: // Escape
            session.sendInput("\u{1B}")
            return
        case 126: // Up Arrow (zsh history)
            session.sendInput("\u{1B}[A")
            return
        case 125: // Down Arrow
            session.sendInput("\u{1B}[B")
            return
        case 124: // Right Arrow
            session.sendInput("\u{1B}[C")
            return
        case 123: // Left Arrow
            session.sendInput("\u{1B}[D")
            return
        case 115: // Home
            session.sendInput("\u{1B}[H")
            return
        case 119: // End
            session.sendInput("\u{1B}[F")
            return
        default:
            break
        }

        if let chars = event.characters, !chars.isEmpty {
            session.sendInput(chars)
        }
    }

    override func paste(_ sender: Any?) {
        pasteFromClipboard()
    }

    private func pasteFromClipboard() {
        guard let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else { return }
        // `sendInput` only enqueues into the bounded PTY write queue, which is drained
        // asynchronously on its own serial queue: large pastes never block the main thread even
        // when the foreground process is not currently reading its input.
        session?.sendInput(str)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Terminal")
        let copyItem = NSMenuItem(title: "复制", action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.isEnabled = selectedRange().length > 0
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "粘贴", action: #selector(paste(_:)), keyEquivalent: "v")
        menu.addItem(pasteItem)

        menu.addItem(.separator())

        let interruptItem = NSMenuItem(title: "发送中断 (Ctrl+C)", action: #selector(handleInterruptMenu), keyEquivalent: "")
        interruptItem.target = self
        menu.addItem(interruptItem)

        let clearItem = NSMenuItem(title: "清屏", action: #selector(handleClearMenu), keyEquivalent: "")
        clearItem.target = self
        menu.addItem(clearItem)

        return menu
    }

    @objc private func handleInterruptMenu() {
        session?.sendInterrupt()
    }

    @objc private func handleClearMenu() {
        session?.clearScreen()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let scrollView = enclosingScrollView {
            reportGeometryToPTY(scrollView: scrollView)
        }
    }

    func reportGeometryToPTY(scrollView: NSScrollView) {
        guard let session else { return }
        let contentSize = scrollView.contentSize
        guard contentSize.width > 40, contentSize.height > 20 else { return }
        let charWidth: CGFloat = 7.4
        let lineHeight: CGFloat = 16.5
        let cols = max(20, Int((contentSize.width - 20) / charWidth))
        let rows = max(4, Int((contentSize.height - 12) / lineHeight))
        session.resize(rows: rows, cols: cols)
    }
}

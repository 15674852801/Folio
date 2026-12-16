import SwiftUI
import AppKit
import CoreText
import FolioCore
import FolioDesignSystem

// MARK: - Testable Form Model & Bookmark Builder

/// Raw field values of the remote-connection form, decoupled from SwiftUI `@State` so bookmark
/// construction (including SMB share/base-path normalization) can be unit-tested deterministically.
struct RemoteConnectionFormInput: Equatable {
    var name: String = ""
    var protocolType: RemoteProtocol = .sftp
    var host: String = ""
    var portText: String = ""
    var username: String = ""
    var basePath: String = "/"
    var useTLS: Bool = true
    var bucket: String = ""
    var region: String = "us-east-1"
    var endpointURL: String = ""
    var sshKeyPath: String = ""
    var shareName: String = ""
}

enum RemoteConnectionFormError: LocalizedError, Equatable {
    case missingHost

    var errorDescription: String? {
        switch self {
        case .missingHost:
            return "请输入服务器地址或主机名"
        }
    }
}

/// Builds a `RemoteBookmark` from raw sheet input.
///
/// SMB normalization is owned by `RemoteBookmark.init`: an explicit share is authoritative and
/// `basePath` is kept verbatim (R3-08: never stripped, so a share-named subfolder survives an
/// edit/save cycle), while an empty share is inferred from the first base-path segment exactly
/// once. The sheet therefore passes the raw trimmed `shareName` / `basePath` through unchanged:
/// `/Public/media` + empty share becomes `(Public, /media)` (never `/Volumes/Public/Public/media`),
/// and `(Public, /Public/media)` stays `(Public, /Public/media)`.
enum RemoteConnectionBookmarkBuilder {
    static func makeBookmark(
        from input: RemoteConnectionFormInput,
        editingID: UUID? = nil
    ) -> Result<RemoteBookmark, RemoteConnectionFormError> {
        let trimmedHost = input.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return .failure(.missingHost) }

        let trimmedName = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? trimmedHost : trimmedName
        let trimmedBasePath = input.basePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedShare = input.shareName.trimmingCharacters(in: .whitespacesAndNewlines)

        func optionalTrimmed(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        let bookmark = RemoteBookmark(
            id: editingID ?? UUID(),
            name: effectiveName,
            protocolType: input.protocolType,
            host: trimmedHost,
            port: Int(input.portText.trimmingCharacters(in: .whitespacesAndNewlines)),
            username: input.username.trimmingCharacters(in: .whitespacesAndNewlines),
            basePath: trimmedBasePath.isEmpty ? "/" : trimmedBasePath,
            useTLS: input.useTLS,
            bucket: optionalTrimmed(input.bucket),
            region: optionalTrimmed(input.region),
            endpointURL: optionalTrimmed(input.endpointURL),
            sshKeyPath: optionalTrimmed(input.sshKeyPath),
            shareName: trimmedShare.isEmpty ? nil : trimmedShare
        )
        return .success(bookmark)
    }
}

public struct RemoteConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let editingBookmark: RemoteBookmark?
    private let onSave: (RemoteBookmark, String?) -> Void
    private let onDelete: ((RemoteBookmark) -> Void)?

    @State private var name: String
    @State private var protocolType: RemoteProtocol
    @State private var host: String
    @State private var portText: String
    @State private var username: String
    @State private var secret: String
    @State private var basePath: String
    @State private var useTLS: Bool
    @State private var bucket: String
    @State private var region: String
    @State private var endpointURL: String
    @State private var sshKeyPath: String
    @State private var shareName: String
    @State private var validationError: String?

    public init(
        bookmark: RemoteBookmark? = nil,
        onSave: @escaping (RemoteBookmark, String?) -> Void,
        onDelete: ((RemoteBookmark) -> Void)? = nil
    ) {
        self.editingBookmark = bookmark
        self.onSave = onSave
        self.onDelete = onDelete

        _name = State(initialValue: bookmark?.name ?? "")
        _protocolType = State(initialValue: bookmark?.protocolType ?? .sftp)
        _host = State(initialValue: bookmark?.host ?? "")
        _portText = State(initialValue: bookmark?.port.map(String.init) ?? "")
        _username = State(initialValue: bookmark?.username ?? "")
        _secret = State(initialValue: bookmark.flatMap { RemoteBookmarkStore.shared.secret(for: $0) } ?? "")
        _basePath = State(initialValue: bookmark?.basePath ?? "/")
        _useTLS = State(initialValue: bookmark?.useTLS ?? true)
        _bucket = State(initialValue: bookmark?.bucket ?? "")
        _region = State(initialValue: bookmark?.region ?? "us-east-1")
        _endpointURL = State(initialValue: bookmark?.endpointURL ?? "")
        _sshKeyPath = State(initialValue: bookmark?.sshKeyPath ?? "")
        _shareName = State(initialValue: bookmark?.shareName ?? "")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: FolioIcons.symbolName(for: protocolType.fileScheme))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(FolioColors.remoteBadge)
                    Text(editingBookmark == nil ? "新建远程连接 (VFS)" : "编辑远程连接")
                        .font(.system(size: 15, weight: .semibold))
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .buttonStyle(.plain)
            }

            // Protocol Segmented Picker
            Picker("协议类型", selection: $protocolType) {
                ForEach(RemoteProtocol.allCases) { proto in
                    Text(proto.displayName).tag(proto)
                }
            }
            .pickerStyle(.segmented)

            Form {
                TextField("书签名称", text: $name, prompt: Text("例如：生产服务器 / 家庭 NAS"))
                TextField(hostLabel, text: $host, prompt: Text(hostPlaceholder))

                HStack {
                    TextField("端口（默认 \(protocolType.defaultPort)）", text: $portText)
                        .frame(width: 170)
                    if protocolType == .webdav || protocolType == .s3 {
                        Toggle("使用 HTTPS / TLS", isOn: $useTLS)
                    }
                }

                if protocolType == .s3 {
                    TextField("Bucket 名称", text: $bucket, prompt: Text("my-assets-bucket"))
                    TextField("Region 区域", text: $region, prompt: Text("us-east-1 / oss-cn-hangzhou"))
                    TextField("自定义 Endpoint（可选）", text: $endpointURL, prompt: Text("https://oss-cn-hangzhou.aliyuncs.com"))
                    TextField("Access Key ID", text: $username)
                        .textContentType(nil)
                        .autocorrectionDisabled(true)
                    LabeledContent("Secret Access Key") {
                        NoAutoFillPasswordField(
                            text: $secret,
                            placeholder: "存入 macOS 钥匙串"
                        )
                    }
                } else {
                    TextField("用户名", text: $username, prompt: Text("root / admin"))
                        .textContentType(nil)
                        .autocorrectionDisabled(true)
                    LabeledContent(protocolType == .sftp ? "密码 / 私钥口令" : "密码") {
                        NoAutoFillPasswordField(
                            text: $secret,
                            placeholder: "存入 macOS 钥匙串"
                        )
                    }
                }

                if protocolType == .sftp {
                    HStack {
                        TextField("SSH 私钥路径（可选）", text: $sshKeyPath, prompt: Text("~/.ssh/id_ed25519"))
                        Button("选择…") {
                            pickSSHKeyFile()
                        }
                    }
                }

                if protocolType == .smb {
                    TextField("共享名称 (Share)", text: $shareName, prompt: Text("Public / Media"))
                }

                TextField("初始目录路径", text: $basePath, prompt: Text("/"))
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            if let error = validationError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(FolioColors.gitDeleted)
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(FolioColors.gitDeleted)
                }
                .padding(.horizontal, 4)
            }

            HStack {
                if let existing = editingBookmark, let onDelete {
                    Button("删除此连接", role: .destructive) {
                        onDelete(existing)
                        dismiss()
                    }
                }

                Label("凭据通过 macOS Keychain 加密保存", systemImage: "lock.shield.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(FolioColors.textTertiary)

                Spacer()

                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(editingBookmark == nil ? "保存并连接" : "保存修改") {
                    saveBookmark()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 520)
        .background(FolioColors.canvas)
    }

    private var hostLabel: String {
        protocolType == .s3 ? "主机名 / 域名" : "服务器地址"
    }

    private var hostPlaceholder: String {
        switch protocolType {
        case .sftp: return "192.168.1.10 或 prod.example.com"
        case .webdav: return "nas.local 或 dav.example.com"
        case .s3: return "s3.amazonaws.com 或 oss-cn-hangzhou.aliyuncs.com"
        case .smb: return "192.168.1.20 或 nas.local"
        }
    }

    private func pickSSHKeyFile() {
        let panel = NSOpenPanel()
        panel.showsHiddenFiles = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            sshKeyPath = url.path
        }
    }

    private var formInput: RemoteConnectionFormInput {
        RemoteConnectionFormInput(
            name: name,
            protocolType: protocolType,
            host: host,
            portText: portText,
            username: username,
            basePath: basePath,
            useTLS: useTLS,
            bucket: bucket,
            region: region,
            endpointURL: endpointURL,
            sshKeyPath: sshKeyPath,
            shareName: shareName
        )
    }

    private func saveBookmark() {
        switch RemoteConnectionBookmarkBuilder.makeBookmark(from: formInput, editingID: editingBookmark?.id) {
        case .success(let bookmark):
            validationError = nil
            onSave(bookmark, secret)
            dismiss()
        case .failure(let error):
            validationError = error.errorDescription
        }
    }
}

// MARK: - AutoFill-Free Native Masked Password Field

/// A macOS password input backed by a regular `NSTextField` (NOT `NSSecureTextField`) with custom
/// bullet glyph masking and a visibility toggle. Because AppKit / macOS Sequoia & Tahoe AutoFill
/// heuristics hook `NSSecureTextField` and pop up a "Passwords" bubble that can trap focus inside
/// SwiftUI sheets, using a plain `NSTextField` with `contentType = nil` eliminates the AutoFill
/// popover completely while keeping native cursor, paste (`⌘V`), select-all (`⌘A`), and undo (`⌘Z`).
private struct NoAutoFillPasswordField: View {
    @Binding var text: String
    let placeholder: String
    @State private var isRevealed: Bool = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            MaskedPasswordNSField(
                text: $text,
                placeholder: placeholder,
                isRevealed: isRevealed
            )
            .frame(maxWidth: .infinity)

            Button {
                isRevealed.toggle()
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FolioColors.textSecondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isRevealed ? "隐藏密码" : "显示密码")
        }
    }
}

private struct MaskedPasswordNSField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isRevealed: Bool

    private static func makePlaceholder(_ placeholder: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        return NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.placeholderTextColor,
                .paragraphStyle: style
            ]
        )
    }

    func makeNSView(context: Context) -> MaskedPasswordTextField {
        let field = MaskedPasswordTextField()
        field.delegate = context.coordinator
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .labelColor
        field.alignment = .right
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.contentType = nil
        field.isAutomaticTextCompletionEnabled = false
        field.placeholderAttributedString = Self.makePlaceholder(placeholder)
        field.stringValue = text
        field.setMasked(!isRevealed)
        return field
    }

    func updateNSView(_ nsView: MaskedPasswordTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.placeholderAttributedString?.string != placeholder {
            nsView.placeholderAttributedString = Self.makePlaceholder(placeholder)
        }
        if !context.coordinator.isUpdatingFromControl, nsView.stringValue != text {
            nsView.stringValue = text
            if let editor = nsView.currentEditor() as? NSTextView, editor.string != text {
                editor.string = text
            }
        }
        nsView.setMasked(!isRevealed)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: MaskedPasswordNSField
        var isUpdatingFromControl: Bool = false

        init(_ parent: MaskedPasswordNSField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            isUpdatingFromControl = true
            parent.text = field.stringValue
            isUpdatingFromControl = false
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // Prevent accidental newline insertion in single-line password field
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                return false
            }
            return false
        }
    }
}

private final class MaskedGlyphLayoutDelegate: NSObject, NSLayoutManagerDelegate, @unchecked Sendable {
    var isMasked: Bool = true

    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
        characterIndexes charIndexes: UnsafePointer<Int>,
        font aFont: NSFont,
        forGlyphRange glyphRange: NSRange
    ) -> Int {
        guard isMasked, glyphRange.length > 0 else { return 0 }

        var bulletChar: UniChar = 0x2022 // •
        var bulletGlyph: CGGlyph = 0
        let targetFont: NSFont
        if CTFontGetGlyphsForCharacters(aFont as CTFont, &bulletChar, &bulletGlyph, 1), bulletGlyph != 0 {
            targetFont = aFont
        } else {
            let fallback = NSFont.systemFont(ofSize: aFont.pointSize)
            CTFontGetGlyphsForCharacters(fallback as CTFont, &bulletChar, &bulletGlyph, 1)
            targetFont = fallback
        }
        guard bulletGlyph != 0 else { return 0 }

        var replaced = [CGGlyph](repeating: bulletGlyph, count: glyphRange.length)
        for idx in 0..<glyphRange.length {
            let prop = props[idx]
            if prop.contains(.controlCharacter) || prop.contains(.null) {
                replaced[idx] = glyphs[idx]
            }
        }
        replaced.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            layoutManager.setGlyphs(
                base,
                properties: props,
                characterIndexes: charIndexes,
                font: targetFont,
                forGlyphRange: glyphRange
            )
        }
        return glyphRange.length
    }
}

private final class MaskedPasswordFieldEditor: NSTextView {
    let maskDelegate = MaskedGlyphLayoutDelegate()

    var isMasked: Bool {
        get { maskDelegate.isMasked }
        set {
            guard maskDelegate.isMasked != newValue else { return }
            maskDelegate.isMasked = newValue
            refreshMasking()
        }
    }

    init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        super.init(frame: .zero, textContainer: container)

        layoutManager.delegate = maskDelegate
        isFieldEditor = true
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        isHorizontallyResizable = true
        isVerticallyResizable = false
        drawsBackground = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        if #available(macOS 15.0, *) {
            writingToolsBehavior = .none
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshMasking() {
        guard let lm = layoutManager, let ts = textStorage else { return }
        let fullRange = NSRange(location: 0, length: ts.length)
        if fullRange.length > 0 {
            lm.invalidateGlyphs(forCharacterRange: fullRange, changeInLength: 0, actualCharacterRange: nil)
            lm.invalidateLayout(forCharacterRange: fullRange, actualCharacterRange: nil)
        }
        needsDisplay = true
    }

    override func copy(_ sender: Any?) {
        guard !isMasked else { return }
        super.copy(sender)
    }

    override func cut(_ sender: Any?) {
        guard !isMasked else { return }
        super.cut(sender)
    }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard !isMasked else { return false }
        return super.writeSelection(to: pboard, types: types)
    }

    override func accessibilityValue() -> String? {
        if isMasked {
            return String(repeating: "•", count: string.count)
        }
        return super.accessibilityValue()
    }
}

private final class MaskedPasswordFieldCell: NSTextFieldCell {
    private var _dedicatedEditor: MaskedPasswordFieldEditor?

    private var dedicatedEditor: MaskedPasswordFieldEditor {
        if let existing = _dedicatedEditor {
            return existing
        }
        let created = MaskedPasswordFieldEditor()
        created.isMasked = isMasked
        _dedicatedEditor = created
        return created
    }

    var isMasked: Bool = true {
        didSet {
            _dedicatedEditor?.isMasked = isMasked
        }
    }

    override func copy(with zone: NSZone? = nil) -> Any {
        let copied = super.copy(with: zone)
        if let cellCopy = copied as? MaskedPasswordFieldCell {
            cellCopy._dedicatedEditor = nil
        }
        return copied
    }

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        let editor = dedicatedEditor
        editor.isMasked = isMasked
        return editor
    }

    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let result = super.setUpFieldEditorAttributes(textObj)
        if let editor = result as? MaskedPasswordFieldEditor {
            editor.isMasked = isMasked
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isContinuousSpellCheckingEnabled = false
            editor.isGrammarCheckingEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            if #available(macOS 15.0, *) {
                editor.writingToolsBehavior = .none
            }
        }
        return result
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        if let tf = controlView as? NSTextField, tf.currentEditor() != nil {
            return
        }
        guard isMasked, !stringValue.isEmpty else {
            super.drawInterior(withFrame: cellFrame, in: controlView)
            return
        }

        let maskedText = String(repeating: "•", count: stringValue.count)
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 13),
            .foregroundColor: textColor ?? NSColor.labelColor,
            .paragraphStyle: style
        ]
        let rect = titleRect(forBounds: cellFrame)
        (maskedText as NSString).draw(in: rect, withAttributes: attrs)
    }

    override func accessibilityValue() -> Any? {
        if isMasked {
            return String(repeating: "•", count: stringValue.count)
        }
        return super.accessibilityValue()
    }
}

private final class MaskedPasswordTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { MaskedPasswordFieldCell.self }
        set {}
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        if !(cell is MaskedPasswordFieldCell) {
            cell = MaskedPasswordFieldCell(textCell: "")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: NSView.noIntrinsicMetric, height: max(18, base.height))
    }

    func setMasked(_ masked: Bool) {
        guard let maskedCell = cell as? MaskedPasswordFieldCell else { return }
        if maskedCell.isMasked != masked {
            maskedCell.isMasked = masked
            if let editor = currentEditor() as? MaskedPasswordFieldEditor {
                editor.isMasked = masked
            }
            needsDisplay = true
        }
    }
}

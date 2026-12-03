import AppKit
import QuartzCore
import SwiftUI
import FolioDesignSystem

// MARK: - Finder-Style Dynamic Width Sizing

/// Deterministic width and height calculations for macOS Finder-style inline rename boxes.
public enum InlineRenameSizing {
    /// Leading inset from the rounded box border to the inner borderless `NSTextField` (left-aligned).
    public static let leadingTextInset: CGFloat = 4.0
    /// Trailing inset from the rounded box border to the inner borderless `NSTextField` (left-aligned).
    public static let trailingTextInset: CGFloat = 4.0
    /// Symmetric horizontal inset used when text is centered (e.g. Icon Grid view).
    public static let centeredHorizontalInset: CGFloat = 3.5
    /// Extra internal width inside the borderless `NSTextField` covering AppKit's 2pt × 2
    /// `lineFragmentPadding` plus caret breathing room so typing at the end of a name never
    /// triggers premature horizontal scrolling.
    public static let fieldInternalPadding: CGFloat = 6.0
    /// Comfortable minimum box width when the field is empty or holds a single narrow character.
    public static let defaultMinWidth: CGFloat = 38.0

    public static func preferredBoxWidth(
        for text: String,
        font: NSFont,
        minWidth: CGFloat = defaultMinWidth,
        maxWidth: CGFloat
    ) -> CGFloat {
        let clampedMax = max(minWidth, floor(maxWidth))
        let desired = unconstrainedBoxWidth(for: text, font: font, minWidth: minWidth)
        return min(desired, clampedMax)
    }

    public static func unconstrainedBoxWidth(
        for text: String,
        font: NSFont,
        minWidth: CGFloat = defaultMinWidth
    ) -> CGFloat {
        let measured = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let horizontalChrome = leadingTextInset + trailingTextInset + fieldInternalPadding
        return max(measured + horizontalChrome, minWidth)
    }

    public static func boxHeight(for density: DensityMode) -> CGFloat {
        switch density {
        case .standard: return 22.0
        case .compact: return 20.0
        }
    }
}

// MARK: - AppKit Finder-Style Auto-Sizing Inline Rename Box

/// Native macOS Finder-style inline rename editor whose width dynamically expands and shrinks
/// with every keystroke (including CJK / IME marked composition text), capped cleanly to the
/// available container width with smooth horizontal scrolling when overflowed.
@MainActor
final class FolioInlineRenameField: NSView, NSTextFieldDelegate {
    private let haloLayer: CALayer = {
        let layer = CALayer()
        layer.cornerRadius = 6.5
        layer.cornerCurve = .continuous
        layer.borderWidth = 2.0
        layer.zPosition = -2
        return layer
    }()

    private let boxLayer: CALayer = {
        let layer = CALayer()
        layer.cornerRadius = 4.5
        layer.cornerCurve = .continuous
        layer.borderWidth = 1.0
        layer.masksToBounds = true
        layer.zPosition = -1
        return layer
    }()

    private let textField: NSTextField = {
        let tf = NSTextField(string: "")
        tf.isEditable = true
        tf.isSelectable = true
        tf.isBordered = false
        tf.isBezeled = false
        tf.drawsBackground = false
        tf.backgroundColor = .clear
        tf.focusRingType = .none
        tf.maximumNumberOfLines = 1
        tf.lineBreakMode = .byClipping
        tf.cell?.usesSingleLineMode = true
        tf.cell?.wraps = false
        tf.cell?.isScrollable = true
        tf.translatesAutoresizingMaskIntoConstraints = false
        return tf
    }()

    private var widthConstraint: NSLayoutConstraint!
    private var heightConstraint: NSLayoutConstraint!
    private var leadingInsetConstraint: NSLayoutConstraint!
    private var trailingInsetConstraint: NSLayoutConstraint!

    private var minBoxWidth: CGFloat = InlineRenameSizing.defaultMinWidth
    private var maxBoxWidth: CGFloat = 240
    private var currentFont: NSFont = FolioTypography.nsItemFont(.standard, medium: false)
    private var currentAlignment: NSTextAlignment = .left
    private var isEditingSessionActive = false
    private var isActivatingSession = false
    private var hasScheduledDeferredResize = false
    private var pendingBeginSession: (text: String, selectionLength: Int)?
    private nonisolated(unsafe) var textStorageObserver: NSObjectProtocol?

    /// Invoked whenever the box's preferred width changes dynamically during typing.
    var onWidthChanged: ((CGFloat) -> Void)?
    /// Invoked whenever the live text value changes (used to keep SwiftUI bindings in sync).
    var onTextChanged: ((String) -> Void)?
    /// Invoked at most once per editing session: `(committedTextOrNilIfCancelled, shouldRestoreListFocus)`.
    var onFinishEditing: ((String?, Bool) -> Void)?

    var currentBoxWidth: CGFloat { widthConstraint.constant }
    var currentBoxHeight: CGFloat { heightConstraint.constant }
    var isEditingActive: Bool { isEditingSessionActive }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = textStorageObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func setupView() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        layer?.addSublayer(haloLayer)
        layer?.addSublayer(boxLayer)

        textField.delegate = self
        textField.font = currentFont
        textField.textColor = FolioColors.nsTextPrimary
        addSubview(textField)

        widthConstraint = widthAnchor.constraint(equalToConstant: minBoxWidth)
        widthConstraint.priority = .defaultHigh
        heightConstraint = heightAnchor.constraint(equalToConstant: InlineRenameSizing.boxHeight(for: .standard))
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        leadingInsetConstraint = textField.leadingAnchor.constraint(
            equalTo: leadingAnchor,
            constant: InlineRenameSizing.leadingTextInset
        )
        trailingInsetConstraint = textField.trailingAnchor.constraint(
            equalTo: trailingAnchor,
            constant: -InlineRenameSizing.trailingTextInset
        )

        NSLayoutConstraint.activate([
            widthConstraint,
            heightConstraint,
            leadingInsetConstraint,
            trailingInsetConstraint,
            textField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        refreshAppearanceColors()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: widthConstraint.constant, height: heightConstraint.constant)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        boxLayer.frame = bounds
        haloLayer.frame = bounds.insetBy(dx: -2.0, dy: -2.0)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshAppearanceColors()
        if window != nil, let pending = pendingBeginSession {
            pendingBeginSession = nil
            DispatchQueue.main.async { [weak self] in
                self?.activateEditingSession(text: pending.text, selectionLength: pending.selectionLength)
            }
        }
    }

    /// Keep focus inside the text field if the user clicks on the narrow padding rim of the rounded box.
    override func mouseDown(with event: NSEvent) {
        guard isEditingSessionActive else {
            super.mouseDown(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if textField.currentEditor() == nil {
            window?.makeFirstResponder(textField)
        }
        if let editor = textField.currentEditor() as? NSTextView {
            let len = (editor.string as NSString).length
            let pos = pt.x < textField.frame.minX ? 0 : len
            editor.selectedRange = NSRange(location: pos, length: 0)
        }
    }

    private func refreshAppearanceColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            boxLayer.backgroundColor = FolioColors.nsCanvas.cgColor
            boxLayer.borderColor = FolioColors.nsAccent.withAlphaComponent(0.90).cgColor
            haloLayer.borderColor = FolioColors.nsAccent.withAlphaComponent(0.28).cgColor
        }
        CATransaction.commit()
        textField.textColor = FolioColors.nsTextPrimary
    }

    // MARK: - Public Configuration & Lifecycle

    func configureStyle(
        font: NSFont,
        density: DensityMode,
        alignment: NSTextAlignment = .left,
        minWidth: CGFloat = InlineRenameSizing.defaultMinWidth,
        maxWidth: CGFloat
    ) {
        self.currentFont = font
        self.currentAlignment = alignment
        self.minBoxWidth = minWidth
        self.maxBoxWidth = max(minWidth, maxWidth)

        textField.font = font
        textField.alignment = alignment
        textField.textColor = FolioColors.nsTextPrimary

        heightConstraint.constant = InlineRenameSizing.boxHeight(for: density)
        if alignment == .center {
            leadingInsetConstraint.constant = InlineRenameSizing.centeredHorizontalInset
            trailingInsetConstraint.constant = -InlineRenameSizing.centeredHorizontalInset
        } else {
            leadingInsetConstraint.constant = InlineRenameSizing.leadingTextInset
            trailingInsetConstraint.constant = -InlineRenameSizing.trailingTextInset
        }

        updateDynamicWidth(forceLayout: false, notifyWidthChange: false)
    }

    func updateMaxWidth(_ maxWidth: CGFloat, notifyWidthChange: Bool = true) {
        let clamped = max(minBoxWidth, maxWidth)
        guard abs(self.maxBoxWidth - clamped) > 0.5 else { return }
        self.maxBoxWidth = clamped
        updateDynamicWidth(forceLayout: true, notifyWidthChange: notifyWidthChange)
    }

    func beginEditing(text: String, selectionLength: Int) {
        isEditingSessionActive = true
        textField.stringValue = text
        updateDynamicWidth(for: text, forceLayout: true, notifyWidthChange: false)

        if window != nil {
            pendingBeginSession = nil
            activateEditingSession(text: text, selectionLength: selectionLength)
        } else {
            pendingBeginSession = (text, selectionLength)
        }
    }

    func cancelWithoutNotifying() {
        pendingBeginSession = nil
        isEditingSessionActive = false
        detachTextStorageObserver()
        if let editor = textField.currentEditor(), window?.firstResponder === editor {
            window?.makeFirstResponder(nil)
        }
    }

    // MARK: - Internal Editing Activation & Live Resizing

    private func activateEditingSession(text: String, selectionLength: Int) {
        guard isEditingSessionActive, let window else { return }
        isActivatingSession = true
        defer { isActivatingSession = false }

        textField.stringValue = text
        updateDynamicWidth(for: text, forceLayout: true, notifyWidthChange: false)

        window.makeFirstResponder(textField)
        if let editor = textField.currentEditor() as? NSTextView {
            editor.textContainer?.lineFragmentPadding = 2.0
            editor.textContainerInset = .zero
            let totalLen = (text as NSString).length
            let clampedLen = min(max(selectionLength, 0), totalLen)
            editor.selectedRange = NSRange(location: 0, length: clampedLen)
            editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
            attachTextStorageObserver(for: editor)
        }
        updateDynamicWidth(for: text, forceLayout: true, notifyWidthChange: false)
    }

    private func attachTextStorageObserver(for editor: NSTextView) {
        detachTextStorageObserver()
        guard let storage = editor.textStorage else { return }
        textStorageObserver = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: storage,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleDeferredLiveTextUpdate()
            }
        }
    }

    /// Defers resize from `NSTextStorage.didProcessEditingNotification` until after TextKit 2 finishes
    /// its editing transaction (preventing `NSTextContentStorageBreakOnEnumerateWhileEditing`), while
    /// still updating before the next display commit for IME marked-text changes.
    private func scheduleDeferredLiveTextUpdate() {
        guard isEditingSessionActive, !hasScheduledDeferredResize else { return }
        hasScheduledDeferredResize = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasScheduledDeferredResize = false
            self.handleLiveTextUpdate()
        }
    }

    private func detachTextStorageObserver() {
        if let observer = textStorageObserver {
            NotificationCenter.default.removeObserver(observer)
            textStorageObserver = nil
        }
    }

    private func liveText() -> String {
        if let editor = textField.currentEditor() as? NSTextView {
            return editor.string
        }
        return textField.stringValue
    }

    private func handleLiveTextUpdate() {
        guard isEditingSessionActive else { return }
        let text = liveText()
        updateDynamicWidth(for: text, forceLayout: true, notifyWidthChange: true)
        onTextChanged?(text)
    }

    private func updateDynamicWidth(for explicitText: String? = nil, forceLayout: Bool, notifyWidthChange: Bool) {
        let text = explicitText ?? liveText()
        let desired = InlineRenameSizing.preferredBoxWidth(
            for: text,
            font: currentFont,
            minWidth: minBoxWidth,
            maxWidth: maxBoxWidth
        )
        let unconstrained = InlineRenameSizing.unconstrainedBoxWidth(
            for: text,
            font: currentFont,
            minWidth: minBoxWidth
        )
        let isClamped = unconstrained > maxBoxWidth + 0.5

        if abs(widthConstraint.constant - desired) > 0.5 {
            widthConstraint.constant = desired
            invalidateIntrinsicContentSize()
            if forceLayout {
                superview?.layoutSubtreeIfNeeded()
                layoutSubtreeIfNeeded()
            }
            if notifyWidthChange {
                onWidthChanged?(desired)
            }
        }

        if let editor = textField.currentEditor() as? NSTextView {
            if !isClamped, let clipView = editor.enclosingScrollView?.contentView {
                if abs(clipView.bounds.origin.x) > 0.5 {
                    clipView.scroll(to: NSPoint(x: 0, y: clipView.bounds.origin.y))
                    editor.enclosingScrollView?.reflectScrolledClipView(clipView)
                }
            }
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }

    private func finishSession(commit: Bool, restoreFocus: Bool) {
        guard isEditingSessionActive else { return }
        let proposed = liveText().trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingSessionActive = false
        pendingBeginSession = nil
        detachTextStorageObserver()
        onFinishEditing?(commit ? proposed : nil, restoreFocus)
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        handleLiveTextUpdate()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard isEditingSessionActive, !isActivatingSession else { return }
        let movement = (obj.userInfo?["NSTextMovement"] as? Int) ?? 0
        let cancelled = (movement == NSTextMovement.cancel.rawValue)
        let fromReturn = (movement == NSTextMovement.return.rawValue)
        finishSession(commit: !cancelled, restoreFocus: cancelled || fromReturn)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // Never intercept Return or Escape while a CJK/IME composition session has marked text.
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finishSession(commit: false, restoreFocus: true)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            finishSession(commit: true, restoreFocus: true)
            return true
        }
        return false
    }
}

// MARK: - SwiftUI Bridge (for Miller Columns)

/// SwiftUI wrapper around `FolioInlineRenameField` so Miller Columns shares the exact same
/// Finder-style auto-sizing inline rename box, stem selection, IME tracking, and focus behavior.
struct FolioInlineRenameSwiftUIField: View {
    @Binding var text: String
    let selectionLength: Int
    let font: NSFont
    let density: DensityMode
    let maxWidth: CGFloat
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    @State private var measuredWidth: CGFloat

    init(
        text: Binding<String>,
        selectionLength: Int,
        font: NSFont,
        density: DensityMode,
        maxWidth: CGFloat,
        onCommit: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self._text = text
        self.selectionLength = selectionLength
        self.font = font
        self.density = density
        self.maxWidth = maxWidth
        self.onCommit = onCommit
        self.onCancel = onCancel
        self._measuredWidth = State(
            initialValue: InlineRenameSizing.preferredBoxWidth(
                for: text.wrappedValue,
                font: font,
                maxWidth: maxWidth
            )
        )
    }

    var body: some View {
        FolioInlineRenameRepresentable(
            text: $text,
            measuredWidth: $measuredWidth,
            selectionLength: selectionLength,
            font: font,
            density: density,
            maxWidth: maxWidth,
            onCommit: onCommit,
            onCancel: onCancel
        )
        .frame(width: measuredWidth, height: InlineRenameSizing.boxHeight(for: density))
        .onChange(of: maxWidth) { _, newMax in
            measuredWidth = InlineRenameSizing.preferredBoxWidth(
                for: text,
                font: font,
                maxWidth: newMax
            )
        }
    }
}

private struct FolioInlineRenameRepresentable: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredWidth: CGFloat
    let selectionLength: Int
    let font: NSFont
    let density: DensityMode
    let maxWidth: CGFloat
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    final class Coordinator {
        var hasStarted = false
        var onCommit: (String) -> Void
        var onCancel: () -> Void

        init(onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
            self.onCommit = onCommit
            self.onCancel = onCancel
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onCommit: onCommit, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> FolioInlineRenameField {
        let field = FolioInlineRenameField()
        field.configureStyle(
            font: font,
            density: density,
            alignment: .left,
            maxWidth: maxWidth
        )
        field.onTextChanged = { updated in
            if text != updated {
                text = updated
            }
        }
        field.onWidthChanged = { newWidth in
            if abs(measuredWidth - newWidth) > 0.5 {
                measuredWidth = newWidth
            }
        }
        field.onFinishEditing = { [weak coordinator = context.coordinator] committed, _ in
            guard let coordinator else { return }
            if let committed {
                coordinator.onCommit(committed)
            } else {
                coordinator.onCancel()
            }
        }
        context.coordinator.hasStarted = true
        field.beginEditing(text: text, selectionLength: selectionLength)
        return field
    }

    func updateNSView(_ nsView: FolioInlineRenameField, context: Context) {
        context.coordinator.onCommit = onCommit
        context.coordinator.onCancel = onCancel
        nsView.updateMaxWidth(maxWidth, notifyWidthChange: false)
    }
}

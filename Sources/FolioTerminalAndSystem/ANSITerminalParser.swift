import AppKit
import Foundation
import FolioDesignSystem

/// ANSI SGR color representation supporting standard 16 colors, 256-color palette, and 24-bit TrueColor.
public enum ANSIColor: Equatable, Hashable, Sendable {
    case `default`
    case standard(UInt8)   // 0...7
    case bright(UInt8)     // 0...7
    case palette256(UInt8) // 0...255
    case rgb(UInt8, UInt8, UInt8)
}

/// Character attributes parsed from ANSI SGR escape sequences.
public struct TerminalCellStyle: Equatable, Hashable, Sendable {
    public var foreground: ANSIColor = .default
    public var background: ANSIColor = .default
    public var isBold: Bool = false
    public var isDim: Bool = false
    public var isItalic: Bool = false
    public var isUnderline: Bool = false
    public var isInverse: Bool = false

    public static let `default` = TerminalCellStyle()

    public init(
        foreground: ANSIColor = .default,
        background: ANSIColor = .default,
        isBold: Bool = false,
        isDim: Bool = false,
        isItalic: Bool = false,
        isUnderline: Bool = false,
        isInverse: Bool = false
    ) {
        self.foreground = foreground
        self.background = background
        self.isBold = isBold
        self.isDim = isDim
        self.isItalic = isItalic
        self.isUnderline = isUnderline
        self.isInverse = isInverse
    }
}

/// A single styled character cell in the terminal buffer.
public struct TerminalCell: Equatable, Sendable {
    public var character: Character
    public var style: TerminalCellStyle

    public init(character: Character = " ", style: TerminalCellStyle = .default) {
        self.character = character
        self.style = style
    }
}

/// Incremental VT100/ANSI escape sequence parser and scrollback line buffer.
///
/// Supports:
/// - SGR colors (16-color, bright, 256-color, 24-bit RGB, bold, dim, italic, underline, inverse)
/// - Basic cursor motion (CR, LF, BS, TAB, CUU/CUD/CUF/CUB, CHA, CUP, DCH, ICH)
/// - Screen & line clearing (`ESC[J`, `ESC[2J`, `ESC[3J`, `ESC[K`)
/// - OSC 7 working-directory notifications (`ESC]7;file://host/path BEL/ST`)
/// - OSC 0/1/2 window title updates
/// - Safe UTF-8 multibyte decoding across arbitrary PTY `read()` chunk boundaries
@MainActor
public final class ANSITerminalBuffer {
    public let maxScrollbackLines: Int

    public private(set) var lines: [[TerminalCell]] = [[]]
    public private(set) var cursorRow: Int = 0
    public private(set) var cursorCol: Int = 0
    public private(set) var currentStyle: TerminalCellStyle = .default
    public private(set) var windowTitle: String = "zsh"

    private enum ParseState {
        case normal
        case escape
        case csi
        case osc
        case oscEscape
        case charset
        case stringTerminated
        case stringTerminatedEscape
    }

    private var state: ParseState = .normal
    private var csiBuffer: [UInt8] = []
    private var oscBuffer: [UInt8] = []
    private var utf8Pending: [UInt8] = []
    private var utf8ExpectedLength: Int = 0

    public init(maxScrollbackLines: Int = 2000) {
        self.maxScrollbackLines = max(100, maxScrollbackLines)
    }

    public func clear() {
        lines = [[]]
        cursorRow = 0
        cursorCol = 0
        utf8Pending.removeAll(keepingCapacity: true)
        utf8ExpectedLength = 0
    }

    /// Feeds raw PTY output bytes into the state machine.
    public func feed(
        _ data: Data,
        onOSC7Directory: ((String) -> Void)? = nil,
        onTitleChange: ((String) -> Void)? = nil
    ) {
        for byte in data {
            processByte(byte, onOSC7Directory: onOSC7Directory, onTitleChange: onTitleChange)
        }
    }

    /// Plain text snapshot of the current buffer (useful for testing and clipboard export).
    public var plainText: String {
        lines.map { line in
            String(line.map(\.character))
        }.joined(separator: "\n")
    }

    /// Renders the styled terminal buffer into an `NSAttributedString` adapted to Light or Dark mode.
    public func attributedString(font: NSFont, isDark: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let boldFont = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold)
        let italicFont = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        let boldItalicFont = NSFontManager.shared.convert(boldFont, toHaveTrait: .italicFontMask)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.0
        paragraph.lineBreakMode = .byCharWrapping

        let defaultFG = isDark
            ? NSColor(srgbRed: 242 / 255, green: 243 / 255, blue: 245 / 255, alpha: 1.0)
            : NSColor(srgbRed: 29 / 255, green: 29 / 255, blue: 31 / 255, alpha: 1.0)
        let defaultBG = isDark
            ? NSColor(srgbRed: 18 / 255, green: 19 / 255, blue: 24 / 255, alpha: 1.0)
            : NSColor(srgbRed: 247 / 255, green: 248 / 255, blue: 251 / 255, alpha: 1.0)

        let newlineAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: defaultFG,
            .paragraphStyle: paragraph
        ]

        let lineCount = lines.count
        for (lineIndex, line) in lines.enumerated() {
            if !line.isEmpty {
                var runStart = 0
                while runStart < line.count {
                    let style = line[runStart].style
                    var runEnd = runStart + 1
                    while runEnd < line.count && line[runEnd].style == style {
                        runEnd += 1
                    }

                    var runString = String()
                    runString.reserveCapacity(runEnd - runStart)
                    for idx in runStart..<runEnd {
                        runString.append(line[idx].character)
                    }

                    let attrs = makeAttributes(
                        for: style,
                        regularFont: font,
                        boldFont: boldFont,
                        italicFont: italicFont,
                        boldItalicFont: boldItalicFont,
                        defaultFG: defaultFG,
                        defaultBG: defaultBG,
                        paragraphStyle: paragraph,
                        isDark: isDark
                    )
                    result.append(NSAttributedString(string: runString, attributes: attrs))
                    runStart = runEnd
                }
            }

            if lineIndex + 1 < lineCount {
                result.append(NSAttributedString(string: "\n", attributes: newlineAttrs))
            }
        }

        return result
    }

    // MARK: - Byte State Machine

    private func processByte(
        _ byte: UInt8,
        onOSC7Directory: ((String) -> Void)?,
        onTitleChange: ((String) -> Void)?
    ) {
        switch state {
        case .normal:
            processNormalByte(byte)

        case .escape:
            switch byte {
            case 0x5B: // '[' CSI
                csiBuffer.removeAll(keepingCapacity: true)
                state = .csi
            case 0x5D: // ']' OSC
                oscBuffer.removeAll(keepingCapacity: true)
                state = .osc
            case 0x28, 0x29, 0x2A, 0x2B: // Charset designation '(' ')' '*' '+'
                state = .charset
            case 0x50, 0x58, 0x5E, 0x5F: // DCS / SOS / PM / APC
                state = .stringTerminated
            case 0x4D: // 'M' Reverse Index
                cursorRow = max(0, cursorRow - 1)
                state = .normal
            case 0x63: // 'c' Full Reset (RIS)
                clear()
                currentStyle = .default
                state = .normal
            default:
                state = .normal
            }

        case .charset:
            state = .normal

        case .csi:
            if (0x40...0x7E).contains(byte) {
                executeCSI(finalByte: byte)
                csiBuffer.removeAll(keepingCapacity: true)
                state = .normal
            } else if csiBuffer.count < 128 {
                csiBuffer.append(byte)
            } else {
                csiBuffer.removeAll(keepingCapacity: true)
                state = .normal
            }

        case .osc:
            if byte == 0x07 { // BEL terminates OSC
                executeOSC(onOSC7Directory: onOSC7Directory, onTitleChange: onTitleChange)
                oscBuffer.removeAll(keepingCapacity: true)
                state = .normal
            } else if byte == 0x1B {
                state = .oscEscape
            } else if oscBuffer.count < 4096 {
                oscBuffer.append(byte)
            }

        case .oscEscape:
            executeOSC(onOSC7Directory: onOSC7Directory, onTitleChange: onTitleChange)
            oscBuffer.removeAll(keepingCapacity: true)
            state = .normal
            if byte != 0x5C { // If not ST ('\'), process the byte normally
                processNormalByte(byte)
            }

        case .stringTerminated:
            if byte == 0x07 {
                state = .normal
            } else if byte == 0x1B {
                state = .stringTerminatedEscape
            }

        case .stringTerminatedEscape:
            state = .normal
            if byte != 0x5C {
                processNormalByte(byte)
            }
        }
    }

    private func processNormalByte(_ byte: UInt8) {
        if byte == 0x1B { // ESC
            flushInvalidUTF8()
            state = .escape
            return
        }

        // Handle multi-byte UTF-8 continuation
        if utf8ExpectedLength > 0 {
            if (byte & 0xC0) == 0x80 {
                utf8Pending.append(byte)
                if utf8Pending.count == utf8ExpectedLength {
                    if let str = String(bytes: utf8Pending, encoding: .utf8) {
                        for ch in str {
                            putCharacter(ch)
                        }
                    }
                    utf8Pending.removeAll(keepingCapacity: true)
                    utf8ExpectedLength = 0
                }
                return
            } else {
                flushInvalidUTF8()
            }
        }

        switch byte {
        case 0x0D: // CR '\r'
            cursorCol = 0
        case 0x0A, 0x0B, 0x0C: // LF / VT / FF
            moveToNextLine()
        case 0x08: // BS '\b'
            cursorCol = max(0, cursorCol - 1)
        case 0x09: // TAB '\t'
            let nextTab = ((cursorCol / 8) + 1) * 8
            while cursorCol < nextTab {
                putCharacter(" ")
            }
        case 0x07: // BEL
            break
        case 0x00...0x1F, 0x7F:
            break
        case 0x20...0x7E:
            putCharacter(Character(UnicodeScalar(byte)))
        default:
            // Leading byte of UTF-8 sequence
            if (byte & 0xE0) == 0xC0 {
                utf8Pending = [byte]
                utf8ExpectedLength = 2
            } else if (byte & 0xF0) == 0xE0 {
                utf8Pending = [byte]
                utf8ExpectedLength = 3
            } else if (byte & 0xF8) == 0xF0 {
                utf8Pending = [byte]
                utf8ExpectedLength = 4
            }
        }
    }

    private func flushInvalidUTF8() {
        utf8Pending.removeAll(keepingCapacity: true)
        utf8ExpectedLength = 0
    }

    private func ensureCurrentLineExists() {
        while lines.count <= cursorRow {
            lines.append([])
        }
    }

    private func putCharacter(_ ch: Character) {
        ensureCurrentLineExists()
        if cursorCol > lines[cursorRow].count {
            let padCount = cursorCol - lines[cursorRow].count
            lines[cursorRow].append(contentsOf: repeatElement(TerminalCell(character: " ", style: .default), count: padCount))
        }
        let cell = TerminalCell(character: ch, style: currentStyle)
        if cursorCol == lines[cursorRow].count {
            lines[cursorRow].append(cell)
        } else {
            lines[cursorRow][cursorCol] = cell
        }
        cursorCol += 1
    }

    private func moveToNextLine() {
        cursorRow += 1
        ensureCurrentLineExists()
        if lines.count > maxScrollbackLines {
            let overflow = lines.count - maxScrollbackLines
            lines.removeFirst(overflow)
            cursorRow = max(0, cursorRow - overflow)
        }
    }

    // MARK: - CSI Dispatcher

    private func executeCSI(finalByte: UInt8) {
        let paramString = String(bytes: csiBuffer, encoding: .ascii) ?? ""
        // Ignore private mode sequences (e.g. ?2004h bracketed paste, ?25l cursor hide, ?1049h)
        if paramString.hasPrefix("?") || paramString.hasPrefix(">") || paramString.hasPrefix("=") {
            return
        }

        let params: [Int] = paramString.isEmpty
            ? []
            : paramString.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }

        switch finalByte {
        case 0x6D: // 'm' SGR
            applySGR(params.isEmpty ? [0] : params)

        case 0x4A: // 'J' Erase in Display
            let mode = params.first ?? 0
            switch mode {
            case 2, 3:
                clear()
            case 0:
                ensureCurrentLineExists()
                if cursorCol < lines[cursorRow].count {
                    lines[cursorRow].removeSubrange(cursorCol...)
                }
                if cursorRow + 1 < lines.count {
                    lines.removeSubrange((cursorRow + 1)...)
                }
            case 1:
                if cursorRow > 0 {
                    for r in 0..<cursorRow {
                        lines[r].removeAll()
                    }
                }
                ensureCurrentLineExists()
                let limit = min(cursorCol, lines[cursorRow].count)
                for c in 0..<limit {
                    lines[cursorRow][c] = TerminalCell(character: " ", style: .default)
                }
            default:
                break
            }

        case 0x4B: // 'K' Erase in Line
            ensureCurrentLineExists()
            let mode = params.first ?? 0
            switch mode {
            case 0:
                if cursorCol < lines[cursorRow].count {
                    lines[cursorRow].removeSubrange(cursorCol...)
                }
            case 1:
                let limit = min(cursorCol + 1, lines[cursorRow].count)
                for c in 0..<limit {
                    lines[cursorRow][c] = TerminalCell(character: " ", style: .default)
                }
            case 2:
                lines[cursorRow].removeAll(keepingCapacity: true)
            default:
                break
            }

        case 0x41: // 'A' Cursor Up
            let n = max(1, params.first ?? 1)
            cursorRow = max(0, cursorRow - n)

        case 0x42: // 'B' Cursor Down
            let n = max(1, params.first ?? 1)
            cursorRow += n
            ensureCurrentLineExists()

        case 0x43: // 'C' Cursor Forward
            let n = max(1, params.first ?? 1)
            cursorCol += n

        case 0x44: // 'D' Cursor Back
            let n = max(1, params.first ?? 1)
            cursorCol = max(0, cursorCol - n)

        case 0x47: // 'G' Cursor Horizontal Absolute (1-based)
            let col = max(1, params.first ?? 1)
            cursorCol = col - 1

        case 0x48, 0x66: // 'H' / 'f' Cursor Position (row;col 1-based)
            let row = max(1, params.first ?? 1)
            let col = max(1, params.count > 1 ? params[1] : 1)
            if row == 1 && col == 1 && lines.count <= 1 {
                cursorRow = 0
                cursorCol = 0
            } else {
                cursorCol = max(0, col - 1)
                if row - 1 < lines.count {
                    cursorRow = max(0, row - 1)
                }
            }

        case 0x50: // 'P' Delete Characters (DCH)
            ensureCurrentLineExists()
            let n = max(1, params.first ?? 1)
            if cursorCol < lines[cursorRow].count {
                let end = min(lines[cursorRow].count, cursorCol + n)
                lines[cursorRow].removeSubrange(cursorCol..<end)
            }

        case 0x40: // '@' Insert Blank Characters (ICH)
            ensureCurrentLineExists()
            let n = max(1, params.first ?? 1)
            if cursorCol <= lines[cursorRow].count {
                let blanks = Array(repeating: TerminalCell(character: " ", style: currentStyle), count: n)
                lines[cursorRow].insert(contentsOf: blanks, at: cursorCol)
            }

        default:
            break
        }
    }

    private func applySGR(_ params: [Int]) {
        var i = 0
        while i < params.count {
            let code = params[i]
            switch code {
            case 0:
                currentStyle = .default
            case 1:
                currentStyle.isBold = true
            case 2:
                currentStyle.isDim = true
            case 3:
                currentStyle.isItalic = true
            case 4:
                currentStyle.isUnderline = true
            case 7:
                currentStyle.isInverse = true
            case 22:
                currentStyle.isBold = false
                currentStyle.isDim = false
            case 23:
                currentStyle.isItalic = false
            case 24:
                currentStyle.isUnderline = false
            case 27:
                currentStyle.isInverse = false
            case 30...37:
                currentStyle.foreground = .standard(UInt8(code - 30))
            case 38:
                if i + 2 < params.count && params[i + 1] == 5 {
                    let idx = UInt8(clamping: params[i + 2])
                    currentStyle.foreground = .palette256(idx)
                    i += 2
                } else if i + 4 < params.count && params[i + 1] == 2 {
                    let r = UInt8(clamping: params[i + 2])
                    let g = UInt8(clamping: params[i + 3])
                    let b = UInt8(clamping: params[i + 4])
                    currentStyle.foreground = .rgb(r, g, b)
                    i += 4
                }
            case 39:
                currentStyle.foreground = .default
            case 40...47:
                currentStyle.background = .standard(UInt8(code - 40))
            case 48:
                if i + 2 < params.count && params[i + 1] == 5 {
                    let idx = UInt8(clamping: params[i + 2])
                    currentStyle.background = .palette256(idx)
                    i += 2
                } else if i + 4 < params.count && params[i + 1] == 2 {
                    let r = UInt8(clamping: params[i + 2])
                    let g = UInt8(clamping: params[i + 3])
                    let b = UInt8(clamping: params[i + 4])
                    currentStyle.background = .rgb(r, g, b)
                    i += 4
                }
            case 49:
                currentStyle.background = .default
            case 90...97:
                currentStyle.foreground = .bright(UInt8(code - 90))
            case 100...107:
                currentStyle.background = .bright(UInt8(code - 100))
            default:
                break
            }
            i += 1
        }
    }

    // MARK: - OSC Dispatcher

    private func executeOSC(
        onOSC7Directory: ((String) -> Void)?,
        onTitleChange: ((String) -> Void)?
    ) {
        guard let payload = String(bytes: oscBuffer, encoding: .utf8),
              let semiIndex = payload.firstIndex(of: ";") else {
            return
        }
        let code = String(payload[..<semiIndex])
        let value = String(payload[payload.index(after: semiIndex)...])

        switch code {
        case "7":
            if let path = Self.parseOSC7FilePath(from: value) {
                onOSC7Directory?(path)
            }
        case "0", "1", "2":
            let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                windowTitle = cleaned
                onTitleChange?(cleaned)
            }
        default:
            break
        }
    }

    /// Parses an OSC 7 payload such as `file://Mac.local/Users/alice/My%20Docs` or raw UTF-8 `file://host/Users/中文`.
    public static func parseOSC7FilePath(from rawURI: String) -> String? {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("file://") else {
            return trimmed.hasPrefix("/") ? trimmed : nil
        }

        if let url = URL(string: trimmed), url.isFileURL, !url.path.isEmpty {
            return url.path
        }

        // Fallback for unescaped spaces or non-ASCII UTF-8 paths emitted directly from zsh $PWD
        let afterScheme = trimmed.dropFirst("file://".count)
        guard let firstSlash = afterScheme.firstIndex(of: "/") else {
            return nil
        }
        let rawPath = String(afterScheme[firstSlash...])
        return rawPath.removingPercentEncoding ?? rawPath
    }

    // MARK: - Adaptive Color Resolution

    private func makeAttributes(
        for style: TerminalCellStyle,
        regularFont: NSFont,
        boldFont: NSFont,
        italicFont: NSFont,
        boldItalicFont: NSFont,
        defaultFG: NSColor,
        defaultBG: NSColor,
        paragraphStyle: NSParagraphStyle,
        isDark: Bool
    ) -> [NSAttributedString.Key: Any] {
        let resolvedFont: NSFont
        switch (style.isBold, style.isItalic) {
        case (true, true): resolvedFont = boldItalicFont
        case (true, false): resolvedFont = boldFont
        case (false, true): resolvedFont = italicFont
        case (false, false): resolvedFont = regularFont
        }

        var fg = resolveColor(style.foreground, fallback: defaultFG, isDark: isDark)
        var bg: NSColor? = style.background == .default
            ? nil
            : resolveColor(style.background, fallback: defaultBG, isDark: isDark)

        if style.isInverse {
            let oldFG = fg
            fg = bg ?? defaultBG
            bg = oldFG
        }

        if style.isDim {
            fg = fg.withAlphaComponent(fg.alphaComponent * 0.62)
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .font: resolvedFont,
            .foregroundColor: fg,
            .paragraphStyle: paragraphStyle
        ]
        if let bg {
            attrs[.backgroundColor] = bg
        }
        if style.isUnderline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return attrs
    }

    private func resolveColor(_ color: ANSIColor, fallback: NSColor, isDark: Bool) -> NSColor {
        switch color {
        case .default:
            return fallback
        case .standard(let idx):
            return standardColor(idx, bright: false, isDark: isDark)
        case .bright(let idx):
            return standardColor(idx, bright: true, isDark: isDark)
        case .palette256(let idx):
            return xterm256Color(idx, isDark: isDark)
        case .rgb(let r, let g, let b):
            return NSColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0
            )
        }
    }

    private func standardColor(_ index: UInt8, bright: Bool, isDark: Bool) -> NSColor {
        func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
            NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1.0)
        }

        if isDark {
            if !bright {
                switch index {
                case 0: return c(58, 61, 72)
                case 1: return c(248, 113, 113)
                case 2: return c(74, 222, 128)
                case 3: return c(250, 204, 21)
                case 4: return c(96, 165, 250)
                case 5: return c(192, 132, 252)
                case 6: return c(45, 212, 191)
                case 7: return c(226, 232, 240)
                default: return c(242, 243, 245)
                }
            } else {
                switch index {
                case 0: return c(120, 125, 140)
                case 1: return c(252, 165, 165)
                case 2: return c(134, 239, 172)
                case 3: return c(253, 224, 71)
                case 4: return c(147, 197, 253)
                case 5: return c(216, 180, 254)
                case 6: return c(94, 234, 212)
                case 7: return c(255, 255, 255)
                default: return c(255, 255, 255)
                }
            }
        } else {
            if !bright {
                switch index {
                case 0: return c(30, 41, 59)
                case 1: return c(205, 38, 38)
                case 2: return c(21, 128, 61)
                case 3: return c(180, 83, 9)
                case 4: return c(3, 105, 161)
                case 5: return c(147, 51, 234)
                case 6: return c(14, 116, 144)
                case 7: return c(100, 116, 139)
                default: return c(29, 29, 31)
                }
            } else {
                switch index {
                case 0: return c(100, 116, 139)
                case 1: return c(220, 38, 38)
                case 2: return c(22, 163, 74)
                case 3: return c(217, 119, 6)
                case 4: return c(2, 132, 199)
                case 5: return c(168, 85, 247)
                case 6: return c(8, 145, 178)
                case 7: return c(51, 65, 85)
                default: return c(29, 29, 31)
                }
            }
        }
    }

    private func xterm256Color(_ index: UInt8, isDark: Bool) -> NSColor {
        if index < 8 {
            return standardColor(index, bright: false, isDark: isDark)
        } else if index < 16 {
            return standardColor(index - 8, bright: true, isDark: isDark)
        } else if index < 232 {
            let v = Int(index - 16)
            let r = v / 36
            let g = (v % 36) / 6
            let b = v % 6
            let levels: [CGFloat] = [0, 95, 135, 175, 215, 255]
            return NSColor(
                srgbRed: levels[r] / 255.0,
                green: levels[g] / 255.0,
                blue: levels[b] / 255.0,
                alpha: 1.0
            )
        } else {
            let gray = CGFloat(8 + Int(index - 232) * 10) / 255.0
            return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1.0)
        }
    }
}

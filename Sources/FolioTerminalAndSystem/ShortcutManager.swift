import AppKit
import Carbon
import Foundation
import Observation
import SwiftUI

/// Built-in Enter key behavior preset toggleable in Folio Settings.
public enum EnterKeyPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    /// macOS Finder classic: Enter renames selected item, Cmd+O opens item.
    case macOSClassic
    /// Efficiency / Windows-style: Enter opens selected item, F2 renames item.
    case efficiency

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .macOSClassic: return "macOS 经典（Enter 重命名 / ⌘O 打开）"
        case .efficiency: return "效率模式（Enter 打开 / F2 重命名）"
        }
    }

    public var shortTitle: String {
        switch self {
        case .macOSClassic: return "Enter 重命名"
        case .efficiency: return "Enter 打开"
        }
    }
}

/// Logical grouping of Folio keyboard shortcuts for Settings UI presentation.
public enum ShortcutCategory: String, CaseIterable, Sendable, Identifiable {
    case windowAndTabs
    case viewsAndPanels
    case navigationAndSearch
    case fileOperations

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .windowAndTabs: return "窗口与标签"
        case .viewsAndPanels: return "视图与面板"
        case .navigationAndSearch: return "导航与搜索"
        case .fileOperations: return "文件操作"
        }
    }
}

/// Modifier key bitmask bridging AppKit `NSEvent.ModifierFlags`, SwiftUI `EventModifiers`,
/// and Carbon `RegisterEventHotKey` modifier flags.
public struct KeyModifiers: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let command = KeyModifiers(rawValue: 1 << 0)
    public static let option  = KeyModifiers(rawValue: 1 << 1)
    public static let control = KeyModifiers(rawValue: 1 << 2)
    public static let shift   = KeyModifiers(rawValue: 1 << 3)

    public init(nsFlags: NSEvent.ModifierFlags) {
        var value: UInt32 = 0
        if nsFlags.contains(.command) { value |= KeyModifiers.command.rawValue }
        if nsFlags.contains(.option) { value |= KeyModifiers.option.rawValue }
        if nsFlags.contains(.control) { value |= KeyModifiers.control.rawValue }
        if nsFlags.contains(.shift) { value |= KeyModifiers.shift.rawValue }
        self.rawValue = value
    }

    public var nsEventFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.option) { flags.insert(.option) }
        if contains(.control) { flags.insert(.control) }
        if contains(.shift) { flags.insert(.shift) }
        return flags
    }

    public var swiftUIModifiers: SwiftUI.EventModifiers {
        var mods: SwiftUI.EventModifiers = []
        if contains(.command) { mods.insert(.command) }
        if contains(.option) { mods.insert(.option) }
        if contains(.control) { mods.insert(.control) }
        if contains(.shift) { mods.insert(.shift) }
        return mods
    }

    public var carbonModifiers: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) { flags |= UInt32(cmdKey) }
        if contains(.option) { flags |= UInt32(optionKey) }
        if contains(.control) { flags |= UInt32(controlKey) }
        if contains(.shift) { flags |= UInt32(shiftKey) }
        return flags
    }

    /// Standard Apple menu symbol order: ⌃⌥⇧⌘
    public var symbolString: String {
        var result = ""
        if contains(.control) { result += "⌃" }
        if contains(.option) { result += "⌥" }
        if contains(.shift) { result += "⇧" }
        if contains(.command) { result += "⌘" }
        return result
    }
}

/// Serializable keyboard shortcut representation using Carbon virtual key codes.
public struct KeyCombo: Hashable, Codable, Sendable {
    public var keyCode: UInt32
    public var keyDisplay: String
    public var modifiers: KeyModifiers

    public init(keyCode: UInt32, keyDisplay: String, modifiers: KeyModifiers = []) {
        self.keyCode = keyCode
        self.keyDisplay = keyDisplay
        self.modifiers = modifiers
    }

    public var displayString: String {
        modifiers.symbolString + keyDisplay
    }

    /// Creates a `KeyCombo` from an AppKit key-down event (used by shortcut recorder controls).
    public init?(event: NSEvent) {
        let code = UInt32(event.keyCode)
        guard let label = Self.displayName(forKeyCode: code, fallbackCharacters: event.charactersIgnoringModifiers) else {
            return nil
        }
        self.keyCode = code
        self.keyDisplay = label
        self.modifiers = KeyModifiers(nsFlags: event.modifierFlags)
    }

    public func matches(event: NSEvent) -> Bool {
        let relevantFlags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return UInt32(event.keyCode) == keyCode && KeyModifiers(nsFlags: relevantFlags) == modifiers
    }

    /// SwiftUI `KeyEquivalent` for menu key equivalents. Returns `nil` for combos SwiftUI cannot
    /// represent (e.g. F1–F12, media keys); callers omit `keyboardShortcut` and the local key
    /// monitor still dispatches the action dynamically.
    public var swiftUIKeyEquivalent: KeyEquivalent? {
        switch Int(keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: return .return
        case kVK_Space: return .space
        case kVK_Escape: return .escape
        case kVK_Tab: return .tab
        case kVK_Delete: return .delete
        case kVK_ForwardDelete: return .deleteForward
        case kVK_UpArrow: return .upArrow
        case kVK_DownArrow: return .downArrow
        case kVK_LeftArrow: return .leftArrow
        case kVK_RightArrow: return .rightArrow
        case kVK_Home: return .home
        case kVK_End: return .end
        case kVK_PageUp: return .pageUp
        case kVK_PageDown: return .pageDown
        default:
            // Function keys (F1–F12) and other non-character keys have no SwiftUI key equivalent.
            guard keyDisplay.count == 1, let ch = keyDisplay.lowercased().first else {
                return nil
            }
            return KeyEquivalent(ch)
        }
    }

    /// SwiftUI `KeyboardShortcut` suitable for a menu item, or `nil` when the combo cannot be
    /// represented as a menu key equivalent (e.g. F2).
    public var swiftUIKeyboardShortcut: KeyboardShortcut? {
        guard let equivalent = swiftUIKeyEquivalent else { return nil }
        return KeyboardShortcut(equivalent, modifiers: modifiers.swiftUIModifiers)
    }

    public static func displayName(forKeyCode keyCode: UInt32, fallbackCharacters: String? = nil) -> String? {
        switch Int(keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: return "↩"
        case kVK_Space: return "Space"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Escape: return "⎋"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Grave: return "`"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        default:
            if let chars = fallbackCharacters?.trimmingCharacters(in: .whitespacesAndNewlines),
               !chars.isEmpty {
                return chars.uppercased()
            }
            return nil
        }
    }
}

/// Complete set of customizable Folio actions matching the design specification.
public enum ShortcutAction: String, CaseIterable, Codable, Sendable, Identifiable {
    // Window & Tabs
    case newTab
    case closeTab
    case reopenClosedTab
    case toggleDualPane
    case switchPaneFocus

    // Views & Panels
    case viewList
    case viewGrid
    case viewColumns
    case toggleSidebar
    case toggleInspector
    case toggleTerminal
    case commandPalette
    case toggleHiddenFiles

    // Navigation & Search
    case goBack
    case goForward
    case goUp
    case focusAddressBar
    case goToFolder
    case filterCurrentFolder
    case spotlightSearch

    // File Operations
    case openItem
    case renameItem
    case batchRename
    case cutItems
    case copyItems
    case pasteItems
    case copyAbsolutePath
    case openInTerminal
    case newFile
    case newFolder
    case quickLook
    case showInspectorInfo
    case moveToTrash
    case undo
    case redo

    public var id: String { rawValue }

    public var category: ShortcutCategory {
        switch self {
        case .newTab, .closeTab, .reopenClosedTab, .toggleDualPane, .switchPaneFocus:
            return .windowAndTabs
        case .viewList, .viewGrid, .viewColumns, .toggleSidebar, .toggleInspector,
             .toggleTerminal, .commandPalette, .toggleHiddenFiles:
            return .viewsAndPanels
        case .goBack, .goForward, .goUp, .focusAddressBar, .goToFolder,
             .filterCurrentFolder, .spotlightSearch:
            return .navigationAndSearch
        case .openItem, .renameItem, .batchRename, .cutItems, .copyItems, .pasteItems,
             .copyAbsolutePath, .openInTerminal, .newFile, .newFolder, .quickLook,
             .showInspectorInfo, .moveToTrash, .undo, .redo:
            return .fileOperations
        }
    }

    public var localizedTitle: String {
        switch self {
        case .newTab: return "新建标签页"
        case .closeTab: return "关闭标签页"
        case .reopenClosedTab: return "恢复已关闭的标签页"
        case .toggleDualPane: return "切换单栏 / 左右双栏"
        case .switchPaneFocus: return "切换左右双栏焦点"
        case .viewList: return "切换列表视图"
        case .viewGrid: return "切换图标网格视图"
        case .viewColumns: return "切换分栏视图"
        case .toggleSidebar: return "显示 / 隐藏左侧栏"
        case .toggleInspector: return "显示 / 隐藏右侧 Inspector"
        case .toggleTerminal: return "展开 / 收起内嵌同步终端"
        case .commandPalette: return "打开全局命令面板"
        case .toggleHiddenFiles: return "显示 / 隐藏隐藏文件"
        case .goBack: return "后退"
        case .goForward: return "前进"
        case .goUp: return "返回上级目录"
        case .focusAddressBar: return "编辑路径地址栏"
        case .goToFolder: return "前往文件夹"
        case .filterCurrentFolder: return "当前目录瞬时过滤"
        case .spotlightSearch: return "Spotlight 全局搜索"
        case .openItem: return "打开选中项"
        case .renameItem: return "重命名选中项"
        case .batchRename: return "可视化批量重命名"
        case .cutItems: return "剪切（幽灵剪切板）"
        case .copyItems: return "复制"
        case .pasteItems: return "粘贴"
        case .copyAbsolutePath: return "复制绝对路径"
        case .openInTerminal: return "在外部终端中打开"
        case .newFile: return "新建文件"
        case .newFolder: return "新建文件夹"
        case .quickLook: return "快速查看（Quick Look）"
        case .showInspectorInfo: return "显示简介"
        case .moveToTrash: return "移至废纸篓"
        case .undo: return "撤销上次文件操作"
        case .redo: return "重做文件操作"
        }
    }
}

/// Persistent shortcut registry with built-in Enter-key preset toggle (`macOSClassic` vs `efficiency`)
/// and per-action custom override storage.
@MainActor
@Observable
public final class ShortcutManager {
    public static let shared = ShortcutManager()

    private enum DefaultsKey {
        static let enterKeyPreset = "folio.shortcuts.enterKeyPreset"
        static let customOverrides = "folio.shortcuts.customOverrides"
    }

    /// Active Enter-key preset: macOS Classic (Enter = Rename) vs Efficiency (Enter = Open / F2 = Rename).
    public var enterKeyPreset: EnterKeyPreset {
        didSet {
            defaults.set(enterKeyPreset.rawValue, forKey: DefaultsKey.enterKeyPreset)
            // Switching presets clears explicit overrides on openItem/renameItem so the preset takes effect immediately.
            if oldValue != enterKeyPreset {
                customOverrides.removeValue(forKey: .openItem)
                customOverrides.removeValue(forKey: .renameItem)
                persistOverrides()
            }
        }
    }

    public private(set) var customOverrides: [ShortcutAction: KeyCombo] = [:]

    public var enterOpensItem: Bool { enterKeyPreset == .efficiency }
    public var enterRenamesItem: Bool { enterKeyPreset == .macOSClassic }

    private let defaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults
        if let raw = userDefaults.string(forKey: DefaultsKey.enterKeyPreset),
           let preset = EnterKeyPreset(rawValue: raw) {
            self.enterKeyPreset = preset
        } else {
            self.enterKeyPreset = .macOSClassic
        }
        loadOverrides()
    }

    // MARK: - Resolution & Customization

    public func defaultShortcut(for action: ShortcutAction) -> KeyCombo {
        switch action {
        case .newTab:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_T), keyDisplay: "T", modifiers: [.command])
        case .closeTab:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_W), keyDisplay: "W", modifiers: [.command])
        case .reopenClosedTab:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_T), keyDisplay: "T", modifiers: [.command, .shift])
        case .toggleDualPane:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_Backslash), keyDisplay: "\\", modifiers: [.command])
        case .switchPaneFocus:
            return KeyCombo(keyCode: UInt32(kVK_Tab), keyDisplay: "⇥", modifiers: [])

        case .viewList:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_1), keyDisplay: "1", modifiers: [.command, .option])
        case .viewGrid:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_2), keyDisplay: "2", modifiers: [.command, .option])
        case .viewColumns:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_3), keyDisplay: "3", modifiers: [.command, .option])
        case .toggleSidebar:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_S), keyDisplay: "S", modifiers: [.command, .option])
        case .toggleInspector:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_I), keyDisplay: "I", modifiers: [.command, .option])
        case .toggleTerminal:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_J), keyDisplay: "J", modifiers: [.command])
        case .commandPalette:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_K), keyDisplay: "K", modifiers: [.command])
        case .toggleHiddenFiles:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_Period), keyDisplay: ".", modifiers: [.command, .shift])

        case .goBack:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_LeftBracket), keyDisplay: "[", modifiers: [.command])
        case .goForward:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_RightBracket), keyDisplay: "]", modifiers: [.command])
        case .goUp:
            return KeyCombo(keyCode: UInt32(kVK_UpArrow), keyDisplay: "↑", modifiers: [.command])
        case .focusAddressBar:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_L), keyDisplay: "L", modifiers: [.command])
        case .goToFolder:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_G), keyDisplay: "G", modifiers: [.command, .shift])
        case .filterCurrentFolder:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_F), keyDisplay: "F", modifiers: [.command])
        case .spotlightSearch:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_F), keyDisplay: "F", modifiers: [.command, .shift])

        case .openItem:
            switch enterKeyPreset {
            case .macOSClassic:
                return KeyCombo(keyCode: UInt32(kVK_ANSI_O), keyDisplay: "O", modifiers: [.command])
            case .efficiency:
                return KeyCombo(keyCode: UInt32(kVK_Return), keyDisplay: "↩", modifiers: [])
            }
        case .renameItem:
            switch enterKeyPreset {
            case .macOSClassic:
                return KeyCombo(keyCode: UInt32(kVK_Return), keyDisplay: "↩", modifiers: [])
            case .efficiency:
                return KeyCombo(keyCode: UInt32(kVK_F2), keyDisplay: "F2", modifiers: [])
            }
        case .batchRename:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_R), keyDisplay: "R", modifiers: [.command, .shift])
        case .cutItems:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_X), keyDisplay: "X", modifiers: [.command])
        case .copyItems:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_C), keyDisplay: "C", modifiers: [.command])
        case .pasteItems:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_V), keyDisplay: "V", modifiers: [.command])
        case .copyAbsolutePath:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_C), keyDisplay: "C", modifiers: [.command, .option])
        case .openInTerminal:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_Grave), keyDisplay: "`", modifiers: [.control])
        case .newFile:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_N), keyDisplay: "N", modifiers: [.command, .option])
        case .newFolder:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_N), keyDisplay: "N", modifiers: [.command, .shift])
        case .quickLook:
            return KeyCombo(keyCode: UInt32(kVK_Space), keyDisplay: "Space", modifiers: [])
        case .showInspectorInfo:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_I), keyDisplay: "I", modifiers: [.command])
        case .moveToTrash:
            return KeyCombo(keyCode: UInt32(kVK_Delete), keyDisplay: "⌫", modifiers: [.command])
        case .undo:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_Z), keyDisplay: "Z", modifiers: [.command])
        case .redo:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_Z), keyDisplay: "Z", modifiers: [.command, .shift])
        }
    }

    public func shortcut(for action: ShortcutAction) -> KeyCombo {
        customOverrides[action] ?? defaultShortcut(for: action)
    }

    /// SwiftUI menu shortcut for `action`'s current mapping, or `nil` when the combo cannot be
    /// represented as a menu key equivalent (e.g. F2). Menu items with a `nil` shortcut omit
    /// `keyboardShortcut`; `MainBrowserView`'s local key monitor still dispatches the action.
    public func keyboardShortcut(for action: ShortcutAction) -> KeyboardShortcut? {
        shortcut(for: action).swiftUIKeyboardShortcut
    }

    public func isCustomized(_ action: ShortcutAction) -> Bool {
        customOverrides[action] != nil
    }

    public func setShortcut(_ combo: KeyCombo, for action: ShortcutAction) {
        if combo == defaultShortcut(for: action) {
            customOverrides.removeValue(forKey: action)
        } else {
            customOverrides[action] = combo
        }
        persistOverrides()
    }

    public func resetShortcut(for action: ShortcutAction) {
        customOverrides.removeValue(forKey: action)
        persistOverrides()
    }

    public func resetAllToDefaults() {
        customOverrides.removeAll()
        persistOverrides()
    }

    /// Matches an incoming `NSEvent` against all active shortcuts (honoring the active Enter-key preset).
    public func action(matching event: NSEvent) -> ShortcutAction? {
        for action in ShortcutAction.allCases {
            if shortcut(for: action).matches(event: event) {
                return action
            }
        }
        return nil
    }

    // MARK: - Persistence

    private func loadOverrides() {
        guard let data = defaults.data(forKey: DefaultsKey.customOverrides),
              let rawDict = try? JSONDecoder().decode([String: KeyCombo].self, from: data) else {
            customOverrides = [:]
            return
        }
        var decoded: [ShortcutAction: KeyCombo] = [:]
        for (rawKey, combo) in rawDict {
            if let action = ShortcutAction(rawValue: rawKey) {
                decoded[action] = combo
            }
        }
        customOverrides = decoded
    }

    private func persistOverrides() {
        var rawDict: [String: KeyCombo] = [:]
        for (action, combo) in customOverrides {
            rawDict[action.rawValue] = combo
        }
        if let data = try? JSONEncoder().encode(rawDict) {
            defaults.set(data, forKey: DefaultsKey.customOverrides)
        }
    }
}

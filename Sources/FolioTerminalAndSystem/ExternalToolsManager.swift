import AppKit
import FolioCore
import Foundation
import Observation

/// Category of supported external developer tools.
public enum ExternalToolKind: String, Codable, Sendable, CaseIterable {
    case terminal
    case editor

    public var localizedTitle: String {
        switch self {
        case .terminal: return "终端"
        case .editor: return "编辑器"
        }
    }
}

/// Metadata for an installed external Terminal or Code Editor application.
public struct ExternalToolApp: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let bundleIdentifier: String
    public let kind: ExternalToolKind
    public let appURL: URL
    public let isInstalled: Bool

    public init(
        id: String,
        name: String,
        bundleIdentifier: String,
        kind: ExternalToolKind,
        appURL: URL,
        isInstalled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.kind = kind
        self.appURL = appURL
        self.isInstalled = isInstalled
    }
}

private struct ExternalToolSpec: Sendable {
    let id: String
    let name: String
    let bundleIdentifiers: [String]
    let bundleFilenames: [String]
    let kind: ExternalToolKind
}

/// Automatically detects installed macOS Terminals and Code Editors, persists user default
/// preferences, and launches files/directories directly into the chosen external tool.
@MainActor
@Observable
public final class ExternalToolsManager {
    public static let shared = ExternalToolsManager()

    private enum DefaultsKey {
        static let defaultTerminalID = "folio.externalTools.defaultTerminalID"
        static let defaultEditorID = "folio.externalTools.defaultEditorID"
    }

    private static let catalog: [ExternalToolSpec] = [
        // Terminals
        ExternalToolSpec(
            id: "terminal",
            name: "终端 (Terminal)",
            bundleIdentifiers: ["com.apple.Terminal"],
            bundleFilenames: ["Terminal.app"],
            kind: .terminal
        ),
        ExternalToolSpec(
            id: "iterm2",
            name: "iTerm2",
            bundleIdentifiers: ["com.googlecode.iterm2"],
            bundleFilenames: ["iTerm.app", "iTerm2.app"],
            kind: .terminal
        ),
        ExternalToolSpec(
            id: "warp",
            name: "Warp",
            bundleIdentifiers: ["dev.warp.Warp-Stable", "dev.warp.Warp"],
            bundleFilenames: ["Warp.app"],
            kind: .terminal
        ),
        ExternalToolSpec(
            id: "ghostty",
            name: "Ghostty",
            bundleIdentifiers: ["com.mitchellh.ghostty"],
            bundleFilenames: ["Ghostty.app"],
            kind: .terminal
        ),
        ExternalToolSpec(
            id: "kitty",
            name: "Kitty",
            bundleIdentifiers: ["net.kovidgoyal.kitty"],
            bundleFilenames: ["kitty.app", "Kitty.app"],
            kind: .terminal
        ),
        ExternalToolSpec(
            id: "alacritty",
            name: "Alacritty",
            bundleIdentifiers: ["org.alacritty", "io.alacritty"],
            bundleFilenames: ["Alacritty.app"],
            kind: .terminal
        ),

        // Editors
        ExternalToolSpec(
            id: "cursor",
            name: "Cursor",
            bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
            bundleFilenames: ["Cursor.app"],
            kind: .editor
        ),
        ExternalToolSpec(
            id: "vscode",
            name: "Visual Studio Code",
            bundleIdentifiers: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"],
            bundleFilenames: ["Visual Studio Code.app", "Visual Studio Code - Insiders.app"],
            kind: .editor
        ),
        ExternalToolSpec(
            id: "xcode",
            name: "Xcode",
            bundleIdentifiers: ["com.apple.dt.Xcode"],
            bundleFilenames: ["Xcode.app"],
            kind: .editor
        ),
        ExternalToolSpec(
            id: "zed",
            name: "Zed",
            bundleIdentifiers: ["dev.zed.Zed", "dev.zed.Zed-Preview"],
            bundleFilenames: ["Zed.app", "Zed Preview.app"],
            kind: .editor
        ),
        ExternalToolSpec(
            id: "sublime",
            name: "Sublime Text",
            bundleIdentifiers: ["com.sublimetext.4", "com.sublimetext.3", "com.sublimetext.2"],
            bundleFilenames: ["Sublime Text.app"],
            kind: .editor
        )
    ]

    public private(set) var installedTerminals: [ExternalToolApp] = []
    public private(set) var installedEditors: [ExternalToolApp] = []

    public var defaultTerminalID: String {
        didSet {
            defaults.set(defaultTerminalID, forKey: DefaultsKey.defaultTerminalID)
        }
    }

    public var defaultEditorID: String {
        didSet {
            defaults.set(defaultEditorID, forKey: DefaultsKey.defaultEditorID)
        }
    }

    /// Preferred default terminal (falls back to first detected terminal).
    public var defaultTerminal: ExternalToolApp? {
        installedTerminals.first(where: { $0.id == defaultTerminalID })
            ?? installedTerminals.first
    }

    /// Preferred default code editor (falls back to first detected editor).
    public var defaultEditor: ExternalToolApp? {
        installedEditors.first(where: { $0.id == defaultEditorID })
            ?? installedEditors.first
    }

    public var allInstalledTools: [ExternalToolApp] {
        installedTerminals + installedEditors
    }

    private let defaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.defaults = userDefaults
        self.defaultTerminalID = userDefaults.string(forKey: DefaultsKey.defaultTerminalID) ?? ""
        self.defaultEditorID = userDefaults.string(forKey: DefaultsKey.defaultEditorID) ?? ""
        rescanInstalledTools()
    }

    // MARK: - Discovery

    /// Rescans `/Applications`, `/System/Applications`, `/System/Applications/Utilities`,
    /// `~/Applications`, and LaunchServices for installed terminals and code editors.
    public func rescanInstalledTools() {
        let searchRoots: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]

        var terminals: [ExternalToolApp] = []
        var editors: [ExternalToolApp] = []

        for spec in Self.catalog {
            guard let (appURL, matchedBundleID) = locateApp(spec: spec, searchRoots: searchRoots) else {
                continue
            }
            let tool = ExternalToolApp(
                id: spec.id,
                name: spec.name,
                bundleIdentifier: matchedBundleID,
                kind: spec.kind,
                appURL: appURL,
                isInstalled: true
            )
            switch spec.kind {
            case .terminal:
                terminals.append(tool)
            case .editor:
                editors.append(tool)
            }
        }

        installedTerminals = terminals
        installedEditors = editors

        // Ensure sensible defaults are populated on first launch or if a previously preferred app was removed.
        if !terminals.contains(where: { $0.id == defaultTerminalID }) {
            let preferredOrder = ["iterm2", "ghostty", "warp", "terminal", "kitty", "alacritty"]
            defaultTerminalID = preferredOrder.first(where: { id in terminals.contains(where: { $0.id == id }) })
                ?? terminals.first?.id
                ?? ""
        }

        if !editors.contains(where: { $0.id == defaultEditorID }) {
            let preferredOrder = ["cursor", "vscode", "zed", "xcode", "sublime"]
            defaultEditorID = preferredOrder.first(where: { id in editors.contains(where: { $0.id == id }) })
                ?? editors.first?.id
                ?? ""
        }
    }

    /// Returns the native macOS application icon for a discovered tool.
    public func icon(for tool: ExternalToolApp, size: CGFloat = 16) -> NSImage {
        let img = NSWorkspace.shared.icon(forFile: tool.appURL.path)
        img.size = NSSize(width: size, height: size)
        return img
    }

    // MARK: - Launching

    /// Opens the specified directory (or the containing directory if `url` is a file) in the chosen or default terminal.
    @discardableResult
    public func openInTerminal(url: URL, app: ExternalToolApp? = nil) -> Bool {
        guard let targetApp = app ?? defaultTerminal else { return false }

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let directoryURL = (exists && isDir.boolValue) ? url : url.deletingLastPathComponent()

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        switch targetApp.id {
        case "kitty":
            config.arguments = ["--directory", directoryURL.path]
            NSWorkspace.shared.openApplication(at: targetApp.appURL, configuration: config, completionHandler: nil)
        case "alacritty":
            config.arguments = ["--working-directory", directoryURL.path]
            NSWorkspace.shared.openApplication(at: targetApp.appURL, configuration: config, completionHandler: nil)
        default:
            NSWorkspace.shared.open([directoryURL], withApplicationAt: targetApp.appURL, configuration: config, completionHandler: nil)
        }
        return true
    }

    @discardableResult
    public func openInTerminal(uri: FileURI, app: ExternalToolApp? = nil) -> Bool {
        guard let localURL = uri.localFileURL else { return false }
        return openInTerminal(url: localURL, app: app)
    }

    /// Opens the specified file or folder in the chosen or default code editor.
    @discardableResult
    public func openInEditor(url: URL, app: ExternalToolApp? = nil) -> Bool {
        guard let targetApp = app ?? defaultEditor else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: targetApp.appURL, configuration: config, completionHandler: nil)
        return true
    }

    @discardableResult
    public func openInEditor(uri: FileURI, app: ExternalToolApp? = nil) -> Bool {
        guard let localURL = uri.localFileURL else { return false }
        return openInEditor(url: localURL, app: app)
    }

    // MARK: - Helpers

    private func locateApp(spec: ExternalToolSpec, searchRoots: [URL]) -> (URL, String)? {
        let fm = FileManager.default

        // 1. Direct filesystem scan across standard application folders first for predictable paths.
        for root in searchRoots {
            for filename in spec.bundleFilenames {
                let candidate = root.appendingPathComponent(filename, isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    let bundleID = Bundle(url: candidate)?.bundleIdentifier ?? spec.bundleIdentifiers.first ?? spec.id
                    return (candidate, bundleID)
                }
            }
        }

        // 2. Fallback to LaunchServices lookup by bundle identifier (catches custom install paths).
        for bundleID in spec.bundleIdentifiers {
            if let foundURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
               fm.fileExists(atPath: foundURL.path) {
                return (foundURL, bundleID)
            }
        }

        return nil
    }
}

import Foundation
import AppKit
import SwiftUI
import FolioCore
import FolioDesignSystem

// MARK: - View Mode & Display Options

/// Three primary browser view modes matching Folio's unified switcher.
public enum BrowserViewMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case list
    case grid
    case columns

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .list: return "列表"
        case .grid: return "网格"
        case .columns: return "分栏"
        }
    }

    public var symbolName: String {
        switch self {
        case .list: return "list.bullet.indent"
        case .grid: return "square.grid.2x2"
        case .columns: return "rectangle.split.3x1"
        }
    }
}

/// Built-in templates offered directly in the Level-1 "新建文件" submenu.
public enum NewFileTemplateKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case markdown
    case plainText
    case swift
    case json
    case shellScript

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .markdown: return "Markdown 文档 (.md)"
        case .plainText: return "纯文本文档 (.txt)"
        case .swift: return "Swift 源码 (.swift)"
        case .json: return "JSON 文件 (.json)"
        case .shellScript: return "Shell 脚本 (.sh)"
        }
    }

    public var defaultFilename: String {
        switch self {
        case .markdown: return "未命名文档.md"
        case .plainText: return "未命名文本.txt"
        case .swift: return "Untitled.swift"
        case .json: return "data.json"
        case .shellScript: return "script.sh"
        }
    }

    public var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .plainText: return "txt"
        case .swift: return "swift"
        case .json: return "json"
        case .shellScript: return "sh"
        }
    }

    public var symbolName: String {
        switch self {
        case .markdown: return "doc.text"
        case .plainText: return "doc.plaintext"
        case .swift: return "chevron.left.forwardslash.chevron.right"
        case .json: return "curlybraces"
        case .shellScript: return "terminal"
        }
    }

    public var defaultContents: Data {
        let text: String
        switch self {
        case .markdown:
            text = "# 标题\n\n"
        case .plainText:
            text = ""
        case .swift:
            text = "import Foundation\n\n"
        case .json:
            text = "{\n  \n}\n"
        case .shellScript:
            text = "#!/bin/zsh\nset -euo pipefail\n\n"
        }
        return Data(text.utf8)
    }
}

/// Descriptor for an external (or embedded) terminal or code editor shown in context menus.
public struct ExternalToolDescriptor: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let appURL: URL?
    public let symbolName: String?

    public init(
        id: String,
        name: String,
        appURL: URL? = nil,
        symbolName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.appURL = appURL
        self.symbolName = symbolName
    }
}

/// Shared visual & behavioral configuration passed into all browser views.
public struct BrowserDisplayOptions: Equatable, Hashable, Sendable {
    public var density: DensityMode
    public var showTreeGuides: Bool
    public var groupByKind: Bool
    public var foldersFirst: Bool
    public var sortBy: SortField
    public var ascending: Bool
    public var includeHidden: Bool
    public var dimFileExtension: Bool
    public var enterOpensItem: Bool
    public var showGitStatus: Bool
    public var showColorTags: Bool
    public var showHierarchyToolbar: Bool

    public init(
        density: DensityMode = .standard,
        showTreeGuides: Bool = true,
        groupByKind: Bool = false,
        foldersFirst: Bool = true,
        sortBy: SortField = .name,
        ascending: Bool = true,
        includeHidden: Bool = false,
        dimFileExtension: Bool = true,
        enterOpensItem: Bool = false,
        showGitStatus: Bool = true,
        showColorTags: Bool = true,
        showHierarchyToolbar: Bool = true
    ) {
        self.density = density
        self.showTreeGuides = showTreeGuides
        self.groupByKind = groupByKind
        self.foldersFirst = foldersFirst
        self.sortBy = sortBy
        self.ascending = ascending
        self.includeHidden = includeHidden
        self.dimFileExtension = dimFileExtension
        self.enterOpensItem = enterOpensItem
        self.showGitStatus = showGitStatus
        self.showColorTags = showColorTags
        self.showHierarchyToolbar = showHierarchyToolbar
    }

    public var listOptions: ListOptions {
        ListOptions(
            includeHidden: includeHidden,
            foldersFirst: foldersFirst,
            sortBy: sortBy,
            ascending: ascending
        )
    }
}

/// Imperative one-shot commands sent from FolioApp toolbars or menu shortcuts into browser views.
public struct BrowserViewCommand: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case expandAll
        case collapseAll
        case beginInlineRename(FileURI)
        case selectAll
        case reloadChildren
        case scrollToItem(FileURI)
        case locateItem(FileURI)
    }

    public let id: UUID
    public let kind: Kind

    public init(_ kind: Kind, id: UUID = UUID()) {
        self.id = id
        self.kind = kind
    }
}

// MARK: - BrowserActionDelegate

/// Unified action delegate wired by `FolioApp` to connect all 3 browser views and the context menu
/// with tabs, dual-pane navigation, VFS operations, transfer queue, cutboard, and external tools.
@MainActor
public protocol BrowserActionDelegate: AnyObject {
    // Context state queried by context menu & drag/drop
    var availableTerminals: [ExternalToolDescriptor] { get }
    var availableEditors: [ExternalToolDescriptor] { get }
    var canPaste: Bool { get }
    var isReadOnlyDirectory: Bool { get }

    // Focus & selection
    func browserDidFocusPane()
    func browserDidSelect(items: [FileItem])

    // Open & navigation
    func browserOpen(item: FileItem)
    func browserOpen(items: [FileItem], withApplication appURL: URL)
    func browserOpenInNewTab(uri: FileURI)
    func browserOpenInOtherPane(uri: FileURI)
    func browserBrowseArchive(item: FileItem)

    // Path & developer integrations
    func browserCopyAbsolutePath(items: [FileItem], shellEscaped: Bool)
    func browserOpenInTerminal(directoryURI: FileURI, tool: ExternalToolDescriptor?)
    func browserOpenInEditor(items: [FileItem], tool: ExternalToolDescriptor?)

    // Creation
    func browserCreateNewFolder(in parentURI: FileURI)
    func browserCreateNewFile(in parentURI: FileURI, template: NewFileTemplateKind)

    // Clipboard, cut, duplicate & deletion
    func browserCut(items: [FileItem])
    func browserCopy(items: [FileItem])
    func browserPaste(into destinationURI: FileURI)
    func browserDuplicate(items: [FileItem])
    func browserTrash(items: [FileItem])
    func browserDeletePermanently(items: [FileItem])

    // Rename
    func browserRename(item: FileItem, to newName: String)
    func browserRequestBatchRename(items: [FileItem])

    // Preview, Inspector & Archives
    func browserQuickLook(items: [FileItem])
    func browserShowInspector(for item: FileItem)
    func browserCompressToZIP(items: [FileItem], destinationDirectory: FileURI)
    func browserExtractArchive(item: FileItem, to destinationDirectory: FileURI)

    // Tags
    func browserToggleTag(_ tag: TagColor, on items: [FileItem])

    // Sorting & view toggles
    func browserChangeSort(field: SortField, ascending: Bool)
    func browserToggleTreeGuides()
    func browserToggleGroupByKind()

    // Drag & Drop
    func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool)
}

public extension BrowserActionDelegate {
    var availableTerminals: [ExternalToolDescriptor] { [] }
    var availableEditors: [ExternalToolDescriptor] { [] }
    var canPaste: Bool { false }
    var isReadOnlyDirectory: Bool { false }

    func browserDidFocusPane() {}
    func browserDidSelect(items: [FileItem]) {}
    func browserOpen(items: [FileItem], withApplication appURL: URL) {
        let urls = items.compactMap { $0.uri.localFileURL }
        guard !urls.isEmpty else { return }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config)
    }
    func browserBrowseArchive(item: FileItem) {
        if let localPath = item.uri.localFileURL?.path {
            browserOpenInNewTab(uri: FileURI.archive(filePath: localPath, innerPath: ""))
        }
    }
    func browserCopyAbsolutePath(items: [FileItem], shellEscaped: Bool) {
        let joined: String
        if shellEscaped {
            joined = items.map(\.uri.shellEscapedPath).joined(separator: " ")
        } else {
            joined = items.map(\.uri.displayPath).joined(separator: "\n")
        }
        guard !joined.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(joined, forType: .string)
    }
    func browserQuickLook(items: [FileItem]) {
        QuickLookController.shared.togglePreview(for: items)
    }
    func browserChangeSort(field: SortField, ascending: Bool) {}
    func browserToggleTreeGuides() {}
    func browserToggleGroupByKind() {}
    func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool) {}
}

// MARK: - Pasteboard & Formatting Helpers

public extension NSPasteboard.PasteboardType {
    /// Custom Folio pasteboard type carrying UTF-8 `FileURI.rawValue` strings across panes and protocols.
    static let folioFileURI = NSPasteboard.PasteboardType("com.folio.fileuri")
}

/// Shared AppKit/SwiftUI formatting helpers for tabular dates, dimmed extensions, and drag payloads.
public enum BrowserFormatters {
    private static let dateFormatterLock = NSLock()
    private static let tabularDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy/MM/dd HH:mm"
        return df
    }()

    public static func formatModifiedDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        return dateFormatterLock.withLock {
            tabularDateFormatter.string(from: date)
        }
    }

    @MainActor
    public static func makeFilenameAttributedString(
        for item: FileItem,
        density: DensityMode,
        dimExtension: Bool,
        isHiddenOverride: Bool? = nil,
        alignment: NSTextAlignment = .left,
        lineBreakMode: NSLineBreakMode = .byTruncatingMiddle,
        isActiveSelected: Bool = false,
        onSolidAccent: Bool = false
    ) -> NSAttributedString {
        let isHidden = isHiddenOverride ?? item.isHidden
        let baseFont: NSFont
        let extFont: NSFont
        let primaryColor: NSColor
        let extColor: NSColor

        if onSolidAccent {
            baseFont = NSFont.systemFont(ofSize: density.metrics.itemFontSize, weight: .semibold)
            extFont = NSFont.systemFont(ofSize: density.metrics.itemFontSize, weight: .medium)
            primaryColor = NSColor.white
            extColor = NSColor.white.withAlphaComponent(0.84)
        } else if isActiveSelected {
            baseFont = NSFont.systemFont(ofSize: density.metrics.itemFontSize, weight: .semibold)
            extFont = NSFont.systemFont(ofSize: density.metrics.itemFontSize, weight: .medium)
            primaryColor = FolioColors.nsSelectedText
            extColor = FolioColors.nsSelectedText.withAlphaComponent(0.78)
        } else {
            baseFont = FolioTypography.nsItemFont(density, medium: item.isDirectory)
            extFont = FolioTypography.nsItemFont(density, medium: false)
            primaryColor = isHidden
                ? FolioColors.nsTextTertiary
                : FolioColors.nsTextPrimary
            extColor = isHidden
                ? FolioColors.nsTextTertiary.withAlphaComponent(0.75)
                : FolioColors.nsTextTertiary
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = lineBreakMode

        let result = NSMutableAttributedString()
        let ext = item.fileExtension
        if dimExtension && !ext.isEmpty && !item.isDirectory {
            let base = item.baseName
            result.append(NSAttributedString(
                string: base,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paragraph
                ]
            ))
            result.append(NSAttributedString(
                string: ".\(ext)",
                attributes: [
                    .font: extFont,
                    .foregroundColor: extColor,
                    .paragraphStyle: paragraph
                ]
            ))
        } else {
            result.append(NSAttributedString(
                string: item.name,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paragraph
                ]
            ))
        }
        return result
    }

    /// Creates an `NSPasteboardItem` carrying both Folio's `FileURI` and native `fileURL` (when local).
    @MainActor
    public static func pasteboardItem(for item: FileItem) -> NSPasteboardItem {
        let pbItem = NSPasteboardItem()
        pbItem.setString(item.uri.rawValue, forType: .folioFileURI)
        if let localURL = item.uri.localFileURL {
            pbItem.setString(localURL.absoluteString, forType: .fileURL)
        }
        return pbItem
    }

    /// Extracts dropped `FileURI`s from an AppKit dragging pasteboard (supporting both internal VFS and Finder drags).
    @MainActor
    public static func extractDroppedURIs(from pasteboard: NSPasteboard) -> [FileURI] {
        var uris: [FileURI] = []
        var seen: Set<FileURI> = []

        if let items = pasteboard.pasteboardItems {
            for pbItem in items {
                if let raw = pbItem.string(forType: .folioFileURI), !raw.isEmpty {
                    let uri = FileURI(rawValue: raw)
                    if seen.insert(uri).inserted {
                        uris.append(uri)
                    }
                    continue
                }
                if let urlStr = pbItem.string(forType: .fileURL),
                   let url = URL(string: urlStr),
                   url.isFileURL {
                    let uri = FileURI.fileURL(url)
                    if seen.insert(uri).inserted {
                        uris.append(uri)
                    }
                }
            }
        }

        if uris.isEmpty,
           let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                let uri = FileURI.fileURL(url)
                if seen.insert(uri).inserted {
                    uris.append(uri)
                }
            }
        }

        return uris
    }

    /// Prevents invalid self-drops (dropping a directory into itself or into its own current parent).
    public static func isValidDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool) -> Bool {
        guard !sourceURIs.isEmpty else { return false }
        for src in sourceURIs {
            if src == destinationURI { return false }
            if !isCopy && src.deletingLastPathComponent == destinationURI {
                return false
            }
            if src.scheme == destinationURI.scheme {
                let srcPrefix = src.path.hasSuffix("/") ? src.path : src.path + "/"
                if destinationURI.path.hasPrefix(srcPrefix) {
                    return false
                }
            }
        }
        return true
    }

    /// Resolves the target URI for opening a folder or local archive in a new tab or the other pane.
    public static func browsableTargetURI(for item: FileItem) -> FileURI? {
        if item.isDirectory {
            return item.uri
        }
        if item.isArchive {
            if let localPath = item.uri.localFileURL?.path {
                return FileURI.archive(filePath: localPath, innerPath: "")
            }
            if item.uri.isArchive {
                return item.uri
            }
        }
        return nil
    }
}

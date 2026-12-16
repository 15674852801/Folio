import Foundation
import Darwin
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
        /// Scroll to `targetURI`, pulse-highlight it, and select the full `highlightURIs` set
        /// (never shrinking a multi-selection to only the target).
        case locateItems(targetURI: FileURI, highlightURIs: [FileURI])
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
    /// Option-aware drop entry point. Views call this so the workspace can resolve copy vs. move
    /// from the current modifier state and destination capabilities instead of trusting a screen
    /// snapshot's `isCopy` guess.
    func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, optionPressed: Bool)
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
        // Default implementation only handles directly addressable local archives. Remote archives
        // and nested archive entries are resolved by WorkspaceViewModel.browseArchive (which
        // materializes a local copy first); never navigate to a raw remote/nested archive URI.
        if let rootURI = ArchiveBrowseTarget.directArchiveRootURI(for: item) {
            browserOpenInNewTab(uri: rootURI)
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
    func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, optionPressed: Bool) {
        // Compatibility default: resolve locally with a writable destination assumption and forward
        // to the legacy `isCopy:` hook so existing delegates keep working unchanged.
        let operation = BrowserDropDecision.operation(
            sourceURIs: sourceURIs,
            destinationURI: destinationURI,
            optionPressed: optionPressed,
            destinationWritable: true
        )
        browserHandleDrop(sourceURIs: sourceURIs, into: destinationURI, isCopy: operation == .copy)
    }
}

// MARK: - Drag & Drop Operation Decision

/// Resolved drag-and-drop operation between browser views and the workspace.
public enum BrowserDropOperation: String, Sendable, Equatable {
    case copy
    case move
}

/// Pure policy deciding whether a drop performs a copy or a move.
///
/// A move is only safe when every source can be renamed in place into the destination: same
/// protocol, same local volume (or same remote host), writable destination, no Option override,
/// and no read-only archive source. Anything else, including a mixed batch with one such source,
/// falls back to a copy for the whole operation.
public enum BrowserDropDecision {
    /// Resolves the drop operation for a batch. `destinationWritable` should reflect the
    /// destination provider's write capability (see `destinationIsWritable(_:using:)`).
    public static func operation(
        sourceURIs: [FileURI],
        destinationURI: FileURI,
        optionPressed: Bool,
        destinationWritable: Bool
    ) -> BrowserDropOperation {
        // Empty drops have nothing to move; a copy is the safe no-op default.
        guard !sourceURIs.isEmpty else { return .copy }
        // Holding Option is Finder's explicit "copy here" gesture.
        if optionPressed { return .copy }
        // A non-writable destination can never be the target of an in-place rename.
        if !destinationWritable { return .copy }
        // Any source that requires a copy makes the whole batch a copy.
        for source in sourceURIs where requiresCopy(source: source, destination: destinationURI) {
            return .copy
        }
        return .move
    }

    /// Convenience probe for views: the destination provider must advertise `.write`, and local
    /// destinations additionally need an existing, writable directory on disk.
    public static func destinationIsWritable(
        _ destinationURI: FileURI,
        using router: VFSRouter = .shared
    ) -> Bool {
        guard router.capabilities(for: destinationURI).contains(.write) else { return false }
        if let localURL = destinationURI.localFileURL {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return false
            }
            return FileManager.default.isWritableFile(atPath: localURL.path)
        }
        return true
    }

    /// True when the given source/destination pair cannot be satisfied by an in-place move.
    static func requiresCopy(source: FileURI, destination: FileURI) -> Bool {
        // Archive entries are read-only views into a container: they can only be copied out.
        if source.isArchive { return true }
        // R4-06: real SFTP cannot commit a destructive move safely or accept an exclusive write-back
        // during undo, so SFTP drags always degrade to a non-destructive copy (confirm + delete).
        if source.scheme == .sftp { return true }
        // Cross-protocol drops (local <-> remote, archive -> anything, ...) are always copies.
        guard source.scheme == destination.scheme else { return true }
        if source.isLocal {
            // Local <-> local: a move is only an in-place rename on the same volume.
            return !isSameLocalVolume(source, destination)
        }
        if source.isRemote {
            // Same remote protocol but a different host/bookmark is a different file system.
            guard let lhs = source.host?.lowercased(),
                  let rhs = destination.host?.lowercased(),
                  !lhs.isEmpty, !rhs.isEmpty else {
                return true
            }
            return lhs != rhs
        }
        // Archive -> archive is already covered by the source check above; be conservative.
        return true
    }

    /// Compares `st_dev` of two local URIs. Any `stat` failure is treated as a different volume,
    /// so the drop degrades to a copy instead of attempting an unsafe cross-volume rename.
    static func isSameLocalVolume(_ lhs: FileURI, _ rhs: FileURI) -> Bool {
        guard let lhsPath = lhs.localFileURL?.path,
              let rhsPath = rhs.localFileURL?.path else {
            return false
        }
        var lhsStat = stat()
        var rhsStat = stat()
        guard stat(lhsPath, &lhsStat) == 0, stat(rhsPath, &rhsStat) == 0 else {
            return false
        }
        return lhsStat.st_dev == rhsStat.st_dev
    }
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
            // Descendant-containment only means "into itself" when both URIs address the same
            // storage namespace: the same local filesystem, the same remote connection (scheme +
            // host/bookmark identity), or the same archive host. Comparing only `scheme + path`
            // wrongly rejected e.g. SFTP bookmark A `/docs` -> bookmark B `/docs/backup`, which are
            // distinct connections that merely share a path shape.
            guard sharesDropContainmentNamespace(src, destinationURI) else { continue }
            let srcPrefix = src.path.hasSuffix("/") ? src.path : src.path + "/"
            if destinationURI.path.hasPrefix(srcPrefix) {
                return false
            }
        }
        return true
    }

    /// Whether `source` and `destination` address the same containment namespace, so a
    /// destination path below the source path really means "inside the source".
    static func sharesDropContainmentNamespace(_ source: FileURI, _ destination: FileURI) -> Bool {
        if source.isLocal, destination.isLocal { return true }
        if source.isRemote, destination.isRemote {
            return source.isSameRemoteConnection(as: destination)
        }
        if source.isArchive, destination.isArchive {
            // Archive `path` is the inner path; only entries within the same host archive can be
            // nested inside one another.
            guard let lhs = source.archiveHostPath, let rhs = destination.archiveHostPath else {
                return false
            }
            return (lhs as NSString).standardizingPath == (rhs as NSString).standardizingPath
        }
        return false
    }

    /// Operation-aware variant of `isValidDrop`: a resolved `.move` is rejected when it would be a
    /// no-op into the source's own parent, while the same drop resolved as `.copy` is allowed.
    public static func isValidDrop(
        sourceURIs: [FileURI],
        into destinationURI: FileURI,
        operation: BrowserDropOperation
    ) -> Bool {
        isValidDrop(sourceURIs: sourceURIs, into: destinationURI, isCopy: operation == .copy)
    }

    /// Resolves the target URI for opening a folder or archive in a new tab, the other pane, or a
    /// nested Miller column.
    ///
    /// Only local archive files can be addressed directly as `archive://<host>!/`. Remote archives
    /// and nested archive entries (`archive://outer!/inner.zip`) return `nil` here — navigating to
    /// the raw URI would be invalid; `WorkspaceViewModel.browseArchive` materializes a local copy
    /// for those instead.
    public static func browsableTargetURI(for item: FileItem) -> FileURI? {
        if item.isDirectory {
            return item.uri
        }
        if item.isArchive {
            return ArchiveBrowseTarget.directArchiveRootURI(for: item)
        }
        return nil
    }
}

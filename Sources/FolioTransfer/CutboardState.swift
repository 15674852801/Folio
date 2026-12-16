import AppKit
import FolioCore
import Foundation
import Observation

/// Current operation mode stored on Folio's internal clipboard / cutboard.
public enum CutboardMode: String, Codable, Sendable, Hashable {
    case none
    case copy
    case cut
}

/// Resolved paste payload returned when the user invokes Cmd+V.
public struct PastePayload: Sendable, Hashable {
    public let uris: [FileURI]
    public let isMove: Bool
    public let isFromExternalApp: Bool

    public init(uris: [FileURI], isMove: Bool, isFromExternalApp: Bool = false) {
        self.uris = uris
        self.isMove = isMove
        self.isFromExternalApp = isFromExternalApp
    }
}

/// Manages Folio's true Cmd+X ghost-cut state and bidirectional `NSPasteboard` interop.
///
/// - Cutting items marks them internally for move semantics (`isCut(uri) == true`) while also
///   writing their local file URLs onto `NSPasteboard` so pasting into external macOS apps still works.
/// - Pressing `Esc` calls `cancelCut()` to clear the ghost state immediately.
/// - Copying new items (inside Folio or in another macOS app) automatically clears stale cut state.
@MainActor
@Observable
public final class CutboardState {
    public static let shared = CutboardState()

    /// Custom pasteboard UTI preserving non-local VFS URIs (`archive://`, `sftp://`, `s3://`, `webdav://`, `smb://`).
    public static let folioURIsPasteboardType = NSPasteboard.PasteboardType("com.folio.file-uris")

    public private(set) var mode: CutboardMode = .none
    public private(set) var items: [FileURI] = []
    public private(set) var cutSet: Set<FileURI> = []

    @ObservationIgnored
    private let pasteboard: NSPasteboard

    /// `changeCount` observed immediately after Folio's most recent pasteboard write, or `-1` when
    /// Folio has not written yet (or another app has since replaced the pasteboard contents).
    ///
    /// This is the ownership marker for the system pasteboard: while it matches
    /// `pasteboard.changeCount`, the current pasteboard contents came from Folio and must not be
    /// re-interpreted as an external paste once internal file state has been cleared.
    @ObservationIgnored
    private(set) var lastWrittenChangeCount: Int = -1

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    // MARK: - Derived State

    public var isCutting: Bool {
        mode == .cut && !cutSet.isEmpty
    }

    public var isCopying: Bool {
        mode == .copy && !items.isEmpty
    }

    public var hasPendingItems: Bool {
        !items.isEmpty && mode != .none
    }

    public var cutItemCount: Int {
        isCutting ? cutSet.count : 0
    }

    /// Concise Chinese status bar banner shown while items are in ghost-cut state.
    public var statusBannerText: String? {
        guard isCutting else { return nil }
        return "已剪切 \(cutSet.count) 项 · 按 ⌘V 移动 / Esc 取消"
    }

    /// O(1) lookup used by list, grid, and column cells to render the 50% ghost-cut state.
    public func isCut(_ uri: FileURI) -> Bool {
        mode == .cut && cutSet.contains(uri)
    }

    // MARK: - Cut / Copy / Cancel Operations

    /// Marks the given URIs as pending move (Cmd+X) and writes compatible URLs to `NSPasteboard`.
    public func cut(_ uris: [FileURI]) {
        let unique = Self.deduplicate(uris)
        guard !unique.isEmpty else {
            clear()
            return
        }
        mode = .cut
        items = unique
        cutSet = Set(unique)
        writeToPasteboard(unique)
    }

    /// Marks the given URIs for copy (Cmd+C), cancelling any active ghost-cut state.
    public func copy(_ uris: [FileURI]) {
        let unique = Self.deduplicate(uris)
        guard !unique.isEmpty else {
            clear()
            return
        }
        mode = .copy
        items = unique
        cutSet = []
        writeToPasteboard(unique)
    }

    /// Cancels an active Cmd+X cut operation (bound to `Esc`). Leaves non-cut copy state intact.
    public func cancelCut() {
        guard mode == .cut else { return }
        mode = .none
        items = []
        cutSet = []
        // Keep `lastWrittenChangeCount` as the ownership marker for the pasteboard write made by
        // `cut`: the system pasteboard still holds those URLs for external apps, but Folio must not
        // later mistake its own cancelled cut for an external paste.
    }

    /// Clears all internal cut/copy state.
    public func clear() {
        mode = .none
        items = []
        cutSet = []
        // `lastWrittenChangeCount` is intentionally preserved: it only tracks pasteboard ownership,
        // so any payload Folio wrote for the cleared state cannot be resurrected as an external paste.
    }

    /// Consumes URIs that finished moving so they exit the ghost-cut state.
    public func consumeCutItems(_ movedURIs: [FileURI]) {
        guard mode == .cut, !movedURIs.isEmpty else { return }
        let movedSet = Set(movedURIs)
        cutSet.subtract(movedSet)
        items.removeAll { movedSet.contains($0) }
        if cutSet.isEmpty {
            mode = .none
            items = []
            // Preserve pasteboard ownership so the moved (now stale) URLs cannot be pasted again.
        }
    }

    /// Copies absolute or shell-escaped paths as plain text to `NSPasteboard` (Cmd+Opt+C).
    ///
    /// Replacing the pasteboard with plain text invalidates any internal file cut/copy state, so
    /// that state is cleared regardless of the previous mode (`.copy`, `.cut`, or `.none`) and the
    /// new pasteboard `changeCount` is recorded as Folio's ownership marker. Empty input is a
    /// no-op: nothing is written, so existing internal state stays consistent with the pasteboard.
    public func copyPaths(_ uris: [FileURI], shellEscaped: Bool = false) {
        guard !uris.isEmpty else { return }
        let formatted = uris
            .map { shellEscaped ? $0.shellEscapedPath : $0.displayPath }
            .joined(separator: "\n")
        pasteboard.clearContents()
        pasteboard.setString(formatted, forType: .string)
        // The pasteboard now holds plain text, not file URLs: drop any internal file cut/copy state.
        mode = .none
        items = []
        cutSet = []
        lastWrittenChangeCount = pasteboard.changeCount
    }

    /// Detects whether another app updated the system pasteboard and invalidates stale internal cut state.
    public func syncWithSystemPasteboard() {
        guard lastWrittenChangeCount != -1 else { return }
        if pasteboard.changeCount != lastWrittenChangeCount {
            // Another app (or an uncoordinated write) replaced the pasteboard: drop stale internal
            // state and our ownership marker so the external payload can be pasted.
            mode = .none
            items = []
            cutSet = []
            lastWrittenChangeCount = -1
        }
    }

    /// Resolves what should be pasted on Cmd+V:
    /// - Returns internal cut (`isMove: true`) or copy (`isMove: false`) payload if still current.
    /// - Otherwise falls back to reading file URLs or Folio URIs placed on `NSPasteboard` externally.
    public func resolvePastePayload() -> PastePayload? {
        syncWithSystemPasteboard()
        if mode != .none, !items.isEmpty {
            return PastePayload(uris: items, isMove: mode == .cut, isFromExternalApp: false)
        }

        // The pasteboard still holds Folio's own most recent write, but there is no active internal
        // file payload: it is either plain text from `copyPaths`, or a cut/copy payload that was
        // cancelled, cleared, or consumed. Do not re-interpret that stale payload as an external
        // paste; external reads only resume after an actual external pasteboard change.
        if lastWrittenChangeCount != -1 {
            return nil
        }

        if let externalFolioURIs = readFolioURIsFromPasteboard(), !externalFolioURIs.isEmpty {
            return PastePayload(uris: externalFolioURIs, isMove: false, isFromExternalApp: true)
        }

        let readOptions: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        if let nsURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: readOptions) as? [URL],
           !nsURLs.isEmpty {
            let uris = Self.deduplicate(nsURLs.map { FileURI.fileURL($0) })
            return PastePayload(uris: uris, isMove: false, isFromExternalApp: true)
        }

        return nil
    }

    // MARK: - Pasteboard Helpers

    private func writeToPasteboard(_ uris: [FileURI]) {
        pasteboard.clearContents()

        let localNSURLs: [NSURL] = uris.compactMap { uri in
            guard let url = uri.localFileURL else { return nil }
            return url as NSURL
        }

        let encodedURIs = try? JSONEncoder().encode(uris.map(\.rawValue))

        if !localNSURLs.isEmpty {
            pasteboard.writeObjects(localNSURLs)
            if let encodedURIs {
                pasteboard.addTypes([Self.folioURIsPasteboardType], owner: nil)
                pasteboard.setData(encodedURIs, forType: Self.folioURIsPasteboardType)
            }
        } else {
            var types: [NSPasteboard.PasteboardType] = [.string]
            if encodedURIs != nil {
                types.insert(Self.folioURIsPasteboardType, at: 0)
            }
            pasteboard.declareTypes(types, owner: nil)
            if let encodedURIs {
                pasteboard.setData(encodedURIs, forType: Self.folioURIsPasteboardType)
            }
            let displayList = uris.map(\.displayPath).joined(separator: "\n")
            pasteboard.setString(displayList, forType: .string)
        }

        lastWrittenChangeCount = pasteboard.changeCount
    }

    private func readFolioURIsFromPasteboard() -> [FileURI]? {
        guard let data = pasteboard.data(forType: Self.folioURIsPasteboardType),
              let rawValues = try? JSONDecoder().decode([String].self, from: data) else {
            return nil
        }
        let uris = rawValues.map { FileURI(rawValue: $0) }
        return Self.deduplicate(uris)
    }

    private static func deduplicate(_ uris: [FileURI]) -> [FileURI] {
        var seen: Set<FileURI> = []
        var result: [FileURI] = []
        result.reserveCapacity(uris.count)
        for uri in uris where seen.insert(uri).inserted {
            result.append(uri)
        }
        return result
    }
}

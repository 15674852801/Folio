import AppKit
import Foundation

/// Pure value snapshot of an `NSWindow`'s eligibility attributes so main-browser window
/// matching (including minimized windows whose `canBecomeMain` is `false` on macOS)
/// can be shared across modules and unit-tested deterministically.
public struct MainBrowserWindowDescriptor: Sendable, Equatable {
    public let identifier: String
    public let className: String
    public let isVisible: Bool
    public let isMiniaturized: Bool
    public let isPanel: Bool
    public let isSheet: Bool
    public let hasSheetParent: Bool
    public let isNormalLevel: Bool
    public let isTitled: Bool
    public let width: CGFloat

    public init(
        identifier: String,
        className: String,
        isVisible: Bool,
        isMiniaturized: Bool,
        isPanel: Bool,
        isSheet: Bool,
        hasSheetParent: Bool,
        isNormalLevel: Bool,
        isTitled: Bool,
        width: CGFloat
    ) {
        self.identifier = identifier
        self.className = className
        self.isVisible = isVisible
        self.isMiniaturized = isMiniaturized
        self.isPanel = isPanel
        self.isSheet = isSheet
        self.hasSheetParent = hasSheetParent
        self.isNormalLevel = isNormalLevel
        self.isTitled = isTitled
        self.width = width
    }

    @MainActor
    public init(window: NSWindow) {
        self.init(
            identifier: window.identifier?.rawValue ?? "",
            className: window.className,
            isVisible: window.isVisible,
            isMiniaturized: window.isMiniaturized,
            isPanel: window is NSPanel,
            isSheet: window.isSheet,
            hasSheetParent: window.sheetParent != nil,
            isNormalLevel: window.level == .normal,
            isTitled: window.styleMask.contains(.titled),
            width: window.frame.width
        )
    }

    public var isTaggedMainBrowser: Bool {
        identifier.contains("main-browser")
    }

    /// Structural check identifying a Folio main browser window regardless of whether it is
    /// currently visible, minimized, or closed.
    public var isMainBrowserCandidate: Bool {
        guard !isPanel,
              !isSheet,
              !hasSheetParent,
              isNormalLevel,
              isTitled else {
            return false
        }
        if identifier.localizedCaseInsensitiveContains("settings")
            || className.localizedCaseInsensitiveContains("settings")
            || className.localizedCaseInsensitiveContains("StatusBar")
            || className.localizedCaseInsensitiveContains("Popover") {
            return false
        }
        return isTaggedMainBrowser || width >= 400
    }

    /// Whether this window is an open (visible or minimized in the Dock) main browser window.
    /// Note: macOS AppKit returns `NSWindow.canBecomeMain == false` whenever a window is
    /// minimized (`isMiniaturized == true`), so callers must never gate on `canBecomeMain`.
    public var isUsableMainBrowserWindow: Bool {
        guard isVisible || isMiniaturized else { return false }
        return isMainBrowserCandidate
    }
}

public enum MainBrowserWindowMatcher {
    /// Picks the best open main browser window index using strict preference order:
    /// 1. Visible `main-browser` window
    /// 2. Minimized `main-browser` window
    /// 3. Other visible main browser candidate
    /// 4. Other minimized main browser candidate
    public static func bestWindowIndex(in descriptors: [MainBrowserWindowDescriptor]) -> Int? {
        if let idx = descriptors.firstIndex(where: { $0.isUsableMainBrowserWindow && $0.isTaggedMainBrowser && $0.isVisible }) {
            return idx
        }
        if let idx = descriptors.firstIndex(where: { $0.isUsableMainBrowserWindow && $0.isTaggedMainBrowser && $0.isMiniaturized }) {
            return idx
        }
        if let idx = descriptors.firstIndex(where: { $0.isUsableMainBrowserWindow && $0.isVisible }) {
            return idx
        }
        if let idx = descriptors.firstIndex(where: { $0.isUsableMainBrowserWindow && $0.isMiniaturized }) {
            return idx
        }
        return nil
    }

    @MainActor
    public static func selectBestWindow(from windows: [NSWindow]) -> NSWindow? {
        let descriptors = windows.map(MainBrowserWindowDescriptor.init(window:))
        guard let index = bestWindowIndex(in: descriptors) else { return nil }
        return windows[index]
    }
}

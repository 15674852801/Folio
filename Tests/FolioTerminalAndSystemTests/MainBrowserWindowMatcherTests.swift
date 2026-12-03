import AppKit
import Foundation
import Testing
@testable import FolioTerminalAndSystem

@Suite("MainBrowserWindowMatcher Tests")
struct MainBrowserWindowMatcherTests {
    private func makeDescriptor(
        identifier: String = "main-browser",
        className: String = "SwiftUI.AppKitWindow",
        isVisible: Bool = true,
        isMiniaturized: Bool = false,
        isPanel: Bool = false,
        isSheet: Bool = false,
        hasSheetParent: Bool = false,
        isNormalLevel: Bool = true,
        isTitled: Bool = true,
        width: CGFloat = 1280
    ) -> MainBrowserWindowDescriptor {
        MainBrowserWindowDescriptor(
            identifier: identifier,
            className: className,
            isVisible: isVisible,
            isMiniaturized: isMiniaturized,
            isPanel: isPanel,
            isSheet: isSheet,
            hasSheetParent: hasSheetParent,
            isNormalLevel: isNormalLevel,
            isTitled: isTitled,
            width: width
        )
    }

    @Test("Matches a minimized main-browser window even though it is not visible")
    func matchesMinimizedMainBrowserWindow() {
        let minimized = makeDescriptor(
            identifier: "main-browser",
            isVisible: false,
            isMiniaturized: true
        )

        #expect(minimized.isMainBrowserCandidate)
        #expect(minimized.isUsableMainBrowserWindow)
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: [minimized]) == 0)
    }

    @Test("Matches minimized WindowGroup-style main-browser identifier when Settings is visible")
    func prefersMinimizedMainOverVisibleSettings() {
        let settings = makeDescriptor(
            identifier: "com_apple_SwiftUI_Settings_window",
            className: "SwiftUI.AppKitWindow",
            isVisible: true,
            isMiniaturized: false,
            width: 680
        )
        let minimizedMain = makeDescriptor(
            identifier: "main-browser-AppWindow-1",
            isVisible: false,
            isMiniaturized: true
        )

        #expect(!settings.isUsableMainBrowserWindow)
        #expect(minimizedMain.isUsableMainBrowserWindow)
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: [settings, minimizedMain]) == 1)
    }

    @Test("Rejects closed main-browser windows so reopen can recreate the scene")
    func rejectsClosedMainBrowserWindow() {
        let closed = makeDescriptor(
            identifier: "main-browser",
            isVisible: false,
            isMiniaturized: false
        )

        #expect(closed.isMainBrowserCandidate)
        #expect(!closed.isUsableMainBrowserWindow)
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: [closed]) == nil)
    }

    @Test("Rejects panels, sheets, popovers, status bar, non-normal level, and borderless windows")
    func rejectsAuxiliaryWindows() {
        let panel = makeDescriptor(identifier: "main-browser", isPanel: true)
        let sheet = makeDescriptor(identifier: "main-browser", isSheet: true)
        let attachedSheet = makeDescriptor(identifier: "main-browser", hasSheetParent: true)
        let floating = makeDescriptor(identifier: "main-browser", isNormalLevel: false)
        let borderless = makeDescriptor(identifier: "main-browser", isTitled: false)
        let popover = makeDescriptor(identifier: "", className: "_NSPopoverWindow", width: 500)
        let statusBar = makeDescriptor(identifier: "", className: "NSStatusBarWindow", width: 500)
        let narrowUntagged = makeDescriptor(identifier: "other", width: 320)

        let auxiliary = [panel, sheet, attachedSheet, floating, borderless, popover, statusBar, narrowUntagged]
        for descriptor in auxiliary {
            #expect(!descriptor.isUsableMainBrowserWindow)
        }
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: auxiliary) == nil)
    }

    @Test("Applies strict preference order across visible, minimized, tagged, and fallback windows")
    func respectsPreferenceOrder() {
        let minimizedFallback = makeDescriptor(identifier: "custom-window", isVisible: false, isMiniaturized: true, width: 900)
        let visibleFallback = makeDescriptor(identifier: "custom-window", isVisible: true, isMiniaturized: false, width: 900)
        let minimizedTagged = makeDescriptor(identifier: "main-browser", isVisible: false, isMiniaturized: true)
        let visibleTagged = makeDescriptor(identifier: "main-browser", isVisible: true, isMiniaturized: false)

        // 1. Visible tagged wins over all others
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: [minimizedFallback, visibleFallback, minimizedTagged, visibleTagged]) == 3)
        // 2. Minimized tagged wins over visible/minimized untagged fallback
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: [minimizedFallback, visibleFallback, minimizedTagged]) == 2)
        // 3. Visible fallback wins over minimized fallback
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: [minimizedFallback, visibleFallback]) == 1)
        // 4. Minimized fallback is chosen when it is the only usable window
        #expect(MainBrowserWindowMatcher.bestWindowIndex(in: [minimizedFallback]) == 0)
    }

    @Test("Builds descriptor directly from NSWindow and NSPanel instances")
    @MainActor
    func buildsDescriptorFromAppKitWindows() {
        let _ = NSApplication.shared

        let mainWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        mainWindow.identifier = NSUserInterfaceItemIdentifier("main-browser")
        let mainDesc = MainBrowserWindowDescriptor(window: mainWindow)
        #expect(mainDesc.isTaggedMainBrowser)
        #expect(mainDesc.isTitled)
        #expect(!mainDesc.isPanel)
        #expect(mainDesc.isMainBrowserCandidate)
        // Never-shown window is neither visible nor minimized
        #expect(!mainDesc.isUsableMainBrowserWindow)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        panel.identifier = NSUserInterfaceItemIdentifier("main-browser")
        let panelDesc = MainBrowserWindowDescriptor(window: panel)
        #expect(panelDesc.isPanel)
        #expect(!panelDesc.isMainBrowserCandidate)
    }
}

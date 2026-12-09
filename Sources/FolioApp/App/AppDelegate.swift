import AppKit
import SwiftUI
import FolioCore
import FolioDesignSystem
import FolioBrowserViews
import FolioTerminalAndSystem

/// Diagnostic CLI flags parsed on launch for headless in-process visual inspection & view-tree dumps.
private struct LaunchDiagnosticOptions {
    var snapshotPath: String?
    var dumpTreePath: String?
    var forcedAppearance: AppearancePreference?
    var forcedViewMode: BrowserViewMode?
    var forceDualPane: Bool = false
    var selectFirst: Bool = false
    var showUpdateSheet: Bool = false
    var showPermissionSheet: Bool = false
    var demoTabCount: Int = 0
    var waitSeconds: Double = 1.6

    var isDiagnosticRun: Bool {
        snapshotPath != nil || dumpTreePath != nil
    }

    static func parseCurrentProcess() -> LaunchDiagnosticOptions {
        var opts = LaunchDiagnosticOptions()
        let args = Array(ProcessInfo.processInfo.arguments.dropFirst())
        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--snapshot":
                if idx + 1 < args.count {
                    opts.snapshotPath = args[idx + 1]
                    idx += 2
                } else {
                    idx += 1
                }
            case "--dump-tree":
                if idx + 1 < args.count {
                    opts.dumpTreePath = args[idx + 1]
                    idx += 2
                } else {
                    idx += 1
                }
            case "--view":
                if idx + 1 < args.count {
                    switch args[idx + 1].lowercased() {
                    case "list": opts.forcedViewMode = .list
                    case "grid": opts.forcedViewMode = .grid
                    case "columns": opts.forcedViewMode = .columns
                    default: break
                    }
                    idx += 2
                } else {
                    idx += 1
                }
            case "--select-first":
                opts.selectFirst = true
                idx += 1
            case "--show-update-sheet":
                opts.showUpdateSheet = true
                idx += 1
            case "--show-permission-sheet":
                opts.showPermissionSheet = true
                idx += 1
            case "--light":
                opts.forcedAppearance = .light
                idx += 1
            case "--dark":
                opts.forcedAppearance = .dark
                idx += 1
            case "--dual":
                opts.forceDualPane = true
                idx += 1
            case "--demo-tabs":
                if idx + 1 < args.count {
                    if let count = Int(args[idx + 1]), count > 0 {
                        opts.demoTabCount = min(count, 50)
                    }
                    idx += 2
                } else {
                    idx += 1
                }
            default:
                idx += 1
            }
        }
        return opts
    }
}

/// macOS `NSApplicationDelegate` handling:
/// - External "Reveal in Finder" / `NSFileViewer` URL open events (`application(_:open:)`)
/// - Graceful window styling (unified hidden-titlebar chrome)
/// - In-process visual snapshot & NSView/CALayer hierarchy dump (`--snapshot`, `--dump-tree`)
/// - App activation policy & clean PTY terminal shutdown on terminate
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var pendingRevealURLs: [URL] = []
    private var hasFinishedLaunching: Bool = false
    private var windowObserver: NSObjectProtocol?
    private let diagnostics = LaunchDiagnosticOptions.parseCurrentProcess()
    private var diagnosticFallbackWindow: NSWindow?

    public func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if diagnostics.isDiagnosticRun {
            UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        hasFinishedLaunching = true
        NSApp.setActivationPolicy(.regular)

        if let forced = diagnostics.forcedAppearance {
            WorkspaceViewModel.shared.appearance = forced
        }
        if let forcedMode = diagnostics.forcedViewMode {
            WorkspaceViewModel.shared.viewMode = forcedMode
        }
        if diagnostics.isDiagnosticRun && diagnostics.demoTabCount > 1 {
            seedDiagnosticDemoTabs(targetCount: diagnostics.demoTabCount)
        }
        if diagnostics.forceDualPane && !WorkspaceViewModel.shared.activeTab.isDualPane {
            WorkspaceViewModel.shared.toggleDualPane()
        }
        NSApp.appearance = WorkspaceViewModel.shared.appearance.nsAppearance

        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Self.configureMainWindowChrome()
            }
        }

        if !diagnostics.isDiagnosticRun {
            SystemIntegrationManager.shared.terminateStaleDuplicateInstancesIfNeeded()
        }

        // Style main window chrome seamlessly on launch
        DispatchQueue.main.async {
            Self.configureMainWindowChrome()
            if !self.pendingRevealURLs.isEmpty {
                let urls = self.pendingRevealURLs
                self.pendingRevealURLs.removeAll()
                WorkspaceViewModel.shared.revealExternalURLs(urls)
            }
            if self.diagnostics.isDiagnosticRun {
                self.scheduleDiagnosticCapture()
            }
        }
    }

    /// Invoked by macOS LaunchServices / `NSFileViewer` when another app requests "Reveal in Finder"
    /// or opens a folder / archive with Folio.
    public func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !hasFinishedLaunching {
            pendingRevealURLs.append(contentsOf: urls)
        } else {
            WorkspaceViewModel.shared.revealExternalURLs(urls)
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            return !WorkspaceViewModel.shared.summonOrOpenMainWindow()
        }
        return true
    }

    /// Stay alive in the Dock like Apple Finder when all browser windows are closed,
    /// so Dock click, Global Hotkey, and `NSFileViewer` reveal can instantly reopen a window.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationWillTerminate(_ notification: Notification) {
        if let observer = windowObserver {
            NotificationCenter.default.removeObserver(observer)
            windowObserver = nil
        }
        WorkspaceViewModel.shared.terminalSession.stop()
        GlobalHotkeyManager.shared.unregister()
    }

    public static func configureMainWindowChrome() {
        for window in NSApp.windows {
            let descriptor = MainBrowserWindowDescriptor(window: window)
            if descriptor.isUsableMainBrowserWindow
                || (descriptor.isMainBrowserCandidate && descriptor.isTaggedMainBrowser) {
                applyMainWindowChrome(to: window)
            }
        }
    }

    public static func applyMainWindowChrome(to window: NSWindow) {
        window.isOpaque = true
        window.backgroundColor = FolioColors.nsChromeTint
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
    }

    // MARK: - In-Process Visual Snapshot & NSView/CALayer Tree Diagnostics

    private func seedDiagnosticDemoTabs(targetCount: Int) {
        let workspace = WorkspaceViewModel.shared
        guard targetCount > workspace.tabs.count else { return }

        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let rootURL = workspace.activePane.currentURI.localFileURL
            ?? URL(fileURLWithPath: fm.currentDirectoryPath)

        // Curated mix of standard macOS directories, duplicate folder names for path disambiguation,
        // and workspace subdirectories (ending on a rich workspace folder so the active view looks crisp).
        let baseCandidates: [URL] = [
            home.appendingPathComponent("Desktop"),
            home.appendingPathComponent("Downloads"),
            home.appendingPathComponent("Documents"),
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/Library"),
            home.appendingPathComponent("Library"),
            rootURL.appendingPathComponent("Sources/FolioDesignSystem"),
            rootURL.appendingPathComponent("Sources/FolioApp/Views"),
            rootURL.appendingPathComponent("Sources"),
            rootURL.appendingPathComponent("Sources/FolioCore"),
            rootURL.appendingPathComponent("Sources/FolioApp/State"),
            rootURL.appendingPathComponent("Sources/FolioBrowserViews"),
            rootURL.appendingPathComponent("Sources/FolioTransfer"),
            rootURL.appendingPathComponent("Sources/FolioTerminalAndSystem"),
            rootURL.appendingPathComponent("Tests"),
            rootURL.appendingPathComponent("docs"),
            rootURL.appendingPathComponent("scripts"),
            home
        ]

        let existingCandidates: [FileURI] = baseCandidates.compactMap { url in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            return FileURI.fileURL(url)
        }

        let pool = existingCandidates.isEmpty ? [FileURI.homeDirectory] : existingCandidates
        let additionalNeeded = targetCount - workspace.tabs.count

        for index in 0..<additionalNeeded {
            workspace.openNewTab(uri: pool[index % pool.count])
        }

        if let lastTab = workspace.tabs.last {
            workspace.switchToTab(id: lastTab.id)
        }
    }

    private func scheduleDiagnosticCapture() {
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            self.ensureDiagnosticWindowExists()
            let preActionWait = max(0.95, self.diagnostics.waitSeconds - 0.55)
            if self.diagnostics.selectFirst || self.diagnostics.showUpdateSheet || self.diagnostics.showPermissionSheet {
                DispatchQueue.main.asyncAfter(deadline: .now() + preActionWait) {
                    if self.diagnostics.selectFirst {
                        let pane = WorkspaceViewModel.shared.activePane
                        if let first = pane.displayedItems.first {
                            pane.cacheSelectedItems([first])
                            pane.selectedURIs = [first.uri]
                        }
                    }
                    if self.diagnostics.showUpdateSheet {
                        // Open UpdateSheet directly without hitting external GitHub network during offline/diagnostic capture
                        WorkspaceViewModel.shared.showUpdateSheet = true
                    }
                    if self.diagnostics.showPermissionSheet {
                        WorkspaceViewModel.shared.showPostUpdatePermissionSheet = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                        self.performDiagnosticCapture()
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + self.diagnostics.waitSeconds) {
                    self.performDiagnosticCapture()
                }
            }
        }
    }

    private func findMainBrowserWindow() -> NSWindow? {
        let candidates = NSApp.windows.filter { win in
            let ident = win.identifier?.rawValue ?? ""
            let isSettings = ident.localizedCaseInsensitiveContains("settings")
                || win.className.localizedCaseInsensitiveContains("settings")
            let isStatusBar = win.className.localizedCaseInsensitiveContains("StatusBar")
            return !isSettings && !isStatusBar && win.frame.width >= 400 && win.frame.height >= 300
        }
        return candidates.first(where: { $0.identifier?.rawValue.contains("main-browser") == true })
            ?? candidates.first(where: { $0.canBecomeMain })
            ?? candidates.first
    }

    private func ensureDiagnosticWindowExists() {
        if findMainBrowserWindow() != nil {
            Self.configureMainWindowChrome()
            return
        }
        // Fallback when another Folio instance is open or macOS state restoration suppressed WindowGroup creation.
        let hosting = NSHostingController(rootView: MainBrowserView(workspace: WorkspaceViewModel.shared))
        let win = NSWindow(contentViewController: hosting)
        win.identifier = NSUserInterfaceItemIdentifier("main-browser-diagnostic")
        win.title = "Folio"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        win.setContentSize(NSSize(width: 1280, height: 800))
        win.center()
        diagnosticFallbackWindow = win
        Self.applyMainWindowChrome(to: win)
        win.makeKeyAndOrderFront(nil)
        Self.applyMainWindowChrome(to: win)
    }

    private func performDiagnosticCapture() {
        guard let window = findMainBrowserWindow() else {
            let desc = NSApp.windows.map { "\($0.className)(\($0.identifier?.rawValue ?? "nil"), \(NSStringFromRect($0.frame)))" }.joined(separator: ", ")
            fputs("[FolioDiagnostic] ERROR: No main browser window found. Windows: \(desc)\n", stderr)
            NSApp.terminate(nil)
            return
        }

        Self.applyMainWindowChrome(to: window)
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()

        if let dumpPath = diagnostics.dumpTreePath {
            let treeReport = Self.buildHierarchyReport(for: window)
            do {
                let url = URL(fileURLWithPath: dumpPath)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try treeReport.write(to: url, atomically: true, encoding: .utf8)
                fputs("[FolioDiagnostic] Wrote tree dump to \(dumpPath)\n", stderr)
            } catch {
                fputs("[FolioDiagnostic] Failed writing tree dump: \(error)\n", stderr)
            }
        }

        if let snapshotPath = diagnostics.snapshotPath {
            if let rootView = window.contentView?.superview ?? window.contentView {
                Self.exportSnapshot(of: rootView, hostWindow: window, attachedSheet: window.attachedSheet, to: snapshotPath)
            }
            if let contentView = window.contentView {
                let url = URL(fileURLWithPath: snapshotPath)
                let stem = url.deletingPathExtension().lastPathComponent
                let layerURL = url.deletingLastPathComponent().appendingPathComponent("\(stem)-layer.png")
                Self.exportLayerRenderSnapshot(of: contentView, to: layerURL.path)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
            WorkspaceViewModel.shared.showUpdateSheet = false
            WorkspaceViewModel.shared.terminalSession.stop()
            GlobalHotkeyManager.shared.unregister()
            NSApp.terminate(nil)
            // Fallback exit in case AppKit defers termination while a modal sheet is dismissing
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                Foundation.exit(0)
            }
        }
    }

    private static func exportSnapshot(
        of view: NSView,
        hostWindow: NSWindow? = nil,
        attachedSheet: NSWindow? = nil,
        to path: String
    ) {
        let bounds = view.bounds
        guard bounds.width > 0 && bounds.height > 0 else {
            fputs("[FolioDiagnostic] ERROR: view has empty bounds \(bounds)\n", stderr)
            return
        }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            fputs("[FolioDiagnostic] ERROR: bitmapImageRepForCachingDisplay returned nil\n", stderr)
            return
        }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)

        // When an attached modal sheet (e.g., --show-update-sheet) is visible, composite it at its exact window frame
        // so the exported PNG accurately depicts the live parent + sheet presentation.
        if let sheet = attachedSheet,
           let parent = hostWindow,
           let sheetRoot = sheet.contentView?.superview ?? sheet.contentView {
            sheet.displayIfNeeded()
            sheetRoot.layoutSubtreeIfNeeded()
            let sheetBounds = sheetRoot.bounds
            if sheetBounds.width > 0 && sheetBounds.height > 0,
               let sheetRep = sheetRoot.bitmapImageRepForCachingDisplay(in: sheetBounds) {
                sheetRep.size = sheetBounds.size
                sheetRoot.cacheDisplay(in: sheetBounds, to: sheetRep)

                let destX = sheet.frame.minX - parent.frame.minX
                let destY = sheet.frame.minY - parent.frame.minY
                let destRect = NSRect(x: destX, y: destY, width: sheetBounds.width, height: sheetBounds.height)

                NSGraphicsContext.saveGraphicsState()
                if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                    NSGraphicsContext.current = ctx
                    // Subtle scrim matching macOS sheet focus
                    NSColor.black.withAlphaComponent(0.14).setFill()
                    NSRect(origin: .zero, size: bounds.size).fill(using: .sourceOver)

                    let shadow = NSShadow()
                    shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
                    shadow.shadowOffset = NSSize(width: 0, height: -8)
                    shadow.shadowBlurRadius = 24
                    shadow.set()

                    let clipPath = NSBezierPath(roundedRect: destRect, xRadius: 12, yRadius: 12)
                    NSColor.windowBackgroundColor.setFill()
                    clipPath.fill()

                    ctx.saveGraphicsState()
                    clipPath.addClip()
                    sheetRep.draw(in: destRect)
                    ctx.restoreGraphicsState()
                }
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            fputs("[FolioDiagnostic] ERROR: PNG encoding failed\n", stderr)
            return
        }
        do {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try pngData.write(to: url)
            fputs("[FolioDiagnostic] Wrote cacheDisplay PNG to \(path) (\(Int(bounds.width))x\(Int(bounds.height)))\n", stderr)
        } catch {
            fputs("[FolioDiagnostic] Failed writing PNG: \(error)\n", stderr)
        }
    }

    private static func exportLayerRenderSnapshot(of view: NSView, to path: String) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let bounds = view.bounds
        let scale = view.window?.backingScaleFactor ?? 2.0
        let pxW = max(1, Int((bounds.width * scale).rounded()))
        let pxH = max(1, Int((bounds.height * scale).rounded()))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return }
        rep.size = bounds.size

        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            let cg = ctx.cgContext
            // NSGraphicsContext(bitmapImageRep:) already sets point-to-pixel scale from rep.size;
            // flip vertically when rendering a geometry-flipped root layer so output PNG is upright.
            if layer.isGeometryFlipped || view.isFlipped {
                cg.translateBy(x: 0, y: bounds.height)
                cg.scaleBy(x: 1, y: -1)
            }
            layer.render(in: cg)
        }
        NSGraphicsContext.restoreGraphicsState()

        if let pngData = rep.representation(using: .png, properties: [:]) {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? pngData.write(to: url)
            fputs("[FolioDiagnostic] Wrote CALayer render PNG to \(path) (\(Int(bounds.width))x\(Int(bounds.height)) @\(Int(scale))x)\n", stderr)
        }
    }

    private static func buildHierarchyReport(for window: NSWindow) -> String {
        var lines: [String] = []
        lines.append("=== WINDOW ===")
        lines.append("class=\(window.className) id=\(window.identifier?.rawValue ?? "nil") title=\(window.title)")
        lines.append("frame=\(NSStringFromRect(window.frame)) isOpaque=\(window.isOpaque) bgColor=\(String(describing: window.backgroundColor)) appearance=\(window.effectiveAppearance.name.rawValue)")
        lines.append("styleMask=\(window.styleMask.rawValue) titlebarTransparent=\(window.titlebarAppearsTransparent) fullSize=\(window.styleMask.contains(.fullSizeContentView))")
        lines.append("")

        if let rootView = window.contentView?.superview ?? window.contentView {
            lines.append("=== NSVIEW TREE (root=\(rootView.className)) ===")
            dumpView(rootView, depth: 0, into: &lines)
        }

        if let frameLayer = window.contentView?.superview?.layer {
            lines.append("")
            lines.append("=== THEME FRAME TOP CALAYERS ===")
            dumpLayer(frameLayer, depth: 0, maxDepth: 3, into: &lines)
        }

        if let contentLayer = window.contentView?.layer {
            lines.append("")
            lines.append("=== CONTENT VIEW CALAYER TREE ===")
            dumpLayer(contentLayer, depth: 0, maxDepth: 10, into: &lines)
        }
        return lines.joined(separator: "\n")
    }

    private static func dumpView(_ view: NSView, depth: Int, into lines: inout [String]) {
        let indent = String(repeating: "  ", count: depth)
        let cls = String(describing: type(of: view))
        let f = NSStringFromRect(view.frame)
        let b = NSStringFromRect(view.bounds)
        var extra = ""
        if let vfx = view as? NSVisualEffectView {
            extra += " [VFX mat=\(vfx.material.rawValue) blend=\(vfx.blendingMode.rawValue) state=\(vfx.state.rawValue)]"
        }
        if let outline = view as? NSOutlineView {
            extra += " [Outline rows=\(outline.numberOfRows) cols=\(outline.numberOfColumns) hdr=\(String(describing: outline.headerView?.frame))]"
        }
        if let scroll = view as? NSScrollView {
            extra += " [Scroll doc=\(String(describing: scroll.documentView.map { type(of: $0) })) clipOrigin=\(NSStringFromPoint(scroll.contentView.bounds.origin)) drawsBg=\(scroll.drawsBackground) bg=\(scroll.backgroundColor)]"
        }
        var layerInfo = "layer=nil"
        if let l = view.layer {
            let lCls = String(describing: type(of: l))
            let bg = l.backgroundColor.map { describeCGColor($0) } ?? "nil"
            layerInfo = "layer=\(lCls)(z=\(l.zPosition) op=\(l.opacity) opaque=\(l.isOpaque) mask=\(l.masksToBounds) bg=\(bg) sublayers=\(l.sublayers?.count ?? 0))"
        }
        lines.append("\(indent)\(cls) frame=\(f) bounds=\(b) hidden=\(view.isHidden) alpha=\(view.alphaValue) opaque=\(view.isOpaque) wantsLayer=\(view.wantsLayer) flipped=\(view.isFlipped) \(layerInfo)\(extra)")
        for child in view.subviews {
            dumpView(child, depth: depth + 1, into: &lines)
        }
    }

    private static func dumpLayer(_ layer: CALayer, depth: Int, maxDepth: Int, into lines: inout [String]) {
        let indent = String(repeating: "  ", count: depth)
        let cls = String(describing: type(of: layer))
        let f = NSStringFromRect(layer.frame)
        let bg = layer.backgroundColor.map { describeCGColor($0) } ?? "nil"
        let hasContents = layer.contents != nil
        var extras = ""
        if layer.isGeometryFlipped { extras += " gFlip=true" }
        if layer.masksToBounds { extras += " mask=true" }
        if layer.cornerRadius > 0 { extras += " cr=\(String(format: "%.1f", layer.cornerRadius))" }
        if let comp = layer.compositingFilter { extras += " comp=\(comp)" }
        if let filters = layer.filters, !filters.isEmpty { extras += " filters=\(filters.count)" }
        if let bgFilters = layer.backgroundFilters, !bgFilters.isEmpty { extras += " bgFilters=\(bgFilters.count)" }
        lines.append("\(indent)\(cls) frame=\(f) hidden=\(layer.isHidden) op=\(layer.opacity) z=\(layer.zPosition) opaque=\(layer.isOpaque) bg=\(bg) contents=\(hasContents)\(extras) name=\(layer.name ?? "-")")
        if depth < maxDepth, let subs = layer.sublayers {
            for sub in subs {
                dumpLayer(sub, depth: depth + 1, maxDepth: maxDepth, into: &lines)
            }
        }
    }

    private static func describeCGColor(_ color: CGColor) -> String {
        guard let comps = color.components else { return "cg(a=\(color.alpha))" }
        let formatted = comps.map { String(format: "%.2f", $0) }.joined(separator: ",")
        return "cg([\(formatted)] a=\(String(format: "%.2f", color.alpha)))"
    }
}

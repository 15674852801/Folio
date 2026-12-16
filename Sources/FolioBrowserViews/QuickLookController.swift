import Foundation
import AppKit
@preconcurrency import QuickLookUI
import FolioCore

/// Wraps a materialized local file URL for `QLPreviewPanel`.
private final class FolioQLPreviewItem: NSObject, QLPreviewItem {
    let url: URL
    let title: String

    init(url: URL, title: String) {
        self.url = url
        self.title = title
    }

    var previewItemURL: URL! { url }
    var previewItemTitle: String! { title }
}

/// Native macOS Quick Look (`QLPreviewPanel`) coordinator supporting local files
/// as well as on-demand streaming extraction of archive and remote VFS files to temp cache.
@MainActor
public final class QuickLookController: NSObject {
    public static let shared = QuickLookController()

    private var previewItems: [FolioQLPreviewItem] = []

    /// Optional status hook (`true` while downloading/extracting a remote or archive file before preview).
    public var onMaterializationStateChanged: (@MainActor (Bool, String?) -> Void)?

    public var isPanelVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    private lazy var coordinator: QuickLookRequestCoordinator<FolioQLPreviewItem> = makeCoordinator()

    private override init() {
        super.init()
    }

    // MARK: - Request Coordinator Wiring

    private func makeCoordinator() -> QuickLookRequestCoordinator<FolioQLPreviewItem> {
        QuickLookRequestCoordinator(
            hooks: .init(
                isPanelVisible: { [weak self] in
                    self?.isPanelVisible ?? false
                },
                show: { [weak self] items, bringFront in
                    guard let self else { return }
                    self.previewItems = items
                    self.showOrReloadPanel(bringFront: bringFront)
                },
                clear: { [weak self] in
                    guard let self else { return }
                    self.previewItems = []
                    // Reload with zero items so an empty selection cannot keep showing a previous
                    // preview while the panel's live-update channel stays open for the next selection.
                    if QLPreviewPanel.sharedPreviewPanelExists() {
                        QLPreviewPanel.shared().reloadData()
                    }
                },
                hide: { [weak self] in
                    self?.orderOutPanel()
                },
                progress: { [weak self] active, name in
                    self?.onMaterializationStateChanged?(active, name)
                }
            ),
            resolveLocal: { items in
                items.compactMap { item -> FolioQLPreviewItem? in
                    guard let url = item.uri.localFileURL else { return nil }
                    return FolioQLPreviewItem(url: url, title: item.name)
                }
            },
            materialize: { items, router in
                var materialized: [FolioQLPreviewItem] = []
                for item in items {
                    if Task.isCancelled { break }
                    do {
                        let localURL = try await router.materializeToLocalTemp(uri: item.uri)
                        materialized.append(FolioQLPreviewItem(url: localURL, title: item.name))
                    } catch {
                        continue
                    }
                }
                return materialized
            }
        )
    }

    // MARK: - Public API

    /// Toggles `QLPreviewPanel` when Space is pressed.
    public func togglePreview(for items: [FileItem], router: VFSRouter = .shared) {
        coordinator.toggle(items: items, router: router)
    }

    /// Opens `QLPreviewPanel` for the given items, materializing archive/remote files asynchronously.
    public func preview(items: [FileItem], router: VFSRouter = .shared) {
        coordinator.preview(items: items, router: router)
    }

    /// Live-updates an already visible `QLPreviewPanel` as selection moves with arrow keys.
    public func updateSelectionIfVisible(items: [FileItem], router: VFSRouter = .shared) {
        coordinator.updateSelectionIfVisible(items: items, router: router)
    }

    public func closePreview() {
        coordinator.closePreview()
    }

    /// Connects a `QLPreviewPanel` handed over by an `NSResponder`'s `beginPreviewPanelControl(_:)`.
    public func attach(panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
    }

    /// Detaches from a `QLPreviewPanel` during `endPreviewPanelControl(_:)`.
    public func detach(panel: QLPreviewPanel) {
        if panel.dataSource === self {
            panel.dataSource = nil
        }
        if panel.delegate === self {
            panel.delegate = nil
        }
    }

    private func showOrReloadPanel(bringFront: Bool) {
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = 0
        if bringFront && !panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    private func orderOutPanel() {
        if QLPreviewPanel.sharedPreviewPanelExists() {
            QLPreviewPanel.shared().orderOut(nil)
        }
    }
}

// MARK: - QLPreviewPanelDataSource & QLPreviewPanelDelegate

extension QuickLookController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    nonisolated public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated {
            previewItems.count
        }
    }

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated {
            guard previewItems.indices.contains(index) else { return nil }
            return previewItems[index]
        }
    }

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let keyCode = event.keyCode
        // Space or Escape dismisses Quick Look cleanly.
        if keyCode == 49 || keyCode == 53 {
            MainActor.assumeIsolated {
                QuickLookController.shared.closePreview()
            }
            return true
        }
        // Forward arrow keys to main window so user can step through files while previewing.
        if [123, 124, 125, 126].contains(keyCode) {
            nonisolated(unsafe) let mainThreadEvent = event
            MainActor.assumeIsolated {
                NSApp.mainWindow?.sendEvent(mainThreadEvent)
            }
            return true
        }
        return false
    }
}

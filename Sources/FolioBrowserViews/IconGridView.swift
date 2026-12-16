import SwiftUI
import AppKit
import QuartzCore
@preconcurrency import QuickLookUI
import FolioCore
import FolioDesignSystem

// MARK: - SwiftUI Public View

/// High-performance Icon Grid View backed by AppKit `NSCollectionView`.
/// Features async `QLThumbnailGenerator` thumbnail loading with instant reuse cancellation,
/// live zoom sizing (`48...160pt`), macOS Finder color tag dots, ghost cut visual state,
/// native rubber-band multi-selection, drag & drop, inline rename, Quick Look, and native context menus.
public struct IconGridView: View {
    public let directoryURI: FileURI
    public let items: [FileItem]
    @Binding public var selectedURIs: Set<FileURI>
    public let cutURIs: Set<FileURI>
    public let iconSize: CGFloat
    public let isPaneActive: Bool
    public let options: BrowserDisplayOptions
    public let command: BrowserViewCommand?
    public let router: VFSRouter
    public weak var delegate: (any BrowserActionDelegate)?

    public init(
        directoryURI: FileURI,
        items: [FileItem],
        selectedURIs: Binding<Set<FileURI>>,
        cutURIs: Set<FileURI> = [],
        iconSize: CGFloat = 96,
        isPaneActive: Bool = true,
        options: BrowserDisplayOptions = BrowserDisplayOptions(),
        command: BrowserViewCommand? = nil,
        router: VFSRouter = .shared,
        delegate: (any BrowserActionDelegate)? = nil
    ) {
        self.directoryURI = directoryURI
        self.items = items
        self._selectedURIs = selectedURIs
        self.cutURIs = cutURIs
        self.iconSize = min(max(iconSize, 48), 160)
        self.isPaneActive = isPaneActive
        self.options = options
        self.command = command
        self.router = router
        self.delegate = delegate
    }

    /// Resolves copy vs. move for drops onto this view. The shared policy lives in
    /// `BrowserDropDecision`; exposing it on each view keeps cross-view behavior testable.
    nonisolated static func resolveDropOperation(
        sourceURIs: [FileURI],
        destinationURI: FileURI,
        optionPressed: Bool,
        destinationWritable: Bool
    ) -> BrowserDropOperation {
        BrowserDropDecision.operation(
            sourceURIs: sourceURIs,
            destinationURI: destinationURI,
            optionPressed: optionPressed,
            destinationWritable: destinationWritable
        )
    }

    /// Resolves the view-side selection for `.locateItems` (shared resolver, exposed for tests).
    nonisolated static func resolveLocateSelection(
        targetURI: FileURI,
        highlightURIs: [FileURI],
        currentSelection: Set<FileURI>
    ) -> BrowserLocateSelection {
        BrowserLocateSelectionResolver.resolve(
            targetURI: targetURI,
            highlightURIs: highlightURIs,
            currentSelection: currentSelection
        )
    }

    public var body: some View {
        ZStack {
            IconGridRepresentable(
                directoryURI: directoryURI,
                items: items,
                selectedURIs: $selectedURIs,
                cutURIs: cutURIs,
                iconSize: iconSize,
                isPaneActive: isPaneActive,
                options: options,
                command: command,
                router: router,
                delegate: delegate
            )

            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(FolioColors.textTertiary)
                    Text("此文件夹为空")
                        .font(FolioTypography.itemName(options.density))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .allowsHitTesting(false)
            }
        }
        .background(FolioColors.canvas)
    }
}

// MARK: - NSCollectionView Representable

private struct IconGridRepresentable: NSViewRepresentable {
    let directoryURI: FileURI
    let items: [FileItem]
    @Binding var selectedURIs: Set<FileURI>
    let cutURIs: Set<FileURI>
    let iconSize: CGFloat
    let isPaneActive: Bool
    let options: BrowserDisplayOptions
    let command: BrowserViewCommand?
    let router: VFSRouter
    weak var delegate: (any BrowserActionDelegate)?

    func makeCoordinator() -> IconGridCoordinator {
        IconGridCoordinator(selectedURIs: $selectedURIs, router: router)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()

        let flow = NSCollectionViewFlowLayout()
        flow.sectionInset = NSEdgeInsets(top: 14, left: 14, bottom: 18, right: 14)
        flow.minimumInteritemSpacing = options.density.metrics.gridSpacing
        flow.minimumLineSpacing = options.density.metrics.gridSpacing
        flow.itemSize = Self.cardSize(for: iconSize)

        let collectionView = FolioCollectionView()
        collectionView.wantsLayer = true
        collectionView.collectionViewLayout = flow
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true

        collectionView.register(IconGridCollectionItem.self, forItemWithIdentifier: IconGridCollectionItem.reuseID)
        collectionView.registerForDraggedTypes([.folioFileURI, .fileURL])
        collectionView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        collectionView.setDraggingSourceOperationMask([.copy], forLocal: false)

        let coordinator = context.coordinator
        coordinator.attach(collectionView: collectionView, layout: flow)
        collectionView.dataSource = coordinator
        collectionView.delegate = coordinator
        collectionView.actionHandler = coordinator

        scrollView.documentView = collectionView

        coordinator.update(
            directoryURI: directoryURI,
            items: items,
            selectedURIs: selectedURIs,
            selectedURIsBinding: $selectedURIs,
            cutURIs: cutURIs,
            iconSize: iconSize,
            isPaneActive: isPaneActive,
            options: options,
            command: command,
            router: router,
            delegate: delegate
        )

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        nsView.drawsBackground = false
        nsView.backgroundColor = .clear
        nsView.contentView.drawsBackground = false
        context.coordinator.update(
            directoryURI: directoryURI,
            items: items,
            selectedURIs: selectedURIs,
            selectedURIsBinding: $selectedURIs,
            cutURIs: cutURIs,
            iconSize: iconSize,
            isPaneActive: isPaneActive,
            options: options,
            command: command,
            router: router,
            delegate: delegate
        )
    }

    static func cardSize(for iconSize: CGFloat) -> NSSize {
        let clamped = min(max(iconSize, 48), 160)
        let width = max(clamped + 34, 88)
        let height = clamped + 56
        return NSSize(width: width, height: height)
    }
}

// MARK: - Coordinator

@MainActor
final class IconGridCoordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private var selectedURIsBinding: Binding<Set<FileURI>>
    private var router: VFSRouter
    private weak var collectionView: FolioCollectionView?
    private weak var flowLayout: NSCollectionViewFlowLayout?
    private weak var delegate: (any BrowserActionDelegate)?

    private var currentDirectoryURI: FileURI = .rootDirectory
    private var items: [FileItem] = []
    private var cutURIs: Set<FileURI> = []
    private var iconSize: CGFloat = 96
    private var isPaneActive: Bool = true
    private var options: BrowserDisplayOptions = BrowserDisplayOptions()
    private var lastHandledCommandID: UUID?
    private var pendingLocate = BrowserPendingLocateBuffer()

    private var isSyncingSelection = false
    private var hasInitialized = false
    private var highlightedDropIndexPath: IndexPath?
    private weak var lastPulsedCell: IconGridCollectionItem?
    private weak var activeInlineRenameCell: IconGridCollectionItem?

    init(selectedURIs: Binding<Set<FileURI>>, router: VFSRouter) {
        self.selectedURIsBinding = selectedURIs
        self.router = router
        super.init()
    }

    func attach(collectionView: FolioCollectionView, layout: NSCollectionViewFlowLayout) {
        self.collectionView = collectionView
        self.flowLayout = layout
    }

    func update(
        directoryURI: FileURI,
        items: [FileItem],
        selectedURIs: Set<FileURI>,
        selectedURIsBinding: Binding<Set<FileURI>>,
        cutURIs: Set<FileURI>,
        iconSize: CGFloat,
        isPaneActive: Bool,
        options: BrowserDisplayOptions,
        command: BrowserViewCommand?,
        router: VFSRouter,
        delegate: (any BrowserActionDelegate)?
    ) {
        self.selectedURIsBinding = selectedURIsBinding
        self.router = router
        self.delegate = delegate

        let isFirstLoad = !hasInitialized
        hasInitialized = true

        let dirChanged = isFirstLoad || (directoryURI != currentDirectoryURI)
        let urisChanged = items.count != self.items.count
            || zip(items, self.items).contains { $0.uri != $1.uri }
        let structureChanged = dirChanged || urisChanged
        let metadataOnlyChanged = !structureChanged && (items != self.items)
        let sizeChanged = abs(iconSize - self.iconSize) > 0.5
        let densityChanged = options.density != self.options.density
        let visualsChanged = cutURIs != self.cutURIs
            || isPaneActive != self.isPaneActive
            || options.dimFileExtension != self.options.dimFileExtension
            || options.showColorTags != self.options.showColorTags
            || options.showGitStatus != self.options.showGitStatus

        let previousItems = self.items
        self.currentDirectoryURI = directoryURI
        self.items = items
        self.cutURIs = cutURIs
        self.iconSize = iconSize
        self.isPaneActive = isPaneActive
        self.options = options

        if dirChanged {
            pendingLocate.clear()
        }

        if sizeChanged || densityChanged {
            let savedOrigin = dirChanged ? nil : currentScrollOrigin()
            flowLayout?.itemSize = IconGridRepresentable.cardSize(for: iconSize)
            let gap = options.density.metrics.gridSpacing
            flowLayout?.minimumInteritemSpacing = gap
            flowLayout?.minimumLineSpacing = gap
            flowLayout?.invalidateLayout()
            if let savedOrigin {
                restoreScrollOrigin(savedOrigin)
            }
        }

        if structureChanged {
            lastPulsedCell?.clearLocatePulse()
            lastPulsedCell = nil
            let savedOrigin = dirChanged ? nil : currentScrollOrigin()
            highlightedDropIndexPath = nil
            isSyncingSelection = true
            collectionView?.reloadData()
            applySelectionToCollectionView(selectedURIs)
            isSyncingSelection = false

            let willLocateTarget: Bool = {
                guard let command, command.id != lastHandledCommandID else { return false }
                let targetURI: FileURI
                switch command.kind {
                case .locateItem(let uri):
                    targetURI = uri
                case .locateItems(let uri, _):
                    targetURI = uri
                default:
                    return false
                }
                return items.contains(where: { $0.uri == targetURI })
            }()

            if dirChanged {
                if !willLocateTarget {
                    if let firstSelected = selectedURIs.first,
                       let idx = items.firstIndex(where: { $0.uri == firstSelected }) {
                        collectionView?.scrollToItems(at: [IndexPath(item: idx, section: 0)], scrollPosition: .centeredVertically)
                    } else {
                        scrollToTop()
                    }
                }
            } else if let savedOrigin, !willLocateTarget {
                restoreScrollOrigin(savedOrigin)
            }
            refreshVisibleItems()
        } else if metadataOnlyChanged {
            // In-place visible cell update: never reloadData or reset scroll offset!
            if sizeChanged || densityChanged || visualsChanged {
                refreshVisibleItems()
            } else {
                var changedIndices = IndexSet()
                for idx in items.indices where items[idx] != previousItems[idx] {
                    changedIndices.insert(idx)
                }
                refreshVisibleItems(limitedTo: changedIndices)
            }
            syncSelectionFromSwiftUI(selectedURIs)
        } else if sizeChanged || densityChanged || visualsChanged {
            refreshVisibleItems()
            syncSelectionFromSwiftUI(selectedURIs)
        } else {
            syncSelectionFromSwiftUI(selectedURIs)
        }

        if let command, command.id != lastHandledCommandID {
            lastHandledCommandID = command.id
            switch command.kind {
            case .locateItem, .locateItems:
                break // The locate handler supersedes any older pending request itself.
            default:
                // Any newer non-locate command (including `.reloadChildren`/navigation) supersedes
                // a locate that is still waiting for its target to stream into the grid.
                pendingLocate.clear()
            }
            handleCommand(command.kind, commandID: command.id)
        } else {
            executePendingLocateIfReady()
        }
    }

    private func currentScrollOrigin() -> NSPoint? {
        collectionView?.enclosingScrollView?.contentView.bounds.origin
    }

    private func restoreScrollOrigin(_ origin: NSPoint) {
        guard let collectionView, let scrollView = collectionView.enclosingScrollView else { return }
        collectionView.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let minY = -clipView.contentInsets.top
        let docHeight = max(
            collectionView.bounds.height,
            flowLayout?.collectionViewContentSize.height ?? 0
        )
        let maxY = max(minY, docHeight - clipView.bounds.height + clipView.contentInsets.bottom)
        let clamped = NSPoint(x: max(0, origin.x), y: min(max(origin.y, minY), maxY))
        if abs(clipView.bounds.origin.y - clamped.y) > 0.5 {
            clipView.scroll(to: clamped)
            scrollView.reflectScrolledClipView(clipView)
        }
    }

    private func scrollToTop() {
        guard let collectionView, let scrollView = collectionView.enclosingScrollView else { return }
        let clipView = scrollView.contentView
        let top = NSPoint(x: 0, y: -clipView.contentInsets.top)
        clipView.scroll(to: top)
        scrollView.reflectScrolledClipView(clipView)
    }

    private func handleCommand(_ kind: BrowserViewCommand.Kind, commandID: UUID) {
        switch kind {
        case .beginInlineRename(let uri):
            beginInlineRename(for: uri)
        case .selectAll:
            collectionView?.selectAll(nil)
            propagateSelection()
        case .expandAll, .collapseAll, .reloadChildren:
            break
        case .scrollToItem(let uri):
            scrollToItem(uri)
        case .locateItem(let uri):
            locateItem(uri, commandID: commandID)
        case .locateItems(let targetURI, let highlightURIs):
            locateItems(targetURI: targetURI, highlightURIs: highlightURIs, commandID: commandID)
        }
    }

    func scrollToItem(_ uri: FileURI) {
        guard let collectionView,
              let idx = items.firstIndex(where: { $0.uri == uri }) else { return }
        collectionView.scrollToItems(at: [IndexPath(item: idx, section: 0)], scrollPosition: .centeredVertically)
    }

    func locateItem(_ uri: FileURI, commandID: UUID = UUID()) {
        let selection = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: uri,
            currentSelection: selectedURIsBinding.wrappedValue
        )
        submitLocateSelection(selection, commandID: commandID)
    }

    func locateItems(targetURI: FileURI, highlightURIs: [FileURI], commandID: UUID = UUID()) {
        let selection = IconGridView.resolveLocateSelection(
            targetURI: targetURI,
            highlightURIs: highlightURIs,
            currentSelection: selectedURIsBinding.wrappedValue
        )
        submitLocateSelection(selection, commandID: commandID)
    }

    /// Runs a locate immediately when its target is already displayed; otherwise buffers it until
    /// a later items update brings the target in (large directories stream in batches).
    private func submitLocateSelection(_ selection: BrowserLocateSelection, commandID: UUID) {
        let targetPresent = items.contains(where: { $0.uri == selection.targetURI })
        if let ready = pendingLocate.handleLocate(selection, commandID: commandID, targetPresent: targetPresent) {
            performLocate(ready)
        }
    }

    /// Executes a buffered locate once the target appears in the displayed items. A consumed
    /// request never replays; stale requests are cleared by newer commands and directory changes.
    private func executePendingLocateIfReady() {
        guard pendingLocate.hasPending else { return }
        let available = Set(items.map(\.uri))
        guard let ready = pendingLocate.takeReady(availableURIs: available) else { return }
        performLocate(ready)
    }

    private func performLocate(_ selection: BrowserLocateSelection) {
        guard let collectionView,
              let idx = items.firstIndex(where: { $0.uri == selection.targetURI }) else { return }
        let ip = IndexPath(item: idx, section: 0)
        let targetURI = selection.targetURI

        // Select EVERY highlighted cell in the native collection view. Multi-selection is
        // preserved and the pane binding is never shrunk to only the target.
        var selectionIndexPaths = Set<IndexPath>()
        for (itemIdx, item) in items.enumerated() where selection.selection.contains(item.uri) {
            selectionIndexPaths.insert(IndexPath(item: itemIdx, section: 0))
        }
        if selectionIndexPaths.isEmpty {
            selectionIndexPaths.insert(ip)
        }
        if collectionView.selectionIndexPaths != selectionIndexPaths {
            isSyncingSelection = true
            collectionView.selectionIndexPaths = selectionIndexPaths
            isSyncingSelection = false
        }

        let highlightedItems = BrowserLocateSelectionResolver.highlightedItems(from: items, for: selection)
        scheduleLocateSelectionSync(selection, highlightedItems: highlightedItems)

        collectionView.layoutSubtreeIfNeeded()
        collectionView.scrollToItems(at: [ip], scrollPosition: .centeredVertically)
        collectionView.layoutSubtreeIfNeeded()
        refreshVisibleItems()

        lastPulsedCell?.clearLocatePulse()
        lastPulsedCell = nil

        if let cell = collectionView.item(at: ip) as? IconGridCollectionItem,
           cell.view.bounds.width > 1,
           cell.view.bounds.height > 1 {
            cell.playLocatePulse()
            lastPulsedCell = cell
        } else {
            DispatchQueue.main.async { [weak self, weak collectionView] in
                guard let self, let collectionView,
                      let currentIdx = self.items.firstIndex(where: { $0.uri == targetURI }) else { return }
                let currentIP = IndexPath(item: currentIdx, section: 0)
                collectionView.layoutSubtreeIfNeeded()
                collectionView.scrollToItems(at: [currentIP], scrollPosition: .centeredVertically)
                collectionView.layoutSubtreeIfNeeded()
                self.refreshVisibleItems()
                if let cell = collectionView.item(at: currentIP) as? IconGridCollectionItem {
                    self.lastPulsedCell?.clearLocatePulse()
                    cell.playLocatePulse()
                    self.lastPulsedCell = cell
                }
            }
        }

        DispatchQueue.main.async { [weak self, weak collectionView] in
            guard let self, let collectionView, self.isPaneActive,
                  !self.hasActiveInlineRename(in: collectionView),
                  let window = collectionView.window,
                  window.isKeyWindow,
                  window.sheetParent == nil,
                  window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView),
                  !(window.firstResponder is NSTextField) else { return }
            window.makeFirstResponder(collectionView)
        }
    }

    /// Syncs the pane binding to the resolved highlight set only when it differs, and updates
    /// Quick Look with ALL highlighted items for multi-item locates (never just the target).
    private func scheduleLocateSelectionSync(
        _ selection: BrowserLocateSelection,
        highlightedItems: [FileItem]
    ) {
        guard selection.isMultiSelection || selectedURIsBinding.wrappedValue != selection.selection else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let current = self.selectedURIsBinding.wrappedValue
            if current != selection.selection {
                self.isSyncingSelection = true
                self.selectedURIsBinding.wrappedValue = selection.selection
                self.isSyncingSelection = false
                if !highlightedItems.isEmpty {
                    self.delegate?.browserDidSelect(items: highlightedItems)
                    QuickLookController.shared.updateSelectionIfVisible(items: highlightedItems, router: self.router)
                }
            } else if selection.isMultiSelection, !highlightedItems.isEmpty {
                QuickLookController.shared.updateSelectionIfVisible(items: highlightedItems, router: self.router)
            }
        }
    }

    private func hasActiveInlineRename(in collectionView: NSCollectionView) -> Bool {
        if activeInlineRenameCell?.isInlineRenameActive == true {
            return true
        }
        return collectionView.visibleItems().contains {
            ($0 as? IconGridCollectionItem)?.isInlineRenameActive == true
        }
    }

    func beginInlineRename(for uri: FileURI) {
        guard let collectionView,
              let idx = items.firstIndex(where: { $0.uri == uri }) else { return }
        let ip = IndexPath(item: idx, section: 0)
        collectionView.scrollToItems(at: [ip], scrollPosition: .nearestHorizontalEdge)
        collectionView.layoutSubtreeIfNeeded()
        if let cell = collectionView.item(at: ip) as? IconGridCollectionItem {
            activeInlineRenameCell = cell
            cell.view.layoutSubtreeIfNeeded()
            cell.beginInlineRename()
        }
    }

    private func refreshVisibleItems(limitedTo targetIndices: IndexSet? = nil) {
        guard let collectionView else { return }
        for ip in collectionView.indexPathsForVisibleItems() {
            if let targetIndices, !targetIndices.contains(ip.item) { continue }
            guard items.indices.contains(ip.item),
                  let cell = collectionView.item(at: ip) as? IconGridCollectionItem else { continue }
            configure(cell: cell, at: ip)
        }
    }

    private func configure(cell: IconGridCollectionItem, at indexPath: IndexPath) {
        let item = items[indexPath.item]
        cell.configure(
            item: item,
            iconSize: iconSize,
            isCutGhost: cutURIs.contains(item.uri),
            isPaneActive: isPaneActive,
            isDropHighlighted: highlightedDropIndexPath == indexPath,
            options: options
        )
        cell.onDoubleClick = { [weak self] mods in
            self?.handleOpen(item: item, modifiers: mods)
        }
        cell.onCommitRename = { [weak self] newName in
            self?.delegate?.browserRename(item: item, to: newName)
        }
    }

    private func syncSelectionFromSwiftUI(_ desired: Set<FileURI>) {
        guard !isSyncingSelection else { return }
        let current = Set(selectedItems().map(\.uri))
        if current == desired { return }

        isSyncingSelection = true
        applySelectionToCollectionView(desired)
        isSyncingSelection = false
        refreshVisibleItems()
    }

    private func applySelectionToCollectionView(_ desired: Set<FileURI>) {
        guard let collectionView else { return }
        var indexPaths = Set<IndexPath>()
        for (idx, item) in items.enumerated() where desired.contains(item.uri) {
            indexPaths.insert(IndexPath(item: idx, section: 0))
        }
        collectionView.selectionIndexPaths = indexPaths
    }

    private func propagateSelection() {
        guard !isSyncingSelection else { return }
        let selected = selectedItems()
        let uris = Set(selected.map(\.uri))
        isSyncingSelection = true
        selectedURIsBinding.wrappedValue = uris
        isSyncingSelection = false

        delegate?.browserDidSelect(items: selected)
        QuickLookController.shared.updateSelectionIfVisible(items: selected, router: router)
        refreshVisibleItems()
    }

    func selectedItems() -> [FileItem] {
        guard let collectionView else { return [] }
        return collectionView.selectionIndexPaths
            .sorted { $0.item < $1.item }
            .compactMap { items.indices.contains($0.item) ? items[$0.item] : nil }
    }

    private func handleOpen(item: FileItem, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains([.command, .option]), let uri = BrowserFormatters.browsableTargetURI(for: item) {
            delegate?.browserOpenInOtherPane(uri: uri)
        } else if modifiers.contains(.command), let uri = BrowserFormatters.browsableTargetURI(for: item) {
            delegate?.browserOpenInNewTab(uri: uri)
        } else {
            delegate?.browserOpen(item: item)
        }
    }

    // MARK: - NSCollectionViewDataSource

    func numberOfSections(in collectionView: NSCollectionView) -> Int {
        1
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: IconGridCollectionItem.reuseID, for: indexPath) as! IconGridCollectionItem
        configure(cell: cell, at: indexPath)
        return cell
    }

    // MARK: - Selection Delegates

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        propagateSelection()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        propagateSelection()
    }

    // MARK: - Drag & Drop

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        guard items.indices.contains(indexPath.item) else { return nil }
        return BrowserFormatters.pasteboardItem(for: items[indexPath.item])
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        validateDrop draggingInfo: any NSDraggingInfo,
        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>
    ) -> NSDragOperation {
        let sourceURIs = BrowserFormatters.extractDroppedURIs(from: draggingInfo.draggingPasteboard)
        guard !sourceURIs.isEmpty else {
            setDropHighlight(nil)
            return []
        }

        let ip = proposedDropIndexPath.pointee as IndexPath
        var destinationURI = currentDirectoryURI
        var highlightIP: IndexPath?

        if proposedDropOperation.pointee == .on,
           items.indices.contains(ip.item),
           items[ip.item].isDirectory {
            destinationURI = items[ip.item].uri
            highlightIP = ip
        } else {
            proposedDropOperation.pointee = .on
        }

        let optionPressed = NSEvent.modifierFlags.contains(.option)
        let destinationWritable = BrowserDropDecision.destinationIsWritable(destinationURI, using: router)
        let operation = IconGridView.resolveDropOperation(
            sourceURIs: sourceURIs,
            destinationURI: destinationURI,
            optionPressed: optionPressed,
            destinationWritable: destinationWritable
        )

        guard BrowserFormatters.isValidDrop(sourceURIs: sourceURIs, into: destinationURI, operation: operation) else {
            setDropHighlight(nil)
            return []
        }

        setDropHighlight(highlightIP)
        return operation == .copy ? .copy : .move
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        acceptDrop draggingInfo: any NSDraggingInfo,
        indexPath: IndexPath,
        dropOperation: NSCollectionView.DropOperation
    ) -> Bool {
        setDropHighlight(nil)
        let sourceURIs = BrowserFormatters.extractDroppedURIs(from: draggingInfo.draggingPasteboard)
        guard !sourceURIs.isEmpty else { return false }

        let destinationURI: FileURI
        if dropOperation == .on,
           items.indices.contains(indexPath.item),
           items[indexPath.item].isDirectory {
            destinationURI = items[indexPath.item].uri
        } else {
            destinationURI = currentDirectoryURI
        }

        let optionPressed = NSEvent.modifierFlags.contains(.option)
        let destinationWritable = BrowserDropDecision.destinationIsWritable(destinationURI, using: router)
        let operation = IconGridView.resolveDropOperation(
            sourceURIs: sourceURIs,
            destinationURI: destinationURI,
            optionPressed: optionPressed,
            destinationWritable: destinationWritable
        )

        guard BrowserFormatters.isValidDrop(sourceURIs: sourceURIs, into: destinationURI, operation: operation) else {
            return false
        }

        delegate?.browserHandleDrop(sourceURIs: sourceURIs, into: destinationURI, optionPressed: optionPressed)
        return true
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
        setDropHighlight(nil)
    }

    func clearDropHighlight() {
        setDropHighlight(nil)
    }

    private func setDropHighlight(_ newIP: IndexPath?) {
        guard newIP != highlightedDropIndexPath else { return }
        let oldIP = highlightedDropIndexPath
        highlightedDropIndexPath = newIP
        if let oldIP, let cell = collectionView?.item(at: oldIP) as? IconGridCollectionItem {
            cell.setDropHighlighted(false)
        }
        if let newIP, let cell = collectionView?.item(at: newIP) as? IconGridCollectionItem {
            cell.setDropHighlighted(true)
        }
    }

    // MARK: - Context Menu, Middle Click & Keyboard

    func handleFocus() {
        delegate?.browserDidFocusPane()
    }

    func handleMiddleClick(at point: NSPoint) {
        guard let ip = collectionView?.indexPathForItem(at: point),
              items.indices.contains(ip.item),
              let targetURI = BrowserFormatters.browsableTargetURI(for: items[ip.item]) else { return }
        delegate?.browserOpenInNewTab(uri: targetURI)
    }

    func buildContextMenu(at point: NSPoint) -> NSMenu {
        delegate?.browserDidFocusPane()
        var clickedItem: FileItem?
        if let collectionView, let ip = collectionView.indexPathForItem(at: point), items.indices.contains(ip.item) {
            clickedItem = items[ip.item]
            if !collectionView.selectionIndexPaths.contains(ip) {
                collectionView.selectionIndexPaths = [ip]
                propagateSelection()
            }
        }
        let ctx = BrowserContextMenuContext(
            currentDirectoryURI: currentDirectoryURI,
            selectedItems: selectedItems(),
            clickedItem: clickedItem
        )
        return BrowserContextMenuBuilder.buildMenu(
            context: ctx,
            delegate: delegate,
            onRequestInlineRename: { [weak self] uri in
                self?.beginInlineRename(for: uri)
            }
        )
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let selected = selectedItems()

        // ShortcutManager-managed actions resolve dynamically first so custom bindings and
        // unbound defaults take effect (old hardcoded key combos must not fire).
        if let action = BrowserViewShortcutResolver.action(for: event) {
            return performShortcutPlan(
                BrowserViewShortcutRouter.plan(for: action, selectedCount: selected.count),
                selected: selected
            )
        }

        // Cmd+D -> Duplicate (not a ShortcutAction; kept as an unmanaged view shortcut).
        if mods == .command && chars == "d" && !selected.isEmpty {
            delegate?.browserDuplicate(items: selected)
            return true
        }

        // Cmd+Option+Delete -> Permanent Delete (not a ShortcutAction; kept unmanaged).
        if event.keyCode == 51 && mods == [.command, .option] && !selected.isEmpty {
            delegate?.browserDeletePermanently(items: selected)
            return true
        }

        return false
    }

    /// Executes the shared view-side plan for a dynamically resolved `ShortcutAction`, invoking
    /// the same delegate methods/helpers the hardcoded handlers used to call.
    private func performShortcutPlan(_ plan: BrowserViewShortcutPlan?, selected: [FileItem]) -> Bool {
        guard let plan else { return false }
        switch plan {
        case .quickLook:
            guard !selected.isEmpty else { return false }
            delegate?.browserQuickLook(items: selected)
            return true
        case .open:
            guard let first = selected.first else { return false }
            delegate?.browserOpen(item: first)
            return true
        case .renameInline:
            guard selected.count == 1, let first = selected.first else { return false }
            beginInlineRename(for: first.uri)
            return true
        case .batchRename:
            guard !selected.isEmpty else { return false }
            delegate?.browserRequestBatchRename(items: selected)
            return true
        case .cut:
            guard !selected.isEmpty else { return false }
            delegate?.browserCut(items: selected)
            return true
        case .copy:
            guard !selected.isEmpty else { return false }
            delegate?.browserCopy(items: selected)
            return true
        case .paste:
            delegate?.browserPaste(into: currentDirectoryURI)
            return true
        case .copyAbsolutePath:
            let targets = selected.isEmpty
                ? [FileItem(uri: currentDirectoryURI, name: currentDirectoryURI.lastPathComponent, kind: .folder)]
                : selected
            delegate?.browserCopyAbsolutePath(items: targets, shellEscaped: false)
            return true
        case .showInspector:
            guard let first = selected.first else { return false }
            delegate?.browserShowInspector(for: first)
            return true
        case .moveToTrash:
            guard !selected.isEmpty else { return false }
            delegate?.browserTrash(items: selected)
            return true
        }
    }
}

// MARK: - Custom NSCollectionView Subclass

@MainActor
final class FolioCollectionView: NSCollectionView {
    weak var actionHandler: IconGridCoordinator?

    override func mouseDown(with event: NSEvent) {
        actionHandler?.handleFocus()
        super.mouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 {
            let pt = convert(event.locationInWindow, from: nil)
            actionHandler?.handleMiddleClick(at: pt)
            return
        }
        super.otherMouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        return actionHandler?.buildContextMenu(at: pt)
    }

    override func keyDown(with event: NSEvent) {
        if actionHandler?.handleKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        actionHandler?.clearDropHighlight()
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookController.shared.attach(panel: panel)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookController.shared.detach(panel: panel)
        }
    }
}

// MARK: - Grid Card CollectionViewItem

@MainActor
private final class IconGridCollectionItem: NSCollectionViewItem {
    static let reuseID = NSUserInterfaceItemIdentifier("folio.grid.item")

    private let cardView = IconGridCardView()
    private let thumbContainer = NSView()
    private let thumbImageView = NSImageView()
    private let gitPillView = AppKitGitPillView()
    private let iCloudBadgeView = NSImageView()
    private let titlePillView = NSView()
    private let titleRow = NSStackView()
    private let tagDotsView = AppKitTagDotsView()
    private let nameField = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")

    private var thumbWidthConstraint: NSLayoutConstraint!
    private var thumbHeightConstraint: NSLayoutConstraint!

    private var inlineRenameField: FolioInlineRenameField?
    private var renameFieldConstraints: [NSLayoutConstraint] = []

    private var thumbnailToken: ThumbnailRequestToken?
    private var currentItem: FileItem?
    private var lastThumbnailKey: String?
    private var currentOptions: BrowserDisplayOptions = BrowserDisplayOptions()
    private var currentIsPaneActive: Bool = true
    private var isInlineEditing = false
    private var locatePulseLayer: CALayer?
    private var locatePulseGeneration: Int = 0
    private var locatePulseCleanupTask: Task<Void, Never>?

    var isInlineRenameActive: Bool { isInlineEditing }
    var onDoubleClick: ((NSEvent.ModifierFlags) -> Void)?
    var onCommitRename: ((String) -> Void)?

    override func loadView() {
        self.view = cardView
        setupLayout()
    }

    private func setupLayout() {
        cardView.wantsLayer = true
        cardView.onDoubleClick = { [weak self] mods in
            guard let self, !self.isInlineEditing else { return }
            self.onDoubleClick?(mods)
        }
        cardView.onHoverChanged = { [weak self] hovering in
            self?.animateThumbHoverLift(hovering)
        }
        cardView.onAppearanceChanged = { [weak self] in
            self?.updateSelectionStyling()
        }
        cardView.onLayoutChanged = { [weak self] in
            guard let self, self.isInlineEditing else { return }
            self.inlineRenameField?.updateMaxWidth(self.availableRenameMaxWidth())
        }

        thumbContainer.wantsLayer = true
        thumbContainer.layer?.masksToBounds = false
        thumbContainer.translatesAutoresizingMaskIntoConstraints = false

        thumbImageView.imageScaling = .scaleProportionallyUpOrDown
        thumbImageView.imageAlignment = .alignCenter
        thumbImageView.wantsLayer = true
        thumbImageView.layer?.cornerCurve = .continuous
        thumbImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(thumbImageView)

        gitPillView.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(gitPillView)

        iCloudBadgeView.imageScaling = .scaleProportionallyDown
        iCloudBadgeView.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.addSubview(iCloudBadgeView)

        nameField.isEditable = false
        nameField.isSelectable = false
        nameField.isBordered = false
        nameField.drawsBackground = false
        nameField.alignment = .center
        nameField.maximumNumberOfLines = 2
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.cell?.wraps = true

        sizeLabel.alignment = .center
        sizeLabel.maximumNumberOfLines = 1
        sizeLabel.lineBreakMode = .byTruncatingTail
        sizeLabel.translatesAutoresizingMaskIntoConstraints = false

        titlePillView.wantsLayer = true
        titlePillView.layer?.cornerRadius = 5
        titlePillView.layer?.cornerCurve = .continuous
        titlePillView.translatesAutoresizingMaskIntoConstraints = false

        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 4
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addArrangedSubview(tagDotsView)
        titleRow.addArrangedSubview(nameField)
        titlePillView.addSubview(titleRow)

        cardView.addSubview(thumbContainer)
        cardView.addSubview(titlePillView)
        cardView.addSubview(sizeLabel)

        thumbWidthConstraint = thumbContainer.widthAnchor.constraint(equalToConstant: 96)
        thumbHeightConstraint = thumbContainer.heightAnchor.constraint(equalToConstant: 96)

        NSLayoutConstraint.activate([
            thumbContainer.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 8),
            thumbContainer.centerXAnchor.constraint(equalTo: cardView.centerXAnchor),
            thumbWidthConstraint,
            thumbHeightConstraint,

            thumbImageView.centerXAnchor.constraint(equalTo: thumbContainer.centerXAnchor),
            thumbImageView.centerYAnchor.constraint(equalTo: thumbContainer.centerYAnchor),
            thumbImageView.widthAnchor.constraint(lessThanOrEqualTo: thumbContainer.widthAnchor),
            thumbImageView.heightAnchor.constraint(lessThanOrEqualTo: thumbContainer.heightAnchor),

            gitPillView.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor, constant: -2),
            gitPillView.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -2),

            iCloudBadgeView.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor, constant: 2),
            iCloudBadgeView.topAnchor.constraint(equalTo: thumbContainer.topAnchor, constant: 2),
            iCloudBadgeView.widthAnchor.constraint(equalToConstant: 14),
            iCloudBadgeView.heightAnchor.constraint(equalToConstant: 14),

            titleRow.topAnchor.constraint(equalTo: titlePillView.topAnchor, constant: 1.5),
            titleRow.bottomAnchor.constraint(equalTo: titlePillView.bottomAnchor, constant: -1.5),
            titleRow.leadingAnchor.constraint(equalTo: titlePillView.leadingAnchor, constant: 5),
            titleRow.trailingAnchor.constraint(equalTo: titlePillView.trailingAnchor, constant: -5),

            titlePillView.topAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: 4),
            titlePillView.leadingAnchor.constraint(greaterThanOrEqualTo: cardView.leadingAnchor, constant: 4),
            titlePillView.trailingAnchor.constraint(lessThanOrEqualTo: cardView.trailingAnchor, constant: -4),
            titlePillView.centerXAnchor.constraint(equalTo: cardView.centerXAnchor),

            sizeLabel.topAnchor.constraint(equalTo: titlePillView.bottomAnchor, constant: 1.5),
            sizeLabel.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 6),
            sizeLabel.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -6)
        ])
    }

    override var isSelected: Bool {
        didSet {
            cardView.isCardSelected = isSelected
            updateSelectionStyling()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearLocatePulse()
        teardownInlineRename(restoreFocus: false)
        thumbnailToken?.cancel()
        thumbnailToken = nil
        currentItem = nil
        lastThumbnailKey = nil
        thumbImageView.image = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        thumbContainer.layer?.transform = CATransform3DIdentity
        titlePillView.layer?.backgroundColor = nil
        CATransaction.commit()
        cardView.isCardSelected = false
        cardView.isHovered = false
        cardView.isCutGhost = false
        cardView.isDropHighlighted = false
    }

    private func animateThumbHoverLift(_ hovering: Bool) {
        guard let layer = thumbContainer.layer else { return }
        let target = hovering ? CATransform3DMakeTranslation(0, 2.5, 0) : CATransform3DIdentity
        CATransaction.begin()
        CATransaction.setAnimationDuration(hovering ? 0.16 : 0.20)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        layer.transform = target
        CATransaction.commit()
    }

    func setDropHighlighted(_ highlighted: Bool) {
        cardView.isDropHighlighted = highlighted
    }

    func clearLocatePulse() {
        locatePulseCleanupTask?.cancel()
        locatePulseCleanupTask = nil
        locatePulseLayer?.removeAllAnimations()
        locatePulseLayer?.removeFromSuperlayer()
        locatePulseLayer = nil
    }

    func playLocatePulse() {
        clearLocatePulse()
        cardView.wantsLayer = true
        guard let hostLayer = cardView.layer else { return }

        let rect = cardView.bounds.insetBy(dx: 1, dy: 1)
        guard rect.width > 2, rect.height > 2 else { return }

        let pulseLayer = CALayer()
        pulseLayer.frame = rect
        pulseLayer.cornerRadius = 11
        pulseLayer.cornerCurve = .continuous
        pulseLayer.zPosition = 50
        pulseLayer.masksToBounds = false
        pulseLayer.opacity = 0
        pulseLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]

        cardView.effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = cardView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let accent = FolioColors.nsAccent
            pulseLayer.backgroundColor = accent.withAlphaComponent(isDark ? 0.24 : 0.18).cgColor
            pulseLayer.borderColor = accent.withAlphaComponent(isDark ? 0.95 : 0.88).cgColor
            pulseLayer.borderWidth = 2.0
            pulseLayer.shadowColor = accent.cgColor
            pulseLayer.shadowOpacity = isDark ? 0.45 : 0.30
            pulseLayer.shadowRadius = 7.0
            pulseLayer.shadowOffset = .zero
        }

        let keyTimes: [NSNumber] = [0.0, 0.14, 0.42, 0.64, 1.0]
        let timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeOut)
        ]

        let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
        opacityAnim.values = [0.0, 1.0, 0.32, 0.78, 0.0]
        opacityAnim.keyTimes = keyTimes
        opacityAnim.timingFunctions = timingFunctions

        let borderAnim = CAKeyframeAnimation(keyPath: "borderWidth")
        borderAnim.values = [1.5, 2.4, 1.6, 2.1, 1.0]
        borderAnim.keyTimes = keyTimes
        borderAnim.timingFunctions = timingFunctions

        let group = CAAnimationGroup()
        group.animations = [opacityAnim, borderAnim]
        group.duration = 1.1
        group.isRemovedOnCompletion = true

        hostLayer.addSublayer(pulseLayer)
        pulseLayer.add(group, forKey: "folio.locatePulse")

        locatePulseLayer = pulseLayer
        locatePulseGeneration &+= 1
        let expectedGeneration = locatePulseGeneration
        locatePulseCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1150))
            guard !Task.isCancelled, let self, self.locatePulseGeneration == expectedGeneration else { return }
            self.clearLocatePulse()
        }
    }

    func configure(
        item: FileItem,
        iconSize: CGFloat,
        isCutGhost: Bool,
        isPaneActive: Bool,
        isDropHighlighted: Bool,
        options: BrowserDisplayOptions
    ) {
        let sameItem = (currentItem?.uri == item.uri)
        if !sameItem && isInlineEditing {
            teardownInlineRename(restoreFocus: false)
        }
        self.currentItem = item
        self.currentOptions = options
        self.currentIsPaneActive = isPaneActive

        thumbWidthConstraint.constant = iconSize
        thumbHeightConstraint.constant = iconSize

        if isInlineEditing {
            titlePillView.isHidden = true
            inlineRenameField?.updateMaxWidth(availableRenameMaxWidth())
        } else {
            titlePillView.isHidden = false
        }

        cardView.isPaneActive = isPaneActive
        cardView.isCardSelected = isSelected
        cardView.isCutGhost = isCutGhost
        cardView.isDropHighlighted = isDropHighlighted

        sizeLabel.font = FolioTypography.nsMetaTabularFont(options.density)
        sizeLabel.stringValue = item.isDirectory ? (item.size != nil ? item.formattedSize : "文件夹") : item.formattedSize
        updateSelectionStyling()

        if options.showColorTags && !item.tags.isEmpty {
            tagDotsView.isHidden = false
            tagDotsView.tags = item.tags
        } else {
            tagDotsView.isHidden = true
        }

        if options.showGitStatus, let git = item.gitStatus, git != .clean, !git.shortCode.isEmpty {
            gitPillView.isHidden = false
            gitPillView.configure(status: git)
        } else {
            gitPillView.isHidden = true
        }

        switch item.iCloudStatus {
        case .notApplicable, .current:
            iCloudBadgeView.isHidden = true
        case .notDownloaded:
            iCloudBadgeView.isHidden = false
            iCloudBadgeView.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: nil)
            iCloudBadgeView.contentTintColor = FolioColors.nsTextSecondary
        case .downloading, .uploading:
            iCloudBadgeView.isHidden = false
            iCloudBadgeView.image = NSImage(systemSymbolName: "icloud", accessibilityDescription: nil)
            iCloudBadgeView.contentTintColor = FolioColors.nsAccent
        case .error:
            iCloudBadgeView.isHidden = false
            iCloudBadgeView.image = NSImage(systemSymbolName: "exclamationmark.icloud", accessibilityDescription: nil)
            iCloudBadgeView.contentTintColor = FolioColors.nsGitDeleted
        }

        // Request async thumbnail via ThumbnailCache only when URI, mtime, or iconSize changed
        // (avoids flashing back to placeholder during selection/hover/metadata-only refreshes).
        let thumbKey = "\(item.uri.rawValue)#\(Int(iconSize))#\(Int64(item.modifiedAt?.timeIntervalSince1970 ?? 0))"
        if thumbKey != lastThumbnailKey {
            lastThumbnailKey = thumbKey
            thumbnailToken?.cancel()
            let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0

            if let cached = ThumbnailCache.shared.cachedThumbnail(for: item, pixelSize: iconSize) {
                applyThumbnail(cached.image, isRich: cached.isRich)
            } else {
                applyThumbnail(FolioIcons.nsIcon(for: item, size: iconSize), isRich: false)
                let expectedURI = item.uri
                thumbnailToken = ThumbnailCache.shared.requestThumbnail(
                    for: item,
                    pointSize: iconSize,
                    scale: scale
                ) { [weak self] image, isRich in
                    guard let self, self.currentItem?.uri == expectedURI else { return }
                    self.applyThumbnail(image, isRich: isRich)
                }
            }
        }
    }

    private func applyThumbnail(_ image: NSImage, isRich: Bool) {
        thumbImageView.image = image
        if isRich {
            thumbImageView.layer?.cornerRadius = 8
            thumbImageView.layer?.cornerCurve = .continuous
            thumbImageView.layer?.masksToBounds = true
            thumbImageView.layer?.borderWidth = 0.5
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                thumbImageView.layer?.borderColor = FolioColors.nsBorderStrong.cgColor
            }
            thumbContainer.layer?.shadowColor = NSColor.black.cgColor
            thumbContainer.layer?.shadowOpacity = 0.18
            thumbContainer.layer?.shadowRadius = 7
            thumbContainer.layer?.shadowOffset = CGSize(width: 0, height: -2)
        } else {
            thumbImageView.layer?.cornerRadius = 0
            thumbImageView.layer?.masksToBounds = false
            thumbImageView.layer?.borderWidth = 0
            thumbImageView.layer?.borderColor = nil
            thumbContainer.layer?.shadowColor = NSColor.black.cgColor
            thumbContainer.layer?.shadowOpacity = 0.08
            thumbContainer.layer?.shadowRadius = 4
            thumbContainer.layer?.shadowOffset = CGSize(width: 0, height: -1.5)
        }
    }

    private func updateSelectionStyling() {
        let activeSelected = isSelected && currentIsPaneActive && !isInlineEditing
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            titlePillView.layer?.backgroundColor = activeSelected
                ? FolioColors.nsSelectedSolid.cgColor
                : NSColor.clear.cgColor
        }
        CATransaction.commit()

        sizeLabel.textColor = activeSelected ? FolioColors.nsSelectedMetaText : FolioColors.nsTextTertiary

        if let item = currentItem, !isInlineEditing {
            nameField.attributedStringValue = BrowserFormatters.makeFilenameAttributedString(
                for: item,
                density: currentOptions.density,
                dimExtension: currentOptions.dimFileExtension,
                alignment: .center,
                lineBreakMode: .byTruncatingMiddle,
                onSolidAccent: activeSelected
            )
        }
    }

    private func availableRenameMaxWidth() -> CGFloat {
        max(InlineRenameSizing.defaultMinWidth, cardView.bounds.width - 8.0)
    }

    func beginInlineRename() {
        guard let item = currentItem, !isInlineEditing else { return }
        isInlineEditing = true
        titlePillView.isHidden = true

        let renameField = FolioInlineRenameField()
        cardView.addSubview(renameField)
        let constraints = [
            renameField.centerXAnchor.constraint(equalTo: cardView.centerXAnchor),
            renameField.topAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: 3.0),
            renameField.leadingAnchor.constraint(greaterThanOrEqualTo: cardView.leadingAnchor, constant: 4.0),
            renameField.trailingAnchor.constraint(lessThanOrEqualTo: cardView.trailingAnchor, constant: -4.0)
        ]
        NSLayoutConstraint.activate(constraints)
        self.inlineRenameField = renameField
        self.renameFieldConstraints = constraints

        cardView.layoutSubtreeIfNeeded()
        renameField.configureStyle(
            font: FolioTypography.nsItemFont(currentOptions.density, medium: item.isDirectory),
            density: currentOptions.density,
            alignment: .center,
            maxWidth: availableRenameMaxWidth()
        )
        renameField.onFinishEditing = { [weak self] committed, restoreFocus in
            self?.finishInlineRename(committed: committed, restoreFocus: restoreFocus)
        }
        renameField.beginEditing(
            text: item.name,
            selectionLength: (item.baseName as NSString).length
        )
    }

    private func finishInlineRename(committed: String?, restoreFocus: Bool) {
        guard isInlineEditing else { return }
        let item = currentItem
        teardownInlineRename(restoreFocus: restoreFocus)

        if let item {
            if let proposed = committed, !proposed.isEmpty, proposed != item.name {
                onCommitRename?(proposed)
            }
            updateSelectionStyling()
        }
    }

    private func teardownInlineRename(restoreFocus: Bool) {
        isInlineEditing = false
        if let field = inlineRenameField {
            field.onFinishEditing = nil
            field.cancelWithoutNotifying()
            NSLayoutConstraint.deactivate(renameFieldConstraints)
            renameFieldConstraints.removeAll()
            field.removeFromSuperview()
            inlineRenameField = nil
        }
        titlePillView.isHidden = false

        if restoreFocus, let collectionView {
            view.window?.makeFirstResponder(collectionView)
        }
    }
}

@MainActor
private final class IconGridCardView: NSView {
    var isCardSelected: Bool = false { didSet { needsDisplay = true } }
    var isPaneActive: Bool = true { didSet { needsDisplay = true } }
    var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                onHoverChanged?(isHovered)
                needsDisplay = true
            }
        }
    }
    var isDropHighlighted: Bool = false { didSet { needsDisplay = true } }
    var isCutGhost: Bool = false {
        didSet {
            if oldValue != isCutGhost {
                for sub in subviews { sub.alphaValue = isCutGhost ? 0.48 : 1.0 }
                needsDisplay = true
            }
        }
    }

    var onDoubleClick: ((NSEvent.ModifierFlags) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onAppearanceChanged: (() -> Void)?
    var onLayoutChanged: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func layout() {
        super.layout()
        onLayoutChanged?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
        needsDisplay = true
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        subview.alphaValue = isCutGhost ? 0.48 : 1.0
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2 {
            onDoubleClick?(event.modifierFlags)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let radius: CGFloat = 11
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        if isDropHighlighted {
            FolioColors.nsAccentSoft.setFill()
            path.fill()
            FolioColors.nsAccent.withAlphaComponent(0.8).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        } else if isCardSelected {
            if isPaneActive {
                FolioColors.nsSelectedActive.setFill()
                path.fill()
                if let ctx = NSGraphicsContext.current?.cgContext {
                    ctx.saveGState()
                    path.addClip()
                    let topY = rect.maxY - 0.75
                    ctx.setStrokeColor(FolioColors.nsSelectedTopHighlight.cgColor)
                    ctx.setLineWidth(0.5)
                    ctx.move(to: CGPoint(x: rect.minX + radius * 0.45, y: topY))
                    ctx.addLine(to: CGPoint(x: rect.maxX - radius * 0.45, y: topY))
                    ctx.strokePath()
                    ctx.restoreGState()
                }
                let borderPath = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 0.6, dy: 0.6),
                    xRadius: max(1, radius - 0.6),
                    yRadius: max(1, radius - 0.6)
                )
                FolioColors.nsSelectedActiveBorder.setStroke()
                borderPath.lineWidth = 1.25
                borderPath.stroke()
            } else {
                FolioColors.nsSelectedInactive.setFill()
                path.fill()
                let borderPath = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: max(1, radius - 0.5),
                    yRadius: max(1, radius - 0.5)
                )
                FolioColors.nsBorderStrong.setStroke()
                borderPath.lineWidth = 0.75
                borderPath.stroke()
            }
        } else if isHovered {
            FolioColors.nsHover.setFill()
            path.fill()
        }

        if isCutGhost {
            let dashed = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
            let pattern: [CGFloat] = [4.0, 3.0]
            dashed.setLineDash(pattern, count: pattern.count, phase: 0)
            dashed.lineWidth = 1.0
            FolioColors.nsAccent.withAlphaComponent(0.72).setStroke()
            dashed.stroke()
        }
    }
}

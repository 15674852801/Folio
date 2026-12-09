import SwiftUI
import AppKit
import Observation
import UniformTypeIdentifiers
import FolioCore
import FolioDesignSystem

// MARK: - Miller Columns Data Model & Store

@MainActor
@Observable
private final class MillerColumnsStore {
    struct Column: Identifiable {
        let id: FileURI
        var title: String
        var items: [FileItem]
        var isLoading: Bool
        var selectedURI: FileURI?
        var width: CGFloat
    }

    var columns: [Column] = []
    var activeColumnIndex: Int = 0
    var previewItem: FileItem?
    var previewThumbnail: NSImage?
    var previewIsRich: Bool = false
    var editingURI: FileURI?
    var editingText: String = ""
    var dropTargetURI: FileURI?
    var locateScrollTargetURI: FileURI?
    var locateScrollRequestID: UUID?
    var pulsingLocateURI: FileURI?
    var locatePulseEpoch: Int = 0

    private var rootURI: FileURI?
    private var loadTasks: [FileURI: Task<Void, Never>] = [:]
    private var previewToken: ThumbnailRequestToken?
    private var pulseClearTask: Task<Void, Never>?
    private var lastCommandID: UUID?

    func syncRoot(
        directoryURI: FileURI,
        items: [FileItem],
        selectedURIs: Set<FileURI>,
        options: BrowserDisplayOptions,
        router: VFSRouter
    ) {
        if rootURI != directoryURI {
            cancelAllLoads()
            locateScrollTargetURI = nil
            locateScrollRequestID = nil
            rootURI = directoryURI
            let rootCol = Column(
                id: directoryURI,
                title: directoryURI.lastPathComponent,
                items: items,
                isLoading: false,
                selectedURI: items.first(where: { selectedURIs.contains($0.uri) })?.uri,
                width: 236
            )
            columns = [rootCol]
            activeColumnIndex = 0
            previewItem = nil
            previewThumbnail = nil

            if let sel = rootCol.selectedURI, let item = items.first(where: { $0.uri == sel }) {
                select(item: item, inColumn: 0, options: options, router: router)
            }
        } else if !columns.isEmpty {
            if columns[0].items != items {
                columns[0].items = items
            }
            if let curPreview = previewItem,
               let updatedPreview = items.first(where: { $0.uri == curPreview.uri }),
               updatedPreview != curPreview {
                let mtimeChanged = updatedPreview.modifiedAt != curPreview.modifiedAt
                previewItem = updatedPreview
                if mtimeChanged {
                    loadPreviewThumbnail(for: updatedPreview)
                }
            }
            if let curSel = columns[0].selectedURI, !items.contains(where: { $0.uri == curSel }) {
                columns[0].selectedURI = nil
                columns = [columns[0]]
                previewItem = nil
            }
        }
    }

    func handleCommand(
        _ command: BrowserViewCommand?,
        options: BrowserDisplayOptions,
        router: VFSRouter,
        onLocated: ((FileItem) -> Void)? = nil
    ) {
        guard let command, command.id != lastCommandID else { return }
        lastCommandID = command.id
        switch command.kind {
        case .beginInlineRename(let uri):
            startInlineRename(for: uri)
        case .scrollToItem(let uri):
            if !columns.isEmpty, columns[0].items.contains(where: { $0.uri == uri }) {
                columns[0].selectedURI = uri
                locateScrollTargetURI = uri
                locateScrollRequestID = UUID()
            }
        case .locateItem(let uri):
            locateItem(uri, options: options, router: router, onLocated: onLocated)
        default:
            break
        }
    }

    func locateItem(
        _ uri: FileURI,
        options: BrowserDisplayOptions,
        router: VFSRouter,
        onLocated: ((FileItem) -> Void)?
    ) {
        guard !columns.isEmpty,
              let item = columns[0].items.first(where: { $0.uri == uri }) else { return }

        let alreadyShowingTarget: Bool = {
            guard activeColumnIndex == 0, columns[0].selectedURI == item.uri else { return false }
            if let containerURI = BrowserFormatters.browsableTargetURI(for: item) {
                return columns.count == 2 && columns[1].id == containerURI
            } else {
                return columns.count == 1 && previewItem?.uri == item.uri
            }
        }()

        if !alreadyShowingTarget {
            select(item: item, inColumn: 0, options: options, router: router)
        }

        locateScrollTargetURI = item.uri
        locateScrollRequestID = UUID()
        triggerLocatePulse(for: item.uri)
        onLocated?(item)
    }

    func triggerLocatePulse(for uri: FileURI) {
        pulseClearTask?.cancel()
        pulsingLocateURI = uri
        locatePulseEpoch &+= 1
        let expectedEpoch = locatePulseEpoch
        pulseClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1250))
            guard !Task.isCancelled, let self, self.locatePulseEpoch == expectedEpoch else { return }
            self.pulsingLocateURI = nil
        }
    }

    func clearLocatePulse() {
        pulseClearTask?.cancel()
        pulseClearTask = nil
        pulsingLocateURI = nil
    }

    func startInlineRename(for uri: FileURI) {
        for col in columns {
            if let item = col.items.first(where: { $0.uri == uri }) {
                editingURI = uri
                editingText = item.name
                return
            }
        }
    }

    func select(
        item: FileItem,
        inColumn colIdx: Int,
        options: BrowserDisplayOptions,
        router: VFSRouter
    ) {
        guard columns.indices.contains(colIdx) else { return }
        activeColumnIndex = colIdx
        columns[colIdx].selectedURI = item.uri

        // Drop any columns deeper than colIdx
        if columns.count > colIdx + 1 {
            let removed = columns[(colIdx + 1)...]
            for col in removed {
                loadTasks[col.id]?.cancel()
                loadTasks.removeValue(forKey: col.id)
            }
            columns.removeSubrange((colIdx + 1)...)
        }

        if let containerURI = BrowserFormatters.browsableTargetURI(for: item) {
            previewItem = nil
            previewToken?.cancel()
            previewThumbnail = nil

            let nextCol = Column(
                id: containerURI,
                title: item.isArchive ? "\(item.name) (ZIP)" : item.name,
                items: [],
                isLoading: true,
                selectedURI: nil,
                width: 236
            )
            columns.append(nextCol)
            let nextIdx = colIdx + 1
            let listOptions = options.listOptions

            loadTasks[containerURI]?.cancel()
            loadTasks[containerURI] = Task { [weak self] in
                do {
                    let fetched = try await router.listAllItems(at: containerURI, options: listOptions)
                    if Task.isCancelled { return }
                    await MainActor.run { [weak self] in
                        guard let self, self.columns.indices.contains(nextIdx),
                              self.columns[nextIdx].id == containerURI else { return }
                        self.columns[nextIdx].items = fetched
                        self.columns[nextIdx].isLoading = false
                        self.loadTasks.removeValue(forKey: containerURI)
                    }
                } catch {
                    if Task.isCancelled { return }
                    await MainActor.run { [weak self] in
                        guard let self, self.columns.indices.contains(nextIdx),
                              self.columns[nextIdx].id == containerURI else { return }
                        self.columns[nextIdx].items = []
                        self.columns[nextIdx].isLoading = false
                        self.loadTasks.removeValue(forKey: containerURI)
                    }
                }
            }
        } else {
            previewItem = item
            loadPreviewThumbnail(for: item)
        }
    }

    func autoFitWidth(forColumn colIdx: Int, density: DensityMode) {
        guard columns.indices.contains(colIdx) else { return }
        let font = FolioTypography.nsItemFont(density, medium: true)
        var maxTextW: CGFloat = 120
        for item in columns[colIdx].items.prefix(300) {
            let w = (item.name as NSString).size(withAttributes: [.font: font]).width
            if w > maxTextW { maxTextW = w }
        }
        columns[colIdx].width = min(max(maxTextW + 78, 172), 440)
    }

    private func loadPreviewThumbnail(for item: FileItem) {
        previewToken?.cancel()
        previewThumbnail = FolioIcons.nsIcon(for: item, size: 120)
        previewIsRich = false
        let expectedURI = item.uri
        previewToken = ThumbnailCache.shared.requestThumbnail(for: item, pointSize: 160) { [weak self] img, isRich in
            guard let self, self.previewItem?.uri == expectedURI else { return }
            self.previewThumbnail = img
            self.previewIsRich = isRich
        }
    }

    private func cancelAllLoads() {
        for task in loadTasks.values { task.cancel() }
        loadTasks.removeAll()
        previewToken?.cancel()
        previewToken = nil
        clearLocatePulse()
    }
}

// MARK: - SwiftUI Public View

/// Multi-column horizontal cascading Miller Columns browser view.
/// Supports rounded-capsule selection, resizable column widths (plus double-click auto-fit),
/// smooth auto-scrolling to newly opened columns, archive直读 preview columns, ghost cut state,
/// drag & drop, inline rename, Quick Look, and native AppKit right-click context menus.
public struct MillerColumnsView: View {
    public let directoryURI: FileURI
    public let items: [FileItem]
    @Binding public var selectedURIs: Set<FileURI>
    public let cutURIs: Set<FileURI>
    public let isPaneActive: Bool
    public let options: BrowserDisplayOptions
    public let command: BrowserViewCommand?
    public let router: VFSRouter
    public weak var delegate: (any BrowserActionDelegate)?

    @State private var store = MillerColumnsStore()
    @State private var scrollTargetID: String = ""
    @FocusState private var isBrowserFocused: Bool

    public init(
        directoryURI: FileURI,
        items: [FileItem],
        selectedURIs: Binding<Set<FileURI>>,
        cutURIs: Set<FileURI> = [],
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
        self.isPaneActive = isPaneActive
        self.options = options
        self.command = command
        self.router = router
        self.delegate = delegate
    }

    public var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 0) {
                    ForEach(Array(store.columns.enumerated()), id: \.element.id) { colIdx, column in
                        MillerColumnPane(
                            columnIndex: colIdx,
                            column: column,
                            selectedURIs: selectedURIs,
                            cutURIs: cutURIs,
                            isPaneActive: isPaneActive,
                            isActiveColumn: colIdx == store.activeColumnIndex,
                            options: options,
                            editingURI: $store.editingURI,
                            editingText: $store.editingText,
                            dropTargetURI: $store.dropTargetURI,
                            locateScrollTargetURI: colIdx == 0 ? store.locateScrollTargetURI : nil,
                            locateScrollRequestID: colIdx == 0 ? store.locateScrollRequestID : nil,
                            pulsingLocateURI: colIdx == 0 ? store.pulsingLocateURI : nil,
                            locatePulseEpoch: colIdx == 0 ? store.locatePulseEpoch : 0,
                            onSelect: { item, extendMulti in
                                handleRowClick(item: item, inColumn: colIdx, extendMulti: extendMulti)
                            },
                            onDoubleClick: { item in
                                handleRowDoubleClick(item: item)
                            },
                            onCommitRename: { item, newName in
                                let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                                store.editingURI = nil
                                if !trimmed.isEmpty && trimmed != item.name {
                                    delegate?.browserRename(item: item, to: trimmed)
                                }
                            },
                            onContextMenu: { clickedItem in
                                buildMenu(for: clickedItem, in: column)
                            },
                            onDropURIs: { sourceURIs, destURI, isCopy in
                                delegate?.browserHandleDrop(sourceURIs: sourceURIs, into: destURI, isCopy: isCopy)
                            }
                        )
                        .frame(width: column.width)
                        .id("col-\(column.id.rawValue)")

                        MillerColumnResizeHandle(
                            onResizeDelta: { delta in
                                guard store.columns.indices.contains(colIdx) else { return }
                                let next = store.columns[colIdx].width + delta
                                store.columns[colIdx].width = min(max(next, 156), 460)
                            },
                            onDoubleClickAutoFit: {
                                store.autoFitWidth(forColumn: colIdx, density: options.density)
                            }
                        )
                    }

                    // Trailing preview card column when a non-folder file is selected
                    if let previewItem = store.previewItem {
                        MillerFilePreviewColumn(
                            item: previewItem,
                            thumbnail: store.previewThumbnail,
                            isRichThumbnail: store.previewIsRich,
                            density: options.density,
                            onQuickLook: {
                                delegate?.browserQuickLook(items: [previewItem])
                            },
                            onCopyPath: {
                                delegate?.browserCopyAbsolutePath(items: [previewItem], shellEscaped: false)
                            },
                            onOpen: {
                                delegate?.browserOpen(item: previewItem)
                            }
                        )
                        .frame(minWidth: 220, maxWidth: 280)
                        .id("preview-tail")
                    } else if store.columns.count == 1 {
                        VStack(spacing: 6) {
                            Image(systemName: "rectangle.split.3x1")
                                .font(.system(size: 24, weight: .light))
                                .foregroundStyle(FolioColors.textTertiary)
                            Text("选择文件夹或压缩包以展开下一级分栏")
                                .font(.system(size: 12))
                                .foregroundStyle(FolioColors.textTertiary)
                        }
                        .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity)
                        .padding(16)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .topLeading)
            }
            .folioDisableScrollEdgeEffect()
            .background(FolioColors.canvas)
            .onChange(of: store.columns.count) { oldCount, newCount in
                if newCount > oldCount, let last = store.columns.last {
                    withAnimation(FolioMotion.snappySpring) {
                        scrollProxy.scrollTo("col-\(last.id.rawValue)", anchor: .trailing)
                    }
                }
            }
            .onChange(of: store.previewItem?.uri) { oldVal, newVal in
                if oldVal == nil && newVal != nil {
                    withAnimation(FolioMotion.snappySpring) {
                        scrollProxy.scrollTo("preview-tail", anchor: .trailing)
                    }
                }
            }
            .onChange(of: store.locateScrollRequestID) { _, newRequest in
                if newRequest != nil, let firstCol = store.columns.first {
                    withAnimation(FolioMotion.snappySpring) {
                        scrollProxy.scrollTo("col-\(firstCol.id.rawValue)", anchor: .leading)
                    }
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isBrowserFocused)
        .onAppear {
            store.syncRoot(
                directoryURI: directoryURI,
                items: items,
                selectedURIs: selectedURIs,
                options: options,
                router: router
            )
            processCommand(command)
        }
        .onChange(of: directoryURI) { _, _ in
            store.syncRoot(
                directoryURI: directoryURI,
                items: items,
                selectedURIs: selectedURIs,
                options: options,
                router: router
            )
        }
        .onChange(of: items) { _, _ in
            store.syncRoot(
                directoryURI: directoryURI,
                items: items,
                selectedURIs: selectedURIs,
                options: options,
                router: router
            )
        }
        .onChange(of: command) { _, newCommand in
            processCommand(newCommand)
        }
        .onKeyPress(.space) {
            guard store.editingURI == nil else { return .ignored }
            let current = currentSelectedItems()
            if !current.isEmpty {
                delegate?.browserQuickLook(items: current)
                return .handled
            }
            return .ignored
        }
        .onKeyPress(.downArrow) {
            guard store.editingURI == nil else { return .ignored }
            stepVertical(delta: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard store.editingURI == nil else { return .ignored }
            stepVertical(delta: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard store.editingURI == nil else { return .ignored }
            stepHorizontal(delta: 1)
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard store.editingURI == nil else { return .ignored }
            stepHorizontal(delta: -1)
            return .handled
        }
        .onKeyPress(.return) {
            guard store.editingURI == nil else { return .ignored }
            let current = currentSelectedItems()
            guard let first = current.first else { return .ignored }
            if options.enterOpensItem {
                delegate?.browserOpen(item: first)
            } else {
                store.startInlineRename(for: first.uri)
            }
            return .handled
        }
    }

    // MARK: - Selection, Navigation & Menu Wiring

    private func processCommand(_ incoming: BrowserViewCommand?) {
        guard let incoming else { return }
        store.syncRoot(
            directoryURI: directoryURI,
            items: items,
            selectedURIs: selectedURIs,
            options: options,
            router: router
        )
        store.handleCommand(incoming, options: options, router: router) { locatedItem in
            if selectedURIs != [locatedItem.uri] {
                selectedURIs = [locatedItem.uri]
            }
            delegate?.browserDidSelect(items: [locatedItem])
            QuickLookController.shared.updateSelectionIfVisible(items: [locatedItem], router: router)
            DispatchQueue.main.async {
                guard isPaneActive,
                      store.editingURI == nil,
                      let window = NSApp.keyWindow,
                      window.isKeyWindow,
                      window.sheetParent == nil,
                      window.attachedSheet == nil,
                      !(window.firstResponder is NSTextView),
                      !(window.firstResponder is NSTextField) else { return }
                isBrowserFocused = true
            }
        }
    }

    private func handleRowClick(item: FileItem, inColumn colIdx: Int, extendMulti: Bool) {
        delegate?.browserDidFocusPane()
        isBrowserFocused = true
        if extendMulti {
            var next = selectedURIs
            if next.contains(item.uri) {
                next.remove(item.uri)
            } else {
                next.insert(item.uri)
            }
            selectedURIs = next
            let resolved = currentSelectedItems()
            delegate?.browserDidSelect(items: resolved)
            QuickLookController.shared.updateSelectionIfVisible(items: resolved, router: router)
        } else {
            selectedURIs = [item.uri]
            store.select(item: item, inColumn: colIdx, options: options, router: router)
            delegate?.browserDidSelect(items: [item])
            QuickLookController.shared.updateSelectionIfVisible(items: [item], router: router)
        }
    }

    private func handleRowDoubleClick(item: FileItem) {
        delegate?.browserDidFocusPane()
        let mods = NSEvent.modifierFlags
        if mods.contains([.command, .option]), let uri = BrowserFormatters.browsableTargetURI(for: item) {
            delegate?.browserOpenInOtherPane(uri: uri)
        } else if mods.contains(.command), let uri = BrowserFormatters.browsableTargetURI(for: item) {
            delegate?.browserOpenInNewTab(uri: uri)
        } else {
            delegate?.browserOpen(item: item)
        }
    }

    private func currentSelectedItems() -> [FileItem] {
        var found: [FileItem] = []
        var seen: Set<FileURI> = []
        for col in store.columns {
            for item in col.items where selectedURIs.contains(item.uri) {
                if seen.insert(item.uri).inserted {
                    found.append(item)
                }
            }
        }
        return found
    }

    private func buildMenu(for clickedItem: FileItem?, in column: MillerColumnsStore.Column) -> NSMenu {
        delegate?.browserDidFocusPane()
        if let clickedItem, !selectedURIs.contains(clickedItem.uri) {
            selectedURIs = [clickedItem.uri]
            delegate?.browserDidSelect(items: [clickedItem])
        }
        let ctx = BrowserContextMenuContext(
            currentDirectoryURI: column.id,
            selectedItems: currentSelectedItems(),
            clickedItem: clickedItem
        )
        return BrowserContextMenuBuilder.buildMenu(
            context: ctx,
            delegate: delegate,
            onRequestInlineRename: { uri in
                store.startInlineRename(for: uri)
            }
        )
    }

    private func stepVertical(delta: Int) {
        let colIdx = store.activeColumnIndex
        guard store.columns.indices.contains(colIdx) else { return }
        let colItems = store.columns[colIdx].items
        guard !colItems.isEmpty else { return }
        let curIdx = colItems.firstIndex(where: { $0.uri == store.columns[colIdx].selectedURI }) ?? -1
        let nextIdx = min(max(curIdx + delta, 0), colItems.count - 1)
        handleRowClick(item: colItems[nextIdx], inColumn: colIdx, extendMulti: false)
    }

    private func stepHorizontal(delta: Int) {
        let nextColIdx = store.activeColumnIndex + delta
        guard store.columns.indices.contains(nextColIdx) else { return }
        store.activeColumnIndex = nextColIdx
        let col = store.columns[nextColIdx]
        if let target = col.items.first(where: { $0.uri == col.selectedURI }) ?? col.items.first {
            handleRowClick(item: target, inColumn: nextColIdx, extendMulti: false)
        }
    }
}

// MARK: - Single Miller Column Pane

private struct MillerColumnPane: View {
    let columnIndex: Int
    let column: MillerColumnsStore.Column
    let selectedURIs: Set<FileURI>
    let cutURIs: Set<FileURI>
    let isPaneActive: Bool
    let isActiveColumn: Bool
    let options: BrowserDisplayOptions
    @Binding var editingURI: FileURI?
    @Binding var editingText: String
    @Binding var dropTargetURI: FileURI?
    let locateScrollTargetURI: FileURI?
    let locateScrollRequestID: UUID?
    let pulsingLocateURI: FileURI?
    let locatePulseEpoch: Int

    let onSelect: (FileItem, Bool) -> Void
    let onDoubleClick: (FileItem) -> Void
    let onCommitRename: (FileItem, String) -> Void
    let onContextMenu: (FileItem?) -> NSMenu
    let onDropURIs: ([FileURI], FileURI, Bool) -> Void

    @State private var lastConsumedScrollRequestID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            if columnIndex > 0 {
                HStack(spacing: 4) {
                    Text(column.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FolioColors.textTertiary)
                        .lineLimit(1)
                    Spacer()
                    if !column.isLoading {
                        Text("\(column.items.count)")
                            .font(FolioTypography.badge)
                            .foregroundStyle(FolioColors.textTertiary)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 25)
                .background(FolioColors.canvas)
                Rectangle()
                    .fill(FolioColors.borderSubtle)
                    .frame(height: 0.5)
            }

            if column.isLoading {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在加载…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if column.items.isEmpty {
                VStack(spacing: 6) {
                    Text("空文件夹")
                        .font(.system(size: 12))
                        .foregroundStyle(FolioColors.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(NativeRightClickHost { onContextMenu(nil) })
            } else {
                ScrollViewReader { rowScrollProxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 1) {
                            ForEach(column.items) { item in
                                let isRowSelected = selectedURIs.contains(item.uri) || column.selectedURI == item.uri
                                let isInTrail = !selectedURIs.contains(item.uri) && column.selectedURI == item.uri
                                MillerRowView(
                                    item: item,
                                    columnWidth: column.width,
                                    isSelected: isRowSelected,
                                    isTrailHighlight: isInTrail,
                                    isPaneActive: isPaneActive && (isActiveColumn || !isInTrail),
                                    isCut: cutURIs.contains(item.uri),
                                    isDropTarget: dropTargetURI == item.uri,
                                    isLocatePulsing: pulsingLocateURI == item.uri,
                                    locatePulseEpoch: locatePulseEpoch,
                                    isEditing: editingURI == item.uri,
                                    editingText: $editingText,
                                    options: options,
                                    onSingleClick: { extend in onSelect(item, extend) },
                                    onDoubleClick: { onDoubleClick(item) },
                                    onCommitRename: { newName in onCommitRename(item, newName) },
                                    onCancelRename: { editingURI = nil },
                                    onContextMenu: { onContextMenu(item) }
                                )
                                .id(item.uri)
                                .onDrag {
                                    let provider = NSItemProvider()
                                    provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
                                        completion(Data(item.uri.rawValue.utf8), nil)
                                        return nil
                                    }
                                    if let localURL = item.uri.localFileURL {
                                        provider.registerObject(localURL as NSURL, visibility: .all)
                                    }
                                    return provider
                                }
                                .onDrop(of: [.fileURL, .utf8PlainText], isTargeted: Binding(
                                    get: { dropTargetURI == item.uri },
                                    set: { targeted in
                                        if item.isDirectory {
                                            dropTargetURI = targeted ? item.uri : (dropTargetURI == item.uri ? nil : dropTargetURI)
                                        }
                                    }
                                )) { providers in
                                    let dest = item.isDirectory ? item.uri : column.id
                                    return handleSwiftUIDrop(providers: providers, destination: dest)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        .padding(.horizontal, options.density.metrics.rowHorizontalInset)
                    }
                    .folioDisableScrollEdgeEffect()
                    .background(NativeRightClickHost { onContextMenu(nil) })
                    .onAppear {
                        scrollToLocatedItemIfNeeded(using: rowScrollProxy)
                    }
                    .onChange(of: locateScrollRequestID) { _, _ in
                        scrollToLocatedItemIfNeeded(using: rowScrollProxy)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
        .onDrop(of: [.fileURL, .utf8PlainText], isTargeted: nil) { providers in
            handleSwiftUIDrop(providers: providers, destination: column.id)
        }
    }

    private func scrollToLocatedItemIfNeeded(using proxy: ScrollViewProxy) {
        guard let requestID = locateScrollRequestID,
              requestID != lastConsumedScrollRequestID,
              let targetURI = locateScrollTargetURI,
              column.items.contains(where: { $0.uri == targetURI }) else { return }
        lastConsumedScrollRequestID = requestID
        withAnimation(FolioMotion.snappySpring) {
            proxy.scrollTo(targetURI, anchor: .center)
        }
        DispatchQueue.main.async {
            withAnimation(FolioMotion.snappySpring) {
                proxy.scrollTo(targetURI, anchor: .center)
            }
        }
    }

    private func handleSwiftUIDrop(providers: [NSItemProvider], destination: FileURI) -> Bool {
        guard !providers.isEmpty else { return false }
        let isCopy = NSEvent.modifierFlags.contains(.option)
        Task { @MainActor in
            var uris: [FileURI] = []
            for provider in providers {
                if let url = await loadFileURL(from: provider) {
                    uris.append(FileURI.fileURL(url))
                } else if let raw = await loadRawURI(from: provider), let parsed = FileURI(raw) {
                    uris.append(parsed)
                }
            }
            guard BrowserFormatters.isValidDrop(sourceURIs: uris, into: destination, isCopy: isCopy) else { return }
            onDropURIs(uris, destination, isCopy)
        }
        return true
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.canLoadObject(ofClass: URL.self) else { return nil }
        return await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    private func loadRawURI(from provider: NSItemProvider) async -> String? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier) else { return nil }
        return await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, _ in
                let str = data.flatMap { String(data: $0, encoding: .utf8) }
                continuation.resume(returning: str)
            }
        }
    }
}

// MARK: - Single Miller Column Row

private struct MillerRowView: View {
    let item: FileItem
    let columnWidth: CGFloat
    let isSelected: Bool
    let isTrailHighlight: Bool
    let isPaneActive: Bool
    let isCut: Bool
    let isDropTarget: Bool
    let isLocatePulsing: Bool
    let locatePulseEpoch: Int
    let isEditing: Bool
    @Binding var editingText: String
    let options: BrowserDisplayOptions

    let onSingleClick: (Bool) -> Void
    let onDoubleClick: () -> Void
    let onCommitRename: (String) -> Void
    let onCancelRename: () -> Void
    let onContextMenu: () -> NSMenu

    @State private var isHovered = false

    private var metrics: DensityMetrics { options.density.metrics }
    private var rowCornerRadius: CGFloat { min(max(metrics.rowCornerRadius + 1, 7), 8) }
    private var isSolidActiveSelected: Bool { isSelected && isPaneActive && !isTrailHighlight }
    private var availableRenameMaxWidth: CGFloat {
        let outerHorizontalInsets = metrics.rowHorizontalInset * 2 + 16
        let iconAndSpacing = metrics.listIconSize + 6
        return max(InlineRenameSizing.defaultMinWidth, columnWidth - outerHorizontalInsets - iconAndSpacing - 4)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: FolioIcons.nsIcon(for: item, size: metrics.listIconSize))
                .resizable()
                .interpolation(.high)
                .frame(width: metrics.listIconSize, height: metrics.listIconSize)

            if isEditing {
                FolioInlineRenameSwiftUIField(
                    text: $editingText,
                    selectionLength: (item.baseName as NSString).length,
                    font: FolioTypography.nsItemFont(options.density, medium: item.isDirectory),
                    density: options.density,
                    maxWidth: availableRenameMaxWidth,
                    onCommit: onCommitRename,
                    onCancel: onCancelRename
                )
            } else {
                filenameText
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: isEditing ? 0 : 4)

            if !isEditing {
                if item.iCloudStatus != .notApplicable && item.iCloudStatus != .current {
                    FolioICloudBadge(status: item.iCloudStatus)
                        .foregroundStyle(isSolidActiveSelected ? Color.white : FolioColors.textSecondary)
                }

                if options.showColorTags && !item.tags.isEmpty {
                    FolioTagDotsView(tags: item.tags, size: 6.5)
                }

                if options.showGitStatus, let git = item.gitStatus, git != .clean {
                    FolioGitBadge(status: git)
                }

                if item.isDirectory || item.isArchive {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(
                            isSolidActiveSelected
                                ? Color.white
                                : (isHovered || isSelected ? FolioColors.textSecondary : FolioColors.textTertiary)
                        )
                        .offset(x: isHovered ? 1 : 0)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: metrics.rowHeight)
        .contentShape(RoundedRectangle(cornerRadius: rowCornerRadius, style: .continuous))
        .background(rowBackground)
        .overlay(rowBorder)
        .overlay {
            if isLocatePulsing {
                MillerLocatePulseOverlay(cornerRadius: rowCornerRadius, triggerEpoch: locatePulseEpoch)
            }
        }
        .opacity(isCut ? 0.48 : 1.0)
        .animation(FolioMotion.microSpring, value: isHovered)
        .animation(FolioMotion.snappySpring, value: isSelected)
        .onHover { isHovered = $0 }
        .onTapGesture(count: 2) {
            if !isEditing {
                onDoubleClick()
            }
        }
        .onTapGesture(count: 1) {
            if !isEditing {
                let extend = NSEvent.modifierFlags.contains(.command)
                onSingleClick(extend)
            }
        }
        .overlay(NativeRightClickHost { onContextMenu() })
    }

    @ViewBuilder
    private var filenameText: some View {
        let ext = item.fileExtension
        if isSolidActiveSelected {
            if options.dimFileExtension && !ext.isEmpty && !item.isDirectory {
                (
                    Text(item.baseName)
                        .foregroundColor(.white)
                    +
                    Text(".\(ext)")
                        .foregroundColor(.white.opacity(0.82))
                )
                .font(.system(size: metrics.itemFontSize, weight: .semibold))
            } else {
                Text(item.name)
                    .font(.system(size: metrics.itemFontSize, weight: .semibold))
                    .foregroundStyle(.white)
            }
        } else if options.dimFileExtension && !ext.isEmpty && !item.isDirectory {
            (
                Text(item.baseName)
                    .foregroundColor(item.isHidden ? FolioColors.textTertiary : FolioColors.textPrimary)
                +
                Text(".\(ext)")
                    .foregroundColor(FolioColors.textTertiary)
            )
            .font(FolioTypography.itemName(options.density))
        } else {
            Text(item.name)
                .font(item.isDirectory ? FolioTypography.itemNameMedium(options.density) : FolioTypography.itemName(options.density))
                .foregroundStyle(item.isHidden ? FolioColors.textTertiary : FolioColors.textPrimary)
        }
    }

    @ViewBuilder
    private var rowBackground: some View {
        let shape = RoundedRectangle(cornerRadius: rowCornerRadius, style: .continuous)
        if isDropTarget {
            shape.fill(FolioColors.accentSoft)
        } else if isSolidActiveSelected {
            shape
                .fill(FolioColors.selectedSolid)
                .overlay(
                    shape.fill(
                        LinearGradient(
                            colors: [FolioColors.selectedSolidTopHighlight, Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                )
                .shadow(color: FolioColors.selectedSolid.opacity(0.28), radius: 4, y: 1.5)
        } else if isSelected {
            shape.fill(FolioColors.selectedInactive)
        } else if isHovered {
            shape.fill(FolioColors.hover)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var rowBorder: some View {
        let shape = RoundedRectangle(cornerRadius: rowCornerRadius, style: .continuous)
        if isDropTarget {
            shape.strokeBorder(FolioColors.accent, lineWidth: 1.5)
        } else if isCut {
            shape.strokeBorder(
                FolioColors.accent.opacity(0.72),
                style: StrokeStyle(lineWidth: 1.0, dash: [4, 3])
            )
        } else if isSolidActiveSelected {
            shape
                .strokeBorder(FolioColors.selectedSolidBorder, lineWidth: 0.75)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(FolioColors.selectedSolidTopHighlight)
                        .frame(height: 0.5)
                        .padding(.horizontal, 6)
                        .padding(.top, 0.5)
                }
        } else if isSelected {
            shape.strokeBorder(FolioColors.borderStrong, lineWidth: 0.75)
        } else {
            EmptyView()
        }
    }
}

private struct MillerLocatePulseOverlay: View {
    let cornerRadius: CGFloat
    let triggerEpoch: Int

    @State private var pulseIntensity: CGFloat = 0

    var body: some View {
        let innerShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let outerShape = RoundedRectangle(cornerRadius: cornerRadius + 1.5, style: .continuous)
        ZStack {
            innerShape
                .fill(Color.white.opacity(0.24 * pulseIntensity))
            innerShape
                .strokeBorder(Color.white.opacity(0.72 * pulseIntensity), lineWidth: 1.25)
            outerShape
                .stroke(FolioColors.accent.opacity(0.90 * pulseIntensity), lineWidth: 2.0)
                .padding(-1.5)
                .shadow(color: FolioColors.accent.opacity(0.60 * pulseIntensity), radius: 6, y: 0)
        }
        .allowsHitTesting(false)
        .task(id: triggerEpoch) {
            pulseIntensity = 0
            withAnimation(.easeOut(duration: 0.16)) {
                pulseIntensity = 1.0
            }
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.24)) {
                pulseIntensity = 0.28
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.20)) {
                pulseIntensity = 0.85
            }
            try? await Task.sleep(for: .milliseconds(230))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.45)) {
                pulseIntensity = 0.0
            }
        }
    }
}

// MARK: - Resizable Column Divider Handle

private struct MillerColumnResizeHandle: View {
    let onResizeDelta: (CGFloat) -> Void
    let onDoubleClickAutoFit: () -> Void

    @State private var isHovering = false
    @State private var lastDragX: CGFloat = 0

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isHovering ? FolioColors.accent.opacity(0.62) : FolioColors.borderSubtle)
                .frame(width: isHovering ? 2 : 0.5)
                .animation(FolioMotion.microSpring, value: isHovering)
        }
        .frame(width: 6)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        .onTapGesture(count: 2) {
            onDoubleClickAutoFit()
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let delta = value.location.x - (lastDragX == 0 ? value.startLocation.x : lastDragX)
                    lastDragX = value.location.x
                    onResizeDelta(delta)
                }
                .onEnded { _ in
                    lastDragX = 0
                }
        )
    }
}

// MARK: - Trailing File Preview Column

private struct MillerFilePreviewColumn: View {
    let item: FileItem
    let thumbnail: NSImage?
    let isRichThumbnail: Bool
    let density: DensityMode
    let onQuickLook: () -> Void
    let onCopyPath: () -> Void
    let onOpen: () -> Void

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 12) {
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 170, maxHeight: 150)
                            .clipShape(RoundedRectangle(cornerRadius: isRichThumbnail ? 9 : 0, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(isRichThumbnail ? FolioColors.borderStrong : Color.clear, lineWidth: 0.5)
                            )
                            .shadow(
                                color: .black.opacity(isRichThumbnail ? 0.16 : 0.06),
                                radius: isRichThumbnail ? 10 : 4,
                                y: isRichThumbnail ? 3 : 1
                            )
                    } else {
                        Image(systemName: FolioIcons.symbolName(for: item))
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(FolioIcons.symbolColor(for: item))
                            .frame(height: 110)
                    }
                }
                .padding(.top, 18)

                VStack(spacing: 4) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(FolioColors.textPrimary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)

                    Text("\(item.typeDescription) · \(item.formattedSize)")
                        .font(FolioTypography.metadata(density))
                        .foregroundStyle(FolioColors.textSecondary)

                    if let mod = item.modifiedAt {
                        Text("修改于 \(BrowserFormatters.formatModifiedDate(mod))")
                            .font(FolioTypography.metadata(density))
                            .foregroundStyle(FolioColors.textTertiary)
                    }
                }

                if !item.tags.isEmpty {
                    FolioTagDotsView(tags: item.tags, size: 8)
                }

                HStack(spacing: 8) {
                    Button("快速查看") { onQuickLook() }
                        .buttonStyle(ToolbarIconButtonStyle(isActive: true, horizontalPadding: 10, verticalPadding: 5))
                    Button("复制路径") { onCopyPath() }
                        .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 10, verticalPadding: 5))
                }
                .padding(.top, 4)

                Button("打开") { onOpen() }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: false, horizontalPadding: 12, verticalPadding: 4))
                    .foregroundStyle(FolioColors.accent)
            }
            .padding(14)
            .frame(maxWidth: .infinity)
        }
        .folioDisableScrollEdgeEffect()
        .background(FolioColors.canvas)
    }
}

private extension View {
    @ViewBuilder
    func folioDisableScrollEdgeEffect() -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .all)
        } else {
            self
        }
    }
}

// MARK: - AppKit Right-Click Bridge for Native NSMenu inside SwiftUI Rows

private struct NativeRightClickHost: NSViewRepresentable {
    let menuProvider: @MainActor () -> NSMenu

    func makeNSView(context: Context) -> RightClickCatcherView {
        let view = RightClickCatcherView()
        view.wantsLayer = true
        view.menuProvider = menuProvider
        return view
    }

    func updateNSView(_ nsView: RightClickCatcherView, context: Context) {
        nsView.menuProvider = menuProvider
    }
}

@MainActor
private final class RightClickCatcherView: NSView {
    var menuProvider: (@MainActor () -> NSMenu)?

    /// Pass left clicks and drags straight through to SwiftUI views underneath; only intercept right-clicks!
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent else { return nil }
        if event.type == .rightMouseDown
            || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            return super.hitTest(point)
        }
        return nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?()
    }
}

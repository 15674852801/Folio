import SwiftUI
import AppKit
import QuartzCore
@preconcurrency import QuickLookUI
import FolioCore
import FolioDesignSystem

// MARK: - SwiftUI Public View

/// Windows-style Hierarchical Tree-List View backed by AppKit `NSOutlineView` and `TreeGuideRowView`.
/// Supports multi-level async recursive folder expansion, crisp 1px tree guide lines,
/// Windows Details columns (名称 | 修改日期 | 类型 | 大小), optional collapsible group headers,
/// Expand All / Collapse All, rounded-capsule selection, ghost cut state, inline rename,
/// multi-selection, drag & drop, and Quick Look integration.
public struct HierarchicalListView: View {
    public let directoryURI: FileURI
    public let items: [FileItem]
    @Binding public var selectedURIs: Set<FileURI>
    public let cutURIs: Set<FileURI>
    public let isPaneActive: Bool
    public let isDualPane: Bool
    public let options: BrowserDisplayOptions
    public let command: BrowserViewCommand?
    public let router: VFSRouter
    public weak var delegate: (any BrowserActionDelegate)?

    @State private var localCommand: BrowserViewCommand?

    public init(
        directoryURI: FileURI,
        items: [FileItem],
        selectedURIs: Binding<Set<FileURI>>,
        cutURIs: Set<FileURI> = [],
        isPaneActive: Bool = true,
        isDualPane: Bool = false,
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
        self.isDualPane = isDualPane
        self.options = options
        self.command = command
        self.router = router
        self.delegate = delegate
    }

    private var effectiveCommand: BrowserViewCommand? {
        localCommand ?? command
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
        VStack(spacing: 0) {
            if options.showHierarchyToolbar {
                hierarchyToolbar
                Divider().overlay(FolioColors.borderSubtle)
            }

            ZStack {
                HierarchicalOutlineRepresentable(
                    directoryURI: directoryURI,
                    items: items,
                    selectedURIs: $selectedURIs,
                    cutURIs: cutURIs,
                    isPaneActive: isPaneActive,
                    isDualPane: isDualPane,
                    options: options,
                    command: effectiveCommand,
                    router: router,
                    delegate: delegate
                )

                if items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "folder")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(FolioColors.textTertiary)
                        Text("此文件夹为空")
                            .font(FolioTypography.itemName(options.density))
                            .foregroundStyle(FolioColors.textTertiary)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
        .background(FolioColors.canvas)
        .onChange(of: command) { _, newValue in
            if newValue != nil {
                localCommand = nil
            }
        }
    }

    private var hierarchyToolbar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Button {
                    localCommand = BrowserViewCommand(.expandAll)
                } label: {
                    Label("全部展开", systemImage: "chevron.down.2")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(ToolbarIconButtonStyle(horizontalPadding: 7, verticalPadding: 3))

                Button {
                    localCommand = BrowserViewCommand(.collapseAll)
                } label: {
                    Label("全部折叠", systemImage: "chevron.up.2")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(ToolbarIconButtonStyle(horizontalPadding: 7, verticalPadding: 3))
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Button {
                    delegate?.browserToggleTreeGuides()
                } label: {
                    Label("引导线", systemImage: "list.bullet.indent")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: options.showTreeGuides, horizontalPadding: 8, verticalPadding: 3))

                Button {
                    delegate?.browserToggleGroupByKind()
                } label: {
                    Label("分组", systemImage: "rectangle.3.group")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: options.groupByKind, horizontalPadding: 8, verticalPadding: 3))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(FolioColors.canvas)
    }
}

// MARK: - NSOutlineView Representable

private struct HierarchicalOutlineRepresentable: NSViewRepresentable {
    let directoryURI: FileURI
    let items: [FileItem]
    @Binding var selectedURIs: Set<FileURI>
    let cutURIs: Set<FileURI>
    let isPaneActive: Bool
    let isDualPane: Bool
    let options: BrowserDisplayOptions
    let command: BrowserViewCommand?
    let router: VFSRouter
    weak var delegate: (any BrowserActionDelegate)?

    func makeCoordinator() -> HierarchicalListCoordinator {
        HierarchicalListCoordinator(selectedURIs: $selectedURIs, router: router)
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
        scrollView.automaticallyAdjustsContentInsets = true
        scrollView.contentInsets = NSEdgeInsets()
        scrollView.scrollerInsets = NSEdgeInsets()

        let outlineView = FolioOutlineView()
        outlineView.wantsLayer = true
        outlineView.style = .plain
        outlineView.backgroundColor = .clear
        outlineView.gridStyleMask = []
        outlineView.intercellSpacing = NSSize(width: 0, height: 1)
        outlineView.rowSizeStyle = .custom
        outlineView.allowsMultipleSelection = true
        outlineView.allowsEmptySelection = true
        outlineView.allowsColumnReordering = false
        outlineView.allowsColumnResizing = true
        outlineView.allowsColumnSelection = false
        outlineView.usesAlternatingRowBackgroundColors = false
        outlineView.floatsGroupRows = false
        outlineView.indentationPerLevel = 0
        outlineView.indentationMarkerFollowsCell = false
        outlineView.selectionHighlightStyle = .regular
        outlineView.focusRingType = .none
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        // Windows Details columns: 名称 | 修改日期 | 类型 | 大小
        let nameCol = NSTableColumn(identifier: HierarchicalColumnID.name)
        nameCol.title = "名称"
        nameCol.minWidth = 120
        nameCol.width = 240
        nameCol.resizingMask = [.autoresizingMask, .userResizingMask]
        nameCol.sortDescriptorPrototype = NSSortDescriptor(key: SortField.name.rawValue, ascending: true)

        let modifiedCol = NSTableColumn(identifier: HierarchicalColumnID.modified)
        modifiedCol.title = "修改日期"
        modifiedCol.minWidth = 92
        modifiedCol.width = 132
        modifiedCol.resizingMask = .userResizingMask
        modifiedCol.sortDescriptorPrototype = NSSortDescriptor(key: SortField.modifiedDate.rawValue, ascending: false)

        let kindCol = NSTableColumn(identifier: HierarchicalColumnID.kind)
        kindCol.title = "类型"
        kindCol.minWidth = 68
        kindCol.width = 96
        kindCol.resizingMask = .userResizingMask
        kindCol.sortDescriptorPrototype = NSSortDescriptor(key: SortField.kind.rawValue, ascending: true)

        let sizeCol = NSTableColumn(identifier: HierarchicalColumnID.size)
        sizeCol.title = "大小"
        sizeCol.minWidth = 68
        sizeCol.width = 90
        sizeCol.resizingMask = .userResizingMask
        sizeCol.headerCell.alignment = .right
        sizeCol.sortDescriptorPrototype = NSSortDescriptor(key: SortField.size.rawValue, ascending: false)

        outlineView.addTableColumn(nameCol)
        outlineView.addTableColumn(modifiedCol)
        outlineView.addTableColumn(kindCol)
        outlineView.addTableColumn(sizeCol)
        outlineView.outlineTableColumn = nameCol

        // Replace default gray macOS NSTableHeaderView with Folio's minimal translucent 26pt header
        for col in outlineView.tableColumns {
            let cell = FolioTableHeaderCell(textCell: col.title)
            cell.alignment = col.headerCell.alignment
            col.headerCell = cell
        }
        let customHeader = FolioTableHeaderView(frame: NSRect(x: 0, y: 0, width: 400, height: 26))
        customHeader.wantsLayer = true
        outlineView.headerView = customHeader
        let cornerView = FolioTableCornerView()
        cornerView.wantsLayer = true
        outlineView.cornerView = cornerView

        outlineView.registerForDraggedTypes([.folioFileURI, .fileURL])
        outlineView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outlineView.setDraggingSourceOperationMask([.copy], forLocal: false)

        let coordinator = context.coordinator
        coordinator.attach(outlineView: outlineView)

        outlineView.dataSource = coordinator
        outlineView.delegate = coordinator
        outlineView.target = coordinator
        outlineView.doubleAction = #selector(HierarchicalListCoordinator.handleDoubleClick(_:))
        outlineView.actionHandler = coordinator

        scrollView.documentView = outlineView

        coordinator.update(
            directoryURI: directoryURI,
            items: items,
            selectedURIs: selectedURIs,
            selectedURIsBinding: $selectedURIs,
            cutURIs: cutURIs,
            isPaneActive: isPaneActive,
            isDualPane: isDualPane,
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
            isPaneActive: isPaneActive,
            isDualPane: isDualPane,
            options: options,
            command: command,
            router: router,
            delegate: delegate
        )
    }
}

// MARK: - Column Identifiers & Tree Node Model

private enum HierarchicalColumnID {
    static let name = NSUserInterfaceItemIdentifier("folio.col.name")
    static let modified = NSUserInterfaceItemIdentifier("folio.col.modified")
    static let kind = NSUserInterfaceItemIdentifier("folio.col.kind")
    static let size = NSUserInterfaceItemIdentifier("folio.col.size")
}

private enum HierarchicalCellID {
    static let name = NSUserInterfaceItemIdentifier("folio.cell.name")
    static let meta = NSUserInterfaceItemIdentifier("folio.cell.meta")
    static let groupHeader = NSUserInterfaceItemIdentifier("folio.cell.group")
    static let loading = NSUserInterfaceItemIdentifier("folio.cell.loading")
    static let childError = NSUserInterfaceItemIdentifier("folio.cell.childError")
}

@MainActor
private final class TreeNode: NSObject {
    enum GroupKind: String {
        case folders
        case files
    }

    enum Payload {
        case group(kind: GroupKind, title: String)
        case item(FileItem)
        case loadingPlaceholder(parentURI: FileURI)
        case childLoadError(parentURI: FileURI, message: String)
    }

    var payload: Payload
    weak var parent: TreeNode?
    var children: [TreeNode]?
    var isLoadingChildren: Bool = false
    /// Error from the most recent child fetch. Kept so a failed node is never mistaken for a
    /// successfully loaded empty directory and can be retried on re-expand or refresh.
    var childLoadError: String?

    // Layout geometry precomputed for zero-overhead TreeGuideRowView drawing
    var depth: Int = 0
    var isLastSibling: Bool = false
    var ancestorHasNext: [Bool] = []

    init(payload: Payload, parent: TreeNode? = nil) {
        self.payload = payload
        self.parent = parent
    }

    var fileItem: FileItem? {
        if case .item(let item) = payload { return item }
        return nil
    }

    var groupKind: GroupKind? {
        if case .group(let kind, _) = payload { return kind }
        return nil
    }

    var isGroup: Bool {
        if case .group = payload { return true }
        return false
    }

    var isLoadingPlaceholder: Bool {
        if case .loadingPlaceholder = payload { return true }
        return false
    }

    var isChildLoadError: Bool {
        if case .childLoadError = payload { return true }
        return false
    }

    var isExpandableFolder: Bool {
        switch payload {
        case .group:
            return true
        case .item(let item):
            return item.isDirectory
        case .loadingPlaceholder, .childLoadError:
            return false
        }
    }
}

// MARK: - Coordinator

@MainActor
final class HierarchicalListCoordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private var selectedURIsBinding: Binding<Set<FileURI>>
    private var router: VFSRouter
    private weak var outlineView: FolioOutlineView?
    private weak var delegate: (any BrowserActionDelegate)?

    private var currentDirectoryURI: FileURI = .rootDirectory
    private var lastItems: [FileItem] = []
    private var rootNodes: [TreeNode] = []
    private var nodeByURI: [FileURI: TreeNode] = [:]
    private var expandedURIs: Set<FileURI> = []
    private var collapsedGroups: Set<TreeNode.GroupKind> = []
    private var childLoadTasks: [FileURI: Task<Void, Never>] = [:]
    private var subtreeCache = ExpandedSubtreeCache()
    private var pendingLocate = BrowserPendingLocateBuffer()
    private var treeGeneration: Int = 0

    private var cutURIs: Set<FileURI> = []
    private var isPaneActive: Bool = true
    private var isDualPane: Bool = false
    private var options: BrowserDisplayOptions = BrowserDisplayOptions()
    private var lastHandledCommandID: UUID?

    private var isSyncingSelection = false
    private var hasInitialized = false
    private var hoveredRow: Int = -1
    private var highlightedDropRow: Int = -1

    private static let locatePulseLayerName = "folio.locatePulseLayer"
    private weak var activeLocatePulseLayer: CALayer?
    private var activeLocatePulseURI: FileURI?
    private var locatePulseGeneration: Int = 0
    private var locatePulseCleanupTask: Task<Void, Never>?
    private weak var activeInlineRenameCell: HierarchicalNameCellView?

    init(selectedURIs: Binding<Set<FileURI>>, router: VFSRouter) {
        self.selectedURIsBinding = selectedURIs
        self.router = router
        super.init()
    }

    func attach(outlineView: FolioOutlineView) {
        self.outlineView = outlineView
    }

    func update(
        directoryURI: FileURI,
        items: [FileItem],
        selectedURIs: Set<FileURI>,
        selectedURIsBinding: Binding<Set<FileURI>>,
        cutURIs: Set<FileURI>,
        isPaneActive: Bool,
        isDualPane: Bool,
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

        let directoryChanged = isFirstLoad || (directoryURI != currentDirectoryURI)
        let groupModeChanged = options.groupByKind != self.options.groupByKind
        let sortChanged = options.sortBy != self.options.sortBy
            || options.ascending != self.options.ascending
            || options.foldersFirst != self.options.foldersFirst
            || options.includeHidden != self.options.includeHidden
        let urisChanged = items.count != lastItems.count
            || zip(items, lastItems).contains { $0.uri != $1.uri }
        let structureChanged = directoryChanged || groupModeChanged || sortChanged || urisChanged
        let metadataOnlyChanged = !structureChanged && (items != lastItems)
        let densityChanged = options.density != self.options.density
        let visualFlagsChanged = densityChanged
            || options.showTreeGuides != self.options.showTreeGuides
            || options.dimFileExtension != self.options.dimFileExtension
            || options.showGitStatus != self.options.showGitStatus
            || options.showColorTags != self.options.showColorTags
            || cutURIs != self.cutURIs
            || isPaneActive != self.isPaneActive
        let dualPaneChanged = isFirstLoad || (isDualPane != self.isDualPane)

        self.currentDirectoryURI = directoryURI
        self.cutURIs = cutURIs
        self.isPaneActive = isPaneActive
        self.isDualPane = isDualPane
        self.options = options

        if directoryChanged {
            clearActiveLocatePulse()
            cancelAllChildLoads()
            subtreeCache.invalidateAll()
            pendingLocate.clear()
            expandedURIs.removeAll()
            collapsedGroups.removeAll()
            hoveredRow = -1
            highlightedDropRow = -1
            treeGeneration += 1
        }

        if dualPaneChanged {
            let savedOrigin = directoryChanged ? nil : currentScrollOrigin()
            updateColumnVisibilityForDualPane()
            if let savedOrigin {
                restoreScrollOrigin(savedOrigin)
            }
        }

        if structureChanged {
            clearActiveLocatePulse()
            let savedOrigin = directoryChanged ? nil : currentScrollOrigin()
            lastItems = items

            // Refresh (root items update / sort / grouping change): cached subtrees are stale, so
            // invalidate them and re-fetch the currently expanded directories below. Expansion
            // state is preserved in `expandedURIs` and restored onto the rebuilt rows.
            var expandedToReload: [FileURI] = []
            if !directoryChanged {
                cancelAllChildLoads()
                treeGeneration += 1
                expandedToReload = subtreeCache.invalidateForRefresh(expandedURIs: expandedURIs)
            }

            // Suppress AppKit selection callbacks during full reload + expand restore
            // so transient empty selection never bounces back into SwiftUI.
            isSyncingSelection = true
            rebuildRootTree()
            outlineView?.reloadData()
            restoreExpandedState()
            applySelectionToOutlineView(selectedURIs)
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
                return nodeByURI[targetURI] != nil
            }()

            if directoryChanged {
                if !willLocateTarget {
                    if let firstSelected = selectedURIs.first,
                       let node = nodeByURI[firstSelected],
                       let row = outlineView?.row(forItem: node),
                       row >= 0 {
                        outlineView?.scrollRowToVisible(row)
                    } else {
                        scrollToTop()
                    }
                }
            } else if let savedOrigin, !willLocateTarget {
                restoreScrollOrigin(savedOrigin)
            }
            refreshVisibleRows()
            if !expandedToReload.isEmpty {
                reloadExpandedSubtrees(from: expandedToReload)
            }
        } else if metadataOnlyChanged {
            // In-place metadata patch (e.g. async folder sizes, Git status, Finder tags):
            // NEVER call reloadData(), NEVER rebuild TreeNodes, NEVER alter scroll or expansion state!
            let changedRows = applyMetadataUpdatesInPlace(newItems: items)
            lastItems = items
            if densityChanged {
                let savedOrigin = currentScrollOrigin()
                outlineView?.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<(outlineView?.numberOfRows ?? 0)))
                if let savedOrigin { restoreScrollOrigin(savedOrigin) }
                refreshVisibleRows()
            } else if visualFlagsChanged {
                refreshVisibleRows()
            } else if !changedRows.isEmpty {
                refreshVisibleRows(limitedTo: changedRows)
            }
            syncSelectionFromSwiftUI(selectedURIs)
        } else if visualFlagsChanged {
            if densityChanged {
                let savedOrigin = currentScrollOrigin()
                outlineView?.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<(outlineView?.numberOfRows ?? 0)))
                if let savedOrigin { restoreScrollOrigin(savedOrigin) }
            }
            refreshVisibleRows()
            syncSelectionFromSwiftUI(selectedURIs)
        } else {
            syncSelectionFromSwiftUI(selectedURIs)
        }

        if isFirstLoad || sortChanged {
            syncSortIndicator()
        }

        if let command, command.id != lastHandledCommandID {
            lastHandledCommandID = command.id
            switch command.kind {
            case .locateItem, .locateItems:
                break // The locate handler supersedes any older pending request itself.
            default:
                // Any newer non-locate command (including `.reloadChildren`/navigation) supersedes
                // a locate that is still waiting for its target to stream into the tree.
                pendingLocate.clear()
            }
            // A structural update above already invalidated cached subtrees and re-fetched the
            // expanded directories, so a coincident `.reloadChildren` must not tear them down and
            // fetch them a second time.
            if !(structureChanged && command.kind == .reloadChildren) {
                handleCommand(command.kind, commandID: command.id)
            }
        } else {
            executePendingLocateIfReady()
        }
    }

    // MARK: - In-Place Metadata Patching & Scroll Preservation

    private func applyMetadataUpdatesInPlace(newItems: [FileItem]) -> IndexSet {
        var changedRows = IndexSet()
        for item in newItems {
            guard let node = nodeByURI[item.uri] else { continue }
            if node.fileItem != item {
                node.payload = .item(item)
                if let row = outlineView?.row(forItem: node), row >= 0 {
                    changedRows.insert(row)
                }
            }
        }
        return changedRows
    }

    private func currentScrollOrigin() -> NSPoint? {
        outlineView?.enclosingScrollView?.contentView.bounds.origin
    }

    private func restoreScrollOrigin(_ origin: NSPoint) {
        guard let outlineView, let scrollView = outlineView.enclosingScrollView else { return }
        outlineView.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let minY = -clipView.contentInsets.top
        let docHeight = outlineView.bounds.height
        let maxY = max(minY, docHeight - clipView.bounds.height + clipView.contentInsets.bottom)
        let clamped = NSPoint(x: max(0, origin.x), y: min(max(origin.y, minY), maxY))
        if abs(clipView.bounds.origin.y - clamped.y) > 0.5 || abs(clipView.bounds.origin.x - clamped.x) > 0.5 {
            clipView.scroll(to: clamped)
            scrollView.reflectScrolledClipView(clipView)
        }
    }

    private func scrollToTop() {
        guard let outlineView, let scrollView = outlineView.enclosingScrollView else { return }
        let clipView = scrollView.contentView
        let top = NSPoint(x: 0, y: -clipView.contentInsets.top)
        clipView.scroll(to: top)
        scrollView.reflectScrolledClipView(clipView)
    }

    // MARK: - Tree Construction & Geometry

    /// Rebuilds the root rows from `lastItems`. Loaded subtrees are intentionally *not* carried
    /// over: after a refresh they are stale and are re-fetched from the expanded directories
    /// (see `reloadExpandedSubtrees(from:)`), while expansion state stays in `expandedURIs`.
    private func rebuildRootTree() {
        nodeByURI.removeAll()

        func makeItemNode(_ item: FileItem, parent: TreeNode?) -> TreeNode {
            let node = TreeNode(payload: .item(item), parent: parent)
            nodeByURI[item.uri] = node
            return node
        }

        if options.groupByKind {
            let folders = lastItems.filter(\.isDirectory)
            let files = lastItems.filter { !$0.isDirectory }
            var groups: [TreeNode] = []

            if !folders.isEmpty {
                let folderGroup = TreeNode(payload: .group(kind: .folders, title: "文件夹 · \(folders.count)"))
                folderGroup.children = folders.map { makeItemNode($0, parent: folderGroup) }
                groups.append(folderGroup)
            }
            if !files.isEmpty {
                let fileGroup = TreeNode(payload: .group(kind: .files, title: "文件 · \(files.count)"))
                fileGroup.children = files.map { makeItemNode($0, parent: fileGroup) }
                groups.append(fileGroup)
            }
            rootNodes = groups
        } else {
            rootNodes = lastItems.map { makeItemNode($0, parent: nil) }
        }

        recomputeGuideGeometry()
    }

    private func registerSubtreeIndex(_ node: TreeNode) {
        if let item = node.fileItem {
            nodeByURI[item.uri] = node
        }
        if let children = node.children {
            for child in children {
                registerSubtreeIndex(child)
            }
        }
    }

    private func recomputeGuideGeometry() {
        func assign(nodes: [TreeNode], depth: Int, ancestorHasNext: [Bool]) {
            for (idx, node) in nodes.enumerated() {
                let isLast = (idx == nodes.count - 1)
                node.depth = depth
                node.isLastSibling = isLast
                node.ancestorHasNext = ancestorHasNext
                if let children = node.children {
                    if node.isGroup {
                        // Top-level items under a Windows group header sit at logical depth 0.
                        assign(nodes: children, depth: 0, ancestorHasNext: [])
                    } else {
                        let nextAncestors = depth == 0 ? [] : (ancestorHasNext + [!isLast])
                        assign(nodes: children, depth: depth + 1, ancestorHasNext: nextAncestors)
                    }
                }
            }
        }
        assign(nodes: rootNodes, depth: 0, ancestorHasNext: [])
    }

    private func restoreExpandedState() {
        guard let outlineView else { return }
        // Group headers expand by default unless explicitly collapsed
        for root in rootNodes {
            if let gk = root.groupKind, !collapsedGroups.contains(gk) {
                outlineView.expandItem(root)
            }
        }
        // Re-expand previously expanded folder URIs in top-down order
        func expandIfNeeded(_ nodes: [TreeNode]) {
            for node in nodes {
                if let gk = node.groupKind, collapsedGroups.contains(gk) {
                    continue
                }
                if let item = node.fileItem, expandedURIs.contains(item.uri) {
                    outlineView.expandItem(node)
                }
                if let children = node.children {
                    expandIfNeeded(children)
                }
            }
        }
        expandIfNeeded(rootNodes)
        syncAllGroupHeaderChevrons()
    }

    // MARK: - Async Lazy Directory Loading

    private func loadChildrenIfNeeded(for node: TreeNode, autoExpandDescendantsRemainingDepth: Int = 0) {
        guard let item = node.fileItem, item.isDirectory else { return }
        let uri = item.uri
        if node.childLoadError != nil {
            // A failed node shows a single inline error row; clear it before retrying so the
            // loading placeholder / fresh children can replace it.
            node.childLoadError = nil
            node.children = nil
        }
        if node.children != nil {
            if autoExpandDescendantsRemainingDepth > 0 {
                expandLoadedChildren(of: node, remainingDepth: autoExpandDescendantsRemainingDepth)
            }
            return
        }
        guard !node.isLoadingChildren else { return }
        // Loaded-empty and loading directories are not re-fetched here; failed directories are.
        guard subtreeCache.beginLoadIfNeeded(uri) else { return }

        node.isLoadingChildren = true
        node.childLoadError = nil
        node.children = [TreeNode(payload: .loadingPlaceholder(parentURI: uri), parent: node)]
        recomputeGuideGeometry()

        let generation = treeGeneration
        let listOptions = options.listOptions
        let currentRouter = router

        childLoadTasks[uri]?.cancel()
        childLoadTasks[uri] = Task { [weak self] in
            do {
                let fetched = try await currentRouter.listAllItems(at: uri, options: listOptions)
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    guard let self, self.treeGeneration == generation else { return }
                    self.childLoadTasks.removeValue(forKey: uri)
                    self.subtreeCache.loadSucceeded(uri)
                    node.isLoadingChildren = false
                    node.childLoadError = nil
                    let savedOrigin = self.currentScrollOrigin()
                    let savedSelection = Set(self.selectedFileItems().map(\.uri))
                    let childNodes = fetched.map { childItem -> TreeNode in
                        let childNode = TreeNode(payload: .item(childItem), parent: node)
                        self.nodeByURI[childItem.uri] = childNode
                        return childNode
                    }
                    node.children = childNodes
                    self.recomputeGuideGeometry()

                    self.isSyncingSelection = true
                    self.outlineView?.reloadItem(node, reloadChildren: true)
                    // Nested expansions from before the refresh are restored as their parents'
                    // children arrive; their own child loads are kicked off here too.
                    self.restoreExpandedDescendants(of: node)
                    // Union with the pane binding so selected rows inside newly re-fetched nested
                    // subtrees are re-selected once they exist again.
                    let desiredSelection = savedSelection.union(self.selectedURIsBinding.wrappedValue)
                    self.applySelectionToOutlineView(desiredSelection)
                    self.isSyncingSelection = false
                    if let savedOrigin {
                        self.restoreScrollOrigin(savedOrigin)
                    }
                    self.refreshVisibleRows()
                    // A buffered locate may target an item inside this freshly loaded subtree.
                    self.executePendingLocateIfReady()

                    if autoExpandDescendantsRemainingDepth > 0 {
                        self.expandLoadedChildren(of: node, remainingDepth: autoExpandDescendantsRemainingDepth)
                    }
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    guard let self, self.treeGeneration == generation else { return }
                    self.childLoadTasks.removeValue(forKey: uri)
                    let message = error.localizedDescription
                    // Never cache a failed fetch as a successfully loaded empty directory: keep the
                    // error on the node and render one inline error row with a retry action so the
                    // user can recover; re-expanding or refreshing also retries.
                    self.subtreeCache.loadFailed(uri, message: message)
                    node.isLoadingChildren = false
                    node.childLoadError = message
                    let savedOrigin = self.currentScrollOrigin()
                    let errorRow = HierarchicalTreeRowModel.errorRow(parentURI: uri, message: message)
                    node.children = [
                        TreeNode(
                            payload: .childLoadError(parentURI: errorRow.parentURI, message: errorRow.message),
                            parent: node
                        )
                    ]
                    self.recomputeGuideGeometry()
                    self.isSyncingSelection = true
                    self.outlineView?.reloadItem(node, reloadChildren: true)
                    self.isSyncingSelection = false
                    if let savedOrigin {
                        self.restoreScrollOrigin(savedOrigin)
                    }
                    self.refreshVisibleRows()
                }
            }
        }
    }

    /// Re-expands and reloads descendants that were expanded before a refresh, in top-down order.
    private func restoreExpandedDescendants(of node: TreeNode) {
        guard let children = node.children else { return }
        for child in children where child.isExpandableFolder && !child.isGroup {
            guard let uri = child.fileItem?.uri, expandedURIs.contains(uri) else { continue }
            // Start the (placeholder-bearing) fetch before expanding so the outline view sees the
            // loading row, and let `outlineViewItemWillExpand` dedupe the second call.
            loadChildrenIfNeeded(for: child)
            outlineView?.expandItem(child)
        }
    }

    /// Reloads the given expanded directories (top-down). Nested expanded directories that are not
    /// present yet are restored by `restoreExpandedDescendants(of:)` as their parents' children
    /// arrive.
    private func reloadExpandedSubtrees(from uris: [FileURI]) {
        for uri in uris {
            guard let node = nodeByURI[uri], node.isExpandableFolder, !node.isGroup else { continue }
            loadChildrenIfNeeded(for: node)
        }
    }

    private func expandLoadedChildren(of node: TreeNode, remainingDepth: Int) {
        guard remainingDepth > 0, let children = node.children, let outlineView else { return }
        var expandedBudget = 40
        for child in children where child.isExpandableFolder && !child.isGroup {
            guard expandedBudget > 0 else { break }
            expandedBudget -= 1
            if let uri = child.fileItem?.uri {
                expandedURIs.insert(uri)
            }
            loadChildrenIfNeeded(for: child, autoExpandDescendantsRemainingDepth: remainingDepth - 1)
            outlineView.expandItem(child)
        }
    }

    private func cancelAllChildLoads() {
        for task in childLoadTasks.values {
            task.cancel()
        }
        childLoadTasks.removeAll()
    }

    // MARK: - Commands (Expand All / Collapse All / Inline Rename / Select All)

    private func handleCommand(_ kind: BrowserViewCommand.Kind, commandID: UUID) {
        switch kind {
        case .expandAll:
            expandAllFolders()
        case .collapseAll:
            collapseAllFolders()
        case .beginInlineRename(let uri):
            beginInlineRename(for: uri)
        case .selectAll:
            outlineView?.selectAll(nil)
        case .reloadChildren:
            reloadExpandedSubtrees()
        case .scrollToItem(let uri):
            scrollToItem(uri)
        case .locateItem(let uri):
            locateItem(uri, commandID: commandID)
        case .locateItems(let targetURI, let highlightURIs):
            locateItems(targetURI: targetURI, highlightURIs: highlightURIs, commandID: commandID)
        }
    }

    func scrollToItem(_ uri: FileURI) {
        guard let outlineView, let node = nodeByURI[uri] else { return }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        outlineView.scrollRowToVisible(row)
    }

    func locateItem(_ uri: FileURI, commandID: UUID = UUID()) {
        let selection = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: uri,
            currentSelection: selectedURIsBinding.wrappedValue
        )
        submitLocateSelection(selection, commandID: commandID)
    }

    func locateItems(targetURI: FileURI, highlightURIs: [FileURI], commandID: UUID = UUID()) {
        let selection = HierarchicalListView.resolveLocateSelection(
            targetURI: targetURI,
            highlightURIs: highlightURIs,
            currentSelection: selectedURIsBinding.wrappedValue
        )
        submitLocateSelection(selection, commandID: commandID)
    }

    /// Runs a locate immediately when its target is already displayed; otherwise buffers it until
    /// a later items/subtree update brings the target in (large directories stream in batches).
    private func submitLocateSelection(_ selection: BrowserLocateSelection, commandID: UUID) {
        let targetPresent = nodeByURI[selection.targetURI] != nil
        if let ready = pendingLocate.handleLocate(selection, commandID: commandID, targetPresent: targetPresent) {
            performLocate(ready)
        }
    }

    /// Executes a buffered locate once the target appears in the tree. A consumed request never
    /// replays; stale requests are cleared by newer commands and directory changes.
    private func executePendingLocateIfReady() {
        guard pendingLocate.hasPending else { return }
        let available = Set(nodeByURI.keys)
        guard let ready = pendingLocate.takeReady(availableURIs: available) else { return }
        performLocate(ready)
    }

    /// Retries a failed child load from the inline error row: clears the error row/state and
    /// starts a fresh fetch. The shared retry transition keeps the cache out of `.failed`.
    private func retryChildLoad(for uri: FileURI) {
        guard let node = nodeByURI[uri], node.isExpandableFolder, !node.isGroup else { return }
        guard subtreeCache.isFailed(uri) || node.childLoadError != nil else { return }
        node.childLoadError = nil
        node.children = nil
        _ = HierarchicalTreeRowModel.prepareRetry(parentURI: uri, cache: &subtreeCache)
        recomputeGuideGeometry()
        // Start the retry first so the loading placeholder is in place, then tell the outline view
        // to replace the error row with it.
        loadChildrenIfNeeded(for: node)
        outlineView?.reloadItem(node, reloadChildren: true)
    }

    private func performLocate(_ selection: BrowserLocateSelection) {
        guard let outlineView, let targetNode = nodeByURI[selection.targetURI] else { return }

        // Expand any collapsed group header (when groupByKind is active) or collapsed ancestor
        // folder in top-down order so every located row is visible. Expand for all highlights,
        // not only the target.
        var expandedAnyGroup = false
        var nodesToReveal: [TreeNode] = [targetNode]
        for uri in selection.highlightURIs where uri != selection.targetURI {
            if let node = nodeByURI[uri] {
                nodesToReveal.append(node)
            }
        }
        for node in nodesToReveal where expandAncestors(of: node, in: outlineView) {
            expandedAnyGroup = true
        }
        if expandedAnyGroup {
            syncAllGroupHeaderChevrons()
        }

        let targetRow = outlineView.row(forItem: targetNode)
        guard targetRow >= 0 else { return }

        // Select the FULL highlight set in the native outline view. Multi-selection is preserved;
        // the pane binding is never shrunk to only the target.
        var selectedRows = IndexSet()
        for uri in selection.selection {
            if let node = nodeByURI[uri] {
                let row = outlineView.row(forItem: node)
                if row >= 0 {
                    selectedRows.insert(row)
                }
            }
        }
        if selectedRows.isEmpty {
            selectedRows.insert(targetRow)
        }
        if outlineView.selectedRowIndexes != selectedRows {
            isSyncingSelection = true
            outlineView.selectRowIndexes(selectedRows, byExtendingSelection: false)
            isSyncingSelection = false
        }

        let highlightedItems = selection.highlightURIs.compactMap { nodeByURI[$0]?.fileItem }
        scheduleLocateSelectionSync(selection, highlightedItems: highlightedItems)

        scrollRowVerticallyCentered(targetRow, in: outlineView)
        outlineView.layoutSubtreeIfNeeded()
        refreshVisibleRows()

        let targetURI = selection.targetURI
        if let rowView = outlineView.rowView(atRow: targetRow, makeIfNecessary: true),
           rowView.bounds.width > 1,
           rowView.bounds.height > 1 {
            playLocatePulse(on: rowView, for: targetURI)
        } else {
            DispatchQueue.main.async { [weak self, weak outlineView] in
                guard let self, let outlineView,
                      let currentTarget = self.nodeByURI[targetURI] else { return }
                let currentRow = outlineView.row(forItem: currentTarget)
                guard currentRow >= 0 else { return }
                self.scrollRowVerticallyCentered(currentRow, in: outlineView)
                outlineView.layoutSubtreeIfNeeded()
                self.refreshVisibleRows()
                if let rowView = outlineView.rowView(atRow: currentRow, makeIfNecessary: true) {
                    self.playLocatePulse(on: rowView, for: targetURI)
                }
            }
        }

        DispatchQueue.main.async { [weak self, weak outlineView] in
            guard let self, let outlineView, self.isPaneActive,
                  !self.hasActiveInlineRename(in: outlineView),
                  let window = outlineView.window,
                  window.isKeyWindow,
                  window.sheetParent == nil,
                  window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView),
                  !(window.firstResponder is NSTextField) else { return }
            window.makeFirstResponder(outlineView)
        }
    }

    /// Expands collapsed ancestors of `node` (group headers included). Returns true if a group
    /// header was expanded so callers can refresh chevrons.
    @discardableResult
    private func expandAncestors(of node: TreeNode, in outlineView: NSOutlineView) -> Bool {
        var ancestors: [TreeNode] = []
        var cursor = node.parent
        while let parent = cursor {
            ancestors.append(parent)
            cursor = parent.parent
        }
        var expandedAnyGroup = false
        for ancestor in ancestors.reversed() {
            if let groupKind = ancestor.groupKind {
                if collapsedGroups.contains(groupKind) || !outlineView.isItemExpanded(ancestor) {
                    collapsedGroups.remove(groupKind)
                    outlineView.expandItem(ancestor)
                    expandedAnyGroup = true
                }
            } else if ancestor.isExpandableFolder && !outlineView.isItemExpanded(ancestor) {
                if let ancestorURI = ancestor.fileItem?.uri {
                    expandedURIs.insert(ancestorURI)
                }
                outlineView.expandItem(ancestor)
            }
        }
        return expandedAnyGroup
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

    private func hasActiveInlineRename(in outlineView: NSOutlineView) -> Bool {
        if activeInlineRenameCell?.isInlineRenameActive == true {
            return true
        }
        let visible = outlineView.rows(in: outlineView.visibleRect)
        guard visible.length > 0 else { return false }
        let start = visible.location
        let end = min(outlineView.numberOfRows, start + visible.length)
        for row in start..<end {
            if let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? HierarchicalNameCellView,
               cell.isInlineRenameActive {
                return true
            }
        }
        return false
    }

    private func scrollRowVerticallyCentered(_ row: Int, in outlineView: NSOutlineView) {
        outlineView.layoutSubtreeIfNeeded()
        guard let scrollView = outlineView.enclosingScrollView else {
            outlineView.scrollRowToVisible(row)
            return
        }
        let clipView = scrollView.contentView
        let rowRect = outlineView.rect(ofRow: row)
        guard !rowRect.isEmpty, clipView.bounds.height > 1 else {
            outlineView.scrollRowToVisible(row)
            return
        }
        let topInset = clipView.contentInsets.top
        let bottomInset = clipView.contentInsets.bottom
        let visibleHeight = max(0, clipView.bounds.height - topInset - bottomInset)
        let minY = -topInset
        let maxY = max(minY, outlineView.bounds.height - clipView.bounds.height + bottomInset)
        let desiredY = rowRect.midY - visibleHeight * 0.5 - topInset
        let clampedY = min(max(desiredY, minY), maxY)
        clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: clampedY))
        scrollView.reflectScrolledClipView(clipView)
    }

    private func clearActiveLocatePulse() {
        locatePulseCleanupTask?.cancel()
        locatePulseCleanupTask = nil
        activeLocatePulseLayer?.removeAllAnimations()
        activeLocatePulseLayer?.removeFromSuperlayer()
        activeLocatePulseLayer = nil
        activeLocatePulseURI = nil
    }

    private func playLocatePulse(on rowView: NSTableRowView, for uri: FileURI) {
        clearActiveLocatePulse()
        rowView.wantsLayer = true
        guard let hostLayer = rowView.layer else { return }

        let metrics = options.density.metrics
        let capsuleRect = rowView.bounds.insetBy(dx: metrics.rowHorizontalInset, dy: 1.0)
        guard capsuleRect.width > 2, capsuleRect.height > 2 else { return }
        let cornerRadius = min(max(metrics.rowCornerRadius + 1, 7), 8)

        let pulseLayer = CALayer()
        pulseLayer.name = Self.locatePulseLayerName
        pulseLayer.frame = capsuleRect
        pulseLayer.cornerRadius = cornerRadius
        pulseLayer.cornerCurve = .continuous
        pulseLayer.zPosition = 50
        pulseLayer.masksToBounds = false
        pulseLayer.opacity = 0
        pulseLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]

        rowView.effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = rowView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let accent = FolioColors.nsAccent
            pulseLayer.backgroundColor = accent.withAlphaComponent(isDark ? 0.28 : 0.22).cgColor
            pulseLayer.borderColor = accent.withAlphaComponent(isDark ? 0.95 : 0.88).cgColor
            pulseLayer.borderWidth = 2.0
            pulseLayer.shadowColor = accent.cgColor
            pulseLayer.shadowOpacity = isDark ? 0.45 : 0.30
            pulseLayer.shadowRadius = 6.0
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
        borderAnim.values = [1.4, 2.2, 1.5, 2.0, 1.0]
        borderAnim.keyTimes = keyTimes
        borderAnim.timingFunctions = timingFunctions

        let group = CAAnimationGroup()
        group.animations = [opacityAnim, borderAnim]
        group.duration = 1.1
        group.isRemovedOnCompletion = true

        hostLayer.addSublayer(pulseLayer)
        pulseLayer.add(group, forKey: "folio.locatePulse")

        activeLocatePulseLayer = pulseLayer
        activeLocatePulseURI = uri
        locatePulseGeneration &+= 1
        let expectedGeneration = locatePulseGeneration
        locatePulseCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1150))
            guard !Task.isCancelled, let self, self.locatePulseGeneration == expectedGeneration else { return }
            self.clearActiveLocatePulse()
        }
    }

    func expandAllFolders() {
        guard let outlineView else { return }
        let targets: [TreeNode] = options.groupByKind
            ? rootNodes.flatMap { $0.children ?? [] }
            : rootNodes

        for root in rootNodes where root.isGroup {
            collapsedGroups.remove(root.groupKind ?? .folders)
            outlineView.expandItem(root)
        }

        var budget = 60
        for node in targets where node.isExpandableFolder {
            guard budget > 0 else { break }
            budget -= 1
            if let uri = node.fileItem?.uri {
                expandedURIs.insert(uri)
            }
            loadChildrenIfNeeded(for: node, autoExpandDescendantsRemainingDepth: 2)
            outlineView.expandItem(node)
        }
        refreshVisibleRows()
    }

    func collapseAllFolders() {
        guard let outlineView else { return }
        expandedURIs.removeAll()
        let targets: [TreeNode] = options.groupByKind
            ? rootNodes.flatMap { $0.children ?? [] }
            : rootNodes
        for node in targets where node.isExpandableFolder {
            outlineView.collapseItem(node, collapseChildren: true)
        }
        refreshVisibleRows()
    }

    private func reloadExpandedSubtrees() {
        guard let outlineView else { return }
        let savedOrigin = currentScrollOrigin()
        // Controlled invalidation: drop every cached subtree (including collapsed ones that may
        // have gone stale) and re-fetch the expanded chain, preserving expansion state.
        let hadInFlightLoads = !childLoadTasks.isEmpty
        let expandedToReload = subtreeCache.invalidateForRefresh(expandedURIs: expandedURIs)
        cancelAllChildLoads()
        treeGeneration += 1
        let clearedAnySubtree = clearAllCachedSubtrees()
        guard clearedAnySubtree || !expandedToReload.isEmpty || hadInFlightLoads else {
            return
        }
        recomputeGuideGeometry()

        isSyncingSelection = true
        outlineView.reloadData()
        restoreExpandedState()
        applySelectionToOutlineView(selectedURIsBinding.wrappedValue)
        isSyncingSelection = false
        if let savedOrigin {
            restoreScrollOrigin(savedOrigin)
        }
        refreshVisibleRows()
        reloadExpandedSubtrees(from: expandedToReload)
    }

    /// Drops all cached child nodes below the top-level item rows and rebuilds `nodeByURI` from the
    /// rows that remain reachable. Group headers (`.group`) hold the top-level items in
    /// `groupByKind` mode, so their `.children` are preserved and only each item node's lazy
    /// subtree is cleared. Returns `true` if any item node had cached children, an active load, or
    /// a load error.
    @discardableResult
    private func clearAllCachedSubtrees() -> Bool {
        var clearedAny = false
        func clearItemSubtree(_ node: TreeNode) {
            if node.isGroup {
                if let groupItems = node.children {
                    for itemNode in groupItems {
                        clearItemSubtree(itemNode)
                    }
                }
                return
            }
            if node.children != nil || node.isLoadingChildren || node.childLoadError != nil {
                clearedAny = true
            }
            node.children = nil
            node.isLoadingChildren = false
            node.childLoadError = nil
        }
        for node in rootNodes {
            clearItemSubtree(node)
        }
        if clearedAny {
            nodeByURI.removeAll()
            for node in rootNodes {
                registerSubtreeIndex(node)
            }
        }
        return clearedAny
    }

    func beginInlineRename(for uri: FileURI) {
        guard let outlineView, let node = nodeByURI[uri] else { return }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        outlineView.scrollRowToVisible(row)
        outlineView.layoutSubtreeIfNeeded()
        if let nameCell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? HierarchicalNameCellView {
            activeInlineRenameCell = nameCell
            nameCell.layoutSubtreeIfNeeded()
            nameCell.beginInlineRename()
        }
    }

    // MARK: - Visual & Column Sync

    private func updateColumnVisibilityForDualPane() {
        guard let outlineView else { return }
        if let kindCol = outlineView.tableColumn(withIdentifier: HierarchicalColumnID.kind) {
            kindCol.isHidden = isDualPane
        }
        if let modCol = outlineView.tableColumn(withIdentifier: HierarchicalColumnID.modified) {
            modCol.width = isDualPane ? 104 : 132
        }
        if let sizeCol = outlineView.tableColumn(withIdentifier: HierarchicalColumnID.size) {
            sizeCol.width = isDualPane ? 76 : 90
        }
        outlineView.fitNameColumnToContainerWidth(force: true)
    }

    private func syncSortIndicator() {
        guard let outlineView else { return }
        let targetColID: NSUserInterfaceItemIdentifier
        switch options.sortBy {
        case .name: targetColID = HierarchicalColumnID.name
        case .modifiedDate, .createdDate: targetColID = HierarchicalColumnID.modified
        case .kind: targetColID = HierarchicalColumnID.kind
        case .size: targetColID = HierarchicalColumnID.size
        }
        if let customHeader = outlineView.headerView as? FolioTableHeaderView {
            customHeader.sortedColumnID = targetColID
            customHeader.sortAscending = options.ascending
            customHeader.needsDisplay = true
        }
    }

    private func toggleExpansionAnimated(for node: TreeNode) {
        guard let outlineView else { return }
        let savedOrigin = currentScrollOrigin()
        let isExpanded = outlineView.isItemExpanded(node)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ctx.allowsImplicitAnimation = true
            if isExpanded {
                outlineView.animator().collapseItem(node)
            } else {
                outlineView.animator().expandItem(node)
            }
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                if let savedOrigin {
                    self?.restoreScrollOrigin(savedOrigin)
                }
                self?.refreshVisibleRows()
            }
        }
    }

    private func syncSelectionFromSwiftUI(_ desired: Set<FileURI>) {
        guard !isSyncingSelection else { return }
        let currentSelected = Set(selectedFileItems().map(\.uri))
        if currentSelected == desired { return }

        isSyncingSelection = true
        applySelectionToOutlineView(desired)
        isSyncingSelection = false
        refreshVisibleRows()
    }

    private func applySelectionToOutlineView(_ desired: Set<FileURI>) {
        guard let outlineView else { return }
        var indexSet = IndexSet()
        for uri in desired {
            if let node = nodeByURI[uri] {
                let row = outlineView.row(forItem: node)
                if row >= 0 {
                    indexSet.insert(row)
                }
            }
        }
        outlineView.selectRowIndexes(indexSet, byExtendingSelection: false)
    }

    private func groupHeaderCellView(atRow row: Int) -> WindowsGroupHeaderCellView? {
        guard let outlineView, row >= 0, row < outlineView.numberOfRows else { return nil }
        if let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? WindowsGroupHeaderCellView {
            return cell
        }
        if let rowView = outlineView.rowView(atRow: row, makeIfNecessary: false) {
            return rowView.subviews.first(where: { $0 is WindowsGroupHeaderCellView }) as? WindowsGroupHeaderCellView
        }
        return nil
    }

    private func syncAllGroupHeaderChevrons() {
        guard let outlineView else { return }
        for root in rootNodes {
            guard case .group(_, let title) = root.payload else { continue }
            let row = outlineView.row(forItem: root)
            guard row >= 0, let groupCell = groupHeaderCellView(atRow: row) else { continue }
            let expanded = outlineView.isItemExpanded(root)
            groupCell.configure(title: title, isExpanded: expanded) { [weak self, weak root] in
                guard let self, let root else { return }
                self.toggleExpansionAnimated(for: root)
            }
        }
    }

    private func refreshVisibleRows(limitedTo targetRows: IndexSet? = nil) {
        guard let outlineView else { return }
        if targetRows == nil {
            syncAllGroupHeaderChevrons()
        }
        let visible = outlineView.rows(in: outlineView.visibleRect)
        guard visible.length > 0 else { return }
        let start = visible.location
        let end = min(outlineView.numberOfRows, start + visible.length)
        for row in start..<end {
            if let targetRows, !targetRows.contains(row) { continue }
            guard let node = outlineView.item(atRow: row) as? TreeNode else { continue }
            let isRowSelected = outlineView.isRowSelected(row)
            let isActiveSelected = isRowSelected && isPaneActive
            if let rowView = outlineView.rowView(atRow: row, makeIfNecessary: false) as? TreeGuideRowView {
                configure(rowView: rowView, for: node, row: row)
            }
            if case .group(_, let title) = node.payload {
                if let groupCell = groupHeaderCellView(atRow: row) {
                    groupCell.configure(title: title, isExpanded: outlineView.isItemExpanded(node)) { [weak self, weak node] in
                        guard let self, let node else { return }
                        self.toggleExpansionAnimated(for: node)
                    }
                }
                continue
            }
            if let item = node.fileItem {
                if let nameCell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? HierarchicalNameCellView {
                    nameCell.configure(
                        item: item,
                        depth: node.depth,
                        isExpandable: node.isExpandableFolder,
                        isExpanded: outlineView.isItemExpanded(node),
                        isLoading: node.isLoadingChildren,
                        isActiveSelected: isActiveSelected,
                        options: options
                    )
                }
                let modCol = outlineView.column(withIdentifier: HierarchicalColumnID.modified)
                if modCol >= 0,
                   let modCell = outlineView.view(atColumn: modCol, row: row, makeIfNecessary: false) as? HierarchicalMetaCellView {
                    modCell.configure(
                        text: BrowserFormatters.formatModifiedDate(item.modifiedAt),
                        font: FolioTypography.nsMetaTabularFont(options.density),
                        color: isActiveSelected ? FolioColors.nsSelectedMetaText : FolioColors.nsTextTertiary,
                        alignment: .left
                    )
                }
                let kindCol = outlineView.column(withIdentifier: HierarchicalColumnID.kind)
                if kindCol >= 0,
                   let kindCell = outlineView.view(atColumn: kindCol, row: row, makeIfNecessary: false) as? HierarchicalMetaCellView {
                    kindCell.configure(
                        text: item.typeDescription,
                        font: FolioTypography.nsItemFont(options.density, medium: false),
                        color: isActiveSelected ? FolioColors.nsSelectedMetaText : FolioColors.nsTextSecondary,
                        alignment: .left
                    )
                }
                let sizeCol = outlineView.column(withIdentifier: HierarchicalColumnID.size)
                if sizeCol >= 0,
                   let sizeCell = outlineView.view(atColumn: sizeCol, row: row, makeIfNecessary: false) as? HierarchicalMetaCellView {
                    sizeCell.configure(
                        text: item.formattedSize,
                        font: FolioTypography.nsMetaTabularFont(options.density),
                        color: isActiveSelected ? FolioColors.nsSelectedMetaText : FolioColors.nsTextSecondary,
                        alignment: .right
                    )
                }
            }
        }
    }

    private func configure(rowView: TreeGuideRowView, for node: TreeNode, row: Int) {
        rowView.densityMetrics = options.density.metrics
        rowView.showTreeGuides = options.showTreeGuides
        rowView.depth = node.depth
        rowView.isLastChild = node.isLastSibling
        rowView.ancestorContinuationFlags = node.ancestorHasNext
        rowView.isGroupHeaderRow = node.isGroup
        rowView.isPaneActive = isPaneActive
        rowView.isHovered = (row == hoveredRow)
        rowView.isDropTargetHighlighted = (row == highlightedDropRow)
        if let item = node.fileItem {
            rowView.isCutGhost = cutURIs.contains(item.uri)
        } else {
            rowView.isCutGhost = false
        }
        if node.fileItem?.uri != activeLocatePulseURI,
           let sublayers = rowView.layer?.sublayers {
            for sublayer in sublayers where sublayer.name == Self.locatePulseLayerName {
                sublayer.removeAllAnimations()
                sublayer.removeFromSuperlayer()
            }
        }
    }

    func selectedFileItems() -> [FileItem] {
        guard let outlineView else { return [] }
        return outlineView.selectedRowIndexes.compactMap { row in
            (outlineView.item(atRow: row) as? TreeNode)?.fileItem
        }
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? TreeNode else {
            return rootNodes.count
        }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? TreeNode else {
            return rootNodes[index]
        }
        return node.children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? TreeNode else { return false }
        return node.isExpandableFolder
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let primary = outlineView.sortDescriptors.first,
              let key = primary.key,
              let field = SortField(rawValue: key) else { return }
        delegate?.browserChangeSort(field: field, ascending: primary.ascending)
    }

    // MARK: - Drag & Drop (NSOutlineViewDataSource)

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? TreeNode,
              let fileItem = node.fileItem else { return nil }
        return BrowserFormatters.pasteboardItem(for: fileItem)
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: any NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        let sourceURIs = BrowserFormatters.extractDroppedURIs(from: info.draggingPasteboard)
        guard !sourceURIs.isEmpty else {
            clearDropHighlight()
            return []
        }

        let destinationURI: FileURI
        var targetRow: Int = -1
        if let targetNode = item as? TreeNode,
           let targetItem = targetNode.fileItem,
           targetItem.isDirectory {
            destinationURI = targetItem.uri
            targetRow = outlineView.row(forItem: targetNode)
            outlineView.setDropItem(targetNode, dropChildIndex: NSOutlineViewDropOnItemIndex)
        } else {
            destinationURI = currentDirectoryURI
            outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        }

        let optionPressed = NSEvent.modifierFlags.contains(.option)
        let destinationWritable = BrowserDropDecision.destinationIsWritable(destinationURI, using: router)
        let operation = HierarchicalListView.resolveDropOperation(
            sourceURIs: sourceURIs,
            destinationURI: destinationURI,
            optionPressed: optionPressed,
            destinationWritable: destinationWritable
        )

        guard BrowserFormatters.isValidDrop(sourceURIs: sourceURIs, into: destinationURI, operation: operation) else {
            clearDropHighlight()
            return []
        }

        updateDropHighlight(row: targetRow)
        return operation == .copy ? .copy : .move
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: any NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        clearDropHighlight()
        let sourceURIs = BrowserFormatters.extractDroppedURIs(from: info.draggingPasteboard)
        guard !sourceURIs.isEmpty else { return false }

        let destinationURI: FileURI
        if let targetNode = item as? TreeNode,
           let targetItem = targetNode.fileItem,
           targetItem.isDirectory {
            destinationURI = targetItem.uri
        } else {
            destinationURI = currentDirectoryURI
        }

        let optionPressed = NSEvent.modifierFlags.contains(.option)
        let destinationWritable = BrowserDropDecision.destinationIsWritable(destinationURI, using: router)
        let operation = HierarchicalListView.resolveDropOperation(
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

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        clearDropHighlight()
    }

    private func updateDropHighlight(row: Int) {
        guard row != highlightedDropRow else { return }
        let prev = highlightedDropRow
        highlightedDropRow = row
        if prev >= 0, let rv = outlineView?.rowView(atRow: prev, makeIfNecessary: false) as? TreeGuideRowView {
            rv.isDropTargetHighlighted = false
        }
        if row >= 0, let rv = outlineView?.rowView(atRow: row, makeIfNecessary: false) as? TreeGuideRowView {
            rv.isDropTargetHighlighted = true
        }
    }

    private func clearDropHighlight() {
        updateDropHighlight(row: -1)
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let rowView = TreeGuideRowView()
        if let node = item as? TreeNode {
            let row = outlineView.row(forItem: node)
            configure(rowView: rowView, for: node, row: row)
        }
        return rowView
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        if let node = item as? TreeNode {
            if node.isGroup {
                return 28
            }
            if node.isChildLoadError {
                return max(36, options.density.metrics.rowHeight + 8)
            }
        }
        return options.density.metrics.rowHeight
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? TreeNode)?.isGroup ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? TreeNode else { return false }
        return node.fileItem != nil
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? TreeNode else { return }
        if let gk = node.groupKind {
            collapsedGroups.remove(gk)
            if let row = outlineView?.row(forItem: node),
               let groupCell = groupHeaderCellView(atRow: row) {
                groupCell.setExpanded(true)
            }
        } else if let item = node.fileItem {
            let wasAlreadyExpanded = expandedURIs.contains(item.uri)
            expandedURIs.insert(item.uri)
            // Reloading a failed expanded node's error row makes NSOutlineView re-notify
            // "will expand" for the same item. That is not a user retry: only a genuine
            // re-expand after collapse (or the error row's retry button) should re-run the fetch.
            if node.childLoadError != nil && wasAlreadyExpanded {
                return
            }
            loadChildrenIfNeeded(for: node)
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        refreshVisibleRows()
    }

    func outlineViewItemWillCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? TreeNode else { return }
        if let gk = node.groupKind {
            collapsedGroups.insert(gk)
            if let row = outlineView?.row(forItem: node),
               let groupCell = groupHeaderCellView(atRow: row) {
                groupCell.setExpanded(false)
            }
        }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? TreeNode else { return }
        if let gk = node.groupKind {
            collapsedGroups.insert(gk)
        } else if let item = node.fileItem {
            expandedURIs.remove(item.uri)
        }
        refreshVisibleRows()
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection else { return }
        let selected = selectedFileItems()
        let uris = Set(selected.map(\.uri))
        isSyncingSelection = true
        selectedURIsBinding.wrappedValue = uris
        isSyncingSelection = false

        delegate?.browserDidSelect(items: selected)
        QuickLookController.shared.updateSelectionIfVisible(items: selected, router: router)
        refreshVisibleRows()
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? TreeNode else { return nil }

        // Full-width Windows-style group header (`文件夹 · N` / `文件 · N`)
        if case .group(_, let title) = node.payload {
            let view = (outlineView.makeView(withIdentifier: HierarchicalCellID.groupHeader, owner: self) as? WindowsGroupHeaderCellView)
                ?? WindowsGroupHeaderCellView(identifier: HierarchicalCellID.groupHeader)
            let expanded = outlineView.isItemExpanded(node)
            view.configure(title: title, isExpanded: expanded) { [weak self, weak node] in
                guard let self, let node else { return }
                self.toggleExpansionAnimated(for: node)
            }
            return view
        }

        // Loading placeholder child row
        if node.isLoadingPlaceholder {
            guard tableColumn?.identifier == HierarchicalColumnID.name else { return nil }
            let cell = (outlineView.makeView(withIdentifier: HierarchicalCellID.loading, owner: self) as? LoadingPlaceholderCellView)
                ?? LoadingPlaceholderCellView(identifier: HierarchicalCellID.loading)
            cell.configure(depth: node.depth, metrics: options.density.metrics)
            return cell
        }

        // Child fetch failure row with a retry action
        if case .childLoadError(let parentURI, let message) = node.payload {
            guard tableColumn?.identifier == HierarchicalColumnID.name else { return nil }
            let cell = (outlineView.makeView(withIdentifier: HierarchicalCellID.childError, owner: self) as? ChildLoadErrorCellView)
                ?? ChildLoadErrorCellView(identifier: HierarchicalCellID.childError)
            let row = HierarchicalTreeRowModel.errorRow(parentURI: parentURI, message: message)
            cell.configure(row: row, depth: node.depth, metrics: options.density.metrics) { [weak self] in
                self?.retryChildLoad(for: row.parentURI)
            }
            return cell
        }

        guard let fileItem = node.fileItem, let colID = tableColumn?.identifier else { return nil }
        let row = outlineView.row(forItem: node)
        let isActiveSelected = (row >= 0 && outlineView.isRowSelected(row)) && isPaneActive

        switch colID {
        case HierarchicalColumnID.name:
            let cell = (outlineView.makeView(withIdentifier: HierarchicalCellID.name, owner: self) as? HierarchicalNameCellView)
                ?? HierarchicalNameCellView(identifier: HierarchicalCellID.name)
            cell.configure(
                item: fileItem,
                depth: node.depth,
                isExpandable: node.isExpandableFolder,
                isExpanded: outlineView.isItemExpanded(node),
                isLoading: node.isLoadingChildren,
                isActiveSelected: isActiveSelected,
                options: options
            )
            cell.onToggleExpand = { [weak self, weak node] in
                guard let self, let node else { return }
                self.toggleExpansionAnimated(for: node)
            }
            cell.onCommitRename = { [weak self] newName in
                self?.delegate?.browserRename(item: fileItem, to: newName)
            }
            return cell

        case HierarchicalColumnID.modified:
            let cell = makeMetaCell(in: outlineView, alignment: .left)
            cell.configure(
                text: BrowserFormatters.formatModifiedDate(fileItem.modifiedAt),
                font: FolioTypography.nsMetaTabularFont(options.density),
                color: isActiveSelected ? FolioColors.nsSelectedMetaText : FolioColors.nsTextTertiary,
                alignment: .left
            )
            return cell

        case HierarchicalColumnID.kind:
            let cell = makeMetaCell(in: outlineView, alignment: .left)
            cell.configure(
                text: fileItem.typeDescription,
                font: FolioTypography.nsItemFont(options.density, medium: false),
                color: isActiveSelected ? FolioColors.nsSelectedMetaText : FolioColors.nsTextSecondary,
                alignment: .left
            )
            return cell

        case HierarchicalColumnID.size:
            let cell = makeMetaCell(in: outlineView, alignment: .right)
            cell.configure(
                text: fileItem.formattedSize,
                font: FolioTypography.nsMetaTabularFont(options.density),
                color: isActiveSelected ? FolioColors.nsSelectedMetaText : FolioColors.nsTextSecondary,
                alignment: .right
            )
            return cell

        default:
            return nil
        }
    }

    private func makeMetaCell(in outlineView: NSOutlineView, alignment: NSTextAlignment) -> HierarchicalMetaCellView {
        if let existing = outlineView.makeView(withIdentifier: HierarchicalCellID.meta, owner: self) as? HierarchicalMetaCellView {
            return existing
        }
        return HierarchicalMetaCellView(identifier: HierarchicalCellID.meta)
    }

    // MARK: - Mouse Hover, Double-Click, Context Menu & Keyboard Actions

    func handleHoverRowChanged(_ newRow: Int) {
        guard newRow != hoveredRow else { return }
        let oldRow = hoveredRow
        hoveredRow = newRow
        if oldRow >= 0, let rv = outlineView?.rowView(atRow: oldRow, makeIfNecessary: false) as? TreeGuideRowView {
            rv.isHovered = false
        }
        if newRow >= 0, let rv = outlineView?.rowView(atRow: newRow, makeIfNecessary: false) as? TreeGuideRowView {
            rv.isHovered = true
        }
    }

    func handleFocus() {
        delegate?.browserDidFocusPane()
    }

    func handleMiddleClick(atRow row: Int) {
        guard row >= 0,
              let node = outlineView?.item(atRow: row) as? TreeNode,
              let item = node.fileItem,
              let targetURI = BrowserFormatters.browsableTargetURI(for: item) else { return }
        delegate?.browserOpenInNewTab(uri: targetURI)
    }

    @objc func handleDoubleClick(_ sender: Any?) {
        guard let outlineView else { return }
        let row = outlineView.clickedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? TreeNode else { return }

        if node.isGroup {
            if outlineView.isItemExpanded(node) {
                outlineView.collapseItem(node)
            } else {
                outlineView.expandItem(node)
            }
            return
        }

        guard let item = node.fileItem else { return }
        let mods = NSEvent.modifierFlags
        if mods.contains([.command, .option]), let uri = BrowserFormatters.browsableTargetURI(for: item) {
            delegate?.browserOpenInOtherPane(uri: uri)
        } else if mods.contains(.command), let uri = BrowserFormatters.browsableTargetURI(for: item) {
            delegate?.browserOpenInNewTab(uri: uri)
        } else {
            delegate?.browserOpen(item: item)
        }
    }

    func buildContextMenu(forRow row: Int) -> NSMenu {
        delegate?.browserDidFocusPane()
        var clickedItem: FileItem?
        if row >= 0, let node = outlineView?.item(atRow: row) as? TreeNode, let item = node.fileItem {
            clickedItem = item
            if let outlineView, !outlineView.selectedRowIndexes.contains(row) {
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        }
        let ctx = BrowserContextMenuContext(
            currentDirectoryURI: currentDirectoryURI,
            selectedItems: selectedFileItems(),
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
        guard let outlineView else { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let selected = selectedFileItems()

        // ShortcutManager-managed actions resolve dynamically first so custom bindings and
        // unbound defaults take effect (old hardcoded key combos must not fire).
        if let action = BrowserViewShortcutResolver.action(for: event) {
            return performShortcutPlan(
                BrowserViewShortcutRouter.plan(for: action, selectedCount: selected.count),
                selected: selected
            )
        }

        // Right Arrow -> Expand selected folder smoothly
        if event.keyCode == 124 && mods.isEmpty {
            let row = outlineView.selectedRow
            if row >= 0, let node = outlineView.item(atRow: row) as? TreeNode, node.isExpandableFolder {
                if !outlineView.isItemExpanded(node) {
                    toggleExpansionAnimated(for: node)
                    return true
                }
            }
            return false
        }

        // Left Arrow -> Collapse expanded folder smoothly or jump to parent
        if event.keyCode == 123 && mods.isEmpty {
            let row = outlineView.selectedRow
            if row >= 0, let node = outlineView.item(atRow: row) as? TreeNode {
                if node.isExpandableFolder && outlineView.isItemExpanded(node) {
                    toggleExpansionAnimated(for: node)
                    return true
                } else if let parent = node.parent, !parent.isGroup {
                    let parentRow = outlineView.row(forItem: parent)
                    if parentRow >= 0 {
                        outlineView.selectRowIndexes(IndexSet(integer: parentRow), byExtendingSelection: false)
                        outlineView.scrollRowToVisible(parentRow)
                        return true
                    }
                }
            }
            return false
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

// MARK: - Custom NSOutlineView Subclass

@MainActor
final class FolioOutlineView: NSOutlineView {
    weak var actionHandler: HierarchicalListCoordinator?
    private var hoverTrackingArea: NSTrackingArea?
    private var lastFittedContainerWidth: CGFloat = -1

    override func layout() {
        fitNameColumnToContainerWidth(force: false)
        super.layout()
    }

    /// Dynamically fits the flexible `名称` column to the current scroll container width so
    /// right-hand columns (`修改日期`, `大小`) are never pushed off-screen in dual-pane mode.
    func fitNameColumnToContainerWidth(force: Bool) {
        guard let scrollView = enclosingScrollView else { return }
        let availWidth = scrollView.contentView.bounds.width
        guard availWidth > 80 else { return }
        if !force && abs(lastFittedContainerWidth - availWidth) < 0.5 { return }
        lastFittedContainerWidth = availWidth

        guard let nameCol = tableColumn(withIdentifier: HierarchicalColumnID.name) else { return }
        let visibleOtherCols = tableColumns.filter { !$0.isHidden && $0.identifier != HierarchicalColumnID.name }
        let otherWidth = visibleOtherCols.reduce(CGFloat(0)) { $0 + $1.width }
        let visibleCount = visibleOtherCols.count + 1
        let spacing = intercellSpacing.width * CGFloat(max(0, visibleCount - 1))
        let targetNameWidth = max(nameCol.minWidth, floor(availWidth - otherWidth - spacing))
        if abs(nameCol.width - targetNameWidth) > 0.5 {
            nameCol.width = targetNameWidth
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    /// Hide AppKit's native disclosure button so our custom chevron aligns exactly with `TreeGuideRowView`.
    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        .zero
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let pt = convert(event.locationInWindow, from: nil)
        actionHandler?.handleHoverRowChanged(row(at: pt))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        actionHandler?.handleHoverRowChanged(-1)
    }

    override func mouseDown(with event: NSEvent) {
        actionHandler?.handleFocus()
        super.mouseDown(with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 {
            let pt = convert(event.locationInWindow, from: nil)
            actionHandler?.handleMiddleClick(atRow: row(at: pt))
            return
        }
        super.otherMouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let pt = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: pt)
        return actionHandler?.buildContextMenu(forRow: clickedRow)
    }

    override func keyDown(with event: NSEvent) {
        if actionHandler?.handleKeyDown(event) == true {
            return
        }
        super.keyDown(with: event)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        actionHandler?.handleHoverRowChanged(-1)
    }

    // MARK: - Quick Look Responder Chain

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

// MARK: - Custom Minimal Translucent Table Header (Replaces Legacy Gray System Header)

@MainActor
private final class FolioTableHeaderCell: NSTableHeaderCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        // Painted cleanly by FolioTableHeaderView.draw(_:) with zero legacy gray box chrome.
    }

    override func drawSortIndicator(withFrame cellFrame: NSRect, in controlView: NSView, ascending: Bool, priority: Int) {
        // Painted crisply by FolioTableHeaderView.draw(_:).
    }
}

@MainActor
private final class FolioTableCornerView: NSView {
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // Under macOS overlay scrollers, FolioTableHeaderView already paints the full width;
        // filling an opaque box here would clip the right-aligned "大小" column header.
        guard enclosingScrollView?.scrollerStyle == .legacy else { return }
        FolioColors.nsCanvas.setFill()
        bounds.fill()
        FolioColors.nsBorderSubtle.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 0.5).fill()
    }
}

@MainActor
private final class FolioTableHeaderView: NSTableHeaderView {
    var sortedColumnID: NSUserInterfaceItemIdentifier?
    var sortAscending: Bool = true
    private var hoveredColumnIndex: Int = -1
    private var headerTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = headerTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        headerTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let pt = convert(event.locationInWindow, from: nil)
        let col = column(at: pt)
        if col != hoveredColumnIndex {
            hoveredColumnIndex = col
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if hoveredColumnIndex != -1 {
            hoveredColumnIndex = -1
            needsDisplay = true
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        FolioColors.nsCanvas.setFill()
        bounds.fill()

        guard let tableView else { return }
        let columns = tableView.tableColumns
        let visibleIndices = columns.indices.filter { !columns[$0].isHidden }
        let titleFont = NSFont.systemFont(ofSize: 11, weight: .medium)
        let chevronCfg = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)

        for (pos, colIdx) in visibleIndices.enumerated() {
            let col = columns[colIdx]
            let rect = headerRect(ofColumn: colIdx)
            guard rect.width > 4 else { continue }

            let isHovered = (colIdx == hoveredColumnIndex)
            let isSorted = (col.identifier == sortedColumnID)

            // Soft translucent hover pill
            if isHovered {
                let pillRect = rect.insetBy(dx: 3, dy: 3)
                let pill = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)
                FolioColors.nsHover.setFill()
                pill.fill()
            }

            // Middle 45% hairline 0.5pt separator between adjacent columns
            if pos < visibleIndices.count - 1 {
                let sepHeight = rect.height * 0.45
                let sepY = rect.minY + (rect.height - sepHeight) * 0.5
                let sepX = floor(rect.maxX) - 0.5
                FolioColors.nsBorderSubtle.setFill()
                NSRect(x: sepX, y: sepY, width: 0.5, height: sepHeight).fill()
            }

            let textColor: NSColor
            if isSorted {
                textColor = FolioColors.nsTextPrimary
            } else if isHovered {
                textColor = FolioColors.nsTextSecondary
            } else {
                textColor = FolioColors.nsTextTertiary
            }

            let attrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: textColor
            ]
            let titleStr = col.title as NSString
            let textSize = titleStr.size(withAttributes: attrs)
            let textY = floor(rect.minY + (rect.height - textSize.height) * 0.5)

            let textWidth = ceil(textSize.width) + 2
            let arrowSize: CGFloat = isSorted ? 10 : 0
            let arrowGap: CGFloat = isSorted ? 4 : 0
            let totalContentWidth = textWidth + arrowGap + arrowSize

            let rightMargin: CGFloat = (col.headerCell.alignment == .right) ? 16 : 6
            let textX: CGFloat
            if col.headerCell.alignment == .right {
                textX = max(rect.minX + 6, rect.maxX - rightMargin - totalContentWidth)
            } else {
                let leadPad: CGFloat = (col.identifier == HierarchicalColumnID.name) ? 14 : 8
                textX = rect.minX + leadPad
            }

            let availWidth = max(0, rect.maxX - textX - arrowGap - arrowSize - rightMargin)
            let drawRect = NSRect(x: textX, y: textY, width: min(textWidth, availWidth), height: ceil(textSize.height))
            titleStr.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)

            if isSorted {
                let symbolName = sortAscending ? "chevron.up" : "chevron.down"
                if let chevron = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                    .withSymbolConfiguration(chevronCfg) {
                    let tinted = chevron.tinted(with: FolioColors.nsAccent)
                    let imgX = min(textX + textWidth + arrowGap, rect.maxX - arrowSize - max(5, rightMargin - 2))
                    let imgY = floor(rect.minY + (rect.height - arrowSize) * 0.5)
                    tinted.draw(in: NSRect(x: imgX, y: imgY, width: arrowSize, height: arrowSize))
                }
            }
        }

        // Crisp 0.5pt bottom border blending cleanly with canvas
        FolioColors.nsBorderSubtle.setFill()
        NSRect(x: 0, y: bounds.maxY - 0.5, width: bounds.width, height: 0.5).fill()
    }
}

private extension NSImage {
    func tinted(with color: NSColor) -> NSImage {
        let targetSize = self.size
        guard targetSize.width > 0 && targetSize.height > 0 else { return self }
        let image = NSImage(size: targetSize, flipped: false) { [self] rect in
            self.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        return image
    }
}

// MARK: - Smoothly Rotating Disclosure Chevron with Hover Circle

@MainActor
private final class FolioDisclosureButton: NSView {
    private let hoverCircleLayer = CALayer()
    private let chevronLayer = CALayer()
    private var trackingArea: NSTrackingArea?
    private var isHovering = false
    private var isPressed = false
    private var isExpandedState = false
    private var isEnabledState = false
    private var isActiveSelectedState = false

    var onClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        hoverCircleLayer.cornerRadius = 9
        hoverCircleLayer.opacity = 0
        layer?.addSublayer(hoverCircleLayer)

        chevronLayer.contentsGravity = .center
        layer?.addSublayer(chevronLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hoverCircleLayer.frame = bounds
        hoverCircleLayer.cornerRadius = min(bounds.width, bounds.height) * 0.5
        chevronLayer.bounds = NSRect(x: 0, y: 0, width: 12, height: 12)
        chevronLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshChevronImage()
        updateHoverVisual(animated: false)
    }

    func configure(isExpandable: Bool, isExpanded: Bool, animated: Bool, isActiveSelected: Bool = false) {
        let prevExpandable = isEnabledState
        let prevExpanded = isExpandedState
        let prevSelected = isActiveSelectedState
        isEnabledState = isExpandable
        isExpandedState = isExpanded
        isActiveSelectedState = isActiveSelected

        chevronLayer.isHidden = !isExpandable
        if !isExpandable {
            isHovering = false
            updateHoverVisual(animated: false)
            return
        }

        if !prevExpandable || chevronLayer.contents == nil || prevSelected != isActiveSelected {
            refreshChevronImage()
        }

        let angle: CGFloat = isExpanded ? -CGFloat.pi / 2.0 : 0
        let targetTransform = CATransform3DMakeRotation(angle, 0, 0, 1)

        if animated && prevExpandable && prevExpanded != isExpanded {
            let anim = CASpringAnimation(keyPath: "transform")
            anim.fromValue = chevronLayer.presentation()?.transform ?? chevronLayer.transform
            anim.toValue = targetTransform
            anim.stiffness = 380
            anim.damping = 26
            anim.duration = anim.settlingDuration
            chevronLayer.transform = targetTransform
            chevronLayer.add(anim, forKey: "chevronRotate")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            chevronLayer.removeAnimation(forKey: "chevronRotate")
            chevronLayer.transform = targetTransform
            CATransaction.commit()
        }
    }

    private func refreshChevronImage() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let tint: NSColor
            if isActiveSelectedState {
                tint = isDark ? NSColor.white : FolioColors.nsAccent
            } else {
                tint = isHovering ? FolioColors.nsTextPrimary : FolioColors.nsTextTertiary
            }
            if let img = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(cfg)?
                .tinted(with: tint) {
                let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
                var proposed = NSRect(origin: .zero, size: img.size)
                chevronLayer.contentsScale = scale
                chevronLayer.contents = img.cgImage(
                    forProposedRect: &proposed,
                    context: nil,
                    hints: [.ctm: AffineTransform(scale: scale)]
                )
            }
        }
    }

    private func updateHoverVisual(animated: Bool) {
        let showCircle = isEnabledState && (isHovering || isPressed)
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.12)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hoverCircleLayer.backgroundColor = (isPressed ? FolioColors.nsAccentSoft : FolioColors.nsHover).cgColor
        }
        hoverCircleLayer.opacity = showCircle ? 1.0 : 0.0
        CATransaction.commit()
        if isEnabledState {
            refreshChevronImage()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabledState else { return }
        isHovering = true
        updateHoverVisual(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        isPressed = false
        updateHoverVisual(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabledState else {
            super.mouseDown(with: event)
            return
        }
        isPressed = true
        updateHoverVisual(animated: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabledState else {
            super.mouseUp(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let inside = bounds.insetBy(dx: -4, dy: -4).contains(pt)
        isPressed = false
        updateHoverVisual(animated: true)
        if inside {
            onClick?()
        }
    }
}

// MARK: - Name Cell View (Indent + Disclosure + Icon + Editable Dimmed Name + iCloud + Tags + Git)

@MainActor
private final class HierarchicalNameCellView: NSTableCellView {
    private let indentSpacer = NSView()
    private let disclosureButton = FolioDisclosureButton()
    private let loadingSpinner = NSProgressIndicator()
    private let iconImageView = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private let iCloudIcon = NSImageView()
    private let tagDotsView = AppKitTagDotsView()
    private let gitPillView = AppKitGitPillView()

    private let stackView = NSStackView()
    private var leadingConstraint: NSLayoutConstraint!
    private var indentWidthConstraint: NSLayoutConstraint!
    private var iconWidthConstraint: NSLayoutConstraint!
    private var iconHeightConstraint: NSLayoutConstraint!

    private var inlineRenameField: FolioInlineRenameField?
    private var renameFieldConstraints: [NSLayoutConstraint] = []

    private var currentItem: FileItem?
    private var currentOptions: BrowserDisplayOptions = BrowserDisplayOptions()
    private var isActiveSelectedState = false
    private var isInlineEditing = false

    var isInlineRenameActive: Bool { isInlineEditing }
    var onToggleExpand: (() -> Void)?
    var onCommitRename: ((String) -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        teardownInlineRename(restoreFocus: false)
        currentItem = nil
        isActiveSelectedState = false
    }

    override func layout() {
        super.layout()
        if isInlineEditing {
            inlineRenameField?.updateMaxWidth(availableRenameMaxWidth())
        }
    }

    private func setupViews() {
        wantsLayer = true
        clipsToBounds = false

        indentSpacer.translatesAutoresizingMaskIntoConstraints = false
        indentWidthConstraint = indentSpacer.widthAnchor.constraint(equalToConstant: 0)
        indentWidthConstraint.isActive = true

        disclosureButton.translatesAutoresizingMaskIntoConstraints = false
        disclosureButton.onClick = { [weak self] in
            self?.onToggleExpand?()
        }
        NSLayoutConstraint.activate([
            disclosureButton.widthAnchor.constraint(equalToConstant: 18),
            disclosureButton.heightAnchor.constraint(equalToConstant: 18)
        ])

        loadingSpinner.style = .spinning
        loadingSpinner.controlSize = .mini
        loadingSpinner.isDisplayedWhenStopped = false
        loadingSpinner.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            loadingSpinner.widthAnchor.constraint(equalToConstant: 14),
            loadingSpinner.heightAnchor.constraint(equalToConstant: 14)
        ])

        iconImageView.imageScaling = .scaleProportionallyUpOrDown
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconWidthConstraint = iconImageView.widthAnchor.constraint(equalToConstant: 18)
        iconHeightConstraint = iconImageView.heightAnchor.constraint(equalToConstant: 18)
        NSLayoutConstraint.activate([iconWidthConstraint, iconHeightConstraint])

        nameField.isEditable = false
        nameField.isSelectable = false
        nameField.isBordered = false
        nameField.drawsBackground = false
        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.maximumNumberOfLines = 1
        nameField.cell?.usesSingleLineMode = true
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        iCloudIcon.imageScaling = .scaleProportionallyDown
        iCloudIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iCloudIcon.widthAnchor.constraint(equalToConstant: 14),
            iCloudIcon.heightAnchor.constraint(equalToConstant: 14)
        ])

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 5
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(indentSpacer)
        stackView.addArrangedSubview(disclosureButton)
        stackView.addArrangedSubview(loadingSpinner)
        stackView.addArrangedSubview(iconImageView)
        stackView.addArrangedSubview(nameField)
        stackView.addArrangedSubview(iCloudIcon)
        stackView.addArrangedSubview(tagDotsView)
        stackView.addArrangedSubview(gitPillView)

        stackView.setCustomSpacing(0, after: indentSpacer)
        stackView.setCustomSpacing(2, after: disclosureButton)

        addSubview(stackView)
        leadingConstraint = stackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        NSLayoutConstraint.activate([
            leadingConstraint,
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func configure(
        item: FileItem,
        depth: Int,
        isExpandable: Bool,
        isExpanded: Bool,
        isLoading: Bool,
        isActiveSelected: Bool = false,
        options: BrowserDisplayOptions
    ) {
        let sameItem = (currentItem?.uri == item.uri)
        if !sameItem && isInlineEditing {
            teardownInlineRename(restoreFocus: false)
        }
        self.currentItem = item
        self.currentOptions = options
        self.isActiveSelectedState = isActiveSelected
        let metrics = options.density.metrics

        leadingConstraint.constant = metrics.rowHorizontalInset + 7
        indentWidthConstraint.constant = CGFloat(depth) * metrics.treeIndentPerLevel
        iconWidthConstraint.constant = metrics.listIconSize
        iconHeightConstraint.constant = metrics.listIconSize

        if isLoading {
            disclosureButton.isHidden = true
            loadingSpinner.isHidden = false
            loadingSpinner.startAnimation(nil)
        } else {
            loadingSpinner.stopAnimation(nil)
            loadingSpinner.isHidden = true
            disclosureButton.isHidden = false
            disclosureButton.configure(
                isExpandable: isExpandable,
                isExpanded: isExpanded,
                animated: sameItem,
                isActiveSelected: isActiveSelected
            )
        }

        iconImageView.image = FolioIcons.nsIcon(for: item, size: metrics.listIconSize)

        if !isInlineEditing {
            nameField.alphaValue = 1
            iCloudIcon.alphaValue = 1
            tagDotsView.alphaValue = 1
            gitPillView.alphaValue = 1
            nameField.attributedStringValue = BrowserFormatters.makeFilenameAttributedString(
                for: item,
                density: options.density,
                dimExtension: options.dimFileExtension,
                isActiveSelected: isActiveSelected
            )
        } else {
            nameField.alphaValue = 0
            iCloudIcon.alphaValue = 0
            tagDotsView.alphaValue = 0
            gitPillView.alphaValue = 0
            inlineRenameField?.updateMaxWidth(availableRenameMaxWidth())
        }

        // iCloud badge
        switch item.iCloudStatus {
        case .notApplicable, .current:
            iCloudIcon.isHidden = true
        case .notDownloaded:
            iCloudIcon.isHidden = false
            iCloudIcon.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: "仅在 iCloud")
            iCloudIcon.contentTintColor = FolioColors.nsTextSecondary
        case .downloading:
            iCloudIcon.isHidden = false
            iCloudIcon.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "正在下载")
            iCloudIcon.contentTintColor = FolioColors.nsAccent
        case .uploading:
            iCloudIcon.isHidden = false
            iCloudIcon.image = NSImage(systemSymbolName: "icloud.and.arrow.up", accessibilityDescription: "正在上传")
            iCloudIcon.contentTintColor = FolioColors.nsAccent
        case .error:
            iCloudIcon.isHidden = false
            iCloudIcon.image = NSImage(systemSymbolName: "exclamationmark.icloud", accessibilityDescription: "同步异常")
            iCloudIcon.contentTintColor = FolioColors.nsGitDeleted
        }

        // Color tag dots
        if options.showColorTags && !item.tags.isEmpty {
            tagDotsView.isHidden = false
            tagDotsView.tags = item.tags
        } else {
            tagDotsView.isHidden = true
        }

        // Git status pill
        if options.showGitStatus, let git = item.gitStatus, git != .clean, !git.shortCode.isEmpty {
            gitPillView.isHidden = false
            gitPillView.configure(status: git)
        } else {
            gitPillView.isHidden = true
        }
    }

    private func availableRenameMaxWidth() -> CGFloat {
        let iconMaxX = iconImageView.convert(iconImageView.bounds, to: self).maxX
        let trailingMargin: CGFloat = 8.0
        let leadingGap: CGFloat = 2.0
        return max(InlineRenameSizing.defaultMinWidth, bounds.width - iconMaxX - leadingGap - trailingMargin)
    }

    func beginInlineRename() {
        guard let item = currentItem, !isInlineEditing else { return }
        isInlineEditing = true

        nameField.alphaValue = 0
        iCloudIcon.alphaValue = 0
        tagDotsView.alphaValue = 0
        gitPillView.alphaValue = 0

        let renameField = FolioInlineRenameField()
        addSubview(renameField)
        let constraints = [
            renameField.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: 2.0),
            renameField.centerYAnchor.constraint(equalTo: centerYAnchor),
            renameField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8.0)
        ]
        NSLayoutConstraint.activate(constraints)
        self.inlineRenameField = renameField
        self.renameFieldConstraints = constraints

        layoutSubtreeIfNeeded()
        renameField.configureStyle(
            font: FolioTypography.nsItemFont(currentOptions.density, medium: item.isDirectory),
            density: currentOptions.density,
            alignment: .left,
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
            nameField.attributedStringValue = BrowserFormatters.makeFilenameAttributedString(
                for: item,
                density: currentOptions.density,
                dimExtension: currentOptions.dimFileExtension,
                isActiveSelected: isActiveSelectedState
            )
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
        nameField.alphaValue = 1
        iCloudIcon.alphaValue = 1
        tagDotsView.alphaValue = 1
        gitPillView.alphaValue = 1

        if restoreFocus {
            window?.makeFirstResponder(superview?.superview)
        }
    }
}

// MARK: - Auxiliary AppKit Cells & Mini Badges

@MainActor
private final class HierarchicalMetaCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private var trailingConstraint: NSLayoutConstraint!

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        trailingConstraint = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            trailingConstraint,
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String, font: NSFont, color: NSColor, alignment: NSTextAlignment) {
        label.stringValue = text
        label.font = font
        label.textColor = color
        label.alignment = alignment
        trailingConstraint.constant = (alignment == .right) ? -16 : -10
    }
}

@MainActor
private final class WindowsGroupHeaderCellView: NSTableCellView {
    private let chevronView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let lineView = NSView()
    private var trackingArea: NSTrackingArea?
    private var isHovering = false
    private var isExpandedState = true
    private var onClick: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true

        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = FolioColors.nsTextSecondary
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        lineView.wantsLayer = true
        lineView.layer?.backgroundColor = FolioColors.nsBorderSubtle.cgColor
        lineView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(chevronView)
        addSubview(titleLabel)
        addSubview(lineView)

        NSLayoutConstraint.activate([
            chevronView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 11),
            chevronView.heightAnchor.constraint(equalToConstant: 11),
            titleLabel.leadingAnchor.constraint(equalTo: chevronView.trailingAnchor, constant: 5),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            lineView.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 10),
            lineView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            lineView.heightAnchor.constraint(equalToConstant: 0.5),
            lineView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshVisuals()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovering = false
        onClick = nil
    }

    func configure(title: String, isExpanded: Bool, onClick: @escaping () -> Void) {
        isExpandedState = isExpanded
        titleLabel.stringValue = title
        self.onClick = onClick
        refreshVisuals()
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpandedState != expanded else { return }
        isExpandedState = expanded
        refreshVisuals()
    }

    private func refreshVisuals() {
        let symbol = isExpandedState ? "chevron.down" : "chevron.right"
        let cfg = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)
        let color = isHovering ? FolioColors.nsAccent : FolioColors.nsTextSecondary
        chevronView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        chevronView.contentTintColor = color
        titleLabel.textColor = color
        effectiveAppearance.performAsCurrentDrawingAppearance {
            lineView.layer?.backgroundColor = FolioColors.nsBorderSubtle.cgColor
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHovering {
            let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 2), xRadius: 6, yRadius: 6)
            FolioColors.nsHover.setFill()
            pill.fill()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        refreshVisuals()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        refreshVisuals()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

@MainActor
private final class LoadingPlaceholderCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "正在加载…")
    private var leadingConstraint: NSLayoutConstraint!

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.font = NSFont.systemFont(ofSize: 11.5)
        label.textColor = FolioColors.nsTextTertiary
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        leadingConstraint = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24)
        NSLayoutConstraint.activate([
            leadingConstraint,
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(depth: Int, metrics: DensityMetrics) {
        leadingConstraint.constant = metrics.rowHorizontalInset + 24 + CGFloat(depth) * metrics.treeIndentPerLevel
    }
}

/// Inline error row rendered under an expanded directory whose child fetch failed.
/// Shows the localized failure message and a 「重试」 button that routes back to the coordinator.
@MainActor
private final class ChildLoadErrorCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let retryButton = NSButton(title: HierarchicalTreeRowModel.retryActionTitle, target: nil, action: nil)
    private var leadingConstraint: NSLayoutConstraint!
    private var onRetry: (() -> Void)?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        iconView.contentTintColor = FolioColors.nsGitDeleted
        iconView.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = NSFont.systemFont(ofSize: 11.5)
        messageLabel.textColor = FolioColors.nsTextSecondary
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        retryButton.target = self
        retryButton.action = #selector(handleRetry)
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.setContentHuggingPriority(.required, for: .horizontal)
        retryButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(messageLabel)
        addSubview(retryButton)

        leadingConstraint = iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28)
        NSLayoutConstraint.activate([
            leadingConstraint,
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),
            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: retryButton.leadingAnchor, constant: -8),
            retryButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            retryButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        row: HierarchicalChildErrorRow,
        depth: Int,
        metrics: DensityMetrics,
        onRetry: @escaping () -> Void
    ) {
        leadingConstraint.constant = metrics.rowHorizontalInset + 24 + CGFloat(depth) * metrics.treeIndentPerLevel
        messageLabel.stringValue = row.displayText
        messageLabel.toolTip = row.message
        retryButton.title = row.retryTitle
        retryButton.setAccessibilityLabel("\(row.retryTitle)：\(row.message)")
        self.onRetry = onRetry
    }

    @objc private func handleRetry() {
        onRetry?()
    }
}

@MainActor
final class AppKitTagDotsView: NSView {
    var tags: [TagColor] = [] {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        let count = min(tags.count, 3)
        guard count > 0 else { return NSSize(width: 0, height: 12) }
        return NSSize(width: CGFloat(7 + (count - 1) * 5 + 2), height: 12)
    }

    override func draw(_ dirtyRect: NSRect) {
        let visible = Array(tags.prefix(3))
        for (idx, tag) in visible.enumerated() {
            let rect = NSRect(x: CGFloat(idx * 5) + 1, y: 2.5, width: 7, height: 7)
            let path = NSBezierPath(ovalIn: rect)
            FolioColors.nsTagColor(tag).setFill()
            path.fill()
            FolioColors.nsCanvas.withAlphaComponent(0.85).setStroke()
            path.lineWidth = 0.8
            path.stroke()
        }
    }
}

@MainActor
final class AppKitGitPillView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var tintColor: NSColor = FolioColors.nsGitModified

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(status: GitFileStatus) {
        tintColor = FolioColors.nsGitColor(for: status)
        label.stringValue = status.shortCode
        label.textColor = tintColor
        toolTip = status.localizedLabel
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        tintColor.withAlphaComponent(0.15).setFill()
        path.fill()
    }
}

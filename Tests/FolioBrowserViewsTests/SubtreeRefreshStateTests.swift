import AppKit
import Foundation
import SwiftUI
import Testing
import FolioCore
@testable import FolioBrowserViews

// MARK: - Batch 3 / Item 8: expanded-subtree and Miller-column refresh
//
// * Hierarchical list: refreshing the root must re-fetch currently expanded directories (and
//   never reuse stale cached subtrees); a failed child fetch must NOT be cached as a loaded empty
//   directory, so re-expanding/refreshing retries; a successfully loaded empty directory stays
//   loaded and does not loop.
// * Miller columns: refresh must reload every currently open nested column in the chain; a failed
//   column stays retryable and is never mistaken for a loaded empty folder.

@Suite("Expanded subtree cache state (item 8 list)")
struct ExpandedSubtreeCacheTests {
    private let a = FileURI.file("/folio/a")
    private let b = FileURI.file("/folio/b")
    private let nested = FileURI.file("/folio/a/nested")

    @Test("refresh invalidates cached subtrees and reloads every expanded directory")
    func refreshReloadsExpandedChildren() {
        var cache = ExpandedSubtreeCache()
        var fetched: [FileURI] = []
        func ensureLoaded(_ uri: FileURI) {
            if cache.beginLoadIfNeeded(uri) {
                fetched.append(uri)
                cache.loadSucceeded(uri)
            }
        }

        let expanded: Set<FileURI> = [a, b]
        ensureLoaded(a)
        ensureLoaded(b)
        // Expanding an already-loaded (including empty) directory must not re-fetch.
        ensureLoaded(a)
        ensureLoaded(b)
        #expect(fetched == [a, b])
        #expect(cache.isLoaded(a))
        #expect(cache.isLoaded(b))

        // Root refresh: all cached subtrees are stale; expanded directories are re-fetched.
        let plan = cache.invalidateForRefresh(expandedURIs: expanded)
        #expect(plan == [a, b])
        #expect(cache.needsLoad(a))
        #expect(cache.needsLoad(b))
        #expect(!cache.isLoaded(a))

        for uri in plan {
            ensureLoaded(uri)
        }
        #expect(fetched == [a, b, a, b], "refresh must re-fetch expanded children")
        #expect(cache.isLoaded(a))
        #expect(cache.isLoaded(b))
    }

    @Test("refresh plan is top-down so nested expansions can be restored as parents load")
    func refreshPlanTopDown() {
        var cache = ExpandedSubtreeCache()
        cache.loadSucceeded(nested)
        cache.loadSucceeded(b)
        let plan = cache.invalidateForRefresh(expandedURIs: [nested, b, a])
        #expect(plan == [a, b, nested], "shallower directories must precede deeper ones")
        #expect(cache.needsLoad(nested))
    }

    @Test("a failed child fetch is never cached as a loaded empty directory")
    func failureIsNotLoadedEmpty() {
        var cache = ExpandedSubtreeCache()
        #expect(cache.needsLoad(a))
        let started = cache.beginLoadIfNeeded(a)
        #expect(started)
        #expect(cache.isLoading(a))
        cache.loadFailed(a, message: "permission denied")

        #expect(cache.state(for: a) == .failed(message: "permission denied"))
        #expect(!cache.isLoaded(a), "failure must not become .loaded")
        #expect(cache.needsLoad(a), "a failed directory must remain retryable")
        let retried = cache.beginLoadIfNeeded(a)
        #expect(retried, "re-expand after failure must retry")
        #expect(cache.isLoading(a))
    }

    @Test("after failure, re-expanding or refreshing retries and can succeed")
    func retryAfterFailure() {
        var cache = ExpandedSubtreeCache()
        cache.loadFailed(a, message: "timed out")
        #expect(cache.needsLoad(a))

        // Re-expand retry succeeds.
        let started = cache.beginLoadIfNeeded(a)
        #expect(started)
        cache.loadSucceeded(a)
        #expect(cache.isLoaded(a))
        #expect(!cache.needsLoad(a))

        // Refresh retry after a previous failure also succeeds.
        cache.loadFailed(b, message: "offline")
        let plan = cache.invalidateForRefresh(expandedURIs: [a, b])
        #expect(plan == [a, b])
        for uri in plan {
            let didStart = cache.beginLoadIfNeeded(uri)
            #expect(didStart)
            cache.loadSucceeded(uri)
        }
        #expect(cache.isLoaded(a))
        #expect(cache.isLoaded(b))
    }

    @Test("a successfully loaded empty directory stays loaded and does not loop fetches")
    func emptyLoadedDoesNotLoop() {
        var cache = ExpandedSubtreeCache()
        var fetchCount = 0
        func expand() {
            if cache.beginLoadIfNeeded(a) {
                fetchCount += 1
                cache.loadSucceeded(a) // success with zero children
            }
        }

        expand()
        #expect(fetchCount == 1)
        #expect(cache.state(for: a) == .loaded)
        #expect(cache.isLoaded(a))
        #expect(!cache.needsLoad(a))

        // Re-expanding / re-rendering the empty directory must not fetch again.
        expand()
        expand()
        #expect(fetchCount == 1, "loaded-empty directory must not trigger repeated loads")

        // An explicit refresh still re-fetches it once (to discover new children).
        let plan = cache.invalidateForRefresh(expandedURIs: [a])
        #expect(plan == [a])
        expand()
        #expect(fetchCount == 2)
        #expect(cache.isLoaded(a))
    }

    @Test("beginLoadIfNeeded is idempotent while a load is already in flight")
    func inFlightLoadIsNotDuplicated() {
        var cache = ExpandedSubtreeCache()
        let first = cache.beginLoadIfNeeded(a)
        #expect(first)
        let second = cache.beginLoadIfNeeded(a)
        #expect(!second, "a loading directory must not start a second fetch")
        cache.loadFailed(a)
        let afterFailure = cache.beginLoadIfNeeded(a)
        #expect(afterFailure)
    }

    @Test("selective invalidation only drops the requested directories")
    func selectiveInvalidation() {
        var cache = ExpandedSubtreeCache()
        cache.loadSucceeded(a)
        cache.loadSucceeded(b)
        cache.invalidate([a])
        #expect(cache.needsLoad(a))
        #expect(cache.isLoaded(b))
        #expect(cache.state(for: FileURI.file("/folio/never-seen")) == .notLoaded)
    }
}

// MARK: - Miller Column Refresh State

@Suite("Miller column refresh state (item 8 columns)")
struct MillerColumnRefreshStateTests {
    private let root = FileURI.file("/folio")
    private let sub = FileURI.file("/folio/sub")
    private let deep = FileURI.file("/folio/sub/deep")

    private func state(
        root: (isLoading: Bool, error: String?, count: Int),
        nested: [(id: FileURI, isLoading: Bool, error: String?, count: Int, selected: FileURI?)]
    ) -> MillerColumnRefreshState {
        var columns: [MillerColumnRefreshState.Column] = [
            .init(
                id: self.root,
                isLoading: root.isLoading,
                errorMessage: root.error,
                itemCount: root.count,
                selectedURI: sub
            )
        ]
        for column in nested {
            columns.append(
                .init(
                    id: column.id,
                    isLoading: column.isLoading,
                    errorMessage: column.error,
                    itemCount: column.count,
                    selectedURI: column.selected
                )
            )
        }
        return MillerColumnRefreshState(rootID: self.root, columns: columns)
    }

    @Test("refresh reloads every open nested column in chain order, including deeper columns")
    func nestedColumnsToReload() {
        let state = state(
            root: (false, nil, 2),
            nested: [
                (sub, false, nil, 2, deep),
                (deep, false, nil, 1, nil)
            ]
        )
        #expect(state.nestedColumnIDsToReload == [sub, deep])
        #expect(state.failedColumnIDs.isEmpty)
        #expect(state.isColumnLoadedSuccessfully(at: 0))
        #expect(state.isColumnLoadedSuccessfully(at: 1))
        #expect(state.isColumnLoadedSuccessfully(at: 2))
    }

    @Test("a successfully loaded empty nested column counts as loaded and reusable")
    func loadedEmptyColumn() {
        let state = state(
            root: (false, nil, 1),
            nested: [(sub, false, nil, 0, nil)]
        )
        #expect(state.isColumnLoadedSuccessfully(at: 1))
        #expect(state.isEmptyLoadedColumn(at: 1), "empty + no error = loaded empty directory")
        #expect(!state.isEmptyLoadedColumn(at: 0), "non-empty root is not an empty column")
        #expect(state.failedColumnIDs.isEmpty)
        #expect(state.canReuseNextColumn(for: sub, afterColumn: 0))
        // Refresh still re-fetches every open nested column (to discover newly added children).
        #expect(state.nestedColumnIDsToReload == [sub])
    }

    @Test("a failed nested column is not loaded empty, cannot be reused, and is reloaded on refresh")
    func failedColumnIsRetryable() {
        let state = state(
            root: (false, nil, 1),
            nested: [(sub, false, "permission denied", 0, nil)]
        )
        #expect(state.failedColumnIDs == [sub])
        #expect(!state.isColumnLoadedSuccessfully(at: 1))
        #expect(!state.isEmptyLoadedColumn(at: 1), "failure must never masquerade as an empty folder")
        #expect(!state.canReuseNextColumn(for: sub, afterColumn: 0), "re-selecting must retry the failed column")
        #expect(state.nestedColumnIDsToReload == [sub], "refresh must retry the failed column")
    }

    @Test("a still-loading next column is reused in place but never counted as loaded")
    func loadingColumnReusedButNotLoaded() {
        let state = state(
            root: (false, nil, 1),
            nested: [(sub, true, nil, 0, nil)]
        )
        #expect(!state.isColumnLoadedSuccessfully(at: 1))
        #expect(state.canReuseNextColumn(for: sub, afterColumn: 0), "in-flight load must not be restarted")
        #expect(!state.isEmptyLoadedColumn(at: 1))
    }

    @Test("canReuseNextColumn requires both the right container URI and a successful load")
    func reuseRequiresMatchingContainer() {
        let state = state(
            root: (false, nil, 3),
            nested: [
                (sub, false, nil, 2, deep),
                (deep, false, nil, 1, nil)
            ]
        )
        #expect(state.canReuseNextColumn(for: sub, afterColumn: 0))
        #expect(state.canReuseNextColumn(for: deep, afterColumn: 1))
        #expect(!state.canReuseNextColumn(for: deep, afterColumn: 0))
        #expect(!state.canReuseNextColumn(for: sub, afterColumn: 1))
        #expect(!state.canReuseNextColumn(for: sub, afterColumn: 2), "no column after the last one")
    }
}

// MARK: - Real MillerColumnsStore refresh/retry integration (headless, real local FS + VFSRouter)

@Suite("MillerColumnsStore refresh and retry (item 8)")
@MainActor
final class MillerColumnsStoreRefreshTests {
    private let options = BrowserDisplayOptions()

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MillerColumnsStoreRefreshTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ name: String, in dir: URL) throws {
        try Data("x".utf8).write(to: dir.appendingPathComponent(name))
    }

    private func makeFolder(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func rootItems(_ root: FileURI, router: VFSRouter) async throws -> [FileItem] {
        try await router.listAllItems(at: root, options: options.listOptions)
    }

    private func syncedStore(
        root: FileURI,
        router: VFSRouter
    ) async throws -> (store: MillerColumnsStore, items: [FileItem]) {
        let items = try await rootItems(root, router: router)
        let store = MillerColumnsStore()
        store.syncRoot(
            directoryURI: root,
            items: items,
            selectedURIs: [],
            options: options,
            router: router
        )
        return (store, items)
    }

    @Test("refresh reloads all currently open nested columns, including deeper ones")
    func refreshReloadsOpenChain() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let subURL = try makeFolder("sub", in: base)
        let deepURL = try makeFolder("deep", in: subURL)
        try write("root.txt", in: base)
        try write("sub-original.txt", in: subURL)
        try write("deep-original.txt", in: deepURL)

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let (store, items) = try await syncedStore(root: root, router: router)
        let subItem = try #require(items.first(where: { $0.name == "sub" }))

        store.select(item: subItem, inColumn: 0, options: options, router: router)
        let loadedSubColumn = await waitUntil {
            store.columns.count == 2 && !store.columns[1].isLoading
        }
        #expect(loadedSubColumn)
        let subColumnItems = store.columns[1].items
        let deepItem = try #require(subColumnItems.first(where: { $0.name == "deep" }))
        #expect(subColumnItems.contains(where: { $0.name == "sub-original.txt" }))

        store.select(item: deepItem, inColumn: 1, options: options, router: router)
        let loadedDeepColumn = await waitUntil {
            store.columns.count == 3 && !store.columns[2].isLoading
        }
        #expect(loadedDeepColumn)
        #expect(store.columns[2].items.contains(where: { $0.name == "deep-original.txt" }))
        #expect(store.refreshState.nestedColumnIDsToReload == [subURL.millerURI, deepURL.millerURI])

        // Mutate both open nested directories and the root, then refresh the root items.
        try write("sub-new.txt", in: subURL)
        try write("deep-new.txt", in: deepURL)
        try write("root-new.txt", in: base)
        let refreshedRootItems = try await rootItems(root, router: router)
        store.syncRoot(
            directoryURI: root,
            items: refreshedRootItems,
            selectedURIs: [],
            options: options,
            router: router
        )

        let refreshed = await waitUntil {
            store.columns.count == 3
                && !store.columns[0].isLoading
                && !store.columns[1].isLoading
                && !store.columns[2].isLoading
                && store.columns[1].items.contains(where: { $0.name == "sub-new.txt" })
                && store.columns[2].items.contains(where: { $0.name == "deep-new.txt" })
        }
        #expect(refreshed, "refresh must reload every open nested column in the chain")
        #expect(store.columns[0].items.contains(where: { $0.name == "root-new.txt" }))
        #expect(store.columns[1].errorMessage == nil)
        #expect(store.columns[2].errorMessage == nil)
        #expect(store.columns[1].selectedURI == deepURL.millerURI, "valid selection survives refresh")
    }

    @Test("reloadChildren command re-fetches open nested columns")
    func reloadChildrenCommand() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let subURL = try makeFolder("sub", in: base)
        try write("original.txt", in: subURL)

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let (store, items) = try await syncedStore(root: root, router: router)
        let subItem = try #require(items.first(where: { $0.name == "sub" }))
        store.select(item: subItem, inColumn: 0, options: options, router: router)
        let loadedSubColumn = await waitUntil { store.columns.count == 2 && !store.columns[1].isLoading }
        #expect(loadedSubColumn)

        try write("added.txt", in: subURL)
        store.handleCommand(
            BrowserViewCommand(.reloadChildren),
            options: options,
            router: router
        )
        let reloaded = await waitUntil {
            !store.columns[1].isLoading
                && store.columns[1].items.contains(where: { $0.name == "added.txt" })
        }
        #expect(reloaded, ".reloadChildren must refresh the open nested column")
    }

    @Test("failed column is not cached as empty and is retried on refresh and re-selection")
    func failedColumnRetry() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let fragileURL = try makeFolder("fragile", in: base)
        try write("old.txt", in: fragileURL)

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let (store, items) = try await syncedStore(root: root, router: router)
        let fragileItem = try #require(items.first(where: { $0.name == "fragile" }))
        store.select(item: fragileItem, inColumn: 0, options: options, router: router)
        let initialLoad = await waitUntil { store.columns.count == 2 && !store.columns[1].isLoading }
        #expect(initialLoad)
        #expect(store.columns[1].items.contains(where: { $0.name == "old.txt" }))
        #expect(store.columns[1].errorMessage == nil)

        // Make the nested directory unreadable by removing it, then refresh: the load must fail
        // with an explicit error, not look like a loaded empty folder.
        try FileManager.default.removeItem(at: fragileURL)
        store.refreshOpenColumns(options: options, router: router)
        let failedRefresh = await waitUntil {
            store.columns.count == 2 && !store.columns[1].isLoading && store.columns[1].errorMessage != nil
        }
        #expect(failedRefresh)
        #expect(store.columns[1].errorMessage != nil, "failed refresh must surface an error")
        #expect(store.columns[1].items.isEmpty)
        #expect(store.refreshState.failedColumnIDs == [fragileURL.millerURI])
        #expect(!store.refreshState.canReuseNextColumn(for: fragileURL.millerURI, afterColumn: 0))
        #expect(!store.refreshState.isEmptyLoadedColumn(at: 1))

        // Restore the directory; re-selecting the folder (locate) must retry and succeed.
        try FileManager.default.createDirectory(at: fragileURL, withIntermediateDirectories: true)
        try write("recovered.txt", in: fragileURL)
        store.locateItem(fragileItem.uri, options: options, router: router, onLocated: nil)
        let recovered = await waitUntil {
            store.columns.count == 2
                && !store.columns[1].isLoading
                && store.columns[1].items.contains(where: { $0.name == "recovered.txt" })
        }
        #expect(recovered, "re-selecting a failed column must retry the fetch")
        #expect(store.columns[1].errorMessage == nil)
        #expect(store.refreshState.failedColumnIDs.isEmpty)
        #expect(store.refreshState.isColumnLoadedSuccessfully(at: 1))
    }

    @Test("refresh can also retry a failed column directly")
    func refreshRetriesFailedColumn() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let fragileURL = try makeFolder("fragile", in: base)
        try write("old.txt", in: fragileURL)

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let (store, items) = try await syncedStore(root: root, router: router)
        let fragileItem = try #require(items.first(where: { $0.name == "fragile" }))
        store.select(item: fragileItem, inColumn: 0, options: options, router: router)
        let initialLoad = await waitUntil { store.columns.count == 2 && !store.columns[1].isLoading }
        #expect(initialLoad)

        try FileManager.default.removeItem(at: fragileURL)
        store.refreshOpenColumns(options: options, router: router)
        let failedRefresh = await waitUntil {
            store.columns.count == 2 && !store.columns[1].isLoading && store.columns[1].errorMessage != nil
        }
        #expect(failedRefresh)

        try FileManager.default.createDirectory(at: fragileURL, withIntermediateDirectories: true)
        try write("after-retry.txt", in: fragileURL)
        store.refreshOpenColumns(options: options, router: router)
        let retried = await waitUntil {
            store.columns.count == 2
                && !store.columns[1].isLoading
                && store.columns[1].errorMessage == nil
                && store.columns[1].items.contains(where: { $0.name == "after-retry.txt" })
        }
        #expect(retried)
        #expect(store.refreshState.failedColumnIDs.isEmpty)
    }

    @Test("a successfully loaded empty directory is reused on re-selection without looping")
    func loadedEmptyColumnReuse() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try makeFolder("empty", in: base)

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let (store, items) = try await syncedStore(root: root, router: router)
        let emptyItem = try #require(items.first(where: { $0.name == "empty" }))
        store.select(item: emptyItem, inColumn: 0, options: options, router: router)
        let loadedEmpty = await waitUntil { store.columns.count == 2 && !store.columns[1].isLoading }
        #expect(loadedEmpty)
        #expect(store.columns[1].items.isEmpty)
        #expect(store.columns[1].errorMessage == nil)
        #expect(store.refreshState.isEmptyLoadedColumn(at: 1))
        #expect(store.refreshState.canReuseNextColumn(for: emptyItem.uri, afterColumn: 0))

        // Re-locating the already-open empty folder must reuse the loaded column, not clear it
        // into a "not loaded" state or spin a refresh loop.
        store.locateItem(emptyItem.uri, options: options, router: router, onLocated: nil)
        #expect(store.columns.count == 2)
        #expect(!store.columns[1].isLoading)
        #expect(store.columns[1].errorMessage == nil)
        #expect(store.columns[1].items.isEmpty)
        #expect(store.refreshState.isEmptyLoadedColumn(at: 1))
    }
}

// MARK: - Real HierarchicalListCoordinator + NSOutlineView refresh tests (grouped & flat)

@Suite("HierarchicalListCoordinator grouped reloadChildren regression")
@MainActor
final class HierarchicalListCoordinatorRefreshTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HierarchicalListCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ name: String, in dir: URL) throws {
        try Data("x".utf8).write(to: dir.appendingPathComponent(name))
    }

    private func makeFolder(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func makeOutlineFixture(
        router: VFSRouter
    ) -> (scrollView: NSScrollView, outlineView: FolioOutlineView, coordinator: HierarchicalListCoordinator, getSelection: () -> Set<FileURI>, binding: Binding<Set<FileURI>>) {
        var selection: Set<FileURI> = []
        let binding = Binding<Set<FileURI>>(
            get: { selection },
            set: { selection = $0 }
        )

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let outlineView = FolioOutlineView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folio.col.name"))
        nameCol.width = 320
        outlineView.addTableColumn(nameCol)
        outlineView.outlineTableColumn = nameCol

        let coordinator = HierarchicalListCoordinator(selectedURIs: binding, router: router)
        coordinator.attach(outlineView: outlineView)
        outlineView.dataSource = coordinator
        outlineView.delegate = coordinator
        outlineView.actionHandler = coordinator
        scrollView.documentView = outlineView

        return (scrollView, outlineView, coordinator, { selection }, binding)
    }

    private func itemURI(for outlineItem: Any, in fixture: (scrollView: NSScrollView, outlineView: FolioOutlineView, coordinator: HierarchicalListCoordinator, getSelection: () -> Set<FileURI>, binding: Binding<Set<FileURI>>)) -> FileURI? {
        guard let pbItem = fixture.coordinator.outlineView(fixture.outlineView, pasteboardWriterForItem: outlineItem) as? NSPasteboardItem,
              let raw = pbItem.string(forType: .folioFileURI) else {
            return nil
        }
        return FileURI(rawValue: raw)
    }

    private func childURIs(of parent: Any?, in fixture: (scrollView: NSScrollView, outlineView: FolioOutlineView, coordinator: HierarchicalListCoordinator, getSelection: () -> Set<FileURI>, binding: Binding<Set<FileURI>>)) -> [FileURI] {
        let count = fixture.coordinator.outlineView(fixture.outlineView, numberOfChildrenOfItem: parent)
        return (0..<count).compactMap { idx in
            let child = fixture.coordinator.outlineView(fixture.outlineView, child: idx, ofItem: parent)
            return itemURI(for: child, in: fixture)
        }
    }

    private func visibleRowURIs(in fixture: (scrollView: NSScrollView, outlineView: FolioOutlineView, coordinator: HierarchicalListCoordinator, getSelection: () -> Set<FileURI>, binding: Binding<Set<FileURI>>)) -> [FileURI] {
        (0..<fixture.outlineView.numberOfRows).compactMap { row in
            guard let item = fixture.outlineView.item(atRow: row) else { return nil }
            return itemURI(for: item, in: fixture)
        }
    }

    @Test("grouped list preserves top-level items after trailing .reloadChildren command")
    func groupedListPreservesTopLevelItemsOnReloadChildren() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let projectURL = try makeFolder("ProjectA", in: base)
        try write("readme.md", in: base)
        let readmeURL = base.appendingPathComponent("readme.md")

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let options = BrowserDisplayOptions(groupByKind: true)
        let items = try await router.listAllItems(at: root, options: options.listOptions)
        #expect(items.count == 2)

        let fixture = makeOutlineFixture(router: router)
        // First update: initial directory load (progressive first paint)
        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: nil,
            router: router,
            delegate: nil
        )

        // 2 group headers ("文件夹 · 1", "文件 · 1") + 2 top-level rows = 4 rows
        #expect(fixture.outlineView.numberOfRows == 4)
        let folderGroup = fixture.coordinator.outlineView(fixture.outlineView, child: 0, ofItem: nil)
        let fileGroup = fixture.coordinator.outlineView(fixture.outlineView, child: 1, ofItem: nil)
        #expect(childURIs(of: folderGroup, in: fixture) == [FileURI.fileURL(projectURL)])
        #expect(childURIs(of: fileGroup, in: fixture) == [FileURI.fileURL(readmeURL)])

        // Second update: same items + `.reloadChildren` (exact sequence PaneViewModel emits when
        // listing completes after first paint, on manual reload, or on quiet watcher refresh).
        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: BrowserViewCommand(.reloadChildren),
            router: router,
            delegate: nil
        )

        #expect(
            fixture.outlineView.numberOfRows == 4,
            "trailing .reloadChildren must never clear top-level items under group headers"
        )
        #expect(childURIs(of: folderGroup, in: fixture) == [FileURI.fileURL(projectURL)])
        #expect(childURIs(of: fileGroup, in: fixture) == [FileURI.fileURL(readmeURL)])
        #expect(visibleRowURIs(in: fixture) == [FileURI.fileURL(projectURL), FileURI.fileURL(readmeURL)])
    }

    @Test("grouped list refreshes expanded subfolder on .reloadChildren without losing group rows")
    func groupedListRefreshesExpandedSubfolderOnReloadChildren() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let subURL = try makeFolder("sub", in: base)
        try write("before.txt", in: subURL)
        try write("top.txt", in: base)
        let beforeURI = FileURI.fileURL(subURL.appendingPathComponent("before.txt"))
        let afterURI = FileURI.fileURL(subURL.appendingPathComponent("after.txt"))
        let topURI = FileURI.fileURL(base.appendingPathComponent("top.txt"))

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let options = BrowserDisplayOptions(groupByKind: true)
        let items = try await router.listAllItems(at: root, options: options.listOptions)

        let fixture = makeOutlineFixture(router: router)
        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: nil,
            router: router,
            delegate: nil
        )

        let folderGroup = fixture.coordinator.outlineView(fixture.outlineView, child: 0, ofItem: nil)
        let subNode = fixture.coordinator.outlineView(fixture.outlineView, child: 0, ofItem: folderGroup)
        fixture.outlineView.expandItem(subNode)

        let initialSubLoaded = await waitUntil {
            self.childURIs(of: subNode, in: fixture) == [beforeURI]
                && fixture.outlineView.numberOfRows == 5
        }
        #expect(initialSubLoaded, "expanding subfolder should load its initial child")

        // Add a second file inside the expanded folder and send `.reloadChildren` with unchanged root items.
        try write("after.txt", in: subURL)
        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: BrowserViewCommand(.reloadChildren),
            router: router,
            delegate: nil
        )

        let refreshedSubLoaded = await waitUntil {
            Set(self.childURIs(of: subNode, in: fixture)) == Set([beforeURI, afterURI])
                && fixture.outlineView.numberOfRows == 6
        }
        #expect(refreshedSubLoaded, ".reloadChildren in grouped mode must keep group rows and re-fetch expanded subfolder")
        #expect(childURIs(of: folderGroup, in: fixture) == [FileURI.fileURL(subURL)])
        #expect(visibleRowURIs(in: fixture).contains(topURI))
    }

    @Test("grouped list invalidates collapsed subfolder cache on .reloadChildren without wiping top-level rows")
    func groupedListInvalidatesCollapsedSubfolderOnReloadChildren() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let subURL = try makeFolder("sub", in: base)
        try write("initial.txt", in: subURL)
        let initialURI = FileURI.fileURL(subURL.appendingPathComponent("initial.txt"))
        let addedURI = FileURI.fileURL(subURL.appendingPathComponent("added-while-collapsed.txt"))

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let options = BrowserDisplayOptions(groupByKind: true)
        let items = try await router.listAllItems(at: root, options: options.listOptions)

        let fixture = makeOutlineFixture(router: router)
        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: nil,
            router: router,
            delegate: nil
        )

        let folderGroup = fixture.coordinator.outlineView(fixture.outlineView, child: 0, ofItem: nil)
        let subNode = fixture.coordinator.outlineView(fixture.outlineView, child: 0, ofItem: folderGroup)
        fixture.outlineView.expandItem(subNode)
        let firstLoad = await waitUntil {
            self.childURIs(of: subNode, in: fixture) == [initialURI]
                && fixture.outlineView.numberOfRows == 3
        }
        #expect(firstLoad)

        // Collapse subfolder, add a file on disk, and trigger `.reloadChildren`.
        fixture.outlineView.collapseItem(subNode)
        #expect(fixture.outlineView.numberOfRows == 2)
        try write("added-while-collapsed.txt", in: subURL)

        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: BrowserViewCommand(.reloadChildren),
            router: router,
            delegate: nil
        )

        // Top-level group header + subfolder row must still be visible (2 rows).
        #expect(fixture.outlineView.numberOfRows == 2)
        #expect(childURIs(of: folderGroup, in: fixture) == [FileURI.fileURL(subURL)])

        // Re-expanding the subfolder must fetch the newly added file instead of showing stale cache.
        fixture.outlineView.expandItem(subNode)
        let reExpanded = await waitUntil {
            Set(self.childURIs(of: subNode, in: fixture)) == Set([initialURI, addedURI])
                && fixture.outlineView.numberOfRows == 4
        }
        #expect(reExpanded, "re-expanding a collapsed subfolder after .reloadChildren must fetch fresh children")
    }

    @Test("flat list refreshes expanded subfolder on .reloadChildren")
    func flatListRefreshesExpandedSubfolderOnReloadChildren() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let subURL = try makeFolder("sub", in: base)
        try write("one.txt", in: subURL)
        let oneURI = FileURI.fileURL(subURL.appendingPathComponent("one.txt"))
        let twoURI = FileURI.fileURL(subURL.appendingPathComponent("two.txt"))

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let options = BrowserDisplayOptions(groupByKind: false)
        let items = try await router.listAllItems(at: root, options: options.listOptions)

        let fixture = makeOutlineFixture(router: router)
        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: nil,
            router: router,
            delegate: nil
        )

        let subNode = fixture.coordinator.outlineView(fixture.outlineView, child: 0, ofItem: nil)
        fixture.outlineView.expandItem(subNode)
        let loaded = await waitUntil {
            self.childURIs(of: subNode, in: fixture) == [oneURI]
                && fixture.outlineView.numberOfRows == 2
        }
        #expect(loaded)

        try write("two.txt", in: subURL)
        fixture.coordinator.update(
            directoryURI: root,
            items: items,
            selectedURIs: fixture.getSelection(),
            selectedURIsBinding: fixture.binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: BrowserViewCommand(.reloadChildren),
            router: router,
            delegate: nil
        )

        let reloaded = await waitUntil {
            Set(self.childURIs(of: subNode, in: fixture)) == Set([oneURI, twoURI])
                && fixture.outlineView.numberOfRows == 3
        }
        #expect(reloaded, "flat mode .reloadChildren must re-fetch expanded subfolders")
    }
}

// MARK: - Test convenience

private extension URL {
    /// Local file URI for a filesystem URL (mirrors the view's FileURI.fileURL conversion).
    var millerURI: FileURI { FileURI.fileURL(self) }
}

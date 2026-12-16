import Foundation
import Testing
import FolioCore
@testable import FolioBrowserViews

// MARK: - Batch 3 / Item 7 (view side): multi-selection locate
//
// `PaneViewModel` sets `selectedURIs` to the complete highlight set and then emits a locate
// command. The views must scroll to the target and pulse it, but select the FULL highlight set in
// their native view; they must never overwrite the pane binding with `[targetURI]` or call
// `browserDidSelect` with only one item, and Quick Look must receive every highlighted item.

@Suite("Multi-selection locate resolution (item 7 views)")
struct MultiSelectionLocateTests {

    // MARK: Fixtures

    private let a = FileURI.file("/folio/alpha.txt")
    private let b = FileURI.file("/folio/beta.txt")
    private let c = FileURI.file("/folio/gamma.txt")
    private let d = FileURI.file("/folio/delta.txt")

    private func item(_ uri: FileURI, name: String) -> FileItem {
        FileItem(uri: uri, name: name, kind: .regularFile)
    }

    // MARK: Shared resolver

    @Test("three-item highlight set is preserved even when the target is only the first item")
    func preservesThreeItemSelection() {
        let selection = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: [a, b, c]
        )
        #expect(selection.targetURI == a)
        #expect(selection.highlightURIs == [a, b, c])
        #expect(selection.selection == [a, b, c])
        #expect(selection.selection.count == 3)
        #expect(selection.selection != [a], "must never shrink to only the target")
        #expect(selection.isMultiSelection)
        #expect(!selection.needsBindingSync, "pane already set the full highlight set")
    }

    @Test("binding drift is reported but the resolved selection is never shrunk to the target")
    func bindingDriftKeepsFullHighlightSet() {
        // Pane binding still holds a stale single selection: views must sync to the FULL set.
        let staleSingle = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: [a]
        )
        #expect(staleSingle.selection == [a, b, c])
        #expect(staleSingle.needsBindingSync)
        #expect(staleSingle.selection.count == 3)

        // Binding with an extra stale URI: sync to exactly the highlight set.
        let extra = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: [a, b, c, d]
        )
        #expect(extra.selection == [a, b, c])
        #expect(extra.needsBindingSync)
    }

    @Test("highlight URIs are deduped and the target is always part of the highlight set")
    func normalization() {
        // Duplicate highlights collapse; order of first appearance is kept.
        let deduped = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, b, b, c, a],
            currentSelection: [a, b, c]
        )
        #expect(deduped.highlightURIs == [a, b, c])
        #expect(deduped.selection == [a, b, c])

        // Target omitted from highlights is prepended so it is selected and pulsed too.
        let targetMissing = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [b, c],
            currentSelection: [a, b, c]
        )
        #expect(targetMissing.highlightURIs == [a, b, c])
        #expect(targetMissing.selection == [a, b, c])

        // Empty highlights fall back to the target alone.
        let empty = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [],
            currentSelection: []
        )
        #expect(empty.highlightURIs == [a])
        #expect(empty.selection == [a])
        #expect(!empty.isMultiSelection)
        #expect(empty.needsBindingSync)
    }

    @Test("legacy .locateItem keeps single-select shrink behavior")
    func legacySingleLocate() {
        let fromMulti = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: b,
            currentSelection: [a, b, c]
        )
        #expect(fromMulti.selection == [b])
        #expect(fromMulti.highlightURIs == [b])
        #expect(!fromMulti.isMultiSelection)
        #expect(fromMulti.needsBindingSync)

        let alreadySingle = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: b,
            currentSelection: [b]
        )
        #expect(alreadySingle.selection == [b])
        #expect(!alreadySingle.needsBindingSync)
    }

    @Test("command-kind resolver handles both locate cases and ignores every other command")
    func commandKindResolution() throws {
        let multi = try #require(
            BrowserLocateSelectionResolver.resolve(
                command: .locateItems(targetURI: a, highlightURIs: [a, b, c]),
                currentSelection: [a, b, c]
            )
        )
        #expect(multi.selection == [a, b, c])
        #expect(multi.isMultiSelection)

        let single = try #require(
            BrowserLocateSelectionResolver.resolve(
                command: .locateItem(b),
                currentSelection: [a, b, c]
            )
        )
        #expect(single.selection == [b])

        #expect(
            BrowserLocateSelectionResolver.resolve(
                command: .scrollToItem(a),
                currentSelection: [a, b, c]
            ) == nil
        )
        #expect(
            BrowserLocateSelectionResolver.resolve(
                command: .reloadChildren,
                currentSelection: [a, b, c]
            ) == nil
        )
    }

    @Test("locateItems command case is additive and Equatable")
    func commandCaseEquatable() {
        let lhs = BrowserViewCommand.Kind.locateItems(targetURI: a, highlightURIs: [a, b, c])
        let rhs = BrowserViewCommand.Kind.locateItems(targetURI: a, highlightURIs: [a, b, c])
        let other = BrowserViewCommand.Kind.locateItems(targetURI: a, highlightURIs: [a, b])
        let legacy = BrowserViewCommand.Kind.locateItem(a)
        #expect(lhs == rhs)
        #expect(lhs != other)
        #expect(lhs != legacy)
    }

    // MARK: Per-view resolution (list / grid / columns)

    @Test("list, grid, and Miller views preserve the same three-item highlight set")
    func allViewsPreserveThreeItemSet() {
        let current: Set<FileURI> = [a, b, c]

        let list = HierarchicalListView.resolveLocateSelection(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: current
        )
        let grid = IconGridView.resolveLocateSelection(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: current
        )
        let columns = MillerColumnsView.resolveLocateSelection(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: current
        )

        for (name, selection) in [("list", list), ("grid", grid), ("columns", columns)] {
            #expect(selection.targetURI == a, "\(name): scroll/pulse target")
            #expect(selection.selection == [a, b, c], "\(name): must select all three highlights")
            #expect(selection.highlightURIs == [a, b, c], "\(name): Quick Look receives all three")
            #expect(selection.selection != [a], "\(name): must not collapse to the target only")
            #expect(!selection.needsBindingSync, "\(name): pane binding already matches")
        }
        #expect(list == grid && grid == columns, "all three views must agree")
    }

    @Test("per-view resolution never overwrites a drifted single binding with only the target")
    func perViewDriftedBinding() {
        let stale: Set<FileURI> = [a]
        let list = HierarchicalListView.resolveLocateSelection(targetURI: a, highlightURIs: [a, b, c], currentSelection: stale)
        let grid = IconGridView.resolveLocateSelection(targetURI: a, highlightURIs: [a, b, c], currentSelection: stale)
        let columns = MillerColumnsView.resolveLocateSelection(targetURI: a, highlightURIs: [a, b, c], currentSelection: stale)

        for selection in [list, grid, columns] {
            #expect(selection.needsBindingSync)
            #expect(selection.selection == [a, b, c])
            #expect(selection.selection.count == 3)
        }
    }

    // MARK: Highlighted item mapping (delegate + Quick Look payload)

    @Test("highlightedItems returns every highlighted item in highlight order, not only the target")
    func highlightedItemsMapping() {
        let items = [
            item(b, name: "beta.txt"),
            item(c, name: "gamma.txt"),
            item(a, name: "alpha.txt")
        ]
        let selection = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: [a, b, c]
        )
        let highlighted = BrowserLocateSelectionResolver.highlightedItems(from: items, for: selection)
        #expect(highlighted.map(\.uri) == [a, b, c])
        #expect(highlighted.count == 3)

        // Missing/not-yet-loaded highlights are skipped while the rest are still returned.
        let partial = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, d, b],
            currentSelection: [a, d, b]
        )
        let partialItems = BrowserLocateSelectionResolver.highlightedItems(from: items, for: partial)
        #expect(partialItems.map(\.uri) == [a, b])
    }
}

// MARK: - Miller store multi-locate state (real production store path)

@Suite("Miller store multi-locate state (item 7 columns)")
@MainActor
final class MillerStoreMultiLocateTests {
    private let options = BrowserDisplayOptions()

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MillerStoreMultiLocateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    @Test("locateItems keeps the column chain and multi-item highlight order without shrinking selection")
    func storeLocateItemsKeepsMultiSelection() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        _ = try write("alpha.txt", in: base)
        _ = try write("beta.txt", in: base)
        _ = try write("gamma.txt", in: base)

        let router = VFSRouter(registerDefaults: true)
        let root = FileURI.fileURL(base)
        let items = try await router.listAllItems(at: root, options: options.listOptions)
        #expect(items.count == 3)
        let alpha = try #require(items.first(where: { $0.name == "alpha.txt" }))
        let beta = try #require(items.first(where: { $0.name == "beta.txt" }))
        let gamma = try #require(items.first(where: { $0.name == "gamma.txt" }))

        let store = MillerColumnsStore()
        store.syncRoot(
            directoryURI: root,
            items: items,
            selectedURIs: [alpha.uri, beta.uri, gamma.uri],
            options: options,
            router: router
        )

        // All three highlights remain addressable in reveal order (target first).
        let highlighted = store.items(forURIs: [beta.uri, gamma.uri, alpha.uri])
        #expect(highlighted.map(\.uri) == [beta.uri, gamma.uri, alpha.uri])
        #expect(highlighted.count == 3)

        // Locate the first highlight: target becomes the column-0 trail highlight and pulses,
        // without opening extra columns or dropping any highlighted item.
        let locatedAlpha = store.locateItems(targetURI: alpha.uri, options: options, router: router)
        #expect(locatedAlpha?.uri == alpha.uri)
        #expect(store.columns.count == 1)
        #expect(store.columns[0].items.count == 3)
        #expect(store.columns[0].selectedURI == alpha.uri)
        #expect(store.locateScrollTargetURI == alpha.uri)
        #expect(store.pulsingLocateURI == alpha.uri)

        // Locating a different highlight moves only the target/trail highlight; the other
        // highlighted items remain in the root column for the multi-selection binding.
        let locatedBeta = store.locateItems(targetURI: beta.uri, options: options, router: router)
        #expect(locatedBeta?.uri == beta.uri)
        #expect(store.columns.count == 1)
        #expect(store.columns[0].selectedURI == beta.uri)
        #expect(store.locateScrollTargetURI == beta.uri)
        #expect(store.pulsingLocateURI == beta.uri)
        #expect(store.items(forURIs: [alpha.uri, beta.uri, gamma.uri]).count == 3)

        // Unknown target is a no-op (does not clear the current selection state).
        let missing = store.locateItems(targetURI: FileURI.file("/folio/not-here.txt"), options: options, router: router)
        #expect(missing == nil)
        #expect(store.columns[0].selectedURI == beta.uri)
    }
}

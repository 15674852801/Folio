import AppKit
import FolioCore
import FolioTransfer
import FolioBrowserViews
@testable import FolioApp
import Foundation
import Testing

// MARK: - R2-22 pending locate delivery
//
// Large listings recompute visible rows off-main. The old reload final block emitted the
// `.locateItems`/`.locateItem` command before `displayedItems` contained the targets, so views
// dropped it. The pane now holds an explicit pending-locate request and emits the command only
// after the display snapshot containing every highlight URI has been committed (or immediately on
// the fast path when the rows already exist). A new navigation/reload/highlight supersedes the
// pending request, and targets that never appear are dropped after a timeout without stale emission.

@Suite("R2-22 pending locate delivery")
@MainActor
final class R2PendingLocateDeliveryTests {
    private let host = "pending-locate.example"
    private let root: FileURI

    init() {
        root = FileURI.remote(scheme: .s3, host: "pending-locate.example", path: "/big")
    }

    // MARK: Helpers

    private func makeItems(count: Int, under directory: FileURI? = nil) -> [FileItem] {
        let base = directory ?? root
        return (0..<count).map { index in
            let name = String(format: "item-%04d.txt", index)
            return FileItem(
                uri: base.appendingPathComponent(name, isDirectory: false),
                name: name,
                kind: .regularFile,
                size: Int64(index)
            )
        }
    }

    private func makePane(items: [FileItem]) -> (pane: PaneViewModel, provider: AppTestMockProvider) {
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .s3)
        provider.setListedItems(items, for: root)
        router.register(provider)
        return (PaneViewModel(initialURI: root, side: .left, router: router), provider)
    }

    // MARK: Tail targets in a large streamed listing

    @Test("R2-22: tail-file locate waits for the full display commit, then emits the multi-locate command")
    func tailLocateWaitsForDisplayCommit() async throws {
        let items = makeItems(count: 1200)
        let fixture = makePane(items: items)
        let pane = fixture.pane
        let firstBatch = Array(items[0..<500])
        let secondBatch = Array(items[500..<1200])
        fixture.provider.setListingBatches(
            [firstBatch, secondBatch],
            for: root,
            batchDelayNanoseconds: 80_000_000
        )
        // Ordered highlights: target is the first URI; both live in the second batch.
        let highlights = [items[1001].uri, items[1000].uri]
        let expected = BrowserViewCommand.Kind.locateItems(targetURI: highlights[0], highlightURIs: highlights)

        pane.navigate(to: root, recordHistory: false, highlightURIs: highlights)

        let firstPaint = await waitForCondition(timeout: 3) { pane.displayedItems.count == 500 }
        #expect(firstPaint)
        #expect(pane.pendingLocateHighlightsForTesting == highlights)
        #expect(pane.pendingCommand?.kind != expected, "tail targets are not displayed yet, so no locate may be emitted")
        #expect(pane.displayedItems.allSatisfy { !highlights.contains($0.uri) })

        var deliveredEarly = false
        var sawReloadChildren = false
        var delivered = false
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            let displayed = Set(pane.displayedItems.map(\.uri))
            let hasTargets = highlights.allSatisfy { displayed.contains($0) }
            let isLocate = pane.pendingCommand?.kind == expected
            if isLocate, !hasTargets { deliveredEarly = true }
            if pane.pendingCommand?.kind == .reloadChildren { sawReloadChildren = true }
            if isLocate, hasTargets, pane.displayedItems.count == 1200, !pane.isLoading {
                delivered = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!deliveredEarly, "locate command must never be emitted before its targets are displayed")
        #expect(!sawReloadChildren, "`.reloadChildren` must not take the command slot from a pending locate")
        #expect(delivered, "locate must be emitted after the full display snapshot commits")
        #expect(pane.displayedItems.count == 1200)
        #expect(pane.selectedURIs == Set(highlights))
        #expect(pane.pendingLocateHighlightsForTesting == nil)
        #expect(pane.pendingCommand?.kind == expected, "ordered highlight set and target must be preserved")
        // Primary selection follows displayed order (item-1000 sorts before item-1001).
        #expect(pane.primarySelectedItem?.uri == items[1000].uri)
    }

    @Test("R2-22: single-item locate still emits .locateItem once its row is displayed")
    func singleLocateEmitsLocateItem() async throws {
        let items = makeItems(count: 600)
        let fixture = makePane(items: items)
        let pane = fixture.pane
        let target = items[599]

        pane.navigate(to: root, recordHistory: false, highlightURIs: [target.uri])
        let delivered = await waitForCondition(timeout: 4) {
            pane.displayedItems.count == 600
                && !pane.isLoading
                && pane.pendingCommand?.kind == .locateItem(target.uri)
        }
        #expect(delivered)
        #expect(pane.selectedURIs == [target.uri])
        #expect(pane.pendingLocateHighlightsForTesting == nil)
    }

    // MARK: Supersession

    @Test("R2-22: a new navigation before display commit drops the pending locate")
    func newNavigationDropsPendingLocate() async throws {
        let items = makeItems(count: 1200)
        let fixture = makePane(items: items)
        let pane = fixture.pane
        let rootB = FileURI.remote(scheme: .s3, host: host, path: "/other")
        let itemsB = makeItems(count: 3, under: rootB)
        fixture.provider.setListingBatches(
            [Array(items[0..<500]), Array(items[500..<1200])],
            for: root,
            batchDelayNanoseconds: 120_000_000
        )
        fixture.provider.setListedItems(itemsB, for: rootB)
        let highlights = [items[1100].uri, items[1101].uri]

        pane.navigate(to: root, recordHistory: false, highlightURIs: highlights)
        let firstPaint = await waitForCondition(timeout: 3) { pane.displayedItems.count == 500 }
        #expect(firstPaint)
        #expect(pane.pendingLocateHighlightsForTesting == highlights)

        pane.navigate(to: rootB, recordHistory: true)
        #expect(pane.pendingLocateHighlightsForTesting == nil, "new navigation must supersede the old pending locate")
        let loadedB = await waitForCondition(timeout: 3) {
            pane.currentURI == rootB && pane.displayedItems.count == 3 && !pane.isLoading
        }
        #expect(loadedB)

        // Wait past the slow listing's remaining batch delay: no stale locate may be emitted.
        try? await Task.sleep(nanoseconds: 320_000_000)
        #expect(pane.currentURI == rootB)
        #expect(pane.displayedItems.count == 3)
        #expect(pane.pendingLocateHighlightsForTesting == nil)
        #expect(pane.pendingCommand?.kind != .locateItems(targetURI: highlights[0], highlightURIs: highlights))
        #expect(pane.pendingCommand?.kind != .locateItem(highlights[0]))
        #expect(pane.selectedURIs.isEmpty, "navigating away clears the old reveal selection")
    }

    @Test("R2-22: a plain reload supersedes a pending locate without emitting a stale command")
    func reloadSupersedesPendingLocate() async throws {
        let items = makeItems(count: 600)
        let fixture = makePane(items: items)
        let pane = fixture.pane
        let missing = root.appendingPathComponent("absent.txt", isDirectory: false)
        pane.navigate(to: root, recordHistory: false, highlightURIs: [missing, items[5].uri])

        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 600 && !pane.isLoading
        }
        #expect(loaded)
        #expect(pane.pendingLocateHighlightsForTesting != nil, "missing target keeps the locate pending")

        pane.reload()
        #expect(pane.pendingLocateHighlightsForTesting == nil, "reload without highlights supersedes the pending locate")
        let reloaded = await waitForCondition(timeout: 3) {
            pane.pendingCommand?.kind == .reloadChildren && !pane.isLoading
        }
        #expect(reloaded)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(pane.pendingCommand?.kind == .reloadChildren)
        #expect(pane.pendingCommand?.kind != .locateItem(missing))
    }

    @Test("R2-22: pending locate whose targets never appear is dropped after timeout without stale emission")
    func pendingLocateTimesOutWhenTargetsNeverAppear() async throws {
        let items = makeItems(count: 600)
        let fixture = makePane(items: items)
        let pane = fixture.pane
        pane.pendingLocateTimeoutNanoseconds = 80_000_000
        let missing = root.appendingPathComponent("deleted-tail.txt", isDirectory: false)
        let highlights = [missing, items[10].uri]
        pane.navigate(to: root, recordHistory: false, highlightURIs: highlights)

        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 600 && !pane.isLoading
        }
        #expect(loaded)
        #expect(pane.pendingLocateHighlightsForTesting == highlights, "missing target keeps the locate pending")
        pane.sendCommand(.selectAll)

        let cleared = await waitForCondition(timeout: 2) { pane.pendingLocateHighlightsForTesting == nil }
        #expect(cleared, "pending locate must clear after its timeout when targets never appear")
        #expect(pane.pendingCommand?.kind == .selectAll, "timed-out locate must not emit a stale command")
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(pane.pendingCommand?.kind == .selectAll)
        #expect(pane.pendingLocateHighlightsForTesting == nil)
    }

    // MARK: Fast path with async display

    @Test("R2-22: fast-path locate on a large filtered listing waits for the async display recompute")
    func fastPathWaitsForAsyncDisplayAfterFilterCleared() async throws {
        let items = makeItems(count: 600)
        let fixture = makePane(items: items)
        let pane = fixture.pane
        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition(timeout: 4) {
            pane.displayedItems.count == 600 && !pane.isLoading
        }
        #expect(loaded)

        // Fuzzy filter "item-0599" matches only items[599], so target (items[500]) is not displayed.
        pane.filterQuery = "item-0599"
        let filtered = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 1 && pane.displayedItems.first?.uri == items[599].uri
        }
        #expect(filtered)
        let target = items[500]
        #expect(!pane.displayedItems.contains { $0.uri == target.uri })

        // Fast path clears the filter; the resulting 600-row display recompute runs off-main.
        pane.navigate(to: root, recordHistory: false, highlightURIs: [target.uri])
        #expect(pane.pendingLocateHighlightsForTesting == [target.uri])
        #expect(pane.pendingCommand?.kind != .locateItem(target.uri), "target is not displayed yet")

        var deliveredEarly = false
        var delivered = false
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let hasTarget = pane.displayedItems.contains { $0.uri == target.uri }
            let isLocate = pane.pendingCommand?.kind == .locateItem(target.uri)
            if isLocate, !hasTarget { deliveredEarly = true }
            if isLocate, hasTarget, pane.displayedItems.count == 600, !pane.isLoading {
                delivered = true
                break
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(!deliveredEarly, "fast-path locate must wait for the async display commit")
        #expect(delivered)
        #expect(pane.selectedURIs == [target.uri])
        #expect(pane.pendingLocateHighlightsForTesting == nil)
    }
}

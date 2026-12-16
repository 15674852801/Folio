import AppKit
import Foundation
import SwiftUI
import Testing
import FolioCore
@testable import FolioBrowserViews

// MARK: - R2-22: view-side pending locate buffering
//
// Large directories stream in over multiple snapshots. A `.locateItems`/`.locateItem` command can
// arrive before the target is displayed; views must buffer it (not drop it) and execute it
// exactly once when the target appears, preserving the full multi-selection. Newer locate
// commands supersede pending state; non-locate commands (`.reloadChildren`) and directory changes
// clear it so stale requests never replay.

@Suite("R2-22 pending locate buffering (views)")
@MainActor
final class R2PendingLocateViewsTests {
    private let options = BrowserDisplayOptions()
    private let router = VFSRouter(registerDefaults: false)

    // MARK: Fixtures

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("R2PendingLocateViewsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    private func item(at url: URL) -> FileItem {
        FileItem(uri: FileURI.fileURL(url), name: url.lastPathComponent, kind: .regularFile)
    }

    /// Synthetic item for a >500-entry streamed snapshot (paths need not exist unless selected).
    private func syntheticItem(index: Int, in dir: URL) -> FileItem {
        let name = String(format: "item-%03d.txt", index)
        return FileItem(
            uri: FileURI.file(dir.appendingPathComponent(name).path),
            name: name,
            kind: .regularFile
        )
    }

    private func source(_ fileName: String) throws -> String {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repoRoot = testsDir.deletingLastPathComponent().deletingLastPathComponent()
        let url = repoRoot.appendingPathComponent("Sources/FolioBrowserViews/\(fileName)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: Pure buffer semantics

    @Test(">500 items: an early locate is buffered and executes once the target streams in with the full selection")
    func largeDirectoryBuffersEarlyLocate() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let targetURL = try write("item-550.txt", in: base)
        let h2URL = try write("item-551.txt", in: base)
        let h3URL = try write("item-552.txt", in: base)

        let initialSnapshot = (0..<500).map { syntheticItem(index: $0, in: base) }
        let fullSnapshot = (0..<600).map { syntheticItem(index: $0, in: base) }
        let target = item(at: targetURL)
        let h2 = item(at: h2URL)
        let h3 = item(at: h3URL)
        let selection = BrowserLocateSelectionResolver.resolve(
            targetURI: target.uri,
            highlightURIs: [target.uri, h2.uri, h3.uri],
            currentSelection: [target.uri, h2.uri, h3.uri]
        )

        var buffer = BrowserPendingLocateBuffer()
        let commandID = UUID()
        let initialURIs = Set(initialSnapshot.map(\.uri))
        #expect(!initialURIs.contains(target.uri), "target must not be in the first 500-item snapshot")

        // Command arrives while the target is not yet displayed: nothing executes, request is kept.
        let immediate = buffer.handleLocate(selection, commandID: commandID, targetPresent: initialURIs.contains(target.uri))
        #expect(immediate == nil, "an early locate must neither execute nor be dropped")
        #expect(buffer.hasPending)
        #expect(buffer.pending?.commandID == commandID)
        #expect(buffer.pending?.selection == selection)

        // Still absent after another snapshot that does not include the target: stays buffered.
        let notReadyYet = buffer.takeReady(availableURIs: initialURIs)
        #expect(notReadyYet == nil)
        #expect(buffer.hasPending, "pending locate must survive non-matching snapshots")

        // The target streams in: the buffered locate runs exactly once with the full highlight set.
        let fullURIs = Set(fullSnapshot.map(\.uri))
        #expect(fullURIs.contains(target.uri))
        let executed = buffer.takeReady(availableURIs: fullURIs)
        #expect(executed == selection)
        #expect(executed?.targetURI == target.uri)
        #expect(executed?.highlightURIs == [target.uri, h2.uri, h3.uri])
        #expect(executed?.selection == [target.uri, h2.uri, h3.uri])
        #expect(executed?.selection.count == 3, "full multi-selection must be preserved")
        #expect(!buffer.hasPending, "consumed locate must be cleared")
        let replayed = buffer.takeReady(availableURIs: fullURIs)
        #expect(replayed == nil, "consumed locate must never replay")
    }

    @Test("an already-displayed target executes immediately without buffering")
    func targetPresentExecutesImmediately() {
        let target = FileURI.file("/folio/present.txt")
        let selection = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: target,
            currentSelection: [target]
        )
        var buffer = BrowserPendingLocateBuffer()
        let ready = buffer.handleLocate(selection, commandID: UUID(), targetPresent: true)
        #expect(ready == selection)
        #expect(!buffer.hasPending)
    }

    @Test("a newer locate supersedes older pending state; old target appearing never fires the stale request")
    func newerLocateSupersedesPending() {
        let a = FileURI.file("/folio/a.txt")
        let b = FileURI.file("/folio/b.txt")
        let c = FileURI.file("/folio/c.txt")
        let d = FileURI.file("/folio/d.txt")
        let selectionA = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, b, c],
            currentSelection: [a, b, c]
        )
        let selectionB = BrowserLocateSelectionResolver.resolve(
            targetURI: d,
            highlightURIs: [d, b, c],
            currentSelection: [d, b, c]
        )

        var buffer = BrowserPendingLocateBuffer()
        let idA = UUID()
        let idB = UUID()
        let firstResult = buffer.handleLocate(selectionA, commandID: idA, targetPresent: false)
        let secondResult = buffer.handleLocate(selectionB, commandID: idB, targetPresent: false)
        #expect(firstResult == nil)
        #expect(secondResult == nil)
        #expect(buffer.pending?.commandID == idB)
        #expect(buffer.pending?.selection == selectionB)

        // The old target A appears: it must NOT execute the superseded request.
        let staleTargetResult = buffer.takeReady(availableURIs: [a, b, c])
        #expect(staleTargetResult == nil)
        #expect(buffer.pending?.selection == selectionB, "old target must not consume the newer pending request")

        // The new target D appears: the newer request executes.
        let executed = buffer.takeReady(availableURIs: [d, b, c])
        #expect(executed == selectionB)
        #expect(!buffer.hasPending)

        // A newer locate whose target is already displayed clears the older pending request too.
        var buffer2 = BrowserPendingLocateBuffer()
        let bufferedResult = buffer2.handleLocate(selectionA, commandID: idA, targetPresent: false)
        #expect(bufferedResult == nil)
        #expect(buffer2.hasPending)
        let immediate = buffer2.handleLocate(selectionB, commandID: idB, targetPresent: true)
        #expect(immediate == selectionB)
        #expect(!buffer2.hasPending)
    }

    @Test("clear() drops a pending locate so it can never replay")
    func clearDropsPending() {
        let a = FileURI.file("/folio/a.txt")
        let b = FileURI.file("/folio/b.txt")
        let selection = BrowserLocateSelectionResolver.resolve(
            targetURI: a,
            highlightURIs: [a, b],
            currentSelection: [a, b]
        )
        var buffer = BrowserPendingLocateBuffer()
        let bufferedResult = buffer.handleLocate(selection, commandID: UUID(), targetPresent: false)
        #expect(bufferedResult == nil)
        #expect(buffer.hasPending)
        let generationBeforeClear = buffer.generation

        buffer.clear()
        #expect(!buffer.hasPending)
        #expect(buffer.generation > generationBeforeClear, "state change must bump the token")
        let afterClearResult = buffer.takeReady(availableURIs: [a, b])
        #expect(afterClearResult == nil, "cleared request must never execute")

        // Clearing an empty buffer is a harmless no-op.
        let generationAfterClear = buffer.generation
        buffer.clear()
        #expect(buffer.generation == generationAfterClear)
    }

    // MARK: Miller store production path

    private func makeSelection(
        target: FileItem,
        highlights: [FileItem]
    ) -> BrowserLocateSelection {
        let uris = highlights.map(\.uri)
        return BrowserLocateSelectionResolver.resolve(
            targetURI: target.uri,
            highlightURIs: uris,
            currentSelection: Set(uris)
        )
    }

    @Test("Miller store buffers an early multi-locate until root items stream in, then scrolls/pulses target with full selection")
    func millerStoreBuffersEarlyLocate() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let targetURL = try write("item-550.txt", in: base)
        let h2URL = try write("item-551.txt", in: base)
        let h3URL = try write("item-552.txt", in: base)
        let target = item(at: targetURL)
        let h2 = item(at: h2URL)
        let h3 = item(at: h3URL)

        let initialItems = (0..<500).map { syntheticItem(index: $0, in: base) }
        let fullItems = (0..<600).map { syntheticItem(index: $0, in: base) }
        let selected: Set<FileURI> = [target.uri, h2.uri, h3.uri]
        let root = FileURI.fileURL(base)
        let store = MillerColumnsStore()
        store.syncRoot(
            directoryURI: root,
            items: initialItems,
            selectedURIs: selected,
            options: options,
            router: router
        )
        let selection = makeSelection(target: target, highlights: [target, h2, h3])

        // Early command: target absent from the root column -> buffered, no scroll/pulse yet.
        let submitted = store.submitLocate(selection, commandID: UUID(), options: options, router: router)
        #expect(submitted == nil)
        #expect(store.pendingLocate.hasPending)
        #expect(store.pendingLocate.pending?.selection == selection)
        #expect(store.locateScrollTargetURI == nil)
        #expect(store.pulsingLocateURI == nil)
        #expect(store.columns.count == 1)

        // Root items stream in with the target: syncing alone must not consume the pending locate.
        store.syncRoot(
            directoryURI: root,
            items: fullItems,
            selectedURIs: selected,
            options: options,
            router: router
        )
        #expect(store.pendingLocate.hasPending, "root sync leaves consumption to the view's pending hook")
        #expect(store.locateScrollTargetURI == nil)

        // The view's pending hook runs the locate: target scroll + pulse, full multi-selection intact.
        let result = store.consumePendingLocateIfReady(options: options, router: router)
        #expect(result?.selection == selection)
        #expect(result?.target.uri == target.uri)
        #expect(store.locateScrollTargetURI == target.uri)
        #expect(store.pulsingLocateURI == target.uri)
        #expect(store.columns[0].selectedURI == target.uri)
        #expect(store.columns.count == 1)
        #expect(store.items(forURIs: [target.uri, h2.uri, h3.uri]).map(\.uri) == [target.uri, h2.uri, h3.uri])
        #expect(store.items(forURIs: [target.uri, h2.uri, h3.uri]).count == 3)
        #expect(!store.pendingLocate.hasPending)
        #expect(store.consumePendingLocateIfReady(options: options, router: router) == nil, "must not replay")
    }

    @Test("Miller store buffered single locate executes with single-select semantics")
    func millerStoreBuffersSingleLocate() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let targetURL = try write("late.txt", in: base)
        let target = item(at: targetURL)

        let initialItems = (0..<500).map { syntheticItem(index: $0, in: base) }
        let fullItems = initialItems + [target]
        let root = FileURI.fileURL(base)
        let store = MillerColumnsStore()
        store.syncRoot(
            directoryURI: root,
            items: initialItems,
            selectedURIs: [target.uri],
            options: options,
            router: router
        )
        let selection = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: target.uri,
            currentSelection: [target.uri]
        )
        #expect(!selection.isMultiSelection)

        let submitted = store.submitLocate(selection, commandID: UUID(), options: options, router: router)
        #expect(submitted == nil)
        #expect(store.pendingLocate.hasPending)

        store.syncRoot(
            directoryURI: root,
            items: fullItems,
            selectedURIs: [target.uri],
            options: options,
            router: router
        )
        let result = store.consumePendingLocateIfReady(options: options, router: router)
        #expect(result?.selection == selection)
        #expect(result?.selection.isMultiSelection == false)
        #expect(result?.selection.selection == [target.uri])
        #expect(store.locateScrollTargetURI == target.uri)
        #expect(store.pulsingLocateURI == target.uri)
    }

    @Test("Miller store clears pending on a newer non-locate command, .reloadChildren, and directory change")
    func millerStoreClearsPending() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let otherBase = try makeTempDir("other")
        defer { try? FileManager.default.removeItem(at: otherBase) }
        let target = item(at: try write("missing-from-snapshot.txt", in: base))
        let presentItem = item(at: try write("present.txt", in: base))
        let initialItems = [presentItem]
        let selection = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: target.uri,
            currentSelection: [target.uri]
        )
        let root = FileURI.fileURL(base)
        let store = MillerColumnsStore()
        store.syncRoot(
            directoryURI: root,
            items: initialItems,
            selectedURIs: [target.uri],
            options: options,
            router: router
        )

        // A newer locate for a displayed target supersedes the older pending one.
        #expect(store.submitLocate(selection, commandID: UUID(), options: options, router: router) == nil)
        #expect(store.pendingLocate.hasPending)
        let presentSelection = BrowserLocateSelectionResolver.resolveLocateItem(
            targetURI: presentItem.uri,
            currentSelection: [presentItem.uri]
        )
        let immediate = store.submitLocate(presentSelection, commandID: UUID(), options: options, router: router)
        #expect(immediate?.selection == presentSelection)
        #expect(!store.pendingLocate.hasPending)
        #expect(store.locateScrollTargetURI == presentItem.uri)

        // A newer non-locate command clears a pending locate.
        #expect(store.submitLocate(selection, commandID: UUID(), options: options, router: router) == nil)
        #expect(store.pendingLocate.hasPending)
        store.handleCommand(
            BrowserViewCommand(.beginInlineRename(presentItem.uri)),
            options: options,
            router: router
        )
        #expect(!store.pendingLocate.hasPending)

        // `.reloadChildren` clears a pending locate.
        #expect(store.submitLocate(selection, commandID: UUID(), options: options, router: router) == nil)
        #expect(store.pendingLocate.hasPending)
        store.handleCommand(
            BrowserViewCommand(.reloadChildren),
            options: options,
            router: router
        )
        #expect(!store.pendingLocate.hasPending)

        // A directory change clears a pending locate for the previous directory.
        #expect(store.submitLocate(selection, commandID: UUID(), options: options, router: router) == nil)
        #expect(store.pendingLocate.hasPending)
        let otherRoot = FileURI.fileURL(otherBase)
        store.syncRoot(
            directoryURI: otherRoot,
            items: [],
            selectedURIs: [],
            options: options,
            router: router
        )
        #expect(!store.pendingLocate.hasPending, "directory change must clear stale pending locate")
        #expect(store.consumePendingLocateIfReady(options: options, router: router) == nil)
    }

    // MARK: Source wiring (all 3 views use the production buffer)

    // MARK: Real list coordinator path (headless NSOutlineView)

    private func makeOutlineCoordinator() -> (coordinator: HierarchicalListCoordinator, outline: FolioOutlineView) {
        let router = VFSRouter(registerDefaults: false)
        let binding = Binding<Set<FileURI>>(get: { [] }, set: { _ in })
        let coordinator = HierarchicalListCoordinator(selectedURIs: binding, router: router)
        let outline = FolioOutlineView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folio.col.name"))
        column.width = 240
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.attach(outlineView: outline)
        return (coordinator, outline)
    }

    @Test("list coordinator buffers an early locate until the next snapshot includes the target, then selects the full highlight set")
    func listCoordinatorBuffersEarlyLocate() throws {
        let (coordinator, outline) = makeOutlineCoordinator()
        let binding = Binding<Set<FileURI>>(get: { [] }, set: { _ in })
        let router = VFSRouter(registerDefaults: false)
        let root = FileURI.file("/folio")
        let base = URL(fileURLWithPath: "/folio")
        let initial = (0..<50).map { syntheticItem(index: $0, in: base) }
        let full = (0..<60).map { syntheticItem(index: $0, in: base) }
        let target = FileURI.file(base.appendingPathComponent("item-055.txt").path)
        let h2 = FileURI.file(base.appendingPathComponent("item-056.txt").path)
        let h3 = FileURI.file(base.appendingPathComponent("item-057.txt").path)
        let command = BrowserViewCommand(.locateItems(targetURI: target, highlightURIs: [target, h2, h3]))

        coordinator.update(
            directoryURI: root,
            items: initial,
            selectedURIs: [],
            selectedURIsBinding: binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: command,
            router: router,
            delegate: nil
        )
        #expect(outline.numberOfRows == 50)
        #expect(outline.selectedRowIndexes.isEmpty, "early locate must be buffered, not partially applied")

        // Next snapshot includes the target (row 55) and both other highlights: buffered locate runs.
        coordinator.update(
            directoryURI: root,
            items: full,
            selectedURIs: [],
            selectedURIsBinding: binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: command,
            router: router,
            delegate: nil
        )
        #expect(outline.numberOfRows == 60)
        #expect(
            outline.selectedRowIndexes == IndexSet([55, 56, 57]),
            "buffered locate must select the full 3-item highlight set once the target streams in"
        )
    }

    @Test("list coordinator clears a pending locate on directory change so it never replays")
    func listCoordinatorDirectoryChangeClearsPending() throws {
        let (coordinator, outline) = makeOutlineCoordinator()
        let binding = Binding<Set<FileURI>>(get: { [] }, set: { _ in })
        let router = VFSRouter(registerDefaults: false)
        let rootA = FileURI.file("/folio")
        let rootB = FileURI.file("/other")
        let base = URL(fileURLWithPath: "/folio")
        let initial = (0..<50).map { syntheticItem(index: $0, in: base) }
        let full = (0..<60).map { syntheticItem(index: $0, in: base) }
        let target = FileURI.file(base.appendingPathComponent("item-055.txt").path)
        let h2 = FileURI.file(base.appendingPathComponent("item-056.txt").path)
        let h3 = FileURI.file(base.appendingPathComponent("item-057.txt").path)
        let command = BrowserViewCommand(.locateItems(targetURI: target, highlightURIs: [target, h2, h3]))

        coordinator.update(
            directoryURI: rootA,
            items: initial,
            selectedURIs: [],
            selectedURIsBinding: binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: command,
            router: router,
            delegate: nil
        )
        #expect(outline.selectedRowIndexes.isEmpty)

        // Directory changes before the target streams in: the pending locate must be cleared. We
        // deliberately provide items containing the old target so a stale replay would select them.
        coordinator.update(
            directoryURI: rootB,
            items: full,
            selectedURIs: [],
            selectedURIsBinding: binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: options,
            command: command,
            router: router,
            delegate: nil
        )
        #expect(outline.numberOfRows == 60)
        #expect(outline.selectedRowIndexes.isEmpty, "directory change must clear a pending locate")
    }

    @Test("all three views wire the shared pending-locate buffer into their command and items paths")
    func allViewsWirePendingBuffer() throws {
        let listSource = try source("HierarchicalListView.swift")
        #expect(listSource.contains("BrowserPendingLocateBuffer"))
        #expect(listSource.contains("pendingLocate.handleLocate"))
        #expect(listSource.contains("pendingLocate.takeReady"))
        #expect(listSource.contains("pendingLocate.clear()"))

        let gridSource = try source("IconGridView.swift")
        #expect(gridSource.contains("BrowserPendingLocateBuffer"))
        #expect(gridSource.contains("pendingLocate.handleLocate"))
        #expect(gridSource.contains("pendingLocate.takeReady"))
        #expect(gridSource.contains("pendingLocate.clear()"))

        let millerSource = try source("MillerColumnsView.swift")
        #expect(millerSource.contains("BrowserPendingLocateBuffer"))
        #expect(millerSource.contains("submitLocate"))
        #expect(millerSource.contains("consumePendingLocateIfReady"))
        #expect(millerSource.contains("clearPendingLocate"))
    }
}

private extension R2PendingLocateViewsTests {
    func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("R2PendingLocateViewsTests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

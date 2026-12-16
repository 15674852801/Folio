import AppKit
import Foundation
import SwiftUI
import Testing
import FolioCore
@testable import FolioBrowserViews

// MARK: - R2-23: hierarchical child-load failure row + retry
//
// A failed child fetch must be visible and recoverable: the expanded folder renders one inline
// error row with the failure message and a 「重试」 action. Retry clears the failed state and
// re-runs the fetch; success replaces the error row with the loaded children; a successfully
// loaded empty directory never shows an error row.

@Suite("R2-23 hierarchical child-load error row")
@MainActor
final class R2SubtreeErrorRowTests {
    private let folder = FileURI.file("/folio/folder")
    private let childA = FileURI.file("/folio/folder/a.txt")
    private let childB = FileURI.file("/folio/folder/b.txt")

    // MARK: Row model

    @Test("a failed node yields an error row with its message and a retry action")
    func failedNodeYieldsErrorRow() throws {
        let row = try #require(
            HierarchicalTreeRowModel.errorRow(parentURI: folder, state: .failed(message: "权限不足"))
        )
        #expect(row.parentURI == folder)
        #expect(row.message == "权限不足")
        #expect(row.displayText.contains("权限不足"))
        #expect(row.displayText.hasPrefix("无法载入子项目"))
        #expect(row.retryTitle == "重试")
        #expect(row.retryTitle == HierarchicalTreeRowModel.retryActionTitle)

        let rows = HierarchicalTreeRowModel.childRows(parentURI: folder, state: .failed(message: "权限不足"))
        #expect(rows == [.error(row)], "failed node must compose exactly one error row")
    }

    @Test("a failed node with a nil message still yields a non-empty localized error row")
    func failedNilMessageFallsBack() throws {
        let row = try #require(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: .failed(message: nil)))
        #expect(row.message == "未知错误")
        #expect(row.displayText.contains("未知错误"))
        #expect(row.retryTitle == "重试")
    }

    @Test("a successfully loaded empty directory yields no error row")
    func emptyLoadedDirectoryHasNoErrorRow() {
        #expect(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: .loaded) == nil)
        #expect(HierarchicalTreeRowModel.childRows(parentURI: folder, state: .loaded, loadedChildURIs: []).isEmpty)
        #expect(HierarchicalTreeRowModel.childRows(parentURI: folder, state: .loaded).isEmpty)
    }

    @Test("loading and never-loaded states yield no error row")
    func loadingAndNotLoadedHaveNoErrorRow() {
        #expect(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: .notLoaded) == nil)
        #expect(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: .loading) == nil)
        #expect(HierarchicalTreeRowModel.childRows(parentURI: folder, state: .notLoaded).isEmpty)
        #expect(HierarchicalTreeRowModel.childRows(parentURI: folder, state: .loading).isEmpty)
    }

    @Test("loaded children replace the error row; loaded state never shows error plus children")
    func loadedChildrenReplaceError() {
        let failed = HierarchicalTreeRowModel.childRows(
            parentURI: folder,
            state: .failed(message: "x"),
            loadedChildURIs: [childA]
        )
        #expect(failed == [.error(HierarchicalTreeRowModel.errorRow(parentURI: folder, message: "x"))])

        let loaded = HierarchicalTreeRowModel.childRows(
            parentURI: folder,
            state: .loaded,
            loadedChildURIs: [childA, childB]
        )
        #expect(loaded == [.item(childA), .item(childB)])
    }

    // MARK: Retry transitions (shared with the coordinator's retry button)

    @Test("retry clears the failed state, triggers a reload, and success replaces the error row with children")
    func retryClearsErrorAndSucceeds() throws {
        var cache = ExpandedSubtreeCache()
        cache.loadFailed(folder, message: "timed out")
        #expect(cache.isFailed(folder))
        let errorRow = try #require(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: cache.state(for: folder)))
        #expect(errorRow.message == "timed out")

        // Retry: clears `.failed` and allows a fresh fetch (the coordinator then starts beginLoad).
        let needsReload = HierarchicalTreeRowModel.prepareRetry(parentURI: folder, cache: &cache)
        #expect(needsReload)
        #expect(!cache.isFailed(folder))
        #expect(cache.needsLoad(folder))
        #expect(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: cache.state(for: folder)) == nil)

        let started = cache.beginLoadIfNeeded(folder)
        #expect(started, "retry must trigger a reload")
        #expect(cache.isLoading(folder))
        #expect(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: cache.state(for: folder)) == nil)

        cache.loadSucceeded(folder)
        let rows = HierarchicalTreeRowModel.childRows(
            parentURI: folder,
            state: cache.state(for: folder),
            loadedChildURIs: [childA, childB]
        )
        #expect(rows == [.item(childA), .item(childB)], "success must replace the error row with real children")
        #expect(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: cache.state(for: folder)) == nil)
    }

    @Test("a retry that fails again restores the error row and can be retried once more")
    func retryFailureRestoresErrorRow() throws {
        var cache = ExpandedSubtreeCache()
        cache.loadFailed(folder, message: "offline")

        let firstRetry = HierarchicalTreeRowModel.prepareRetry(parentURI: folder, cache: &cache)
        #expect(firstRetry)
        let firstStart = cache.beginLoadIfNeeded(folder)
        #expect(firstStart)
        cache.loadFailed(folder, message: "still offline")

        let row = try #require(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: cache.state(for: folder)))
        #expect(row.message == "still offline")
        #expect(
            HierarchicalTreeRowModel.childRows(parentURI: folder, state: cache.state(for: folder)) == [.error(row)]
        )

        // Second retry succeeds.
        let secondRetry = HierarchicalTreeRowModel.prepareRetry(parentURI: folder, cache: &cache)
        #expect(secondRetry)
        let secondStart = cache.beginLoadIfNeeded(folder)
        #expect(secondStart)
        cache.loadSucceeded(folder)
        #expect(
            HierarchicalTreeRowModel.childRows(
                parentURI: folder,
                state: cache.state(for: folder),
                loadedChildURIs: [childA]
            ) == [.item(childA)]
        )
    }

    @Test("a successful empty retry leaves no error row and no children")
    func emptyRetryLeavesNoErrorRow() {
        var cache = ExpandedSubtreeCache()
        cache.loadFailed(folder, message: "denied")
        let retry = HierarchicalTreeRowModel.prepareRetry(parentURI: folder, cache: &cache)
        #expect(retry)
        let started = cache.beginLoadIfNeeded(folder)
        #expect(started)
        cache.loadSucceeded(folder)
        #expect(
            HierarchicalTreeRowModel.childRows(
                parentURI: folder,
                state: cache.state(for: folder),
                loadedChildURIs: []
            ).isEmpty
        )
        #expect(HierarchicalTreeRowModel.errorRow(parentURI: folder, state: cache.state(for: folder)) == nil)
    }

    // MARK: View wiring

    @Test("HierarchicalListView builds the error row from the shared model and wires retry to the coordinator")
    func viewWiring() throws {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repoRoot = testsDir.deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/FolioBrowserViews/HierarchicalListView.swift"),
            encoding: .utf8
        )
        #expect(source.contains("case childLoadError(parentURI:"))
        #expect(source.contains("HierarchicalTreeRowModel.errorRow"))
        #expect(source.contains("HierarchicalTreeRowModel.prepareRetry"))
        #expect(source.contains("ChildLoadErrorCellView"))
        #expect(source.contains("retryChildLoad(for:"))
        #expect(source.contains("subtreeCache.isFailed("))
        #expect(source.contains("case .childLoadError(let parentURI, let message)"))
    }

    // MARK: Real coordinator path (headless NSOutlineView)

    @Test("real coordinator shows a retryable error row for a failed child load; retry replaces it with loaded children")
    func coordinatorErrorRowAndRetry() async throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        try Data("a".utf8).write(to: base.appendingPathComponent("alpha.txt"))
        try Data("b".utf8).write(to: base.appendingPathComponent("beta.txt"))
        let folderURI = FileURI.fileURL(base)
        let folderItem = FileItem(uri: folderURI, name: base.lastPathComponent, kind: .folder)

        // No provider registered for file:// yet, so the first child fetch fails.
        let router = VFSRouter(registerDefaults: false)
        let binding = Binding<Set<FileURI>>(get: { [] }, set: { _ in })
        let coordinator = HierarchicalListCoordinator(selectedURIs: binding, router: router)
        let outline = FolioOutlineView(frame: NSRect(x: 0, y: 0, width: 480, height: 240))
        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folio.col.name"))
        nameColumn.width = 240
        outline.addTableColumn(nameColumn)
        outline.outlineTableColumn = nameColumn
        outline.dataSource = coordinator
        outline.delegate = coordinator
        coordinator.attach(outlineView: outline)

        coordinator.update(
            directoryURI: .rootDirectory,
            items: [folderItem],
            selectedURIs: [],
            selectedURIsBinding: binding,
            cutURIs: [],
            isPaneActive: true,
            isDualPane: false,
            options: BrowserDisplayOptions(),
            command: nil,
            router: router,
            delegate: nil
        )
        #expect(outline.numberOfRows == 1)
        let rootNode = coordinator.outlineView(outline, child: 0, ofItem: nil)
        outline.expandItem(rootNode)

        // Wait for the failed fetch to render the inline error row with a 「重试」 button.
        let errorCell = await waitForErrorCell(coordinator: coordinator, outline: outline, column: nameColumn, parent: rootNode)
        let cell = try #require(errorCell)
        let retryButton = try #require(button(in: cell, titled: "重试"))
        #expect(retryButton.isEnabled)
        let messageText = textFields(in: cell).map(\.stringValue).joined(separator: " ")
        #expect(messageText.contains("无法载入子项目"), "error row must show the localized failure copy")

        // Register the local provider and click retry: the failed state clears and children load.
        router.register(LocalFileProvider())
        retryButton.performClick(nil)
        let retried = await waitUntil {
            coordinator.outlineView(outline, numberOfChildrenOfItem: rootNode) == 2
        }
        #expect(retried, "retry must re-run the child fetch and replace the error row with the loaded children")

        let firstChild = coordinator.outlineView(outline, child: 0, ofItem: rootNode)
        let firstCell = coordinator.outlineView(outline, viewFor: nameColumn, item: firstChild)
        #expect(firstCell != nil)
        #expect(firstCell.flatMap { button(in: $0, titled: "重试") } == nil, "success must remove the error row")
    }

    // MARK: Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("R2SubtreeErrorRowTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    @MainActor
    private func waitForErrorCell(
        coordinator: HierarchicalListCoordinator,
        outline: FolioOutlineView,
        column: NSTableColumn,
        parent: Any
    ) async -> NSView? {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if coordinator.outlineView(outline, numberOfChildrenOfItem: parent) == 1 {
                let child = coordinator.outlineView(outline, child: 0, ofItem: parent)
                if let view = coordinator.outlineView(outline, viewFor: column, item: child),
                   button(in: view, titled: "重试") != nil {
                    return view
                }
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    private func button(in view: NSView, titled title: String) -> NSButton? {
        if let button = view as? NSButton, button.title == title {
            return button
        }
        for subview in view.subviews {
            if let found = button(in: subview, titled: title) {
                return found
            }
        }
        return nil
    }

    private func textFields(in view: NSView) -> [NSTextField] {
        var fields: [NSTextField] = []
        if let field = view as? NSTextField {
            fields.append(field)
        }
        for subview in view.subviews {
            fields.append(contentsOf: textFields(in: subview))
        }
        return fields
    }
}

import AppKit
import FolioCore
import FolioBrowserViews
import Foundation
import Testing

// MARK: - P1-12 / P0-01 Regression: context-menu cut & trash enablement
//
// * "剪切" requires `!isReadOnly && VFSRouter.shared.canCut(uris:)`: read-only archive entries
//   (and mixed selections containing them) are disabled; copy stays enabled.
// * Trash support comes from `VFSRouter.shared.supportsTrash(for:)` (provider capability + volume
//   Trash), not `VolumeManager.supportsTrash` alone: remote VFS items are NEVER offered
//   "移至废纸篓" and instead get the direct "立即删除…" permanent-delete action.
// * Local items on a Trash-capable volume get "移至废纸篓" and the alternate permanent-delete item.

@MainActor
private final class MenuRecordingDelegate: BrowserActionDelegate {
    var availableTerminals: [ExternalToolDescriptor] = []
    var availableEditors: [ExternalToolDescriptor] = []
    var canPaste: Bool = false
    var isReadOnlyDirectory: Bool = false

    private(set) var cutItems: [FileItem] = []
    private(set) var copyItems: [FileItem] = []
    private(set) var trashItems: [FileItem] = []
    private(set) var deletePermanentlyItems: [FileItem] = []

    func browserDidFocusPane() {}
    func browserDidSelect(items: [FileItem]) {}
    func browserOpen(item: FileItem) {}
    func browserOpen(items: [FileItem], withApplication appURL: URL) {}
    func browserOpenInNewTab(uri: FileURI) {}
    func browserOpenInOtherPane(uri: FileURI) {}
    func browserBrowseArchive(item: FileItem) {}
    func browserCopyAbsolutePath(items: [FileItem], shellEscaped: Bool) {}
    func browserOpenInTerminal(directoryURI: FileURI, tool: ExternalToolDescriptor?) {}
    func browserOpenInEditor(items: [FileItem], tool: ExternalToolDescriptor?) {}
    func browserCreateNewFolder(in parentURI: FileURI) {}
    func browserCreateNewFile(in parentURI: FileURI, template: NewFileTemplateKind) {}
    func browserCut(items: [FileItem]) { cutItems = items }
    func browserCopy(items: [FileItem]) { copyItems = items }
    func browserPaste(into destinationURI: FileURI) {}
    func browserDuplicate(items: [FileItem]) {}
    func browserTrash(items: [FileItem]) { trashItems = items }
    func browserDeletePermanently(items: [FileItem]) { deletePermanentlyItems = items }
    func browserRename(item: FileItem, to newName: String) {}
    func browserRequestBatchRename(items: [FileItem]) {}
    func browserQuickLook(items: [FileItem]) {}
    func browserShowInspector(for item: FileItem) {}
    func browserCompressToZIP(items: [FileItem], destinationDirectory: FileURI) {}
    func browserExtractArchive(item: FileItem, to destinationDirectory: FileURI) {}
    func browserToggleTag(_ tag: TagColor, on items: [FileItem]) {}
    func browserChangeSort(field: SortField, ascending: Bool) {}
    func browserToggleTreeGuides() {}
    func browserToggleGroupByKind() {}
    func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool) {}
}

@Suite("BrowserContextMenuBuilder cut/trash enablement (P1-12 / P0-01)")
@MainActor
final class BrowserContextMenuBuilderTests {
    private let tempDir: URL

    init() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrowserContextMenuBuilderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Fixtures & Helpers

    private func makeMenu(
        currentDirectory: FileURI,
        items: [FileItem],
        readOnly: Bool = false
    ) -> (menu: NSMenu, delegate: MenuRecordingDelegate) {
        let delegate = MenuRecordingDelegate()
        delegate.isReadOnlyDirectory = readOnly
        let context = BrowserContextMenuContext(
            currentDirectoryURI: currentDirectory,
            selectedItems: items,
            clickedItem: nil
        )
        let menu = BrowserContextMenuBuilder.buildMenu(context: context, delegate: delegate)
        return (menu, delegate)
    }

    private func findItem(_ title: String, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if item.title == title { return item }
            if let submenu = item.submenu, let found = findItem(title, in: submenu) {
                return found
            }
        }
        return nil
    }

    private func trigger(_ item: NSMenuItem) {
        guard let action = item.action, let target = item.target as? NSObject else {
            Issue.record("Menu item \(item.title) has no target/action")
            return
        }
        _ = target.perform(action, with: item)
    }

    private func makeLocalItem(_ name: String) throws -> (item: FileItem, uri: FileURI) {
        let url = tempDir.appendingPathComponent(name)
        try Data("local".utf8).write(to: url)
        let uri = FileURI.fileURL(url)
        return (FileItem(uri: uri, name: name, kind: .regularFile, size: 5), uri)
    }

    private var localDirectoryURI: FileURI {
        FileURI.fileURL(tempDir)
    }

    private func makeArchiveItem() -> (item: FileItem, archiveRoot: FileURI) {
        let archivePath = tempDir.appendingPathComponent("readonly.zip")
        let root = FileURI.archive(filePath: archivePath.path, innerPath: "")
        let entryURI = FileURI.archive(filePath: archivePath.path, innerPath: "readme.txt")
        let item = FileItem(uri: entryURI, name: "readme.txt", kind: .regularFile, size: 4)
        return (item, root)
    }

    // MARK: - Cut enablement

    @Test("P1-12: local movable item can be cut from the context menu")
    func localItemCutEnabled() throws {
        let local = try makeLocalItem("movable.txt")
        let (menu, _) = makeMenu(currentDirectory: localDirectoryURI, items: [local.item])

        let cut = try #require(findItem("剪切", in: menu))
        #expect(cut.isEnabled)
        let copy = try #require(findItem("复制", in: menu))
        #expect(copy.isEnabled)
    }

    @Test("P1-12: archive entry cannot be cut even when the directory itself is writable; copy stays enabled")
    func archiveEntryCutDisabledByCapability() throws {
        let archive = makeArchiveItem()
        let (menu, _) = makeMenu(currentDirectory: localDirectoryURI, items: [archive.item], readOnly: false)

        let cut = try #require(findItem("剪切", in: menu))
        #expect(!cut.isEnabled, "canCut must reject read-only archive entries")
        let copy = try #require(findItem("复制", in: menu))
        #expect(copy.isEnabled, "copying a read-only archive entry must remain allowed")
    }

    @Test("P1-12: inside a read-only archive directory, cut is disabled, copy enabled, delete actions disabled")
    func archiveDirectoryMenuState() throws {
        let archive = makeArchiveItem()
        let (menu, _) = makeMenu(currentDirectory: archive.archiveRoot, items: [archive.item], readOnly: true)

        let cut = try #require(findItem("剪切", in: menu))
        #expect(!cut.isEnabled)
        let copy = try #require(findItem("复制", in: menu))
        #expect(copy.isEnabled)
        #expect(findItem("移至废纸篓", in: menu) == nil, "archive entries must never be offered trash")
        let directDelete = try #require(findItem("立即删除…", in: menu))
        #expect(!directDelete.isEnabled, "read-only archive items cannot be permanently deleted either")
    }

    @Test("P1-12: mixed local + archive selection disables cut entirely")
    func mixedSelectionCutDisabled() throws {
        let local = try makeLocalItem("local.txt")
        let archive = makeArchiveItem()
        let (menu, _) = makeMenu(
            currentDirectory: localDirectoryURI,
            items: [local.item, archive.item],
            readOnly: false
        )

        let cut = try #require(findItem("剪切", in: menu))
        #expect(!cut.isEnabled, "a mixed selection containing a read-only archive entry must not be cuttable")
        let copy = try #require(findItem("复制", in: menu))
        #expect(copy.isEnabled)
    }

    // MARK: - Trash vs direct delete

    @Test("P0-01: remote items are never offered 移至废纸篓 and use the direct permanent-delete path", arguments: [FileScheme.sftp, .webdav, .s3, .smb])
    func remoteItemsNeverOfferedTrash(scheme: FileScheme) throws {
        let remoteDir = FileURI.remote(scheme: scheme, host: "menu-test-host", path: "/docs")
        let remoteURI = remoteDir.appendingPathComponent("report.pdf")
        let remoteItem = FileItem(uri: remoteURI, name: "report.pdf", kind: .regularFile, size: 7)
        #expect(!VFSRouter.shared.supportsTrash(for: remoteURI), "\(scheme.rawValue) must not report trash support")

        let (menu, delegate) = makeMenu(currentDirectory: remoteDir, items: [remoteItem])

        #expect(findItem("移至废纸篓", in: menu) == nil, "remote items must never be offered 移至废纸篓")
        #expect(findItem("立即永久删除…", in: menu) == nil)
        let directDelete = try #require(findItem("立即删除…", in: menu))
        #expect(directDelete.isEnabled)
        #expect(directDelete.keyEquivalent == String(UnicodeScalar(NSBackspaceCharacter)!))
        #expect(directDelete.keyEquivalentModifierMask == [.command])

        let cut = try #require(findItem("剪切", in: menu))
        #expect(cut.isEnabled == (scheme != .sftp), "R4-06: real SFTP is not cuttable; other remote providers remain cuttable")
        let copy = try #require(findItem("复制", in: menu))
        #expect(copy.isEnabled)

        // Direct delete must route to the explicit permanent-delete action (never browserTrash).
        trigger(directDelete)
        #expect(delegate.deletePermanentlyItems.map(\.uri) == [remoteURI])
        #expect(delegate.trashItems.isEmpty)
    }

    @Test("P0-01: local item on a Trash-capable volume is offered 移至废纸篓 (undoable), not direct delete")
    func localTrashableItemOfferedTrash() throws {
        let local = try makeLocalItem("trashable.txt")
        guard VFSRouter.shared.supportsTrash(for: local.uri) else {
            // Test volume has no usable Trash: this branch cannot be asserted in this environment.
            return
        }

        let (menu, delegate) = makeMenu(currentDirectory: localDirectoryURI, items: [local.item])

        let trash = try #require(findItem("移至废纸篓", in: menu))
        #expect(trash.isEnabled)
        #expect(trash.keyEquivalent == String(UnicodeScalar(NSBackspaceCharacter)!))
        #expect(trash.keyEquivalentModifierMask == [.command])
        #expect(findItem("立即删除…", in: menu) == nil, "trashable items use the undoable trash path")
        let alternate = try #require(findItem("立即永久删除…", in: menu))
        #expect(alternate.isAlternate, "permanent delete is the Option-modifier alternate of trash")

        trigger(trash)
        #expect(delegate.trashItems.map(\.uri) == [local.uri])
        #expect(delegate.deletePermanentlyItems.isEmpty, "the trash action must not call direct permanent delete")
    }

    @Test("P0-01: mixed local + remote selection is not offered 移至废纸篓 and reaches the explicit delete path")
    func mixedLocalAndRemoteNeverOfferedTrash() throws {
        let local = try makeLocalItem("mixed.txt")
        let remoteDir = FileURI.remote(scheme: .webdav, host: "menu-test-host", path: "/docs")
        let remoteItem = FileItem(
            uri: remoteDir.appendingPathComponent("remote.pdf"),
            name: "remote.pdf",
            kind: .regularFile,
            size: 7
        )

        let (menu, delegate) = makeMenu(currentDirectory: localDirectoryURI, items: [local.item, remoteItem])

        #expect(findItem("移至废纸篓", in: menu) == nil, "a selection containing a remote item must not be offered trash")
        let directDelete = try #require(findItem("立即删除…", in: menu))
        #expect(directDelete.isEnabled)
        let cut = try #require(findItem("剪切", in: menu))
        #expect(cut.isEnabled, "both local and SFTP providers advertise .move")

        trigger(directDelete)
        #expect(delegate.deletePermanentlyItems.map(\.uri) == [local.uri, remoteItem.uri])
        #expect(delegate.trashItems.isEmpty)
    }
}

import Foundation
import AppKit
import ObjectiveC
import FolioCore
import FolioDesignSystem

/// Context passed into `BrowserContextMenuBuilder` to construct an exact, rich native `NSMenu`.
@MainActor
public struct BrowserContextMenuContext {
    public let currentDirectoryURI: FileURI
    public let selectedItems: [FileItem]
    public let clickedItem: FileItem?

    public init(
        currentDirectoryURI: FileURI,
        selectedItems: [FileItem],
        clickedItem: FileItem?
    ) {
        self.currentDirectoryURI = currentDirectoryURI
        self.selectedItems = selectedItems
        self.clickedItem = clickedItem
    }

    /// Effective items the menu acts upon (clicked item if outside current selection, else selection).
    public var targetItems: [FileItem] {
        if let clicked = clickedItem {
            if selectedItems.contains(where: { $0.uri == clicked.uri }) {
                return selectedItems
            }
            return [clicked]
        }
        return selectedItems
    }

    /// Directory where "New Folder", "New File", "Paste", or "Open in Terminal" should target.
    public var targetDirectoryURI: FileURI {
        if targetItems.count == 1, let single = targetItems.first, single.isDirectory {
            return single.uri
        }
        return currentDirectoryURI
    }
}

/// First-class native `NSMenu` builder surfacing Folio's high-frequency actions directly at Level 1:
/// Copy Absolute Path, Copy Shell Escaped Path, Open in New Tab, Open in Other Pane,
/// Open in Terminal, Open in Editor, New File templates, True Cut/Copy/Paste, Batch Rename,
/// Archive Browse/Compress/Extract, and single-row native Finder Color Tag dot picker.
@MainActor
public enum BrowserContextMenuBuilder {
    private static var trampolineAssocKey: UInt8 = 0

    public static func buildMenu(
        context: BrowserContextMenuContext,
        delegate: (any BrowserActionDelegate)?,
        onRequestInlineRename: (@MainActor (FileURI) -> Void)? = nil
    ) -> NSMenu {
        let menu = NSMenu(title: "FolioContextMenu")
        menu.autoenablesItems = false

        let trampoline = MenuActionTrampoline()
        objc_setAssociatedObject(menu, &trampolineAssocKey, trampoline, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        let items = context.targetItems
        let primary = items.first
        let isBlankArea = items.isEmpty
        let isReadOnly = delegate?.isReadOnlyDirectory ?? context.currentDirectoryURI.isArchive

        // MARK: Section 1 — Open & Navigation
        if !isBlankArea, let first = primary {
            if items.count == 1 && first.isArchive {
                menu.addItem(makeItem(
                    title: "浏览压缩包内容",
                    symbol: "doc.zipper",
                    keyEquivalent: "o",
                    modifiers: [.command],
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserBrowseArchive(item: first)
                })
            } else {
                menu.addItem(makeItem(
                    title: items.count > 1 ? "打开 (\(items.count) 项)" : "打开",
                    symbol: first.isDirectory ? "folder" : "arrow.up.forward.app",
                    keyEquivalent: "o",
                    modifiers: [.command],
                    trampoline: trampoline
                ) { [weak delegate] in
                    for item in items {
                        delegate?.browserOpen(item: item)
                    }
                })
            }

            // Open With submenu for local files
            if let localURL = first.uri.localFileURL, !first.isDirectory {
                let openWithItem = NSMenuItem(title: "打开方式", action: nil, keyEquivalent: "")
                openWithItem.image = symbolImage("square.and.arrow.up.on.square")
                let sub = buildOpenWithSubmenu(for: localURL, items: items, delegate: delegate, trampoline: trampoline)
                openWithItem.submenu = sub
                menu.addItem(openWithItem)
            }

            // Level-1: Open in New Tab & Open in Other Pane (folders & archives)
            if items.count == 1, let targetURI = BrowserFormatters.browsableTargetURI(for: first) {
                menu.addItem(makeItem(
                    title: "在新标签页中打开",
                    symbol: "plus.square.on.square",
                    keyEquivalent: "",
                    modifiers: [],
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserOpenInNewTab(uri: targetURI)
                })

                menu.addItem(makeItem(
                    title: "在双栏另一侧打开",
                    symbol: "rectangle.split.2x1",
                    keyEquivalent: "",
                    modifiers: [],
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserOpenInOtherPane(uri: targetURI)
                })
            }

            menu.addItem(.separator())
        }

        // MARK: Section 2 — Path & Developer Workflow (Level 1 Direct!)
        let pathTargets: [FileItem] = isBlankArea
            ? [FileItem(uri: context.currentDirectoryURI, name: context.currentDirectoryURI.lastPathComponent, kind: .folder)]
            : items

        menu.addItem(makeItem(
            title: isBlankArea ? "复制当前目录绝对路径" : "复制绝对路径",
            symbol: "doc.on.clipboard",
            keyEquivalent: "c",
            modifiers: [.command, .option],
            trampoline: trampoline
        ) { [weak delegate] in
            delegate?.browserCopyAbsolutePath(items: pathTargets, shellEscaped: false)
        })

        menu.addItem(makeItem(
            title: "复制 Shell 转义路径",
            symbol: "terminal",
            keyEquivalent: "",
            modifiers: [],
            trampoline: trampoline
        ) { [weak delegate] in
            delegate?.browserCopyAbsolutePath(items: pathTargets, shellEscaped: true)
        })

        // Open in Terminal (Level-1 direct + optional submenu if multiple terminals installed)
        let terminalDir = context.targetDirectoryURI
        let terminals = delegate?.availableTerminals ?? []
        menu.addItem(makeItem(
            title: "在终端中打开",
            symbol: "apple.terminal",
            keyEquivalent: "t",
            modifiers: [.command, .shift],
            trampoline: trampoline
        ) { [weak delegate] in
            delegate?.browserOpenInTerminal(directoryURI: terminalDir, tool: nil)
        })

        if !terminals.isEmpty {
            let termSubItem = NSMenuItem(title: "在指定终端中打开", action: nil, keyEquivalent: "")
            termSubItem.image = symbolImage("terminal.fill")
            let sub = NSMenu(title: "Terminals")
            sub.autoenablesItems = false
            for tool in terminals {
                let mi = makeItem(
                    title: tool.name,
                    symbol: tool.symbolName ?? "terminal",
                    keyEquivalent: "",
                    modifiers: [],
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserOpenInTerminal(directoryURI: terminalDir, tool: tool)
                }
                if let appURL = tool.appURL {
                    let icon = NSWorkspace.shared.icon(forFile: appURL.path)
                    icon.size = NSSize(width: 16, height: 16)
                    mi.image = icon
                }
                sub.addItem(mi)
            }
            termSubItem.submenu = sub
            menu.addItem(termSubItem)
        }

        // Open in Editor submenu
        let editorTargets = pathTargets
        let editors = delegate?.availableEditors ?? []
        let editorItem = NSMenuItem(title: "在编辑器中打开", action: nil, keyEquivalent: "")
        editorItem.image = symbolImage("chevron.left.forwardslash.chevron.right")
        let editorSub = NSMenu(title: "Editors")
        editorSub.autoenablesItems = false
        if editors.isEmpty {
            editorSub.addItem(makeItem(
                title: "默认编辑器",
                symbol: "doc.text",
                keyEquivalent: "",
                modifiers: [],
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserOpenInEditor(items: editorTargets, tool: nil)
            })
        } else {
            for tool in editors {
                let mi = makeItem(
                    title: tool.name,
                    symbol: tool.symbolName ?? "chevron.left.forwardslash.chevron.right",
                    keyEquivalent: "",
                    modifiers: [],
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserOpenInEditor(items: editorTargets, tool: tool)
                }
                if let appURL = tool.appURL {
                    let icon = NSWorkspace.shared.icon(forFile: appURL.path)
                    icon.size = NSSize(width: 16, height: 16)
                    mi.image = icon
                }
                editorSub.addItem(mi)
            }
        }
        editorItem.submenu = editorSub
        menu.addItem(editorItem)

        menu.addItem(.separator())

        // MARK: Section 3 — Create, Clipboard & Rename
        let createParent = context.targetDirectoryURI

        let newFileMenuItem = NSMenuItem(title: "新建文件", action: nil, keyEquivalent: "")
        newFileMenuItem.image = symbolImage("doc.badge.plus")
        newFileMenuItem.isEnabled = !isReadOnly
        let newFileSub = NSMenu(title: "NewFile")
        newFileSub.autoenablesItems = false
        for template in NewFileTemplateKind.allCases {
            let mi = makeItem(
                title: template.localizedTitle,
                symbol: template.symbolName,
                keyEquivalent: "",
                modifiers: [],
                isEnabled: !isReadOnly,
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserCreateNewFile(in: createParent, template: template)
            }
            newFileSub.addItem(mi)
        }
        newFileMenuItem.submenu = newFileSub
        menu.addItem(newFileMenuItem)

        menu.addItem(makeItem(
            title: "新建文件夹",
            symbol: "folder.badge.plus",
            keyEquivalent: "n",
            modifiers: [.command, .shift],
            isEnabled: !isReadOnly,
            trampoline: trampoline
        ) { [weak delegate] in
            delegate?.browserCreateNewFolder(in: createParent)
        })

        menu.addItem(.separator())

        if !isBlankArea {
            // Cut requires the move capability on every target: read-only archive entries (and any
            // other non-movable provider) must never be offered "剪切". Copy stays enabled.
            let canCutItems = !isReadOnly && VFSRouter.shared.canCut(uris: items.map(\.uri))
            menu.addItem(makeItem(
                title: "剪切",
                symbol: "scissors",
                keyEquivalent: "x",
                modifiers: [.command],
                isEnabled: canCutItems,
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserCut(items: items)
            })

            menu.addItem(makeItem(
                title: "复制",
                symbol: "doc.on.doc",
                keyEquivalent: "c",
                modifiers: [.command],
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserCopy(items: items)
            })
        }

        let canPaste = (delegate?.canPaste ?? false) && !isReadOnly
        menu.addItem(makeItem(
            title: "粘贴",
            symbol: "clipboard",
            keyEquivalent: "v",
            modifiers: [.command],
            isEnabled: canPaste,
            trampoline: trampoline
        ) { [weak delegate] in
            delegate?.browserPaste(into: createParent)
        })

        if !isBlankArea {
            menu.addItem(makeItem(
                title: "制作副本",
                symbol: "plus.square.on.square",
                keyEquivalent: "d",
                modifiers: [.command],
                isEnabled: !isReadOnly,
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserDuplicate(items: items)
            })

            if items.count == 1, let single = primary {
                menu.addItem(makeItem(
                    title: "重命名",
                    symbol: "pencil",
                    keyEquivalent: "",
                    modifiers: [],
                    isEnabled: !isReadOnly,
                    trampoline: trampoline
                ) { [weak delegate] in
                    if let onRequestInlineRename {
                        onRequestInlineRename(single.uri)
                    } else {
                        delegate?.browserRename(item: single, to: "")
                    }
                })
            }

            menu.addItem(makeItem(
                title: items.count > 1 ? "批量重命名 (\(items.count) 项)…" : "批量重命名…",
                symbol: "textformat.abc.dottedunderline",
                keyEquivalent: "r",
                modifiers: [.command, .shift],
                isEnabled: !isReadOnly,
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserRequestBatchRename(items: items)
            })

            menu.addItem(.separator())

            // MARK: Section 4 — Quick Look & Archives
            menu.addItem(makeItem(
                title: "快速查看",
                symbol: "eye",
                keyEquivalent: " ",
                modifiers: [],
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserQuickLook(items: items)
            })

            if items.count == 1, let single = primary, single.isArchive {
                menu.addItem(makeItem(
                    title: "解压到此处",
                    symbol: "archivebox",
                    keyEquivalent: "",
                    modifiers: [],
                    isEnabled: !isReadOnly,
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserExtractArchive(item: single, to: context.currentDirectoryURI)
                })
            } else if items.allSatisfy({ $0.uri.isLocal }) {
                menu.addItem(makeItem(
                    title: items.count > 1 ? "压缩 \(items.count) 项为 ZIP" : "压缩为 ZIP",
                    symbol: "doc.zipper",
                    keyEquivalent: "",
                    modifiers: [],
                    isEnabled: !isReadOnly,
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserCompressToZIP(items: items, destinationDirectory: context.currentDirectoryURI)
                })
            }

            menu.addItem(.separator())

            // MARK: Section 5 — Inspector, Native Color Tags Row, Trash / Permanent Delete
            if let single = primary {
                menu.addItem(makeItem(
                    title: "显示简介",
                    symbol: "info.circle",
                    keyEquivalent: "i",
                    modifiers: [.command],
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserShowInspector(for: single)
                })
            }

            // Native single-row macOS Finder Color Tag dot picker
            if items.allSatisfy({ $0.uri.isLocal }) {
                let tagMenuItem = NSMenuItem()
                let commonTags = Set(items.flatMap(\.tags))
                let pickerView = MenuColorTagPickerView(
                    activeTags: commonTags,
                    onToggle: { [weak delegate, weak menu] tag in
                        delegate?.browserToggleTag(tag, on: items)
                        menu?.cancelTracking()
                    }
                )
                tagMenuItem.view = pickerView
                menu.addItem(tagMenuItem)
            }

            menu.addItem(.separator())

            // Trash support must come from the provider + volume capability (not the mount point
            // alone): remote VFS items (SFTP/WebDAV/S3/SMB) and no-Trash mounted volumes are never
            // offered "移至废纸篓" and instead surface the direct permanent-delete path.
            let supportsTrash = items.allSatisfy { VFSRouter.shared.supportsTrash(for: $0.uri) }

            if supportsTrash {
                let trashItem = makeItem(
                    title: "移至废纸篓",
                    symbol: "trash",
                    keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!),
                    modifiers: [.command],
                    isEnabled: !isReadOnly,
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserTrash(items: items)
                }
                menu.addItem(trashItem)

                let permDeleteItem = makeItem(
                    title: "立即永久删除…",
                    symbol: "trash.slash",
                    keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!),
                    modifiers: [.command, .option],
                    isEnabled: !isReadOnly,
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserDeletePermanently(items: items)
                }
                permDeleteItem.isAlternate = true
                menu.addItem(permDeleteItem)
            } else {
                // Volumes without a Trash (e.g. 115Mac, WebDAV, FUSE, remote VFS) surface direct delete cleanly.
                let directDeleteItem = makeItem(
                    title: "立即删除…",
                    symbol: "trash.slash",
                    keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!),
                    modifiers: [.command],
                    isEnabled: !isReadOnly,
                    trampoline: trampoline
                ) { [weak delegate] in
                    delegate?.browserDeletePermanently(items: items)
                }
                menu.addItem(directDeleteItem)
            }
        }

        return menu
    }

    // MARK: - Submenu & Item Helpers

    private static func buildOpenWithSubmenu(
        for localURL: URL,
        items: [FileItem],
        delegate: (any BrowserActionDelegate)?,
        trampoline: MenuActionTrampoline
    ) -> NSMenu {
        let sub = NSMenu(title: "OpenWith")
        sub.autoenablesItems = false

        let defaultAppURL = NSWorkspace.shared.urlForApplication(toOpen: localURL)
        let appURLs = NSWorkspace.shared.urlsForApplications(toOpen: localURL)

        var ordered: [URL] = []
        if let def = defaultAppURL {
            ordered.append(def)
        }
        for url in appURLs where url != defaultAppURL {
            ordered.append(url)
        }

        if ordered.isEmpty {
            let empty = NSMenuItem(title: "无关联应用程序", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            sub.addItem(empty)
            return sub
        }

        for (index, appURL) in ordered.prefix(12).enumerated() {
            let appName = FileManager.default.displayName(atPath: appURL.path)
            let title = (index == 0 && appURL == defaultAppURL) ? "\(appName)（默认）" : appName
            let mi = makeItem(
                title: title,
                symbol: nil,
                keyEquivalent: "",
                modifiers: [],
                trampoline: trampoline
            ) { [weak delegate] in
                delegate?.browserOpen(items: items, withApplication: appURL)
            }
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            icon.size = NSSize(width: 16, height: 16)
            mi.image = icon
            sub.addItem(mi)
            if index == 0 && ordered.count > 1 && appURL == defaultAppURL {
                sub.addItem(.separator())
            }
        }
        return sub
    }

    private static func makeItem(
        title: String,
        symbol: String?,
        keyEquivalent: String,
        modifiers: NSEvent.ModifierFlags,
        isEnabled: Bool = true,
        trampoline: MenuActionTrampoline,
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: title,
            action: #selector(MenuActionTrampoline.invoke(_:)),
            keyEquivalent: keyEquivalent
        )
        item.keyEquivalentModifierMask = modifiers
        item.isEnabled = isEnabled
        item.target = trampoline
        item.representedObject = trampoline.register(action)
        if let symbol {
            item.image = symbolImage(symbol)
        }
        return item
    }

    private static func symbolImage(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }
}

// MARK: - Associated Action Trampoline

@MainActor
private final class MenuActionTrampoline: NSObject {
    private final class Token: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }
    }

    private var tokens: [Token] = []

    func register(_ handler: @escaping @MainActor () -> Void) -> AnyObject {
        let token = Token(handler)
        tokens.append(token)
        return token
    }

    @objc func invoke(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? Token else { return }
        token.handler()
    }
}

// MARK: - Single-Row Native Color Tag Picker Inside NSMenu

@MainActor
private final class MenuColorTagPickerView: NSView {
    private let activeTags: Set<TagColor>
    private let onToggle: (TagColor) -> Void
    private var hoveredTag: TagColor?
    private let titleLabel = NSTextField(labelWithString: "标签")
    private var dotButtons: [(tag: TagColor, rect: NSRect)] = []

    override var isFlipped: Bool { true }

    init(activeTags: Set<TagColor>, onToggle: @escaping (TagColor) -> Void) {
        self.activeTags = activeTags
        self.onToggle = onToggle
        super.init(frame: NSRect(x: 0, y: 0, width: 224, height: 48))

        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.frame = NSRect(x: 16, y: 4, width: 192, height: 15)
        addSubview(titleLabel)

        layoutDotRects()
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func layoutDotRects() {
        dotButtons.removeAll()
        let startX: CGFloat = 18
        let y: CGFloat = 24
        let size: CGFloat = 16
        let spacing: CGFloat = 12
        for (idx, tag) in TagColor.allCases.enumerated() {
            let x = startX + CGFloat(idx) * (size + spacing)
            dotButtons.append((tag, NSRect(x: x, y: y, width: size, height: size)))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for entry in dotButtons {
            let isHovered = hoveredTag == entry.tag
            let isActive = activeTags.contains(entry.tag)
            let dotRect = isHovered ? entry.rect.insetBy(dx: -1.5, dy: -1.5) : entry.rect.insetBy(dx: 1, dy: 1)

            if isHovered {
                let halo = NSBezierPath(ovalIn: entry.rect.insetBy(dx: -3.5, dy: -3.5))
                FolioColors.nsTagColor(entry.tag).withAlphaComponent(0.22).setFill()
                halo.fill()
            }

            let circle = NSBezierPath(ovalIn: dotRect)
            FolioColors.nsTagColor(entry.tag).setFill()
            circle.fill()

            NSColor.black.withAlphaComponent(0.14).setStroke()
            circle.lineWidth = 0.75
            circle.stroke()

            if isActive {
                let inner = NSBezierPath(ovalIn: dotRect.insetBy(dx: 4, dy: 4))
                NSColor.white.setFill()
                inner.fill()
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let match = dotButtons.first { $0.rect.insetBy(dx: -4, dy: -4).contains(pt) }?.tag
        if match != hoveredTag {
            hoveredTag = match
            if let match {
                let verb = activeTags.contains(match) ? "移除" : "添加"
                titleLabel.stringValue = "\(verb)「\(match.localizedName)」标签"
            } else {
                titleLabel.stringValue = "标签"
            }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoveredTag = nil
        titleLabel.stringValue = "标签"
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let match = dotButtons.first(where: { $0.rect.insetBy(dx: -4, dy: -4).contains(pt) })?.tag {
            onToggle(match)
        }
    }
}

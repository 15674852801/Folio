import AppKit
import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

@Suite("CutboardState")
@MainActor
struct CutboardStateTests {
    private func withIsolatedPasteboard(_ body: (NSPasteboard) throws -> Void) rethrows {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try body(pasteboard)
    }

    @Test("Cut sets ghost state and writes local file URLs to NSPasteboard")
    func cutSetsGhostStateAndWritesPasteboard() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let uri1 = FileURI.file("/tmp/alpha.txt")
            let uri2 = FileURI.file("/tmp/beta.txt")

            cutboard.cut([uri1, uri2, uri1]) // includes duplicate

            #expect(cutboard.mode == .cut)
            #expect(cutboard.isCutting)
            #expect(cutboard.cutItemCount == 2)
            #expect(cutboard.items == [uri1, uri2])
            #expect(cutboard.isCut(uri1))
            #expect(cutboard.isCut(uri2))
            #expect(!cutboard.isCut(FileURI.file("/tmp/other.txt")))
            #expect(cutboard.statusBannerText != nil)

            // Verify NSPasteboard interop for external macOS apps.
            let readURLs = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
            #expect(readURLs?.map { FileURI.fileURL($0) } == [uri1, uri2])

            // Internal paste payload retains move semantics.
            let payload = cutboard.resolvePastePayload()
            #expect(payload == PastePayload(uris: [uri1, uri2], isMove: true, isFromExternalApp: false))
        }
    }

    @Test("Esc cancelCut clears ghost state")
    func escCancelCutClearsGhostState() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let uri = FileURI.file("/tmp/doc.md")

            cutboard.cut([uri])
            #expect(cutboard.isCut(uri))

            cutboard.cancelCut()

            #expect(!cutboard.isCutting)
            #expect(!cutboard.isCut(uri))
            #expect(cutboard.mode == .none)
            #expect(cutboard.statusBannerText == nil)
        }
    }

    @Test("Copy cancels active ghost-cut state and preserves copy on Esc")
    func copyClearsActiveGhostCutState() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let uri1 = FileURI.file("/tmp/one.txt")
            let uri2 = FileURI.file("/tmp/two.txt")

            cutboard.cut([uri1])
            #expect(cutboard.isCut(uri1))

            cutboard.copy([uri2])

            #expect(cutboard.mode == .copy)
            #expect(!cutboard.isCutting)
            #expect(cutboard.isCopying)
            #expect(!cutboard.isCut(uri1))
            #expect(!cutboard.isCut(uri2))

            let payload = cutboard.resolvePastePayload()
            #expect(payload == PastePayload(uris: [uri2], isMove: false, isFromExternalApp: false))

            // Esc cancelCut must not wipe a copy operation.
            cutboard.cancelCut()
            #expect(cutboard.isCopying)
        }
    }

    @Test("External pasteboard write invalidates stale cut and resolves external file URLs")
    func externalPasteboardChangeInvalidatesStaleCut() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let cutURI = FileURI.file("/tmp/cut-me.txt")
            let externalURL = URL(fileURLWithPath: "/tmp/from-finder.txt")

            cutboard.cut([cutURI])
            #expect(cutboard.isCut(cutURI))

            pasteboard.clearContents()
            pasteboard.writeObjects([externalURL as NSURL])

            let payload = cutboard.resolvePastePayload()
            #expect(!cutboard.isCut(cutURI))
            #expect(cutboard.mode == .none)
            #expect(payload?.uris == [FileURI.fileURL(externalURL)])
            #expect(payload?.isMove == false)
            #expect(payload?.isFromExternalApp == true)
        }
    }

    @Test("Remote and archive VFS URIs round-trip through CutboardState")
    func remoteAndArchiveURIsRoundTrip() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let remoteURI = FileURI.remote(scheme: .sftp, host: "prod-server", path: "/var/log/app.log")
            let archiveURI = FileURI.archive(filePath: "/tmp/demo.zip", innerPath: "src/main.swift")

            cutboard.cut([remoteURI, archiveURI])
            #expect(cutboard.isCut(remoteURI))
            #expect(cutboard.isCut(archiveURI))

            let payload = cutboard.resolvePastePayload()
            #expect(payload?.uris == [remoteURI, archiveURI])
            #expect(payload?.isMove == true)

            let secondCutboard = CutboardState(pasteboard: pasteboard)
            let externalPayload = secondCutboard.resolvePastePayload()
            #expect(externalPayload?.uris == [remoteURI, archiveURI])
            #expect(externalPayload?.isMove == false)
        }
    }

    @Test("consumeCutItems and copyPaths work cleanly")
    func consumeCutItemsAndCopyPaths() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let uri1 = FileURI.file("/tmp/my folder/file 1.txt")
            let uri2 = FileURI.file("/tmp/file2.txt")

            cutboard.cut([uri1, uri2])
            cutboard.consumeCutItems([uri1])
            #expect(!cutboard.isCut(uri1))
            #expect(cutboard.isCut(uri2))
            #expect(cutboard.cutItemCount == 1)

            cutboard.consumeCutItems([uri2])
            #expect(!cutboard.isCutting)
            #expect(cutboard.mode == .none)

            cutboard.copyPaths([uri1], shellEscaped: false)
            #expect(pasteboard.string(forType: .string) == "/tmp/my folder/file 1.txt")

            cutboard.copyPaths([uri1], shellEscaped: true)
            #expect(pasteboard.string(forType: .string) == "'/tmp/my folder/file 1.txt'")
        }
    }

    // MARK: - Item 13 (P1-11): copying paths must not leave stale file-copy/cut state

    @Test("Copy file A then copy B's path: paste payload is nil, mode none, items empty (twice)")
    func copyPathsAfterCopyClearsStaleFileCopyState() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let fileA = FileURI.file("/tmp/folio-stale-copy-a.txt")
            let fileB = FileURI.file("/tmp/folio-stale-copy-b.txt")

            cutboard.copy([fileA])
            #expect(cutboard.mode == .copy)
            #expect(cutboard.items == [fileA])
            #expect(cutboard.resolvePastePayload() == PastePayload(uris: [fileA], isMove: false, isFromExternalApp: false))

            // Cmd+Opt+C: replace the pasteboard with B's plain-text path.
            cutboard.copyPaths([fileB])

            #expect(cutboard.mode == .none)
            #expect(cutboard.items.isEmpty)
            #expect(cutboard.cutSet.isEmpty)
            #expect(!cutboard.isCopying)
            #expect(!cutboard.hasPendingItems)
            #expect(pasteboard.string(forType: .string) == fileB.displayPath)
            // Ownership marker points at the real pasteboard write, not the old -1 sentinel.
            #expect(cutboard.lastWrittenChangeCount == pasteboard.changeCount)
            #expect(cutboard.lastWrittenChangeCount != -1)

            // Cmd+V once and twice must not paste old file A; plain text has no file URLs.
            #expect(cutboard.resolvePastePayload() == nil)
            #expect(cutboard.resolvePastePayload() == nil)
            #expect(cutboard.mode == .none)
            #expect(cutboard.items.isEmpty)
            #expect(cutboard.lastWrittenChangeCount == pasteboard.changeCount)
        }
    }

    @Test("Copy file A then copy B's path, then external clipboard writes file C: C is pasted as external")
    func externalClipboardAfterCopyPathsResolvesExternalFile() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let fileA = FileURI.file("/tmp/folio-external-stale-a.txt")
            let fileB = FileURI.file("/tmp/folio-external-stale-b.txt")
            let externalURL = URL(fileURLWithPath: "/tmp/folio-external-c.txt")
            let externalURI = FileURI.fileURL(externalURL)

            cutboard.copy([fileA])
            cutboard.copyPaths([fileB])
            #expect(cutboard.resolvePastePayload() == nil)

            // Finder/an external app replaces the clipboard with file C.
            pasteboard.clearContents()
            pasteboard.writeObjects([externalURL as NSURL])

            let payload = cutboard.resolvePastePayload()
            #expect(cutboard.mode == .none)
            #expect(cutboard.items.isEmpty)
            #expect(payload == PastePayload(uris: [externalURI], isMove: false, isFromExternalApp: true))
            #expect(payload?.uris.contains(fileA) == false)
            #expect(payload?.uris.contains(fileB) == false)
        }
    }

    @Test("Cut file A then copy B's path: ghost-cut state is cleared and resolve returns nil")
    func copyPathsAfterCutClearsGhostCutState() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let fileA = FileURI.file("/tmp/folio-cut-stale-a.txt")
            let fileB = FileURI.file("/tmp/folio-cut-path-b.txt")

            cutboard.cut([fileA])
            #expect(cutboard.mode == .cut)
            #expect(cutboard.isCutting)
            #expect(cutboard.isCut(fileA))
            #expect(cutboard.cutItemCount == 1)

            cutboard.copyPaths([fileB])

            #expect(cutboard.mode == .none)
            #expect(!cutboard.isCutting)
            #expect(!cutboard.isCut(fileA))
            #expect(cutboard.cutSet.isEmpty)
            #expect(cutboard.items.isEmpty)
            #expect(cutboard.cutItemCount == 0)
            #expect(cutboard.statusBannerText == nil)
            #expect(cutboard.lastWrittenChangeCount == pasteboard.changeCount)
            #expect(pasteboard.string(forType: .string) == fileB.displayPath)
            // File URLs written by the cut must be gone from the pasteboard.
            let readURLs = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
            #expect(readURLs == nil || readURLs?.isEmpty == true)
            #expect(cutboard.resolvePastePayload() == nil)
            #expect(cutboard.resolvePastePayload() == nil)
        }
    }

    @Test("copyPaths with no prior state writes plain text and keeps the change-count marker consistent")
    func copyPathsWithoutPriorState() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let file = FileURI.file("/tmp/folio-fresh-path.txt")

            #expect(cutboard.mode == .none)
            #expect(cutboard.lastWrittenChangeCount == -1)

            cutboard.copyPaths([file])

            #expect(pasteboard.string(forType: .string) == file.displayPath)
            #expect(cutboard.lastWrittenChangeCount == pasteboard.changeCount)
            #expect(cutboard.mode == .none)
            #expect(cutboard.items.isEmpty)
            #expect(cutboard.resolvePastePayload() == nil)

            // Repeated copyPaths keeps the marker pointing at the latest write.
            let previousChangeCount = pasteboard.changeCount
            cutboard.copyPaths([file], shellEscaped: true)
            #expect(pasteboard.string(forType: .string) == file.shellEscapedPath)
            #expect(cutboard.lastWrittenChangeCount == pasteboard.changeCount)
            #expect(cutboard.lastWrittenChangeCount > previousChangeCount)
            #expect(cutboard.resolvePastePayload() == nil)
        }
    }

    @Test("Cancelled cut is not resurrected from stale pasteboard URLs; external paste works afterwards")
    func cancelledCutDoesNotResurrectStaleItems() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let fileA = FileURI.file("/tmp/folio-cancelled-cut-a.txt")

            cutboard.cut([fileA])
            #expect(cutboard.isCutting)
            cutboard.cancelCut()

            #expect(cutboard.mode == .none)
            #expect(!cutboard.isCutting)
            #expect(cutboard.items.isEmpty)
            #expect(cutboard.cutSet.isEmpty)
            // The cancelled cut payload is still on the system pasteboard for external apps, but
            // Folio must not re-interpret its own write as an external paste.
            #expect(cutboard.resolvePastePayload() == nil)
            #expect(cutboard.resolvePastePayload() == nil)

            // Once an external app writes the pasteboard, external paste works again.
            let externalURL = URL(fileURLWithPath: "/tmp/folio-after-cancel.txt")
            pasteboard.clearContents()
            pasteboard.writeObjects([externalURL as NSURL])
            let payload = cutboard.resolvePastePayload()
            #expect(payload == PastePayload(uris: [FileURI.fileURL(externalURL)], isMove: false, isFromExternalApp: true))
            #expect(cutboard.mode == .none)
        }
    }

    @Test("Consumed cut items are not pasted again from stale pasteboard data")
    func consumedCutDoesNotResurrectStaleItems() {
        withIsolatedPasteboard { pasteboard in
            let cutboard = CutboardState(pasteboard: pasteboard)
            let fileA = FileURI.file("/tmp/folio-moved-a.txt")
            let fileB = FileURI.file("/tmp/folio-moved-b.txt")

            cutboard.cut([fileA, fileB])
            // First paste resolves the internal move payload.
            #expect(cutboard.resolvePastePayload() == PastePayload(uris: [fileA, fileB], isMove: true, isFromExternalApp: false))

            cutboard.consumeCutItems([fileA, fileB])
            #expect(cutboard.mode == .none)
            #expect(!cutboard.isCutting)
            #expect(cutboard.items.isEmpty)
            #expect(cutboard.cutSet.isEmpty)
            // Stale moved URLs may remain on the system pasteboard, but ⌘V in Folio must not use them.
            #expect(cutboard.resolvePastePayload() == nil)
            #expect(cutboard.resolvePastePayload() == nil)

            // External clipboard changes still take over cleanly.
            let externalURL = URL(fileURLWithPath: "/tmp/folio-after-move.txt")
            pasteboard.clearContents()
            pasteboard.writeObjects([externalURL as NSURL])
            let payload = cutboard.resolvePastePayload()
            #expect(payload == PastePayload(uris: [FileURI.fileURL(externalURL)], isMove: false, isFromExternalApp: true))
        }
    }
}

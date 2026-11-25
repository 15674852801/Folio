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
}

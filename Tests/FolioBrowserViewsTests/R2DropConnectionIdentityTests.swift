import FolioCore
@testable import FolioBrowserViews
import Foundation
import Testing

// MARK: - R2-25 Regression: self-drop containment must respect remote connection identity
//
// `BrowserFormatters.isValidDrop` used to compare only `scheme + path` prefixes, so an SFTP drop
// from bookmark A `/docs` into bookmark B `/docs/backup` was rejected as "into itself" even though
// the two bookmarks are different servers. Descendant containment is now only applied within the
// same storage namespace: same local filesystem, same remote connection (scheme + host identity),
// or same archive host.

@Suite("R2-25 drop connection identity")
final class R2DropConnectionIdentityTests {
    private func remote(_ scheme: FileScheme, _ host: String, _ path: String) -> FileURI {
        FileURI.remote(scheme: scheme, host: host, path: path)
    }

    private func local(_ path: String) -> FileURI {
        FileURI.file(path)
    }

    private func archive(_ hostPath: String, _ innerPath: String) -> FileURI {
        FileURI.archive(filePath: hostPath, innerPath: innerPath)
    }

    // MARK: Cross-bookmark remote drops

    @Test("R2-25: SFTP bookmark A /docs -> bookmark B /docs/backup is allowed (copy, not self-containment)")
    func crossBookmarkPathPrefixIsAllowed() {
        let source = remote(.webdav, "bookmark-a", "/docs")
        let destination = remote(.webdav, "bookmark-b", "/docs/backup")

        #expect(BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, isCopy: false))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, isCopy: true))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, operation: .copy))
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [source],
                destinationURI: destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy,
            "different remote hosts are different connections and can only be copied"
        )
    }

    @Test("R2-25: same path on different remote bookmarks is allowed")
    func samePathAcrossBookmarksIsAllowed() {
        let source = remote(.webdav, "bookmark-a", "/docs")
        let destination = remote(.webdav, "bookmark-b", "/docs")
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, isCopy: true))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, isCopy: false))
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [source],
                destinationURI: destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("R2-25: same bookmark /docs -> /docs/backup is still rejected as self-containment")
    func sameBookmarkContainmentIsRejected() {
        let source = remote(.webdav, "bookmark-a", "/docs")
        let destination = remote(.webdav, "bookmark-a", "/docs/backup")

        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, isCopy: true))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, isCopy: false))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, operation: .copy))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, operation: .move))
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [source],
                destinationURI: destination,
                optionPressed: false,
                destinationWritable: true
            ) == .move
        )
        // Exact self-drop is invalid too.
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [source], into: source, isCopy: true))
    }

    @Test("R2-25: mixed batch is rejected when any source is contained by the destination in its own namespace")
    func mixedBatchContainment() {
        let crossSource = remote(.webdav, "bookmark-a", "/docs")
        let sameBookmarkSource = remote(.webdav, "bookmark-b", "/docs/backup")
        let destination = remote(.webdav, "bookmark-b", "/docs/backup/sub")

        // The bookmark-b source is a same-connection ancestor of the destination -> whole batch invalid.
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [crossSource, sameBookmarkSource], into: destination, isCopy: true))
        // Without the same-connection source, the cross-bookmark source is fine (different namespace).
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [crossSource], into: destination, isCopy: true))
    }

    @Test("R2-25: cross-scheme destinations are not treated as the same containment namespace")
    func crossSchemeContainment() {
        let source = remote(.sftp, "host-a", "/docs")
        let destination = remote(.webdav, "host-a", "/docs/backup")
        #expect(!BrowserFormatters.sharesDropContainmentNamespace(source, destination))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [source], into: destination, isCopy: true))
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [source],
                destinationURI: destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    // MARK: Local & archive containment

    @Test("R2-25: local directory -> its child is rejected; local -> sibling is allowed")
    func localContainment() {
        let parent = local("/tmp/folio-r2-drop-parent")
        let child = local("/tmp/folio-r2-drop-parent/child")
        let nested = local("/tmp/folio-r2-drop-parent/child/grandchild")
        let sibling = local("/tmp/folio-r2-drop-sibling")

        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [parent], into: child, isCopy: true))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [parent], into: nested, isCopy: true))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [parent], into: child, isCopy: false))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [parent], into: nested, isCopy: false))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [parent], into: sibling, isCopy: true))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [parent], into: sibling, isCopy: false))
        #expect(BrowserFormatters.sharesDropContainmentNamespace(parent, child))
    }

    @Test("R2-25: archive containment applies only within the same host archive")
    func archiveContainment() {
        let archiveA = archive("/tmp/folio-a.zip", "dir")
        let archiveAChild = archive("/tmp/folio-a.zip", "dir/child")
        let archiveBChild = archive("/tmp/folio-b.zip", "dir/child")

        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [archiveA], into: archiveAChild, isCopy: true))
        #expect(BrowserFormatters.sharesDropContainmentNamespace(archiveA, archiveAChild))
        // Same inner prefix but a different host archive is a different namespace.
        #expect(!BrowserFormatters.sharesDropContainmentNamespace(archiveA, archiveBChild))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [archiveA], into: archiveBChild, isCopy: true))
        // Archive -> local is cross-namespace (always copied).
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [archiveA], into: local("/tmp/folio-drop-local"), isCopy: true))
    }
}

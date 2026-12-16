import FolioCore
@testable import FolioApp
import Foundation
import Testing

// MARK: - P0-08 Regression: duplicate / colliding URIs in pane selection must never crash
//
// S3 object `foo` and prefix `foo/` are distinct URIs (trailing slash preserved). Even if a
// provider transiently returns two items that collapse to the same URI (listing race or an
// older provider bug), `PaneViewModel.selectedItems` must dedupe defensively instead of trapping
// in `Dictionary(uniqueKeysWithValues:)`.

@Suite("PaneViewModel selection safety (P0-08)")
@MainActor
final class PaneSelectionTests {
    private let host = "bucket.example"
    private var rootURI: FileURI {
        FileURI.remote(scheme: .s3, host: host, path: "/")
    }

    private func makePane(
        listing: [FileItem]
    ) -> (pane: PaneViewModel, provider: AppTestMockProvider, router: VFSRouter) {
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .s3)
        provider.setListedItems(listing, for: rootURI)
        router.register(provider)
        let pane = PaneViewModel(initialURI: rootURI, side: .left, router: router)
        return (pane, provider, router)
    }

    @Test("P0-08: two listed items sharing one URI do not crash selectedItems and dedupe to one")
    func duplicateURIsDoNotCrashSelectedItems() async throws {
        let duplicateURI = FileURI.remote(scheme: .s3, host: host, path: "/foo")
        let first = FileItem(uri: duplicateURI, name: "foo", kind: .regularFile, size: 10)
        // A second entry colliding on the same URI (e.g. a folder/object identity collision).
        let second = FileItem(uri: duplicateURI, name: "foo (collision)", kind: .folder)

        let fixture = makePane(listing: [first, second])
        fixture.pane.navigate(to: rootURI, recordHistory: false)
        let loaded = await waitForCondition { fixture.pane.displayedItems.count == 2 }
        #expect(loaded, "both colliding rows should be loaded into the pane")
        #expect(fixture.pane.rawItems.count == 2)
        #expect(Set(fixture.pane.displayedItems.map(\.uri)) == [duplicateURI])

        // This previously trapped in Dictionary(uniqueKeysWithValues:).
        fixture.pane.selectedURIs = [duplicateURI]
        let selected = fixture.pane.selectedItems
        #expect(selected.count == 1)
        #expect(selected.first?.uri == duplicateURI)
        #expect(fixture.pane.primarySelectedItem?.uri == duplicateURI)
    }

    @Test("P0-08: S3 object foo and folder prefix foo/ are distinct and both selectable")
    func s3ObjectAndPrefixAreDistinct() async throws {
        let objectURI = rootURI.appendingPathComponent("foo", isDirectory: false)
        let prefixURI = rootURI.appendingPathComponent("foo", isDirectory: true)

        #expect(objectURI.rawValue == "s3://\(host)/foo")
        #expect(prefixURI.rawValue == "s3://\(host)/foo/")
        #expect(objectURI.path == "/foo")
        #expect(prefixURI.path == "/foo/")
        #expect(objectURI != prefixURI)

        let objectItem = FileItem(uri: objectURI, name: "foo", kind: .regularFile, size: 3)
        let prefixItem = FileItem(uri: prefixURI, name: "foo", kind: .folder)

        let fixture = makePane(listing: [objectItem, prefixItem])
        fixture.pane.navigate(to: rootURI, recordHistory: false)
        let loaded = await waitForCondition { fixture.pane.displayedItems.count == 2 }
        #expect(loaded)
        #expect(Set(fixture.pane.displayedItems.map(\.uri)) == [objectURI, prefixURI])

        fixture.pane.selectedURIs = [objectURI, prefixURI]
        let selected = fixture.pane.selectedItems
        #expect(selected.count == 2, "both the object and the folder prefix must resolve to distinct items")
        #expect(Set(selected.map(\.uri)) == [objectURI, prefixURI])
        #expect(Set(selected.map(\.kind)) == [.regularFile, .folder])
    }

    @Test("P0-08: selectedItems resolves cached items absent from displayedItems and tolerates duplicate cache entries")
    func cachedItemsResolveWhenNotDisplayed() {
        let router = VFSRouter(registerDefaults: false)
        let pane = PaneViewModel(initialURI: rootURI, side: .left, router: router)
        let uri = FileURI.remote(scheme: .s3, host: host, path: "/cached.txt")
        let item = FileItem(uri: uri, name: "cached.txt", kind: .regularFile, size: 1)

        pane.cacheSelectedItems([item, item])
        pane.selectedURIs = [uri]

        #expect(pane.selectedItems == [item])
    }
}

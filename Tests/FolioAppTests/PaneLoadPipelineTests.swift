import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - P2-05 Regression: large-directory loading & filter/sort pipeline
//
// Loading used to re-sort the accumulated listing on the main thread for every streaming batch
// (and sort again inside `recomputeDisplayedItems`). The pane now:
//   * normalizes each listing (Git statuses + one `ListOptions.sort`) on a detached task, using a
//     load-generation token so stale in-flight loads can never overwrite a newer load;
//   * publishes at most one progressive first-paint snapshot (after the first batch) plus one final
//     snapshot, instead of sorting/publishing per batch;
//   * reuses the sorted mirror for filter/tag/sort passes instead of sorting raw items twice;
//   * filters/sorts large listings off-main with a display-generation guard.
// Ordering/filtering semantics must stay identical to `ListOptions.sort` + `SearchService.fuzzyFilter`.

@Suite("Pane large-directory load & display pipeline (P2-05)")
@MainActor
final class PaneLoadPipelineTests {
    private let host = "bigdir.example"
    private let root: FileURI

    init() {
        root = FileURI.remote(scheme: .s3, host: "bigdir.example", path: "/big")
    }

    // MARK: Fixtures

    private func makeItem(
        _ name: String,
        index: Int,
        base: FileURI? = nil,
        isDirectory: Bool = false,
        hidden: Bool = false,
        tags: [TagColor] = [],
        typeDescription: String? = nil
    ) -> FileItem {
        FileItem(
            uri: (base ?? root).appendingPathComponent(name, isDirectory: isDirectory),
            name: name,
            kind: isDirectory ? .folder : .regularFile,
            size: isDirectory ? nil : Int64((index * 37) % 997),
            createdAt: Date(timeIntervalSince1970: 1_600_000_000 + Double((index * 53) % 1_000)),
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double((index * 97) % 2_000)),
            typeDescription: typeDescription ?? (isDirectory ? "Folder" : "Text Document"),
            isHidden: hidden,
            tags: tags
        )
    }

    private func makePane(items: [FileItem]) -> (pane: PaneViewModel, provider: AppTestMockProvider, router: VFSRouter) {
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .s3)
        provider.setListedItems(items, for: root)
        router.register(provider)
        let pane = PaneViewModel(initialURI: root, side: .left, router: router)
        return (pane, provider, router)
    }

    private func rawFor(_ options: ListOptions, items: [FileItem]) -> [FileItem] {
        options.includeHidden ? items : items.filter { !$0.isHidden }
    }

    /// Expected visible rows under the same semantics as the previous on-main implementation.
    private func expectedDisplayed(
        _ options: ListOptions,
        items: [FileItem],
        query: String = "",
        tag: TagColor? = nil
    ) -> [FileItem] {
        var source = options.sort(rawFor(options, items: items))
        if let tag {
            source = source.filter { $0.tags.contains(tag) }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return SearchService.fuzzyFilter(items: source, query: trimmed).map(\.item)
        }
        return source
    }

    // MARK: Large directory: progressive first paint + single final sort

    @Test("P2-05: 1500-item listing publishes a sorted first paint, then one sorted final listing")
    func largeDirectoryProgressiveLoadIsSorted() async throws {
        // Deterministic shuffled names so the provider order is not already sorted.
        let all: [FileItem] = (0..<1500).map { index in
            let name = String(format: "entry-%04d", (index * 397) % 1500)
            return makeItem(name, index: index, isDirectory: index % 25 == 0)
        }
        let fixture = makePane(items: all)
        let pane = fixture.pane
        let batches = [Array(all[0..<500]), Array(all[500..<1000]), Array(all[1000..<1500])]
        fixture.provider.setListingBatches(
            batches,
            for: root,
            batchDelayNanoseconds: 70_000_000
        )
        let options = pane.listOptions

        pane.navigate(to: root, recordHistory: false)

        let sawFirstPaint = await waitForCondition(timeout: 3) { pane.displayedItems.count == 500 }
        #expect(sawFirstPaint, "first batch must be published as a progressive snapshot")
        let firstPaint = pane.displayedItems
        #expect(firstPaint == options.sort(batches[0]), "progressive first paint must already be sorted")
        #expect(pane.displayedFolderCount == firstPaint.filter(\.isDirectory).count)
        #expect(pane.displayedFileCount == firstPaint.filter { !$0.isDirectory }.count)

        let finished = await waitForCondition(timeout: 4) {
            pane.displayedItems.count == 1500 && !pane.isLoading
        }
        #expect(finished)
        #expect(pane.displayedItems == options.sort(all), "final listing must be exactly sorted")
        #expect(pane.rawItems.count == 1500)
        #expect(pane.displayedFolderCount == all.filter(\.isDirectory).count)
        #expect(pane.displayedFileCount == all.filter { !$0.isDirectory }.count)
        #expect(
            pane.appliedListingSnapshotCount == 2,
            "3 streaming batches must publish only 1 progressive snapshot + 1 final snapshot (no per-batch sort/publish)"
        )
    }

    @Test("P2-05: display pass reuses the load-cycle sort instead of sorting raw items twice")
    func displayPassReusesSortedRaw() {
        let items: [FileItem] = (0..<400).map { index in
            makeItem(String(format: "item-%03d", (index * 97) % 400), index: index)
        }
        let options = ListOptions(includeHidden: false, foldersFirst: true, sortBy: .name, ascending: true)
        let listing = PaneListingPipeline.makeListingSnapshot(fetched: items, gitSummary: nil, options: options)
        #expect(listing.sortedRawItems == options.sort(items))

        let display = PaneListingPipeline.makeDisplaySnapshot(
            rawItems: listing.rawItems,
            cachedSortedRaw: listing.sortedRawItems,
            cachedSortedOptions: listing.options,
            spotlightResults: [],
            options: options,
            filterQuery: "",
            activeTagFilter: nil,
            isSpotlightMode: false
        )
        #expect(display.sortedRawItems == nil, "cached sorted raw must be reused, not re-sorted")
        #expect(display.displayedItems == listing.sortedRawItems)
        #expect(display.folderCount == listing.sortedRawItems.filter(\.isDirectory).count)

        // Changing sort options invalidates the cached mirror and re-sorts exactly once.
        let changed = ListOptions(includeHidden: false, foldersFirst: true, sortBy: .size, ascending: false)
        let resorted = PaneListingPipeline.makeDisplaySnapshot(
            rawItems: listing.rawItems,
            cachedSortedRaw: listing.sortedRawItems,
            cachedSortedOptions: listing.options,
            spotlightResults: [],
            options: changed,
            filterQuery: "",
            activeTagFilter: nil,
            isSpotlightMode: false
        )
        #expect(resorted.sortedRawItems == changed.sort(items))
        #expect(resorted.sortedRawOptions == changed)
        #expect(resorted.displayedItems == changed.sort(items))
    }

    // MARK: Generation guard

    @Test("P2-05: a newer reload supersedes an older in-flight load; stale generation results are rejected")
    func newerReloadSupersedesOlderLoad() async throws {
        let rootA = FileURI.remote(scheme: .s3, host: host, path: "/slow")
        let rootB = FileURI.remote(scheme: .s3, host: host, path: "/fast")
        let itemsA = (0..<12).map { makeItem("slow-\($0).txt", index: $0, base: rootA) }
        let itemsB = (0..<7).map { makeItem("fast-\($0).txt", index: $0, base: rootB) }
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .s3)
        provider.setListingBatches([itemsA], for: rootA, batchDelayNanoseconds: 180_000_000)
        provider.setListedItems(itemsB, for: rootB)
        router.register(provider)
        let pane = PaneViewModel(initialURI: rootA, side: .left, router: router)
        let options = pane.listOptions

        pane.navigate(to: rootA, recordHistory: false)
        let generationA = pane.loadGenerationForTesting
        // Let the slow load get in flight, then switch directories before it can finish.
        try? await Task.sleep(nanoseconds: 25_000_000)
        #expect(pane.currentURI == rootA)
        #expect(pane.isLoading)
        pane.navigate(to: rootB, recordHistory: true)
        #expect(pane.loadGenerationForTesting > generationA, "new load must advance the generation token")

        let loadedB = await waitForCondition(timeout: 3) {
            pane.displayedItems == options.sort(itemsB) && !pane.isLoading
        }
        #expect(loadedB)

        // Wait past the slow directory's original delay: it must never overwrite the newer load.
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(pane.currentURI == rootB)
        #expect(pane.rawItems == itemsB)
        #expect(pane.displayedItems == options.sort(itemsB))

        // Late snapshot carrying the older generation: rejected.
        let staleSnapshot = PaneListingPipeline.makeListingSnapshot(
            fetched: itemsA,
            gitSummary: nil,
            options: pane.listOptions
        )
        let acceptedOldGeneration = pane.applyLateListingForTesting(
            staleSnapshot,
            generation: generationA,
            targetURI: rootA,
            gitSummaryAtSnapshot: nil
        )
        #expect(!acceptedOldGeneration, "stale generation snapshot must be rejected")
        #expect(pane.rawItems == itemsB)
        #expect(pane.displayedItems == options.sort(itemsB))

        // Current generation but wrong target directory: rejected.
        let acceptedWrongURI = pane.applyLateListingForTesting(
            staleSnapshot,
            generation: pane.loadGenerationForTesting,
            targetURI: rootA,
            gitSummaryAtSnapshot: nil
        )
        #expect(!acceptedWrongURI, "snapshot for a different target URI must be rejected")
        #expect(pane.displayedItems == options.sort(itemsB))

        // Current generation + current URI: accepted (sanity check the hook isn't always false).
        let freshSnapshot = PaneListingPipeline.makeListingSnapshot(
            fetched: itemsA,
            gitSummary: nil,
            options: pane.listOptions
        )
        let acceptedCurrent = pane.applyLateListingForTesting(
            freshSnapshot,
            generation: pane.loadGenerationForTesting,
            targetURI: rootB,
            gitSummaryAtSnapshot: nil
        )
        #expect(acceptedCurrent)
        #expect(pane.displayedItems == options.sort(itemsA))
    }

    // MARK: Filter / sort / tag semantics

    @Test("P2-05: sort-field, direction, folders-first, hidden, filter and tag semantics are unchanged (small listing)")
    func smallListingSemantics() async throws {
        let items: [FileItem] = [
            makeItem("file 2", index: 0, typeDescription: "Text Document"),
            makeItem("file 10", index: 1, typeDescription: "Text Document"),
            makeItem("alpha.md", index: 2, typeDescription: "Markdown"),
            makeItem("zeta.swift", index: 3, tags: [.red], typeDescription: "Swift Source"),
            makeItem("beta.swift", index: 4, tags: [.red, .blue], typeDescription: "Swift Source"),
            makeItem("gamma.md", index: 5, tags: [.blue], typeDescription: "Markdown"),
            makeItem("delta.txt", index: 6, hidden: true, typeDescription: "Text Document"),
            makeItem("folder 1", index: 7, isDirectory: true, typeDescription: "Folder"),
            makeItem("folder 2", index: 8, isDirectory: true, tags: [.red], typeDescription: "Folder"),
            makeItem("Folder 10", index: 9, isDirectory: true, typeDescription: "Folder")
        ]
        let fixture = makePane(items: items)
        let pane = fixture.pane
        pane.navigate(to: root, recordHistory: false)
        let defaultOptions = pane.listOptions
        let loaded = await waitForCondition {
            pane.rawItems.count == items.filter { !$0.isHidden }.count
                && pane.displayedItems == self.expectedDisplayed(defaultOptions, items: items)
        }
        #expect(loaded)
        #expect(pane.displayedFolderCount == 3)
        #expect(pane.displayedFileCount == 6)

        for foldersFirst in [true, false] {
            for sortBy in [SortField.name, .size, .modifiedDate, .createdDate, .kind] {
                for ascending in [true, false] {
                    let options = ListOptions(
                        includeHidden: false,
                        foldersFirst: foldersFirst,
                        sortBy: sortBy,
                        ascending: ascending,
                        batchSize: 50
                    )
                    pane.updateDisplayOptions(options)
                    let expected = expectedDisplayed(options, items: items)
                    let matched = await waitForCondition(timeout: 2) { pane.displayedItems == expected }
                    #expect(
                        matched,
                        "mismatch for foldersFirst=\(foldersFirst) sortBy=\(sortBy.rawValue) ascending=\(ascending)"
                    )
                }
            }
        }

        // includeHidden change triggers a reload; hidden rows must appear sorted exactly once.
        let hiddenOptions = ListOptions(includeHidden: true, foldersFirst: true, sortBy: .name, ascending: true, batchSize: 50)
        pane.updateDisplayOptions(hiddenOptions)
        let hiddenExpected = expectedDisplayed(hiddenOptions, items: items)
        let hiddenLoaded = await waitForCondition(timeout: 2) { pane.displayedItems == hiddenExpected }
        #expect(hiddenLoaded)
        #expect(pane.displayedItems.contains { $0.name == "delta.txt" })

        // Instant filter uses the same fuzzy ranking as before, over filtered + sorted raw items.
        let filterBase = ListOptions(includeHidden: false, foldersFirst: true, sortBy: .name, ascending: true, batchSize: 50)
        pane.updateDisplayOptions(filterBase)
        _ = await waitForCondition(timeout: 2) { pane.displayedItems == self.expectedDisplayed(filterBase, items: items) }
        pane.filterQuery = "sw"
        let queryExpected = expectedDisplayed(filterBase, items: items, query: "sw")
        let queryLoaded = await waitForCondition(timeout: 2) { pane.displayedItems == queryExpected }
        #expect(queryLoaded)
        #expect(pane.displayedItems.map(\.name) == ["beta.swift", "zeta.swift"])

        // Tag filter composes with the sorted listing.
        pane.filterQuery = ""
        _ = await waitForCondition(timeout: 2) { pane.displayedItems == self.expectedDisplayed(filterBase, items: items) }
        pane.activeTagFilter = .red
        let tagExpected = expectedDisplayed(filterBase, items: items, tag: .red)
        let tagLoaded = await waitForCondition(timeout: 2) { pane.displayedItems == tagExpected }
        #expect(tagLoaded)
        #expect(Set(pane.displayedItems.map(\.name)) == ["zeta.swift", "beta.swift", "folder 2"])
        pane.activeTagFilter = nil
        _ = await waitForCondition(timeout: 2) { pane.displayedItems == self.expectedDisplayed(filterBase, items: items) }
    }

    @Test("P2-05: large-listing sort/filter/tag passes complete asynchronously and stale passes never win")
    func largeListingDisplaySemantics() async throws {
        let items: [FileItem] = (0..<600).map { index in
            let name = String(format: "item-%04d", (index * 331) % 600)
            let isDir = index % 20 == 0
            let tags: [TagColor] = index % 17 == 0 ? [.red] : (index % 23 == 0 ? [.blue] : [])
            return makeItem(
                name,
                index: index,
                isDirectory: isDir,
                hidden: index % 41 == 0,
                tags: tags,
                typeDescription: isDir ? "Folder" : (index % 2 == 0 ? "Text Document" : "Swift Source")
            )
        }
        let fixture = makePane(items: items)
        let pane = fixture.pane
        pane.navigate(to: root, recordHistory: false)
        let defaultOptions = pane.listOptions
        let visibleCount = items.filter { !$0.isHidden }.count
        let loaded = await waitForCondition(timeout: 4) {
            pane.rawItems.count == visibleCount
                && pane.displayedItems == self.expectedDisplayed(defaultOptions, items: items)
        }
        #expect(loaded)
        #expect(pane.displayedItems.count == visibleCount)

        let sizeOptions = ListOptions(includeHidden: false, foldersFirst: false, sortBy: .size, ascending: false, batchSize: 100)
        pane.updateDisplayOptions(sizeOptions)
        let sizeExpected = expectedDisplayed(sizeOptions, items: items)
        let sizeMatched = await waitForCondition(timeout: 3) { pane.displayedItems == sizeExpected }
        #expect(sizeMatched)

        let dateOptions = ListOptions(includeHidden: false, foldersFirst: true, sortBy: .modifiedDate, ascending: true, batchSize: 100)
        pane.updateDisplayOptions(dateOptions)
        let dateExpected = expectedDisplayed(dateOptions, items: items)
        let dateMatched = await waitForCondition(timeout: 3) { pane.displayedItems == dateExpected }
        #expect(dateMatched)

        // Rapid filter typing: only the last query's result may end up displayed.
        pane.filterQuery = "item-0"
        pane.filterQuery = "item-00"
        pane.filterQuery = "item-001"
        let finalQueryExpected = expectedDisplayed(dateOptions, items: items, query: "item-001")
        let queryMatched = await waitForCondition(timeout: 3) { pane.displayedItems == finalQueryExpected }
        #expect(queryMatched)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(pane.displayedItems == finalQueryExpected, "stale filter result must never overwrite the latest query")

        pane.filterQuery = ""
        _ = await waitForCondition(timeout: 3) { pane.displayedItems == self.expectedDisplayed(dateOptions, items: items) }

        pane.activeTagFilter = .red
        let tagExpected = expectedDisplayed(dateOptions, items: items, tag: .red)
        let tagMatched = await waitForCondition(timeout: 3) { pane.displayedItems == tagExpected }
        #expect(tagMatched)
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(pane.displayedItems == tagExpected)

        pane.activeTagFilter = nil
        let allOptions = ListOptions(includeHidden: true, foldersFirst: true, sortBy: .name, ascending: true, batchSize: 100)
        pane.updateDisplayOptions(allOptions)
        let allExpected = expectedDisplayed(allOptions, items: items)
        let allMatched = await waitForCondition(timeout: 3) { pane.displayedItems == allExpected }
        #expect(allMatched)
        #expect(pane.displayedItems.count == 600)
        #expect(pane.displayedFolderCount == items.filter(\.isDirectory).count)
        #expect(pane.displayedFileCount == items.filter { !$0.isDirectory }.count)
    }

    // MARK: R2-21 Git status overlay off-main

    /// Gate that suspends Git probe calls until the test completes them, and tracks call indices.
    private final class GatedGitSummaryProvider: @unchecked Sendable {
        private let lock = NSLock()
        private var nextCallIndex = 0
        private var continuations: [(Int, CheckedContinuation<GitRepoSummary?, Never>)] = []

        func summary(for uri: FileURI, forceRefresh: Bool) async -> GitRepoSummary? {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    let index = nextCallIndex
                    nextCallIndex += 1
                    continuations.append((index, continuation))
                }
            }
        }

        var calls: Int { lock.withLock { nextCallIndex } }

        func complete(call index: Int, with summary: GitRepoSummary?) {
            let matching: [CheckedContinuation<GitRepoSummary?, Never>] = lock.withLock {
                let found = continuations.filter { $0.0 == index }.map(\.1)
                continuations.removeAll { $0.0 == index }
                return found
            }
            for continuation in matching {
                continuation.resume(returning: summary)
            }
        }
    }

    private func makeGitPane(
        items: [FileItem],
        root: FileURI
    ) -> (pane: PaneViewModel, gate: GatedGitSummaryProvider) {
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .file, capabilities: .localFull)
        provider.setListedItems(items, for: root)
        router.register(provider)
        let gate = GatedGitSummaryProvider()
        let pane = PaneViewModel(initialURI: root, side: .left, router: router)
        pane.gitSummaryProvider = { [gate] uri, force in
            await gate.summary(for: uri, forceRefresh: force)
        }
        return (pane, gate)
    }

    @Test("R2-21: large listing Git overlay sorts/recomputes off-main and matches ListOptions.sort")
    func largeGitOverlayAppliesOffMain() async throws {
        let repoURI = FileURI.file("/virtual/r2-git-repo")
        let items: [FileItem] = (0..<600).map { index in
            let name = String(format: "file-%04d.swift", (index * 331) % 600)
            return makeItem(name, index: index, base: repoURI)
        }
        let (pane, gate) = makeGitPane(items: items, root: repoURI)
        let options = pane.listOptions
        pane.navigate(to: repoURI, recordHistory: false)
        let loaded = await waitForCondition(timeout: 4) {
            pane.displayedItems.count == 600 && !pane.isLoading && gate.calls == 1
        }
        #expect(loaded)
        #expect(pane.gitSummary == nil)
        #expect(pane.gitOverlayOffMainCount == 0)

        var statuses: [String: GitFileStatus] = [:]
        for (index, item) in items.enumerated() where index % 10 == 0 {
            statuses[item.uri.path] = .modified
        }
        let summary = GitRepoSummary(
            rootURI: repoURI,
            branch: "main",
            changedCount: statuses.count,
            fileStatuses: statuses
        )
        gate.complete(call: 0, with: summary)

        let withGit = PaneListingPipeline.applyingGitStatuses(to: items, summary: summary)
        let applied = await waitForCondition(timeout: 4) {
            pane.gitSummary == summary
                && pane.gitOverlayOffMainCount == 1
                && pane.displayedItems == options.sort(withGit)
        }
        #expect(applied, "large Git overlay must publish sorted raw + displayed rows after the off-main pass")
        #expect(pane.rawItems == withGit)
        #expect(pane.displayedItems.count == 600)
        #expect(pane.displayedItems.allSatisfy { $0.gitStatus == statuses[$0.uri.path] })
        #expect(pane.displayedItems.map(\.name) == options.sort(withGit).map(\.name))
    }

    @Test("R2-21: a stale Git probe from an older directory cannot overwrite a newer listing")
    func staleGitProbeDoesNotOverwriteNewerListing() async throws {
        let rootA = FileURI.file("/virtual/r2-git-slow")
        let rootB = FileURI.file("/virtual/r2-git-fast")
        let itemsA: [FileItem] = (0..<400).map { index in
            let name = String(format: "slow-%04d.swift", (index * 331) % 400)
            return makeItem(name, index: index, base: rootA)
        }
        let itemsB: [FileItem] = (0..<5).map { index in
            makeItem("fast-\(index).swift", index: index, base: rootB)
        }
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .file, capabilities: .localFull)
        provider.setListedItems(itemsA, for: rootA)
        provider.setListedItems(itemsB, for: rootB)
        router.register(provider)
        let gate = GatedGitSummaryProvider()
        let pane = PaneViewModel(initialURI: rootA, side: .left, router: router)
        pane.gitSummaryProvider = { [gate] uri, force in
            await gate.summary(for: uri, forceRefresh: force)
        }
        let options = pane.listOptions

        pane.navigate(to: rootA, recordHistory: false)
        let loadedA = await waitForCondition(timeout: 4) {
            pane.currentURI == rootA && pane.displayedItems.count == 400 && !pane.isLoading && gate.calls == 1
        }
        #expect(loadedA)

        pane.navigate(to: rootB, recordHistory: true)
        let loadedB = await waitForCondition(timeout: 4) {
            pane.currentURI == rootB && pane.displayedItems.count == 5 && !pane.isLoading && gate.calls == 2
        }
        #expect(loadedB)

        // The old probe (call 0, for rootA) completes after the pane moved to rootB: must be ignored.
        var staleStatuses: [String: GitFileStatus] = [:]
        for (index, item) in itemsA.enumerated() where index % 7 == 0 {
            staleStatuses[item.uri.path] = .modified
        }
        gate.complete(
            call: 0,
            with: GitRepoSummary(rootURI: rootA, branch: "main", changedCount: staleStatuses.count, fileStatuses: staleStatuses)
        )
        try? await Task.sleep(nanoseconds: 180_000_000)

        #expect(pane.currentURI == rootB)
        #expect(pane.gitSummary == nil, "stale probe must not set a summary for the new directory")
        #expect(pane.rawItems == itemsB)
        #expect(pane.displayedItems == options.sort(itemsB))
        #expect(pane.gitOverlayOffMainCount == 0)

        // The current probe (call 1, for rootB) applies normally.
        let statusB: [String: GitFileStatus] = [itemsB[2].uri.path: .untracked]
        let summaryB = GitRepoSummary(rootURI: rootB, branch: "main", changedCount: 1, fileStatuses: statusB)
        gate.complete(call: 1, with: summaryB)
        let appliedB = await waitForCondition(timeout: 3) {
            pane.gitSummary == summaryB
                && pane.displayedItems == options.sort(PaneListingPipeline.applyingGitStatuses(to: itemsB, summary: summaryB))
        }
        #expect(appliedB)
        #expect(pane.gitOverlayOffMainCount == 0, "small listing applies synchronously")
    }

    @Test("R2-21: a stale Git status probe cannot overwrite a newer status for the same listing")
    func staleGitStatusCannotOverwriteNewerStatus() async throws {
        let root = FileURI.file("/virtual/r2-git-status")
        let items: [FileItem] = (0..<6).map { index in
            makeItem("status-\(index).swift", index: index, base: root)
        }
        let updatedItems: [FileItem] = items + [makeItem("status-new.swift", index: 99, base: root)]
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .file, capabilities: .localFull)
        provider.setListedItems(items, for: root)
        router.register(provider)
        let gate = GatedGitSummaryProvider()
        let pane = PaneViewModel(initialURI: root, side: .left, router: router)
        pane.gitSummaryProvider = { [gate] uri, force in
            await gate.summary(for: uri, forceRefresh: force)
        }
        let options = pane.listOptions

        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 6 && !pane.isLoading && gate.calls == 1
        }
        #expect(loaded)

        // A watcher refresh changes the listing and starts a newer Git probe (call 1).
        provider.setListedItems(updatedItems, for: root)
        pane.refreshFromWatcherForTesting()
        let refreshed = await waitForCondition(timeout: 3) {
            pane.rawItems.count == 7 && !pane.isLoading && gate.calls == 2
        }
        #expect(refreshed)

        let oldSummary = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: 1,
            fileStatuses: [items[0].uri.path: .modified]
        )
        let newSummary = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: 2,
            fileStatuses: [
                items[0].uri.path: .added,
                items[1].uri.path: .conflict
            ]
        )
        // Newer probe completes first...
        gate.complete(call: 1, with: newSummary)
        let expected = options.sort(PaneListingPipeline.applyingGitStatuses(to: updatedItems, summary: newSummary))
        let appliedNew = await waitForCondition(timeout: 3) {
            pane.gitSummary == newSummary && pane.displayedItems == expected
        }
        #expect(appliedNew)
        // ...then the older cancelled probe completes; it must not overwrite the newer status.
        gate.complete(call: 0, with: oldSummary)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(pane.gitSummary == newSummary)
        #expect(pane.rawItems == PaneListingPipeline.applyingGitStatuses(to: updatedItems, summary: newSummary))
        #expect(pane.displayedItems == expected)
        #expect(pane.displayedItems.first { $0.name == "status-0.swift" }?.gitStatus == .added)
    }
}

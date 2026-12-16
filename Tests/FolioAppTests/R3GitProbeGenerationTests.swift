import FolioCore
@testable import FolioApp
import Foundation
import Testing

// MARK: - R3-20 Git status probe generation & stale-badge clearing
//
// Git probes now carry a monotonic generation (bumped on every probe start, on real directory
// switches and on tear-down). The newest probe result always wins — including clean / non-Git
// nil results that must clear leftover per-file badges — while an older out-of-order or superseded
// probe can never overwrite a newer status. Large listings overlay/clear + re-sort off the main
// actor under the same generation guard.

@Suite("R3-20 Git probe generation & stale badge clearing")
@MainActor
final class R3GitProbeGenerationTests {
    // MARK: Gate & fixtures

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

    private func makeItem(_ name: String, index: Int, base: FileURI) -> FileItem {
        FileItem(
            uri: base.appendingPathComponent(name, isDirectory: false),
            name: name,
            kind: .regularFile,
            size: Int64(index),
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
        )
    }

    private func makeGitPane(
        items: [FileItem],
        root: FileURI
    ) -> (pane: PaneViewModel, provider: AppTestMockProvider, gate: GatedGitSummaryProvider) {
        let router = VFSRouter(registerDefaults: false)
        let provider = AppTestMockProvider(scheme: .file, capabilities: .localFull)
        provider.setListedItems(items, for: root)
        router.register(provider)
        let gate = GatedGitSummaryProvider()
        let pane = PaneViewModel(initialURI: root, side: .left, router: router)
        pane.gitSummaryProvider = { [gate] uri, force in
            await gate.summary(for: uri, forceRefresh: force)
        }
        return (pane, provider, gate)
    }

    /// Changes the provider listing and runs the quiet watcher-refresh path (which re-probes Git
    /// because the root listing changed), waiting for the new raw items and the new probe call.
    private func refreshWithNewListing(
        pane: PaneViewModel,
        provider: AppTestMockProvider,
        root: FileURI,
        items: [FileItem],
        gate: GatedGitSummaryProvider,
        expectedCall: Int
    ) async -> Bool {
        provider.setListedItems(items, for: root)
        pane.refreshFromWatcherForTesting()
        return await waitForCondition(timeout: 3) {
            pane.rawItems.count == items.count && !pane.isLoading && gate.calls == expectedCall
        }
    }

    // MARK: Continuous same-directory updates

    @Test("R3-20: modified -> conflict -> non-Git nil updates badges and clears stale markers")
    func sameDirectorySequentialUpdatesClearBadges() async throws {
        let root = FileURI.file("/virtual/r3-git-seq")
        let items0: [FileItem] = (0..<6).map { makeItem("file-\($0).swift", index: $0, base: root) }
        let (pane, provider, gate) = makeGitPane(items: items0, root: root)
        let options = pane.listOptions
        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 6 && !pane.isLoading && gate.calls == 1
        }
        #expect(loaded)
        #expect(pane.gitSummary == nil)

        // Round 1: file-0 / file-1 modified.
        let modified = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: 2,
            fileStatuses: [
                items0[0].uri.path: .modified,
                items0[1].uri.path: .modified
            ]
        )
        gate.complete(call: 0, with: modified)
        let appliedModified = await waitForCondition(timeout: 3) {
            pane.gitSummary == modified
                && pane.displayedItems == options.sort(PaneListingPipeline.overlayingGitStatuses(items0, summary: modified))
        }
        #expect(appliedModified)
        #expect(pane.displayedItems.first { $0.name == "file-0.swift" }?.gitStatus == .modified)
        #expect(pane.gitOverlayOffMainCount == 0, "small listing applies synchronously")

        // Round 2: file-0 conflict, file-2 added; file-1 omitted -> its badge must be cleared.
        let items1 = items0 + [makeItem("file-new.swift", index: 6, base: root)]
        let refreshed1 = await refreshWithNewListing(
            pane: pane,
            provider: provider,
            root: root,
            items: items1,
            gate: gate,
            expectedCall: 2
        )
        #expect(refreshed1)
        let conflict = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: 2,
            fileStatuses: [
                items1[0].uri.path: .conflict,
                items1[2].uri.path: .added
            ]
        )
        gate.complete(call: 1, with: conflict)
        let appliedConflict = await waitForCondition(timeout: 3) {
            pane.gitSummary == conflict
                && pane.displayedItems == options.sort(PaneListingPipeline.overlayingGitStatuses(items1, summary: conflict))
        }
        #expect(appliedConflict)
        #expect(pane.displayedItems.first { $0.name == "file-0.swift" }?.gitStatus == .conflict)
        #expect(pane.displayedItems.first { $0.name == "file-1.swift" }?.gitStatus == nil, "omitted file must lose its old badge")
        #expect(pane.displayedItems.first { $0.name == "file-2.swift" }?.gitStatus == .added)

        // Round 3: directory is no longer a Git work tree (nil summary) -> all badges cleared.
        let items2 = items1 + [makeItem("file-extra.swift", index: 7, base: root)]
        let refreshed2 = await refreshWithNewListing(
            pane: pane,
            provider: provider,
            root: root,
            items: items2,
            gate: gate,
            expectedCall: 3
        )
        #expect(refreshed2)
        gate.complete(call: 2, with: nil)
        let cleared = await waitForCondition(timeout: 3) {
            pane.gitSummary == nil
                && pane.displayedItems == options.sort(PaneListingPipeline.overlayingGitStatuses(items2, summary: nil))
        }
        #expect(cleared, "non-Git nil probe must clear leftover badges and refresh displayed order")
        #expect(pane.displayedItems.allSatisfy { $0.gitStatus == nil })
        #expect(pane.rawItems.allSatisfy { $0.gitStatus == nil })
        #expect(pane.displayedItems.count == 8)
    }

    @Test("R3-20: an empty-fileStatus summary clears leftover badges (clean after modified)")
    func emptyFileStatusSummaryClearsLeftoverBadges() async throws {
        let root = FileURI.file("/virtual/r3-git-empty")
        let items0: [FileItem] = (0..<5).map { makeItem("doc-\($0).md", index: $0, base: root) }
        let (pane, provider, gate) = makeGitPane(items: items0, root: root)
        let options = pane.listOptions
        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 5 && !pane.isLoading && gate.calls == 1
        }
        #expect(loaded)

        let modified = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: 1,
            fileStatuses: [items0[0].uri.path: .modified]
        )
        gate.complete(call: 0, with: modified)
        let appliedModified = await waitForCondition(timeout: 3) {
            pane.gitSummary == modified && pane.displayedItems.contains { $0.name == "doc-0.md" && $0.gitStatus == .modified }
        }
        #expect(appliedModified)

        let items1 = items0 + [makeItem("doc-new.md", index: 5, base: root)]
        let refreshed = await refreshWithNewListing(
            pane: pane,
            provider: provider,
            root: root,
            items: items1,
            gate: gate,
            expectedCall: 2
        )
        #expect(refreshed)

        // A summary with no per-file statuses (clean work tree) must publish and clear badges.
        let clean = GitRepoSummary(rootURI: root, branch: "main", changedCount: 0, fileStatuses: [:])
        gate.complete(call: 1, with: clean)
        let appliedClean = await waitForCondition(timeout: 3) {
            pane.gitSummary == clean
                && pane.displayedItems == options.sort(PaneListingPipeline.overlayingGitStatuses(items1, summary: clean))
        }
        #expect(appliedClean, "empty fileStatuses summary must clear previous badges and refresh displayed rows")
        #expect(pane.displayedItems.allSatisfy { $0.gitStatus == nil })
        #expect(pane.rawItems.allSatisfy { $0.gitStatus == nil })
    }

    // MARK: Out-of-order probes

    @Test("R3-20: an older probe completing after a newer probe started is discarded")
    func olderProbeCompletingAfterNewerStartedIsDiscarded() async throws {
        let root = FileURI.file("/virtual/r3-git-out-of-order")
        let items0: [FileItem] = (0..<6).map { makeItem("item-\($0).swift", index: $0, base: root) }
        let (pane, provider, gate) = makeGitPane(items: items0, root: root)
        let options = pane.listOptions
        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition(timeout: 3) {
            pane.displayedItems.count == 6 && !pane.isLoading && gate.calls == 1
        }
        #expect(loaded)

        let items1 = items0 + [makeItem("item-new.swift", index: 6, base: root)]
        let refreshed = await refreshWithNewListing(
            pane: pane,
            provider: provider,
            root: root,
            items: items1,
            gate: gate,
            expectedCall: 2
        )
        #expect(refreshed)

        // The cancelled older probe (call 0) returns first with stale statuses: must be discarded.
        let staleSummary = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: 1,
            fileStatuses: [items0[0].uri.path: .modified]
        )
        gate.complete(call: 0, with: staleSummary)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(pane.gitSummary == nil, "stale probe must not publish a summary")
        #expect(pane.displayedItems == options.sort(items1), "stale probe must not add badges")
        #expect(pane.rawItems == items1)
        #expect(pane.gitOverlayOffMainCount == 0)

        // The current probe (call 1) publishes; the stale status never resurfaces.
        let currentSummary = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: 2,
            fileStatuses: [
                items1[1].uri.path: .conflict,
                items1[2].uri.path: .added
            ]
        )
        gate.complete(call: 1, with: currentSummary)
        let applied = await waitForCondition(timeout: 3) {
            pane.gitSummary == currentSummary
                && pane.displayedItems == options.sort(PaneListingPipeline.overlayingGitStatuses(items1, summary: currentSummary))
        }
        #expect(applied)
        #expect(pane.displayedItems.first { $0.name == "item-0.swift" }?.gitStatus == nil, "stale modified badge must not apply")
        #expect(pane.displayedItems.first { $0.name == "item-1.swift" }?.gitStatus == .conflict)
        #expect(pane.displayedItems.first { $0.name == "item-2.swift" }?.gitStatus == .added)
    }

    // MARK: Large listing: generation guarded, off-main overlay/clear

    @Test("R3-20: large listing probe is generation-guarded, applies off-main, and clears stale badges off-main")
    func largeListingGenerationGuardedAndOffMain() async throws {
        let root = FileURI.file("/virtual/r3-git-large")
        let items0: [FileItem] = (0..<600).map { index in
            let name = String(format: "file-%04d.swift", (index * 331) % 600)
            return makeItem(name, index: index, base: root)
        }
        let (pane, provider, gate) = makeGitPane(items: items0, root: root)
        let options = pane.listOptions
        pane.navigate(to: root, recordHistory: false)
        let loaded = await waitForCondition(timeout: 4) {
            pane.displayedItems.count == 600 && !pane.isLoading && gate.calls == 1
        }
        #expect(loaded)
        #expect(pane.gitOverlayOffMainCount == 0)

        // Newer probe starts when the listing changes (call 1); call 0 is cancelled/superseded.
        let extra1 = makeItem("zz-extra.swift", index: 600, base: root)
        let items1 = items0 + [extra1]
        let refreshed1 = await refreshWithNewListing(
            pane: pane,
            provider: provider,
            root: root,
            items: items1,
            gate: gate,
            expectedCall: 2
        )
        #expect(refreshed1)

        // Old probe returns late: generation guard drops it without any off-main overlay.
        var staleStatuses: [String: GitFileStatus] = [:]
        for (index, item) in items0.enumerated() where index % 10 == 0 {
            staleStatuses[item.uri.path] = .modified
        }
        let staleSummary = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: staleStatuses.count,
            fileStatuses: staleStatuses
        )
        gate.complete(call: 0, with: staleSummary)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(pane.gitSummary == nil)
        #expect(pane.gitOverlayOffMainCount == 0, "stale generation must not start an overlay")
        #expect(pane.displayedItems == options.sort(items1))

        // Current probe applies off-main.
        var newStatuses: [String: GitFileStatus] = [:]
        for (index, item) in items1.enumerated() where index % 7 == 0 {
            newStatuses[item.uri.path] = .conflict
        }
        let newSummary = GitRepoSummary(
            rootURI: root,
            branch: "main",
            changedCount: newStatuses.count,
            fileStatuses: newStatuses
        )
        gate.complete(call: 1, with: newSummary)
        let withGit = PaneListingPipeline.overlayingGitStatuses(items1, summary: newSummary)
        let applied = await waitForCondition(timeout: 4) {
            pane.gitSummary == newSummary
                && pane.gitOverlayOffMainCount == 1
                && pane.displayedItems == options.sort(withGit)
        }
        #expect(applied, "large Git overlay must sort/recompute off-main")
        #expect(pane.rawItems == withGit)
        #expect(pane.displayedItems.count == 601)
        #expect(pane.displayedItems.allSatisfy { $0.gitStatus == newStatuses[$0.uri.path] })

        // Clearing via a non-Git nil probe on a large listing: badges present in the refreshed raw
        // rows are cleared + re-sorted off-main, and gitSummary is published as nil.
        let extra2 = makeItem("zz-extra2.swift", index: 601, base: root)
        let items2 = items1 + [extra2]
        let refreshed2 = await refreshWithNewListing(
            pane: pane,
            provider: provider,
            root: root,
            items: items2,
            gate: gate,
            expectedCall: 3
        )
        #expect(refreshed2)
        #expect(pane.rawItems.contains { $0.gitStatus != nil }, "watcher reload carries the previous summary's badges")
        gate.complete(call: 2, with: nil)
        let cleaned = await waitForCondition(timeout: 4) {
            pane.gitSummary == nil
                && pane.gitOverlayOffMainCount == 2
                && pane.displayedItems == options.sort(PaneListingPipeline.overlayingGitStatuses(items2, summary: nil))
        }
        #expect(cleaned, "large non-Git nil probe must clear badges and re-sort off-main")
        #expect(pane.displayedItems.allSatisfy { $0.gitStatus == nil })
        #expect(pane.rawItems.allSatisfy { $0.gitStatus == nil })
        #expect(pane.displayedItems.count == 602)
    }
}

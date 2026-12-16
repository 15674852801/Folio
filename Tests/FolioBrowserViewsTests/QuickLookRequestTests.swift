import Foundation
import Testing
import FolioCore
@testable import FolioBrowserViews

// MARK: - Batch 3 / Item 9: Quick Look request lifecycle
//
// Regression targets:
// * `A -> empty -> A` must not be deduped after the empty selection cleared the panel.
// * Emptying the selection must cancel in-flight materialization, reset progress, and bump the
//   request generation token.
// * A slow/stale materialization completing after clear, close, or switching selection must not
//   write old items back into the panel.
// * `closePreview` bumps the generation so a completion arriving after dismissal is ignored.

@MainActor
private final class QuickLookTestHarness {
    var visible = true
    var shown: [[String]] = []
    var shownBringFront: [Bool] = []
    var clearCount = 0
    var hideCount = 0
    var progress: [(active: Bool, name: String?)] = []
    var materializeCalls: [[String]] = []
    var localCalls: [[String]] = []
    var started: [String] = []
    var pendingGate: CheckedContinuation<Void, Never>?

    var materializeImpl: @MainActor ([FileItem], VFSRouter) async -> [String] = { items, _ in
        items.map(\.name)
    }
    var localImpl: @MainActor ([FileItem]) -> [String] = { items in
        items.map(\.name)
    }
}

@Suite("Quick Look request coordinator (item 9)")
@MainActor
final class QuickLookRequestTests {

    // MARK: Fixtures & Helpers

    private let router = VFSRouter(registerDefaults: false)

    private func localItem(_ name: String) -> FileItem {
        FileItem(uri: FileURI.file("/folio/\(name)"), name: name, kind: .regularFile)
    }

    private func remoteItem(_ name: String) -> FileItem {
        let uri = FileURI.remote(scheme: .sftp, host: "srv", path: "/work/\(name)")
        return FileItem(uri: uri, name: name, kind: .regularFile)
    }

    private func makeCoordinator(_ harness: QuickLookTestHarness) -> QuickLookRequestCoordinator<String> {
        QuickLookRequestCoordinator(
            hooks: .init(
                isPanelVisible: { harness.visible },
                show: { items, bringFront in
                    harness.shown.append(items)
                    harness.shownBringFront.append(bringFront)
                },
                clear: {
                    harness.clearCount += 1
                },
                hide: {
                    harness.hideCount += 1
                },
                progress: { active, name in
                    harness.progress.append((active: active, name: name))
                }
            ),
            resolveLocal: { items in
                harness.localCalls.append(items.map(\.name))
                return harness.localImpl(items)
            },
            materialize: { items, router in
                harness.materializeCalls.append(items.map(\.name))
                return await harness.materializeImpl(items, router)
            }
        )
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    // MARK: A -> empty -> A

    @Test("local A -> empty -> A re-requests and shows A again (not deduped)")
    func localAEmptyAReRequests() {
        let harness = QuickLookTestHarness()
        let coordinator = makeCoordinator(harness)
        let a = localItem("a.txt")

        // A shown via the synchronous local fast path (no materialization, no progress callback).
        coordinator.updateSelectionIfVisible(items: [a], router: router)
        #expect(harness.shown == [["a.txt"]])
        #expect(harness.localCalls == [["a.txt"]])
        #expect(harness.materializeCalls.isEmpty)
        #expect(harness.progress.isEmpty)
        #expect(coordinator.lastRequestedURIs == [a.uri])

        // Repeating the same selection is deduped.
        coordinator.updateSelectionIfVisible(items: [a], router: router)
        #expect(harness.shown.count == 1)
        #expect(harness.localCalls.count == 1)

        // Emptying the selection cancels/resets state and clears the panel content.
        let generationBeforeClear = coordinator.generation
        coordinator.updateSelectionIfVisible(items: [], router: router)
        #expect(harness.clearCount == 1)
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(coordinator.generation > generationBeforeClear)

        // Selecting A again must re-request and show A again (the old code deduped this).
        let generationAfterClear = coordinator.generation
        coordinator.updateSelectionIfVisible(items: [a], router: router)
        #expect(harness.shown == [["a.txt"], ["a.txt"]])
        #expect(harness.localCalls == [["a.txt"], ["a.txt"]])
        #expect(coordinator.lastRequestedURIs == [a.uri])
        #expect(coordinator.generation > generationAfterClear)
    }

    @Test("remote A -> empty -> A re-materializes and shows A again")
    func remoteAEmptyAReRequests() async {
        let harness = QuickLookTestHarness()
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")

        coordinator.updateSelectionIfVisible(items: [a], router: router)
        let firstShown = await waitUntil { harness.shown == [["a.txt"]] }
        #expect(firstShown)
        #expect(harness.materializeCalls == [["a.txt"]])
        #expect(harness.progress.map(\.active) == [true, false])

        coordinator.updateSelectionIfVisible(items: [], router: router)
        #expect(harness.clearCount == 1)
        #expect(coordinator.lastRequestedURIs.isEmpty)

        coordinator.updateSelectionIfVisible(items: [a], router: router)
        let secondShown = await waitUntil { harness.shown.count == 2 }
        #expect(secondShown)
        #expect(harness.shown == [["a.txt"], ["a.txt"]])
        #expect(harness.materializeCalls == [["a.txt"], ["a.txt"]], "A must be re-requested after empty")
        #expect(harness.progress.map(\.active) == [true, false, true, false])
        #expect(coordinator.lastRequestedURIs == [a.uri])
    }

    @Test("updateSelectionIfVisible does nothing while the panel is not visible")
    func hiddenPanelIsIgnored() {
        let harness = QuickLookTestHarness()
        harness.visible = false
        let coordinator = makeCoordinator(harness)
        let a = localItem("a.txt")

        coordinator.updateSelectionIfVisible(items: [a], router: router)
        coordinator.updateSelectionIfVisible(items: [], router: router)
        #expect(harness.shown.isEmpty)
        #expect(harness.localCalls.isEmpty)
        #expect(harness.clearCount == 0)
        #expect(coordinator.lastRequestedURIs.isEmpty)
    }

    // MARK: Stale materialization

    @Test("slow materialization completing after empty selection does not write old items")
    func staleMaterializationAfterClear() async throws {
        let harness = QuickLookTestHarness()
        harness.materializeImpl = { items, _ in
            harness.started.append(items.first?.name ?? "")
            await withCheckedContinuation { continuation in
                harness.pendingGate = continuation
            }
            return items.map(\.name)
        }
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")

        coordinator.preview(items: [a], router: router)
        let started = await waitUntil { harness.started == ["a.txt"] }
        #expect(started)
        let slowTask = try #require(coordinator.materializationTask)
        #expect(harness.progress.map(\.active) == [true])
        #expect(coordinator.isMaterializing)

        // Empty selection cancels the slow request, resets progress and clears the panel.
        coordinator.updateSelectionIfVisible(items: [], router: router)
        #expect(harness.clearCount == 1)
        #expect(!coordinator.isMaterializing)
        #expect(coordinator.materializationTask == nil)
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(harness.progress.map(\.active) == [true, false], "cancel must reset progress state")
        #expect(harness.progress.last?.name == nil)

        // Let the slow materialization finish after the clear: it must be ignored.
        let gate = try #require(harness.pendingGate)
        harness.pendingGate = nil
        gate.resume()
        await slowTask.value

        #expect(harness.shown.isEmpty, "stale materialization must not show old items after clear")
        #expect(harness.clearCount == 1)
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(harness.progress.map(\.active) == [true, false], "stale completion must not emit progress")
    }

    @Test("slow materialization for A completing after switching to B does not overwrite B")
    func staleMaterializationAfterSwitch() async throws {
        let harness = QuickLookTestHarness()
        harness.materializeImpl = { items, _ in
            harness.started.append(items.first?.name ?? "")
            await withCheckedContinuation { continuation in
                harness.pendingGate = continuation
            }
            return items.map(\.name)
        }
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")
        let b = localItem("b.txt")

        coordinator.preview(items: [a], router: router)
        let started = await waitUntil { harness.started == ["a.txt"] }
        #expect(started)
        let slowTask = try #require(coordinator.materializationTask)

        // Switch to a local file B: cancels A's materialization immediately and shows B.
        harness.materializeImpl = { items, _ in items.map(\.name) }
        coordinator.updateSelectionIfVisible(items: [b], router: router)
        #expect(harness.shown == [["b.txt"]])
        #expect(harness.localCalls == [["b.txt"]])
        #expect(coordinator.lastRequestedURIs == [b.uri])
        let generationForB = coordinator.generation

        // Now the slow A materialization completes: it must not overwrite B or emit progress.
        let gate = try #require(harness.pendingGate)
        harness.pendingGate = nil
        gate.resume()
        await slowTask.value

        #expect(harness.shown == [["b.txt"]], "stale A must not overwrite B")
        #expect(coordinator.lastRequestedURIs == [b.uri])
        #expect(coordinator.generation == generationForB)
        #expect(harness.progress.last?.active == false)
    }

    @Test("closePreview bumps generation and cancels a slow materialization")
    func closePreviewCancelsAndBumpsGeneration() async throws {
        let harness = QuickLookTestHarness()
        harness.materializeImpl = { items, _ in
            harness.started.append(items.first?.name ?? "")
            await withCheckedContinuation { continuation in
                harness.pendingGate = continuation
            }
            return items.map(\.name)
        }
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")

        coordinator.preview(items: [a], router: router)
        let started = await waitUntil { harness.started == ["a.txt"] }
        #expect(started)
        let slowTask = try #require(coordinator.materializationTask)
        let generationBeforeClose = coordinator.generation

        coordinator.closePreview()
        #expect(harness.hideCount == 1)
        #expect(coordinator.generation > generationBeforeClose, "closePreview must bump generation")
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(coordinator.materializationTask == nil)
        #expect(!coordinator.isMaterializing)
        #expect(harness.progress.last?.active == false, "close must reset progress state")

        let gate = try #require(harness.pendingGate)
        harness.pendingGate = nil
        gate.resume()
        await slowTask.value

        #expect(harness.shown.isEmpty, "materialization completing after close must be ignored")
        #expect(harness.hideCount == 1)
    }

    @Test("materialization yielding no items clears a previous preview instead of leaving it stale")
    func emptyMaterializationClearsPreviousPreview() async {
        let harness = QuickLookTestHarness()
        let coordinator = makeCoordinator(harness)
        let localA = localItem("a.txt")
        let remoteB = remoteItem("b.txt")

        coordinator.preview(items: [localA], router: router)
        #expect(harness.shown == [["a.txt"]])

        harness.materializeImpl = { _, _ in [] }
        coordinator.preview(items: [remoteB], router: router)
        let cleared = await waitUntil { harness.clearCount == 1 }
        #expect(cleared)
        #expect(harness.shown == [["a.txt"]], "no stale new items should be shown")
        #expect(harness.progress.map(\.active) == [true, false])
        #expect(coordinator.lastRequestedURIs == [remoteB.uri])
        #expect(!coordinator.isMaterializing)
    }

    // MARK: Toggle

    @Test("toggle opens when hidden and closes when visible")
    func toggleBehavior() {
        let harness = QuickLookTestHarness()
        harness.visible = false
        let coordinator = makeCoordinator(harness)
        let a = localItem("a.txt")

        coordinator.toggle(items: [a], router: router)
        #expect(harness.shown == [["a.txt"]])
        #expect(harness.hideCount == 0)

        harness.visible = true
        coordinator.toggle(items: [a], router: router)
        #expect(harness.hideCount == 1)
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(harness.shown.count == 1)
    }
}

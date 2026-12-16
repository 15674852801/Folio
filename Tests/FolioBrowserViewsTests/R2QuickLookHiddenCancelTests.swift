import Foundation
import Testing
import FolioCore
@testable import FolioBrowserViews

// MARK: - R2-17: Quick Look cancellation while the panel is still hidden
//
// A first remote/archive preview materializes *before* `QLPreviewPanel` becomes visible. While
// that request is in flight the panel is still hidden, so `updateSelectionIfVisible` must not
// early-return: clearing the selection must cancel the slow request (no stale popup), and a new
// selection must supersede it so only the newest selection is shown. With no panel and no
// in-flight request the update stays a no-op (legacy behavior).

@MainActor
private final class R2QuickLookHarness {
    var visible = false
    var shown: [[String]] = []
    var shownBringFront: [Bool] = []
    var clearCount = 0
    var hideCount = 0
    var progress: [(active: Bool, name: String?)] = []
    var materializeCalls: [[String]] = []
    var localCalls: [[String]] = []
    var started: [String] = []
    var pendingGates: [String: CheckedContinuation<Void, Never>] = [:]

    var materializeImpl: @MainActor ([FileItem], VFSRouter) async -> [String] = { items, _ in
        items.map(\.name)
    }
    var localImpl: @MainActor ([FileItem]) -> [String] = { items in
        items.map(\.name)
    }
}

@Suite("R2-17 Quick Look hidden-panel cancellation")
@MainActor
final class R2QuickLookHiddenCancelTests {

    private let router = VFSRouter(registerDefaults: false)

    private func localItem(_ name: String) -> FileItem {
        FileItem(uri: FileURI.file("/folio/\(name)"), name: name, kind: .regularFile)
    }

    private func remoteItem(_ name: String) -> FileItem {
        let uri = FileURI.remote(scheme: .sftp, host: "srv", path: "/work/\(name)")
        return FileItem(uri: uri, name: name, kind: .regularFile)
    }

    private func makeCoordinator(_ harness: R2QuickLookHarness) -> QuickLookRequestCoordinator<String> {
        QuickLookRequestCoordinator(
            hooks: .init(
                isPanelVisible: { harness.visible },
                show: { items, bringFront in
                    harness.shown.append(items)
                    harness.shownBringFront.append(bringFront)
                },
                clear: { harness.clearCount += 1 },
                hide: { harness.hideCount += 1 },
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

    /// Makes the materializer suspend until the test resumes the gate registered for the item name.
    private func installSlowMaterializer(_ harness: R2QuickLookHarness) {
        harness.materializeImpl = { items, _ in
            let name = items.first?.name ?? ""
            harness.started.append(name)
            await withCheckedContinuation { continuation in
                harness.pendingGates[name] = continuation
            }
            return items.map(\.name)
        }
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

    private func resumeGate(_ harness: R2QuickLookHarness, for name: String) throws {
        let removed = harness.pendingGates.removeValue(forKey: name)
        let gate = try #require(removed)
        gate.resume()
    }

    // MARK: Tests

    @Test("slow remote A preview while panel hidden -> empty selection cancels it (no stale popup)")
    func hiddenSlowPreviewCancelledByEmptySelection() async throws {
        let harness = R2QuickLookHarness()
        installSlowMaterializer(harness)
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")

        // First remote preview starts materializing while the panel is still hidden.
        coordinator.preview(items: [a], router: router)
        let started = await waitUntil { harness.started == ["a.txt"] }
        #expect(started)
        #expect(harness.visible == false)
        let slowTask = try #require(coordinator.materializationTask)
        #expect(coordinator.hasInFlightMaterialization)
        #expect(harness.progress.map(\.active) == [true])

        // Clearing the selection must reach the coordinator even though the panel is hidden.
        coordinator.updateSelectionIfVisible(items: [], router: router)
        #expect(harness.clearCount == 1)
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(!coordinator.hasInFlightMaterialization)
        #expect(coordinator.materializationTask == nil)
        #expect(harness.progress.map(\.active) == [true, false])

        // The slow materialization finishing afterwards must not pop the panel up.
        try resumeGate(harness, for: "a.txt")
        await slowTask.value

        #expect(harness.shown.isEmpty, "stale first preview must not show after the selection cleared")
        #expect(harness.clearCount == 1)
        #expect(harness.progress.map(\.active) == [true, false])
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(!coordinator.hasInFlightMaterialization)
    }

    @Test("slow remote A -> local B while panel hidden shows only B; late A completion is ignored")
    func hiddenSlowPreviewSupersededByLocalSelection() async throws {
        let harness = R2QuickLookHarness()
        installSlowMaterializer(harness)
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")
        let b = localItem("b.txt")

        coordinator.preview(items: [a], router: router)
        let started = await waitUntil { harness.started == ["a.txt"] }
        #expect(started)
        let slowTask = try #require(coordinator.materializationTask)
        let generationForA = coordinator.generation

        // Selecting a local file while A is still materializing must cancel A and show B.
        coordinator.updateSelectionIfVisible(items: [b], router: router)
        #expect(coordinator.generation > generationForA)
        #expect(harness.shown == [["b.txt"]])
        #expect(harness.localCalls == [["b.txt"]])
        #expect(coordinator.lastRequestedURIs == [b.uri])
        #expect(!coordinator.hasInFlightMaterialization)
        #expect(harness.progress.last?.active == false)

        // A completes late: ignored, B stays on screen.
        try resumeGate(harness, for: "a.txt")
        await slowTask.value
        #expect(harness.shown == [["b.txt"]], "late A must not overwrite B")
        #expect(coordinator.lastRequestedURIs == [b.uri])
    }

    @Test("slow remote A -> slow remote B while panel hidden shows only B; both completions ordered safely")
    func hiddenSlowPreviewSupersededBySlowSelection() async throws {
        let harness = R2QuickLookHarness()
        installSlowMaterializer(harness)
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")
        let b = remoteItem("b.txt")

        coordinator.preview(items: [a], router: router)
        let startedA = await waitUntil { harness.started == ["a.txt"] }
        #expect(startedA)
        let taskA = try #require(coordinator.materializationTask)

        coordinator.updateSelectionIfVisible(items: [b], router: router)
        let startedB = await waitUntil { harness.started == ["a.txt", "b.txt"] }
        #expect(startedB)
        let taskB = try #require(coordinator.materializationTask)
        #expect(coordinator.lastRequestedURIs == [b.uri])
        #expect(harness.progress.map(\.active) == [true, false, true])

        // Resume A first: it is stale and must not show or emit progress.
        try resumeGate(harness, for: "a.txt")
        await taskA.value
        #expect(harness.shown.isEmpty)
        #expect(harness.progress.map(\.active) == [true, false, true])

        // Then B completes: only B is shown.
        try resumeGate(harness, for: "b.txt")
        await taskB.value
        let shownB = await waitUntil { harness.shown == [["b.txt"]] }
        #expect(shownB)
        #expect(harness.shown == [["b.txt"]])
        #expect(harness.progress.map(\.active) == [true, false, true, false])
        #expect(coordinator.lastRequestedURIs == [b.uri])
        #expect(!coordinator.hasInFlightMaterialization)
    }

    @Test("same-URI selection while materializing does not restart the in-flight request")
    func sameSelectionWhileInFlightDoesNotRestart() async throws {
        let harness = R2QuickLookHarness()
        installSlowMaterializer(harness)
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")

        coordinator.preview(items: [a], router: router)
        let started = await waitUntil { harness.started == ["a.txt"] }
        #expect(started)
        let task = try #require(coordinator.materializationTask)
        let generation = coordinator.generation

        // Selection updates for the exact same URIs must be deduped even while the panel is hidden
        // and the request is in flight.
        coordinator.updateSelectionIfVisible(items: [a], router: router)
        #expect(harness.materializeCalls == [["a.txt"]])
        #expect(harness.started == ["a.txt"])
        #expect(coordinator.generation == generation)
        #expect(coordinator.materializationTask != nil, "existing task must stay active")

        try resumeGate(harness, for: "a.txt")
        await task.value
        let shown = await waitUntil { harness.shown == [["a.txt"]] }
        #expect(shown)
        #expect(harness.progress.map(\.active) == [true, false])
    }

    @Test("closePreview cancels hidden in-flight work; previewing the same file again re-requests and shows it")
    func closeThenReopenSameFile() async throws {
        let harness = R2QuickLookHarness()
        installSlowMaterializer(harness)
        let coordinator = makeCoordinator(harness)
        let a = remoteItem("a.txt")

        coordinator.preview(items: [a], router: router)
        let started = await waitUntil { harness.started == ["a.txt"] }
        #expect(started)
        let slowTask = try #require(coordinator.materializationTask)
        let generationBeforeClose = coordinator.generation

        coordinator.closePreview()
        #expect(coordinator.generation > generationBeforeClose)
        #expect(harness.hideCount == 1)
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(!coordinator.hasInFlightMaterialization)
        #expect(harness.progress.last?.active == false)

        try resumeGate(harness, for: "a.txt")
        await slowTask.value
        #expect(harness.shown.isEmpty, "materialization finishing after close must be ignored")

        // Reopening the same file must start a fresh request (never deduped against a closed one).
        harness.materializeImpl = { items, _ in items.map(\.name) }
        coordinator.preview(items: [a], router: router)
        let shown = await waitUntil { harness.shown == [["a.txt"]] }
        #expect(shown)
        #expect(harness.materializeCalls.count == 2)
        #expect(harness.materializeCalls.last == ["a.txt"])
        #expect(coordinator.lastRequestedURIs == [a.uri])
        #expect(!coordinator.hasInFlightMaterialization)
    }

    @Test("hidden panel with no in-flight request stays a no-op")
    func hiddenPanelWithoutRequestIsNoOp() {
        let harness = R2QuickLookHarness()
        harness.visible = false
        let coordinator = makeCoordinator(harness)
        let a = localItem("a.txt")

        coordinator.updateSelectionIfVisible(items: [a], router: router)
        coordinator.updateSelectionIfVisible(items: [], router: router)

        #expect(harness.shown.isEmpty)
        #expect(harness.localCalls.isEmpty)
        #expect(harness.clearCount == 0)
        #expect(harness.materializeCalls.isEmpty)
        #expect(coordinator.lastRequestedURIs.isEmpty)
        #expect(!coordinator.hasInFlightMaterialization)
    }
}

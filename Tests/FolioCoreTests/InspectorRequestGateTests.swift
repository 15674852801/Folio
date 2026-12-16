import Foundation
import Testing
@testable import FolioCore

// MARK: - Helpers

private func fileURI(_ path: String) -> FileURI {
    FileURI.file(path)
}

private let inspectorDirectory = fileURI("/tmp/folio-inspector")

/// Models how InspectorView applies async results: a completion writes state only when its token
/// is still the latest generation.
@MainActor
private final class InspectorGateHarness {
    var gate = InspectorRequestGate()
    var applied: String?

    func begin(_ name: String) -> InspectorRequestToken {
        gate.begin(
            selectedURI: name.isEmpty ? nil : fileURI("/tmp/folio-inspector/\(name)"),
            directoryURI: inspectorDirectory
        )
    }

    @discardableResult
    func apply(_ token: InspectorRequestToken, value: String) -> Bool {
        guard gate.isCurrent(token) else { return false }
        applied = value
        return true
    }
}

// MARK: - Tests

@Suite("Inspector Request Gate Tests")
struct InspectorRequestGateTests {
    @Test("Old token result is discarded after a new selection begins")
    func oldTokenResultDiscarded() {
        var gate = InspectorRequestGate()
        let itemA = fileURI("/tmp/folio-inspector/a.txt")
        let itemB = fileURI("/tmp/folio-inspector/b.txt")
        let tokenA = gate.begin(selectedURI: itemA, directoryURI: inspectorDirectory)

        var applied: String?
        // Selection switches to B while A's async work is still running.
        let tokenB = gate.begin(selectedURI: itemB, directoryURI: inspectorDirectory)
        #expect(!gate.isCurrent(tokenA))

        // A's late completion is rejected...
        if gate.isCurrent(tokenA) { applied = "A" }
        #expect(applied == nil)
        // ...while B's completion is applied.
        if gate.isCurrent(tokenB) { applied = "B" }
        #expect(applied == "B")
        #expect(gate.isCurrent(tokenB))
    }

    @Test("Rapid A -> B -> A navigation rejects the first A generation even though the URI matches")
    func rapidABASelection() {
        var gate = InspectorRequestGate()
        let itemA = fileURI("/tmp/folio-inspector/a.txt")
        let itemB = fileURI("/tmp/folio-inspector/b.txt")

        let tokenA1 = gate.begin(selectedURI: itemA, directoryURI: inspectorDirectory)
        let tokenB = gate.begin(selectedURI: itemB, directoryURI: inspectorDirectory)
        let tokenA2 = gate.begin(selectedURI: itemA, directoryURI: inspectorDirectory)

        // Identity alone would accept tokenA1 again; the generation check must reject it.
        #expect(tokenA1.selectedURI == tokenA2.selectedURI)
        #expect(tokenA1.directoryURI == tokenA2.directoryURI)
        #expect(tokenA1.generation != tokenA2.generation)
        #expect(tokenA2.generation > tokenA1.generation)
        #expect(!gate.isCurrent(tokenA1))
        #expect(!gate.isCurrent(tokenB))
        #expect(gate.isCurrent(tokenA2))

        // Explicit identity + generation check agrees.
        #expect(!gate.isCurrent(tokenA1, selectedURI: itemA, directoryURI: inspectorDirectory))
        #expect(!gate.isCurrent(tokenB, selectedURI: itemA, directoryURI: inspectorDirectory))
        #expect(gate.isCurrent(tokenA2, selectedURI: itemA, directoryURI: inspectorDirectory))
    }

    @Test("Directory change invalidates a token for the same selected item")
    func directoryChangeInvalidatesToken() {
        var gate = InspectorRequestGate()
        let item = fileURI("/tmp/folio-inspector/item.txt")
        let dirOne = fileURI("/tmp/folio-inspector/one")
        let dirTwo = fileURI("/tmp/folio-inspector/two")

        let tokenOne = gate.begin(selectedURI: item, directoryURI: dirOne)
        let tokenTwo = gate.begin(selectedURI: item, directoryURI: dirTwo)

        #expect(!gate.isCurrent(tokenOne))
        #expect(!gate.isCurrent(tokenOne, selectedURI: item, directoryURI: dirTwo))
        #expect(gate.isCurrent(tokenTwo))
        #expect(gate.isCurrent(tokenTwo, selectedURI: item, directoryURI: dirTwo))
        #expect(!gate.isCurrent(tokenTwo, selectedURI: item, directoryURI: dirOne))
    }

    @Test("isCurrent(token:selectedURI:directoryURI:) rejects a mismatched selection identity")
    func identityMismatchRejected() {
        var gate = InspectorRequestGate()
        let item = fileURI("/tmp/folio-inspector/a.txt")
        let otherItem = fileURI("/tmp/folio-inspector/b.txt")
        let otherDirectory = fileURI("/tmp/folio-inspector/elsewhere")
        let token = gate.begin(selectedURI: item, directoryURI: inspectorDirectory)

        #expect(gate.isCurrent(token))
        #expect(gate.isCurrent(token, selectedURI: item, directoryURI: inspectorDirectory))
        #expect(!gate.isCurrent(token, selectedURI: otherItem, directoryURI: inspectorDirectory))
        #expect(!gate.isCurrent(token, selectedURI: item, directoryURI: otherDirectory))
        #expect(!gate.isCurrent(token, selectedURI: nil, directoryURI: inspectorDirectory))
    }

    @Test("invalidate discards in-flight results and a later begin uses a fresh generation")
    func invalidateDiscardsInFlightResults() {
        var gate = InspectorRequestGate()
        let item = fileURI("/tmp/folio-inspector/a.txt")
        let tokenBefore = gate.begin(selectedURI: item, directoryURI: inspectorDirectory)

        // Inspector disappears (or the task is cancelled): nothing may write state anymore.
        gate.invalidate()
        #expect(gate.current == nil)
        #expect(!gate.isCurrent(tokenBefore))
        #expect(!gate.isCurrent(tokenBefore, selectedURI: item, directoryURI: inspectorDirectory))

        // Reappearing starts a new generation; results from before invalidation stay stale.
        let tokenAfter = gate.begin(selectedURI: item, directoryURI: inspectorDirectory)
        #expect(!gate.isCurrent(tokenBefore))
        #expect(gate.isCurrent(tokenAfter))
        #expect(tokenAfter.generation > tokenBefore.generation)
    }

    @Test("Out-of-order async completions: stale A result is discarded, newer B result is applied")
    @MainActor
    func outOfOrderAsyncCompletions() async {
        let harness = InspectorGateHarness()
        let tokenA = harness.begin("A")
        let releaseA = AsyncStream.makeStream(of: Void.self)

        // A's async load is in flight, waiting for its slow disk work to finish.
        let taskA = Task { @MainActor in
            for await _ in releaseA.stream {}
            return harness.apply(tokenA, value: "A-result")
        }

        // The user selects B; B's load finishes first.
        let tokenB = harness.begin("B")
        #expect(harness.apply(tokenB, value: "B-result"))
        #expect(harness.applied == "B-result")

        // A's slow work now completes late and tries to write its stale result.
        releaseA.continuation.yield(())
        releaseA.continuation.finish()
        let appliedStale = await taskA.value

        #expect(!appliedStale)
        #expect(harness.applied == "B-result")
        #expect(harness.gate.isCurrent(tokenB))
        #expect(!harness.gate.isCurrent(tokenA))
    }

    @Test("Out-of-order async completions after A -> B -> A: first A result is dropped")
    @MainActor
    func outOfOrderAfterABA() async {
        let harness = InspectorGateHarness()
        let tokenA1 = harness.begin("A")
        let releaseA1 = AsyncStream.makeStream(of: Void.self)

        let taskA1 = Task { @MainActor in
            for await _ in releaseA1.stream {}
            return harness.apply(tokenA1, value: "A-first-result")
        }

        // Navigate A -> B -> A while the first A request is still in flight.
        _ = harness.begin("B")
        let tokenA2 = harness.begin("A")
        #expect(harness.apply(tokenA2, value: "A-second-result"))
        #expect(harness.applied == "A-second-result")

        releaseA1.continuation.yield(())
        releaseA1.continuation.finish()
        let appliedStale = await taskA1.value

        #expect(!appliedStale)
        #expect(harness.applied == "A-second-result")
        #expect(harness.gate.isCurrent(tokenA2))
        #expect(!harness.gate.isCurrent(tokenA1))
    }
}

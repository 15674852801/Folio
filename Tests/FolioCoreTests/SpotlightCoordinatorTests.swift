import Foundation
import Testing
@testable import FolioCore

// MARK: - Test Doubles

/// Deterministic query source used to exercise the real runner/engine orchestration without
/// Spotlight indexing. `stop()` deliberately clears the result set, mirroring the old holder
/// behaviour where stopping the query made later reads observe empty state.
private final class FakeSpotlightQueryHandle: SpotlightQueryHandle, @unchecked Sendable {
    var items: [FileItem]
    private(set) var snapshotCount = 0
    private(set) var snapshotAfterStopCount = 0
    private(set) var stopCount = 0
    private(set) var itemsAtStop: [FileItem] = []

    init(items: [FileItem]) {
        self.items = items
    }

    func snapshot(limit: Int) -> [FileItem] {
        snapshotCount += 1
        if stopCount > 0 {
            snapshotAfterStopCount += 1
        }
        return Array(items.prefix(max(1, limit)))
    }

    func stop() {
        stopCount += 1
        itemsAtStop = items
        items = []
    }
}

private final class FakeSpotlightQueryEnvironment: SpotlightQueryEnvironment, @unchecked Sendable {
    let handle: FakeSpotlightQueryHandle
    var failStart = false
    private(set) var startCount = 0
    private(set) var startedQuery: String?
    private(set) var startedScope: FileURI?
    private var onProgress: (@Sendable () -> Void)?
    private var onFinish: (@Sendable () -> Void)?

    init(handle: FakeSpotlightQueryHandle) {
        self.handle = handle
    }

    func start(
        query: String,
        scope: FileURI?,
        onProgress: @escaping @Sendable () -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) -> (any SpotlightQueryHandle)? {
        startCount += 1
        startedQuery = query
        startedScope = scope
        self.onProgress = onProgress
        self.onFinish = onFinish
        return failStart ? nil : handle
    }

    func triggerProgress() {
        onProgress?()
    }

    func triggerFinish() {
        onFinish?()
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

// MARK: - Helpers

private func makeItem(_ name: String) -> FileItem {
    FileItem(
        uri: FileURI.file("/tmp/folio-spotlight-tests/\(name)"),
        name: name,
        kind: .regularFile,
        size: 1,
        typeDescription: "文件"
    )
}

private func collectBatches(_ stream: AsyncStream<[FileItem]>) async -> [[FileItem]] {
    var batches: [[FileItem]] = []
    for await batch in stream {
        batches.append(batch)
    }
    return batches
}

private func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: @escaping @Sendable () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return true
}

// MARK: - Coordinator Tests

@Suite("Spotlight Result Coordinator Tests")
struct SpotlightCoordinatorTests {
    @Test("Finish-only (no progress) emits the final snapshot and finishes")
    func finishOnlyEmitsFinalSnapshot() async {
        let items = [makeItem("alpha"), makeItem("beta")]
        let coordinator = SpotlightResultCoordinator()

        coordinator.finish(with: items)
        #expect(coordinator.isFinished)
        #expect(!coordinator.isActive)

        let batches = await collectBatches(coordinator.stream)
        #expect(batches == [items])
    }

    @Test("Final snapshot differing from the last progress batch wins and arrives before finish")
    func finalSnapshotWinsOverLastProgress() async {
        let progressA = [makeItem("progress-a")]
        let progressB = [makeItem("progress-b")]
        let finalItems = [makeItem("final-1"), makeItem("final-2")]
        let coordinator = SpotlightResultCoordinator()

        coordinator.emitProgress(progressA)
        coordinator.emitProgress(progressB)
        coordinator.finish(with: finalItems)
        #expect(coordinator.isFinished)

        let batches = await collectBatches(coordinator.stream)
        #expect(batches == [progressA, progressB, finalItems])
        #expect(batches.last == finalItems)
    }

    @Test("Final snapshot identical to the last progress batch is emitted exactly once")
    func identicalFinalSnapshotIsNotDuplicated() async {
        let items = [makeItem("same")]
        let coordinator = SpotlightResultCoordinator()

        coordinator.emitProgress(items)
        coordinator.finish(with: items)

        let batches = await collectBatches(coordinator.stream)
        #expect(batches == [items])
    }

    @Test("Duplicate finish and progress after finish are ignored")
    func duplicateFinishAndLateProgressIgnored() async {
        let progressItems = [makeItem("progress")]
        let finalItems = [makeItem("final")]
        let laterItems = [makeItem("later")]
        let coordinator = SpotlightResultCoordinator()

        coordinator.emitProgress(progressItems)
        coordinator.finish(with: finalItems)
        coordinator.finish(with: laterItems)
        coordinator.finish()
        coordinator.emitProgress(laterItems)

        #expect(coordinator.isFinished)
        let batches = await collectBatches(coordinator.stream)
        #expect(batches == [progressItems, finalItems])
    }

    @Test("Empty results finish cleanly")
    func emptyResultsFinishCleanly() async {
        let coordinator = SpotlightResultCoordinator()
        coordinator.finish(with: [])

        let batches = await collectBatches(coordinator.stream)
        #expect(batches == [[]])
        #expect(coordinator.isFinished)
    }

    @Test("Programmatic cancel stops further emission and finishes the stream")
    func programmaticCancelStopsEmission() async {
        let first = [makeItem("first")]
        let coordinator = SpotlightResultCoordinator()

        coordinator.emitProgress(first)
        coordinator.cancel()
        coordinator.emitProgress([makeItem("ignored")])
        coordinator.finish(with: [makeItem("ignored-final")])
        coordinator.cancel()

        #expect(coordinator.isCancelled)
        let batches = await collectBatches(coordinator.stream)
        #expect(batches == [first])
    }

    @Test("Consumer cancellation stops emission and fires the cancellation handler once")
    func consumerCancellationStopsEmission() async throws {
        let coordinator = SpotlightResultCoordinator()
        let cancelCount = LockedCounter()
        coordinator.setCancellationHandler {
            cancelCount.increment()
        }

        let consumer = Task {
            for await _ in coordinator.stream {}
        }
        // Let the consumer register and start awaiting the stream before cancelling it.
        try await Task.sleep(for: .milliseconds(30))
        consumer.cancel()
        await consumer.value

        let didCancel = await waitUntil { coordinator.isCancelled }
        let didNotify = await waitUntil { cancelCount.value == 1 }
        #expect(didCancel)
        #expect(didNotify)

        // Nothing may be emitted after the consumer cancelled; the stream stays terminated.
        coordinator.emitProgress([makeItem("late")])
        coordinator.finish(with: [makeItem("late-final")])
        let batches = await collectBatches(coordinator.stream)
        #expect(batches.isEmpty)
        #expect(coordinator.isCancelled)
        #expect(cancelCount.value == 1)
    }
}

// MARK: - Runner / Engine Tests

@Suite("Spotlight Query Runner Tests")
struct SpotlightQueryRunnerTests {
    @Test("Engine finish handler emits and finishes synchronously before stopping the query")
    func engineFinishIsSynchronousBeforeStop() async {
        let finalItems = [makeItem("alpha"), makeItem("beta")]
        let handle = FakeSpotlightQueryHandle(items: finalItems)
        let environment = FakeSpotlightQueryEnvironment(handle: handle)
        let coordinator = SpotlightResultCoordinator()
        let engine = SpotlightQueryEngine(
            coordinator: coordinator,
            environment: environment,
            query: "alpha",
            scope: nil,
            limit: 10
        )

        #expect(engine.start())
        #expect(handle.stopCount == 0)

        // Simulate the finish notification arriving on the delivery thread. There is no await
        // between here and the assertions: the final snapshot must already be buffered, the
        // stream already finished, and the query only stopped afterwards.
        environment.triggerFinish()

        #expect(handle.snapshotCount == 1)
        #expect(handle.stopCount == 1)
        #expect(handle.snapshotAfterStopCount == 0)
        #expect(handle.itemsAtStop == finalItems)
        #expect(coordinator.isFinished)

        let batches = await collectBatches(coordinator.stream)
        #expect(batches == [finalItems])
    }

    @Test("Runner finish-only (no progress) emits the final snapshot and finishes")
    @MainActor
    func runnerFinishOnlyEmitsFinalSnapshot() async {
        let finalItems = [makeItem("one"), makeItem("two")]
        let handle = FakeSpotlightQueryHandle(items: finalItems)
        let environment = FakeSpotlightQueryEnvironment(handle: handle)

        let stream = SpotlightSearchRunner.makeStream(
            query: "  folio  ",
            scope: nil,
            limit: 10,
            environment: environment
        )

        #expect(environment.startCount == 1)
        #expect(environment.startedQuery == "folio")

        environment.triggerFinish()
        #expect(handle.stopCount == 1)
        #expect(handle.snapshotCount == 1)
        #expect(handle.snapshotAfterStopCount == 0)

        let batches = await collectBatches(stream)
        #expect(batches == [finalItems])
    }

    @Test("Runner emits the differing final snapshot after progress and then stops the query")
    @MainActor
    func runnerFinalSnapshotWinsOverProgress() async {
        let progressItems = [makeItem("progress-only")]
        let finalItems = [makeItem("final-a"), makeItem("final-b")]
        let handle = FakeSpotlightQueryHandle(items: progressItems)
        let environment = FakeSpotlightQueryEnvironment(handle: handle)

        let stream = SpotlightSearchRunner.makeStream(
            query: "report",
            scope: nil,
            limit: 10,
            environment: environment
        )

        environment.triggerProgress()
        #expect(handle.snapshotCount == 1)

        // The query results change before the finish notification arrives.
        handle.items = finalItems
        environment.triggerFinish()

        #expect(handle.snapshotCount == 2)
        #expect(handle.stopCount == 1)
        #expect(handle.snapshotAfterStopCount == 0)

        let batches = await collectBatches(stream)
        #expect(batches == [progressItems, finalItems])
        #expect(batches.last == finalItems)
    }

    @Test("Runner ignores duplicate finish and progress after finish")
    @MainActor
    func runnerIgnoresDuplicateFinishAndLateProgress() async {
        let finalItems = [makeItem("final")]
        let handle = FakeSpotlightQueryHandle(items: finalItems)
        let environment = FakeSpotlightQueryEnvironment(handle: handle)

        let stream = SpotlightSearchRunner.makeStream(
            query: "x",
            scope: nil,
            limit: 5,
            environment: environment
        )

        environment.triggerFinish()
        let snapshotsAtFinish = handle.snapshotCount
        environment.triggerProgress()
        environment.triggerFinish()
        environment.triggerFinish()

        #expect(handle.snapshotCount == snapshotsAtFinish)
        #expect(handle.stopCount == 1)

        let batches = await collectBatches(stream)
        #expect(batches == [finalItems])
    }

    @Test("Runner forwards the scope and limit to the query snapshot")
    @MainActor
    func runnerForwardsScopeAndLimit() async {
        let handle = FakeSpotlightQueryHandle(items: [makeItem("a"), makeItem("b")])
        let environment = FakeSpotlightQueryEnvironment(handle: handle)
        let scope = FileURI.file("/tmp/folio-spotlight-scope")

        let stream = SpotlightSearchRunner.makeStream(
            query: "a",
            scope: scope,
            limit: 1,
            environment: environment
        )

        #expect(environment.startedScope == scope)
        environment.triggerFinish()

        let batches = await collectBatches(stream)
        #expect(batches == [[makeItem("a")]])
    }

    @Test("Runner finishes cleanly when the query fails to start")
    @MainActor
    func runnerStartFailureFinishesCleanly() async {
        let handle = FakeSpotlightQueryHandle(items: [makeItem("ignored")])
        let environment = FakeSpotlightQueryEnvironment(handle: handle)
        environment.failStart = true

        let stream = SpotlightSearchRunner.makeStream(
            query: "x",
            scope: nil,
            limit: 5,
            environment: environment
        )

        let batches = await collectBatches(stream)
        #expect(batches.isEmpty)
        #expect(handle.stopCount == 0)
    }

    @Test("Empty query returns an immediately finished stream without starting a query")
    func emptyQueryFinishesImmediately() async {
        let handle = FakeSpotlightQueryHandle(items: [])
        let environment = FakeSpotlightQueryEnvironment(handle: handle)

        let stream = SpotlightSearchRunner.makeStream(
            query: "   \n ",
            scope: nil,
            limit: 5,
            environment: environment
        )

        let batches = await collectBatches(stream)
        #expect(batches.isEmpty)
        #expect(environment.startCount == 0)
        #expect(handle.stopCount == 0)
    }

    @Test("Consumer cancellation stops the query through the engine")
    func consumerCancellationStopsQuery() async throws {
        let coordinator = SpotlightResultCoordinator()
        let handle = FakeSpotlightQueryHandle(items: [makeItem("never-emitted")])
        let environment = FakeSpotlightQueryEnvironment(handle: handle)
        let engine = SpotlightQueryEngine(
            coordinator: coordinator,
            environment: environment,
            query: "cancel-me",
            scope: nil,
            limit: 5,
            // Run cancellation teardown synchronously for a deterministic headless test.
            scheduleCancellation: { work in work() }
        )
        #expect(engine.start())
        #expect(environment.startCount == 1)

        let consumer = Task {
            for await _ in coordinator.stream {}
        }
        try await Task.sleep(for: .milliseconds(30))
        consumer.cancel()
        await consumer.value

        let stopped = await waitUntil { handle.stopCount == 1 }
        #expect(stopped)
        #expect(coordinator.isCancelled)

        // Late notifications must be ignored after cancellation, and the snapshot must not be
        // read from a stopped query.
        environment.triggerProgress()
        environment.triggerFinish()
        #expect(handle.snapshotCount == 0)
        #expect(handle.stopCount == 1)
    }
}

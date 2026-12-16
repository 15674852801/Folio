import Foundation
import os

// MARK: - Spotlight Result Coordinator

/// Serializes Spotlight result snapshots into a single `AsyncStream<[FileItem]>`.
///
/// The coordinator is the single source of truth for emission order and completion:
/// - Progress snapshots are yielded in call order while the stream is active.
/// - `finish(with:)` delivers the final snapshot exactly once and then finishes the stream. When
///   the final snapshot differs from the last progress batch, it is yielded as the last element
///   before the stream finishes, so the complete result set can never be dropped. When it is
///   identical to the last progress batch, that batch already is the final snapshot and is not
///   duplicated.
/// - Any progress, finish, or cancel arriving after the stream finished or was cancelled is
///   ignored (duplicate finish notifications are safe).
/// - Consumer cancellation stops emission and invokes the optional cancellation handler so the
///   owning query can be torn down.
///
/// `finish(with:)` emits synchronously on the calling thread: by the time it returns, the final
/// snapshot is in the stream buffer and the continuation is finished.
final class SpotlightResultCoordinator: @unchecked Sendable {
    private enum Phase {
        case active
        case finished
        case cancelled
    }

    private struct State {
        var phase: Phase = .active
        var onCancel: (@Sendable () -> Void)?
        /// Last batch handed to the stream, used to avoid emitting the final snapshot twice when
        /// it equals the last progress batch (`nil` = nothing emitted yet).
        var lastEmitted: [FileItem]?
    }

    /// The stream fed by this coordinator. Consumer cancellation is observed through the
    /// continuation's termination handler.
    let stream: AsyncStream<[FileItem]>

    private let continuation: AsyncStream<[FileItem]>.Continuation
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: [FileItem].self)
        self.stream = stream
        self.continuation = continuation
        continuation.onTermination = { [weak self] reason in
            self?.handleTermination(reason)
        }
    }

    /// Registers a callback invoked once if the consumer terminates the stream before the
    /// coordinator finishes (for example, a cancelled search task).
    func setCancellationHandler(_ handler: @escaping @Sendable () -> Void) {
        let shouldInvokeNow: Bool = lock.withLock { state in
            switch state.phase {
            case .active:
                state.onCancel = handler
                return false
            case .cancelled:
                // The consumer already went away before the owner registered its teardown hook.
                return true
            case .finished:
                return false
            }
        }
        if shouldInvokeNow {
            handler()
        }
    }

    /// Yields a progress snapshot while the stream is active. Ignored after finish/cancel.
    func emitProgress(_ items: [FileItem]) {
        lock.withLock { state in
            guard state.phase == .active else { return }
            state.lastEmitted = items
            _ = continuation.yield(items)
        }
    }

    /// Delivers the final snapshot exactly once and finishes the stream.
    ///
    /// The final snapshot is yielded as the last element when no previous batch equals it; when
    /// the last progress batch is already identical, it is not yielded a second time. Either
    /// way the complete final result set is observed exactly once before the stream finishes.
    /// Calls after the first finish/cancel are ignored.
    func finish(with items: [FileItem]) {
        let didFinish: Bool = lock.withLock { state in
            guard state.phase == .active else { return false }
            state.phase = .finished
            state.onCancel = nil
            if state.lastEmitted != items {
                state.lastEmitted = items
                _ = continuation.yield(items)
            }
            return true
        }
        guard didFinish else { return }
        // `continuation.finish()` synchronously invokes `onTermination(.finished)`. The phase is
        // already `.finished` and the lock is not held here, so the handler is a harmless no-op.
        continuation.finish()
    }

    /// Finishes the stream without emitting a snapshot (for example, when the query failed to
    /// start). Calls after the first finish/cancel are ignored.
    func finish() {
        let didFinish: Bool = lock.withLock { state in
            guard state.phase == .active else { return false }
            state.phase = .finished
            state.onCancel = nil
            return true
        }
        guard didFinish else { return }
        continuation.finish()
    }

    /// Cancels the stream programmatically. No further snapshots are emitted. The cancellation
    /// handler is reserved for consumer-driven termination and is not invoked here.
    func cancel() {
        let didCancel: Bool = lock.withLock { state in
            guard state.phase == .active else { return false }
            state.phase = .cancelled
            state.onCancel = nil
            return true
        }
        guard didCancel else { return }
        continuation.finish()
    }

    // MARK: Test / Diagnostic State

    var isActive: Bool {
        lock.withLock { $0.phase == .active }
    }

    var isFinished: Bool {
        lock.withLock { $0.phase == .finished }
    }

    var isCancelled: Bool {
        lock.withLock { $0.phase == .cancelled }
    }

    // MARK: Termination

    private func handleTermination(_ reason: AsyncStream<[FileItem]>.Continuation.Termination) {
        let callback: (@Sendable () -> Void)? = lock.withLock { state in
            switch reason {
            case .cancelled:
                // The consumer went away (task cancellation or stream deallocation): stop
                // emission immediately and let the owner tear down the query.
                guard state.phase == .active else { return nil }
                state.phase = .cancelled
                let handler = state.onCancel
                state.onCancel = nil
                return handler
            case .finished:
                // Delivered when this coordinator finishes the continuation. The phase has
                // already been updated and the owner is finishing/stopping the query itself.
                return nil
            @unknown default:
                return nil
            }
        }
        callback?()
    }
}

// MARK: - Query Source Abstraction

/// A started Spotlight query. Production wraps `NSMetadataQuery`; tests inject a fake.
///
/// `snapshot(limit:)` and `stop()` are invoked on the query's delivery thread (the main thread
/// for `NSMetadataQuery`).
protocol SpotlightQueryHandle: AnyObject, Sendable {
    /// Synchronously reads the current results. The snapshot must be taken while the query is
    /// still alive (before `stop()` clears it) and must not be deferred asynchronously.
    func snapshot(limit: Int) -> [FileItem]

    /// Stops the underlying query and detaches its observers. Idempotent.
    func stop()
}

/// Creates and starts a query source. Production uses `SystemSpotlightQueryEnvironment`; tests
/// inject a deterministic fake.
protocol SpotlightQueryEnvironment: AnyObject, Sendable {
    /// Starts a query, returning its handle. `onProgress` and `onFinish` are delivered on the
    /// main thread and only after this method returns. Returns `nil` if the query failed to
    /// start.
    func start(
        query: String,
        scope: FileURI?,
        onProgress: @escaping @Sendable () -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) -> (any SpotlightQueryHandle)?
}

// MARK: - Query Engine

/// Coordinates a single Spotlight query's lifecycle: snapshot reads, emission order, and
/// teardown. This is the logic the real `NSMetadataQuery` runner and the tests both drive.
///
/// The engine takes ownership of the query handle and guarantees:
/// - progress snapshots are read and yielded synchronously in notification order;
/// - the finish handler reads the final snapshot **while the query is still alive**, yields it
///   and finishes the stream **before** stopping the query, so final results can never be lost;
/// - duplicate finish notifications and progress arriving after finish are ignored;
/// - cancellation stops the query immediately and releases the handle exactly once.
///
/// Methods are expected to run on the query's delivery thread (the main thread for
/// `NSMetadataQuery`); the engine is lock-protected so cancellation from another thread is safe.
final class SpotlightQueryEngine: @unchecked Sendable {
    private enum Phase {
        case idle
        case running
        case finished
        case cancelled
    }

    private struct State {
        var phase: Phase = .idle
        var handle: (any SpotlightQueryHandle)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let coordinator: SpotlightResultCoordinator
    private let environment: any SpotlightQueryEnvironment
    private let query: String
    private let scope: FileURI?
    private let limit: Int
    private let scheduleCancellation: @Sendable (@escaping @Sendable () -> Void) -> Void

    init(
        coordinator: SpotlightResultCoordinator,
        environment: any SpotlightQueryEnvironment,
        query: String,
        scope: FileURI?,
        limit: Int,
        scheduleCancellation: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { work in
            DispatchQueue.main.async { work() }
        }
    ) {
        self.coordinator = coordinator
        self.environment = environment
        self.query = query
        self.scope = scope
        self.limit = limit
        self.scheduleCancellation = scheduleCancellation
        coordinator.setCancellationHandler { [weak self] in
            guard let self else { return }
            self.scheduleCancellation { [weak self] in
                self?.handleCancel()
            }
        }
    }

    deinit {
        let handle: (any SpotlightQueryHandle)? = lock.withLock { state in
            let current = state.handle
            state.handle = nil
            return current
        }
        handle?.stop()
    }

    /// Starts the query. Returns `false` when the query failed to start or the session was
    /// cancelled before it could start.
    @discardableResult
    func start() -> Bool {
        let canStart: Bool = lock.withLock { state in
            guard state.phase == .idle else { return false }
            state.phase = .running
            return true
        }
        guard canStart else {
            // The consumer already cancelled before the query started.
            coordinator.cancel()
            return false
        }

        // The callbacks keep the engine alive while the environment holds them: the query
        // handle/observers own the callbacks, the callbacks own the engine, and the engine owns
        // the coordinator. Teardown (`handle.stop()` + releasing the handle) breaks the chain.
        guard let handle = environment.start(
            query: query,
            scope: scope,
            onProgress: { [self] in self.handleProgress() },
            onFinish: { [self] in self.handleFinish() }
        ) else {
            let claimed: Bool = lock.withLock { state in
                guard state.phase == .running else { return false }
                state.phase = .finished
                return true
            }
            if claimed {
                coordinator.finish()
            }
            return false
        }

        let stillRunning: Bool = lock.withLock { state in
            guard state.phase == .running else { return false }
            state.handle = handle
            return true
        }
        if !stillRunning {
            // Cancelled while the environment was creating the query: tear down the fresh query
            // and make sure the stream ends.
            handle.stop()
            coordinator.cancel()
            return false
        }
        return true
    }

    /// Consumer cancellation. Safe to call from any thread; the engine's state machine makes it
    /// a no-op once the query has finished.
    func handleCancel() {
        let handle: (any SpotlightQueryHandle)? = lock.withLock { state in
            switch state.phase {
            case .idle:
                state.phase = .cancelled
                return nil
            case .running:
                state.phase = .cancelled
                let current = state.handle
                state.handle = nil
                return current
            case .finished, .cancelled:
                return nil
            }
        }
        coordinator.cancel()
        handle?.stop()
    }

    /// Progress notification handler. Must run on the query's delivery thread.
    func handleProgress() {
        let handle: (any SpotlightQueryHandle)? = lock.withLock { state in
            guard state.phase == .running else { return nil }
            return state.handle
        }
        guard let handle else { return }
        // Read the snapshot synchronously in notification order before yielding.
        let snapshot = handle.snapshot(limit: limit)
        coordinator.emitProgress(snapshot)
    }

    /// Finish notification handler. Must run on the query's delivery thread.
    ///
    /// The sequence is intentionally synchronous: snapshot the live query, yield the final
    /// snapshot and finish the stream, and only then stop the query. Nothing is dispatched
    /// asynchronously to read state that teardown may already have cleared.
    func handleFinish() {
        let claim: (claimed: Bool, handle: (any SpotlightQueryHandle)?) = lock.withLock { state in
            guard state.phase == .running else { return (false, nil) }
            state.phase = .finished
            let current = state.handle
            state.handle = nil
            return (true, current)
        }
        guard claim.claimed else { return }

        guard let handle = claim.handle else {
            // Defensive: finish arrived while the handle was not available. Complete the stream
            // so consumers never hang.
            coordinator.finish()
            return
        }

        // 1. Read the final results while the query is still alive.
        let finalSnapshot = handle.snapshot(limit: limit)
        // 2. Yield the final snapshot exactly once and finish the stream before teardown.
        coordinator.finish(with: finalSnapshot)
        // 3. Only now stop the query and detach its observers.
        handle.stop()
    }
}

// MARK: - System Environment (NSMetadataQuery)

/// Production `SpotlightQueryEnvironment` backed by `NSMetadataQuery`.
final class SystemSpotlightQueryEnvironment: SpotlightQueryEnvironment, @unchecked Sendable {
    func start(
        query: String,
        scope: FileURI?,
        onProgress: @escaping @Sendable () -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) -> (any SpotlightQueryHandle)? {
        // NSMetadataQuery and NotificationCenter main-queue observers must be set up on main.
        guard Thread.isMainThread else { return nil }

        let mdQuery = NSMetadataQuery()
        if let scopeURL = scope?.localFileURL {
            mdQuery.searchScopes = [scopeURL]
        } else {
            mdQuery.searchScopes = [NSMetadataQueryIndexedLocalComputerScope]
        }

        // Match display name or filesystem filename case- and diacritic-insensitively.
        mdQuery.predicate = NSPredicate(
            format: "(%K CONTAINS[cd] %@) OR (%K CONTAINS[cd] %@)",
            NSMetadataItemDisplayNameKey, query,
            NSMetadataItemFSNameKey, query
        )
        mdQuery.sortDescriptors = [
            NSSortDescriptor(key: NSMetadataItemFSContentChangeDateKey, ascending: false)
        ]

        let handle = SystemSpotlightQueryHandle(query: mdQuery)
        let nc = NotificationCenter.default
        // Both notifications are delivered on the main queue. The finish observer invokes the
        // engine synchronously (not via an async block), so the final snapshot is read and
        // yielded before `handle.stop()` tears the query down.
        let updateObs = nc.addObserver(
            forName: .NSMetadataQueryGatheringProgress,
            object: mdQuery,
            queue: .main
        ) { _ in
            onProgress()
        }
        let finishObs = nc.addObserver(
            forName: .NSMetadataQueryDidFinishGathering,
            object: mdQuery,
            queue: .main
        ) { _ in
            onFinish()
        }
        handle.setObservers([updateObs, finishObs])

        guard mdQuery.start() else {
            handle.stop()
            return nil
        }
        return handle
    }
}

/// `NSMetadataQuery` handle. State is touched on the main thread; `stop()` called from another
/// thread marshals teardown to the main queue.
final class SystemSpotlightQueryHandle: SpotlightQueryHandle, @unchecked Sendable {
    private let query: NSMetadataQuery
    private var observers: [NSObjectProtocol] = []
    private var stopped = false

    init(query: NSMetadataQuery) {
        self.query = query
    }

    func setObservers(_ observers: [NSObjectProtocol]) {
        self.observers = observers
    }

    func snapshot(limit: Int) -> [FileItem] {
        guard !stopped else { return [] }
        query.disableUpdates()
        defer { query.enableUpdates() }

        let count = min(query.resultCount, max(1, limit))
        var items: [FileItem] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            if let mdItem = query.result(at: index) as? NSMetadataItem,
               let path = mdItem.value(forAttribute: NSMetadataItemPathKey) as? String {
                let url = URL(fileURLWithPath: path)
                if let fileItem = LocalFileProvider.buildFileItem(from: url) {
                    items.append(fileItem)
                }
            }
        }
        return items
    }

    func stop() {
        if Thread.isMainThread {
            stopOnMain()
        } else {
            DispatchQueue.main.async { [self] in
                self.stopOnMain()
            }
        }
    }

    private func stopOnMain() {
        guard !stopped else { return }
        stopped = true
        let tokens = observers
        observers = []
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
        query.stop()
    }
}

// MARK: - Spotlight Search Runner

enum SpotlightSearchRunner {
    static func search(query rawQuery: String, scope: FileURI?, limit: Int) -> AsyncStream<[FileItem]> {
        makeStream(
            query: rawQuery,
            scope: scope,
            limit: limit,
            environment: SystemSpotlightQueryEnvironment()
        )
    }

    /// Testable entry point: builds the coordinator/engine pipeline around an injected query
    /// environment. `NSMetadataQuery` needs the main runloop, so the query is started on the
    /// main thread; when already on the main thread it starts synchronously.
    static func makeStream(
        query rawQuery: String,
        scope: FileURI?,
        limit: Int,
        environment: any SpotlightQueryEnvironment
    ) -> AsyncStream<[FileItem]> {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return AsyncStream { $0.finish() }
        }

        let coordinator = SpotlightResultCoordinator()
        let engine = SpotlightQueryEngine(
            coordinator: coordinator,
            environment: environment,
            query: trimmed,
            scope: scope,
            limit: max(1, limit)
        )
        if Thread.isMainThread {
            _ = engine.start()
        } else {
            DispatchQueue.main.async {
                _ = engine.start()
            }
        }
        return coordinator.stream
    }
}

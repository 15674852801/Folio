import FolioCore
import Foundation
import Observation

// MARK: - Transfer Job Models

/// High-level operation type executed by `TransferQueueEngine`.
public enum TransferKind: String, Codable, Sendable, CaseIterable, Hashable {
    case copy
    case move
    case extract
    case compress
    case upload
    case download

    public var localizedTitle: String {
        switch self {
        case .copy: return "复制"
        case .move: return "移动"
        case .extract: return "解压"
        case .compress: return "压缩"
        case .upload: return "上传"
        case .download: return "下载"
        }
    }

    public var symbolName: String {
        switch self {
        case .copy: return "doc.on.doc"
        case .move: return "arrow.right.doc.on.clipboard"
        case .extract: return "archivebox"
        case .compress: return "doc.zipper"
        case .upload: return "arrow.up.circle"
        case .download: return "arrow.down.circle"
        }
    }
}

/// Lifecycle state of an individual transfer job.
public enum TransferJobStatus: Sendable, Hashable {
    case queued
    case preparing
    case running
    case paused
    case waitingForConflict
    case completed
    case failed(String)
    case cancelled

    public var isActive: Bool {
        switch self {
        case .queued, .preparing, .running, .paused, .waitingForConflict:
            return true
        case .completed, .failed, .cancelled:
            return false
        }
    }

    public var isTerminal: Bool { !isActive }

    public var isPaused: Bool {
        if case .paused = self { return true }
        return false
    }

    public var localizedLabel: String {
        switch self {
        case .queued: return "排队中"
        case .preparing: return "准备中"
        case .running: return "传输中"
        case .paused: return "已暂停"
        case .waitingForConflict: return "等待冲突处理"
        case .completed: return "已完成"
        case .failed(let msg): return "失败：\(msg)"
        case .cancelled: return "已取消"
        }
    }
}

/// Immutable UI-facing snapshot of a single transfer job.
public struct TransferJobSnapshot: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let kind: TransferKind
    public let title: String
    public let sourceURIs: [FileURI]
    public let destinationDirectory: FileURI
    public let status: TransferJobStatus
    public let totalBytes: Int64
    public let completedBytes: Int64
    public let totalItems: Int
    public let completedItems: Int
    public let currentItemName: String?
    public let bytesPerSecond: Double
    public let estimatedSecondsRemaining: TimeInterval?
    public let speedSamples: [Double]
    public let createdAt: Date
    public let startedAt: Date?
    public let finishedAt: Date?
    public let errorMessage: String?
    public let resultingDestinations: [FileURI]
    /// Whether the job can be suspended and resumed, computed once off the main thread when the
    /// job is admitted (`TransferQueueActor`) and stored from then on. Rendering a snapshot (or
    /// reading `isPausable`) never touches the disk or inspects a ZIP archive.
    ///
    /// Defaults by kind when not supplied: stream-based `copy` / `move` / `upload` / `download`
    /// are pausable; `compress` and `extract` default to non-pausable until the actor evaluates
    /// the archive (native unencrypted ZIP extraction is pausable).
    public let isPausable: Bool

    public init(
        id: UUID,
        kind: TransferKind,
        title: String,
        sourceURIs: [FileURI],
        destinationDirectory: FileURI,
        status: TransferJobStatus,
        totalBytes: Int64,
        completedBytes: Int64,
        totalItems: Int,
        completedItems: Int,
        currentItemName: String?,
        bytesPerSecond: Double,
        estimatedSecondsRemaining: TimeInterval?,
        speedSamples: [Double],
        createdAt: Date,
        startedAt: Date?,
        finishedAt: Date?,
        errorMessage: String?,
        resultingDestinations: [FileURI],
        isPausable: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.sourceURIs = sourceURIs
        self.destinationDirectory = destinationDirectory
        self.status = status
        self.totalBytes = totalBytes
        self.completedBytes = completedBytes
        self.totalItems = totalItems
        self.completedItems = completedItems
        self.currentItemName = currentItemName
        self.bytesPerSecond = bytesPerSecond
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
        self.speedSamples = speedSamples
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.errorMessage = errorMessage
        self.resultingDestinations = resultingDestinations
        self.isPausable = isPausable ?? Self.defaultPausability(for: kind)
    }

    /// Kind-based default used when a snapshot is constructed without an explicit evaluation
    /// (e.g. tests, previews, or before the actor background evaluation has run).
    static func defaultPausability(for kind: TransferKind) -> Bool {
        switch kind {
        case .copy, .move, .upload, .download:
            return true
        case .compress, .extract:
            return false
        }
    }

    /// Progress normalized strictly within `0.0...1.0`.
    public var progress: Double {
        if case .completed = status { return 1.0 }
        if totalBytes > 0 {
            return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
        }
        if totalItems > 0 {
            return min(1.0, max(0.0, Double(completedItems) / Double(totalItems)))
        }
        return 0.0
    }

    public var formattedSpeed: String {
        guard bytesPerSecond >= 1 else { return "—" }
        let formatted = ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file)
        return "\(formatted)/s"
    }

    public var formattedETA: String {
        guard let eta = estimatedSecondsRemaining, eta.isFinite, eta >= 0 else { return "—" }
        if eta < 1 { return "即将完成" }
        let totalSecs = Int(eta.rounded())
        let hours = totalSecs / 3600
        let mins = (totalSecs % 3600) / 60
        let secs = totalSecs % 60
        if hours > 0 {
            return "剩余 \(hours) 小时 \(mins) 分"
        } else if mins > 0 {
            return "剩余 \(mins) 分 \(secs) 秒"
        } else {
            return "剩余 \(secs) 秒"
        }
    }

    public var formattedByteProgress: String {
        let done = ByteCountFormatter.string(fromByteCount: completedBytes, countStyle: .file)
        guard totalBytes > 0 else { return done }
        let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "\(done) / \(total)"
    }
}

/// Immutable snapshot of the entire transfer queue state published to `@MainActor`.
public struct TransferQueueSnapshot: Sendable, Hashable {
    public let activeJobs: [TransferJobSnapshot]
    public let historyJobs: [TransferJobSnapshot]
    public let overallProgress: Double
    public let totalBytesPerSecond: Double

    public var activeCount: Int { activeJobs.count }
    public var hasRunningJobs: Bool {
        activeJobs.contains { $0.status == .running || $0.status == .preparing }
    }

    public static let empty = TransferQueueSnapshot(
        activeJobs: [],
        historyJobs: [],
        overallProgress: 0,
        totalBytesPerSecond: 0
    )

    public init(
        activeJobs: [TransferJobSnapshot],
        historyJobs: [TransferJobSnapshot],
        overallProgress: Double,
        totalBytesPerSecond: Double
    ) {
        self.activeJobs = activeJobs
        self.historyJobs = historyJobs
        self.overallProgress = overallProgress
        self.totalBytesPerSecond = totalBytesPerSecond
    }
}

// MARK: - Internal Pause Gate & Speed Tracker

actor TransferPauseGate {
    private var paused = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var cancelledIDs: Set<UUID> = []

    var isPaused: Bool { paused }

    func pause() {
        paused = true
    }

    func resume() {
        paused = false
        let current = waiters
        waiters.removeAll()
        for (_, cont) in current {
            cont.resume(returning: ())
        }
    }

    func cancelAll() {
        paused = false
        let current = waiters
        waiters.removeAll()
        for (_, cont) in current {
            cont.resume(throwing: CancellationError())
        }
    }

    func waitIfPaused() async throws {
        try Task.checkCancellation()
        guard paused else { return }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelledIDs.remove(waiterID) != nil || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !paused {
                    continuation.resume(returning: ())
                    return
                }
                waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let cont = waiters.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        } else {
            if cancelledIDs.count > 128 {
                cancelledIDs.removeAll()
            }
            cancelledIDs.insert(id)
        }
    }
}

struct TransferSpeedTracker: Sendable {
    private var windowSamples: [(time: TimeInterval, bytes: Int64)] = []
    private var smoothedSpeed: Double = 0
    private var lastSparklineTime: TimeInterval = 0
    private(set) var speedHistory: [Double] = []
    private let startTime: TimeInterval

    init(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.startTime = now
        self.windowSamples = [(now, 0)]
    }

    mutating func record(
        completedBytes: Int64,
        totalBytes: Int64,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (bytesPerSecond: Double, eta: TimeInterval?) {
        windowSamples.append((now, completedBytes))

        let cutoff = now - 2.0
        while windowSamples.count > 2, windowSamples[1].time < cutoff {
            windowSamples.removeFirst()
        }

        let instantSpeed: Double
        if let oldest = windowSamples.first {
            let dt = now - oldest.time
            let db = max(0, completedBytes - oldest.bytes)
            if dt >= 0.04 {
                instantSpeed = Double(db) / dt
            } else {
                let totalElapsed = max(0.001, now - startTime)
                instantSpeed = Double(completedBytes) / totalElapsed
            }
        } else {
            instantSpeed = 0
        }

        if smoothedSpeed == 0 {
            smoothedSpeed = instantSpeed
        } else {
            smoothedSpeed = 0.35 * instantSpeed + 0.65 * smoothedSpeed
        }

        if now - lastSparklineTime >= 0.25 || speedHistory.isEmpty {
            lastSparklineTime = now
            speedHistory.append(smoothedSpeed)
            if speedHistory.count > 30 {
                speedHistory.removeFirst(speedHistory.count - 30)
            }
        }

        let eta: TimeInterval?
        if totalBytes > 0 {
            if completedBytes >= totalBytes {
                eta = 0
            } else if smoothedSpeed > 1.0 {
                eta = Double(totalBytes - completedBytes) / smoothedSpeed
            } else {
                eta = nil
            }
        } else {
            eta = nil
        }

        return (smoothedSpeed, eta)
    }

    mutating func resetWindowOnResume(
        completedBytes: Int64,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        windowSamples = [(now, completedBytes)]
        smoothedSpeed = 0
    }
}

// MARK: - Core Transfer Queue Actor

/// Concurrency-safe Swift 6 actor managing queued/concurrent cross-VFS transfer jobs.
public actor TransferQueueActor {
    private struct JobState {
        let id: UUID
        let kind: TransferKind
        let title: String
        let sourceURIs: [FileURI]
        let destinationDirectory: FileURI
        let recordUndo: Bool
        let consumeCutboard: Bool
        let createdAt: Date
        let pauseGate: TransferPauseGate
        let archiveControl: ArchiveOperationControl
        /// Stored pausability, evaluated once in the actor's background when the job is admitted.
        var isPausable: Bool

        var status: TransferJobStatus = .queued
        var totalBytes: Int64 = 0
        var completedBytes: Int64 = 0
        var totalItems: Int = 0
        var completedItems: Int = 0
        var currentItemName: String?
        var bytesPerSecond: Double = 0
        var estimatedSecondsRemaining: TimeInterval?
        var speedTracker: TransferSpeedTracker
        var startedAt: Date?
        var finishedAt: Date?
        var errorMessage: String?
        var resultingDestinations: [FileURI] = []
        var task: Task<Void, Never>?

        func makeSnapshot() -> TransferJobSnapshot {
            TransferJobSnapshot(
                id: id,
                kind: kind,
                title: title,
                sourceURIs: sourceURIs,
                destinationDirectory: destinationDirectory,
                status: status,
                totalBytes: totalBytes,
                completedBytes: completedBytes,
                totalItems: totalItems,
                completedItems: completedItems,
                currentItemName: currentItemName,
                bytesPerSecond: bytesPerSecond,
                estimatedSecondsRemaining: estimatedSecondsRemaining,
                speedSamples: speedTracker.speedHistory,
                createdAt: createdAt,
                startedAt: startedAt,
                finishedAt: finishedAt,
                errorMessage: errorMessage,
                resultingDestinations: resultingDestinations,
                isPausable: isPausable
            )
        }
    }

    private struct JobExecutionResult: Sendable {
        let resultingDestinations: [FileURI]
        let movedPairs: [RenamePair]
        let removedEmptyDirectories: [FileURI]
    }

    /// Internal carrier for partial progress of a move (or copy/extract) that failed or was
    /// cancelled mid-way. `startJob` still commits `movedPairs` as undo records and consumes their
    /// cutboard entries before terminating the job in a failed/cancelled state.
    private struct PartialTransferError: Error {
        let underlying: Error
        let movedPairs: [RenamePair]
        let resultingDestinations: [FileURI]
        let removedEmptyDirectories: [FileURI]
    }

    private let router: VFSRouter
    private let conflictResolver: ConflictResolver
    private let maxConcurrentJobs: Int
    private let maxHistoryCount: Int
    private let chunkSize: Int
    private let onSnapshot: @Sendable (TransferQueueSnapshot) async -> Void
    /// Called with the pairs that were actually moved, the cutboard URIs to consume (moved item
    /// URIs, removed empty source directories and their ancestor roots), the source empty
    /// directories that were removed by a merge-move, `recordUndo`, and `consumeCutboard`.
    private let onMoveCompleted: @Sendable ([RenamePair], [FileURI], [FileURI], Bool, Bool) async -> Void
    /// Injected ZIP pausability evaluator. Production uses the native `ArchiveUtility` check; tests
    /// inject a counting / deterministic async closure (which may suspend on a non-blocking gate to
    /// exercise the admission window). Called at most once per admitted job, off-main.
    private let pausabilityEvaluator: @Sendable (String) async -> Bool

    private var activeOrder: [UUID] = []
    private var jobs: [UUID: JobState] = [:]
    private var runningJobIDs: Set<UUID> = []
    private var history: [TransferJobSnapshot] = []
    private var completionWaiters: [UUID: [CheckedContinuation<TransferJobSnapshot?, Never>]] = [:]
    private var lastPublishTime: TimeInterval = 0
    /// Actor-level admission gate for R3-15: when set, `enqueue` rejects (returns `nil`) without
    /// creating a job or publishing a snapshot.
    private var enqueuesSuspendedForRelaunch = false
    /// Ids of `enqueue` calls currently in flight inside this actor (after passing the initial
    /// suspension check and before the job is registered, including the pausability evaluation /
    /// policy handoff awaits). `trySuspendEnqueuesIfIdle()` treats a non-empty set as busy because
    /// the actor is reentrant across those awaits, and `waitForJob(id)` must wait (not return nil)
    /// while the job's id is still being admitted (R4-07).
    private var admittingJobIDs: Set<UUID> = []

    public init(
        router: VFSRouter = .shared,
        conflictResolver: ConflictResolver,
        maxConcurrentJobs: Int = 3,
        maxHistoryCount: Int = 50,
        chunkSize: Int = 256 * 1024,
        onSnapshot: @escaping @Sendable (TransferQueueSnapshot) async -> Void,
        onMoveCompleted: @escaping @Sendable ([RenamePair], [FileURI], [FileURI], Bool, Bool) async -> Void = { _, _, _, _, _ in },
        pausabilityEvaluator: @escaping @Sendable (String) async -> Bool = { ArchiveUtility.isZIPExtractionPausable(atPath: $0) }
    ) {
        self.router = router
        self.conflictResolver = conflictResolver
        self.maxConcurrentJobs = max(1, maxConcurrentJobs)
        self.maxHistoryCount = max(1, maxHistoryCount)
        self.chunkSize = max(4 * 1024, chunkSize)
        self.onSnapshot = onSnapshot
        self.onMoveCompleted = onMoveCompleted
        self.pausabilityEvaluator = pausabilityEvaluator
    }

    // MARK: - Queue Control

    /// Admits a job unless the actor-level relaunch gate is suspended. Returns `nil` (and creates
    /// no job / publishes no snapshot) when rejected.
    public func enqueue(
        id: UUID = UUID(),
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        title: String? = nil,
        conflictPolicy: ConflictResolution? = nil,
        recordUndo: Bool = true,
        consumeCutboard: Bool = true
    ) async -> UUID? {
        guard !enqueuesSuspendedForRelaunch else { return nil }

        // Mark this specific admission in flight before any await so:
        //  - a concurrent `trySuspendEnqueuesIfIdle()` cannot report the actor idle while the job
        //    is still being prepared, and
        //  - `waitForJob(id)` knows to wait for this admission instead of returning nil (R4-07).
        // Removed on every exit path (accepted, rejected, policy rollback) via `defer`.
        admittingJobIDs.insert(id)
        defer { admittingJobIDs.remove(id) }

        let resolvedTitle = title ?? Self.defaultTitle(kind: kind, sources: sources, destination: destinationDirectory)
        // R3-22: compute pausability once, off the main actor and with disk I/O off the actor.
        // Copy/move/upload/download and compress use their kind defaults without touching disk.
        let isPausable = await Self.resolvePausability(
            kind: kind,
            sources: sources,
            evaluator: pausabilityEvaluator
        )
        // The actor is reentrant across the evaluation await: a relaunch suspension may have been
        // installed while the archive header was being inspected. Never admit a job after that.
        guard !enqueuesSuspendedForRelaunch else {
            rejectAdmission(id: id)
            return nil
        }

        let state = JobState(
            id: id,
            kind: kind,
            title: resolvedTitle,
            sourceURIs: sources,
            destinationDirectory: destinationDirectory,
            recordUndo: recordUndo,
            consumeCutboard: consumeCutboard,
            createdAt: Date(),
            pauseGate: TransferPauseGate(),
            archiveControl: ArchiveOperationControl(),
            isPausable: isPausable,
            totalItems: sources.count,
            speedTracker: TransferSpeedTracker()
        )

        // Register the job before any further await so a concurrent `trySuspendEnqueuesIfIdle`
        // (actor reentrancy) observes it as busy instead of reporting the queue idle.
        jobs[id] = state
        activeOrder.append(id)

        if let policy = conflictPolicy {
            await conflictResolver.setPolicy(policy, forJob: id)
            if enqueuesSuspendedForRelaunch {
                // Compatibility suspend landed while awaiting the policy handoff: roll back.
                jobs.removeValue(forKey: id)
                activeOrder.removeAll { $0 == id }
                await conflictResolver.clearPolicy(forJob: id)
                rejectAdmission(id: id)
                return nil
            }
        }

        await publishSnapshot(force: true)
        scheduleNextJobs()
        return id
    }

    /// Resolves a job's stored pausability without touching the main actor.
    ///
    /// Only local `.extract` jobs need disk inspection (`ArchiveUtility.isZIPExtractionPausable`
    /// reads the ZIP central directory); it runs once in a detached utility task so the actor and
    /// the main thread stay responsive. All other kinds resolve from their kind default.
    private static func resolvePausability(
        kind: TransferKind,
        sources: [FileURI],
        evaluator: @escaping @Sendable (String) async -> Bool
    ) async -> Bool {
        switch kind {
        case .copy, .move, .upload, .download:
            return true
        case .compress:
            return false
        case .extract:
            guard let first = sources.first,
                  let hostPath = first.archiveHostPath ?? first.localFileURL?.path else {
                return false
            }
            return await Task.detached(priority: .utility) {
                await evaluator(hostPath)
            }.value
        }
    }

    /// Rejects an in-flight admission and immediately wakes every `waitForJob` continuation that
    /// registered while the job was still being admitted, returning `nil` so no caller hangs.
    private func rejectAdmission(id: UUID) {
        guard let waiters = completionWaiters.removeValue(forKey: id) else { return }
        for waiter in waiters {
            waiter.resume(returning: nil)
        }
    }

    // MARK: - Relaunch Admission Gate (R3-15)

    /// Atomically suspends actor-level enqueue admissions if this actor has no queued, preparing,
    /// running, paused or conflict-waiting jobs and no active conflict prompt.
    ///
    /// Called by `TransferQueueEngine.trySuspendNewEnqueuesForRelaunchIfIdle()` after the engine
    /// already set its main-side suspension flag. Returns `true` when the actor-level gate is now
    /// set; returns `false` (leaving the actor gate unchanged) when the queue is not idle.
    public func trySuspendEnqueuesIfIdle() async -> Bool {
        // Idle requires: no in-flight admission (evaluation / policy handoff) and no
        // queued/preparing/running/paused/conflict-waiting job tracked by this actor.
        guard admittingJobIDs.isEmpty, activeOrder.isEmpty, jobs.isEmpty, runningJobIDs.isEmpty else {
            return false
        }
        // Conflict prompts live on the MainActor resolver; a prompt whose job is not (or no longer)
        // tracked by the actor must still block the final exit gate. The actor is reentrant across
        // this await, so re-check idleness afterwards before setting the gate.
        let hasActiveConflictPrompt = await MainActor.run { [conflictResolver] in
            conflictResolver.activePrompt != nil
        }
        guard !hasActiveConflictPrompt else { return false }
        guard admittingJobIDs.isEmpty, activeOrder.isEmpty, jobs.isEmpty, runningJobIDs.isEmpty else {
            return false
        }
        enqueuesSuspendedForRelaunch = true
        return true
    }

    /// Compatibility: unconditionally suspend actor-level enqueue admissions. Prefer the atomic
    /// `trySuspendEnqueuesIfIdle()` from the update gate.
    public func suspendEnqueuesForRelaunch() {
        enqueuesSuspendedForRelaunch = true
    }

    /// Clears the actor-level admission gate (used when an install aborts before termination).
    public func resumeEnqueuesForRelaunch() {
        enqueuesSuspendedForRelaunch = false
    }

    /// `true` while actor-level enqueue admissions are suspended for a relaunch.
    public var isEnqueuesSuspendedForRelaunch: Bool {
        enqueuesSuspendedForRelaunch
    }

    public func pause(jobID: UUID) async {
        guard let current = jobs[jobID] else { return }
        // Subprocess-backed jobs cannot be suspended; never lie with a `.paused` status for them.
        guard current.isPausable else { return }
        guard current.status == .running || current.status == .preparing || current.status == .queued else { return }
        current.archiveControl.pause()
        await current.pauseGate.pause()
        guard var job = jobs[jobID] else { return }
        job.status = .paused
        job.bytesPerSecond = 0
        job.estimatedSecondsRemaining = nil
        jobs[jobID] = job
        await publishSnapshot(force: true)
    }

    public func resume(jobID: UUID) async {
        guard var job = jobs[jobID], job.status == .paused else { return }
        guard job.isPausable else { return }
        job.archiveControl.resume()
        job.speedTracker.resetWindowOnResume(completedBytes: job.completedBytes)
        if runningJobIDs.contains(jobID) {
            job.status = .running
        } else {
            job.status = .queued
        }
        jobs[jobID] = job
        await job.pauseGate.resume()
        await publishSnapshot(force: true)
        scheduleNextJobs()
    }

    public func cancel(jobID: UUID) async {
        guard let job = jobs[jobID] else { return }
        job.archiveControl.cancel()
        await job.pauseGate.cancelAll()
        await conflictResolver.cancelAll(forJob: jobID)

        if let task = job.task {
            task.cancel()
        } else {
            // Job was still queued (never started); transition directly to cancelled.
            await finishJob(
                id: jobID,
                status: .cancelled,
                errorMessage: nil,
                resultingDestinations: []
            )
        }
    }

    public func cancelAll() async {
        let ids = activeOrder
        for id in ids {
            await cancel(jobID: id)
        }
    }

    public func clearHistory() async {
        history.removeAll()
        await publishSnapshot(force: true)
    }

    public func removeFromHistory(jobID: UUID) async {
        history.removeAll { $0.id == jobID }
        await publishSnapshot(force: true)
    }

    public func currentSnapshot() -> TransferQueueSnapshot {
        buildSnapshot()
    }

    /// Number of in-flight admissions (test/diagnostic hook; R4-07).
    internal var admittingJobCountForTesting: Int { admittingJobIDs.count }

    /// Number of registered `waitForJob` continuations (test/diagnostic hook; R4-07).
    internal var completionWaiterCountForTesting: Int {
        completionWaiters.values.reduce(0) { $0 + $1.count }
    }

    /// Suspends until `jobID` reaches a terminal state (`.completed`, `.failed`, or `.cancelled`) and returns its final snapshot.
    public func waitForJob(_ jobID: UUID) async -> TransferJobSnapshot? {
        if let completed = history.first(where: { $0.id == jobID }) {
            return completed
        }
        // R4-07: a job whose `enqueue` is still in flight (background pausability evaluation or
        // conflict-policy handoff) is already "admitted" — wait for it instead of reporting an
        // unknown job. Rejected admissions wake these waiters with `nil` in `rejectAdmission`.
        guard jobs[jobID] != nil || admittingJobIDs.contains(jobID) else { return nil }
        return await withCheckedContinuation { continuation in
            if let completed = history.first(where: { $0.id == jobID }) {
                continuation.resume(returning: completed)
                return
            }
            if jobs[jobID] == nil && !admittingJobIDs.contains(jobID) {
                continuation.resume(returning: nil)
                return
            }
            completionWaiters[jobID, default: []].append(continuation)
        }
    }

    // MARK: - Scheduling

    private func scheduleNextJobs() {
        while runningJobIDs.count < maxConcurrentJobs {
            guard let nextID = activeOrder.first(where: { id in
                guard let job = jobs[id] else { return false }
                return job.status == .queued && !runningJobIDs.contains(id)
            }) else {
                break
            }
            startJob(id: nextID)
        }
    }

    private func startJob(id: UUID) {
        guard var job = jobs[id] else { return }
        runningJobIDs.insert(id)
        job.status = .preparing
        job.startedAt = Date()
        job.speedTracker = TransferSpeedTracker()

        let kind = job.kind
        let sources = job.sourceURIs
        let destDir = job.destinationDirectory
        let pauseGate = job.pauseGate
        let archiveControl = job.archiveControl
        let recordUndo = job.recordUndo
        let consumeCutboard = job.consumeCutboard

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.publishSnapshot(force: true)

            do {
                let result = try await self.executeJob(
                    jobID: id,
                    kind: kind,
                    sources: sources,
                    destinationDirectory: destDir,
                    pauseGate: pauseGate,
                    archiveControl: archiveControl
                )

                if kind == .move, !result.movedPairs.isEmpty || !result.removedEmptyDirectories.isEmpty {
                    let cutURIs = Self.consumedCutURIs(
                        sources: sources,
                        movedPairs: result.movedPairs,
                        removedEmptyDirectories: result.removedEmptyDirectories
                    )
                    await self.onMoveCompleted(
                        result.movedPairs,
                        cutURIs,
                        result.removedEmptyDirectories,
                        recordUndo,
                        consumeCutboard
                    )
                }

                await self.finishJob(
                    id: id,
                    status: .completed,
                    errorMessage: nil,
                    resultingDestinations: result.resultingDestinations
                )
            } catch let partial as PartialTransferError {
                // Items that actually moved before the failure/cancellation must still be recorded
                // for undo and have their cutboard entries consumed before the job terminates.
                if kind == .move, !partial.movedPairs.isEmpty || !partial.removedEmptyDirectories.isEmpty {
                    let cutURIs = Self.consumedCutURIs(
                        sources: sources,
                        movedPairs: partial.movedPairs,
                        removedEmptyDirectories: partial.removedEmptyDirectories
                    )
                    await self.onMoveCompleted(
                        partial.movedPairs,
                        cutURIs,
                        partial.removedEmptyDirectories,
                        recordUndo,
                        consumeCutboard
                    )
                }
                let underlying = partial.underlying
                if Self.isCancellationError(underlying) {
                    await self.finishJob(
                        id: id,
                        status: .cancelled,
                        errorMessage: nil,
                        resultingDestinations: partial.resultingDestinations
                    )
                } else {
                    await self.finishJob(
                        id: id,
                        status: .failed(underlying.localizedDescription),
                        errorMessage: underlying.localizedDescription,
                        resultingDestinations: partial.resultingDestinations
                    )
                }
            } catch is CancellationError {
                await self.finishJob(
                    id: id,
                    status: .cancelled,
                    errorMessage: nil,
                    resultingDestinations: []
                )
            } catch TransferError.cancelled {
                await self.finishJob(
                    id: id,
                    status: .cancelled,
                    errorMessage: nil,
                    resultingDestinations: []
                )
            } catch VFSError.cancelled {
                await self.finishJob(
                    id: id,
                    status: .cancelled,
                    errorMessage: nil,
                    resultingDestinations: []
                )
            } catch {
                await self.finishJob(
                    id: id,
                    status: .failed(error.localizedDescription),
                    errorMessage: error.localizedDescription,
                    resultingDestinations: []
                )
            }
        }

        job.task = task
        jobs[id] = job
    }

    private func finishJob(
        id: UUID,
        status: TransferJobStatus,
        errorMessage: String?,
        resultingDestinations: [FileURI]
    ) async {
        runningJobIDs.remove(id)
        await conflictResolver.clearPolicy(forJob: id)

        guard var job = jobs.removeValue(forKey: id) else {
            scheduleNextJobs()
            return
        }
        activeOrder.removeAll { $0 == id }

        job.status = status
        job.finishedAt = Date()
        job.errorMessage = errorMessage
        job.resultingDestinations = resultingDestinations
        job.bytesPerSecond = 0
        job.estimatedSecondsRemaining = status == .completed ? 0 : nil
        if case .completed = status {
            if job.totalBytes > 0 {
                job.completedBytes = job.totalBytes
            }
            if job.totalItems > 0 {
                job.completedItems = job.totalItems
            }
        }

        let finalSnapshot = job.makeSnapshot()
        history.insert(finalSnapshot, at: 0)
        if history.count > maxHistoryCount {
            history.removeLast(history.count - maxHistoryCount)
        }

        await publishSnapshot(force: true)

        if let waiters = completionWaiters.removeValue(forKey: id) {
            for waiter in waiters {
                waiter.resume(returning: finalSnapshot)
            }
        }

        scheduleNextJobs()
    }

    // MARK: - Progress Updates

    private func setJobTotals(jobID: UUID, totalBytes: Int64, totalItems: Int) async {
        guard var job = jobs[jobID] else { return }
        job.totalBytes = totalBytes
        job.totalItems = max(1, totalItems)
        if job.status == .preparing {
            job.status = .running
        }
        jobs[jobID] = job
        await publishSnapshot(force: true)
    }

    private func setJobStatus(jobID: UUID, status: TransferJobStatus, currentItemName: String? = nil) async {
        guard var job = jobs[jobID] else { return }
        if job.status == .paused && status == .running {
            // Respect active pause state until explicit resume.
        } else {
            job.status = status
        }
        if let name = currentItemName {
            job.currentItemName = name
        }
        if status == .waitingForConflict {
            job.bytesPerSecond = 0
            job.estimatedSecondsRemaining = nil
        }
        jobs[jobID] = job
        await publishSnapshot(force: true)
    }

    private func addProgress(
        jobID: UUID,
        bytesDelta: Int64 = 0,
        itemsDelta: Int = 0,
        currentItemName: String? = nil,
        forcePublish: Bool = false
    ) async {
        guard var job = jobs[jobID] else { return }
        job.completedBytes += bytesDelta
        job.completedItems += itemsDelta
        if let name = currentItemName {
            job.currentItemName = name
        }
        if bytesDelta > 0 {
            let (speed, eta) = job.speedTracker.record(
                completedBytes: job.completedBytes,
                totalBytes: job.totalBytes
            )
            job.bytesPerSecond = speed
            job.estimatedSecondsRemaining = eta
        }
        jobs[jobID] = job
        await publishSnapshot(force: forcePublish)
    }

    /// Applies absolute extraction progress reported from the archive extraction thread.
    /// Deliberately never touches `status`, so progress arriving while a job is `.paused` cannot
    /// clobber the paused state back to `.running`.
    private func updateArchiveProgress(jobID: UUID, progress: ArchiveOperationProgress) async {
        guard var job = jobs[jobID] else { return }
        if progress.totalEntries > 0 {
            job.totalItems = progress.totalEntries
        }
        job.completedItems = progress.completedEntries
        if progress.totalBytes > 0 {
            job.totalBytes = progress.totalBytes
        }
        job.completedBytes = progress.completedBytes
        if let entryName = progress.currentEntryName, !entryName.isEmpty {
            job.currentItemName = entryName
        }
        jobs[jobID] = job
        await publishSnapshot(force: true)
    }

    private func publishSnapshot(force: Bool) async {
        let now = ProcessInfo.processInfo.systemUptime
        if !force && (now - lastPublishTime) < 0.05 {
            return
        }
        lastPublishTime = now
        let snapshot = buildSnapshot()
        await onSnapshot(snapshot)
    }

    private func buildSnapshot() -> TransferQueueSnapshot {
        let activeSnapshots = activeOrder.compactMap { jobs[$0]?.makeSnapshot() }
        let totalSpeed = activeSnapshots.reduce(0.0) { $0 + $1.bytesPerSecond }

        let overallProgress: Double
        if activeSnapshots.isEmpty {
            overallProgress = 0
        } else {
            let sumBytesTotal = activeSnapshots.reduce(Int64(0)) { $0 + $1.totalBytes }
            let sumBytesDone = activeSnapshots.reduce(Int64(0)) { $0 + $1.completedBytes }
            if sumBytesTotal > 0 {
                overallProgress = min(1.0, max(0.0, Double(sumBytesDone) / Double(sumBytesTotal)))
            } else {
                let avg = activeSnapshots.reduce(0.0) { $0 + $1.progress } / Double(activeSnapshots.count)
                overallProgress = min(1.0, max(0.0, avg))
            }
        }

        return TransferQueueSnapshot(
            activeJobs: activeSnapshots,
            historyJobs: history,
            overallProgress: overallProgress,
            totalBytesPerSecond: totalSpeed
        )
    }

    // MARK: - Non-Isolated Job Execution Pipeline

    private nonisolated func executeJob(
        jobID: UUID,
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        pauseGate: TransferPauseGate,
        archiveControl: ArchiveOperationControl
    ) async throws -> JobExecutionResult {
        guard !sources.isEmpty else {
            return JobExecutionResult(resultingDestinations: [], movedPairs: [], removedEmptyDirectories: [])
        }

        switch kind {
        case .compress:
            await setJobTotals(jobID: jobID, totalBytes: 0, totalItems: sources.count)
            try await pauseGate.waitIfPaused()
            try Task.checkCancellation()
            await setJobStatus(jobID: jobID, status: .running, currentItemName: destinationDirectory.lastPathComponent)
            // `ArchiveUtility.compress` picks a collision-free destination (and stages atomically);
            // report the actual final URI rather than the requested one.
            let actualDestination = try await ArchiveUtility.compress(
                uris: sources,
                to: destinationDirectory,
                control: archiveControl
            )
            await addProgress(jobID: jobID, itemsDelta: sources.count, forcePublish: true)
            return JobExecutionResult(
                resultingDestinations: [actualDestination],
                movedPairs: [],
                removedEmptyDirectories: []
            )

        case .extract:
            return try await executeExtractJob(
                jobID: jobID,
                sources: sources,
                destinationDirectory: destinationDirectory,
                pauseGate: pauseGate,
                archiveControl: archiveControl
            )

        case .copy, .move, .upload, .download:
            return try await executeCopyOrMoveJob(
                jobID: jobID,
                kind: kind,
                sources: sources,
                destinationDirectory: destinationDirectory,
                pauseGate: pauseGate
            )
        }
    }

    private nonisolated func executeExtractJob(
        jobID: UUID,
        sources: [FileURI],
        destinationDirectory: FileURI,
        pauseGate: TransferPauseGate,
        archiveControl: ArchiveOperationControl
    ) async throws -> JobExecutionResult {
        var destinations: [FileURI] = []
        await setJobTotals(jobID: jobID, totalBytes: 0, totalItems: sources.count)

        for source in sources {
            try await pauseGate.waitIfPaused()
            try Task.checkCancellation()

            // Single entry inside an archive URI -> stream via VFSRouter with conflict handling.
            if source.isArchive, let inner = source.archiveInnerPath, !inner.isEmpty {
                let res = try await executeCopyOrMoveJob(
                    jobID: jobID,
                    kind: .copy,
                    sources: [source],
                    destinationDirectory: destinationDirectory,
                    pauseGate: pauseGate
                )
                destinations.append(contentsOf: res.resultingDestinations)
            } else {
                // Whole archive extraction to local directory.
                await setJobStatus(jobID: jobID, status: .running, currentItemName: source.lastPathComponent)
                // The archive utility chooses a unique destination and commits atomically; append
                // the actual resulting URI. Progress callbacks hop back onto this actor so the
                // transfer popover (and pause/cancel observers) can see live entry progress.
                let actualDestination = try await ArchiveUtility.extract(
                    archiveURI: source,
                    to: destinationDirectory,
                    control: archiveControl,
                    onProgress: { [weak self] progress in
                        _ = Task {
                            await self?.updateArchiveProgress(jobID: jobID, progress: progress)
                        }
                    }
                )
                destinations.append(actualDestination)
                await addProgress(jobID: jobID, itemsDelta: 1, forcePublish: true)
            }
        }
        return JobExecutionResult(resultingDestinations: destinations, movedPairs: [], removedEmptyDirectories: [])
    }

    private nonisolated func executeCopyOrMoveJob(
        jobID: UUID,
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        pauseGate: TransferPauseGate
    ) async throws -> JobExecutionResult {
        let isMove = (kind == .move)

        // R4-06: reject destructive moves involving real SFTP before probing, copying, deleting or
        // recording any undo entry. SFTP can neither atomically no-clobber commit nor accept the
        // exclusive write-back an undo would require; non-destructive copy remains supported.
        if isMove {
            for source in sources {
                try SafeMovePolicy.ensureSafeMove(from: source, to: destinationDirectory)
            }
        }

        // 1. Probe every source up front (three-state) and reject self/descendant destinations
        //    BEFORE creating anything, so a rejected copy/move A -> A/sub never even creates the
        //    destination folder inside A. A failed probe aborts; only `.notFound` means missing.
        var probedSources: [(uri: FileURI, meta: FileItem)] = []
        probedSources.reserveCapacity(sources.count)
        for source in sources {
            try Task.checkCancellation()
            guard let meta = try await router.probeItem(at: source) else {
                throw TransferError.sourceNotFound(source)
            }
            let initialTarget = destinationDirectory.appendingPathComponent(
                source.lastPathComponent,
                isDirectory: meta.isPhysicalDirectory
            )
            // Reject only destinations whose parent directory is the source folder itself or a
            // descendant of it (copy/move A into A, or A into A/sub). Duplicating/copying a folder
            // into its own parent (initialTarget == source) IS allowed: the copy branch below
            // turns it into a Finder-style keep-both sibling.
            if meta.isPhysicalDirectory,
               Self.isSameOrDescendant(candidate: destinationDirectory, ofFolder: source) {
                throw TransferError.cannotMoveIntoSelf(source: source, destination: initialTarget)
            }
            probedSources.append((source, meta))
        }

        // 2. Ensure the destination directory exists. A failed probe aborts the job instead of
        //    being mistaken for "missing" (which could attempt to create over an existing item),
        //    and an existing non-directory target is refused instead of overwritten.
        if let destinationItem = try await router.probeItem(at: destinationDirectory) {
            guard destinationItem.isPhysicalDirectory else {
                throw VFSError.notADirectory(destinationDirectory)
            }
        } else {
            try await router.createDirectory(at: destinationDirectory)
        }

        // 3. Pre-scan totals (fast-pathing same-volume moves so huge folders move in O(1)).
        var totalBytes: Int64 = 0
        var totalItems: Int = 0
        for (source, meta) in probedSources {
            try Task.checkCancellation()
            let proposedTarget = destinationDirectory.appendingPathComponent(
                source.lastPathComponent,
                isDirectory: meta.isPhysicalDirectory
            )

            if isMove && router.isSameVolume(source: source, destination: proposedTarget) {
                totalItems += 1
                totalBytes += meta.size ?? 0
            } else {
                let stats = try await scanSizeAndCount(uri: source, knownMeta: meta)
                totalBytes += stats.bytes
                totalItems += stats.items
            }
        }

        await setJobTotals(jobID: jobID, totalBytes: totalBytes, totalItems: totalItems)

        var resultingDestinations: [FileURI] = []
        var movedPairs: [RenamePair] = []
        var removedEmptyDirectories: [FileURI] = []

        for (source, meta) in probedSources {
            do {
                try await pauseGate.waitIfPaused()
                try Task.checkCancellation()

                let initialTarget = destinationDirectory.appendingPathComponent(
                    source.lastPathComponent,
                    isDirectory: meta.isPhysicalDirectory
                )

                let outcome = try await transferSingleRoot(
                    jobID: jobID,
                    source: source,
                    sourceMeta: meta,
                    initialTarget: initialTarget,
                    isMove: isMove,
                    pauseGate: pauseGate
                )

                if let finalDest = outcome.finalDestination {
                    resultingDestinations.append(finalDest)
                }
                movedPairs.append(contentsOf: outcome.movedPairs)
                removedEmptyDirectories.append(contentsOf: outcome.removedEmptyDirectories)
            } catch {
                // Preserve everything that was already moved by earlier roots so the job can still
                // be undone / cutboard-consumed even though it terminates as failed or cancelled.
                throw Self.partialError(
                    error,
                    pairs: movedPairs,
                    removedEmptyDirectories: removedEmptyDirectories,
                    destinations: resultingDestinations
                )
            }
        }

        return JobExecutionResult(
            resultingDestinations: resultingDestinations,
            movedPairs: movedPairs,
            removedEmptyDirectories: removedEmptyDirectories
        )
    }

    private struct ItemTransferOutcome {
        /// Destination the item (or merged folder) landed at; `nil` when the item was skipped.
        let finalDestination: FileURI?
        /// Pairs that must be recorded as undo entries / consumed on the cutboard. For folders this
        /// is either one whole-directory pair (only when the source folder was actually removed)
        /// or the pairs of the children that actually moved.
        let movedPairs: [RenamePair]
        /// True when the item was skipped, or a folder kept part (or all) of its source tree.
        let skipped: Bool
        /// Source directories removed by a merge-move that produced no file pair for the folder
        /// itself (R2-18). Undo recreates them; redo removes them again.
        let removedEmptyDirectories: [FileURI]

        init(
            finalDestination: FileURI?,
            movedPairs: [RenamePair],
            skipped: Bool,
            removedEmptyDirectories: [FileURI] = []
        ) {
            self.finalDestination = finalDestination
            self.movedPairs = movedPairs
            self.skipped = skipped
            self.removedEmptyDirectories = removedEmptyDirectories
        }
    }

    private nonisolated func transferSingleRoot(
        jobID: UUID,
        source: FileURI,
        sourceMeta: FileItem,
        initialTarget: FileURI,
        isMove: Bool,
        pauseGate: TransferPauseGate
    ) async throws -> ItemTransferOutcome {
        try await pauseGate.waitIfPaused()
        try Task.checkCancellation()

        await setJobStatus(jobID: jobID, status: .running, currentItemName: sourceMeta.name)

        // Special case: source == target.
        if source == initialTarget {
            if isMove {
                // Moving an item onto itself (e.g. cut + paste in the same folder) is a no-op.
                await addProgress(jobID: jobID, bytesDelta: sourceMeta.size ?? 0, itemsDelta: 1, forcePublish: true)
                return ItemTransferOutcome(finalDestination: initialTarget, movedPairs: [], skipped: false)
            } else {
                // Copying onto self (e.g. Cmd+C / Cmd+V in same folder or Duplicate) -> Finder-style
                // Keep Both. The generated target is a sibling, so a folder copy never recurses
                // into itself.
                let uniqueDest = try await uniqueKeepBothURI(for: initialTarget, sourceMeta: sourceMeta)
                return try await performConcreteTransfer(
                    jobID: jobID,
                    source: source,
                    sourceMeta: sourceMeta,
                    target: uniqueDest,
                    isMove: false,
                    replaceExisting: false,
                    pauseGate: pauseGate
                )
            }
        }

        // Destination collision check with a throwing three-state probe: a failed query aborts the
        // item before any write stream is opened and can never overwrite an existing target.
        var resolvedTarget = initialTarget
        var replaceExisting = false
        if let destMeta = try await router.probeItem(at: initialTarget) {
            let isFolderConflict = sourceMeta.isPhysicalDirectory && destMeta.isPhysicalDirectory

            let prompt = ConflictPrompt(
                jobID: jobID,
                sourceURI: source,
                destinationURI: initialTarget,
                sourceItem: sourceMeta,
                destinationItem: destMeta,
                isFolderConflict: isFolderConflict
            )

            await setJobStatus(jobID: jobID, status: .waitingForConflict, currentItemName: sourceMeta.name)
            let decision = try await conflictResolver.requestResolution(for: prompt)
            await setJobStatus(jobID: jobID, status: .running, currentItemName: sourceMeta.name)

            switch decision.resolution {
            case .skip:
                let skippedStats = try? await scanSizeAndCount(uri: source, knownMeta: sourceMeta)
                await addProgress(
                    jobID: jobID,
                    bytesDelta: skippedStats?.bytes ?? (sourceMeta.size ?? 0),
                    itemsDelta: skippedStats?.items ?? 1,
                    forcePublish: true
                )
                return ItemTransferOutcome(finalDestination: nil, movedPairs: [], skipped: true)

            case .keepBoth:
                resolvedTarget = try await uniqueKeepBothURI(for: initialTarget, sourceMeta: sourceMeta)

            case .replace:
                // Never delete the old target here: `performConcreteTransfer` stages the complete
                // new content at a sibling temp target and only swaps it in once verified.
                replaceExisting = true

            case .mergeFolder:
                if isFolderConflict {
                    return try await mergeFolder(
                        jobID: jobID,
                        sourceDir: source,
                        destDir: initialTarget,
                        isMove: isMove,
                        pauseGate: pauseGate
                    )
                } else {
                    // Fallback when mergeFolder is applied to non-folder items: same safe replace
                    // path as `.replace` (stage + verified swap; never delete-first).
                    replaceExisting = true
                }
            }
        }

        return try await performConcreteTransfer(
            jobID: jobID,
            source: source,
            sourceMeta: sourceMeta,
            target: resolvedTarget,
            isMove: isMove,
            replaceExisting: replaceExisting,
            pauseGate: pauseGate
        )
    }

    private nonisolated func performConcreteTransfer(
        jobID: UUID,
        source: FileURI,
        sourceMeta: FileItem,
        target: FileURI,
        isMove: Bool,
        replaceExisting: Bool,
        pauseGate: TransferPauseGate
    ) async throws -> ItemTransferOutcome {
        // R3-14 / R3-13: a symbolic link whose target is unknown must never be byte-copied (or
        // moved) as if it were a regular file. Reject before ANY fast path, staging or commit so
        // the source stays intact and nothing is written at the destination.
        if sourceMeta.isSymbolicLink && (sourceMeta.symlinkTarget ?? "").isEmpty {
            throw VFSError.unsupportedOperation(
                "符号链接缺少目标信息，已拒绝操作「\(source.displayPath)」以免退化为字节复制而破坏链接"
            )
        }
        try await checkPauseAndCancel(pauseGate)

        // O(1) atomic same-volume move fast path for moves (local, or same remote connection).
        // - Non-replace: an exclusive move (`RENAME_EXCL` locally, probe + exclusive rename remotely)
        //   so a racing destination is never overwritten (R2-02).
        // - Replace: local uses the backup-swap rename; a remote same-connection replace is staged
        //   and verified before the swap (below).
        if isMove && router.isSameVolume(source: source, destination: target) {
            if replaceExisting {
                if source.isLocal && target.isLocal {
                    try await backupSwapSameVolumeMove(source: source, target: target, pauseGate: pauseGate)
                    await addProgress(
                        jobID: jobID,
                        bytesDelta: sourceMeta.size ?? 0,
                        itemsDelta: 1,
                        currentItemName: sourceMeta.name,
                        forcePublish: true
                    )
                    return ItemTransferOutcome(
                        finalDestination: target,
                        movedPairs: [RenamePair(from: source, to: target)],
                        skipped: false
                    )
                }
                // Remote same-connection replace: fall through to the staged replace flow.
            } else {
                try await exclusiveMoveOrConflict(from: source, to: target)
                await addProgress(
                    jobID: jobID,
                    bytesDelta: sourceMeta.size ?? 0,
                    itemsDelta: 1,
                    currentItemName: sourceMeta.name,
                    forcePublish: true
                )
                return ItemTransferOutcome(
                    finalDestination: target,
                    movedPairs: [RenamePair(from: source, to: target)],
                    skipped: false
                )
            }
        }

        // Everything else — including local→local copies (R3-12, so pause/cancel is honoured before
        // the commit) — stages a complete verified copy at a sibling of the final target and commits
        // it exclusively. Replace-mode staging keeps the legacy `.folio-transfer-tmp-<token>` hidden
        // sibling; non-replace staging uses `"<targetName>.folio-transfer-tmp-<token>"` so
        // diagnostics/tests matching the target name still identify the staged writer (R2-02).
        let staged: FileURI
        if replaceExisting {
            staged = Self.hiddenSiblingURI(for: target, prefix: "tmp", isDirectory: sourceMeta.isPhysicalDirectory)
        } else {
            staged = Self.exclusiveStagingURI(
                for: target,
                isDirectory: sourceMeta.isPhysicalDirectory || target.isS3DirectoryPrefix
            )
        }

        // Ownership tracks exactly what this task created at the staging root so failure cleanup
        // never deletes a competing object that merely shares the staging path (R3-04).
        let ownership = StagingOwnership(uri: staged)
        let manifest: CopiedTreeManifest
        do {
            manifest = try await stageCopy(
                jobID: jobID,
                source: source,
                sourceMeta: sourceMeta,
                staged: staged,
                ownership: ownership,
                pauseGate: pauseGate
            )
            // A pause/cancel that arrived during the last (possibly uninterrupted) copy step must
            // take effect BEFORE the commit: staging is discarded and target/source stay intact.
            try await checkPauseAndCancel(pauseGate)
            try await verifyStagedItem(at: staged, sourceMeta: sourceMeta)
        } catch {
            // Clean up only staging that this task actually created (identity verified). A competing
            // object at the staging path is preserved (R3-04).
            await ownership.cleanup(router: router)
            throw error
        }

        let report: SourceCleanupReport?
        do {
            report = try await commitStagedReplacement(
                staged: staged,
                target: target,
                sourceToDelete: isMove ? source : nil,
                allowReplace: replaceExisting,
                sourceManifest: manifest,
                ownership: ownership,
                pauseGate: pauseGate
            )
        } catch {
            // If the commit failed before the exclusive move, the staging sibling still exists and
            // is removed here only if ownership still verifies it as ours. Once committed, `staged`
            // was renamed to `target`, so ownership cleanup can never delete the committed target or
            // touch the source.
            await ownership.cleanup(router: router)
            throw error
        }

        await addProgress(jobID: jobID, itemsDelta: 1, currentItemName: sourceMeta.name, forcePublish: true)

        guard isMove else {
            return ItemTransferOutcome(finalDestination: target, movedPairs: [], skipped: false)
        }
        return try Self.outcomeForCommittedMove(
            source: source,
            target: target,
            manifest: manifest,
            report: report
        )
    }

    /// Merges `sourceDir` into the existing `destDir`. Every actually moved child (or, for a
    /// merged child folder, its inner moved pairs) is collected for undo/cutboard accounting; the
    /// root `(sourceDir -> destDir)` pair is never recorded because `destDir` pre-existed.
    /// Source folders that were actually removed with `rmdir` semantics are reported separately as
    /// `removedEmptyDirectories` so undo recreates them and redo removes them again (R2-18).
    private nonisolated func mergeFolder(
        jobID: UUID,
        sourceDir: FileURI,
        destDir: FileURI,
        isMove: Bool,
        pauseGate: TransferPauseGate
    ) async throws -> ItemTransferOutcome {
        let children = try await router.listAllItems(at: sourceDir, options: ListOptions(includeHidden: true))
        var accumulatedPairs: [RenamePair] = []
        var accumulatedRemovedDirectories: [FileURI] = []
        var anySkipped = false
        var sourceFolderRemoved = false

        do {
            for child in children {
                try await checkPauseAndCancel(pauseGate)
                let childTarget = destDir.appendingPathComponent(child.name, isDirectory: child.isPhysicalDirectory)
                let outcome = try await transferSingleRoot(
                    jobID: jobID,
                    source: child.uri,
                    sourceMeta: child,
                    initialTarget: childTarget,
                    isMove: isMove,
                    pauseGate: pauseGate
                )
                accumulatedPairs.append(contentsOf: outcome.movedPairs)
                accumulatedRemovedDirectories.append(contentsOf: outcome.removedEmptyDirectories)
                if outcome.skipped { anySkipped = true }
            }
        } catch {
            throw Self.partialError(
                error,
                pairs: accumulatedPairs,
                removedEmptyDirectories: accumulatedRemovedDirectories
            )
        }

        if isMove && !anySkipped {
            // Same safe verification as a whole-folder move: throwing listing + `rmdir`; never a
            // recursive delete and never treat an enumeration error as "empty".
            do {
                try await checkPauseAndCancel(pauseGate)
                let remaining = try await router.listAllItems(at: sourceDir, options: ListOptions(includeHidden: true))
                if remaining.isEmpty {
                    do {
                        try await router.removeEmptyDirectory(at: sourceDir)
                        sourceFolderRemoved = true
                        accumulatedRemovedDirectories.append(sourceDir)
                    } catch let error as VFSError {
                        // R3-02: a backend without atomic empty-directory removal (WebDAV) must
                        // keep the now-empty source folder and report partial completion instead of
                        // falling back to an unconditional delete or failing the merge.
                        if case .unsupportedOperation = error {
                            // Keep the source folder; `sourceFolderRemoved` stays false so the
                            // merge is reported as skipped (partial completion).
                        } else {
                            // A child that appeared between the listing and `rmdir` keeps the folder
                            // alive; only a genuine failure (cannot confirm empty) fails the job.
                            let after: [FileItem]? = try? await router.listAllItems(
                                at: sourceDir,
                                options: ListOptions(includeHidden: true)
                            )
                            if let after, !after.isEmpty {
                                // New child appeared: keep the source folder; child pairs stay valid.
                            } else {
                                throw error
                            }
                        }
                    } catch {
                        // A child that appeared between the listing and `rmdir` keeps the folder
                        // alive; only a genuine failure (cannot confirm empty) fails the job.
                        let after: [FileItem]? = try? await router.listAllItems(
                            at: sourceDir,
                            options: ListOptions(includeHidden: true)
                        )
                        if let after, !after.isEmpty {
                            // New child appeared: keep the source folder; child pairs stay valid.
                        } else {
                            throw error
                        }
                    }
                }
            } catch {
                throw Self.partialError(
                    error,
                    pairs: accumulatedPairs,
                    removedEmptyDirectories: accumulatedRemovedDirectories
                )
            }
        }

        await addProgress(jobID: jobID, itemsDelta: 1, currentItemName: sourceDir.lastPathComponent, forcePublish: true)
        // A merge whose source folder had to remain (skipped children, new child, non-empty check)
        // is reported as `skipped` so an enclosing folder move keeps the parent tree intact.
        let skipped = anySkipped || (isMove && !sourceFolderRemoved)
        return ItemTransferOutcome(
            finalDestination: destDir,
            movedPairs: accumulatedPairs,
            skipped: skipped,
            removedEmptyDirectories: accumulatedRemovedDirectories
        )
    }

    /// Stages a complete copy of `source` at `staged` (a task-owned sibling of the final target) and
    /// returns the exact manifest of copied members (with per-member source identity, R3-01) for
    /// safe source cleanup.
    ///
    /// - Directories are ALWAYS created exclusively (local and cross-provider) so a case-folded
    ///   collision aborts instead of merging (R3-07).
    /// - Symlinks: a link without target information is refused (R3-14, never byte-copied); a local
    ///   pair is copied as a link, and a cross-provider target must advertise `.symlinks` or the
    ///   transfer is refused before anything is committed or removed from the source (R2-13).
    /// - Local→local: small files are copied through `router.copy`; large files are streamed in
    ///   chunks (≥ 1 MiB) so pause/cancel are honoured. Local attributes are applied strictly.
    /// - Cross-provider: files are always streamed with dual length validation (R2-04).
    /// - Only the staging ROOT marks `ownership`; nested members live inside the owned tree.
    /// `source` is never modified here, so any failure or cancellation leaves both the original
    /// target and the source intact while the caller removes `staged`.
    private nonisolated func stageCopy(
        jobID: UUID,
        source: FileURI,
        sourceMeta: FileItem,
        staged: FileURI,
        ownership: StagingOwnership,
        pauseGate: TransferPauseGate
    ) async throws -> CopiedTreeManifest {
        try await checkPauseAndCancel(pauseGate)

        let isLocalPair = source.isLocal && staged.isLocal
        // Ownership is only recorded for the staging root; nested members are cleaned up as part of
        // the owned root tree.
        let rootOwnership: StagingOwnership? = ownership.uri == staged ? ownership : nil
        // Capture the source identity BEFORE copying this member so a later external edit/replacement
        // is detected by `SourceTreeCleaner` (R3-01).
        let sourceIdentity = CopiedMemberIdentity.capture(item: sourceMeta)

        // Symbolic links (R2-13 / R3-14): a link whose target is known must be recreated as a link,
        // never silently replaced by the target's content or byte-copied. A link whose target is
        // unknown/empty is refused before anything is created.
        if sourceMeta.isSymbolicLink {
            guard let linkTarget = sourceMeta.symlinkTarget, !linkTarget.isEmpty else {
                throw VFSError.unsupportedOperation(
                    "符号链接缺少可验证的目标信息，已拒绝复制/移动「\(source.displayPath)」以免退化为字节复制而破坏链接"
                )
            }
            if isLocalPair {
                try await router.copy(from: source, to: staged)
                if let rootOwnership {
                    rootOwnership.markCreated(identity: CopiedMemberIdentity.captureLocalForStaging(uri: staged))
                }
                try await checkPauseAndCancel(pauseGate)
                return CopiedTreeManifest.singleFile(identity: sourceIdentity)
            }
            guard router.capabilities(for: staged).contains(.symlinks) else {
                throw VFSError.unsupportedOperation(
                    "目标文件系统不支持重建符号链接，已拒绝复制/移动「\(source.displayPath)」以免破坏链接或丢失指向"
                )
            }
            try await router.createSymbolicLink(at: staged, target: linkTarget)
            try await markStagingRootOwnership(rootOwnership, staged: staged, isDirectory: false)
            return CopiedTreeManifest.singleFile(identity: sourceIdentity)
        }

        if sourceMeta.isPhysicalDirectory {
            // Exclusive creation at EVERY level (local and cross-provider): a case-folded collision
            // (`Foo`/`foo`, `A.txt`/`a.txt`, empty `Dir`/`dir`) must abort, never merge or truncate
            // (R3-07).
            try await router.createDirectoryExclusive(at: staged)
            // R5-05: a failed ownership marker aborts BEFORE any member is copied/uploaded.
            try await markStagingRootOwnership(rootOwnership, staged: staged, isDirectory: true)
            let children = try await router.listAllItems(at: source, options: ListOptions(includeHidden: true))
            var childManifests: [(name: String, manifest: CopiedTreeManifest)] = []
            childManifests.reserveCapacity(children.count)
            for child in children {
                try await checkPauseAndCancel(pauseGate)
                let childStaged = staged.appendingPathComponent(child.name, isDirectory: child.isPhysicalDirectory)
                let manifest = try await stageCopy(
                    jobID: jobID,
                    source: child.uri,
                    sourceMeta: child,
                    staged: childStaged,
                    ownership: ownership,
                    pauseGate: pauseGate
                )
                childManifests.append((child.name, manifest))
            }
            // Apply the directory's POSIX mode (including execute bits) and mtime once its children
            // are in place. Strict: a failure aborts before commit/source cleanup (R2-13).
            try LocalAttributePreserver.apply(from: sourceMeta, to: staged)
            // On APFS setting an older mtime also changes birthtime; refresh our own ownership
            // identity only when dev/ino/kind still match (R4-04).
            rootOwnership?.refreshLocalIdentityAfterMetadataApply()
            return CopiedTreeManifest.directory(children: childManifests, rootIdentity: sourceIdentity)
        }

        // Regular file.
        let streamingThreshold: Int64 = 1 << 20 // 1 MiB
        if isLocalPair, (sourceMeta.size ?? 0) < streamingThreshold {
            // Small local→local file: provider copy into the task-owned staging slot, then a
            // checkpoint because the provider copy itself is not interruptible.
            try await router.copy(from: source, to: staged)
            if let rootOwnership {
                rootOwnership.markCreated(identity: CopiedMemberIdentity.captureLocalForStaging(uri: staged))
            }
            try await checkPauseAndCancel(pauseGate)
            try LocalAttributePreserver.apply(from: sourceMeta, to: staged)
            rootOwnership?.refreshLocalIdentityAfterMetadataApply()
        } else {
            // Large local→local files and ALL cross-provider files are streamed in chunks so pause
            // and cancel are honoured between chunks, with dual length validation (R2-04).
            try await streamFile(
                jobID: jobID,
                source: source,
                sourceMeta: sourceMeta,
                target: staged,
                displayName: sourceMeta.name,
                ownership: rootOwnership,
                pauseGate: pauseGate
            )
        }
        return CopiedTreeManifest.singleFile(identity: sourceIdentity)
    }

    /// Marks the staging root as owned once this task successfully created it. Local roots are
    /// captured with `lstat`; remote directories get a unique in-tree ownership marker (R4-04);
    /// remote files/symlinks are probed so cleanup can verify the strong identity token (R3-04).
    private nonisolated func markStagingRootOwnership(
        _ rootOwnership: StagingOwnership?,
        staged: FileURI,
        isDirectory: Bool
    ) async throws {
        guard let rootOwnership else { return }
        if staged.isLocal {
            rootOwnership.markCreated(identity: CopiedMemberIdentity.captureLocalForStaging(uri: staged))
            return
        }
        if isDirectory {
            // R5-05: a remote staging directory is only proven ours by its in-tree ownership
            // marker. Creation failure throws immediately so zero member files are uploaded.
            try await rootOwnership.writeOwnershipMarker(router: router)
            return
        }
        if let stagedMeta = try? await router.probeItem(at: staged) {
            rootOwnership.markCreated(identity: CopiedMemberIdentity.capture(item: stagedMeta))
        }
    }

    /// Verifies that the staged temp target exists, matches the source kind, and (when both sizes
    /// are known) has the expected byte count before it may replace the old target.
    private nonisolated func verifyStagedItem(at staged: FileURI, sourceMeta: FileItem) async throws {
        if sourceMeta.isSymbolicLink, staged.isLocal, let stagedURL = staged.localFileURL {
            // A symlink (including a dangling one) has no meaningful byte size and LocalFileProvider's
            // metadata follows links, so verify the link itself with lstat.
            var linkStat = stat()
            guard Darwin.lstat(stagedURL.path, &linkStat) == 0, (linkStat.st_mode & S_IFMT) == S_IFLNK else {
                throw VFSError.ioError("暂存符号链接未找到：\(staged.displayPath)")
            }
            return
        }
        guard let stagedMeta = try await router.probeItem(at: staged) else {
            throw VFSError.ioError("暂存目标未找到：\(staged.displayPath)")
        }
        guard stagedMeta.isPhysicalDirectory == sourceMeta.isPhysicalDirectory else {
            throw VFSError.ioError("暂存目标类型与源不一致：\(staged.displayPath)")
        }
        if !sourceMeta.isPhysicalDirectory, !sourceMeta.isSymbolicLink,
           let expected = sourceMeta.size, let actual = stagedMeta.size, expected != actual {
            throw VFSError.ioError("暂存文件大小不一致：预期 \(expected) 字节，实际 \(actual) 字节")
        }
    }

    /// Exclusively moves the verified `staged` item into `target`, then cleans up the source (for
    /// moves) using the exact copy manifest.
    ///
    /// Order (R2-02 / R2-01 / R2-12):
    /// 1. pause/cancel checkpoint → probe target;
    /// 2. `allowReplace == false`: refuse when the target exists (never touch it). Otherwise move
    ///    the old target aside to a hidden backup;
    /// 3. pause/cancel checkpoint → exclusive move `staged → target` (failure restores the backup);
    /// 4. delete the backup. If that fails the NEW target is KEPT and an error is thrown (never
    ///    roll back a committed target);
    /// 5. pause/cancel checkpoint → for moves, `SourceTreeCleaner.cleanup` removes ONLY the copied
    ///    source members. The committed target is never removed regardless of the cleanup report.
    ///
    /// Returns the source cleanup report for moves, `nil` for copies.
    private nonisolated func commitStagedReplacement(
        staged: FileURI,
        target: FileURI,
        sourceToDelete: FileURI?,
        allowReplace: Bool,
        sourceManifest: CopiedTreeManifest,
        ownership: StagingOwnership,
        pauseGate: TransferPauseGate
    ) async throws -> SourceCleanupReport? {
        try await checkPauseAndCancel(pauseGate)

        // R4-04: never commit a staging root that has been replaced or can no longer be proven to
        // be the exact object this task created. For remote directories this verifies the in-tree
        // ownership marker; for local staging it verifies dev/ino/birthtime.
        guard await ownership.verifyOwnership(router: router) else {
            throw VFSError.ioError("暂存对象已不属于当前任务或已被替换，已拒绝提交：\(staged.displayPath)")
        }

        let oldItem = try await router.probeItem(at: target)
        var backup: FileURI?
        if let oldItem {
            if !allowReplace {
                throw TransferError.destinationAlreadyExists(target)
            }
            let backupURI = Self.hiddenSiblingURI(for: target, prefix: "bak", isDirectory: oldItem.isPhysicalDirectory)
            try await renameItem(from: target, to: backupURI)
            backup = backupURI
        }

        // A pause/cancel checkpoint right before the exclusive commit. A cancellation here restores
        // the old target (if it was moved aside) and leaves staging/source intact for the caller.
        do {
            try await checkPauseAndCancel(pauseGate)
        } catch {
            if let backup { try? await renameItem(from: backup, to: target) }
            throw error
        }

        do {
            // R5-06: committing our own staging sibling is an explicit internal operation, never
            // inferred from its filename.
            try await exclusiveMoveOrConflict(
                from: staged,
                to: target,
                internalStagingCommit: true
            )
        } catch {
            if let backup { try? await renameItem(from: backup, to: target) }
            throw error
        }

        // The exclusive move committed: `staged` no longer exists and `target` now holds the new
        // content. From this point on the new target is NEVER removed or rolled back.
        //
        // R4-04: the remote staging directory's in-tree ownership marker moved with the tree. It
        // must be removed from the committed target immediately so final content never contains
        // internal marker files. This is done only after the exclusive commit succeeded.
        if !(await ownership.finishCommit(router: router, target: target)) {
            throw VFSError.ioError("目标已提交但无法移除暂存归属标记，请检查目标目录：\(target.displayPath)")
        }

        var committedCancellation: Error?
        do {
            try await checkPauseAndCancel(pauseGate)
        } catch {
            committedCancellation = error
        }

        if let backup {
            do {
                try await deleteItem(at: backup)
            } catch {
                // Keep the new target. For a move the source has not been cleaned yet, so there is
                // no moved pair to record; the job surfaces the failure.
                throw PartialTransferError(
                    underlying: error,
                    movedPairs: [],
                    resultingDestinations: [target],
                    removedEmptyDirectories: []
                )
            }
        }

        guard let sourceToDelete else {
            if let committedCancellation { throw committedCancellation }
            return nil
        }

        if let committedCancellation {
            // Cancelled after the commit but before source cleanup: keep the committed target and
            // the source; never roll back.
            throw committedCancellation
        }
        do {
            try await checkPauseAndCancel(pauseGate)
        } catch {
            throw error
        }

        // Clean up ONLY the exact copied source members; the committed target is never removed.
        return await SourceTreeCleaner.cleanup(
            sourceRoot: sourceToDelete,
            manifest: sourceManifest,
            router: router
        )
    }

    /// Local same-volume move onto an existing target via atomic backup-swap renames. The source is
    /// never deleted before the swap succeeds; a failed rename restores the old target.
    ///
    /// Once `source` has been renamed onto `target` the move is committed: the new target is kept
    /// even if the old backup cannot be deleted (or cancellation arrives), never moved back.
    private nonisolated func backupSwapSameVolumeMove(
        source: FileURI,
        target: FileURI,
        pauseGate: TransferPauseGate
    ) async throws {
        try await checkPauseAndCancel(pauseGate)
        let oldItem = try await router.probeItem(at: target)
        let backup: FileURI? = oldItem.map { item in
            Self.hiddenSiblingURI(for: target, prefix: "bak", isDirectory: item.isPhysicalDirectory)
        }
        if let backup {
            try await renameItem(from: target, to: backup)
            do {
                try await checkPauseAndCancel(pauseGate)
            } catch {
                try? await renameItem(from: backup, to: target)
                throw error
            }
        }
        do {
            try await exclusiveMoveOrConflict(from: source, to: target)
        } catch {
            if let backup { try? await renameItem(from: backup, to: target) }
            throw error
        }

        // Committed: the source now lives at `target`; record the pair for undo even if the old
        // backup cannot be removed or cancellation arrives after the commit.
        let pair = RenamePair(from: source, to: target)
        var committedCancellation: Error?
        do {
            try await checkPauseAndCancel(pauseGate)
        } catch {
            committedCancellation = error
        }
        if let backup {
            do {
                try await deleteItem(at: backup)
            } catch {
                throw PartialTransferError(
                    underlying: error,
                    movedPairs: [pair],
                    resultingDestinations: [target],
                    removedEmptyDirectories: []
                )
            }
        }
        if let committedCancellation {
            throw PartialTransferError(
                underlying: committedCancellation,
                movedPairs: [pair],
                resultingDestinations: [target],
                removedEmptyDirectories: []
            )
        }
    }

    /// Streams one file between providers and verifies byte counts before committing.
    ///
    /// - Captures both `sourceMeta.size` and the reader's declared total and rejects a conflict
    ///   BEFORE any writer is opened (R2-04).
    /// - Reads and writes are both counted; a mismatch against either declared size aborts the
    ///   writer and throws (never commits).
    /// - Any error or cancellation closes the reader and calls `writer.abort()` (never
    ///   `writer.close()`); the partial target is never deleted here directly. A local stream
    ///   removes its own file on abort, and for remote targets a failed close may be a commit race
    ///   whose target belongs to a competitor (R3-04). Only `StagingOwnership` cleanup removes an
    ///   owned staging object; the source is never touched here.
    /// - Pause and cancellation are honoured before every chunk (R2-12).
    private nonisolated func streamFile(
        jobID: UUID,
        source: FileURI,
        sourceMeta: FileItem,
        target: FileURI,
        displayName: String,
        ownership: StagingOwnership?,
        pauseGate: TransferPauseGate
    ) async throws {
        let reader = try await router.openReadStream(at: source)
        let readerTotal = reader.totalBytes
        do {
            try CopyLengthValidator.validateDeclaredSizes(sourceSize: sourceMeta.size, readerTotal: readerTotal)
        } catch {
            try? await reader.close()
            throw error
        }
        let expectedSize = readerTotal ?? sourceMeta.size
        let writer: any FileWriteStream
        do {
            // `target` is always the task-owned staging path (never the final destination and never
            // the source), so an exclusive create here can only collide with leftover debris.
            writer = try await router.openWriteStream(at: target, expectedSize: expectedSize, exclusive: true)
        } catch {
            try? await reader.close()
            throw error
        }
        // A local exclusive stream created the staging file at open; record ownership immediately
        // so failure cleanup can verify it is still ours (R3-04).
        if target.isLocal {
            ownership?.markCreated(identity: CopiedMemberIdentity.captureLocalForStaging(uri: target))
        }

        var bytesRead: Int64 = 0
        var bytesWritten: Int64 = 0
        do {
            while true {
                try await checkPauseAndCancel(pauseGate)

                let chunk = try await reader.read(maxLength: chunkSize)
                if chunk.isEmpty { break }
                bytesRead += Int64(chunk.count)

                try await writer.write(chunk)
                bytesWritten += Int64(chunk.count)
                await addProgress(
                    jobID: jobID,
                    bytesDelta: Int64(chunk.count),
                    currentItemName: displayName,
                    forcePublish: false
                )
            }
            try await checkPauseAndCancel(pauseGate)

            if bytesRead != bytesWritten {
                throw VFSError.ioError("写入字节数与读取字节数不一致：读取 \(bytesRead)，写入 \(bytesWritten)")
            }
            try CopyLengthValidator.validate(
                actual: bytesWritten,
                sourceSize: sourceMeta.size,
                readerTotal: readerTotal
            )
            try await writer.close()
            try? await reader.close()
            if !target.isLocal {
                // A remote target only exists after a successful close. Record ownership with the
                // probed identity; if the probe fails we deliberately do NOT claim ownership so a
                // competing object at the staging path can never be deleted (R3-04).
                if let stagedItem = try? await router.probeItem(at: target) {
                    ownership?.markCreated(identity: CopiedMemberIdentity.capture(item: stagedItem))
                }
            }
        } catch {
            try? await reader.close()
            await writer.abort()
            // Never delete `target` here: local streams clean up their own file on abort, and for
            // remote providers a failed close may be a commit race whose target belongs to a
            // competitor (R3-04). `StagingOwnership` cleanup outside handles genuinely owned
            // staging; the source is never modified here.
            throw error
        }

        // Preserve POSIX permissions (especially execute bits) and modification date when the
        // destination is local. Strict: a failure aborts before commit/source cleanup (R2-13).
        try LocalAttributePreserver.apply(from: sourceMeta, to: target)
        // Metadata application can change birthtime on APFS; refresh only matching dev/ino/kind.
        ownership?.refreshLocalIdentityAfterMetadataApply()
    }

    // MARK: - Exclusive Staging / Commit Helpers (R2-01 / R2-02 / R2-12)

    /// Pause/cancel checkpoint used around synchronous copy steps, before commits and before
    /// source cleanup (R2-12).
    private nonisolated func checkPauseAndCancel(_ pauseGate: TransferPauseGate) async throws {
        try await pauseGate.waitIfPaused()
        try Task.checkCancellation()
    }

    /// Non-replace staging sibling name: `"<targetName>.folio-transfer-tmp-<token>"` keeps the
    /// target name as a prefix for diagnostics while clearly marking task-owned staging (R2-02).
    private nonisolated static func exclusiveStagingURI(for target: FileURI, isDirectory: Bool) -> FileURI {
        let parent = target.deletingLastPathComponent
        let token = String(UUID().uuidString.prefix(8))
        let name = "\(target.lastPathComponent).folio-transfer-tmp-\(token)"
        return parent.appendingPathComponent(name, isDirectory: isDirectory || target.isS3DirectoryPrefix)
    }

    /// Moves `source` to `target` exclusively and maps a racing destination to
    /// `TransferError.destinationAlreadyExists`. The competing target is never touched.
    private nonisolated func exclusiveMoveOrConflict(
        from source: FileURI,
        to target: FileURI,
        internalStagingCommit: Bool = false
    ) async throws {
        do {
            if internalStagingCommit {
                try await SafeMovePolicy.$isInternalStagingCommit.withValue(true) {
                    try await router.moveExclusive(from: source, to: target)
                }
            } else {
                try await router.moveExclusive(from: source, to: target)
            }
        } catch let partial as S3PrefixMovePartialError {
            // R3-11: an S3 prefix/object move that copied objects and then failed while deleting
            // source objects must be compensated as a whole. Restore deleted source objects from
            // their destination copies and remove the extra destination copies before surfacing the
            // failure, so neither the source nor the target is left half-moved.
            let compensationFailures = await S3PartialMoveCompensator.compensate(partial, router: router)
            if compensationFailures.isEmpty {
                throw partial
            }
            throw AtomicBatchRollbackError(
                originalDescription: partial.localizedDescription,
                rollbackFailures: compensationFailures
            )
        } catch {
            if let vfs = error as? VFSError, case .alreadyExists = vfs {
                throw TransferError.destinationAlreadyExists(target)
            }
            // A racing destination may surface as the provider's native "file exists" error; the
            // three-state probe disambiguates it from unrelated failures.
            let probed = try? await router.probeItem(at: target)
            if probed != nil {
                throw TransferError.destinationAlreadyExists(target)
            }
            throw error
        }
    }

    /// Maps a committed move's source-cleanup report to the item outcome / partial error (R2-01).
    ///
    /// The destination is already committed and is NEVER removed here:
    /// - `isComplete` → whole `(source -> target)` pair;
    /// - `hasFailures` → throw `PartialTransferError` carrying pairs for the file members that were
    ///   actually removed from the source (the target stays committed);
    /// - `onlyNewContentRemains` → `skipped: true` with the removed file pairs; the job completes
    ///   and the source directory (with its new content) is kept.
    private nonisolated static func outcomeForCommittedMove(
        source: FileURI,
        target: FileURI,
        manifest: CopiedTreeManifest,
        report: SourceCleanupReport?
    ) throws -> ItemTransferOutcome {
        guard let report else {
            return ItemTransferOutcome(
                finalDestination: target,
                movedPairs: [RenamePair(from: source, to: target)],
                skipped: false
            )
        }
        let removedFilePairs = report.removedFileMembers.map { member in
            RenamePair(
                from: source.appendingPathComponent(member.relativePath, isDirectory: false),
                to: target.appendingPathComponent(member.relativePath, isDirectory: false)
            )
        }
        // Directories that were actually removed from the source (except the root, which is only
        // removed on a complete move). Undo recreates them after restoring file pairs and redo
        // removes them again, so a partial/kept-root move round-trips through undo/redo cleanly.
        let removedDirectoryURIs = report.removedMembers
            .filter { $0.isDirectory }
            .map { source.appendingPathComponent($0.relativePath, isDirectory: true) }
        if report.isComplete {
            return ItemTransferOutcome(
                finalDestination: target,
                movedPairs: [RenamePair(from: source, to: target)],
                skipped: false
            )
        }
        if report.hasFailures {
            throw PartialTransferError(
                underlying: TransferError.ioFailure("目标已完整提交，但清理源位置时出现失败：\(report.summary)"),
                movedPairs: removedFilePairs,
                resultingDestinations: [target],
                removedEmptyDirectories: removedDirectoryURIs
            )
        }
        // `onlyNewContentRemains`: the committed target is kept, the source directory stays alive
        // with its new content, and every file member that was removed is recorded for undo.
        return ItemTransferOutcome(
            finalDestination: target,
            movedPairs: removedFilePairs,
            skipped: true,
            removedEmptyDirectories: removedDirectoryURIs
        )
    }

    private nonisolated func scanSizeAndCount(uri: FileURI, knownMeta: FileItem? = nil) async throws -> (bytes: Int64, items: Int) {
        let meta: FileItem
        if let knownMeta {
            meta = knownMeta
        } else {
            meta = try await router.metadata(for: uri)
        }
        if !meta.isPhysicalDirectory {
            return (meta.size ?? 0, 1)
        }
        var totalBytes: Int64 = 0
        var totalItems = 1
        let children = try await router.listAllItems(at: uri, options: ListOptions(includeHidden: true))
        for child in children {
            try Task.checkCancellation()
            if child.isPhysicalDirectory {
                let sub = try await scanSizeAndCount(uri: child.uri, knownMeta: child)
                totalBytes += sub.bytes
                totalItems += sub.items
            } else {
                totalBytes += child.size ?? 0
                totalItems += 1
            }
        }
        return (totalBytes, totalItems)
    }

    /// Generates a Finder-style keep-both name with a throwing probe: a failed query aborts the
    /// name search instead of being treated as "this name is free".
    private nonisolated func uniqueKeepBothURI(for uri: FileURI, sourceMeta: FileItem) async throws -> FileURI {
        // For keep-both *naming*, packages keep their extension ("Demo 2.app"), so use the
        // presentation `isDirectory` (true for plain folders, false for bundles/packages).
        let router = self.router
        return try await ConflictResolver.uniqueKeepBothURIThrowing(
            for: uri,
            isDirectory: sourceMeta.isDirectory
        ) { candidate in
            try await router.probeItem(at: candidate) != nil
        }
    }

    private nonisolated static func hiddenSiblingURI(for target: FileURI, prefix: String, isDirectory: Bool) -> FileURI {
        let parent = target.deletingLastPathComponent
        let token = String(UUID().uuidString.prefix(8))
        return parent.appendingPathComponent(".folio-transfer-\(prefix)-\(token)", isDirectory: isDirectory)
    }

    /// Renames an item on the same filesystem. Local paths use `FileManager.moveItem` directly so a
    /// symlink (including a dangling one) is renamed as a link instead of being followed by a
    /// provider's `fileExists` precheck; remote paths use `router.move` (same-connection rename).
    private nonisolated func renameItem(from source: FileURI, to target: FileURI) async throws {
        if source.isLocal, target.isLocal,
           let src = source.localFileURL, let dst = target.localFileURL {
            var st = stat()
            if Darwin.lstat(src.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                // Rename the link itself so a dangling symlink is preserved instead of being
                // reported as not-found by a link-following provider precheck.
                try FileManager.default.moveItem(at: src, to: dst)
                return
            }
        }
        // Internal backup/restore rename only; never inferred from filenames (R5-06).
        try await SafeMovePolicy.$isInternalStagingCommit.withValue(true) {
            try await router.move(from: source, to: target)
        }
    }

    /// Deletes an item, removing local symlinks directly with `removeItem` so a dangling link is
    /// still unlinked instead of being reported as not-found by a link-following precheck.
    private nonisolated func deleteItem(at uri: FileURI) async throws {
        if uri.isLocal, let url = uri.localFileURL {
            var st = stat()
            if Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                try FileManager.default.removeItem(at: url)
                return
            }
        }
        try await router.deletePermanently(itemAt: uri)
    }

    /// Cutboard URIs to consume for a partially or fully completed move. Every actually moved
    /// source URI is included; if a folder root had any moved descendant (merge / partial folder
    /// move) the root URI that the cutboard actually holds is included as well. Source directories
    /// removed by a merge-move are included too (R2-18), along with their ancestor source roots.
    private nonisolated static func consumedCutURIs(
        sources: [FileURI],
        movedPairs: [RenamePair],
        removedEmptyDirectories: [FileURI] = []
    ) -> [FileURI] {
        var seen: Set<FileURI> = []
        var result: [FileURI] = []
        for pair in movedPairs where seen.insert(pair.from).inserted {
            result.append(pair.from)
        }
        for removed in removedEmptyDirectories where seen.insert(removed).inserted {
            result.append(removed)
        }
        for source in sources where !seen.contains(source) {
            let movedFromSource = movedPairs.contains { pair in
                pair.from == source || isSameOrDescendant(candidate: pair.from, ofFolder: source)
            }
            let removedFromSource = removedEmptyDirectories.contains { removed in
                removed == source || isSameOrDescendant(candidate: removed, ofFolder: source)
            }
            if movedFromSource || removedFromSource {
                seen.insert(source)
                result.append(source)
            }
        }
        return result
    }

    private nonisolated static func partialError(
        _ error: Error,
        pairs: [RenamePair],
        removedEmptyDirectories: [FileURI] = [],
        destinations: [FileURI] = []
    ) -> PartialTransferError {
        if let partial = error as? PartialTransferError {
            return PartialTransferError(
                underlying: partial.underlying,
                movedPairs: pairs + partial.movedPairs,
                resultingDestinations: destinations + partial.resultingDestinations,
                removedEmptyDirectories: removedEmptyDirectories + partial.removedEmptyDirectories
            )
        }
        return PartialTransferError(
            underlying: error,
            movedPairs: pairs,
            resultingDestinations: destinations,
            removedEmptyDirectories: removedEmptyDirectories
        )
    }

    private nonisolated static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let transfer = error as? TransferError, case .cancelled = transfer { return true }
        if let vfs = error as? VFSError, case .cancelled = vfs { return true }
        return false
    }

    private nonisolated static func normalizedComparisonPath(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path.hasPrefix("/") ? path : "/\(path)"
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private nonisolated static func isSameOrDescendant(candidate: FileURI, ofFolder folder: FileURI) -> Bool {
        guard candidate.scheme == folder.scheme else { return false }
        let candidateHost = (candidate.host ?? "").lowercased()
        let folderHost = (folder.host ?? "").lowercased()
        guard candidateHost == folderHost else { return false }
        let folderPath = normalizedComparisonPath(folder.path)
        let candidatePath = normalizedComparisonPath(candidate.path)
        if folderPath == "/" { return true }
        return candidatePath == folderPath || candidatePath.hasPrefix(folderPath + "/")
    }

    private static func defaultTitle(kind: TransferKind, sources: [FileURI], destination: FileURI) -> String {
        let destName = destination.lastPathComponent
        if sources.count == 1, let first = sources.first {
            switch kind {
            case .extract:
                return "解压「\(first.lastPathComponent)」"
            case .compress:
                return "压缩「\(first.lastPathComponent)」"
            default:
                return "\(kind.localizedTitle)「\(first.lastPathComponent)」到 \(destName)"
            }
        }
        switch kind {
        case .compress:
            return "压缩 \(sources.count) 项为 \(destName)"
        default:
            return "\(kind.localizedTitle) \(sources.count) 项到 \(destName)"
        }
    }
}

// MARK: - @MainActor Observable Front-End

/// Main-actor observable facade over `TransferQueueActor` for SwiftUI toolbar progress capsules, popovers, and actions.
@MainActor
@Observable
public final class TransferQueueEngine {
    public static let shared = TransferQueueEngine()

    public private(set) var snapshot: TransferQueueSnapshot = .empty

    // MARK: - Relaunch Quiesce State (R2-14)

    /// `true` while an in-app update has quiesced new enqueues for its final replace/terminate
    /// window. Existing queued/running jobs are unaffected; every high-level enqueue API rejects
    /// new work until `resumeNewEnqueues()` is called (aborted install) or the app terminates.
    public private(set) var newEnqueuesSuspendedForRelaunch: Bool = false

    /// Cumulative number of enqueue requests rejected while quiesced for an update relaunch.
    public private(set) var rejectedEnqueueCount: Int = 0

    /// `true` unless new enqueues are currently suspended for an update relaunch.
    public var isAcceptingNewEnqueues: Bool { !newEnqueuesSuspendedForRelaunch }

    /// Enqueue ids admitted on the MainActor whose actor registration/publish has not completed
    /// yet (R3-15). A sync `enqueue` inserts its id here before spawning the actor task and only
    /// removes it after the actor has registered + published the job (or rejected it), so the
    /// update gate can never observe an "admitted but not yet registered" job as idle.
    @ObservationIgnored
    private var pendingAdmittedEnqueueIDs: Set<UUID> = []

    /// Registration tasks for enqueue ids admitted on the MainActor whose actor admission has not
    /// completed yet (R4-07). `waitForJob(id)` awaits the task before asking the actor, so a job
    /// that is still being admitted (e.g. suspended in the background `isPausable` evaluation)
    /// never makes `waitForJob` return `nil` prematurely. Entries are removed by the task itself
    /// after the actor registration/rejection completes; the closure captures `self` weakly, so the
    /// map never forms a strong cycle.
    @ObservationIgnored
    private var pendingAdmittedEnqueueTasks: [UUID: Task<UUID?, Never>] = [:]

    /// Pending actor-side gate transition scheduled by the compatibility `suspendNewEnqueuesForRelaunch`
    /// / `resumeNewEnqueues` methods. Enqueue tasks await it before calling the actor, so an
    /// immediate enqueue after `resumeNewEnqueues()` cannot race the asynchronous actor clear.
    @ObservationIgnored
    private var pendingGateTransitionTask: Task<Void, Never>?

    /// Number of sync enqueues admitted on the MainActor that are still being registered with the
    /// actor (internal for deterministic gate-interleaving tests).
    internal var pendingAdmittedEnqueueCount: Int { pendingAdmittedEnqueueIDs.count }

    /// Number of in-flight admission tasks tracked for `waitForJob` (test/diagnostic hook; R4-07).
    internal var pendingAdmittedEnqueueTaskCount: Int { pendingAdmittedEnqueueTasks.count }

    /// Ids admitted on the MainActor whose actor registration has not completed yet (test hook).
    internal var pendingAdmittedEnqueueIDsForTesting: Set<UUID> { pendingAdmittedEnqueueIDs }

    public let conflictResolver: ConflictResolver
    public let undoManager: UndoTransactionManager?
    public let cutboard: CutboardState?

    @ObservationIgnored
    public let actor: TransferQueueActor

    public init(
        router: VFSRouter = .shared,
        conflictResolver: ConflictResolver = .shared,
        undoManager: UndoTransactionManager? = .shared,
        cutboard: CutboardState? = .shared,
        maxConcurrentJobs: Int = 3,
        maxHistoryCount: Int = 50,
        chunkSize: Int = 256 * 1024,
        pausabilityEvaluator: @escaping @Sendable (String) async -> Bool = { ArchiveUtility.isZIPExtractionPausable(atPath: $0) }
    ) {
        self.conflictResolver = conflictResolver
        self.undoManager = undoManager
        self.cutboard = cutboard

        // Two-step box to wire callbacks to `self` without escaping before initialization completes.
        final class WeakBox: @unchecked Sendable {
            weak var engine: TransferQueueEngine?
        }
        let box = WeakBox()

        self.actor = TransferQueueActor(
            router: router,
            conflictResolver: conflictResolver,
            maxConcurrentJobs: maxConcurrentJobs,
            maxHistoryCount: maxHistoryCount,
            chunkSize: chunkSize,
            onSnapshot: { newSnapshot in
                await MainActor.run {
                    box.engine?.snapshot = newSnapshot
                }
            },
            onMoveCompleted: { pairs, cutURIs, removedDirs, recordUndo, consumeCut in
                await MainActor.run {
                    guard let engine = box.engine else { return }
                    if recordUndo, let undoManager = engine.undoManager,
                       !pairs.isEmpty || !removedDirs.isEmpty {
                        undoManager.record(.move(pairs: pairs, removedEmptyDirectories: removedDirs))
                    }
                    if consumeCut, let cutboard = engine.cutboard {
                        cutboard.consumeCutItems(cutURIs)
                    }
                }
            },
            pausabilityEvaluator: pausabilityEvaluator
        )
        box.engine = self
    }

    // MARK: - Convenience Observable Projections

    public var activeJobs: [TransferJobSnapshot] { snapshot.activeJobs }
    public var historyJobs: [TransferJobSnapshot] { snapshot.historyJobs }
    public var overallProgress: Double { snapshot.overallProgress }
    public var totalBytesPerSecond: Double { snapshot.totalBytesPerSecond }
    public var activeCount: Int { snapshot.activeCount }
    public var hasActiveJobs: Bool { snapshot.activeCount > 0 }
    public var hasRunningJobs: Bool { snapshot.hasRunningJobs }
    public var activeConflict: ConflictPrompt? { conflictResolver.activePrompt }

    // MARK: - Relaunch Quiesce Controls (R2-14)

    /// Starts rejecting new enqueues during the final exit window of an in-app update.
    /// Call this only after the queue is quiescent and immediately before launching the
    /// replacement script / terminating the app. Existing jobs and `cancelAll()` keep working.
    ///
    /// Compatibility API: it synchronously blocks MainActor admissions and schedules the actor-level
    /// gate; the update coordinator uses the atomic
    /// `trySuspendNewEnqueuesForRelaunchIfIdle()` instead.
    public func suspendNewEnqueuesForRelaunch() {
        newEnqueuesSuspendedForRelaunch = true
        let actor = self.actor
        pendingGateTransitionTask = Task {
            await actor.suspendEnqueuesForRelaunch()
        }
    }

    /// Re-allows new enqueues after a suspended update install aborted before termination.
    /// Restores BOTH the MainActor flag and the actor-level gate; any enqueue admitted right after
    /// this call awaits the actor-side resume before touching the actor.
    public func resumeNewEnqueues() {
        newEnqueuesSuspendedForRelaunch = false
        let actor = self.actor
        pendingGateTransitionTask = Task {
            await actor.resumeEnqueuesForRelaunch()
        }
    }

    /// Atomically suspends new enqueues for the final exit window of an update install, but only
    /// when the queue is truly idle.
    ///
    /// On the MainActor it first verifies that no admitted-but-unpublished enqueue, published
    /// active job or active conflict prompt exists; if busy it returns `false` without suspending.
    /// Otherwise it sets the MainActor suspension flag **before any await** (blocking new
    /// admissions across the actor handshake), awaits any pending compatibility gate transition,
    /// then asks the actor to verify its internal state (`activeOrder`/`jobs`/`runningJobIDs`/
    /// conflict prompt) and set the actor-level gate. If the actor is not idle the MainActor flag
    /// is rolled back and `false` is returned.
    ///
    /// Idempotent when already suspended and idle. Used directly by
    /// `UpdateRestartCoordinator`'s pre-install gate.
    @discardableResult
    public func trySuspendNewEnqueuesForRelaunchIfIdle() async -> Bool {
        let wasSuspended = newEnqueuesSuspendedForRelaunch
        // Busy on the MainActor view (admitted-but-unpublished enqueue, published active job or
        // conflict prompt): never report idle, whether or not the suspension flag was already set.
        guard pendingAdmittedEnqueueIDs.isEmpty,
              activeJobs.isEmpty,
              activeConflict == nil else {
            return false
        }
        if !wasSuspended {
            // Block new admissions immediately, before the actor handshake can suspend.
            newEnqueuesSuspendedForRelaunch = true
        }

        // Order the actor handshake after any pending compatibility suspend/resume transition.
        if let pendingGateTransitionTask {
            await pendingGateTransitionTask.value
        }

        let actorSuspended = await actor.trySuspendEnqueuesIfIdle()
        guard actorSuspended else {
            if !wasSuspended {
                // The actor still has jobs/prompts that the published snapshot did not show:
                // roll back the MainActor block so the queue keeps accepting work.
                newEnqueuesSuspendedForRelaunch = false
            }
            return false
        }
        return true
    }

    /// Returns `true` (and records one rejection) when new enqueues are currently suspended.
    private func rejectEnqueueIfSuspended() -> Bool {
        guard newEnqueuesSuspendedForRelaunch else { return false }
        rejectedEnqueueCount += 1
        return true
    }

    // MARK: - Enqueue Helpers

    @discardableResult
    public func enqueueCopy(
        sources: [FileURI],
        to destinationDirectory: FileURI,
        conflictPolicy: ConflictResolution? = nil
    ) -> UUID? {
        enqueue(
            kind: .copy,
            sources: sources,
            destinationDirectory: destinationDirectory,
            conflictPolicy: conflictPolicy
        )
    }

    @discardableResult
    public func enqueueMove(
        sources: [FileURI],
        to destinationDirectory: FileURI,
        conflictPolicy: ConflictResolution? = nil,
        recordUndo: Bool = true,
        consumeCutboard: Bool = true
    ) -> UUID? {
        enqueue(
            kind: .move,
            sources: sources,
            destinationDirectory: destinationDirectory,
            conflictPolicy: conflictPolicy,
            recordUndo: recordUndo,
            consumeCutboard: consumeCutboard
        )
    }

    @discardableResult
    public func enqueueUpload(
        sources: [FileURI],
        to remoteDirectory: FileURI,
        conflictPolicy: ConflictResolution? = nil
    ) -> UUID? {
        enqueue(
            kind: .upload,
            sources: sources,
            destinationDirectory: remoteDirectory,
            conflictPolicy: conflictPolicy
        )
    }

    @discardableResult
    public func enqueueDownload(
        sources: [FileURI],
        to localDirectory: FileURI,
        conflictPolicy: ConflictResolution? = nil
    ) -> UUID? {
        enqueue(
            kind: .download,
            sources: sources,
            destinationDirectory: localDirectory,
            conflictPolicy: conflictPolicy
        )
    }

    @discardableResult
    public func enqueueExtract(
        archiveURI: FileURI,
        to destinationDirectory: FileURI
    ) -> UUID? {
        enqueue(
            kind: .extract,
            sources: [archiveURI],
            destinationDirectory: destinationDirectory
        )
    }

    @discardableResult
    public func enqueueCompress(
        sources: [FileURI],
        to destinationArchiveURI: FileURI
    ) -> UUID? {
        enqueue(
            kind: .compress,
            sources: sources,
            destinationDirectory: destinationArchiveURI
        )
    }

    /// Duplicates each item alongside itself using Finder-style keep-both naming (`foo 2.txt`).
    @discardableResult
    public func enqueueDuplicate(sources: [FileURI]) -> [UUID] {
        if rejectEnqueueIfSuspended() { return [] }
        let grouped = Dictionary(grouping: sources, by: \.deletingLastPathComponent)
        return grouped.compactMap { parent, groupSources in
            enqueue(
                kind: .copy,
                sources: groupSources,
                destinationDirectory: parent,
                conflictPolicy: .keepBoth
            )
        }
    }

    /// Reads the current `CutboardState` (or external `NSPasteboard`) and enqueues a move or copy into `destinationDirectory`.
    @discardableResult
    public func pasteFromCutboard(to destinationDirectory: FileURI) -> UUID? {
        if rejectEnqueueIfSuspended() { return nil }
        guard let cutboard, let payload = cutboard.resolvePastePayload(), !payload.uris.isEmpty else {
            return nil
        }
        if payload.isMove {
            return enqueueMove(sources: payload.uris, to: destinationDirectory, consumeCutboard: true)
        } else {
            return enqueueCopy(sources: payload.uris, to: destinationDirectory)
        }
    }

    @discardableResult
    public func enqueue(
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        title: String? = nil,
        conflictPolicy: ConflictResolution? = nil,
        recordUndo: Bool = true,
        consumeCutboard: Bool = true
    ) -> UUID? {
        if rejectEnqueueIfSuspended() { return nil }
        let id = UUID()
        // Admit the id synchronously on the MainActor before the actor task can run: the update
        // gate treats pending ids as busy until the actor has registered + published the job, and
        // `waitForJob(id)` awaits this admission task (R4-07) instead of racing the actor admission.
        pendingAdmittedEnqueueIDs.insert(id)
        let pendingTransition = pendingGateTransitionTask
        let task = Task { [weak self, actor] () -> UUID? in
            if let pendingTransition {
                await pendingTransition.value
            }
            let registeredID = await actor.enqueue(
                id: id,
                kind: kind,
                sources: sources,
                destinationDirectory: destinationDirectory,
                title: title,
                conflictPolicy: conflictPolicy,
                recordUndo: recordUndo,
                consumeCutboard: consumeCutboard
            )
            if let self {
                self.pendingAdmittedEnqueueIDs.remove(id)
                self.pendingAdmittedEnqueueTasks.removeValue(forKey: id)
                if registeredID == nil {
                    // Actor-level rejection (e.g. a compatibility suspend raced the admission).
                    self.rejectedEnqueueCount += 1
                }
            }
            return registeredID
        }
        pendingAdmittedEnqueueTasks[id] = task
        return id
    }

    /// Async enqueue variant guaranteeing the job is registered on the actor before returning (ideal for sequential callers & tests).
    /// Returns `nil` when the MainActor admission gate is suspended or the actor rejects the job
    /// (no job is created, scheduled or published on rejection).
    @discardableResult
    public func enqueueAsync(
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        title: String? = nil,
        conflictPolicy: ConflictResolution? = nil,
        recordUndo: Bool = true,
        consumeCutboard: Bool = true
    ) async -> UUID? {
        if rejectEnqueueIfSuspended() { return nil }
        let id = UUID()
        pendingAdmittedEnqueueIDs.insert(id)
        let pendingTransition = pendingGateTransitionTask
        // Track the admission task even on the async path so a concurrent `waitForJob(id)` during
        // the admission window awaits registration/rejection instead of racing the actor (R4-07).
        let task = Task { [weak self, actor] () -> UUID? in
            if let pendingTransition {
                await pendingTransition.value
            }
            let registeredID = await actor.enqueue(
                id: id,
                kind: kind,
                sources: sources,
                destinationDirectory: destinationDirectory,
                title: title,
                conflictPolicy: conflictPolicy,
                recordUndo: recordUndo,
                consumeCutboard: consumeCutboard
            )
            if let self {
                self.pendingAdmittedEnqueueIDs.remove(id)
                self.pendingAdmittedEnqueueTasks.removeValue(forKey: id)
                if registeredID == nil {
                    // Actor-level rejection: no job was created, so report the failure explicitly.
                    self.rejectedEnqueueCount += 1
                }
            }
            return registeredID
        }
        pendingAdmittedEnqueueTasks[id] = task
        return await task.value
    }

    // MARK: - Job Controls

    public func pause(jobID: UUID) {
        Task { [actor] in await actor.pause(jobID: jobID) }
    }

    public func resume(jobID: UUID) {
        Task { [actor] in await actor.resume(jobID: jobID) }
    }

    public func togglePause(jobID: UUID) {
        if let job = activeJobs.first(where: { $0.id == jobID }), job.status.isPaused {
            resume(jobID: jobID)
        } else {
            pause(jobID: jobID)
        }
    }

    public func cancel(jobID: UUID) {
        Task { [actor] in await actor.cancel(jobID: jobID) }
    }

    public func cancelAll() {
        Task { [actor] in await actor.cancelAll() }
    }

    public func clearHistory() {
        Task { [actor] in await actor.clearHistory() }
    }

    public func removeFromHistory(jobID: UUID) {
        Task { [actor] in await actor.removeFromHistory(jobID: jobID) }
    }

    public func waitForJob(_ jobID: UUID) async -> TransferJobSnapshot? {
        // R4-07: if this id was admitted through the engine and its registration task is still in
        // flight (e.g. the actor is suspended in the background `isPausable` evaluation), wait for
        // that task first so we never report an admitted job as unknown while the admission task
        // has not even reached the actor yet. Once it completes, `actor.waitForJob` either waits
        // for the registered job's terminal snapshot or returns nil for a rejected admission.
        if let pendingTask = pendingAdmittedEnqueueTasks[jobID] {
            _ = await pendingTask.value
        }
        return await actor.waitForJob(jobID)
    }
}

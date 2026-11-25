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
        resultingDestinations: [FileURI]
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
                resultingDestinations: resultingDestinations
            )
        }
    }

    private struct JobExecutionResult: Sendable {
        let resultingDestinations: [FileURI]
        let movedPairs: [RenamePair]
    }

    private let router: VFSRouter
    private let conflictResolver: ConflictResolver
    private let maxConcurrentJobs: Int
    private let maxHistoryCount: Int
    private let chunkSize: Int
    private let onSnapshot: @Sendable (TransferQueueSnapshot) async -> Void
    private let onMoveCompleted: @Sendable ([RenamePair], Bool, Bool) async -> Void

    private var activeOrder: [UUID] = []
    private var jobs: [UUID: JobState] = [:]
    private var runningJobIDs: Set<UUID> = []
    private var history: [TransferJobSnapshot] = []
    private var completionWaiters: [UUID: [CheckedContinuation<TransferJobSnapshot?, Never>]] = [:]
    private var lastPublishTime: TimeInterval = 0

    public init(
        router: VFSRouter = .shared,
        conflictResolver: ConflictResolver,
        maxConcurrentJobs: Int = 3,
        maxHistoryCount: Int = 50,
        chunkSize: Int = 256 * 1024,
        onSnapshot: @escaping @Sendable (TransferQueueSnapshot) async -> Void,
        onMoveCompleted: @escaping @Sendable ([RenamePair], Bool, Bool) async -> Void = { _, _, _ in }
    ) {
        self.router = router
        self.conflictResolver = conflictResolver
        self.maxConcurrentJobs = max(1, maxConcurrentJobs)
        self.maxHistoryCount = max(1, maxHistoryCount)
        self.chunkSize = max(4 * 1024, chunkSize)
        self.onSnapshot = onSnapshot
        self.onMoveCompleted = onMoveCompleted
    }

    // MARK: - Queue Control

    public func enqueue(
        id: UUID = UUID(),
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        title: String? = nil,
        conflictPolicy: ConflictResolution? = nil,
        recordUndo: Bool = true,
        consumeCutboard: Bool = true
    ) async -> UUID {
        let resolvedTitle = title ?? Self.defaultTitle(kind: kind, sources: sources, destination: destinationDirectory)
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
            totalItems: sources.count,
            speedTracker: TransferSpeedTracker()
        )

        if let policy = conflictPolicy {
            await conflictResolver.setPolicy(policy, forJob: id)
        }

        jobs[id] = state
        activeOrder.append(id)
        await publishSnapshot(force: true)
        scheduleNextJobs()
        return id
    }

    public func pause(jobID: UUID) async {
        guard var job = jobs[jobID] else { return }
        guard job.status == .running || job.status == .preparing || job.status == .queued else { return }
        await job.pauseGate.pause()
        job.status = .paused
        job.bytesPerSecond = 0
        job.estimatedSecondsRemaining = nil
        jobs[jobID] = job
        await publishSnapshot(force: true)
    }

    public func resume(jobID: UUID) async {
        guard var job = jobs[jobID], job.status == .paused else { return }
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

    /// Suspends until `jobID` reaches a terminal state (`.completed`, `.failed`, or `.cancelled`) and returns its final snapshot.
    public func waitForJob(_ jobID: UUID) async -> TransferJobSnapshot? {
        if let completed = history.first(where: { $0.id == jobID }) {
            return completed
        }
        guard jobs[jobID] != nil else { return nil }
        return await withCheckedContinuation { continuation in
            if let completed = history.first(where: { $0.id == jobID }) {
                continuation.resume(returning: completed)
                return
            }
            if jobs[jobID] == nil {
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
                    pauseGate: pauseGate
                )

                if kind == .move, !result.movedPairs.isEmpty {
                    await self.onMoveCompleted(result.movedPairs, recordUndo, consumeCutboard)
                }

                await self.finishJob(
                    id: id,
                    status: .completed,
                    errorMessage: nil,
                    resultingDestinations: result.resultingDestinations
                )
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
        pauseGate: TransferPauseGate
    ) async throws -> JobExecutionResult {
        guard !sources.isEmpty else {
            return JobExecutionResult(resultingDestinations: [], movedPairs: [])
        }

        switch kind {
        case .compress:
            await setJobTotals(jobID: jobID, totalBytes: 0, totalItems: sources.count)
            try await pauseGate.waitIfPaused()
            try Task.checkCancellation()
            await setJobStatus(jobID: jobID, status: .running, currentItemName: destinationDirectory.lastPathComponent)
            try await ArchiveUtility.compress(uris: sources, to: destinationDirectory)
            await addProgress(jobID: jobID, itemsDelta: sources.count, forcePublish: true)
            return JobExecutionResult(resultingDestinations: [destinationDirectory], movedPairs: [])

        case .extract:
            return try await executeExtractJob(
                jobID: jobID,
                sources: sources,
                destinationDirectory: destinationDirectory,
                pauseGate: pauseGate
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
        pauseGate: TransferPauseGate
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
                try await ArchiveUtility.extract(archiveURI: source, to: destinationDirectory)
                destinations.append(destinationDirectory)
                await addProgress(jobID: jobID, itemsDelta: 1, forcePublish: true)
            }
        }
        return JobExecutionResult(resultingDestinations: destinations, movedPairs: [])
    }

    private nonisolated func executeCopyOrMoveJob(
        jobID: UUID,
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        pauseGate: TransferPauseGate
    ) async throws -> JobExecutionResult {
        let isMove = (kind == .move)

        // Ensure destination directory exists.
        if !(await router.exists(at: destinationDirectory)) {
            try await router.createDirectory(at: destinationDirectory)
        }

        // Pre-scan totals (fast-pathing same-volume local moves so huge folders move in O(1)).
        var totalBytes: Int64 = 0
        var totalItems: Int = 0
        for source in sources {
            try Task.checkCancellation()
            guard await router.exists(at: source) else {
                throw TransferError.sourceNotFound(source)
            }
            let meta = try await router.metadata(for: source)
            let proposedTarget = destinationDirectory.appendingPathComponent(source.lastPathComponent, isDirectory: meta.isDirectory)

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

        for source in sources {
            try await pauseGate.waitIfPaused()
            try Task.checkCancellation()

            let meta = try await router.metadata(for: source)
            let initialTarget = destinationDirectory.appendingPathComponent(
                source.lastPathComponent,
                isDirectory: meta.isDirectory
            )

            // Guard against copying/moving a folder into itself or a descendant.
            if meta.isDirectory && Self.isSameOrDescendant(candidate: initialTarget, ofFolder: source) {
                throw TransferError.cannotMoveIntoSelf(source: source, destination: initialTarget)
            }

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
                if isMove && outcome.sourceMovedToDestination {
                    movedPairs.append(RenamePair(from: source, to: finalDest))
                }
            }
        }

        return JobExecutionResult(resultingDestinations: resultingDestinations, movedPairs: movedPairs)
    }

    private struct ItemTransferOutcome {
        let finalDestination: FileURI?
        let sourceMovedToDestination: Bool
        let hadSkippedChild: Bool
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

        // Special case: source == target
        if source == initialTarget {
            if isMove {
                await addProgress(jobID: jobID, bytesDelta: sourceMeta.size ?? 0, itemsDelta: 1, forcePublish: true)
                return ItemTransferOutcome(finalDestination: initialTarget, sourceMovedToDestination: false, hadSkippedChild: false)
            } else {
                // Copying onto self (e.g. Cmd+C / Cmd+V in same folder or Duplicate) -> Finder-style Keep Both.
                let uniqueDest = await ConflictResolver.uniqueKeepBothURI(
                    for: initialTarget,
                    isDirectory: sourceMeta.isDirectory
                ) { uri in
                    await self.router.exists(at: uri)
                }
                return try await performConcreteTransfer(
                    jobID: jobID,
                    source: source,
                    sourceMeta: sourceMeta,
                    target: uniqueDest,
                    isMove: false,
                    pauseGate: pauseGate
                )
            }
        }

        // Check destination collision.
        var resolvedTarget = initialTarget
        if await router.exists(at: initialTarget) {
            let destMeta = try? await router.metadata(for: initialTarget)
            let isFolderConflict = sourceMeta.isDirectory && (destMeta?.isDirectory == true)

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
                return ItemTransferOutcome(finalDestination: nil, sourceMovedToDestination: false, hadSkippedChild: true)

            case .keepBoth:
                resolvedTarget = await ConflictResolver.uniqueKeepBothURI(
                    for: initialTarget,
                    isDirectory: sourceMeta.isDirectory
                ) { uri in
                    await self.router.exists(at: uri)
                }

            case .replace:
                try await router.deletePermanently(itemAt: initialTarget)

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
                    // Fallback when mergeFolder is applied to non-folder items.
                    try await router.deletePermanently(itemAt: initialTarget)
                }
            }
        }

        return try await performConcreteTransfer(
            jobID: jobID,
            source: source,
            sourceMeta: sourceMeta,
            target: resolvedTarget,
            isMove: isMove,
            pauseGate: pauseGate
        )
    }

    private nonisolated func performConcreteTransfer(
        jobID: UUID,
        source: FileURI,
        sourceMeta: FileItem,
        target: FileURI,
        isMove: Bool,
        pauseGate: TransferPauseGate
    ) async throws -> ItemTransferOutcome {
        // O(1) atomic same-volume local rename fast path for moves!
        if isMove && router.isSameVolume(source: source, destination: target) {
            try await router.move(from: source, to: target)
            await addProgress(
                jobID: jobID,
                bytesDelta: sourceMeta.size ?? 0,
                itemsDelta: 1,
                currentItemName: sourceMeta.name,
                forcePublish: true
            )
            return ItemTransferOutcome(finalDestination: target, sourceMovedToDestination: true, hadSkippedChild: false)
        }

        if sourceMeta.isDirectory {
            try await router.createDirectory(at: target)
            await addProgress(jobID: jobID, itemsDelta: 1, currentItemName: sourceMeta.name, forcePublish: false)

            let children = try await router.listAllItems(at: source, options: ListOptions(includeHidden: true))
            var anySkipped = false
            for child in children {
                let childTarget = target.appendingPathComponent(child.name, isDirectory: child.isDirectory)
                let childOutcome = try await transferSingleRoot(
                    jobID: jobID,
                    source: child.uri,
                    sourceMeta: child,
                    initialTarget: childTarget,
                    isMove: isMove,
                    pauseGate: pauseGate
                )
                if childOutcome.hadSkippedChild {
                    anySkipped = true
                }
            }

            if isMove && !anySkipped {
                // Only remove source folder if every child moved cleanly.
                let remaining = (try? await router.listAllItems(at: source, options: ListOptions(includeHidden: true))) ?? []
                if remaining.isEmpty {
                    try await router.deletePermanently(itemAt: source)
                }
            }

            return ItemTransferOutcome(
                finalDestination: target,
                sourceMovedToDestination: isMove && !anySkipped,
                hadSkippedChild: anySkipped
            )
        } else {
            // Stream file across ANY two FileSystemProviders via openReadStream / openWriteStream.
            try await streamFile(
                jobID: jobID,
                source: source,
                target: target,
                expectedSize: sourceMeta.size,
                displayName: sourceMeta.name,
                pauseGate: pauseGate
            )

            if isMove {
                try await router.deletePermanently(itemAt: source)
            }

            await addProgress(jobID: jobID, itemsDelta: 1, currentItemName: sourceMeta.name, forcePublish: true)
            return ItemTransferOutcome(finalDestination: target, sourceMovedToDestination: isMove, hadSkippedChild: false)
        }
    }

    private nonisolated func mergeFolder(
        jobID: UUID,
        sourceDir: FileURI,
        destDir: FileURI,
        isMove: Bool,
        pauseGate: TransferPauseGate
    ) async throws -> ItemTransferOutcome {
        let children = try await router.listAllItems(at: sourceDir, options: ListOptions(includeHidden: true))
        var anySkipped = false

        for child in children {
            let childTarget = destDir.appendingPathComponent(child.name, isDirectory: child.isDirectory)
            let outcome = try await transferSingleRoot(
                jobID: jobID,
                source: child.uri,
                sourceMeta: child,
                initialTarget: childTarget,
                isMove: isMove,
                pauseGate: pauseGate
            )
            if outcome.hadSkippedChild {
                anySkipped = true
            }
        }

        if isMove && !anySkipped {
            let remaining = (try? await router.listAllItems(at: sourceDir, options: ListOptions(includeHidden: true))) ?? []
            if remaining.isEmpty {
                try await router.deletePermanently(itemAt: sourceDir)
            }
        }

        await addProgress(jobID: jobID, itemsDelta: 1, currentItemName: sourceDir.lastPathComponent, forcePublish: true)
        return ItemTransferOutcome(
            finalDestination: destDir,
            sourceMovedToDestination: false, // Merged into existing destination; don't undo as whole-folder move.
            hadSkippedChild: anySkipped
        )
    }

    private nonisolated func streamFile(
        jobID: UUID,
        source: FileURI,
        target: FileURI,
        expectedSize: Int64?,
        displayName: String,
        pauseGate: TransferPauseGate
    ) async throws {
        let reader = try await router.openReadStream(at: source)
        let writer = try await router.openWriteStream(at: target, expectedSize: reader.totalBytes ?? expectedSize)

        var wroteCleanly = false
        do {
            while true {
                try await pauseGate.waitIfPaused()
                try Task.checkCancellation()

                let chunk = try await reader.read(maxLength: chunkSize)
                if chunk.isEmpty { break }

                try await writer.write(chunk)
                await addProgress(
                    jobID: jobID,
                    bytesDelta: Int64(chunk.count),
                    currentItemName: displayName,
                    forcePublish: false
                )
            }
            try await writer.close()
            try await reader.close()
            wroteCleanly = true
        } catch {
            try? await reader.close()
            try? await writer.close()
            if !wroteCleanly {
                try? await router.deletePermanently(itemAt: target)
            }
            throw error
        }
    }

    private nonisolated func scanSizeAndCount(uri: FileURI, knownMeta: FileItem? = nil) async throws -> (bytes: Int64, items: Int) {
        let meta: FileItem
        if let knownMeta {
            meta = knownMeta
        } else {
            meta = try await router.metadata(for: uri)
        }
        if !meta.isDirectory {
            return (meta.size ?? 0, 1)
        }
        var totalBytes: Int64 = 0
        var totalItems = 1
        let children = try await router.listAllItems(at: uri, options: ListOptions(includeHidden: true))
        for child in children {
            try Task.checkCancellation()
            if child.isDirectory {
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

    private static func isSameOrDescendant(candidate: FileURI, ofFolder folder: FileURI) -> Bool {
        guard candidate.scheme == folder.scheme, candidate.host == folder.host else { return false }
        let folderPath = folder.path == "/" ? "/" : folder.path + "/"
        return candidate.path == folder.path || candidate.path.hasPrefix(folderPath)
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
        chunkSize: Int = 256 * 1024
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
            onMoveCompleted: { pairs, recordUndo, consumeCut in
                await MainActor.run {
                    guard let engine = box.engine else { return }
                    if recordUndo, let undoManager = engine.undoManager, !pairs.isEmpty {
                        undoManager.record(.move(pairs: pairs))
                    }
                    if consumeCut, let cutboard = engine.cutboard {
                        cutboard.consumeCutItems(pairs.map(\.from))
                    }
                }
            }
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

    // MARK: - Enqueue Helpers

    @discardableResult
    public func enqueueCopy(
        sources: [FileURI],
        to destinationDirectory: FileURI,
        conflictPolicy: ConflictResolution? = nil
    ) -> UUID {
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
    ) -> UUID {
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
    ) -> UUID {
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
    ) -> UUID {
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
    ) -> UUID {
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
    ) -> UUID {
        enqueue(
            kind: .compress,
            sources: sources,
            destinationDirectory: destinationArchiveURI
        )
    }

    /// Duplicates each item alongside itself using Finder-style keep-both naming (`foo 2.txt`).
    @discardableResult
    public func enqueueDuplicate(sources: [FileURI]) -> [UUID] {
        let grouped = Dictionary(grouping: sources, by: \.deletingLastPathComponent)
        return grouped.map { parent, groupSources in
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
    ) -> UUID {
        let id = UUID()
        Task { [actor] in
            _ = await actor.enqueue(
                id: id,
                kind: kind,
                sources: sources,
                destinationDirectory: destinationDirectory,
                title: title,
                conflictPolicy: conflictPolicy,
                recordUndo: recordUndo,
                consumeCutboard: consumeCutboard
            )
        }
        return id
    }

    /// Async enqueue variant guaranteeing the job is registered on the actor before returning (ideal for sequential callers & tests).
    @discardableResult
    public func enqueueAsync(
        kind: TransferKind,
        sources: [FileURI],
        destinationDirectory: FileURI,
        title: String? = nil,
        conflictPolicy: ConflictResolution? = nil,
        recordUndo: Bool = true,
        consumeCutboard: Bool = true
    ) async -> UUID {
        await actor.enqueue(
            kind: kind,
            sources: sources,
            destinationDirectory: destinationDirectory,
            title: title,
            conflictPolicy: conflictPolicy,
            recordUndo: recordUndo,
            consumeCutboard: consumeCutboard
        )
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
        await actor.waitForJob(jobID)
    }
}

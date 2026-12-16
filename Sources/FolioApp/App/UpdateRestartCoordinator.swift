import Foundation
import FolioTransfer
import FolioTerminalAndSystem

// MARK: - Transfer Activity Snapshot

/// Immutable snapshot of the transfer queue used to decide whether an in-app update may
/// restart the application right now.
///
/// An update hot-swaps `Folio.app` and terminates the running process, so any active transfer
/// (running, queued, paused, or blocked waiting for a conflict decision) would be interrupted.
public struct UpdateRestartTransferActivity: Equatable, Sendable {
    public let activeJobCount: Int
    public let runningJobCount: Int
    public let queuedJobCount: Int
    public let pausedJobCount: Int
    public let conflictWaitingJobCount: Int
    public let hasActiveConflictPrompt: Bool
    public let activeJobTitles: [String]

    public init(activeJobs: [TransferJobSnapshot], hasActiveConflictPrompt: Bool) {
        self.activeJobCount = activeJobs.count
        self.runningJobCount = activeJobs.filter { $0.status == .running || $0.status == .preparing }.count
        self.queuedJobCount = activeJobs.filter { $0.status == .queued }.count
        self.pausedJobCount = activeJobs.filter { $0.status == .paused }.count
        self.conflictWaitingJobCount = activeJobs.filter { $0.status == .waitingForConflict }.count
        self.hasActiveConflictPrompt = hasActiveConflictPrompt
        self.activeJobTitles = activeJobs.prefix(3).map(\.title)
    }

    public init(
        activeJobCount: Int,
        runningJobCount: Int = 0,
        queuedJobCount: Int = 0,
        pausedJobCount: Int = 0,
        conflictWaitingJobCount: Int = 0,
        hasActiveConflictPrompt: Bool = false,
        activeJobTitles: [String] = []
    ) {
        self.activeJobCount = max(0, activeJobCount)
        self.runningJobCount = max(0, runningJobCount)
        self.queuedJobCount = max(0, queuedJobCount)
        self.pausedJobCount = max(0, pausedJobCount)
        self.conflictWaitingJobCount = max(0, conflictWaitingJobCount)
        self.hasActiveConflictPrompt = hasActiveConflictPrompt
        self.activeJobTitles = activeJobTitles
    }

    public static let idle = UpdateRestartTransferActivity(activeJobs: [], hasActiveConflictPrompt: false)

    /// `true` when installing and restarting would interrupt an in-flight transfer or an
    /// unresolved conflict prompt.
    public var hasBlockingActivity: Bool {
        activeJobCount > 0 || hasActiveConflictPrompt
    }

    /// Human-readable summary shown in the coordination prompt / waiting banner.
    public var summaryText: String {
        guard hasBlockingActivity else { return "当前没有正在进行的传输任务。" }
        var parts: [String] = []
        if runningJobCount > 0 { parts.append("运行中 \(runningJobCount)") }
        if queuedJobCount > 0 { parts.append("排队中 \(queuedJobCount)") }
        if pausedJobCount > 0 { parts.append("已暂停 \(pausedJobCount)") }
        if conflictWaitingJobCount > 0 { parts.append("等待冲突处理 \(conflictWaitingJobCount)") }
        if hasActiveConflictPrompt && conflictWaitingJobCount == 0 { parts.append("等待冲突决议") }
        let detail = parts.isEmpty ? "共 \(activeJobCount) 个" : parts.joined(separator: "、")
        let titles = activeJobTitles.isEmpty ? "" : "：\(activeJobTitles.joined(separator: "、"))"
        return "当前有 \(max(activeJobCount, hasActiveConflictPrompt ? 1 : 0)) 个传输任务正在进行（\(detail)）\(titles)。立即重启更新会中断这些任务。"
    }
}

// MARK: - User Choice & Resolution

/// Explicit choices offered when transfers are active and the user asks to install an update.
public enum UpdateRestartChoice: String, Sendable, Equatable, CaseIterable {
    /// Wait for running/queued/paused transfers to finish, then install.
    case waitForTransfers
    /// Safely cancel every active transfer, wait for queue cleanup, then install.
    case cancelTransfersAndUpdate
    /// Leave transfers untouched and do not install now.
    case postpone
}

/// Result of a gated install attempt.
public enum UpdateInstallResolution: Equatable, Sendable {
    /// The install/relaunch flow was allowed to proceed and the install handler has run.
    case proceeded
    /// Active transfers were detected before touching anything; the UI must ask the user.
    case needsUserDecision(UpdateRestartTransferActivity)
    /// No install happened; active transfers were left untouched.
    case postponed
    /// The chosen coordination path could not safely drain the queue; install was NOT started.
    case blocked(UpdateRestartTransferActivity, reason: String)
}

/// Final pre-install gate handed to the install handler.
///
/// The installer invokes this gate after downloading/verifying/extracting the update and
/// immediately before launching the replacement script. Returning `true` means "the queue is
/// still idle — proceed"; at that moment the coordinator has already suspended new enqueues for
/// the final exit window. Returning `false` means transfer activity appeared while the download
/// was in flight, so the installer must defer without replacing or terminating.
public typealias UpdatePreInstallGate = @MainActor () async -> Bool

// MARK: - Coordinator

/// Coordinates "install update & restart" with the active transfer queue.
///
/// The coordinator never starts the install handler while a transfer is active: the first
/// request asks the user to choose how to handle transfers, and only `waitForTransfers` /
/// `cancelTransfersAndUpdate` may release the install after the queue has actually drained.
///
/// R2-14: transfers can also appear *while* the update is downloading (for example after the
/// update sheet was closed). The install handler therefore receives an `UpdatePreInstallGate`
/// that it must consult immediately before launching the replacement script / terminating. When
/// the gate defers, the coordinator returns `.needsUserDecision(currentActivity())` so the UI
/// re-prompts; when the gate passes, new enqueues are quiesced for the final exit window and
/// resumed again if the install aborts before termination.
@MainActor
public final class UpdateRestartCoordinator {
    public typealias ActivityProvider = @MainActor () -> UpdateRestartTransferActivity
    public typealias WaitHandler = @MainActor () async -> Bool
    public typealias CancelHandler = @MainActor () async -> Bool
    public typealias QuiesceHandler = @MainActor () -> Void
    public typealias InstallHandler = @MainActor (GitHubReleaseInfo, @escaping UpdatePreInstallGate) async -> UpdateInstallOutcome

    private let activityProvider: ActivityProvider
    private let waitHandler: WaitHandler
    private let cancelHandler: CancelHandler
    private let suspendEnqueuesHandler: QuiesceHandler
    private let resumeEnqueuesHandler: QuiesceHandler
    /// Atomic engine-side gate used by the production wiring: checks pending admissions, active
    /// jobs and conflict prompts, then suspends both MainActor and actor enqueue admission in one
    /// step. `nil` for closure-based coordinators, which fall back to the activity snapshot +
    /// `suspendEnqueuesHandler` pair.
    private let atomicSuspendIfIdleHandler: (@MainActor () async -> Bool)?
    private let installHandler: InstallHandler

    public init(
        activity: @escaping ActivityProvider,
        waitForTransfers: @escaping WaitHandler,
        cancelTransfers: @escaping CancelHandler,
        suspendEnqueues: @escaping QuiesceHandler = {},
        resumeEnqueues: @escaping QuiesceHandler = {},
        suspendEnqueuesIfIdle: (@MainActor () async -> Bool)? = nil,
        install: @escaping InstallHandler
    ) {
        self.activityProvider = activity
        self.waitHandler = waitForTransfers
        self.cancelHandler = cancelTransfers
        self.suspendEnqueuesHandler = suspendEnqueues
        self.resumeEnqueuesHandler = resumeEnqueues
        self.atomicSuspendIfIdleHandler = suspendEnqueuesIfIdle
        self.installHandler = install
    }

    /// Backwards-compatible initializer for callers whose install handler does not need the
    /// pre-install gate (the install flow is treated as launched once the handler returns).
    public convenience init(
        activity: @escaping ActivityProvider,
        waitForTransfers: @escaping WaitHandler,
        cancelTransfers: @escaping CancelHandler,
        install: @escaping @MainActor (GitHubReleaseInfo) async -> Void
    ) {
        self.init(
            activity: activity,
            waitForTransfers: waitForTransfers,
            cancelTransfers: cancelTransfers,
            install: { release, _ in
                await install(release)
                return .launched
            }
        )
    }

    /// Production wiring against the live `TransferQueueEngine`.
    ///
    /// - Parameters:
    ///   - transferEngine: The workspace transfer queue to inspect/drain.
    ///   - waitTimeout: Maximum time `waitForTransfers` waits for the queue to drain.
    ///   - cancelTimeout: Maximum time to wait for cancellation/cleanup to finish.
    ///   - pollInterval: Poll cadence for the main-actor engine snapshot.
    ///   - install: The actual update install/relaunch flow. It receives the pre-install gate and
    ///     must pass it to `GitHubUpdateManager.downloadAndInstallUpdate(_:preInstallGate:)`.
    public convenience init(
        transferEngine: TransferQueueEngine,
        waitTimeout: TimeInterval = 300,
        cancelTimeout: TimeInterval = 20,
        pollInterval: TimeInterval = 0.12,
        install: @escaping InstallHandler
    ) {
        let pollNanoseconds = UInt64(max(0.01, pollInterval) * 1_000_000_000)

        @MainActor
        func activity() -> UpdateRestartTransferActivity {
            UpdateRestartTransferActivity(
                activeJobs: transferEngine.activeJobs,
                hasActiveConflictPrompt: transferEngine.activeConflict != nil
            )
        }

        @MainActor
        func drain(until deadline: Date) async -> Bool {
            while true {
                if Task.isCancelled { return false }
                if !activity().hasBlockingActivity { return true }
                if Date() >= deadline { return false }
                try? await Task.sleep(nanoseconds: pollNanoseconds)
            }
        }

        @MainActor
        func waitForRunningTransfers(until deadline: Date) async -> Bool {
            while true {
                if Task.isCancelled { return false }
                let current = activity()
                if !current.hasBlockingActivity { return true }
                // A job blocked on a conflict prompt cannot make progress until the user resolves
                // it. Waiting while the update sheet is frontmost could never finish, so hand
                // control back to the user with a blocked result instead of hanging.
                if current.hasActiveConflictPrompt || current.conflictWaitingJobCount > 0 {
                    return false
                }
                if Date() >= deadline { return false }
                try? await Task.sleep(nanoseconds: pollNanoseconds)
            }
        }

        self.init(
            activity: {
                activity()
            },
            waitForTransfers: {
                await waitForRunningTransfers(until: Date().addingTimeInterval(max(0, waitTimeout)))
            },
            cancelTransfers: {
                transferEngine.cancelAll()
                // Cancellation is processed asynchronously by the queue actor; wait until every
                // job reaches a terminal state and any conflict prompt is dismissed before
                // allowing the app to terminate for replacement.
                return await drain(until: Date().addingTimeInterval(max(0, cancelTimeout)))
            },
            suspendEnqueues: {
                transferEngine.suspendNewEnqueuesForRelaunch()
            },
            resumeEnqueues: {
                transferEngine.resumeNewEnqueues()
            },
            suspendEnqueuesIfIdle: {
                // R3-15: atomic gate — rejects while a sync enqueue is admitted-but-unpublished or
                // any job/conflict is active, and suspends MainActor + actor admission before the
                // installer may launch the replacement script.
                await transferEngine.trySuspendNewEnqueuesForRelaunchIfIdle()
            },
            install: install
        )
    }

    /// Backwards-compatible production wiring for callers whose install handler does not take the
    /// pre-install gate.
    public convenience init(
        transferEngine: TransferQueueEngine,
        waitTimeout: TimeInterval = 300,
        cancelTimeout: TimeInterval = 20,
        pollInterval: TimeInterval = 0.12,
        install: @escaping @MainActor (GitHubReleaseInfo) async -> Void
    ) {
        self.init(
            transferEngine: transferEngine,
            waitTimeout: waitTimeout,
            cancelTimeout: cancelTimeout,
            pollInterval: pollInterval,
            install: { release, _ in
                await install(release)
                return .launched
            }
        )
    }

    /// Current transfer activity snapshot.
    public func currentActivity() -> UpdateRestartTransferActivity {
        activityProvider()
    }

    /// Entry point when the user clicks "立即下载并更新".
    ///
    /// - If no transfer is active, the install handler runs immediately.
    /// - Otherwise nothing is installed and `.needsUserDecision` is returned so the UI can
    ///   present the wait / cancel / postpone choices.
    public func requestInstall(_ release: GitHubReleaseInfo) async -> UpdateInstallResolution {
        let activity = currentActivity()
        if activity.hasBlockingActivity {
            return .needsUserDecision(activity)
        }
        return await runGatedInstall(release)
    }

    /// Applies the user's coordination choice and only then (if safe) starts the install flow.
    public func resolve(_ choice: UpdateRestartChoice, release: GitHubReleaseInfo) async -> UpdateInstallResolution {
        switch choice {
        case .postpone:
            return .postponed

        case .waitForTransfers:
            let drained = await waitHandler()
            let activity = currentActivity()
            guard drained, !activity.hasBlockingActivity else {
                let waitingOnConflict = activity.hasActiveConflictPrompt
                    || activity.conflictWaitingJobCount > 0
                return .blocked(
                    activity,
                    reason: waitingOnConflict
                        ? "存在等待冲突处理的传输任务，需先处理冲突决议后才能继续更新。已暂缓安装，当前传输任务未受影响。"
                        : "传输任务尚未全部完成，已暂缓安装更新。请等待传输结束后再重试。"
                )
            }
            return await runGatedInstall(release)

        case .cancelTransfersAndUpdate:
            let drained = await cancelHandler()
            let activity = currentActivity()
            guard drained, !activity.hasBlockingActivity else {
                return .blocked(
                    activity,
                    reason: "未能安全取消并清理全部传输任务，已暂缓安装更新。请检查传输队列后重试。"
                )
            }
            return await runGatedInstall(release)
        }
    }

    // MARK: - Gated Install

    /// Runs one install attempt with the final pre-install gate and owns the relaunch quiesce
    /// window:
    ///
    /// - Gate returns `false` (blocking activity at the final check): nothing is suspended; the
    ///   manager has already deferred without replacing/terminating, and the caller receives
    ///   `.needsUserDecision(currentActivity())` so the UI re-prompts wait/cancel/postpone.
    /// - Gate returns `true`: new enqueues are suspended **before** the installer is allowed to
    ///   launch the replacement script / terminate. On `.launched` they stay suspended because the
    ///   app is exiting; if the install aborts before termination (`.cancelled` / `.failed`) the
    ///   enqueues are resumed so the user can keep working.
    private func runGatedInstall(_ release: GitHubReleaseInfo) async -> UpdateInstallResolution {
        let gate: UpdatePreInstallGate = { [weak self] in
            guard let self else { return false }
            if let atomicSuspendIfIdle = self.atomicSuspendIfIdleHandler {
                // Production (real TransferQueueEngine): one atomic handshake covers pending
                // admitted enqueues, active jobs, conflict prompts and both suspension flags.
                return await atomicSuspendIfIdle()
            }
            guard !self.currentActivity().hasBlockingActivity else { return false }
            self.suspendEnqueuesHandler()
            return true
        }

        let outcome = await installHandler(release, gate)
        switch outcome {
        case .launched:
            // The replacement script is running and the app is about to terminate: keep rejecting
            // new enqueues until the process exits.
            return .proceeded
        case .deferredForTransfers:
            // Gate held: the manager did not launch or terminate. Resume defensively in case an
            // earlier attempt in this coordinator suspended enqueues and then aborted.
            resumeEnqueuesHandler()
            return .needsUserDecision(currentActivity())
        case .cancelled, .failed:
            // Install aborted before termination: let the user enqueue transfers again.
            resumeEnqueuesHandler()
            return .proceeded
        }
    }
}

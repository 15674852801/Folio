import AppKit
import FolioCore
import FolioTransfer
import FolioTerminalAndSystem
@testable import FolioApp
import Foundation
import Testing

// MARK: - P2-12 Regression: update install/restart must coordinate with active transfers
//
// Installing an in-app update replaces Folio.app and terminates the running process. Any
// running/queued/paused transfer — or a job blocked on a conflict prompt — would be interrupted.
// `UpdateRestartCoordinator` must:
//   * never invoke the install handler while the transfer queue is active;
//   * surface the wait / cancel-and-update / postpone choices to the UI;
//   * only release the install after the queue has actually drained, and for the cancel path
//     only after cancellation + cleanup completed;
//   * never install when draining/cancellation fails or the user postpones.

@Suite("Update restart coordination with active transfers (P2-12)")
@MainActor
final class UpdateRestartCoordinationTests {

    private func makeRelease(tag: String = "v9.9.9") -> GitHubReleaseInfo {
        GitHubReleaseInfo(
            id: 9001,
            tagName: tag,
            version: SemanticVersion(parsing: tag)!,
            title: "Folio \(tag)",
            releaseNotes: "## Notes",
            publishedAt: Date(),
            htmlURL: URL(string: "https://github.com/15674852801/Folio/releases/tag/\(tag)")!,
            isPrerelease: false,
            assets: []
        )
    }

    /// Small reference box so escaping @MainActor closures can mutate shared test state.
    private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    // MARK: - Coordinator state machine

    @Test("P2-12: no active transfer lets the install flow proceed immediately")
    func idleQueueProceedsImmediately() async {
        let activity = Box(UpdateRestartTransferActivity.idle)
        let events = Box<[String]>([])
        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: { events.value.append("wait"); return true },
            cancelTransfers: { events.value.append("cancel"); return true },
            install: { _ in events.value.append("install") }
        )

        let result = await coordinator.requestInstall(makeRelease())

        #expect(result == .proceeded)
        #expect(events.value == ["install"])
    }

    @Test("P2-12: active transfer blocks install and surfaces wait/cancel/postpone decision")
    func activeTransferBlocksInstall() async {
        let active = UpdateRestartTransferActivity(
            activeJobCount: 2,
            runningJobCount: 1,
            pausedJobCount: 1,
            activeJobTitles: ["复制 2 项到「目标」", "移动 1 项到「归档」"]
        )
        let activity = Box(active)
        let events = Box<[String]>([])
        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: { events.value.append("wait"); return true },
            cancelTransfers: { events.value.append("cancel"); return true },
            install: { _ in events.value.append("install") }
        )

        let release = makeRelease()
        let first = await coordinator.requestInstall(release)

        // Must be intercepted: no install, no wait/cancel side effects before the user chooses.
        #expect(first == .needsUserDecision(active))
        #expect(events.value.isEmpty)

        // "暂不更新" leaves transfers untouched and never installs.
        let postponed = await coordinator.resolve(.postpone, release: release)
        #expect(postponed == .postponed)
        #expect(events.value.isEmpty)

        // A second click while still active is still intercepted.
        let second = await coordinator.requestInstall(release)
        #expect(second == .needsUserDecision(active))
        #expect(events.value.isEmpty)
    }

    @Test("P2-12: waiting path waits for queue to drain before install")
    func waitChoiceWaitsThenInstalls() async {
        let activity = Box(UpdateRestartTransferActivity(activeJobCount: 1, runningJobCount: 1, activeJobTitles: ["复制 1 项"]))
        let events = Box<[String]>([])
        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: {
                events.value.append("wait-start")
                activity.value = .idle
                events.value.append("wait-end")
                return true
            },
            cancelTransfers: { events.value.append("cancel"); return true },
            install: { _ in events.value.append("install") }
        )

        let release = makeRelease()
        let preflight = await coordinator.requestInstall(release)
        #expect(preflight == .needsUserDecision(activity.value))

        let result = await coordinator.resolve(.waitForTransfers, release: release)

        #expect(result == .proceeded)
        #expect(events.value == ["wait-start", "wait-end", "install"])
    }

    @Test("P2-12: cancel path cancels + waits for cleanup before install is allowed")
    func cancelChoiceCancelsAndWaitsBeforeInstall() async {
        let activity = Box(UpdateRestartTransferActivity(activeJobCount: 1, conflictWaitingJobCount: 1, activeJobTitles: ["复制 1 项"]))
        let events = Box<[String]>([])
        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: { events.value.append("wait"); return true },
            cancelTransfers: {
                events.value.append("cancel-start")
                // Simulate async queue cancellation + cleanup; queue stays active until done.
                activity.value = .idle
                events.value.append("cancel-cleanup-finished")
                return true
            },
            install: { _ in events.value.append("install") }
        )

        let release = makeRelease()
        let preflight = await coordinator.requestInstall(release)
        #expect(preflight == .needsUserDecision(activity.value))

        let result = await coordinator.resolve(.cancelTransfersAndUpdate, release: release)

        #expect(result == .proceeded)
        #expect(events.value == ["cancel-start", "cancel-cleanup-finished", "install"])
        #expect(activity.value == .idle)
    }

    @Test("P2-12: wait path reports blocked and never installs if queue does not drain")
    func waitFailureBlocksInstall() async {
        let stillActive = UpdateRestartTransferActivity(activeJobCount: 1, runningJobCount: 1, activeJobTitles: ["复制 1 项"])
        let activity = Box(stillActive)
        let events = Box<[String]>([])
        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: { events.value.append("wait-timeout"); return false },
            cancelTransfers: { events.value.append("cancel"); return true },
            install: { _ in events.value.append("install") }
        )

        let release = makeRelease()
        _ = await coordinator.requestInstall(release)
        let result = await coordinator.resolve(.waitForTransfers, release: release)

        guard case .blocked(let snapshot, let reason) = result else {
            Issue.record("Expected blocked resolution, got \(result)")
            return
        }
        #expect(snapshot == stillActive)
        #expect(reason.contains("暂缓"))
        #expect(events.value == ["wait-timeout"])
        #expect(!events.value.contains("install"))
    }

    @Test("P2-12: wait path hands control back instead of hanging on a conflict-blocked transfer")
    func waitOnConflictIsBlockedWithGuidance() async {
        let conflictWaiting = UpdateRestartTransferActivity(
            activeJobCount: 1,
            conflictWaitingJobCount: 1,
            hasActiveConflictPrompt: true,
            activeJobTitles: ["复制 1 项"]
        )
        let activity = Box(conflictWaiting)
        let events = Box<[String]>([])
        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: { events.value.append("wait-conflict"); return false },
            cancelTransfers: { events.value.append("cancel"); return true },
            install: { _ in events.value.append("install") }
        )

        let release = makeRelease()
        _ = await coordinator.requestInstall(release)
        let result = await coordinator.resolve(.waitForTransfers, release: release)

        guard case .blocked(let snapshot, let reason) = result else {
            Issue.record("Expected blocked resolution, got \(result)")
            return
        }
        #expect(snapshot == conflictWaiting)
        #expect(reason.contains("冲突"))
        #expect(reason.contains("暂缓"))
        #expect(events.value == ["wait-conflict"])
        #expect(!events.value.contains("install"))
    }

    @Test("P2-12: cancel path reports blocked and never installs if queue remains active after cancel")
    func cancelFailureBlocksInstall() async {
        let stuck = UpdateRestartTransferActivity(activeJobCount: 1, conflictWaitingJobCount: 1, hasActiveConflictPrompt: true, activeJobTitles: ["复制 1 项"])
        let activity = Box(stuck)
        let events = Box<[String]>([])
        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: { events.value.append("wait"); return true },
            cancelTransfers: { events.value.append("cancel-timeout"); return false },
            install: { _ in events.value.append("install") }
        )

        let release = makeRelease()
        _ = await coordinator.requestInstall(release)
        let result = await coordinator.resolve(.cancelTransfersAndUpdate, release: release)

        guard case .blocked(let snapshot, let reason) = result else {
            Issue.record("Expected blocked resolution, got \(result)")
            return
        }
        #expect(snapshot == stuck)
        #expect(reason.contains("暂缓"))
        #expect(events.value == ["cancel-timeout"])
        #expect(!events.value.contains("install"))

        // Even if the queue later happens to be empty, a failed cancel must not retroactively install.
        activity.value = .idle
        #expect(events.value == ["cancel-timeout"])
    }

    @Test("P2-12: activity snapshot classifies running/queued/paused/conflict jobs and tracks conflict prompts")
    func activitySnapshotClassification() {
        let snapshot = UpdateRestartTransferActivity(
            activeJobCount: 4,
            runningJobCount: 1,
            queuedJobCount: 1,
            pausedJobCount: 1,
            conflictWaitingJobCount: 1,
            activeJobTitles: ["运行", "排队", "暂停", "冲突"]
        )
        #expect(snapshot.hasBlockingActivity)
        #expect(snapshot.summaryText.contains("运行中 1"))
        #expect(snapshot.summaryText.contains("排队中 1"))
        #expect(snapshot.summaryText.contains("已暂停 1"))
        #expect(snapshot.summaryText.contains("等待冲突处理 1"))
        #expect(snapshot.summaryText.contains("运行"))

        let promptOnly = UpdateRestartTransferActivity(
            activeJobCount: 0,
            hasActiveConflictPrompt: true
        )
        #expect(promptOnly.hasBlockingActivity, "an unresolved conflict prompt alone must block restart")
        #expect(promptOnly.summaryText.contains("等待冲突决议"))

        #expect(!UpdateRestartTransferActivity.idle.hasBlockingActivity)
    }

    // MARK: - Real TransferQueueEngine integration

    @Test("P2-12: with a real active TransferQueueEngine, install waits for cancel + queue cleanup")
    func realEngineCancelAndUpdateDrainsQueueBeforeInstall() async throws {
        let tempRoot = try makeUniqueTempDir("UpdateRestartCoord-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let destination = tempRoot.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let router = VFSRouter(registerDefaults: false)
        let localProvider = LocalFileProvider()
        let remoteProvider = BlockingReadProvider()
        router.register(localProvider)
        router.register(remoteProvider)

        let cutboard = CutboardState(pasteboard: NSPasteboard.withUniqueName())
        let undoManager = UndoTransactionManager(router: router)
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: undoManager,
            cutboard: cutboard,
            maxConcurrentJobs: 1
        )

        let sourceURI = FileURI.remote(scheme: .sftp, host: "mock-host", path: "/big.bin")
        let destinationURI = FileURI.fileURL(destination)
        let jobID = try #require(engine.enqueueCopy(sources: [sourceURI], to: destinationURI))

        let becameActive = await waitForCondition(timeout: 5) {
            engine.activeJobs.contains { $0.id == jobID && ($0.status == .running || $0.status == .preparing) }
        }
        #expect(becameActive, "the blocking source read should keep the copy job active")
        #expect(engine.hasActiveJobs)

        let events = Box<[String]>([])
        let sawActiveAtInstall = Box(true)
        let coordinator = UpdateRestartCoordinator(
            transferEngine: engine,
            waitTimeout: 5,
            cancelTimeout: 5,
            pollInterval: 0.02,
            install: { [engine] _ in
                events.value.append("install")
                sawActiveAtInstall.value = engine.hasActiveJobs
            }
        )

        let release = makeRelease()
        let releaseURI = destinationURI
        _ = releaseURI

        let preflight = await coordinator.requestInstall(release)
        guard case .needsUserDecision(let activity) = preflight else {
            Issue.record("Expected needsUserDecision while a real job is active, got \(preflight)")
            return
        }
        #expect(activity.activeJobCount >= 1)
        #expect(events.value.isEmpty, "install must not run before the user resolves the active transfer")
        #expect(engine.hasActiveJobs)

        let resolution = await coordinator.resolve(.cancelTransfersAndUpdate, release: release)
        #expect(resolution == .proceeded)
        #expect(events.value == ["install"])
        #expect(sawActiveAtInstall.value == false, "install must only start after the queue is fully drained")
        #expect(!engine.hasActiveJobs)

        _ = jobID
        _ = router
    }

    // MARK: - R2-14: deferred install / final pre-install gate

    @Test("R2-14: install deferred during download re-prompts, and waiting drains then passes the final gate with enqueues quiesced")
    func deferredInstallRePromptsAndPassesGateAfterWait() async {
        let transferStartedDuringDownload = UpdateRestartTransferActivity(
            activeJobCount: 1,
            runningJobCount: 1,
            activeJobTitles: ["复制 1 项"]
        )
        let activity = Box(UpdateRestartTransferActivity.idle)
        let events = Box<[String]>([])
        let attempts = Box(0)
        let gateResults = Box<[Bool]>([])

        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: {
                events.value.append("wait-start")
                activity.value = .idle
                events.value.append("wait-end")
                return true
            },
            cancelTransfers: { events.value.append("cancel"); return true },
            suspendEnqueues: { events.value.append("suspend") },
            resumeEnqueues: { events.value.append("resume") },
            install: { _, gate in
                attempts.value += 1
                events.value.append("install-\(attempts.value)-start")
                if attempts.value == 1 {
                    // A transfer starts while the update is downloading (sheet closed / user action).
                    activity.value = transferStartedDuringDownload
                }
                let allowed = await gate()
                gateResults.value.append(allowed)
                events.value.append("gate-\(allowed)")
                return allowed ? .launched : .deferredForTransfers
            }
        )

        let release = makeRelease()
        let first = await coordinator.requestInstall(release)
        #expect(first == .needsUserDecision(transferStartedDuringDownload))
        #expect(gateResults.value == [false])
        // Gate held after download: no launch, no suspension, transfers untouched; the manager
        // already deferred, so the coordinator hands the activity back for re-prompting.
        #expect(events.value == ["install-1-start", "gate-false", "resume"])
        #expect(!events.value.contains("suspend"))
        #expect(activity.value == transferStartedDuringDownload)

        // User chooses "wait": queue drains, install re-runs, the fresh gate passes and suspends
        // new enqueues before the handler can launch/terminate.
        let second = await coordinator.resolve(.waitForTransfers, release: release)
        #expect(second == .proceeded)
        #expect(gateResults.value == [false, true])
        #expect(events.value == [
            "install-1-start", "gate-false", "resume",
            "wait-start", "wait-end",
            "install-2-start", "suspend", "gate-true"
        ])
        #expect(attempts.value == 2)
        #expect(activity.value == .idle)
    }

    @Test("R2-14: postponing after a deferred install never proceeds or suspends and leaves transfers untouched")
    func deferredInstallPostponeLeavesTransfersUntouched() async {
        let active = UpdateRestartTransferActivity(activeJobCount: 1, runningJobCount: 1, activeJobTitles: ["复制 1 项"])
        let activity = Box(UpdateRestartTransferActivity.idle)
        let events = Box<[String]>([])

        let coordinator = UpdateRestartCoordinator(
            activity: { activity.value },
            waitForTransfers: { events.value.append("wait"); return true },
            cancelTransfers: { events.value.append("cancel"); return true },
            suspendEnqueues: { events.value.append("suspend") },
            resumeEnqueues: { events.value.append("resume") },
            install: { _, gate in
                events.value.append("install")
                activity.value = active
                let allowed = await gate()
                events.value.append("gate-\(allowed)")
                return allowed ? .launched : .deferredForTransfers
            }
        )

        let release = makeRelease()
        let first = await coordinator.requestInstall(release)
        #expect(first == .needsUserDecision(active))
        #expect(activity.value == active)

        let postponed = await coordinator.resolve(.postpone, release: release)
        #expect(postponed == .postponed)
        #expect(events.value == ["install", "gate-false", "resume"])
        #expect(!events.value.contains("suspend"))
        #expect(activity.value == active, "postpone must leave the active transfer untouched")
    }

    @Test("R2-14: conflict-waiting that appears during download re-prompts; wait returns blocked guidance and cancel drains then installs")
    func deferredInstallConflictDuringDownload() async {
        let conflict = UpdateRestartTransferActivity(
            activeJobCount: 1,
            conflictWaitingJobCount: 1,
            hasActiveConflictPrompt: true,
            activeJobTitles: ["复制 1 项"]
        )

        // --- Wait on a conflict-blocked transfer returns blocked with guidance (no second install) ---
        do {
            let activity = Box(UpdateRestartTransferActivity.idle)
            let events = Box<[String]>([])
            let attempts = Box(0)
            let coordinator = UpdateRestartCoordinator(
                activity: { activity.value },
                waitForTransfers: { events.value.append("wait-conflict"); return false },
                cancelTransfers: { events.value.append("cancel"); return true },
                suspendEnqueues: { events.value.append("suspend") },
                resumeEnqueues: { events.value.append("resume") },
                install: { _, gate in
                    attempts.value += 1
                    events.value.append("install-\(attempts.value)")
                    if attempts.value == 1 {
                        activity.value = conflict
                        let allowed = await gate()
                        events.value.append("gate-\(allowed)")
                        return allowed ? .launched : .deferredForTransfers
                    }
                    return .launched
                }
            )

            let release = makeRelease()
            let first = await coordinator.requestInstall(release)
            #expect(first == .needsUserDecision(conflict))

            let waited = await coordinator.resolve(.waitForTransfers, release: release)
            guard case .blocked(let snapshot, let reason) = waited else {
                Issue.record("Expected blocked resolution for conflict-blocked wait, got \(waited)")
                return
            }
            #expect(snapshot == conflict)
            #expect(reason.contains("冲突"))
            #expect(reason.contains("暂缓"))
            #expect(attempts.value == 1, "a blocked wait must not re-run the install handler")
            #expect(!events.value.contains("suspend"))
            #expect(!events.value.contains("install-2"))
            #expect(activity.value == conflict)
        }

        // --- Cancel drains the conflict-blocked transfer, then install re-runs and passes the gate ---
        do {
            let activity = Box(UpdateRestartTransferActivity.idle)
            let events = Box<[String]>([])
            let attempts = Box(0)
            let coordinator = UpdateRestartCoordinator(
                activity: { activity.value },
                waitForTransfers: { events.value.append("wait"); return true },
                cancelTransfers: {
                    events.value.append("cancel-start")
                    activity.value = .idle
                    events.value.append("cancel-end")
                    return true
                },
                suspendEnqueues: { events.value.append("suspend") },
                resumeEnqueues: { events.value.append("resume") },
                install: { _, gate in
                    attempts.value += 1
                    events.value.append("install-\(attempts.value)")
                    if attempts.value == 1 {
                        activity.value = conflict
                    }
                    let allowed = await gate()
                    events.value.append("gate-\(allowed)")
                    return allowed ? .launched : .deferredForTransfers
                }
            )

            let release = makeRelease()
            let first = await coordinator.requestInstall(release)
            #expect(first == .needsUserDecision(conflict))

            let cancelled = await coordinator.resolve(.cancelTransfersAndUpdate, release: release)
            #expect(cancelled == .proceeded)
            #expect(attempts.value == 2)
            #expect(events.value == [
                "install-1", "gate-false", "resume",
                "cancel-start", "cancel-end",
                "install-2", "suspend", "gate-true"
            ])
            #expect(activity.value == .idle)
        }
    }

    @Test("R2-14: a passing gate suspends enqueues before launch; aborting or cancelling resumes them, launching keeps them suspended")
    func gatePassQuiescesAndAbortResumes() async {
        // --- Install fails after the gate passed: enqueues resume ---
        do {
            let events = Box<[String]>([])
            let coordinator = UpdateRestartCoordinator(
                activity: { .idle },
                waitForTransfers: { true },
                cancelTransfers: { true },
                suspendEnqueues: { events.value.append("suspend") },
                resumeEnqueues: { events.value.append("resume") },
                install: { _, gate in
                    events.value.append("install-start")
                    let allowed = await gate()
                    events.value.append("gate-\(allowed)")
                    events.value.append("launch-failed")
                    return .failed("simulated launch failure")
                }
            )
            let result = await coordinator.requestInstall(makeRelease())
            #expect(result == .proceeded)
            #expect(events.value == ["install-start", "suspend", "gate-true", "launch-failed", "resume"])
        }

        // --- Install cancelled before launch: enqueues resume ---
        do {
            let events = Box<[String]>([])
            let coordinator = UpdateRestartCoordinator(
                activity: { .idle },
                waitForTransfers: { true },
                cancelTransfers: { true },
                suspendEnqueues: { events.value.append("suspend") },
                resumeEnqueues: { events.value.append("resume") },
                install: { _, gate in
                    _ = await gate()
                    events.value.append("cancelled")
                    return .cancelled
                }
            )
            let result = await coordinator.requestInstall(makeRelease())
            #expect(result == .proceeded)
            #expect(events.value == ["suspend", "cancelled", "resume"])
        }

        // --- Launched: enqueues stay suspended because the process is about to exit ---
        do {
            let events = Box<[String]>([])
            let coordinator = UpdateRestartCoordinator(
                activity: { .idle },
                waitForTransfers: { true },
                cancelTransfers: { true },
                suspendEnqueues: { events.value.append("suspend") },
                resumeEnqueues: { events.value.append("resume") },
                install: { _, gate in
                    let allowed = await gate()
                    events.value.append("gate-\(allowed)")
                    return .launched
                }
            )
            let result = await coordinator.requestInstall(makeRelease())
            #expect(result == .proceeded)
            #expect(events.value == ["suspend", "gate-true"])
        }
    }

    // MARK: - R2-14: real TransferQueueEngine deferral/quiesce

    @Test("R2-14: with a real TransferQueueEngine, a transfer started during download defers the install; re-run after cancel quiesces new enqueues before launch")
    func realEngineDeferredInstallQuiescesOnRerun() async throws {
        let tempRoot = try makeUniqueTempDir("UpdateRestartR2-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let destination = tempRoot.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(BlockingReadProvider())
        let cutboard = CutboardState(pasteboard: NSPasteboard.withUniqueName())
        let undoManager = UndoTransactionManager(router: router)
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: undoManager,
            cutboard: cutboard,
            maxConcurrentJobs: 1
        )

        let sourceURI = FileURI.remote(scheme: .sftp, host: "mock-host", path: "/big.bin")
        let destinationURI = FileURI.fileURL(destination)

        let events = Box<[String]>([])
        let gateResults = Box<[Bool]>([])
        let attempts = Box(0)
        let suspendedAtGate = Box(false)
        let rejectedDuringExit = Box(0)

        let coordinator = UpdateRestartCoordinator(
            transferEngine: engine,
            waitTimeout: 5,
            cancelTimeout: 5,
            pollInterval: 0.02,
            install: { [engine] _, gate in
                attempts.value += 1
                events.value.append("install-\(attempts.value)")
                if attempts.value == 1 {
                    // A transfer starts while the update is downloading.
                    _ = engine.enqueueCopy(sources: [sourceURI], to: destinationURI)
                    let active = await waitForCondition(timeout: 5) { engine.hasActiveJobs }
                    events.value.append("transfer-active-\(active)")
                }
                let allowed = await gate()
                gateResults.value.append(allowed)
                events.value.append("gate-\(allowed)")
                if allowed {
                    suspendedAtGate.value = engine.newEnqueuesSuspendedForRelaunch
                    // New work requested during the final exit window is rejected, not scheduled.
                    _ = engine.enqueueCopy(sources: [sourceURI], to: destinationURI)
                    rejectedDuringExit.value = engine.rejectedEnqueueCount
                }
                return allowed ? .launched : .deferredForTransfers
            }
        )

        let release = makeRelease()
        // Preflight is idle, so the handler starts ("download"); the transfer appears before the gate.
        let first = await coordinator.requestInstall(release)
        guard case .needsUserDecision(let activity) = first else {
            Issue.record("Expected needsUserDecision after deferred install, got \(first)")
            return
        }
        #expect(activity.activeJobCount >= 1)
        #expect(gateResults.value == [false])
        #expect(events.value == ["install-1", "transfer-active-true", "gate-false"])
        #expect(!engine.newEnqueuesSuspendedForRelaunch, "a held gate must not suspend enqueues")
        #expect(engine.rejectedEnqueueCount == 0)
        #expect(engine.hasActiveJobs)

        // User chooses "cancel transfers and update": queue drains, install re-runs and the gate
        // passes, suspending new enqueues BEFORE the handler can launch/terminate.
        let second = await coordinator.resolve(.cancelTransfersAndUpdate, release: release)
        #expect(second == .proceeded)
        #expect(attempts.value == 2)
        #expect(gateResults.value == [false, true])
        #expect(suspendedAtGate.value, "gate pass must suspend new enqueues before launch")
        #expect(rejectedDuringExit.value == 1)
        #expect(engine.newEnqueuesSuspendedForRelaunch)
        #expect(!engine.isAcceptingNewEnqueues)
        #expect(!engine.hasActiveJobs)
    }

    @Test("R2-14: with a real TransferQueueEngine, enqueues resume when a gated install aborts before termination")
    func realEngineAbortResumesEnqueues() async throws {
        let tempRoot = try makeUniqueTempDir("UpdateRestartR2Abort-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let destination = tempRoot.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let sourceDir = tempRoot.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let sourceURL = sourceDir.appendingPathComponent("payload.txt")
        try Data("quiesce-resume-payload".utf8).write(to: sourceURL)

        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: nil,
            maxConcurrentJobs: 1
        )

        let events = Box<[String]>([])
        let suspendedAtGate = Box(false)
        let coordinator = UpdateRestartCoordinator(
            transferEngine: engine,
            waitTimeout: 2,
            cancelTimeout: 2,
            pollInterval: 0.02,
            install: { [engine] _, gate in
                let allowed = await gate()
                events.value.append("gate-\(allowed)")
                if allowed {
                    suspendedAtGate.value = engine.newEnqueuesSuspendedForRelaunch
                    events.value.append("suspended-\(engine.newEnqueuesSuspendedForRelaunch)")
                    // Simulate the replacement script failing to launch after the gate passed.
                    return .failed("simulated replacement launch failure")
                }
                return .deferredForTransfers
            }
        )

        let result = await coordinator.requestInstall(makeRelease())
        #expect(result == .proceeded)
        #expect(events.value == ["gate-true", "suspended-true"])
        #expect(suspendedAtGate.value)
        // Aborted before termination: enqueues are accepted again.
        #expect(!engine.newEnqueuesSuspendedForRelaunch)
        #expect(engine.isAcceptingNewEnqueues)

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [FileURI.fileURL(sourceURL)],
            destinationDirectory: FileURI.fileURL(destination)
        ))
        let completed = await engine.waitForJob(jobID)
        #expect(completed?.status == .completed)
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("payload.txt").path))
    }

    // MARK: - R3-15: atomic engine gate wiring

    @Test("R3-15: coordinator pre-install gate uses the atomic engine gate and defers when a sync enqueue is admitted immediately before the gate")
    func coordinatorAtomicGateDefersForPendingAdmittedEnqueue() async throws {
        let tempRoot = try makeUniqueTempDir("UpdateRestartR3Gate-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let destination = tempRoot.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        router.register(BlockingReadProvider())
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: nil,
            maxConcurrentJobs: 1
        )

        let sourceURI = FileURI.remote(scheme: .sftp, host: "mock-host", path: "/big.bin")
        let destinationURI = FileURI.fileURL(destination)

        let events = Box<[String]>([])
        let gateResults = Box<[Bool]>([])
        let attempts = Box(0)
        let suspendedAtGate = Box(false)

        let coordinator = UpdateRestartCoordinator(
            transferEngine: engine,
            waitTimeout: 5,
            cancelTimeout: 5,
            pollInterval: 0.02,
            install: { [engine] _, gate in
                attempts.value += 1
                events.value.append("install-\(attempts.value)")
                if attempts.value == 1 {
                    // Admit a sync enqueue in the same MainActor turn as the final gate: the job is
                    // admitted-but-not-registered (or already active) when the atomic gate runs.
                    let admittedID = engine.enqueueCopy(sources: [sourceURI], to: destinationURI)
                    events.value.append("admitted-\(admittedID != nil)")
                }
                let allowed = await gate()
                gateResults.value.append(allowed)
                events.value.append("gate-\(allowed)")
                if allowed {
                    suspendedAtGate.value = engine.newEnqueuesSuspendedForRelaunch
                }
                return allowed ? .launched : .deferredForTransfers
            }
        )

        let release = makeRelease()
        let first = await coordinator.requestInstall(release)
        guard case .needsUserDecision = first else {
            Issue.record("Expected needsUserDecision when a sync enqueue is admitted immediately before the gate, got \(first)")
            return
        }
        #expect(gateResults.value == [false], "the atomic gate must refuse while the admitted enqueue is pending/active")
        #expect(events.value == ["install-1", "admitted-true", "gate-false"])
        #expect(!engine.newEnqueuesSuspendedForRelaunch, "a held gate must not leave the MainActor gate suspended")
        #expect(engine.rejectedEnqueueCount == 0)

        // The admitted job is still processed (the gate refusal only defers the install).
        let active = await waitForCondition(timeout: 5) { engine.hasActiveJobs }
        #expect(active, "the job admitted before the gate must still be scheduled")

        // Cancel + drain, then re-run: the atomic gate passes and suspends both gates before launch.
        let second = await coordinator.resolve(.cancelTransfersAndUpdate, release: release)
        #expect(second == .proceeded)
        #expect(attempts.value == 2)
        #expect(gateResults.value == [false, true])
        #expect(suspendedAtGate.value, "gate pass must suspend new enqueues before launch")
        #expect(engine.newEnqueuesSuspendedForRelaunch)
        #expect(await engine.actor.isEnqueuesSuspendedForRelaunch)
        #expect(!engine.hasActiveJobs)
        // Post-gate enqueue returns nil: no fake UUID and nothing scheduled during the exit window.
        #expect(engine.enqueueCopy(sources: [sourceURI], to: destinationURI) == nil)
        #expect(engine.rejectedEnqueueCount == 1)
    }

    // MARK: - R2-14: UpdateSheet presentation state / wiring

    @Test("R2-14: UpdateSheet presentation state re-presents the wait/cancel/postpone dialog when an install defers after download")
    func sheetPresentationStateRePromptsOnDeferral() {
        let release = makeRelease(tag: "v9.9.9")
        let activity = UpdateRestartTransferActivity(
            activeJobCount: 2,
            runningJobCount: 1,
            conflictWaitingJobCount: 1,
            hasActiveConflictPrompt: true,
            activeJobTitles: ["复制 2 项"]
        )
        var state = UpdateCoordinationPresentationState()

        // Deferral after download -> the dialog re-appears for the same release.
        state.apply(.needsUserDecision(activity), release: release)
        #expect(state.isShowingTransferCoordinationDialog)
        #expect(state.pendingInstallRelease == release)
        #expect(state.coordinationActivity == activity)
        #expect(state.coordinationNotice == nil)

        // A second deferral (queue still busy after waiting) re-presents the dialog again.
        state.apply(.needsUserDecision(activity), release: release)
        #expect(state.isShowingTransferCoordinationDialog)

        // "暂不更新": dialog closes, transfers untouched, notice explains the postpone.
        state.apply(.postponed, release: release)
        #expect(!state.isShowingTransferCoordinationDialog)
        #expect(state.pendingInstallRelease == nil)
        #expect(state.coordinationNotice?.contains("已暂缓") == true)

        // Blocked wait: dialog closes and the coordinator's guidance is shown.
        state.apply(.blocked(activity, reason: "存在等待冲突处理的传输任务，需先处理冲突决议后才能继续更新。"), release: release)
        #expect(!state.isShowingTransferCoordinationDialog)
        #expect(state.coordinationActivity == activity)
        #expect(state.pendingInstallRelease == nil)
        #expect(state.coordinationNotice?.contains("冲突") == true)

        // Proceeded: everything cleared.
        state.apply(.proceeded, release: release)
        #expect(!state.isShowingTransferCoordinationDialog)
        #expect(state.coordinationActivity == nil)
        #expect(state.pendingInstallRelease == nil)
        #expect(state.coordinationNotice == nil)
    }

    @Test("R2-14: UpdateSheet wires the pre-install gate into the coordinator, re-presents through the shared state and keeps the 3 choices")
    func updateSheetSourceWiring() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/Views/UpdateSheet.swift"),
            encoding: .utf8
        )

        // Gate is passed from the coordinator into the real manager.
        #expect(source.contains("await updateManager.downloadAndInstallUpdate(release, preInstallGate: preInstallGate)"))
        #expect(source.contains("install: { [updateManager] release, preInstallGate in"))
        // Coordinator result drives the dialog/notice through the testable presentation state.
        #expect(source.contains("coordination.apply(result, release: release)"))
        #expect(source.contains("isPresented: $coordination.isShowingTransferCoordinationDialog"))
        #expect(source.contains("presenting: coordination.pendingInstallRelease"))
        // The three coordination choices remain available.
        #expect(source.contains("等待传输完成后再更新"))
        #expect(source.contains("取消传输并立即更新"))
        #expect(source.contains("暂不更新"))
    }
}

// MARK: - Blocking SFTP-like provider for the real queue integration test

private final class BlockingReadProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme = .sftp
    let capabilities: ProviderCapabilities = .remoteFull

    private let payload = Data(repeating: 0x41, count: 4096)

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let items: [FileItem]
        if uri.path == "/" || uri.path.isEmpty {
            items = [
                FileItem(
                    uri: FileURI.remote(scheme: .sftp, host: uri.host ?? "mock-host", path: "/big.bin"),
                    name: "big.bin",
                    kind: .regularFile,
                    size: Int64(payload.count)
                )
            ]
        } else {
            items = []
        }
        return AsyncThrowingStream { continuation in
            if !items.isEmpty { continuation.yield(items) }
            continuation.finish()
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        if uri.path == "/big.bin" {
            return FileItem(
                uri: uri,
                name: "big.bin",
                kind: .regularFile,
                size: Int64(payload.count)
            )
        }
        if uri.path == "/" || uri.path.isEmpty {
            return FileItem(uri: uri, name: "/", kind: .folder)
        }
        throw VFSError.notFound(uri)
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        guard uri.path == "/big.bin" else { throw VFSError.notFound(uri) }
        return BlockingReadStream(payload: payload)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        throw VFSError.unsupportedOperation("read-only test provider")
    }

    func createDirectory(at uri: FileURI) async throws {}
    func move(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.unsupportedOperation("read-only test provider")
    }
    func trash(itemAt uri: FileURI) async throws {}
    func deletePermanently(itemAt uri: FileURI) async throws {}
}

private final class BlockingReadStream: FileReadStream, @unchecked Sendable {
    private let payload: Data
    let totalBytes: Int64?

    init(payload: Data) {
        self.payload = payload
        self.totalBytes = Int64(payload.count)
    }

    func read(maxLength: Int) async throws -> Data {
        // Suspend until the transfer task is cancelled; cancellation wakes Task.sleep and throws.
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return payload
    }

    func close() async throws {}
}

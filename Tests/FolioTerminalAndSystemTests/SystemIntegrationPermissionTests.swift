import Foundation
import Testing
@testable import FolioTerminalAndSystem

@Suite("SystemIntegrationManager Post-Update Permission Guidance Tests")
struct SystemIntegrationPermissionTests {

    private final class MutableProbeBox: @unchecked Sendable {
        var status: FullDiskAccessStatus
        init(_ status: FullDiskAccessStatus) { self.status = status }
    }

    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, cleanup: () -> Void) {
        let suiteName = "com.folio.tests.fda.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func makeTempTemplatesDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioFDATestTemplates-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeIdentity(
        version: String,
        build: String,
        hash: String,
        isAdHoc: Bool = true,
        bundlePath: String = "/Applications/Folio.app"
    ) -> AppBinaryIdentity {
        AppBinaryIdentity(
            version: version,
            build: build,
            fingerprint: "cdhash:\(hash)",
            isAdHocSigned: isAdHoc,
            bundlePath: bundlePath,
            isAppBundle: true
        )
    }

    @Test("Brand-new install without Full Disk Access does NOT trigger post-update prompt")
    @MainActor
    func freshInstallDeniedDoesNotPrompt() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v111 = makeIdentity(version: "1.1.1", build: "3", hash: "aaaa1111")
        let manager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v111
        )

        #expect(manager.fullDiskAccessStatus == .denied)
        #expect(manager.postUpdatePermissionPrompt == nil)
        #expect(manager.shouldPresentPostUpdatePermissionSheet == false)
        #expect(manager.needsPostUpdatePermissionAttention == false)
    }

    @Test("Rebooting the same binary identity never triggers a false post-update prompt")
    @MainActor
    func rebootWithSameIdentityNeverPrompts() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v111 = makeIdentity(version: "1.1.1", build: "3", hash: "aaaa1111")
        let firstRun = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v111
        )
        #expect(firstRun.hasFullDiskAccess == true)
        #expect(firstRun.postUpdatePermissionPrompt == nil)

        // Simulate reboot with same binary identity still granted
        let afterReboot = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v111
        )
        #expect(afterReboot.hasFullDiskAccess == true)
        #expect(afterReboot.postUpdatePermissionPrompt == nil)
        #expect(afterReboot.shouldPresentPostUpdatePermissionSheet == false)
    }

    @Test("In-app hot update from previously granted version triggers guided prompt when FDA becomes denied")
    @MainActor
    func inAppHotUpdateLossTriggersPromptAndRecoversWhenGranted() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v111 = makeIdentity(version: "1.1.1", build: "3", hash: "aaaa1111")
        let oldManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v111
        )
        #expect(oldManager.hasFullDiskAccess == true)

        // Simulate GitHubUpdateManager recording pre-update handoff just before relaunch
        oldManager.recordPendingInAppUpdate(fromVersion: "1.1.1", targetVersion: "1.2.0")

        // Relaunched as v1.2.0 with new ad-hoc CDHash -> macOS TCC denies FDA
        let probe = MutableProbeBox(.denied)
        let v120 = makeIdentity(version: "1.2.0", build: "4", hash: "bbbb2222")
        let newManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { probe.status },
            currentIdentity: v120
        )

        #expect(newManager.hasFullDiskAccess == false)
        #expect(newManager.shouldPresentPostUpdatePermissionSheet == true)
        #expect(newManager.needsPostUpdatePermissionAttention == true)

        let prompt = try #require(newManager.postUpdatePermissionPrompt)
        #expect(prompt.previousVersion == "1.1.1")
        #expect(prompt.currentVersion == "1.2.0")
        #expect(prompt.currentBuild == "4")
        #expect(prompt.triggeredByInAppUpdate == true)
        #expect(prompt.displayAppPath == "/Applications/Folio.app")

        // Repeated recheck while still denied preserves prompt state cleanly
        #expect(newManager.refreshFullDiskAccessStatus() == .denied)
        #expect(newManager.postUpdatePermissionPrompt == prompt)
        #expect(newManager.shouldPresentPostUpdatePermissionSheet == true)

        // Once user removes old entry and re-grants FDA, state clears completely
        probe.status = .granted
        #expect(newManager.refreshFullDiskAccessStatus() == .granted)
        #expect(newManager.hasFullDiskAccess == true)
        #expect(newManager.postUpdatePermissionPrompt == nil)
        #expect(newManager.shouldPresentPostUpdatePermissionSheet == false)
        #expect(newManager.needsPostUpdatePermissionAttention == false)
    }

    @Test("Manual DMG replacement (binary fingerprint change without in-app marker) triggers prompt when previously granted")
    @MainActor
    func manualDMGReplacementTriggersPrompt() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v111 = makeIdentity(version: "1.1.1", build: "3", hash: "aaaa1111")
        _ = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v111
        )

        // User manually dragged new v1.2.0 DMG into /Applications without going through in-app updater
        let v120 = makeIdentity(version: "1.2.0", build: "4", hash: "cccc3333")
        let manager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v120
        )

        let prompt = try #require(manager.postUpdatePermissionPrompt)
        #expect(prompt.previousVersion == "1.1.1")
        #expect(prompt.currentVersion == "1.2.0")
        #expect(prompt.triggeredByInAppUpdate == false)
        #expect(manager.shouldPresentPostUpdatePermissionSheet == true)
    }

    @Test("Updating when user NEVER granted Full Disk Access does NOT nag after update")
    @MainActor
    func updateWithoutPriorGrantDoesNotPrompt() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v111 = makeIdentity(version: "1.1.1", build: "3", hash: "aaaa1111")
        let oldManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v111
        )
        oldManager.recordPendingInAppUpdate(fromVersion: "1.1.1", targetVersion: "1.2.0")

        let v120 = makeIdentity(version: "1.2.0", build: "4", hash: "dddd4444")
        let newManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v120
        )

        #expect(newManager.postUpdatePermissionPrompt == nil)
        #expect(newManager.shouldPresentPostUpdatePermissionSheet == false)
        #expect(newManager.needsPostUpdatePermissionAttention == false)
    }

    @Test("Developer-ID signed update where FDA stays granted shows zero prompt and clears handoff marker")
    @MainActor
    func updateWithSurvivingPermissionShowsZeroPrompt() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v111 = makeIdentity(version: "1.1.1", build: "3", hash: "aaaa1111", isAdHoc: false)
        let oldManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v111
        )
        oldManager.recordPendingInAppUpdate(fromVersion: "1.1.1", targetVersion: "1.2.0")

        let v120 = makeIdentity(version: "1.2.0", build: "4", hash: "eeee5555", isAdHoc: false)
        let newManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v120
        )

        #expect(newManager.hasFullDiskAccess == true)
        #expect(newManager.postUpdatePermissionPrompt == nil)
        #expect(newManager.shouldPresentPostUpdatePermissionSheet == false)
        #expect(newManager.isCurrentBundleAdHocSigned == false)
    }

    @Test("Dismissing sheet suppresses auto-popup for the same version while keeping attention badge until re-granted")
    @MainActor
    func dismissSuppressesAutoPopupForSameVersionOnly() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v111 = makeIdentity(version: "1.1.1", build: "3", hash: "aaaa1111")
        _ = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v111
        )

        // Update to v1.2.0 -> sheet appears
        let v120 = makeIdentity(version: "1.2.0", build: "4", hash: "ffff6666")
        let firstV120 = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v120
        )
        #expect(firstV120.shouldPresentPostUpdatePermissionSheet == true)

        // User clicks "本次暂不提示"
        firstV120.dismissPostUpdatePermissionSheet()
        #expect(firstV120.shouldPresentPostUpdatePermissionSheet == false)
        #expect(firstV120.needsPostUpdatePermissionAttention == true)

        // Relaunching v1.2.0 again should NOT auto-pop sheet, while keeping badge/Settings guidance
        let secondV120 = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v120
        )
        #expect(secondV120.shouldPresentPostUpdatePermissionSheet == false)
        #expect(secondV120.needsPostUpdatePermissionAttention == true)
        #expect(secondV120.postUpdatePermissionPrompt?.previousVersion == "1.1.1")

        // Updating again to v1.2.1 should prompt anew for v1.2.1
        let v121 = makeIdentity(version: "1.2.1", build: "5", hash: "99997777")
        let firstV121 = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v121
        )
        #expect(firstV121.shouldPresentPostUpdatePermissionSheet == true)
        #expect(firstV121.postUpdatePermissionPrompt?.currentVersion == "1.2.1")
        #expect(firstV121.didDetectBinaryUpdateOnLaunch == true)
    }

    @Test("selectStaleDuplicatePIDs targets older duplicates and deleted-binary ghosts without harming current or unrelated instances")
    @MainActor
    func staleDuplicateInstanceFiltering() {
        let now = Date()
        let older = now.addingTimeInterval(-3600)
        let newer = now.addingTimeInterval(10)

        let candidates: [SystemIntegrationManager.RunningAppSnapshot] = [
            // Self -> never selected
            .init(pid: 200, launchDate: now, bundlePath: "/Applications/Folio.app", executablePath: "/Applications/Folio.app/Contents/MacOS/Folio", executableExistsOnDisk: true),
            // Stuck older instance at the same /Applications/Folio.app path -> selected even without update flag
            .init(pid: 101, launchDate: older, bundlePath: "/Applications/Folio.app", executablePath: "/Applications/Folio.app/Contents/MacOS/Folio", executableExistsOnDisk: true),
            // Ghost process whose executable was unlinked (.folio-backup-*) -> always selected
            .init(pid: 102, launchDate: older, bundlePath: "/Applications/Folio.app.folio-backup-999", executablePath: "/Applications/Folio.app.folio-backup-999/Contents/MacOS/Folio", executableExistsOnDisk: false),
            // Separate dev bundle on disk when no update was detected -> NOT selected
            .init(pid: 103, launchDate: older, bundlePath: "/tmp/Other/Folio.app", executablePath: "/tmp/Other/Folio.app/Contents/MacOS/Folio", executableExistsOnDisk: true),
            // Newer instance -> NOT selected
            .init(pid: 205, launchDate: newer, bundlePath: "/Applications/Folio.app", executablePath: "/Applications/Folio.app/Contents/MacOS/Folio", executableExistsOnDisk: true)
        ]

        let withoutUpdateFlag = SystemIntegrationManager.selectStaleDuplicatePIDs(
            currentPID: 200,
            currentLaunchDate: now,
            currentBundlePath: "/Applications/Folio.app",
            didDetectBinaryUpdate: false,
            candidates: candidates
        )
        #expect(Set(withoutUpdateFlag) == Set([101, 102]))

        let withUpdateFlag = SystemIntegrationManager.selectStaleDuplicatePIDs(
            currentPID: 200,
            currentLaunchDate: now,
            currentBundlePath: "/Applications/Folio.app",
            didDetectBinaryUpdate: true,
            candidates: candidates
        )
        #expect(Set(withUpdateFlag) == Set([101, 102, 103]))
    }

    @Test("Hardened replacement and relaunch scripts preserve .app inode, pass bash -n, and never use open -n")
    @MainActor
    func replacementAndRelaunchScriptsPreventDuplicateInstances() throws {
        let updateScript = GitHubUpdateManager.buildReplacementScript(
            targetPID: 98693,
            targetAppPath: "/Applications/Folio.app",
            newAppPath: "/tmp/FolioUpdate/Folio.app",
            stagingDirPath: "/tmp/FolioUpdate"
        )
        #expect(updateScript.contains("TARGET_PID=98693"))
        #expect(updateScript.contains("kill -TERM \"$TARGET_PID\""))
        #expect(updateScript.contains("kill -KILL \"$TARGET_PID\""))
        #expect(updateScript.contains("mv \"$TARGET_APP/Contents\" \"$BACKUP_CONTENTS\""))
        #expect(updateScript.contains("mv \"$NEW_APP/Contents\" \"$TARGET_APP/Contents\""))
        #expect(updateScript.contains("\"$LSREGISTER\" -f \"$TARGET_APP\""))
        #expect(updateScript.contains("\"$OPEN_BIN\" \"$TARGET_APP\""))
        #expect(!updateScript.contains("/usr/bin/open -n"))
        // Backup retention + launch liveness check + automatic rollback, with mockable env commands.
        #expect(updateScript.contains("launch_and_confirm_health"))
        #expect(updateScript.contains("process_is_alive"))
        #expect(updateScript.contains("\"$PS_BIN\" -axo pid=,command="))
        #expect(updateScript.contains("\"$TARGET_APP/Contents/MacOS/\"*)"))
        #expect(!updateScript.lowercased().contains("pgrep"))
        // Swap failure restores/relaunches the old app instead of exiting silently.
        #expect(updateScript.contains("FOLIO_UPDATE_SIMULATE_SWAP_FAILURE"))
        #expect(updateScript.contains("if [ -e \"$BACKUP_CONTENTS\" ] || [ -e \"$BACKUP_APP\" ]; then"))
        #expect(updateScript.contains("run_privileged rollback"))
        #expect(updateScript.contains("run_privileged cleanup"))
        #expect(updateScript.contains("FOLIO_UPDATE_OPEN_BIN"))
        #expect(updateScript.contains("FOLIO_UPDATE_PS_BIN"))
        #expect(updateScript.contains("FOLIO_UPDATE_LSREGISTER_BIN"))
        #expect(updateScript.contains("FOLIO_UPDATE_HEALTH_SECONDS"))

        let relaunchScript = SystemIntegrationManager.buildRelaunchScript(
            targetPID: 32536,
            appPath: "/Applications/Folio.app"
        )
        #expect(relaunchScript.contains("TARGET_PID=32536"))
        #expect(relaunchScript.contains("kill -TERM \"$TARGET_PID\""))
        #expect(relaunchScript.contains("/usr/bin/open \"$APP_PATH\""))
        #expect(!relaunchScript.contains("/usr/bin/open -n"))

        // Verify both generated scripts pass `bash -n` syntax validation cleanly.
        let tempDir = try UpdateAuditFixtures.makeTempDir("ScriptSyntax")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        for (name, script) in [("update.sh", updateScript), ("relaunch.sh", relaunchScript)] {
            let fileURL = tempDir.appendingPathComponent(name)
            try script.write(to: fileURL, atomically: true, encoding: .utf8)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = ["-n", fileURL.path]
            try proc.run()
            proc.waitUntilExit()
            #expect(proc.terminationStatus == 0, "Generated \(name) failed bash -n syntax validation")
        }

        // --- Real script execution with temp mocks (no GUI apps, no LaunchServices side effects) ---

        // Success: v2 installed, outer .app inode unchanged, backup removed only after the health
        // check confirmed the new process is alive, staging removed, exit 0.
        do {
            let env = try UpdateAuditFixtures.makeReplacementEnvironment(label: "PermissionSuccess")
            defer { try? FileManager.default.removeItem(at: env.root) }

            let result = try UpdateAuditFixtures.runReplacementScript(
                for: env,
                extraEnvironment: ["MOCK_PS_ALIVE": "1"]
            )
            #expect(result.status == 0, "Unexpected output: \(result.output)")
            #expect(UpdateAuditFixtures.inode(of: env.targetApp) == env.targetInodeBefore)
            #expect(UpdateAuditFixtures.readText(at: env.targetApp.appendingPathComponent("Contents/version.txt")) == "v2")
            #expect(FileManager.default.fileExists(atPath: env.targetApp.appendingPathComponent("Contents/Resources/v2-marker.txt").path))
            #expect(!FileManager.default.fileExists(atPath: env.targetApp.appendingPathComponent("Contents/Resources/v1-marker.txt").path))
            #expect(!FileManager.default.fileExists(atPath: UpdateAuditFixtures.backupContentsURL(for: env).path))
            #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: env.targetApp).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: env.stagingDir.path))
            #expect(UpdateAuditFixtures.logLines(at: env.openLog) == ["open:\(env.targetApp.path)"])
            let psLines = UpdateAuditFixtures.logLines(at: env.psLog)
            #expect(psLines.count == 1)
            #expect(psLines.first?.contains("-axo pid=,command=") == true)
        }

        // `/usr/bin/open` fails -> v1 restored, old version relaunched (second open call), backup and
        // staging cleaned up, nonzero (rollback) exit status.
        do {
            let env = try UpdateAuditFixtures.makeReplacementEnvironment(label: "PermissionOpenFails")
            defer { try? FileManager.default.removeItem(at: env.root) }

            let result = try UpdateAuditFixtures.runReplacementScript(
                for: env,
                extraEnvironment: ["MOCK_OPEN_FAIL_FIRST": "1"]
            )
            #expect(result.status == 2, "Unexpected output: \(result.output)")
            #expect(UpdateAuditFixtures.inode(of: env.targetApp) == env.targetInodeBefore)
            #expect(UpdateAuditFixtures.readText(at: env.targetApp.appendingPathComponent("Contents/version.txt")) == "v1")
            #expect(FileManager.default.fileExists(atPath: env.targetApp.appendingPathComponent("Contents/Resources/v1-marker.txt").path))
            #expect(!FileManager.default.fileExists(atPath: env.targetApp.appendingPathComponent("Contents/Resources/v2-marker.txt").path))
            let openCalls = UpdateAuditFixtures.logLines(at: env.openLog)
            #expect(openCalls.count == 2)
            #expect(openCalls.allSatisfy { $0 == "open:\(env.targetApp.path)" })
            #expect(UpdateAuditFixtures.logLines(at: env.psLog).isEmpty)
            #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: env.targetApp).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: env.stagingDir.path))
        }

        // `open` exits 0 but the new process dies immediately (mock ps reports no matching line) ->
        // automatic rollback to v1 and relaunch of the old version.
        do {
            let env = try UpdateAuditFixtures.makeReplacementEnvironment(label: "PermissionProcessDies")
            defer { try? FileManager.default.removeItem(at: env.root) }

            let result = try UpdateAuditFixtures.runReplacementScript(
                for: env,
                extraEnvironment: ["MOCK_PS_ALIVE": "0"]
            )
            #expect(result.status == 2, "Unexpected output: \(result.output)")
            #expect(UpdateAuditFixtures.inode(of: env.targetApp) == env.targetInodeBefore)
            #expect(UpdateAuditFixtures.readText(at: env.targetApp.appendingPathComponent("Contents/version.txt")) == "v1")
            #expect(FileManager.default.fileExists(atPath: env.targetApp.appendingPathComponent("Contents/Resources/v1-marker.txt").path))
            #expect(!FileManager.default.fileExists(atPath: env.targetApp.appendingPathComponent("Contents/Resources/v2-marker.txt").path))
            let openCalls = UpdateAuditFixtures.logLines(at: env.openLog)
            #expect(openCalls.count == 2)
            #expect(openCalls.allSatisfy { $0 == "open:\(env.targetApp.path)" })
            #expect(UpdateAuditFixtures.logLines(at: env.psLog).count == 1)
            #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: env.targetApp).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: env.stagingDir.path))
        }
    }

    // MARK: - Prompt trigger state machine (item 18 / 6.5)

    @Test("(d) Denied Full Disk Access with no prior grant and no identity change does NOT prompt after identity is recorded")
    @MainActor
    func deniedWithoutPriorGrantOrIdentityChangeDoesNotPrompt() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v120 = makeIdentity(version: "1.2.0", build: "4", hash: "aaaa1111")
        let firstLaunch = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v120
        )
        #expect(firstLaunch.fullDiskAccessStatus == .denied)
        #expect(firstLaunch.postUpdatePermissionPrompt == nil)
        #expect(firstLaunch.shouldPresentPostUpdatePermissionSheet == false)

        // Relaunching the same binary identity while still denied (no prior grant, no identity
        // change, no pending in-app update) must stay quiet.
        let secondLaunch = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: v120
        )
        #expect(secondLaunch.postUpdatePermissionPrompt == nil)
        #expect(secondLaunch.shouldPresentPostUpdatePermissionSheet == false)
        #expect(secondLaunch.needsPostUpdatePermissionAttention == false)
    }

    @Test("(b) Identity change with the same version string + previously granted + denied prompts, without claiming a version update")
    @MainActor
    func sameVersionIdentityChangePromptsWithoutVersionClaim() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let granted = makeIdentity(version: "1.2.0", build: "4", hash: "aaaa1111")
        let oldManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: granted
        )
        #expect(oldManager.hasFullDiskAccess == true)

        // Same marketing version, rebuilt binary (new CDHash) -> authorization is invalidated.
        let rebuilt = makeIdentity(version: "1.2.0", build: "4", hash: "bbbb2222")
        let newManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: rebuilt
        )

        let prompt = try #require(newManager.postUpdatePermissionPrompt)
        #expect(prompt.previousVersion == "1.2.0")
        #expect(prompt.currentVersion == "1.2.0")
        #expect(prompt.triggeredByInAppUpdate == false)
        #expect(newManager.shouldPresentPostUpdatePermissionSheet == true)
        #expect(newManager.needsPostUpdatePermissionAttention == true)

        // Header/subtitle are consistent with what was actually detected: no version update claim.
        let copy = prompt.makeCopy(isGranted: false, isAdHocSigned: true)
        #expect(!copy.headerTitle.contains("更新"))
        #expect(!copy.headerTitle.contains("升级"))
        #expect(copy.headerTitle.contains("签名身份"))
        #expect(copy.versionSubtitle.contains("当前版本 v1.2.0"))
        #expect(!copy.versionSubtitle.contains("→"))
    }

    @Test("(c2) Pending in-app update with previously granted FDA prompts even when the version string matches, and marks the in-app trigger")
    @MainActor
    func inAppUpdateTriggerIsRecordedInPrompt() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let v120 = makeIdentity(version: "1.2.0", build: "4", hash: "aaaa1111")
        let oldManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .granted },
            currentIdentity: v120
        )
        oldManager.recordPendingInAppUpdate(fromVersion: "1.2.0", targetVersion: "1.2.0")

        // Rebuilt binary (new CDHash) relaunched by the in-app updater with FDA now denied.
        let rebuilt = makeIdentity(version: "1.2.0", build: "4", hash: "cccc3333")
        let newManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            fullDiskAccessProbe: { .denied },
            currentIdentity: rebuilt
        )

        let prompt = try #require(newManager.postUpdatePermissionPrompt)
        #expect(prompt.triggeredByInAppUpdate == true)
        #expect(prompt.previousVersion == "1.2.0")
        #expect(prompt.currentVersion == "1.2.0")
        #expect(newManager.shouldPresentPostUpdatePermissionSheet == true)

        // Same-version in-app rebuild: copy must not invent a version transition.
        let copy = prompt.makeCopy(isGranted: false, isAdHocSigned: true)
        #expect(!copy.headerTitle.contains("更新"))
        #expect(copy.versionSubtitle.contains("当前版本 v1.2.0"))
    }

    // MARK: - Bundle identifier integration (item 17 / 6.4)

    private final class DefaultsMock: @unchecked Sendable {
        private let lock = NSLock()
        private var storedValue: String?
        private var _invocations: [[String]] = []
        private var _registeredApps: [URL] = []

        init(initialValue: String? = nil) {
            self.storedValue = initialValue
        }

        var invocations: [[String]] {
            lock.lock()
            defer { lock.unlock() }
            return _invocations
        }

        var registeredApps: [URL] {
            lock.lock()
            defer { lock.unlock() }
            return _registeredApps
        }

        var value: String? {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }

        func run(_ arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
            lock.lock()
            defer { lock.unlock() }
            _invocations.append(arguments)
            guard let command = arguments.first else {
                return (1, "", "missing command")
            }
            switch command {
            case "read":
                if let storedValue {
                    return (0, storedValue + "\n", "")
                }
                return (1, "", "The domain/default pair of (kCFPreferencesAnyApplication, NSFileViewer) does not exist")
            case "write":
                if let newValue = arguments.last {
                    storedValue = newValue
                    return (0, "", "")
                }
                return (1, "", "missing value")
            case "delete":
                let existed = storedValue != nil
                storedValue = nil
                return existed ? (0, "", "") : (1, "", "Domain (kCFPreferencesAnyApplication) not found.")
            default:
                return (1, "", "unexpected defaults command: \(arguments)")
            }
        }

        func recordRegistration(_ url: URL) {
            lock.lock()
            _registeredApps.append(url)
            lock.unlock()
        }
    }

    @Test("NSFileViewer read/write/registration use the running bundle identifier for custom Bundle IDs and the canonical fallback")
    @MainActor
    func nsfvIntegrationUsesCurrentBundleIdentifier() throws {
        let root = try UpdateAuditFixtures.makeTempDir("SystemIntegrationBundleID")
        defer { try? FileManager.default.removeItem(at: root) }
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        // Fallback resolution: non-.app bundles (test runner / CLI) and .app bundles without a
        // CFBundleIdentifier -> canonical constant.
        let noIDApp = root.appendingPathComponent("NoIdentifier.app", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(at: noIDApp, bundleID: nil)
        let noIDBundle = try #require(Bundle(url: noIDApp))
        #expect(SystemIntegrationManager.folioBundleIdentifier == "com.folio.filemanager")
        #expect(SystemIntegrationManager.resolvedBundleIdentifier(for: noIDBundle) == "com.folio.filemanager")

        // A `*.xctest` bundle declares a non-nil CFBundleIdentifier in Contents/Info.plist, but it
        // is not an `.app` bundle: its identifier must never be used for system integration.
        let fakeXCTest = root.appendingPathComponent("FakeTests.xctest", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(at: fakeXCTest, bundleID: "filework.FakeTests")
        let fakeXCTestBundle = try #require(Bundle(url: fakeXCTest))
        #expect(fakeXCTestBundle.bundleIdentifier == "filework.FakeTests")
        #expect(SystemIntegrationManager.resolvedBundleIdentifier(for: fakeXCTestBundle) == "com.folio.filemanager")

        // Under `swift test` the running bundle falls back to the canonical identifier.
        #expect(SystemIntegrationManager.resolvedBundleIdentifier(for: .main) == "com.folio.filemanager")
        #expect(SystemIntegrationManager.currentBundleIdentifier == "com.folio.filemanager")

        // Custom CFBundleIdentifier (scripts/build-app.sh FOLIO_BUNDLE_ID).
        let customID = "com.example.folio.custom"
        let customApp = root.appendingPathComponent("Custom.app", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(at: customApp, bundleID: customID, version: "2.0.0", build: "7")
        let customBundle = try #require(Bundle(url: customApp))
        #expect(customBundle.bundleIdentifier == customID)

        let mock = DefaultsMock()
        let identity = makeIdentity(version: "2.0.0", build: "7", hash: "aaaa1111", bundlePath: customApp.path)
        let manager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            bundle: customBundle,
            fullDiskAccessProbe: { .granted },
            currentIdentity: identity,
            defaultsCommandRunner: { arguments in mock.run(arguments) },
            globalDefaultsProvider: { nil },
            launchServicesRegistrar: { url in mock.recordRegistration(url) }
        )
        #expect(manager.bundleIdentifier == customID)
        #expect(manager.isDefaultFileViewer == false)
        #expect(manager.currentFileViewerBundleID == nil)

        // Enable writes the custom identifier (never the hardcoded literal) and refreshes state.
        try manager.enableAsDefaultFileViewer()
        #expect(mock.invocations.contains(["write", "-g", "NSFileViewer", "-string", customID]))
        #expect(!mock.invocations.contains(["write", "-g", "NSFileViewer", "-string", "com.folio.filemanager"]))
        #expect(manager.isDefaultFileViewer == true)
        #expect(manager.currentFileViewerBundleID == customID)
        #expect(mock.registeredApps == [customApp])

        // Global NSFileViewer pointing at another app is not treated as Folio.
        let otherManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            bundle: customBundle,
            fullDiskAccessProbe: { .granted },
            currentIdentity: identity,
            defaultsCommandRunner: { arguments in mock.run(arguments) },
            globalDefaultsProvider: { ["NSFileViewer": "com.apple.finder"] },
            launchServicesRegistrar: { _ in }
        )
        #expect(otherManager.isDefaultFileViewer == false)
        #expect(otherManager.currentFileViewerBundleID == "com.apple.finder")

        // Global NSFileViewer matching the custom identifier is treated as Folio.
        let matchingManager = SystemIntegrationManager(
            customTemplatesDirectory: makeTempTemplatesDir(),
            userDefaults: defaults,
            bundle: customBundle,
            fullDiskAccessProbe: { .granted },
            currentIdentity: identity,
            defaultsCommandRunner: { arguments in mock.run(arguments) },
            globalDefaultsProvider: { ["NSFileViewer": customID] },
            launchServicesRegistrar: { _ in }
        )
        #expect(matchingManager.isDefaultFileViewer == true)
        #expect(matchingManager.currentFileViewerBundleID == customID)

        // Restoring Finder deletes NSFileViewer through the injected defaults runner.
        try manager.restoreAppleFinder()
        #expect(manager.isDefaultFileViewer == false)
        #expect(manager.currentFileViewerBundleID == nil)
        #expect(mock.value == nil)
    }
}

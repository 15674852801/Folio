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

    @Test("Hardened replacement and relaunch scripts preserve .app inode, pass bash syntax check, and never use open -n")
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
        #expect(updateScript.contains("/usr/bin/open \"$TARGET_APP\""))
        #expect(!updateScript.contains("/usr/bin/open -n"))

        let relaunchScript = SystemIntegrationManager.buildRelaunchScript(
            targetPID: 32536,
            appPath: "/Applications/Folio.app"
        )
        #expect(relaunchScript.contains("TARGET_PID=32536"))
        #expect(relaunchScript.contains("kill -TERM \"$TARGET_PID\""))
        #expect(relaunchScript.contains("/usr/bin/open \"$APP_PATH\""))
        #expect(!relaunchScript.contains("/usr/bin/open -n"))

        // Verify both generated scripts pass `bash -n` syntax validation cleanly
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioScriptCheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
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

        // End-to-end verification that swapping `Contents/` preserves the outer `.app` APFS inode
        let targetApp = tempDir.appendingPathComponent("Folio.app", isDirectory: true)
        let targetContents = targetApp.appendingPathComponent("Contents", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("staging", isDirectory: true)
        let newApp = stagingDir.appendingPathComponent("Folio.app", isDirectory: true)
        let newContents = newApp.appendingPathComponent("Contents", isDirectory: true)

        try FileManager.default.createDirectory(at: targetContents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newContents, withIntermediateDirectories: true)
        try Data("v1.2.1".utf8).write(to: targetContents.appendingPathComponent("version.txt"))
        try Data("v1.2.2".utf8).write(to: newContents.appendingPathComponent("version.txt"))

        let inodeBefore = (try FileManager.default.attributesOfItem(atPath: targetApp.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        #expect(inodeBefore != nil)

        // Execute generated replacement script with `/usr/bin/open` & `lsregister` replaced by no-op
        // so we test the real bash replacement block without opening GUI windows or touching LaunchServices.
        let dryRunScript = GitHubUpdateManager.buildReplacementScript(
            targetPID: 999_999,
            targetAppPath: targetApp.path,
            newAppPath: newApp.path,
            stagingDirPath: stagingDir.path
        )
        .replacingOccurrences(of: "/usr/bin/open \"$TARGET_APP\"", with: "true")
        .replacingOccurrences(of: "\"$LSREGISTER\" -f \"$TARGET_APP\"", with: "true")

        let dryRunURL = tempDir.appendingPathComponent("run-replace.sh")
        try dryRunScript.write(to: dryRunURL, atomically: true, encoding: .utf8)
        let runner = Process()
        runner.executableURL = URL(fileURLWithPath: "/bin/bash")
        runner.arguments = [dryRunURL.path]
        try runner.run()
        runner.waitUntilExit()
        #expect(runner.terminationStatus == 0)

        let inodeAfter = (try FileManager.default.attributesOfItem(atPath: targetApp.path)[.systemFileNumber] as? NSNumber)?.uint64Value
        #expect(inodeAfter == inodeBefore)
        let replacedVersion = try String(contentsOf: targetContents.appendingPathComponent("version.txt"), encoding: .utf8)
        #expect(replacedVersion == "v1.2.2")
        #expect(!FileManager.default.fileExists(atPath: stagingDir.path))
    }
}

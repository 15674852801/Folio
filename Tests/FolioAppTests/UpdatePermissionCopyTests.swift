import Foundation
import Testing
import FolioTerminalAndSystem
@testable import FolioApp

// MARK: - P2-13 / 6.5 Regression: post-update permission sheet copy must be objective
//
// The prompt can only detect (a) that the running binary identity/signing fingerprint changed
// and/or (b) that Full Disk Access is currently denied after having been granted. It cannot prove
// *why* authorization changed (first upgrade from an unsigned build? manual reset? macOS
// revocation?) and it cannot promise how future macOS releases will treat an ad-hoc signed app.
// All sheet-facing wording therefore comes from `PostUpdatePermissionCopy` (FolioTerminalAndSystem)
// and must state what was detected + what the user can do, without absolute promises.

@Suite("Post-update permission sheet copy (P2-13)")
struct UpdatePermissionCopyTests {

    /// Phrases that assert facts or promises the detected state cannot prove.
    private let bannedPhrases: [String] = [
        "首次从早期未签名版本升级",
        "首次从早期未签名",
        "开源未公证版升级后",
        "开源未公证版",
        "检测到更新后旧权限已失效",
        "常见于更新版本后",
        "自动持久保留",
        "持久保留",
        "持续保留",
        "无需反复重新授权",
        "不会再反复弹窗",
        "后续正式版更新",
        "永久保留",
        "自动保留",
        "自动失效"
    ]

    /// Objective phrases that must be present whenever the sheet is shown while FDA is denied.
    private let requiredDeniedPhrases: [String] = [
        "检测到当前版本的签名身份或系统授权状态已变化",
        "当前尚未获得完全磁盘访问权限",
        "移除旧的 Folio 条目",
        "重新添加当前 Folio.app"
    ]

    private func makePrompt(
        previousVersion: String?,
        currentVersion: String = "1.2.0",
        currentBuild: String = "4",
        triggeredByInAppUpdate: Bool = false
    ) -> PostUpdatePermissionPrompt {
        PostUpdatePermissionPrompt(
            previousVersion: previousVersion,
            currentVersion: currentVersion,
            currentBuild: currentBuild,
            appBundlePath: "/Applications/Folio.app",
            isAppBundle: true,
            triggeredByInAppUpdate: triggeredByInAppUpdate
        )
    }

    private func assertNoBannedPhrases(in copy: PostUpdatePermissionCopy, sourceLocation: SourceLocation = #_sourceLocation) {
        assertNoBannedPhrases(in: copy.allStrings, sourceLocation: sourceLocation)
    }

    private func assertNoBannedPhrases(in hint: PostUpdatePermissionSettingsHint, sourceLocation: SourceLocation = #_sourceLocation) {
        assertNoBannedPhrases(in: hint.allStrings, sourceLocation: sourceLocation)
    }

    private func assertNoBannedPhrases(in strings: [String], sourceLocation: SourceLocation = #_sourceLocation) {
        for string in strings {
            for banned in bannedPhrases {
                #expect(!string.contains(banned), "Copy contains unprovable/absolute phrase '\(banned)': \(string)", sourceLocation: sourceLocation)
            }
        }
    }

    private func makeSettingsHint(
        previousVersion: String?,
        isAdHocSigned: Bool,
        needsAttention: Bool = true
    ) -> PostUpdatePermissionSettingsHint {
        PostUpdatePermissionSettingsHint.make(
            prompt: makePrompt(previousVersion: previousVersion),
            isAdHocSigned: isAdHocSigned,
            needsAttention: needsAttention
        )
    }

    private let requiredSettingsRemediationPhrases: [String] = [
        "系统设置 → 隐私与安全性 → 完全磁盘访问权限",
        "移除旧的 Folio 条目",
        "重新添加当前 Folio.app"
    ]

    @Test("Denied copy (ad-hoc, in-app version update) states what was detected and guides remove-old/re-add-current without absolute promises")
    func deniedAdHocVersionUpdateCopyIsObjective() {
        let prompt = makePrompt(previousVersion: "1.1.1", triggeredByInAppUpdate: true)
        let copy = prompt.makeCopy(isGranted: false, isAdHocSigned: true)

        #expect(copy.isGranted == false)
        #expect(copy.isAdHocSigned == true)
        #expect(copy.statusBadgeTitle == "待重新授权")

        let combined = copy.allStrings.joined(separator: "\n")
        for required in requiredDeniedPhrases {
            #expect(combined.contains(required), "Missing objective phrase '\(required)'")
        }
        assertNoBannedPhrases(in: copy)

        // The version transition is only claimed when the prompt actually recorded a different
        // previous version; the subtitle shows the detected change.
        #expect(copy.headerTitle.contains("已更新"))
        #expect(copy.versionSubtitle.contains("内置热更新"))
        #expect(copy.versionSubtitle.contains("v1.1.1 → v1.2.0"))
        #expect(copy.versionSubtitle.contains("Build 4"))

        // Steps guide remove-old + re-add-current.
        #expect(copy.steps.count == 3)
        #expect(copy.steps[1].detail.contains("−"))
        #expect(copy.steps[2].detail.contains("+"))
        #expect(copy.steps[2].detail.contains("Folio.app"))
    }

    @Test("Denied copy for a notarized build never promises that future official updates keep Full Disk Access")
    func deniedNotarizedCopyHasNoPersistencePromise() {
        let prompt = makePrompt(previousVersion: "1.1.1", triggeredByInAppUpdate: false)
        let copy = prompt.makeCopy(isGranted: false, isAdHocSigned: false)

        let combined = copy.allStrings.joined(separator: "\n")
        for required in requiredDeniedPhrases {
            #expect(combined.contains(required), "Missing objective phrase '\(required)'")
        }
        assertNoBannedPhrases(in: copy)

        // Must not claim a first-time upgrade from an unsigned build (unobservable) and must not
        // promise persistence of future authorizations.
        #expect(!combined.contains("未签名"))
        #expect(!combined.contains("Apple Developer ID 正式签名版"))
        #expect(!combined.contains("后续"))
        #expect(!combined.contains("持久"))
    }

    @Test("Denied copy without a recorded version change avoids claiming a version update in header/subtitle")
    func deniedSameVersionCopyDoesNotClaimUpdate() {
        // Same version string (e.g. rebuilt/re-signed binary) or no previous version recorded.
        for previous in [nil, "1.2.0"] as [String?] {
            let prompt = makePrompt(previousVersion: previous, triggeredByInAppUpdate: false)
            let copy = prompt.makeCopy(isGranted: false, isAdHocSigned: true)

            let combined = copy.allStrings.joined(separator: "\n")
            for required in requiredDeniedPhrases {
                #expect(combined.contains(required), "Missing objective phrase '\(required)' for previous=\(String(describing: previous))")
            }
            assertNoBannedPhrases(in: copy)

            #expect(!copy.headerTitle.contains("更新"), "Header must not claim an update when none was detected: \(copy.headerTitle)")
            #expect(!copy.headerTitle.contains("升级"))
            #expect(copy.headerTitle.contains("签名身份"))
            #expect(copy.versionSubtitle.contains("当前版本 v1.2.0"))
            #expect(!copy.versionSubtitle.contains("→"))
            #expect(!combined.contains("更新"), "Same-version prompt must not claim a version update anywhere: \(combined)")
        }
    }

    @Test("Denied copy is objective for every combination of trigger and signing mode")
    func deniedCopyMatrix() {
        for previous in [nil, "1.2.0", "1.1.1"] as [String?] {
            for inApp in [false, true] {
                for adHoc in [false, true] {
                    let prompt = makePrompt(previousVersion: previous, triggeredByInAppUpdate: inApp)
                    let copy = prompt.makeCopy(isGranted: false, isAdHocSigned: adHoc)
                    let combined = copy.allStrings.joined(separator: "\n")

                    for required in requiredDeniedPhrases {
                        #expect(combined.contains(required), "Missing '\(required)' (previous=\(String(describing: previous)), inApp=\(inApp), adHoc=\(adHoc))")
                    }
                    assertNoBannedPhrases(in: copy)
                    #expect(copy.statusBadgeTitle == "待重新授权")
                    #expect(copy.explanation.contains("完全磁盘访问权限"))

                    let versionChanged = previous != nil && previous != "1.2.0"
                    if versionChanged {
                        #expect(copy.headerTitle.contains("已更新"))
                        #expect(copy.versionSubtitle.contains("→"))
                        #expect(copy.versionSubtitle.contains(inApp ? "内置热更新" : "版本升级"))
                    } else {
                        #expect(!copy.headerTitle.contains("更新"))
                        #expect(!combined.contains("更新"))
                        #expect(!copy.versionSubtitle.contains("→"))
                    }
                }
            }
        }
    }

    @Test("Granted copy reports restored access without unprovable promises")
    func grantedCopyIsObjective() {
        let prompt = makePrompt(previousVersion: "1.1.1", triggeredByInAppUpdate: true)
        let copy = prompt.makeCopy(isGranted: true, isAdHocSigned: true)

        #expect(copy.isGranted == true)
        #expect(copy.headerTitle == "完全磁盘访问权限已恢复生效")
        #expect(copy.statusBadgeTitle == "已恢复生效")
        #expect(copy.explanation.contains("已获得完全磁盘访问权限"))
        #expect(copy.stepsHeading == "如需再次授权，可参考以下步骤")
        assertNoBannedPhrases(in: copy)
        // No "re-authorize" commands are needed once access is restored.
        #expect(!copy.explanation.contains("尚未获得"))
        #expect(!copy.explanation.contains("移除旧的 Folio 条目"))
    }

    @Test("Steps heading/relaunch hint are objective and shared by the sheet")
    func stepsAndRelaunchHintAreObjective() {
        let prompt = makePrompt(previousVersion: "1.1.1", triggeredByInAppUpdate: true)
        let copy = prompt.makeCopy(isGranted: false, isAdHocSigned: true)

        #expect(copy.stepsHeading == "3 步完成重新授权")
        #expect(!copy.stepsHeading.contains("约 10 秒"))
        #expect(copy.relaunchHint.contains("重启 Folio 后新权限才会生效"))
        #expect(copy.steps.map(\.number) == ["1", "2", "3"])
        #expect(copy.steps[0].title.contains("完全磁盘访问权限"))
        #expect(copy.steps[1].title.contains("移除旧的 Folio 条目"))
        #expect(copy.steps[2].title.contains("重新添加当前 Folio.app"))
        assertNoBannedPhrases(in: copy)
    }

    @Test("PostUpdatePermissionSheet renders only the shared copy helper and contains no hardcoded unprovable promises")
    func sheetUsesCopyHelperAndContainsNoBannedPhrases() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sheetSource = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/Views/PostUpdatePermissionSheet.swift"),
            encoding: .utf8
        )

        // The sheet must source every user-facing string from PostUpdatePermissionCopy.
        #expect(sheetSource.contains("prompt.makeCopy("))
        #expect(sheetSource.contains("copy.explanation"))
        #expect(sheetSource.contains("copy.headerTitle"))
        #expect(sheetSource.contains("copy.versionSubtitle"))
        #expect(sheetSource.contains("copy.statusBadgeTitle"))
        #expect(sheetSource.contains("copy.stepsHeading"))
        #expect(sheetSource.contains("copy.steps"))
        #expect(sheetSource.contains("copy.relaunchHint"))

        // None of the removed absolute promises / time estimates may creep back into the sheet.
        for banned in bannedPhrases + ["约 10 秒", "Apple Developer ID 正式签名版"] {
            #expect(!sheetSource.contains(banned), "Sheet source still contains hardcoded phrase '\(banned)'")
        }
        // The old non-objective notarized explanation ("首次从早期未签名版本升级…") is gone.
        #expect(!sheetSource.contains("首次从早期未签名版本升级"))
    }

    // MARK: - R2-26: Settings → System Integration inline permission hint

    @Test("Settings hint for an ad-hoc build with a recorded version update states detected facts and remediation only")
    func settingsHintAdHocVersionUpdateIsObjective() {
        let hint = makeSettingsHint(previousVersion: "1.1.1", isAdHocSigned: true, needsAttention: true)

        #expect(hint.title == "检测到应用版本已更新，需要重新授权完全磁盘访问权限")
        #expect(hint.detail.contains("ad-hoc"))
        #expect(hint.detail.contains("签名指纹可能变化"))
        #expect(hint.detail.contains("可能因此"))
        for required in requiredSettingsRemediationPhrases {
            #expect(hint.detail.contains(required), "Missing objective remediation phrase '\(required)'")
        }
        // Must not claim a specific unprovable upgrade path or promise future behavior.
        #expect(!hint.detail.contains("开源未公证版"))
        #expect(!hint.allStrings.joined(separator: "\n").contains("持久"))
        #expect(!hint.allStrings.joined(separator: "\n").contains("后续"))
        assertNoBannedPhrases(in: hint)
    }

    @Test("Settings hint for a Developer ID/notarized build never claims an ad-hoc or unsigned upgrade")
    func settingsHintSignedVersionUpdateIsObjective() {
        let hint = makeSettingsHint(previousVersion: "1.1.1", isAdHocSigned: false, needsAttention: true)

        #expect(hint.title == "检测到应用版本已更新，需要重新授权完全磁盘访问权限")
        #expect(hint.detail.contains("签名身份"))
        #expect(!hint.detail.contains("ad-hoc"))
        #expect(!hint.detail.contains("未公证"))
        #expect(!hint.allStrings.joined(separator: "\n").contains("开源"))
        for required in requiredSettingsRemediationPhrases {
            #expect(hint.detail.contains(required), "Missing objective remediation phrase '\(required)'")
        }
        assertNoBannedPhrases(in: hint)
    }

    @Test("Settings hint for a same-version authorization change never claims a version update")
    func settingsHintSameVersionDoesNotClaimUpdate() {
        for previous in [nil, "1.2.0"] as [String?] {
            for adHoc in [false, true] {
                let hint = makeSettingsHint(previousVersion: previous, isAdHocSigned: adHoc, needsAttention: true)
                let combined = hint.allStrings.joined(separator: "\n")

                #expect(hint.title == "检测到签名身份或授权状态变化，需要重新授权完全磁盘访问权限")
                #expect(!combined.contains("更新"), "Same-version hint must not claim a version update: \(combined)")
                #expect(!combined.contains("升级"))
                for required in requiredSettingsRemediationPhrases {
                    #expect(hint.detail.contains(required), "Missing objective remediation phrase '\(required)' (previous=\(String(describing: previous)), adHoc=\(adHoc))")
                }
                if adHoc {
                    #expect(hint.detail.contains("ad-hoc"))
                    #expect(hint.detail.contains("重新构建或替换后"))
                } else {
                    #expect(!hint.detail.contains("ad-hoc"))
                    #expect(hint.detail.contains("签名身份"))
                }
                assertNoBannedPhrases(in: hint)
            }
        }
    }

    @Test("Settings denied hint (no active prompt) is objective for both ad-hoc and signed builds")
    func settingsDeniedHintIsObjectiveForBothSigningModes() {
        for adHoc in [false, true] {
            let hint = makeSettingsHint(previousVersion: nil, isAdHocSigned: adHoc, needsAttention: false)
            let combined = hint.allStrings.joined(separator: "\n")

            #expect(hint.title == "提示：若系统设置中 Folio 开关已开启但此处仍显示未授权")
            #expect(!combined.contains("更新"))
            #expect(!combined.contains("升级"))
            #expect(!combined.contains("开源"))
            for required in requiredSettingsRemediationPhrases {
                #expect(hint.detail.contains(required), "Missing objective remediation phrase '\(required)' (adHoc=\(adHoc))")
            }
            if adHoc {
                #expect(hint.detail.contains("ad-hoc"))
                #expect(hint.detail.contains("签名指纹可能变化"))
            } else {
                #expect(!hint.detail.contains("ad-hoc"))
                #expect(hint.detail.contains("签名身份"))
            }
            assertNoBannedPhrases(in: hint)
        }
    }

    @Test("Settings permission hint is objective across every detected-state/signing combination")
    func settingsHintMatrix() {
        for previous in [nil, "1.2.0", "1.1.1"] as [String?] {
            for adHoc in [false, true] {
                for needsAttention in [false, true] {
                    let hint = makeSettingsHint(previousVersion: previous, isAdHocSigned: adHoc, needsAttention: needsAttention)
                    let combined = hint.allStrings.joined(separator: "\n")
                    let versionChanged = previous != nil && previous != "1.2.0"

                    for required in requiredSettingsRemediationPhrases {
                        #expect(hint.detail.contains(required), "Missing '\(required)' (previous=\(String(describing: previous)), adHoc=\(adHoc), attention=\(needsAttention))")
                    }
                    assertNoBannedPhrases(in: hint)
                    #expect(!combined.contains("开源"))
                    #expect(!combined.contains("持久"))
                    #expect(!combined.contains("后续"))

                    if needsAttention && versionChanged {
                        #expect(hint.title.contains("已更新"))
                    } else {
                        #expect(!combined.contains("更新"), "Hint must not claim an update: \(combined)")
                        #expect(!combined.contains("升级"))
                    }
                    if adHoc {
                        #expect(hint.detail.contains("ad-hoc"))
                    } else {
                        #expect(!hint.detail.contains("ad-hoc"))
                    }
                }
            }
        }
    }

    @Test("SettingsView renders the shared Settings hint helper and no hardcoded upgrade/authorization claims")
    func settingsViewUsesSettingsHintHelper() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let settingsSource = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/Views/SettingsView.swift"),
            encoding: .utf8
        )

        // The inline hint must be driven by the shared helper and the detected signing state.
        #expect(settingsSource.contains("PostUpdatePermissionSettingsHint.make("))
        #expect(settingsSource.contains("systemIntegration.isCurrentBundleAdHocSigned"))
        #expect(settingsSource.contains("systemIntegration.needsPostUpdatePermissionAttention"))
        #expect(settingsSource.contains("systemIntegration.makeCurrentPermissionGuidePrompt()"))
        #expect(settingsSource.contains("permissionSettingsHint.title"))
        #expect(settingsSource.contains("permissionSettingsHint.detail"))

        // No hardcoded unprovable claim / absolute promise may remain in SettingsView.
        let forbiddenSettingsPhrases = bannedPhrases + [
            "检测到更新后旧权限已失效",
            "常见于更新版本后",
            "先选中旧 Folio 点「−」删除"
        ]
        for banned in forbiddenSettingsPhrases {
            #expect(!settingsSource.contains(banned), "SettingsView still contains hardcoded phrase '\(banned)'")
        }
    }
}

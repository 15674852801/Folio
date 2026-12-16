import Foundation

/// Objective, testable copy for the post-update Full Disk Access guidance sheet.
///
/// The prompt can only observe two facts: (1) the running binary identity / signing fingerprint
/// changed compared to the last recorded launch, and/or (2) Full Disk Access was previously
/// granted but is currently denied. It cannot prove *why* the authorization changed (macOS
/// revocation, manual reset, first launch after a signing-identity switch, …), nor can it promise
/// how future macOS versions will treat an ad-hoc signed app. All sheet-facing wording therefore
/// states what was detected and what the user can do, without absolute promises.
public struct PostUpdatePermissionCopy: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public let number: String
        public let title: String
        public let detail: String

        public init(number: String, title: String, detail: String) {
            self.number = number
            self.title = title
            self.detail = detail
        }
    }

    public let isGranted: Bool
    public let isAdHocSigned: Bool
    public let headerTitle: String
    public let versionSubtitle: String
    public let statusBadgeTitle: String
    public let explanation: String
    public let stepsHeading: String
    public let steps: [Step]
    public let relaunchHint: String

    /// Every user-visible string, used by tests to assert banned/required phrases across the sheet.
    public var allStrings: [String] {
        [headerTitle, versionSubtitle, statusBadgeTitle, explanation, stepsHeading, relaunchHint]
            + steps.flatMap { [$0.title, $0.detail] }
    }

    /// Builds the sheet copy for a guidance prompt in a given permission state.
    ///
    /// - Parameters:
    ///   - prompt: The detected prompt context (`previousVersion` is only populated when a prior
    ///     version was actually recorded; a nil/equal previous version means no version change is
    ///     claimed anywhere in the header or subtitle).
    ///   - isGranted: Current Full Disk Access probe result.
    ///   - isAdHocSigned: Whether the running bundle uses ad-hoc / unnotarized signing.
    public static func make(
        prompt: PostUpdatePermissionPrompt,
        isGranted: Bool,
        isAdHocSigned: Bool
    ) -> PostUpdatePermissionCopy {
        let previous = prompt.previousVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionChanged: Bool = {
            guard let previous, !previous.isEmpty else { return false }
            return previous != prompt.currentVersion
        }()

        let versionSubtitle: String
        if versionChanged, let previous {
            let via = prompt.triggeredByInAppUpdate ? "内置热更新" : "版本升级"
            versionSubtitle = "\(via) v\(previous) → v\(prompt.currentVersion) (Build \(prompt.currentBuild))"
        } else {
            versionSubtitle = "当前版本 v\(prompt.currentVersion) (Build \(prompt.currentBuild))"
        }

        let headerTitle: String
        if isGranted {
            headerTitle = "完全磁盘访问权限已恢复生效"
        } else if versionChanged {
            headerTitle = "检测到应用版本已更新，需要重新授权完全磁盘访问权限"
        } else {
            headerTitle = "检测到签名身份或授权状态变化，需要重新授权完全磁盘访问权限"
        }

        let explanation: String
        if isGranted {
            explanation = "当前 Folio 已获得完全磁盘访问权限，可以正常访问外置移动硬盘、~/Library 与废纸篓等受保护位置。"
        } else {
            let base = "检测到当前版本的签名身份或系统授权状态已变化，当前尚未获得完全磁盘访问权限。"
            let cause: String
            if isAdHocSigned {
                cause = "未公证（ad-hoc 签名）版本在重新构建或替换后，二进制签名指纹可能变化，macOS 可能因此使原有的「完全磁盘访问权限」失效——即使系统设置里 Folio 的开关看起来仍处于开启状态。"
            } else {
                cause = "应用签名身份发生变化或系统授权状态被重置后，macOS 会要求重新确认「完全磁盘访问权限」。"
            }
            let action = "请在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中移除旧的 Folio 条目，再重新添加当前 Folio.app。"
            explanation = "\(base)\(cause)\(action)"
        }

        return PostUpdatePermissionCopy(
            isGranted: isGranted,
            isAdHocSigned: isAdHocSigned,
            headerTitle: headerTitle,
            versionSubtitle: versionSubtitle,
            statusBadgeTitle: isGranted ? "已恢复生效" : "待重新授权",
            explanation: explanation,
            stepsHeading: isGranted ? "如需再次授权，可参考以下步骤" : "3 步完成重新授权",
            steps: [
                Step(
                    number: "1",
                    title: "打开系统「完全磁盘访问权限」设置",
                    detail: "点击右下角按钮一键直达 macOS 隐私与安全性页面。"
                ),
                Step(
                    number: "2",
                    title: "先移除旧的 Folio 条目（关键）",
                    detail: "如果列表中已有 Folio，先选中它并点击左下角「−」号删除（仅关闭再打开开关通常无效）。"
                ),
                Step(
                    number: "3",
                    title: "重新添加当前 Folio.app 并重启",
                    detail: "点击左下角「+」号选择（或直接拖入）下方路径中的 Folio.app，勾选开启，并按系统提示重启 Folio。"
                )
            ],
            relaunchHint: "权限尚未生效：若刚在系统设置中勾选开启并点了「稍后」，重启 Folio 后新权限才会生效。"
        )
    }
}

public extension PostUpdatePermissionPrompt {
    /// Convenience accessor used by `PostUpdatePermissionSheet`.
    func makeCopy(isGranted: Bool, isAdHocSigned: Bool) -> PostUpdatePermissionCopy {
        PostUpdatePermissionCopy.make(prompt: self, isGranted: isGranted, isAdHocSigned: isAdHocSigned)
    }
}

/// Objective inline copy for the Full Disk Access section in Settings → System Integration.
///
/// Shares the detected-state vocabulary of `PostUpdatePermissionCopy`: it only claims a version
/// update when the prompt actually recorded a different previous version, distinguishes ad-hoc
/// from Developer ID / notarized builds, and never promises how future macOS releases will treat
/// an existing authorization. `SettingsView` renders these strings instead of hardcoding a
/// specific upgrade path (such as "after upgrading from the unsigned open-source build").
public struct PostUpdatePermissionSettingsHint: Equatable, Sendable {
    public let title: String
    public let detail: String

    public init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    /// Every user-visible string, used by tests to assert banned/required phrases.
    public var allStrings: [String] {
        [title, detail]
    }

    /// Builds the inline Settings hint for the current permission state.
    ///
    /// - Parameters:
    ///   - prompt: Detected prompt context. `previousVersion` is only populated when a previous
    ///     version was actually recorded; nil/equal means no version change is claimed.
    ///   - isAdHocSigned: Whether the running bundle uses ad-hoc / unnotarized signing.
    ///   - needsAttention: `SystemIntegrationManager.needsPostUpdatePermissionAttention`.
    public static func make(
        prompt: PostUpdatePermissionPrompt,
        isAdHocSigned: Bool,
        needsAttention: Bool
    ) -> PostUpdatePermissionSettingsHint {
        let previous = prompt.previousVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionChanged: Bool = {
            guard let previous, !previous.isEmpty else { return false }
            return previous != prompt.currentVersion
        }()
        let remediation = "请在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中移除旧的 Folio 条目，再重新添加当前 Folio.app。"

        if needsAttention {
            let title: String
            if versionChanged {
                title = "检测到应用版本已更新，需要重新授权完全磁盘访问权限"
            } else {
                title = "检测到签名身份或授权状态变化，需要重新授权完全磁盘访问权限"
            }
            let cause: String
            if isAdHocSigned {
                if versionChanged {
                    cause = "当前为 ad-hoc 签名构建，版本更新后二进制签名指纹可能变化，macOS 可能因此使原有的「完全磁盘访问权限」失效。"
                } else {
                    cause = "当前为 ad-hoc 签名构建，重新构建或替换后二进制签名指纹可能变化，macOS 可能因此使原有的「完全磁盘访问权限」失效。"
                }
            } else if versionChanged {
                cause = "应用版本更新、签名身份变化或系统授权状态被重置后，macOS 会要求重新确认「完全磁盘访问权限」。"
            } else {
                cause = "应用签名身份发生变化或系统授权状态被重置后，macOS 会要求重新确认「完全磁盘访问权限」。"
            }
            return PostUpdatePermissionSettingsHint(title: title, detail: cause + remediation)
        }

        let title = "提示：若系统设置中 Folio 开关已开启但此处仍显示未授权"
        let cause: String
        if isAdHocSigned {
            cause = "当前为 ad-hoc 签名构建，重新构建或替换后签名指纹可能变化，macOS 可能因此使已有的「完全磁盘访问权限」失效（系统设置里的开关可能仍显示开启）。"
        } else {
            cause = "应用签名身份发生变化或系统授权状态被重置后，macOS 会要求重新确认「完全磁盘访问权限」。"
        }
        return PostUpdatePermissionSettingsHint(title: title, detail: cause + remediation)
    }
}

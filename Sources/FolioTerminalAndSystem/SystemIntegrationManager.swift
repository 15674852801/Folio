import AppKit
import Darwin
import FolioCore
import Foundation
import Observation
import Security

/// Current macOS Full Disk Access (FDA) permission state detected via non-destructive TCC probing.
public enum FullDiskAccessStatus: String, Sendable {
    case granted
    case denied
    case unknown

    public var isGranted: Bool { self == .granted }

    public var localizedTitle: String {
        switch self {
        case .granted: return "已授权"
        case .denied: return "未授权"
        case .unknown: return "待检测"
        }
    }
}

/// Snapshot of the running Folio bundle's version, code-signing fingerprint, and location.
/// Used to detect ad-hoc binary replacement / updates across launches without spawning subprocesses.
public struct AppBinaryIdentity: Equatable, Sendable {
    public let version: String
    public let build: String
    public let fingerprint: String
    public let isAdHocSigned: Bool
    public let bundlePath: String
    public let isAppBundle: Bool

    public init(
        version: String,
        build: String,
        fingerprint: String,
        isAdHocSigned: Bool = true,
        bundlePath: String = "/Applications/Folio.app",
        isAppBundle: Bool = true
    ) {
        self.version = version
        self.build = build
        self.fingerprint = fingerprint
        self.isAdHocSigned = isAdHocSigned
        self.bundlePath = bundlePath
        self.isAppBundle = isAppBundle
    }

    /// Stable composite key that changes whenever version, build, or binary CDHash/fingerprint changes.
    public var storageKey: String {
        "\(version)|\(build)|\(fingerprint)"
    }

    /// Resolves the live binary identity of `bundle` via Security.framework code signing metadata
    /// (falling back to executable file attributes when running unsigned or inside `swift test`).
    public static func resolve(for bundle: Bundle = .main) -> AppBinaryIdentity {
        let info = bundle.infoDictionary
        let shortVersion = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (shortVersion?.isEmpty == false) ? shortVersion! : "1.0.0"

        let buildNum = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (buildNum?.isEmpty == false) ? buildNum! : "1"

        let bundleURL = bundle.bundleURL
        let isAppBundle = bundleURL.pathExtension.lowercased() == "app"
            && FileManager.default.fileExists(
                atPath: bundleURL.appendingPathComponent("Contents/Info.plist").path
            )

        let signing = inspectCodeSigning(for: bundleURL)
        let fingerprint: String
        if let cdHash = signing.cdHashHex, !cdHash.isEmpty {
            fingerprint = "cdhash:\(cdHash)"
        } else if let execURL = bundle.executableURL,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: execURL.path) {
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
            fingerprint = "file:\(size)-\(mtime)"
        } else {
            fingerprint = "bundle:\(bundleURL.path)"
        }

        return AppBinaryIdentity(
            version: version,
            build: build,
            fingerprint: fingerprint,
            isAdHocSigned: signing.isAdHocSigned,
            bundlePath: bundleURL.path,
            isAppBundle: isAppBundle
        )
    }

    private static func inspectCodeSigning(for bundleURL: URL) -> (cdHashHex: String?, isAdHocSigned: Bool) {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(), &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            return (nil, true)
        }

        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let copyStatus = SecCodeCopySigningInformation(staticCode, flags, &infoCF)
        guard copyStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
            return (nil, true)
        }

        let cdHashHex: String?
        if let uniqueData = info[kSecCodeInfoUnique as String] as? Data, !uniqueData.isEmpty {
            cdHashHex = uniqueData.map { String(format: "%02x", $0) }.joined()
        } else {
            cdHashHex = nil
        }

        let teamID = (info[kSecCodeInfoTeamIdentifier as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sigFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let hasAdHocFlag = (sigFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let isAdHoc = hasAdHocFlag || (teamID == nil || teamID?.isEmpty == true)

        return (cdHashHex, isAdHoc)
    }
}

/// Guidance context displayed when macOS invalidates Full Disk Access after an ad-hoc signed update.
public struct PostUpdatePermissionPrompt: Equatable, Sendable {
    public let previousVersion: String?
    public let currentVersion: String
    public let currentBuild: String
    public let appBundlePath: String
    public let isAppBundle: Bool
    public let triggeredByInAppUpdate: Bool

    public init(
        previousVersion: String?,
        currentVersion: String,
        currentBuild: String,
        appBundlePath: String,
        isAppBundle: Bool = true,
        triggeredByInAppUpdate: Bool
    ) {
        self.previousVersion = previousVersion
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.appBundlePath = appBundlePath
        self.isAppBundle = isAppBundle
        self.triggeredByInAppUpdate = triggeredByInAppUpdate
    }

    /// Path shown to the user for adding Folio in System Settings.
    public var displayAppPath: String {
        isAppBundle ? appBundlePath : "/Applications/Folio.app"
    }
}

/// Template definition for Folio's right-click "New File" menu.
public struct FileTemplate: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let defaultFileName: String
    public let fileExtension: String
    public let symbolName: String
    public let defaultContent: String
    public let isExecutable: Bool
    public let isCustom: Bool
    public let sourceFileURL: URL?

    public init(
        id: String,
        name: String,
        defaultFileName: String,
        fileExtension: String,
        symbolName: String,
        defaultContent: String = "",
        isExecutable: Bool = false,
        isCustom: Bool = false,
        sourceFileURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.defaultFileName = defaultFileName
        self.fileExtension = fileExtension
        self.symbolName = symbolName
        self.defaultContent = defaultContent
        self.isExecutable = isExecutable
        self.isCustom = isCustom
        self.sourceFileURL = sourceFileURL
    }
}

public enum SystemIntegrationError: LocalizedError, Sendable {
    case commandFailed(String)
    case invalidDestination(String)
    case fileCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .commandFailed(let msg): return "系统配置命令失败：\(msg)"
        case .invalidDestination(let path): return "目标路径不可写或不是本地文件夹：\(path)"
        case .fileCreationFailed(let msg): return "无法创建新文件：\(msg)"
        }
    }
}

/// Manages macOS Finder replacement (`NSFileViewer`), Full Disk Access permission checks &
/// System Settings deep links, and built-in + custom New File templates.
@MainActor
@Observable
public final class SystemIntegrationManager {
    public static let shared = SystemIntegrationManager()

    /// Bundle identifier registered when Folio takes over macOS default folder viewing.
    /// Kept as the fallback constant for source compatibility (and for CLI/test/non-.app runs where
    /// `Bundle.main.bundleIdentifier` is unavailable).
    public static let folioBundleIdentifier = "com.folio.filemanager"

    /// Resolves the bundle identifier of the running (or injected) app bundle so `NSFileViewer`
    /// registration, LaunchServices lookups and update-bundle validation always agree with the
    /// actual `CFBundleIdentifier` written by `scripts/build-app.sh` (including custom
    /// `FOLIO_BUNDLE_ID` builds).
    ///
    /// Only real `.app` bundles are trusted. Under `swift test` the main bundle can be the
    /// `*.xctest` bundle (whose `Contents/Info.plist` declares a non-nil `CFBundleIdentifier` such
    /// as `filework.FolioTerminalAndSystemTests`), and CLI/dev executables are not `.app` bundles
    /// at all; both must deterministically fall back to `folioBundleIdentifier`
    /// (`com.folio.filemanager`) instead of leaking a test/runner identifier into system settings.
    public static func resolvedBundleIdentifier(for bundle: Bundle = .main) -> String {
        guard bundle.bundleURL.pathExtension.lowercased() == "app" else {
            return folioBundleIdentifier
        }
        if let identifier = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !identifier.isEmpty {
            return identifier
        }
        return folioBundleIdentifier
    }

    /// Bundle identifier of the currently running app (`Bundle.main`), with the
    /// `folioBundleIdentifier` fallback for test/CLI/non-`.app` runs (and for test bundles whose
    /// `Info.plist` is not a real `.app`).
    public static var currentBundleIdentifier: String {
        resolvedBundleIdentifier(for: .main)
    }

    /// Deep-link URL directly to macOS Privacy & Security -> Full Disk Access.
    public static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    private enum FDADefaultsKey {
        static let wasPreviouslyGranted = "folio.fda.wasPreviouslyGranted"
        static let lastRecordedIdentity = "folio.fda.lastRecordedIdentity"
        static let lastRecordedVersion = "folio.fda.lastRecordedVersion"
        static let pendingUpdateFromVersion = "folio.fda.pendingUpdateFromVersion"
        static let pendingUpdateTargetVersion = "folio.fda.pendingUpdateTargetVersion"
        static let pendingUpdateHadFDA = "folio.fda.pendingUpdateHadFDA"
        static let activeReauthIdentity = "folio.fda.activeReauthIdentity"
        static let activeReauthFromVersion = "folio.fda.activeReauthFromVersion"
        static let activeReauthTriggeredByInAppUpdate = "folio.fda.activeReauthTriggeredByInAppUpdate"
        static let dismissedPromptIdentity = "folio.fda.dismissedPromptIdentity"
    }

    public private(set) var isDefaultFileViewer: Bool = false
    public private(set) var currentFileViewerBundleID: String?
    public private(set) var fullDiskAccessStatus: FullDiskAccessStatus = .unknown
    public private(set) var templates: [FileTemplate] = []
    public private(set) var currentBinaryIdentity: AppBinaryIdentity
    public private(set) var postUpdatePermissionPrompt: PostUpdatePermissionPrompt?
    public private(set) var shouldPresentPostUpdatePermissionSheet: Bool = false
    public private(set) var didDetectBinaryUpdateOnLaunch: Bool = false

    public var hasFullDiskAccess: Bool {
        fullDiskAccessStatus == .granted
    }

    /// True while a post-update Full Disk Access invalidation has been detected and permission is not yet restored.
    public var needsPostUpdatePermissionAttention: Bool {
        postUpdatePermissionPrompt != nil && !hasFullDiskAccess
    }

    /// True when the running bundle uses ad-hoc / unnotarized signing (no Apple Developer Team ID).
    public var isCurrentBundleAdHocSigned: Bool {
        currentBinaryIdentity.isAdHocSigned
    }

    /// Directory where users can place arbitrary files to appear in the New File template menu.
    public let customTemplatesDirectory: URL

    /// Bundle identifier used for every system integration write/read (`NSFileViewer`,
    /// LaunchServices registration and stale-instance lookup). Resolved from the injected
    /// `bundle`, falling back to `folioBundleIdentifier`.
    public let bundleIdentifier: String

    @ObservationIgnored
    private let userDefaults: UserDefaults

    @ObservationIgnored
    private let bundle: Bundle

    @ObservationIgnored
    private let fullDiskAccessProbe: (@Sendable () -> FullDiskAccessStatus)?

    /// Test seam: replaces `/usr/bin/defaults` invocations when provided.
    @ObservationIgnored
    private let defaultsCommandRunner: (([String]) -> (exitCode: Int32, stdout: String, stderr: String))?

    /// Test seam: replaces the in-process `UserDefaults.standard.persistentDomain(forName: .globalDomain)`
    /// read when provided (returning `nil` forces the `defaults read -g` fallback path).
    @ObservationIgnored
    private let globalDefaultsProvider: (() -> [String: Any]?)?

    /// Test seam: replaces the real `lsregister -f` LaunchServices refresh when provided.
    @ObservationIgnored
    private let launchServicesRegistrar: ((URL) -> Void)?

    public static let builtInTemplates: [FileTemplate] = [
        FileTemplate(
            id: "builtin.markdown",
            name: "Markdown 文档",
            defaultFileName: "新建文档.md",
            fileExtension: "md",
            symbolName: "doc.text",
            defaultContent: "# 新建文档\n\n"
        ),
        FileTemplate(
            id: "builtin.plaintext",
            name: "纯文本文档",
            defaultFileName: "新建文本.txt",
            fileExtension: "txt",
            symbolName: "doc.plaintext",
            defaultContent: ""
        ),
        FileTemplate(
            id: "builtin.swift",
            name: "Swift 源码",
            defaultFileName: "NewFile.swift",
            fileExtension: "swift",
            symbolName: "chevron.left.forwardslash.chevron.right",
            defaultContent: "import Foundation\n\n"
        ),
        FileTemplate(
            id: "builtin.json",
            name: "JSON 配置",
            defaultFileName: "config.json",
            fileExtension: "json",
            symbolName: "curlybraces",
            defaultContent: "{\n  \n}\n"
        ),
        FileTemplate(
            id: "builtin.shell",
            name: "Shell 脚本",
            defaultFileName: "script.sh",
            fileExtension: "sh",
            symbolName: "terminal",
            defaultContent: "#!/usr/bin/env zsh\nset -euo pipefail\n\n",
            isExecutable: true
        )
    ]

    public init(
        customTemplatesDirectory: URL? = nil,
        userDefaults: UserDefaults = .standard,
        bundle: Bundle = .main,
        fullDiskAccessProbe: (@Sendable () -> FullDiskAccessStatus)? = nil,
        currentIdentity: AppBinaryIdentity? = nil,
        defaultsCommandRunner: (([String]) -> (exitCode: Int32, stdout: String, stderr: String))? = nil,
        globalDefaultsProvider: (() -> [String: Any]?)? = nil,
        launchServicesRegistrar: ((URL) -> Void)? = nil
    ) {
        self.userDefaults = userDefaults
        self.bundle = bundle
        self.bundleIdentifier = Self.resolvedBundleIdentifier(for: bundle)
        self.fullDiskAccessProbe = fullDiskAccessProbe
        self.defaultsCommandRunner = defaultsCommandRunner
        self.globalDefaultsProvider = globalDefaultsProvider
        self.launchServicesRegistrar = launchServicesRegistrar
        self.currentBinaryIdentity = currentIdentity ?? AppBinaryIdentity.resolve(for: bundle)

        if let customTemplatesDirectory {
            self.customTemplatesDirectory = customTemplatesDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.customTemplatesDirectory = appSupport
                .appendingPathComponent("Folio", isDirectory: true)
                .appendingPathComponent("Templates", isDirectory: true)
        }

        refreshAllStatus()
    }

    // MARK: - Combined Refresh

    public func refreshAllStatus() {
        refreshDefaultFileViewerStatus()
        _ = refreshFullDiskAccessStatus()
        reloadTemplates()
    }

    // MARK: - NSFileViewer System Replacement

    /// Checks whether global `NSFileViewer` is currently configured to this app's bundle identifier.
    public func refreshDefaultFileViewerStatus() {
        // Note: an injected provider returning `nil` means "treat the global domain as unread /
        // fall through to `defaults read`", so it must not be coalesced with `??` (a double
        // optional would fall back to the real user domain instead).
        let globalDomain: [String: Any]?
        if let globalDefaultsProvider {
            globalDomain = globalDefaultsProvider()
        } else {
            globalDomain = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        }
        if let configured = globalDomain?["NSFileViewer"] as? String, !configured.isEmpty {
            currentFileViewerBundleID = configured
            isDefaultFileViewer = (configured == bundleIdentifier)
            return
        }

        // Cross-check via `/usr/bin/defaults read -g NSFileViewer` in case defaults changed externally.
        let result = runDefaults(["read", "-g", "NSFileViewer"])
        if result.exitCode == 0 {
            let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            currentFileViewerBundleID = value.isEmpty ? nil : value
            isDefaultFileViewer = (value == bundleIdentifier)
        } else {
            currentFileViewerBundleID = nil
            isDefaultFileViewer = false
        }
    }

    /// One-click sets Folio as the system-wide default `NSFileViewer`
    /// (`defaults write -g NSFileViewer -string <current bundle identifier>`).
    public func enableAsDefaultFileViewer() throws {
        let result = runDefaults(["write", "-g", "NSFileViewer", "-string", bundleIdentifier])
        guard result.exitCode == 0 else {
            throw SystemIntegrationError.commandFailed(result.stderr.isEmpty ? "无法写入 NSFileViewer" : result.stderr)
        }

        // Refresh LaunchServices registration for the running .app bundle so macOS immediately picks up
        // `CFBundleDocumentTypes` (including `public.item` Viewer support required by sandboxed apps like WeChat).
        registerCurrentAppBundleWithLaunchServices()

        refreshDefaultFileViewerStatus()
    }

    /// One-click restores Apple Finder as the default system file viewer (`defaults delete -g NSFileViewer`).
    public func restoreAppleFinder() throws {
        let result = runDefaults(["delete", "-g", "NSFileViewer"])
        // `defaults delete` exits 1 if the key does not exist — treat that as already restored.
        if result.exitCode != 0 && !result.stderr.localizedCaseInsensitiveContains("not found") && !result.stderr.localizedCaseInsensitiveContains("does not exist") {
            throw SystemIntegrationError.commandFailed(result.stderr.isEmpty ? "无法删除 NSFileViewer" : result.stderr)
        }

        refreshDefaultFileViewerStatus()
    }

    // MARK: - Full Disk Access (FDA) Detection & Post-Update Re-Authorization Guidance

    /// Performs a non-destructive read-only probe of TCC-protected paths without prompting or crashing,
    /// and updates post-update permission re-authorization state when an ad-hoc binary change invalidates FDA.
    @discardableResult
    public func refreshFullDiskAccessStatus() -> FullDiskAccessStatus {
        let status = fullDiskAccessProbe?() ?? Self.probeSystemFullDiskAccess()
        fullDiskAccessStatus = status
        evaluatePostUpdatePermissionState(for: status)
        return status
    }

    nonisolated private static func probeSystemFullDiskAccess() -> FullDiskAccessStatus {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let protectedDirectories = [
            "\(home)/Library/Safari",
            "\(home)/Library/Mail",
            "\(home)/Library/Messages"
        ]

        var sawDenied = false

        for dirPath in protectedDirectories {
            var st = stat()
            guard stat(dirPath, &st) == 0 else { continue }
            if let dir = opendir(dirPath) {
                closedir(dir)
                return .granted
            } else if errno == EPERM || errno == EACCES {
                sawDenied = true
            }
        }

        // Fallback probe against system TCC database (always exists on macOS; readable only with FDA).
        let tccPath = "/Library/Application Support/com.apple.TCC/TCC.db"
        let fd = Darwin.open(tccPath, O_RDONLY)
        if fd >= 0 {
            Darwin.close(fd)
            return .granted
        } else if errno == EPERM || errno == EACCES {
            sawDenied = true
        }

        return sawDenied ? .denied : .unknown
    }

    /// Records that Folio is about to replace itself and restart via the built-in GitHub updater,
    /// so the relaunched version can guide the user if macOS invalidated ad-hoc TCC permissions.
    public func recordPendingInAppUpdate(fromVersion: String, targetVersion: String) {
        let hadFDA = refreshFullDiskAccessStatus().isGranted
            || userDefaults.bool(forKey: FDADefaultsKey.wasPreviouslyGranted)
        Self.recordPendingInAppUpdate(
            fromVersion: fromVersion,
            targetVersion: targetVersion,
            hadFullDiskAccess: hadFDA,
            in: userDefaults
        )
    }

    public static func recordPendingInAppUpdate(
        fromVersion: String,
        targetVersion: String,
        hadFullDiskAccess: Bool,
        in userDefaults: UserDefaults = .standard
    ) {
        userDefaults.set(fromVersion, forKey: FDADefaultsKey.pendingUpdateFromVersion)
        userDefaults.set(targetVersion, forKey: FDADefaultsKey.pendingUpdateTargetVersion)
        userDefaults.set(hadFullDiskAccess, forKey: FDADefaultsKey.pendingUpdateHadFDA)
        if hadFullDiskAccess {
            userDefaults.set(true, forKey: FDADefaultsKey.wasPreviouslyGranted)
        }
    }

    /// Suppresses automatic presentation of the post-update permission sheet for the current app build,
    /// while preserving `postUpdatePermissionPrompt` for Settings and the subtle toolbar indicator.
    public func dismissPostUpdatePermissionSheet() {
        userDefaults.set(currentBinaryIdentity.storageKey, forKey: FDADefaultsKey.dismissedPromptIdentity)
        shouldPresentPostUpdatePermissionSheet = false
    }

    /// Returns the active post-update prompt, or builds a generic guidance context for the running version
    /// when invoked manually from Settings or diagnostic flags.
    public func makeCurrentPermissionGuidePrompt() -> PostUpdatePermissionPrompt {
        if let existing = postUpdatePermissionPrompt {
            return existing
        }
        return PostUpdatePermissionPrompt(
            previousVersion: nil,
            currentVersion: currentBinaryIdentity.version,
            currentBuild: currentBinaryIdentity.build,
            appBundlePath: currentBinaryIdentity.bundlePath,
            isAppBundle: currentBinaryIdentity.isAppBundle,
            triggeredByInAppUpdate: false
        )
    }

    /// Opens macOS System Settings directly to Privacy & Security -> Full Disk Access.
    @discardableResult
    public func openFullDiskAccessSettings() -> Bool {
        NSWorkspace.shared.open(Self.fullDiskAccessSettingsURL)
    }

    /// Reveals the running `Folio.app` (or `/Applications`) directly in Apple Finder so the user
    /// can drag or select it in System Settings even when Folio is set as `NSFileViewer`.
    @discardableResult
    public func revealCurrentAppInFinder() -> Bool {
        let fm = FileManager.default
        let targetURL: URL
        if currentBinaryIdentity.isAppBundle, fm.fileExists(atPath: currentBinaryIdentity.bundlePath) {
            targetURL = URL(fileURLWithPath: currentBinaryIdentity.bundlePath)
        } else {
            let standardApp = URL(fileURLWithPath: "/Applications/Folio.app")
            targetURL = fm.fileExists(atPath: standardApp.path)
                ? standardApp
                : URL(fileURLWithPath: "/Applications", isDirectory: true)
        }

        if !isDefaultFileViewer {
            NSWorkspace.shared.activateFileViewerSelecting([targetURL])
            return true
        }

        if let finderURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder") {
            let folderToOpen = targetURL.pathExtension.lowercased() == "app"
                ? targetURL.deletingLastPathComponent()
                : targetURL
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([folderToOpen], withApplicationAt: finderURL, configuration: config)
            return true
        }

        NSWorkspace.shared.activateFileViewerSelecting([targetURL])
        return true
    }

    /// Copies the running app path (e.g. `/Applications/Folio.app`) to the clipboard for quick ⌘⇧G selection.
    @discardableResult
    public func copyCurrentAppPathToPasteboard() -> String {
        let path = currentBinaryIdentity.isAppBundle ? currentBinaryIdentity.bundlePath : "/Applications/Folio.app"
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
        return path
    }

    /// Value snapshot of a running macOS application used for deterministic stale-instance filtering.
    internal struct RunningAppSnapshot: Equatable, Sendable {
        let pid: Int32
        let launchDate: Date?
        let bundlePath: String?
        let executablePath: String?
        let executableExistsOnDisk: Bool
    }

    /// Deterministically identifies older duplicate Folio instances left behind by a previous
    /// version's updater (e.g., when an open modal sheet blocked `NSApp.terminate(nil)`).
    internal static func selectStaleDuplicatePIDs(
        currentPID: Int32,
        currentLaunchDate: Date?,
        currentBundlePath: String,
        didDetectBinaryUpdate: Bool,
        candidates: [RunningAppSnapshot]
    ) -> [Int32] {
        candidates.compactMap { app in
            guard app.pid != currentPID else { return nil }
            let isGhostDeletedBinary = (app.executablePath != nil && !app.executableExistsOnDisk)
            let isSameBundlePath = (app.bundlePath == currentBundlePath)
            let isStrictlyOlder: Bool
            if let currentLaunchDate, let otherLaunchDate = app.launchDate {
                isStrictlyOlder = otherLaunchDate < currentLaunchDate
            } else {
                isStrictlyOlder = false
            }

            if isGhostDeletedBinary || ((didDetectBinaryUpdate || isSameBundlePath) && isStrictlyOlder) {
                return app.pid
            }
            return nil
        }
    }

    /// Terminates any lingering older duplicate instance of Folio at the same bundle path
    /// (for instance, when upgrading from v1.1.1 / v1.2.0 whose open update sheet deferred quit).
    public func terminateStaleDuplicateInstancesIfNeeded() {
        guard currentBinaryIdentity.isAppBundle else { return }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let currentApp = NSRunningApplication.current
        let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleIdentifier
        )
        let fm = FileManager.default
        let snapshots = running.map { app in
            let execPath = app.executableURL?.path
            let exists = execPath.map { fm.fileExists(atPath: $0) } ?? true
            return RunningAppSnapshot(
                pid: app.processIdentifier,
                launchDate: app.launchDate,
                bundlePath: app.bundleURL?.path,
                executablePath: execPath,
                executableExistsOnDisk: exists
            )
        }

        let stalePIDs = Set(
            Self.selectStaleDuplicatePIDs(
                currentPID: currentPID,
                currentLaunchDate: currentApp.launchDate,
                currentBundlePath: currentBinaryIdentity.bundlePath,
                didDetectBinaryUpdate: didDetectBinaryUpdateOnLaunch,
                candidates: snapshots
            )
        )
        guard !stalePIDs.isEmpty else { return }

        let staleApps = running.filter { stalePIDs.contains($0.processIdentifier) }
        for stale in staleApps {
            _ = stale.terminate()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            for stale in staleApps where !stale.isTerminated {
                _ = stale.forceTerminate()
            }
            NSApp?.activate(ignoringOtherApps: true)
        }
    }

    /// Cleanly dismisses all attached modal sheets (which otherwise cause AppKit to silently refuse
    /// `NSApp.terminate(nil)`), flushes preferences, requests normal app termination, and guarantees
    /// process exit via a brief fallback timer so updater/relaunch helpers never spawn a second icon.
    public static func terminateApplicationForRelaunch(userDefaults: UserDefaults = .standard) {
        userDefaults.synchronize()

        if let app = NSApp {
            for window in app.windows {
                for sheet in window.sheets {
                    window.endSheet(sheet)
                    sheet.orderOut(nil)
                }
            }
            if app.modalWindow != nil {
                app.abortModal()
            }
            app.terminate(nil)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            GlobalHotkeyManager.shared.unregister()
            Darwin.exit(0)
        }
    }

    nonisolated internal static func buildRelaunchScript(targetPID: Int32, appPath: String) -> String {
        let quotedPath = "'" + appPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        #!/bin/bash
        set -u
        TARGET_PID=\(targetPID)
        APP_PATH=\(quotedPath)

        wait_for_exit() {
          local loops="$1"
          for _ in $(seq 1 "$loops"); do
            if ! kill -0 "$TARGET_PID" 2>/dev/null; then
              return 0
            fi
            sleep 0.15
          done
          return 1
        }

        if ! wait_for_exit 20; then
          kill -TERM "$TARGET_PID" 2>/dev/null || true
          if ! wait_for_exit 15; then
            kill -KILL "$TARGET_PID" 2>/dev/null || true
            wait_for_exit 8 || true
          fi
        fi

        sleep 0.25
        /usr/bin/open "$APP_PATH"
        """
    }

    /// Relaunches the current `.app` bundle cleanly so newly toggled macOS Full Disk Access takes effect.
    @discardableResult
    public func relaunchCurrentApplication() -> Bool {
        guard currentBinaryIdentity.isAppBundle else { return false }
        let appPath = currentBinaryIdentity.bundlePath
        guard FileManager.default.fileExists(atPath: appPath) else { return false }

        let script = Self.buildRelaunchScript(
            targetPID: ProcessInfo.processInfo.processIdentifier,
            appPath: appPath
        )
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("folio-relaunch-\(UUID().uuidString).sh")
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch {
            return false
        }

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = [
            "-c",
            "/usr/bin/nohup /bin/bash -c '\"$1\"; rm -f \"$1\"' _ \"$1\" >/dev/null 2>&1 </dev/null &",
            "_",
            scriptURL.path
        ]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice

        do {
            try launcher.run()
            launcher.waitUntilExit()
            guard launcher.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: scriptURL)
                return false
            }
        } catch {
            try? FileManager.default.removeItem(at: scriptURL)
            return false
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [userDefaults] in
            Self.terminateApplicationForRelaunch(userDefaults: userDefaults)
        }
        return true
    }

    private func evaluatePostUpdatePermissionState(for status: FullDiskAccessStatus) {
        let current = currentBinaryIdentity
        let currentKey = current.storageKey
        let lastIdentity = userDefaults.string(forKey: FDADefaultsKey.lastRecordedIdentity)
        let lastVersion = userDefaults.string(forKey: FDADefaultsKey.lastRecordedVersion)
        let pendingFrom = userDefaults.string(forKey: FDADefaultsKey.pendingUpdateFromVersion)
        let pendingTarget = userDefaults.string(forKey: FDADefaultsKey.pendingUpdateTargetVersion)

        let identityChanged = (lastIdentity != nil && lastIdentity != currentKey)
        let matchedInAppUpdate = pendingFrom != nil && (
            identityChanged
                || pendingTarget == current.version
                || lastIdentity == nil
        )
        if identityChanged || matchedInAppUpdate {
            didDetectBinaryUpdateOnLaunch = true
        }

        if status == .granted {
            userDefaults.set(true, forKey: FDADefaultsKey.wasPreviouslyGranted)
            userDefaults.set(currentKey, forKey: FDADefaultsKey.lastRecordedIdentity)
            userDefaults.set(current.version, forKey: FDADefaultsKey.lastRecordedVersion)
            clearPendingUpdateMarkers()
            clearActiveReauthMarkers()
            userDefaults.removeObject(forKey: FDADefaultsKey.dismissedPromptIdentity)
            postUpdatePermissionPrompt = nil
            shouldPresentPostUpdatePermissionSheet = false
            return
        }

        guard status == .denied else {
            if lastIdentity == nil {
                userDefaults.set(currentKey, forKey: FDADefaultsKey.lastRecordedIdentity)
                userDefaults.set(current.version, forKey: FDADefaultsKey.lastRecordedVersion)
            }
            return
        }

        let wasPreviouslyGranted = userDefaults.bool(forKey: FDADefaultsKey.wasPreviouslyGranted)
        let pendingHadFDA = userDefaults.bool(forKey: FDADefaultsKey.pendingUpdateHadFDA)
        let dismissedIdentity = userDefaults.string(forKey: FDADefaultsKey.dismissedPromptIdentity)

        if matchedInAppUpdate {
            clearPendingUpdateMarkers()
            userDefaults.set(currentKey, forKey: FDADefaultsKey.lastRecordedIdentity)
            userDefaults.set(current.version, forKey: FDADefaultsKey.lastRecordedVersion)

            if pendingHadFDA || wasPreviouslyGranted {
                userDefaults.set(true, forKey: FDADefaultsKey.wasPreviouslyGranted)
                persistActiveReauth(identityKey: currentKey, fromVersion: pendingFrom, triggeredByInAppUpdate: true)
                postUpdatePermissionPrompt = PostUpdatePermissionPrompt(
                    previousVersion: pendingFrom,
                    currentVersion: current.version,
                    currentBuild: current.build,
                    appBundlePath: current.bundlePath,
                    isAppBundle: current.isAppBundle,
                    triggeredByInAppUpdate: true
                )
                shouldPresentPostUpdatePermissionSheet = (dismissedIdentity != currentKey)
            } else {
                clearActiveReauthMarkers()
                postUpdatePermissionPrompt = nil
                shouldPresentPostUpdatePermissionSheet = false
            }
            return
        }

        if identityChanged && wasPreviouslyGranted {
            userDefaults.set(currentKey, forKey: FDADefaultsKey.lastRecordedIdentity)
            userDefaults.set(current.version, forKey: FDADefaultsKey.lastRecordedVersion)
            persistActiveReauth(identityKey: currentKey, fromVersion: lastVersion, triggeredByInAppUpdate: false)
            postUpdatePermissionPrompt = PostUpdatePermissionPrompt(
                previousVersion: lastVersion,
                currentVersion: current.version,
                currentBuild: current.build,
                appBundlePath: current.bundlePath,
                isAppBundle: current.isAppBundle,
                triggeredByInAppUpdate: false
            )
            shouldPresentPostUpdatePermissionSheet = (dismissedIdentity != currentKey)
            return
        }

        let activeReauthIdentity = userDefaults.string(forKey: FDADefaultsKey.activeReauthIdentity)
        if activeReauthIdentity == currentKey && wasPreviouslyGranted {
            let activeFrom = userDefaults.string(forKey: FDADefaultsKey.activeReauthFromVersion)
            let fromInApp = userDefaults.bool(forKey: FDADefaultsKey.activeReauthTriggeredByInAppUpdate)
            postUpdatePermissionPrompt = PostUpdatePermissionPrompt(
                previousVersion: activeFrom,
                currentVersion: current.version,
                currentBuild: current.build,
                appBundlePath: current.bundlePath,
                isAppBundle: current.isAppBundle,
                triggeredByInAppUpdate: fromInApp
            )
            shouldPresentPostUpdatePermissionSheet = (dismissedIdentity != currentKey)
            return
        }

        if lastIdentity != currentKey {
            userDefaults.set(currentKey, forKey: FDADefaultsKey.lastRecordedIdentity)
            userDefaults.set(current.version, forKey: FDADefaultsKey.lastRecordedVersion)
            clearActiveReauthMarkers()
        }
        postUpdatePermissionPrompt = nil
        shouldPresentPostUpdatePermissionSheet = false
    }

    private func persistActiveReauth(identityKey: String, fromVersion: String?, triggeredByInAppUpdate: Bool) {
        userDefaults.set(identityKey, forKey: FDADefaultsKey.activeReauthIdentity)
        if let fromVersion, !fromVersion.isEmpty {
            userDefaults.set(fromVersion, forKey: FDADefaultsKey.activeReauthFromVersion)
        } else {
            userDefaults.removeObject(forKey: FDADefaultsKey.activeReauthFromVersion)
        }
        userDefaults.set(triggeredByInAppUpdate, forKey: FDADefaultsKey.activeReauthTriggeredByInAppUpdate)
    }

    private func clearPendingUpdateMarkers() {
        userDefaults.removeObject(forKey: FDADefaultsKey.pendingUpdateFromVersion)
        userDefaults.removeObject(forKey: FDADefaultsKey.pendingUpdateTargetVersion)
        userDefaults.removeObject(forKey: FDADefaultsKey.pendingUpdateHadFDA)
    }

    private func clearActiveReauthMarkers() {
        userDefaults.removeObject(forKey: FDADefaultsKey.activeReauthIdentity)
        userDefaults.removeObject(forKey: FDADefaultsKey.activeReauthFromVersion)
        userDefaults.removeObject(forKey: FDADefaultsKey.activeReauthTriggeredByInAppUpdate)
    }

    // MARK: - New File Templates

    /// Reloads built-in templates and scans the user's custom templates directory.
    public func reloadTemplates() {
        var combined = Self.builtInTemplates

        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(
            at: customTemplatesDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) {
            let sorted = entries.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for fileURL in sorted {
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                let filename = fileURL.lastPathComponent
                let ext = fileURL.pathExtension
                let displayName = fileURL.deletingPathExtension().lastPathComponent
                combined.append(
                    FileTemplate(
                        id: "custom.\(filename)",
                        name: displayName,
                        defaultFileName: filename,
                        fileExtension: ext,
                        symbolName: "doc.badge.plus",
                        defaultContent: "",
                        isExecutable: fm.isExecutableFile(atPath: fileURL.path),
                        isCustom: true,
                        sourceFileURL: fileURL
                    )
                )
            }
        }

        templates = combined
    }

    /// Creates the custom templates folder if needed and returns its URL.
    @discardableResult
    public func ensureCustomTemplatesDirectoryExists() throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: customTemplatesDirectory.path) {
            try fm.createDirectory(at: customTemplatesDirectory, withIntermediateDirectories: true)
        }
        return customTemplatesDirectory
    }

    /// Opens the custom templates folder in the user's file manager (creating it if necessary).
    public func openCustomTemplatesFolder() {
        if let url = try? ensureCustomTemplatesDirectoryExists() {
            NSWorkspace.shared.open(url)
        }
    }

    /// Creates a new file from a built-in or custom template inside `directoryURL`, automatically
    /// deduplicating the filename (`新建文档 2.md`, etc.) so existing files are never overwritten.
    @discardableResult
    public func createFile(
        from template: FileTemplate,
        in directoryURL: URL,
        customName: String? = nil
    ) throws -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw SystemIntegrationError.invalidDestination(directoryURL.path)
        }

        let desiredName: String
        if let customName, !customName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            desiredName = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            desiredName = template.defaultFileName
        }

        let destinationURL = uniqueDestinationURL(named: desiredName, in: directoryURL)

        do {
            if template.isCustom, let sourceURL = template.sourceFileURL {
                try fm.copyItem(at: sourceURL, to: destinationURL)
            } else {
                let data = Data(template.defaultContent.utf8)
                try data.write(to: destinationURL, options: .withoutOverwriting)
            }

            if template.isExecutable {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destinationURL.path)
            }
            return destinationURL
        } catch {
            throw SystemIntegrationError.fileCreationFailed(error.localizedDescription)
        }
    }

    @discardableResult
    public func createFile(
        from template: FileTemplate,
        in directoryURI: FileURI,
        customName: String? = nil
    ) throws -> FileURI {
        guard let localURL = directoryURI.localFileURL else {
            throw SystemIntegrationError.invalidDestination(directoryURI.displayPath)
        }
        let createdURL = try createFile(from: template, in: localURL, customName: customName)
        return FileURI.fileURL(createdURL)
    }

    // MARK: - Private Helpers

    private func uniqueDestinationURL(named fileName: String, in directoryURL: URL) -> URL {
        let fm = FileManager.default
        let initial = directoryURL.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: initial.path) {
            return initial
        }

        let nsName = fileName as NSString
        let ext = nsName.pathExtension
        let base = ext.isEmpty ? fileName : nsName.deletingPathExtension

        var index = 2
        while true {
            let candidateName = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            let candidateURL = directoryURL.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
            index += 1
        }
    }

    private func registerCurrentAppBundleWithLaunchServices() {
        let bundleURL = bundle.bundleURL
        if let launchServicesRegistrar {
            launchServicesRegistrar(bundleURL)
            return
        }
        guard bundleURL.pathExtension.lowercased() == "app" else { return }
        let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        guard FileManager.default.isExecutableFile(atPath: lsregisterPath) else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsregisterPath)
        process.arguments = ["-f", bundleURL.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    private func runDefaults(_ arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        if let defaultsCommandRunner {
            return defaultsCommandRunner(arguments)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }
}

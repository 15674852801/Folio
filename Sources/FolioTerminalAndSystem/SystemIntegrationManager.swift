import AppKit
import Darwin
import FolioCore
import Foundation
import Observation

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
    public static let folioBundleIdentifier = "com.folio.filemanager"

    /// Deep-link URL directly to macOS Privacy & Security -> Full Disk Access.
    public static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    public private(set) var isDefaultFileViewer: Bool = false
    public private(set) var currentFileViewerBundleID: String?
    public private(set) var fullDiskAccessStatus: FullDiskAccessStatus = .unknown
    public private(set) var templates: [FileTemplate] = []

    public var hasFullDiskAccess: Bool {
        fullDiskAccessStatus == .granted
    }

    /// Directory where users can place arbitrary files to appear in the New File template menu.
    public let customTemplatesDirectory: URL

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

    public init(customTemplatesDirectory: URL? = nil) {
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

    /// Checks whether global `NSFileViewer` is currently configured to `com.folio.filemanager`.
    public func refreshDefaultFileViewerStatus() {
        let globalDomain = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        if let configured = globalDomain?["NSFileViewer"] as? String, !configured.isEmpty {
            currentFileViewerBundleID = configured
            isDefaultFileViewer = (configured == Self.folioBundleIdentifier)
            return
        }

        // Cross-check via `/usr/bin/defaults read -g NSFileViewer` in case defaults changed externally.
        let result = runDefaults(["read", "-g", "NSFileViewer"])
        if result.exitCode == 0 {
            let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            currentFileViewerBundleID = value.isEmpty ? nil : value
            isDefaultFileViewer = (value == Self.folioBundleIdentifier)
        } else {
            currentFileViewerBundleID = nil
            isDefaultFileViewer = false
        }
    }

    /// One-click sets Folio as the system-wide default `NSFileViewer` (`defaults write -g NSFileViewer -string com.folio.filemanager`).
    public func enableAsDefaultFileViewer() throws {
        let result = runDefaults(["write", "-g", "NSFileViewer", "-string", Self.folioBundleIdentifier])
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

    // MARK: - Full Disk Access (FDA) Detection

    /// Performs a non-destructive read-only probe of TCC-protected paths without prompting or crashing.
    @discardableResult
    public func refreshFullDiskAccessStatus() -> FullDiskAccessStatus {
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
                fullDiskAccessStatus = .granted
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
            fullDiskAccessStatus = .granted
            return .granted
        } else if errno == EPERM || errno == EACCES {
            sawDenied = true
        }

        let status: FullDiskAccessStatus = sawDenied ? .denied : .unknown
        fullDiskAccessStatus = status
        return status
    }

    /// Opens macOS System Settings directly to Privacy & Security -> Full Disk Access.
    @discardableResult
    public func openFullDiskAccessSettings() -> Bool {
        NSWorkspace.shared.open(Self.fullDiskAccessSettingsURL)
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
        let bundleURL = Bundle.main.bundleURL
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

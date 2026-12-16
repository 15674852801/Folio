import Foundation
import Testing

/// Automated regression tests for the release/signing scripts, their README documentation,
/// and the installer-guide copy in `scripts/package-release.sh`.
///
/// These tests never build, sign, notarize, or touch the network: every script invocation runs
/// in a temp directory or temp repo copy with mock tool binaries injected through the scripts'
/// documented `FOLIO_*_BIN` / `FOLIO_XCODE_DEVELOPER_DIR` environment overrides.
@Suite("Release Scripts & README Consistency")
struct ReleaseScriptsTests {
    // MARK: - Fixtures

    private struct CommandResult {
        let status: Int32
        let stdout: String
        let stderr: String

        var combined: String {
            stdout + stderr
        }
    }

    private struct MockTools {
        let root: URL
        let security: URL
        let notarytool: URL
        let stapler: URL
        let devDir: URL
        let logFile: URL
        let env: [String: String]
    }

    /// Repo root derived from this file's location (`Tests/FolioTerminalAndSystemTests/...`).
    private static let repoRoot: URL = {
        // Optional harness override (e.g. running this file in an isolated SwiftPM harness).
        if let override = ProcessInfo.processInfo.environment["FOLIO_REPO_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let filePath = #filePath
        let fileURL: URL
        if filePath.hasPrefix("/") {
            fileURL = URL(fileURLWithPath: filePath)
        } else {
            fileURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(filePath)
        }
        return fileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }()

    private static var scriptsDir: URL {
        repoRoot.appendingPathComponent("scripts", isDirectory: true)
    }

    private static var packageReleasePath: String {
        scriptsDir.appendingPathComponent("package-release.sh").path
    }

    private static var checkSigningPath: String {
        scriptsDir.appendingPathComponent("check-signing.sh").path
    }

    private static var buildAppPath: String {
        scriptsDir.appendingPathComponent("build-app.sh").path
    }

    private static var repoPath: String {
        repoRoot.path
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioReleaseScriptsTests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeExecutable(_ content: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Environment used for every spawned script: inherits PATH etc., but strips any real
    /// signing/notary credentials or tool overrides from the developer's shell.
    private func baseEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let strippedKeys = [
            "FOLIO_SIGN_IDENTITY", "FOLIO_TEAM_ID", "FOLIO_NOTARIZE", "FOLIO_NOTARY_PROFILE",
            "FOLIO_ARCH", "FOLIO_GITHUB_REPO", "FOLIO_REQUIRE_DEVELOPER_ID",
            "FOLIO_ENTITLEMENTS", "FOLIO_XCODE_DEVELOPER_DIR", "FOLIO_SKIP_LSREGISTER",
            "FOLIO_SECURITY_BIN", "FOLIO_XCRUN_BIN", "FOLIO_XCODE_SELECT_BIN",
            "FOLIO_NOTARYTOOL_BIN", "FOLIO_STAPLER_BIN", "FOLIO_SHASUM_BIN",
            "FOLIO_SORT_BIN", "FOLIO_AWK_BIN", "FOLIO_BUNDLE_ID",
            "APPLE_API_KEY_PATH", "APPLE_API_KEY_ID", "APPLE_API_ISSUER_ID",
            "DEVELOPER_DIR", "MOCK_SECURITY_MODE", "MOCK_HISTORY_FAIL", "MOCK_LOG"
        ]
        for key in strippedKeys {
            env.removeValue(forKey: key)
        }
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    @discardableResult
    private func run(
        executable: String,
        arguments: [String],
        environment overrides: [String: String] = [:]
    ) throws -> CommandResult {
        var env = baseEnvironment()
        for (key, value) in overrides {
            env[key] = value
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = env
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return CommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }

    // MARK: - Mock tools

    private static let mockSecurityScript = #"""
#!/bin/bash
is_verbose=0
for arg in "$@"; do
  if [[ "$arg" == "-v" ]]; then
    is_verbose=1
  fi
done
mode="${MOCK_SECURITY_MODE:-devid}"
if [[ "$is_verbose" == "1" ]]; then
  case "$mode" in
    devid)
      printf '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Folio Test (TEAM123456)"\n'
      printf '     1 valid identities found\n'
      ;;
    other)
      printf '  1) 1111111111111111111111111111111111111111 "Apple Development: Folio Test (TEAM123456)"\n'
      printf '     1 valid identities found\n'
      ;;
    both)
      printf '  1) 1111111111111111111111111111111111111111 "Apple Development: Folio Test (TEAM123456)"\n'
      printf '  2) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Folio Test (TEAM123456)"\n'
      printf '     2 valid identities found\n'
      ;;
    *)
      printf '     0 valid identities found\n'
      ;;
  esac
else
  printf 'Policy: Code Signing\n'
  printf '  Matching identities\n'
  case "$mode" in
    devid)
      printf '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Folio Test (TEAM123456)"\n'
      ;;
    other)
      printf '  1) 1111111111111111111111111111111111111111 "Apple Development: Folio Test (TEAM123456)"\n'
      ;;
    both)
      printf '  1) 1111111111111111111111111111111111111111 "Apple Development: Folio Test (TEAM123456)"\n'
      printf '  2) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Folio Test (TEAM123456)"\n'
      ;;
    invalid)
      printf '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Developer ID Application: Folio Test (TEAM123456)" (CSSMERR_TP_NOT_TRUSTED)\n'
      ;;
    *)
      printf '     0 identities found\n'
      ;;
  esac
fi
exit 0
"""#

    private static let mockNotarytoolScript = #"""
#!/bin/bash
printf '%s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
if [[ "${1:-}" == "--version" ]]; then
  printf '1.2.3-mock (build 1)\n'
  exit 0
fi
if [[ "${1:-}" == "history" ]]; then
  if [[ "${MOCK_HISTORY_FAIL:-0}" == "1" ]]; then
    printf 'Error: failed to authenticate with Apple notary service (mock)\n' >&2
    exit 1
  fi
  printf 'History is empty (mock)\n'
  exit 0
fi
printf 'unsupported mock notarytool command: %s\n' "$*" >&2
exit 2
"""#

    private static let mockStaplerScript = #"""
#!/bin/bash
printf 'stapler %s\n' "$*" >> "${MOCK_LOG:-/dev/null}"
printf 'The staple and validate action worked! (mock)\n'
exit 0
"""#

    /// Builds a hermetic mock toolchain in `parent` and returns the environment overrides that
    /// point the scripts at it. `devDir` is intentionally an empty directory so `stapler` /
    /// `notarytool` can only be found through the explicit `FOLIO_*_BIN` overrides.
    private func makeMockTools(
        in parent: URL,
        includeNotarytool: Bool = true,
        includeStapler: Bool = true,
        securityMode: String = "devid",
        historyFails: Bool = false
    ) throws -> MockTools {
        let bin = parent.appendingPathComponent("mock-bin", isDirectory: true)
        let devDir = parent.appendingPathComponent("mock-dev", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)

        let security = bin.appendingPathComponent("security")
        let notarytool = bin.appendingPathComponent("notarytool")
        let stapler = bin.appendingPathComponent("stapler")
        let logFile = parent.appendingPathComponent("mock.log")
        try Data().write(to: logFile)

        try writeExecutable(Self.mockSecurityScript, to: security)
        if includeNotarytool {
            try writeExecutable(Self.mockNotarytoolScript, to: notarytool)
        }
        if includeStapler {
            try writeExecutable(Self.mockStaplerScript, to: stapler)
        }

        var env: [String: String] = [
            "FOLIO_SECURITY_BIN": security.path,
            "FOLIO_XCODE_DEVELOPER_DIR": devDir.path,
            "MOCK_SECURITY_MODE": securityMode,
            "MOCK_HISTORY_FAIL": historyFails ? "1" : "0",
            "MOCK_LOG": logFile.path
        ]
        if includeNotarytool {
            env["FOLIO_NOTARYTOOL_BIN"] = notarytool.path
        }
        if includeStapler {
            env["FOLIO_STAPLER_BIN"] = stapler.path
        }
        return MockTools(
            root: parent,
            security: security,
            notarytool: notarytool,
            stapler: stapler,
            devDir: devDir,
            logFile: logFile,
            env: env
        )
    }

    private func mockLog(_ tools: MockTools) throws -> String {
        try String(contentsOf: tools.logFile, encoding: .utf8)
    }

    private func writeMockAPIKey(in dir: URL) throws -> URL {
        let keyURL = dir.appendingPathComponent("AuthKey_TEST123456.p8")
        try Data("-----BEGIN PRIVATE KEY-----\nmock\n-----END PRIVATE KEY-----\n".utf8).write(to: keyURL)
        return keyURL
    }

    /// Returns capture group 1 of every match of `pattern` in `text` (empty when none match).
    private func captureGroups(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        return matches.compactMap { match in
            guard match.numberOfRanges > 1 else { return nil }
            let range = match.range(at: 1)
            guard range.location != NSNotFound else { return nil }
            return nsText.substring(with: range)
        }
    }

    /// Copies the real scripts into a temp repo so fail-fast paths can be exercised without
    /// touching the real `build/` or `dist/` directories.
    private func makeTempRepoCopy(in dir: URL) throws -> URL {
        let repo = dir.appendingPathComponent("repo", isDirectory: true)
        let scripts = repo.appendingPathComponent("scripts", isDirectory: true)
        let lib = scripts.appendingPathComponent("lib", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        for name in ["package-release.sh", "build-app.sh", "check-signing.sh", "Folio.entitlements"] {
            try fm.copyItem(at: Self.scriptsDir.appendingPathComponent(name), to: scripts.appendingPathComponent(name))
        }
        let libDir = Self.scriptsDir.appendingPathComponent("lib", isDirectory: true)
        for item in try fm.contentsOfDirectory(at: libDir, includingPropertiesForKeys: nil) where item.pathExtension == "sh" {
            try fm.copyItem(at: item, to: lib.appendingPathComponent(item.lastPathComponent))
        }
        try fm.createDirectory(
            at: repo.appendingPathComponent("dist/v9.9.9", isDirectory: true),
            withIntermediateDirectories: true
        )
        return repo
    }

    // MARK: - Item 14: README consistency with implementation / test layout

    @Test("Both READMEs list all five test targets, native ZIP parsing, and swift test")
    func readmesDocumentTestTargetsAndArchiveImplementation() throws {
        let zh = try String(contentsOf: Self.repoRoot.appendingPathComponent("README.md"), encoding: .utf8)
        let en = try String(contentsOf: Self.repoRoot.appendingPathComponent("README_EN.md"), encoding: .utf8)

        let targets = [
            "FolioCoreTests",
            "FolioTransferTests",
            "FolioTerminalAndSystemTests",
            "FolioBrowserViewsTests",
            "FolioAppTests"
        ]
        for target in targets {
            #expect(zh.contains(target), "README.md should mention test target \(target)")
            #expect(en.contains(target), "README_EN.md should mention test target \(target)")
        }

        // ZIP: native central-directory reader with encoding auto-detection + manual switch.
        #expect(zh.contains("原生 ZIP"), "README.md should describe the native ZIP reader")
        #expect(zh.contains("中央目录"), "README.md should mention the ZIP central directory")
        #expect(zh.contains("GB18030"), "README.md should list manual ZIP filename encodings")
        #expect(en.contains("native ZIP") || en.contains("Native ZIP"), "README_EN.md should describe the native ZIP reader")
        #expect(en.localizedCaseInsensitiveContains("central directory"), "README_EN.md should mention the ZIP central directory")
        #expect(en.contains("GB18030"), "README_EN.md should list manual ZIP filename encodings")

        // ZIP is no longer described as uniformly read through bsdtar.
        #expect(!zh.contains("基于系统 `bsdtar`（libarchive）免解压直读 `.zip`"), "README.md still claims ZIP is read only via bsdtar")
        #expect(!en.contains("`archive://` via `bsdtar` for ZIP"), "README_EN.md still claims ZIP is read only via bsdtar")
        // TAR/7z and other formats are accurately attributed to bsdtar (libarchive).
        #expect(zh.contains("`bsdtar`（libarchive）"), "README.md should attribute TAR/7z to bsdtar (libarchive)")
        #expect(en.contains("`bsdtar` (libarchive)"), "README_EN.md should attribute TAR/7z to bsdtar (libarchive)")

        // R2-26: mixed-method ZIPs stay native (single exotic members extracted precisely, never
        // a whole-archive bsdtar fallback); external opens use independent working copies that
        // never write back to the original archive/remote file.
        #expect(zh.contains("混合压缩"), "README.md should describe mixed-compression-method ZIP handling")
        #expect(zh.contains("不会因为个别条目把整个归档交给 `bsdtar`"), "README.md should state exotic ZIP members never trigger whole-archive bsdtar fallback")
        #expect(en.contains("Mixed-compression-method ZIPs"), "README_EN.md should describe mixed-compression-method ZIP handling")
        #expect(en.contains("never hands the whole archive back to `bsdtar`"), "README_EN.md should state exotic ZIP members never trigger whole-archive fallback")
        #expect(!zh.contains("其余压缩方式回退 `bsdtar` / `unzip`"), "README.md must not claim whole-archive bsdtar fallback for exotic ZIP methods")
        #expect(!zh.contains("其他格式及异常 ZIP 回退 `bsdtar`"), "README.md must not claim broken/exotic ZIPs fall back to bsdtar")
        #expect(!en.contains("exotic compression methods fall back to `bsdtar`/`unzip`"), "README_EN.md must not claim whole-archive bsdtar fallback for exotic ZIP methods")
        #expect(!en.contains("`bsdtar` fallback for other formats and broken/exotic ZIPs"), "README_EN.md must not claim broken/exotic ZIPs fall back to bsdtar")
        #expect(zh.contains("独立工作副本"), "README.md should document the independent working-copy model")
        #expect(zh.contains("FolioWorkingCopies"), "README.md should document the working-copy directory")
        #expect(zh.contains("不会写回"), "README.md should state edits do not write back")
        #expect(zh.contains("不会回写原压缩包或远程文件"), "README.md should state edits never write back to the original archive or remote file")
        #expect(zh.contains("FolioArchiveWorkspaces"), "README.md should document remote/nested archive workspaces")
        #expect(en.contains("Independent Working Copies"), "README_EN.md should document the independent working-copy model")
        #expect(en.contains("FolioWorkingCopies"), "README_EN.md should document the working-copy directory")
        #expect(en.contains("never write back to the original archive or remote file"), "README_EN.md should state edits never write back")
        #expect(en.contains("FolioArchiveWorkspaces"), "README_EN.md should document remote/nested archive workspaces")

        // R2-16: release docs describe isolated staging + atomic commit + deferred --clean.
        #expect(zh.contains("隔离的临时暂存目录"), "README.md should document isolated release staging")
        #expect(zh.contains("原子提交到 `dist/v<VERSION>/`"), "README.md should document the atomic artifact commit")
        #expect(zh.contains("`--clean` 只在提交成功时移除其他架构产物"), "README.md should document deferred --clean semantics")
        #expect(en.contains("isolated temporary staging directory"), "README_EN.md should document isolated release staging")
        #expect(en.contains("atomically committed into `dist/v<VERSION>/`"), "README_EN.md should document the atomic artifact commit")
        #expect(en.contains("`--clean` removes them only on a successful commit"), "README_EN.md should document deferred --clean semantics")

        // Remote protocol description aligned with the real temp-file/streaming implementation.
        for doc in [zh, en] {
            #expect(doc.contains("FolioRemoteTemp"), "READMEs should document per-bookmark WebDAV/S3 temp dir")
            #expect(doc.contains("FolioSFTPCache"), "READMEs should document the SFTP temp cache")
            #expect(doc.contains("ListObjectsV2"), "READMEs should document S3 pagination")
            #expect(doc.contains("207 Multi-Status"), "READMEs should document WebDAV 207 validation")
            #expect(doc.contains("SigV4"), "READMEs should document AWS SigV4")
        }
        #expect(en.contains("per-bookmark"), "README_EN.md should describe per-bookmark temp handling")
        #expect(zh.contains("按书签隔离"), "README.md should describe per-bookmark temp handling")
        #expect(!zh.contains("SFTP 批处理通道与 macOS 原生 SMB 卷宗集成"), "README.md still has the old SFTP wording")

        // How to run the suite is documented in both languages.
        #expect(zh.contains("swift test"), "README.md should mention swift test")
        #expect(en.contains("swift test"), "README_EN.md should mention swift test")
    }

    // MARK: - R2-27: dynamic version/build consistency (passes now at 1.4.0/8 and after a bump to 1.4.1/9)

    /// Version/build defaults are discovered dynamically from `build-app.sh` instead of being
    /// pinned in the test. Bumping `build-app.sh`, `package-release.sh`, and both READMEs from
    /// `1.4.0`/`8` to `1.4.1`/`9` (the release step) keeps this test green without editing it.
    @Test("README versions, build-app defaults, and package-release defaults agree dynamically (1.4.0/8 now; 1.4.1/9 after bump)")
    func releaseVersionAndBuildDefaultsAreConsistent() throws {
        let buildApp = try String(contentsOfFile: Self.buildAppPath, encoding: .utf8)
        let packageRelease = try String(contentsOfFile: Self.packageReleasePath, encoding: .utf8)
        let zh = try String(contentsOf: Self.repoRoot.appendingPathComponent("README.md"), encoding: .utf8)
        let en = try String(contentsOf: Self.repoRoot.appendingPathComponent("README_EN.md"), encoding: .utf8)

        // 1. Parse the source-of-truth defaults from build-app.sh: FOLIO_VERSION:-X / FOLIO_BUILD:-Y.
        let buildVersions = captureGroups(#"FOLIO_VERSION:-([0-9]+\.[0-9]+\.[0-9]+)"#, in: buildApp)
        let buildNumbers = captureGroups(#"FOLIO_BUILD:-([0-9]+)"#, in: buildApp)
        #expect(buildVersions.count == 1, "expected exactly one FOLIO_VERSION code default in build-app.sh, got \(buildVersions)")
        #expect(buildNumbers.count == 1, "expected exactly one FOLIO_BUILD code default in build-app.sh, got \(buildNumbers)")
        let version = try #require(buildVersions.first)
        let build = try #require(buildNumbers.first)
        #expect(buildVersions.allSatisfy { $0 == version }, "build-app.sh FOLIO_VERSION code/doc defaults disagree: \(buildVersions)")
        #expect(buildNumbers.allSatisfy { $0 == build }, "build-app.sh FOLIO_BUILD code/doc defaults disagree: \(buildNumbers)")
        #expect(version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil, "version default '\(version)' must be N.N.N SemVer")
        let positiveBuild = Int(build) ?? 0
        #expect(positiveBuild > 0, "build default '\(build)' must be a positive integer")

        // 2. build-app.sh's documented defaults must match its own code defaults.
        let documentedVersion = captureGroups(#"FOLIO_VERSION[^\n]*\(default: ([0-9]+\.[0-9]+\.[0-9]+)\)"#, in: buildApp)
        let documentedBuild = captureGroups(#"FOLIO_BUILD[^\n]*\(default: ([0-9]+)\)"#, in: buildApp)
        #expect(documentedVersion == [version], "build-app.sh help comment should document version \(version), got \(documentedVersion)")
        #expect(documentedBuild == [build], "build-app.sh help comment should document build \(build), got \(documentedBuild)")

        // 3. package-release.sh positional defaults must match build-app.sh.
        #expect(
            packageRelease.contains("VERSION=\"${POSITIONAL_ARGS[0]:-\(version)}\""),
            "package-release.sh VERSION default must match build-app.sh (\(version))"
        )
        #expect(
            packageRelease.contains("BUILD_NUM=\"${POSITIONAL_ARGS[1]:-\(build)}\""),
            "package-release.sh BUILD_NUM default must match build-app.sh (\(build))"
        )

        // 4. Both READMEs must name the same release version in their badge + download names,
        //    with no stale previous default version left behind in those places.
        for (name, doc) in [("README.md", zh), ("README_EN.md", en)] {
            let badgeVersions = captureGroups(#"Release-v([0-9]+\.[0-9]+\.[0-9]+)"#, in: doc)
            #expect(!badgeVersions.isEmpty, "\(name) should contain a Release-vX badge")
            #expect(Set(badgeVersions) == [version], "\(name) badge version(s) \(badgeVersions) should all match \(version)")

            let badgeAltVersions = captureGroups(#"alt="Release v([0-9]+\.[0-9]+\.[0-9]+)""#, in: doc)
            #expect(Set(badgeAltVersions) == [version], "\(name) badge alt version(s) \(badgeAltVersions) should all match \(version)")

            let downloadVersions = captureGroups(#"Folio-v([0-9]+\.[0-9]+\.[0-9]+)-macos-[A-Za-z0-9_]+\.(?:dmg|zip)"#, in: doc)
            #expect(!downloadVersions.isEmpty, "\(name) should name a versioned Folio-vX-macos-... download")
            #expect(Set(downloadVersions) == [version], "\(name) download name version(s) \(downloadVersions) should all match \(version)")
            #expect(doc.contains("Folio-v\(version)-macos-arm64.dmg"), "\(name) should document Folio-v\(version)-macos-arm64.dmg")

            // The release-script example stays a generic example (not tied to the default version).
            #expect(doc.contains("./scripts/package-release.sh --notarize"), "\(name) should keep the documented notarized release command")
        }
    }

    // MARK: - Item 17 (script side): bundle ID fallback only in build-app.sh

    @Test("Only build-app.sh and package-release.sh hardcode the default bundle ID fallback and the plist uses FOLIO_BUNDLE_ID")
    func bundleIDFallbackIsOnlyInBuildApp() throws {
        let fm = FileManager.default
        var shellFiles: [URL] = []
        if let enumerator = fm.enumerator(at: Self.scriptsDir, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "sh" {
                shellFiles.append(url)
            }
        }
        #expect(!shellFiles.isEmpty, "expected to find shell scripts under scripts/")

        var occurrences: [(name: String, count: Int)] = []
        for file in shellFiles {
            let text = try String(contentsOf: file, encoding: .utf8)
            let count = text.components(separatedBy: "com.folio.filemanager").count - 1
            if count > 0 {
                occurrences.append((file.lastPathComponent, count))
            }
        }
        // R5-04: package-release.sh also needs the expected bundle ID to validate an externally
        // supplied FOLIO_APP_BUNDLE_PATH before compiling, so the default fallback is allowed in
        // exactly these two scripts (producer + pre-build validator) and nowhere else.
        // The shell test suite also uses the real default bundle ID as its validation fixture.
        #expect(Set(occurrences.map(\.name)) == ["build-app.sh", "package-release.sh", "test-release-artifacts.sh"],
                "com.folio.filemanager should appear only in build-app.sh, package-release.sh and the shell test fixture, got: \(occurrences)")

        let buildSource = try String(contentsOfFile: Self.buildAppPath, encoding: .utf8)
        let fallbackAssignment = "BUNDLE_ID=\"${FOLIO_BUNDLE_ID:-com.folio.filemanager}\""
        #expect(
            buildSource.components(separatedBy: fallbackAssignment).count - 1 == 1,
            "build-app.sh should use the hardcoded bundle ID only as the single FOLIO_BUNDLE_ID default fallback"
        )
        let packageSource = try String(contentsOfFile: Self.packageReleasePath, encoding: .utf8)
        let packageFallbackAssignment = "APP_BUNDLE_ID=\"${FOLIO_BUNDLE_ID:-com.folio.filemanager}\""
        #expect(
            packageSource.components(separatedBy: packageFallbackAssignment).count - 1 == 1,
            "package-release.sh should use the hardcoded bundle ID only as the single FOLIO_BUNDLE_ID fallback for pre-build validation"
        )
        #expect(buildSource.contains("<string>${BUNDLE_ID}</string>"), "Info.plist should interpolate the resolved bundle ID")
        #expect(buildSource.contains("FOLIO_BUNDLE_ID             CFBundleIdentifier"), "build-app.sh help should document FOLIO_BUNDLE_ID")
    }

    // MARK: - Item 18 (script side): objective installer-guide copy

    @Test("Installer guide copy removes absolute permission promises and gives objective FDA guidance")
    func installerGuideCopyIsObjective() throws {
        let source = try String(contentsOfFile: Self.packageReleasePath, encoding: .utf8)

        let forbiddenPhrases = [
            "此后通过应用内",
            "将持续保留权限",
            "无需反复重新授权",
            "自动持久保留",
            "首次从早期未签名",
            "首次升级到正式签名版",
            "系统会要求重新授权一次磁盘权限",
            "持续保留权限"
        ]
        for phrase in forbiddenPhrases {
            #expect(!source.contains(phrase), "package-release.sh must not contain absolute promise phrase: \(phrase)")
        }

        let requiredPhrases = [
            "系统设置 → 隐私与安全性 → 完全磁盘访问权限",
            "移除旧的 Folio 条目",
            "重新添加当前的 /Applications/Folio.app",
            "若 macOS 提示未获得完全磁盘访问权限"
        ]
        for phrase in requiredPhrases {
            #expect(source.contains(phrase), "package-release.sh installer guide should contain objective wording: \(phrase)")
        }
    }

    // MARK: - Item 15: release artifact helper shell suite

    @Test("Release artifact shell suite passes (multi-arch preservation, atomic staging, end-to-end failures, clean, fail-fast)")
    func releaseArtifactShellSuitePasses() throws {
        let suite = Self.scriptsDir.appendingPathComponent("tests/test-release-artifacts.sh")
        #expect(FileManager.default.isExecutableFile(atPath: suite.path), "shell test suite must be executable")
        let result = try run(executable: "/bin/bash", arguments: [suite.path])
        #expect(result.status == 0, "release artifact shell suite failed:\n\(result.combined)")
        #expect(!result.combined.contains("FAIL:"), "release artifact shell suite reported failures:\n\(result.combined)")
        let summary = result.stdout
            .split(separator: "\n")
            .map(String.init)
            .first { $0.hasPrefix("Summary: ") }
        #expect(summary?.hasSuffix(" 0 failed") == true, "unexpected shell suite summary: \(summary ?? "<none>")")
        let passCount = result.stdout
            .split(separator: "\n")
            .filter { $0.hasPrefix("PASS: ") }
            .count
        #expect(passCount >= 40, "expected the shell suite to execute its full PASS set, got \(passCount)")
    }

    @Test("package-release --help documents --clean and exits 0 without touching dist")
    func packageReleaseHelpDocumentsClean() throws {
        let result = try run(executable: "/bin/bash", arguments: [Self.packageReleasePath, "--help"])
        #expect(result.status == 0)
        #expect(result.combined.contains("--clean"), "--help should document --clean")
        #expect(result.combined.contains("SHA256SUMS.txt"))
        #expect(!result.combined.contains("==> Packaging Folio"), "--help must exit before any packaging work")
    }

    // MARK: - Item 16: check-signing.sh readiness checks

    @Test("check-signing rejects a nonexistent explicit FOLIO_SIGN_IDENTITY")
    func checkSigningRejectsMissingExplicitIdentity() throws {
        let dir = try makeTempDir("missing-identity")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir)
        var env = tools.env
        env["FOLIO_SIGN_IDENTITY"] = "Developer ID Application: Missing (TEAM123456)"

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: env)
        #expect(result.status != 0, "check-signing must exit nonzero for a missing explicit identity")
        #expect(result.combined.contains("Developer ID Application: Missing (TEAM123456)"), "output should identify the missing identity")
        #expect(result.combined.contains("不存在"), "output should say the identity was not found")
        #expect(!result.combined.contains("环境全部就绪"), "must not report all-ready")
        // Notary profile is still validated and reported, but the overall result stays not-ready.
        #expect(result.combined.contains("公证钥匙串配置「folio-notary」验证通过"))
    }

    @Test("check-signing rejects an untrusted explicit identity and a non-Developer-ID certificate")
    func checkSigningRejectsInvalidAndNonDeveloperIDIdentities() throws {
        let dir = try makeTempDir("invalid-identity")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir, securityMode: "invalid")
        var env = tools.env
        env["FOLIO_SIGN_IDENTITY"] = "Developer ID Application: Folio Test (TEAM123456)"

        let invalidResult = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: env)
        #expect(invalidResult.status != 0, "an identity present only in the untrusted list must fail readiness")
        #expect(invalidResult.combined.contains("存在但无效"), "output should distinguish invalid from missing")
        #expect(!invalidResult.combined.contains("环境全部就绪"))

        var otherEnv = tools.env
        otherEnv["MOCK_SECURITY_MODE"] = "other"
        otherEnv["FOLIO_SIGN_IDENTITY"] = "Apple Development: Folio Test (TEAM123456)"
        let otherResult = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: otherEnv)
        #expect(otherResult.status != 0, "a non-Developer-ID explicit identity must fail readiness")
        #expect(otherResult.combined.contains("不是 Developer ID Application 证书"), "output should report the certificate type mismatch")
        #expect(!otherResult.combined.contains("环境全部就绪"))
    }

    @Test("check-signing accepts an explicit Developer ID identity specified by fingerprint")
    func checkSigningAcceptsExplicitIdentityFingerprint() throws {
        let dir = try makeTempDir("fingerprint-identity")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir)
        var env = tools.env
        env["FOLIO_SIGN_IDENTITY"] = "0123456789ABCDEF0123456789ABCDEF01234567"

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: env)
        #expect(result.status == 0, "valid Developer ID identity fingerprint should pass:\n\(result.combined)")
        #expect(result.combined.contains("Developer ID Application: Folio Test (TEAM123456)"))
        #expect(result.combined.contains("环境全部就绪"))
    }

    @Test("check-signing passes when identity, notary profile, notarytool, and stapler are all ready")
    func checkSigningPassesWhenReady() throws {
        let dir = try makeTempDir("ready")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir)

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: tools.env)
        #expect(result.status == 0, "fully ready environment should exit 0:\n\(result.combined)")
        #expect(result.combined.contains("notarytool: 1.2.3-mock"), "notarytool should be reported with its version")
        #expect(result.combined.contains("stapler: available"), "stapler should be reported as available")
        #expect(result.combined.contains("Developer ID Application: Folio Test (TEAM123456)"))
        #expect(result.combined.contains("环境全部就绪"))
        // Real validation actually invoked notarytool history (not just a file-existence check).
        let log = try mockLog(tools)
        #expect(log.contains("--version"))
        #expect(log.contains("history --keychain-profile folio-notary"))
    }

    @Test("check-signing auto-detects Developer ID when other identities also exist")
    func checkSigningAutoDetectsDeveloperIDAmongOtherIdentities() throws {
        let dir = try makeTempDir("auto-detect")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir, securityMode: "both")

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: tools.env)
        #expect(result.status == 0, "auto-detection should pick the Developer ID cert:\n\(result.combined)")
        #expect(result.combined.contains("Developer ID Application: Folio Test (TEAM123456)"))
        #expect(!result.combined.contains("Apple Development: Folio Test (TEAM123456)"))
    }

    @Test("check-signing reports missing stapler separately and does not claim it is available")
    func checkSigningFailsWhenStaplerMissing() throws {
        let dir = try makeTempDir("stapler-missing")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir, includeStapler: false)

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: tools.env)
        #expect(result.status != 0, "missing stapler must make readiness fail")
        #expect(result.combined.contains("notarytool: 1.2.3-mock"), "notarytool should still be reported independently")
        #expect(result.combined.contains("未找到 stapler"), "output should clearly say stapler is missing")
        #expect(!result.combined.contains("stapler: available"), "must not report stapler as available")
        #expect(!result.combined.contains("环境全部就绪"))
    }

    @Test("check-signing reports missing notarytool separately from stapler")
    func checkSigningFailsWhenNotarytoolMissing() throws {
        let dir = try makeTempDir("notarytool-missing")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir, includeNotarytool: false)

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: tools.env)
        #expect(result.status != 0, "missing notarytool must make readiness fail")
        #expect(result.combined.contains("未找到 notarytool"), "output should clearly say notarytool is missing")
        #expect(result.combined.contains("stapler: available"), "stapler should still be reported independently")
        #expect(!result.combined.contains("环境全部就绪"))
    }

    @Test("check-signing does not treat an existing API key file as ready when authentication fails")
    func checkSigningFailsWhenAPIKeyAuthenticationFails() throws {
        let dir = try makeTempDir("api-key-fail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir, historyFails: true)
        let keyURL = try writeMockAPIKey(in: dir)
        var env = tools.env
        env["APPLE_API_KEY_PATH"] = keyURL.path
        env["APPLE_API_KEY_ID"] = "TEST123456"
        env["APPLE_API_ISSUER_ID"] = "11111111-2222-3333-4444-555555555555"

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: env)
        #expect(result.status != 0, "API key file existence alone must not report ready")
        #expect(result.combined.contains("凭据文件存在"), "output should acknowledge the file exists")
        #expect(result.combined.contains("认证未通过"), "output should report authentication failure")
        #expect(!result.combined.contains("认证验证通过"), "must not claim the API key was verified")
        #expect(!result.combined.contains("环境全部就绪"), "must not report all-ready")
        let log = try mockLog(tools)
        #expect(log.contains("history --key \(keyURL.path) --key-id TEST123456 --issuer 11111111-2222-3333-4444-555555555555"),
                "API key mode should be validated via notarytool history")
    }

    @Test("check-signing passes with an API key whose notary history validation succeeds")
    func checkSigningPassesWithVerifiedAPIKey() throws {
        let dir = try makeTempDir("api-key-pass")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir)
        let keyURL = try writeMockAPIKey(in: dir)
        var env = tools.env
        env["APPLE_API_KEY_PATH"] = keyURL.path
        env["APPLE_API_KEY_ID"] = "TEST123456"
        env["APPLE_API_ISSUER_ID"] = "11111111-2222-3333-4444-555555555555"

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: env)
        #expect(result.status == 0, "verified API key should pass readiness:\n\(result.combined)")
        #expect(result.combined.contains("文件存在不等于认证通过"), "output should distinguish file existence from verification")
        #expect(result.combined.contains("App Store Connect API Key 认证验证通过"))
        #expect(result.combined.contains("环境全部就绪"))
        let log = try mockLog(tools)
        #expect(log.contains("history --key \(keyURL.path) --key-id TEST123456 --issuer 11111111-2222-3333-4444-555555555555"))
    }

    @Test("check-signing rejects incomplete API key environment variables")
    func checkSigningFailsForIncompleteAPIKeyEnvironment() throws {
        let dir = try makeTempDir("api-key-incomplete")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tools = try makeMockTools(in: dir)
        let keyURL = try writeMockAPIKey(in: dir)
        var env = tools.env
        env["APPLE_API_KEY_PATH"] = keyURL.path
        env["APPLE_API_KEY_ID"] = "TEST123456"

        let result = try run(executable: "/bin/bash", arguments: [Self.checkSigningPath], environment: env)
        #expect(result.status != 0, "partial API key configuration must not report ready")
        #expect(result.combined.contains("环境变量不完整"))
        #expect(!result.combined.contains("环境全部就绪"))
    }

    // MARK: - Item 16: fail-fast explicit identity in package-release.sh / build-app.sh

    @Test("package-release fails fast on a missing explicit identity and leaves existing artifacts intact")
    func packageReleaseFailsFastForMissingExplicitIdentity() throws {
        let dir = try makeTempDir("package-release-failfast")
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try makeTempRepoCopy(in: dir)
        let tools = try makeMockTools(in: dir)
        let dmg = repo.appendingPathComponent("dist/v9.9.9/Folio-v9.9.9-macos-arm64.dmg")
        let zip = repo.appendingPathComponent("dist/v9.9.9/Folio-v9.9.9-macos-arm64.zip")
        try Data("sentinel-arm64-dmg".utf8).write(to: dmg)
        try Data("sentinel-arm64-zip".utf8).write(to: zip)

        var env = tools.env
        env["FOLIO_SIGN_IDENTITY"] = "Developer ID Application: Missing (TEAM123456)"
        env["FOLIO_ARCH"] = "arm64"
        let script = repo.appendingPathComponent("scripts/package-release.sh").path
        let result = try run(executable: "/bin/bash", arguments: [script, "--clean", "9.9.9"], environment: env)

        #expect(result.status != 0, "--clean with a missing explicit identity must fail fast")
        #expect(result.combined.contains("not found in Keychain"), "error should name the real Keychain check")
        #expect(result.combined.contains("Developer ID Application: Missing (TEAM123456)"), "error should include the requested identity")
        #expect(!result.combined.contains("==> Packaging Folio"), "must fail before build/packaging starts")
        let dmgContent = try String(contentsOf: dmg, encoding: .utf8)
        let zipContent = try String(contentsOf: zip, encoding: .utf8)
        #expect(dmgContent == "sentinel-arm64-dmg", "--clean must not run after a fail-fast identity error")
        #expect(zipContent == "sentinel-arm64-zip")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("build").path), "no build directory should be created")
    }

    @Test("package-release rejects a non-Developer-ID explicit identity when notarization is requested")
    func packageReleaseRejectsNonDeveloperIDIdentityForNotarization() throws {
        let dir = try makeTempDir("package-release-notarize-type")
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try makeTempRepoCopy(in: dir)
        let tools = try makeMockTools(in: dir, securityMode: "other")

        var env = tools.env
        env["FOLIO_SIGN_IDENTITY"] = "Apple Development: Folio Test (TEAM123456)"
        env["FOLIO_ARCH"] = "arm64"
        let script = repo.appendingPathComponent("scripts/package-release.sh").path
        let result = try run(executable: "/bin/bash", arguments: [script, "--notarize", "9.9.9"], environment: env)

        #expect(result.status != 0)
        #expect(result.combined.contains("requires a 'Developer ID Application' certificate"))
        #expect(!result.combined.contains("==> Packaging Folio"), "must fail before build/packaging starts")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("build").path))
    }

    @Test("build-app fails fast on a missing explicit identity before compiling")
    func buildAppFailsFastForMissingExplicitIdentity() throws {
        let dir = try makeTempDir("build-app-failfast")
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try makeTempRepoCopy(in: dir)
        let tools = try makeMockTools(in: dir)

        var env = tools.env
        env["FOLIO_SIGN_IDENTITY"] = "Developer ID Application: Missing (TEAM123456)"
        env["FOLIO_ARCH"] = "arm64"
        let script = repo.appendingPathComponent("scripts/build-app.sh").path
        let result = try run(executable: "/bin/bash", arguments: [script, "release"], environment: env)

        #expect(result.status != 0, "build-app must fail fast for a missing explicit identity")
        #expect(result.combined.contains("not found in Keychain"))
        #expect(result.combined.contains("Developer ID Application: Missing (TEAM123456)"))
        #expect(!result.combined.contains("==> Building FolioApp"), "must fail before invoking swift build")
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("build").path))
    }
}

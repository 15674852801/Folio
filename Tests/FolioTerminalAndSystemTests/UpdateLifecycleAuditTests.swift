import Foundation
import Testing
@testable import FolioTerminalAndSystem

// MARK: - Shared fixtures for batch-3 update lifecycle tests
//
// Used by `UpdateLifecycleAuditTests`, `GitHubUpdateManagerTests` and
// `SystemIntegrationPermissionTests`. Everything here is deterministic and local: synthetic
// Mach-O headers, temp `.app` bundles zipped with `ditto`, and mock CLI binaries (open / ps /
// lsregister / osascript) driven through `FOLIO_UPDATE_*` env overrides so the REAL generated
// replacement script can run end-to-end without launching GUI apps.

enum UpdateAuditFixtures {
    enum FixtureError: Error, CustomStringConvertible {
        case commandFailed(command: String, status: Int32, output: String)

        var description: String {
            switch self {
            case .commandFailed(let command, let status, let output):
                return "\(command) failed with status \(status): \(output)"
            }
        }
    }

    // MARK: Mach-O constants

    static let cpuTypeARM64: UInt32 = 0x0100_000C
    static let cpuTypeX86_64: UInt32 = 0x0100_0007
    static let cpuTypeARM: UInt32 = 12
    static let cpuTypeX86: UInt32 = 7
    static let cpuSubtypeARM64E: UInt32 = 2
    static let cpuSubtypeX86_64H: UInt32 = 8

    // MARK: Mach-O synthetic header builders

    static func appendUInt32(_ value: UInt32, to data: inout Data, littleEndian: Bool) {
        var encoded = littleEndian ? value.littleEndian : value.bigEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }

    static func appendUInt64(_ value: UInt64, to data: inout Data, littleEndian: Bool) {
        var encoded = littleEndian ? value.littleEndian : value.bigEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }

    /// Builds a minimal thin Mach-O header (plus a few zero payload bytes).
    static func machOThin(
        cpuType: UInt32,
        cpuSubtype: UInt32 = 0,
        is64: Bool = true,
        littleEndian: Bool = true
    ) -> Data {
        var data = Data()
        let magic: UInt32 = is64 ? 0xFEED_FACF : 0xFEED_FACE
        appendUInt32(magic, to: &data, littleEndian: littleEndian)
        appendUInt32(cpuType, to: &data, littleEndian: littleEndian)
        appendUInt32(cpuSubtype, to: &data, littleEndian: littleEndian)
        appendUInt32(2, to: &data, littleEndian: littleEndian) // MH_EXECUTE
        appendUInt32(0, to: &data, littleEndian: littleEndian) // ncmds
        appendUInt32(0, to: &data, littleEndian: littleEndian) // sizeofcmds
        appendUInt32(0, to: &data, littleEndian: littleEndian) // flags
        if is64 {
            appendUInt32(0, to: &data, littleEndian: littleEndian) // reserved
        }
        data.append(Data(repeating: 0, count: 16))
        return data
    }

    static func machOThin(architecture: RuntimeArchitecture) -> Data {
        machOThin(cpuType: architecture == .arm64 ? cpuTypeARM64 : cpuTypeX86_64)
    }

    /// Builds a fat/universal header (32-bit `fat_arch` or 64-bit `fat_arch_64` entries).
    /// Fat headers are big-endian by default; `littleEndian: true` exercises `FAT_CIGAM`/`FAT_CIGAM_64`.
    static func machOFat(
        slices: [(cpuType: UInt32, cpuSubtype: UInt32)],
        is64: Bool = false,
        littleEndian: Bool = false
    ) -> Data {
        var data = Data()
        let magic: UInt32 = is64 ? 0xCAFE_BABF : 0xCAFE_BABE
        appendUInt32(magic, to: &data, littleEndian: littleEndian)
        appendUInt32(UInt32(slices.count), to: &data, littleEndian: littleEndian)
        for (index, slice) in slices.enumerated() {
            appendUInt32(slice.cpuType, to: &data, littleEndian: littleEndian)
            appendUInt32(slice.cpuSubtype, to: &data, littleEndian: littleEndian)
            if is64 {
                appendUInt64(UInt64(4096 + index * 4096), to: &data, littleEndian: littleEndian)
                appendUInt64(4096, to: &data, littleEndian: littleEndian)
                appendUInt32(12, to: &data, littleEndian: littleEndian)
                appendUInt32(0, to: &data, littleEndian: littleEndian)
            } else {
                appendUInt32(UInt32(4096 + index * 4096), to: &data, littleEndian: littleEndian)
                appendUInt32(4096, to: &data, littleEndian: littleEndian)
                appendUInt32(12, to: &data, littleEndian: littleEndian)
            }
        }
        return data
    }

    // MARK: Temp dirs, app bundles, archives

    static func makeTempDir(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioBatch3-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func inode(of url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.systemFileNumber] as? NSNumber else {
            return nil
        }
        return number.uint64Value
    }

    static func readText(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Creates a minimal `.app` bundle with `Contents/Info.plist` and an executable.
    /// When `executableData` is nil a thin Mach-O for the current runtime architecture is used.
    static func makeAppBundle(
        at appURL: URL,
        bundleID: String?,
        executableName: String = "Folio",
        version: String = "1.0.0",
        build: String = "1",
        executableData: Data? = nil
    ) throws {
        let fm = FileManager.default
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)

        var plist: [String: Any] = [
            "CFBundleExecutable": executableName,
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "CFBundlePackageType": "APPL"
        ]
        if let bundleID {
            plist["CFBundleIdentifier"] = bundleID
        }
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        let exeURL = macOS.appendingPathComponent(executableName)
        try (executableData ?? machOThin(architecture: .current)).write(to: exeURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)
    }

    /// Zips `appURL` with `ditto -c -k --keepParent` (the same format `extractAndValidateApp`
    /// expects to extract with `ditto -xk`).
    static func zipApp(at appURL: URL, to archiveURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", appURL.path, archiveURL.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw FixtureError.commandFailed(command: "ditto -c -k", status: process.terminationStatus, output: output)
        }
    }

    // MARK: Replacement-script mock environment

    struct ReplacementScriptEnvironment {
        let root: URL
        let targetApp: URL
        let newApp: URL
        let stagingDir: URL
        let mockBinDir: URL
        let openLog: URL
        let psLog: URL
        let lsregisterLog: URL
        let elevationLog: URL
        let targetInodeBefore: UInt64?
    }

    /// Builds a temp `.app` v1 + extracted `Folio.app` v2 + mock `open`/`ps`/`lsregister`/
    /// `osascript` binaries. The mock `osascript` emulates administrator elevation by re-running
    /// the same generated script with `--privileged-op <op>` so the elevated branches can be tested
    /// for real without a GUI password prompt.
    @discardableResult
    static func makeReplacementEnvironment(
        label: String,
        parentDirectoryName: String = "Applications",
        targetAppName: String = "Folio.app",
        wholeAppTarget: Bool = false
    ) throws -> ReplacementScriptEnvironment {
        let fm = FileManager.default
        let root = try makeTempDir("Script-\(label)")
        let parentDir = root.appendingPathComponent(parentDirectoryName, isDirectory: true)
        let stagingDir = root.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        let mockBinDir = root.appendingPathComponent("mock-bin", isDirectory: true)
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: mockBinDir, withIntermediateDirectories: true)

        let targetApp = parentDir.appendingPathComponent(targetAppName, isDirectory: true)
        let newApp = stagingDir.appendingPathComponent("Folio.app", isDirectory: true)

        if wholeAppTarget {
            // Legacy layout without a Contents/ directory: the script must fall back to moving the
            // whole `.app` wrapper aside and restore it on rollback.
            try fm.createDirectory(at: targetApp, withIntermediateDirectories: true)
            try Data("legacy-v1".utf8).write(to: targetApp.appendingPathComponent("legacy-marker.txt"))
        } else {
            let oldContents = targetApp.appendingPathComponent("Contents", isDirectory: true)
            let oldMacOS = oldContents.appendingPathComponent("MacOS", isDirectory: true)
            let oldResources = oldContents.appendingPathComponent("Resources", isDirectory: true)
            try fm.createDirectory(at: oldMacOS, withIntermediateDirectories: true)
            try fm.createDirectory(at: oldResources, withIntermediateDirectories: true)
            try Data("v1".utf8).write(to: oldContents.appendingPathComponent("version.txt"))
            try Data("v1-binary".utf8).write(to: oldMacOS.appendingPathComponent("Folio"))
            try Data("old-only".utf8).write(to: oldResources.appendingPathComponent("v1-marker.txt"))
        }

        let newContents = newApp.appendingPathComponent("Contents", isDirectory: true)
        let newMacOS = newContents.appendingPathComponent("MacOS", isDirectory: true)
        let newResources = newContents.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: newMacOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: newResources, withIntermediateDirectories: true)
        try Data("v2".utf8).write(to: newContents.appendingPathComponent("version.txt"))
        try Data("v2-binary".utf8).write(to: newMacOS.appendingPathComponent("Folio"))
        try Data("new-only".utf8).write(to: newResources.appendingPathComponent("v2-marker.txt"))

        let openLog = root.appendingPathComponent("mock-open.log")
        let psLog = root.appendingPathComponent("mock-ps.log")
        let lsregisterLog = root.appendingPathComponent("mock-lsregister.log")
        let elevationLog = root.appendingPathComponent("mock-elevation.log")

        try writeExecutable(
            """
            #!/bin/bash
            printf 'open:%s\\n' "$*" >> "${MOCK_OPEN_LOG:-/dev/null}"
            if [ "${MOCK_OPEN_ALWAYS_FAIL:-0}" = "1" ]; then
              exit 1
            fi
            if [ "${MOCK_OPEN_FAIL_FIRST:-0}" = "1" ]; then
              count="$(grep -c '^open:' "${MOCK_OPEN_LOG:-/dev/null}" 2>/dev/null || true)"
              if [ "${count:-0}" = "1" ]; then
                exit 1
              fi
            fi
            exit 0
            """,
            to: mockBinDir.appendingPathComponent("mock-open")
        )

        try writeExecutable(
            """
            #!/bin/bash
            # Emulates `ps -axo pid=,command=` for the script's literal liveness check.
            printf 'ps:%s\\n' "$*" >> "${MOCK_PS_LOG:-/dev/null}"
            if [ "${MOCK_PS_ALIVE:-1}" = "1" ]; then
              printf '  4242 %s\\n' "${MOCK_PS_TARGET:-/Applications/Folio.app}/Contents/MacOS/Folio --relaunched"
            else
              printf '  1 /sbin/launchd\\n'
            fi
            exit 0
            """,
            to: mockBinDir.appendingPathComponent("mock-ps")
        )

        try writeExecutable(
            """
            #!/bin/bash
            printf 'lsregister:%s\\n' "$*" >> "${MOCK_LSREGISTER_LOG:-/dev/null}"
            exit 0
            """,
            to: mockBinDir.appendingPathComponent("mock-lsregister")
        )

        try writeExecutable(
            """
            #!/bin/bash
            # Emulates `osascript - <scriptPath> <op>`: run the same generated script in
            # --privileged-op mode instead of showing a real administrator authorization dialog.
            printf 'osascript:%s\\n' "$*" >> "${MOCK_ELEVATION_LOG:-/dev/null}"
            if [ "${MOCK_OSASCRIPT_FAIL:-0}" = "1" ]; then
              exit 1
            fi
            if [ "${1:-}" = "-" ]; then
              shift
            fi
            script_path="${1:-}"
            op="${2:-}"
            exec /bin/bash "$script_path" --privileged-op "$op"
            """,
            to: mockBinDir.appendingPathComponent("mock-osascript")
        )

        return ReplacementScriptEnvironment(
            root: root,
            targetApp: targetApp,
            newApp: newApp,
            stagingDir: stagingDir,
            mockBinDir: mockBinDir,
            openLog: openLog,
            psLog: psLog,
            lsregisterLog: lsregisterLog,
            elevationLog: elevationLog,
            targetInodeBefore: inode(of: targetApp)
        )
    }

    static func writeExecutable(_ content: String, to url: URL) throws {
        try content.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Environment overrides that point the generated script at the temp mocks and keep the
    /// launch/health grace windows tiny so the real script finishes in well under a second.
    static func replacementScriptEnvironment(
        for environment: ReplacementScriptEnvironment,
        extra: [String: String] = [:]
    ) -> [String: String] {
        var result: [String: String] = [
            "FOLIO_UPDATE_OPEN_BIN": environment.mockBinDir.appendingPathComponent("mock-open").path,
            "FOLIO_UPDATE_PS_BIN": environment.mockBinDir.appendingPathComponent("mock-ps").path,
            "FOLIO_UPDATE_LSREGISTER_BIN": environment.mockBinDir.appendingPathComponent("mock-lsregister").path,
            "FOLIO_UPDATE_OSASCRIPT_BIN": environment.mockBinDir.appendingPathComponent("mock-osascript").path,
            "FOLIO_UPDATE_HEALTH_SECONDS": "0.02",
            "FOLIO_UPDATE_LAUNCH_DELAY_SECONDS": "0",
            "MOCK_OPEN_LOG": environment.openLog.path,
            "MOCK_PS_LOG": environment.psLog.path,
            "MOCK_PS_TARGET": environment.targetApp.path,
            "MOCK_LSREGISTER_LOG": environment.lsregisterLog.path,
            "MOCK_ELEVATION_LOG": environment.elevationLog.path
        ]
        for (key, value) in extra {
            result[key] = value
        }
        return result
    }

    /// Generates and runs the real replacement script with the supplied environment.
    @discardableResult
    static func runReplacementScript(
        for environment: ReplacementScriptEnvironment,
        extraEnvironment: [String: String] = [:],
        targetPID: Int32 = 999_999
    ) throws -> (status: Int32, output: String) {
        let script = GitHubUpdateManager.buildReplacementScript(
            targetPID: targetPID,
            targetAppPath: environment.targetApp.path,
            newAppPath: environment.newApp.path,
            stagingDirPath: environment.stagingDir.path
        )
        return try runShellScript(
            script,
            in: environment.root,
            environment: replacementScriptEnvironment(for: environment, extra: extraEnvironment),
            name: "run-replacement-\(UUID().uuidString).sh"
        )
    }

    @discardableResult
    static func runShellScript(
        _ script: String,
        in directory: URL,
        environment: [String: String] = [:],
        name: String = "run-\(UUID().uuidString).sh",
        arguments: [String] = []
    ) throws -> (status: Int32, output: String) {
        let scriptURL = directory.appendingPathComponent(name)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [scriptURL.path] + arguments
        var merged = ProcessInfo.processInfo.environment
        for (key, value) in environment {
            merged[key] = value
        }
        process.environment = merged
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func logLines(at url: URL) -> [String] {
        guard let text = readText(at: url), !text.isEmpty else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// Raw `ps -axo pid=,command=` lines from the real system `ps` (located at `/bin/ps` on macOS).
    static func realPSLines() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }
        // Drain the pipe BEFORE waiting: `ps -axo pid=,command=` output on a busy machine can
        // exceed the pipe buffer, which would deadlock `waitUntilExit()` if read afterwards.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    /// Polls real `ps` until a process whose command literally starts with `prefix` is visible.
    static func waitForProcess(withLiteralCommandPrefix prefix: String, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let matched = realPSLines().contains { line in
                let trimmed = line.drop(while: { $0 == " " })
                guard let firstSpace = trimmed.firstIndex(of: " ") else { return false }
                let command = trimmed[trimmed.index(after: firstSpace)...].drop(while: { $0 == " " })
                return command.hasPrefix(prefix)
            }
            if matched { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// Names of backup/discard artifacts left next to the target `.app` (should be empty once the
    /// script exits, whether it succeeded or rolled back).
    static func leftoverBackupArtifacts(nextTo targetApp: URL) -> [String] {
        let parent = targetApp.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        return entries.filter { $0.contains(".folio-backup-") || $0.contains(".folio-contents-backup-") || $0.contains(".folio-failed-") }.sorted()
    }

    static func backupContentsURL(for environment: ReplacementScriptEnvironment) -> URL {
        URL(fileURLWithPath: environment.targetApp.path + ".folio-contents-backup-" + environment.stagingDir.lastPathComponent)
    }

    static func backupAppURL(for environment: ReplacementScriptEnvironment) -> URL {
        URL(fileURLWithPath: environment.targetApp.path + ".folio-backup-" + environment.stagingDir.lastPathComponent)
    }
}

// MARK: - Mach-O architecture validation & rollback lifecycle tests (item 1 / P0-12)

@Suite("Update lifecycle audit: Mach-O architecture validation & replacement script rollback")
struct UpdateLifecycleAuditTests {

    // MARK: 1. Native Mach-O / Fat header parser

    @Test("MachOArchitectureInspector parses thin arm64, arm64e, x86_64 and x86_64h headers")
    func machOInspectorParsesThinHeaders() throws {
        // arm64 thin (little-endian 64-bit)
        let arm64Data = UpdateAuditFixtures.machOThin(cpuType: UpdateAuditFixtures.cpuTypeARM64, is64: true)
        let arm64Info = try MachOArchitectureInspector.inspect(data: arm64Data)
        #expect(arm64Info.isFat == false)
        #expect(arm64Info.architectures == [.arm64])
        #expect(arm64Info.supports(.arm64))
        #expect(!arm64Info.supports(.x86_64))
        #expect(arm64Info.detectedDescription == "arm64")

        // arm64e uses the arm64 cputype with subtype 2 and must satisfy the arm64 expectation.
        let arm64eData = UpdateAuditFixtures.machOThin(
            cpuType: UpdateAuditFixtures.cpuTypeARM64,
            cpuSubtype: UpdateAuditFixtures.cpuSubtypeARM64E,
            is64: true
        )
        let arm64eInfo = try MachOArchitectureInspector.inspect(data: arm64eData)
        #expect(arm64eInfo.architectures == [.arm64])
        #expect(arm64eInfo.supports(.arm64))
        #expect(arm64eInfo.detectedDescription == "arm64e")

        // x86_64 thin + x86_64h subtype.
        let x86Data = UpdateAuditFixtures.machOThin(cpuType: UpdateAuditFixtures.cpuTypeX86_64, is64: true)
        let x86Info = try MachOArchitectureInspector.inspect(data: x86Data)
        #expect(x86Info.architectures == [.x86_64])
        #expect(x86Info.supports(.x86_64))
        #expect(!x86Info.supports(.arm64))
        #expect(x86Info.detectedDescription == "x86_64")

        let x86hData = UpdateAuditFixtures.machOThin(
            cpuType: UpdateAuditFixtures.cpuTypeX86_64,
            cpuSubtype: UpdateAuditFixtures.cpuSubtypeX86_64H,
            is64: true
        )
        #expect(try MachOArchitectureInspector.inspect(data: x86hData).detectedDescription == "x86_64h")

        // Big-endian thin 64-bit header is supported as well.
        let bigEndianArm64 = UpdateAuditFixtures.machOThin(
            cpuType: UpdateAuditFixtures.cpuTypeARM64,
            is64: true,
            littleEndian: false
        )
        #expect(try MachOArchitectureInspector.inspect(data: bigEndianArm64).architectures == [.arm64])

        // A valid 32-bit Mach-O is parseable but can never satisfy a 64-bit runtime expectation.
        let i386Data = UpdateAuditFixtures.machOThin(cpuType: UpdateAuditFixtures.cpuTypeX86, is64: false)
        let i386Info = try MachOArchitectureInspector.inspect(data: i386Data)
        #expect(i386Info.architectures.isEmpty)
        #expect(!i386Info.supports(.x86_64))
        #expect(i386Info.detectedDescription == "i386")

        let armv7Data = UpdateAuditFixtures.machOThin(cpuType: UpdateAuditFixtures.cpuTypeARM, is64: false)
        let armv7Info = try MachOArchitectureInspector.inspect(data: armv7Data)
        #expect(armv7Info.architectures.isEmpty)
        #expect(!armv7Info.supports(.arm64))
    }

    @Test("MachOArchitectureInspector parses fat universal headers including FAT_MAGIC_64 and byte orders")
    func machOInspectorParsesFatHeaders() throws {
        // Big-endian FAT_MAGIC universal: arm64 + x86_64.
        let universal = UpdateAuditFixtures.machOFat(slices: [
            (UpdateAuditFixtures.cpuTypeARM64, 0),
            (UpdateAuditFixtures.cpuTypeX86_64, 0)
        ])
        let universalInfo = try MachOArchitectureInspector.inspect(data: universal)
        #expect(universalInfo.isFat)
        #expect(universalInfo.architectures == [.arm64, .x86_64])
        #expect(universalInfo.supports(.arm64))
        #expect(universalInfo.supports(.x86_64))
        #expect(universalInfo.detectedDescription == "arm64, x86_64")

        // Fat binary containing only x86_64: wrong-arch for Apple Silicon.
        let x86OnlyFat = UpdateAuditFixtures.machOFat(slices: [
            (UpdateAuditFixtures.cpuTypeX86_64, 0),
            (UpdateAuditFixtures.cpuTypeX86, 0)
        ])
        let x86OnlyInfo = try MachOArchitectureInspector.inspect(data: x86OnlyFat)
        #expect(x86OnlyInfo.architectures == [.x86_64])
        #expect(!x86OnlyInfo.supports(.arm64))
        #expect(x86OnlyInfo.detectedDescription == "x86_64, i386")

        // Fat binary containing only arm64 (with an arm64e slice): wrong-arch for Intel.
        let armOnlyFat = UpdateAuditFixtures.machOFat(slices: [
            (UpdateAuditFixtures.cpuTypeARM64, UpdateAuditFixtures.cpuSubtypeARM64E)
        ])
        let armOnlyInfo = try MachOArchitectureInspector.inspect(data: armOnlyFat)
        #expect(armOnlyInfo.architectures == [.arm64])
        #expect(!armOnlyInfo.supports(.x86_64))
        #expect(armOnlyInfo.detectedDescription == "arm64e")

        // FAT_MAGIC_64 (64-bit fat_arch entries, big-endian).
        let fat64 = UpdateAuditFixtures.machOFat(
            slices: [(UpdateAuditFixtures.cpuTypeARM64, 0), (UpdateAuditFixtures.cpuTypeX86_64, 0)],
            is64: true
        )
        let fat64Info = try MachOArchitectureInspector.inspect(data: fat64)
        #expect(fat64Info.isFat)
        #expect(fat64Info.architectures == [.arm64, .x86_64])

        // FAT_CIGAM (little-endian fat header, 32-bit entries) + FAT_CIGAM_64.
        let littleEndianFat = UpdateAuditFixtures.machOFat(
            slices: [(UpdateAuditFixtures.cpuTypeARM64, 0)],
            is64: false,
            littleEndian: true
        )
        #expect(try MachOArchitectureInspector.inspect(data: littleEndianFat).architectures == [.arm64])

        let littleEndianFat64 = UpdateAuditFixtures.machOFat(
            slices: [(UpdateAuditFixtures.cpuTypeX86_64, 0)],
            is64: true,
            littleEndian: true
        )
        let littleEndianFat64Info = try MachOArchitectureInspector.inspect(data: littleEndianFat64)
        #expect(littleEndianFat64Info.isFat)
        #expect(littleEndianFat64Info.architectures == [.x86_64])
    }

    @Test("MachOArchitectureInspector rejects truncated, malformed and garbage headers")
    func machOInspectorRejectsMalformedHeaders() throws {
        #expect(throws: MachOArchitectureError.truncatedHeader) {
            _ = try MachOArchitectureInspector.inspect(data: Data())
        }
        #expect(throws: MachOArchitectureError.truncatedHeader) {
            _ = try MachOArchitectureInspector.inspect(data: Data([0xCF, 0xFA, 0xED]))
        }
        // Thin magic only: header is truncated before cputype/cpusubtype.
        #expect(throws: MachOArchitectureError.truncatedHeader) {
            _ = try MachOArchitectureInspector.inspect(data: Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01]))
        }
        // Fat header declaring two slices but no table.
        #expect(throws: MachOArchitectureError.truncatedHeader) {
            _ = try MachOArchitectureInspector.inspect(data: Data([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x02]))
        }
        // Fat header declaring zero slices.
        #expect(throws: MachOArchitectureError.invalidFatHeader("未声明任何架构切片")) {
            _ = try MachOArchitectureInspector.inspect(data: Data([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x00]))
        }
        // Fat header declaring an absurd number of slices.
        #expect(throws: MachOArchitectureError.invalidFatHeader("声明的架构切片数量过多（100）")) {
            _ = try MachOArchitectureInspector.inspect(data: Data([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x64]))
        }
        // Garbage / plain text / shell script.
        #expect(throws: MachOArchitectureError.unsupportedFormat) {
            _ = try MachOArchitectureInspector.inspect(data: Data("#!/bin/sh\necho not a mach-o binary\n".utf8))
        }
        // Missing file.
        let missing = URL(fileURLWithPath: "/tmp/FolioMissingMachO-\(UUID().uuidString)")
        do {
            _ = try MachOArchitectureInspector.inspect(fileAt: missing)
            Issue.record("Expected unreadableFile error for a missing executable")
        } catch let error as MachOArchitectureError {
            guard case .unreadableFile = error else {
                Issue.record("Expected unreadableFile, got \(error)")
                return
            }
        }
    }

    @Test("MachOArchitectureInspector validates a real macOS universal system binary for the running architecture")
    func machOInspectorValidatesRealSystemBinary() throws {
        // `/bin/ls` is a real universal (fat) Mach-O on macOS; the parser must find the running
        // architecture slice without shelling out to `lipo`.
        let lsInfo = try MachOArchitectureInspector.inspect(fileAt: URL(fileURLWithPath: "/bin/ls"))
        #expect(lsInfo.isFat)
        #expect(lsInfo.supports(.current))
        #expect(lsInfo.detectedDescription.contains("x86_64"))
        #expect(lsInfo.detectedDescription.contains("arm64"))

        // The test runner's own executable is a thin binary for the host architecture.
        if let executableURL = Bundle.main.executableURL {
            let selfInfo = try MachOArchitectureInspector.inspect(fileAt: executableURL)
            #expect(selfInfo.supports(.current))
        }
    }

    // MARK: 2. Executable architecture validation for both expected architectures

    @Test("validateExecutableArchitecture accepts matching slices and rejects wrong architectures for both arm64 and x86_64")
    func validateExecutableArchitectureForBothCPUs() throws {
        let root = try UpdateAuditFixtures.makeTempDir("ValidateArch")
        defer { try? FileManager.default.removeItem(at: root) }

        func writeExecutable(named name: String, data: Data) throws -> URL {
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        let arm64Exe = try writeExecutable(named: "arm64-bin", data: UpdateAuditFixtures.machOThin(cpuType: UpdateAuditFixtures.cpuTypeARM64))
        let x86Exe = try writeExecutable(named: "x86_64-bin", data: UpdateAuditFixtures.machOThin(cpuType: UpdateAuditFixtures.cpuTypeX86_64))
        let universalExe = try writeExecutable(
            named: "universal-bin",
            data: UpdateAuditFixtures.machOFat(slices: [
                (UpdateAuditFixtures.cpuTypeARM64, 0),
                (UpdateAuditFixtures.cpuTypeX86_64, 0)
            ])
        )
        let x86OnlyFatExe = try writeExecutable(
            named: "x86-only-fat-bin",
            data: UpdateAuditFixtures.machOFat(slices: [(UpdateAuditFixtures.cpuTypeX86_64, 0)])
        )
        let armOnlyFatExe = try writeExecutable(
            named: "arm-only-fat-bin",
            data: UpdateAuditFixtures.machOFat(slices: [(UpdateAuditFixtures.cpuTypeARM64, 0)])
        )
        let garbageExe = try writeExecutable(named: "garbage-bin", data: Data("not a mach-o binary".utf8))

        // Expected arm64
        try GitHubUpdateManager.validateExecutableArchitecture(executableURL: arm64Exe, expectedArchitecture: .arm64)
        try GitHubUpdateManager.validateExecutableArchitecture(executableURL: universalExe, expectedArchitecture: .arm64)
        try GitHubUpdateManager.validateExecutableArchitecture(executableURL: armOnlyFatExe, expectedArchitecture: .arm64)

        // Expected x86_64
        try GitHubUpdateManager.validateExecutableArchitecture(executableURL: x86Exe, expectedArchitecture: .x86_64)
        try GitHubUpdateManager.validateExecutableArchitecture(executableURL: universalExe, expectedArchitecture: .x86_64)
        try GitHubUpdateManager.validateExecutableArchitecture(executableURL: x86OnlyFatExe, expectedArchitecture: .x86_64)

        func expectIncompatible(
            _ url: URL,
            expected: RuntimeArchitecture,
            expectedDetectedSubstring: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            do {
                try GitHubUpdateManager.validateExecutableArchitecture(executableURL: url, expectedArchitecture: expected)
                Issue.record("Expected incompatible architecture for \(url.lastPathComponent) vs \(expected.rawValue)", sourceLocation: sourceLocation)
            } catch let error as GitHubUpdateError {
                guard case .incompatibleExecutableArchitecture(let executable, let detected, let expectedArch) = error else {
                    Issue.record("Expected incompatibleExecutableArchitecture, got \(error)", sourceLocation: sourceLocation)
                    return
                }
                #expect(executable == url.lastPathComponent, sourceLocation: sourceLocation)
                #expect(detected.contains(expectedDetectedSubstring), sourceLocation: sourceLocation)
                #expect(expectedArch == expected.rawValue, sourceLocation: sourceLocation)
                let description = error.errorDescription ?? ""
                #expect(description.contains("架构校验失败"), sourceLocation: sourceLocation)
                #expect(description.contains(expected.rawValue), sourceLocation: sourceLocation)
            } catch {
                Issue.record("Unexpected error type: \(error)", sourceLocation: sourceLocation)
            }
        }

        // Wrong-architecture thin binaries for both expectations.
        expectIncompatible(x86Exe, expected: .arm64, expectedDetectedSubstring: "x86_64")
        expectIncompatible(arm64Exe, expected: .x86_64, expectedDetectedSubstring: "arm64")
        // Wrong-architecture fat binaries.
        expectIncompatible(x86OnlyFatExe, expected: .arm64, expectedDetectedSubstring: "x86_64")
        expectIncompatible(armOnlyFatExe, expected: .x86_64, expectedDetectedSubstring: "arm64")
        // Garbage is rejected as an architecture validation failure too.
        expectIncompatible(garbageExe, expected: .arm64, expectedDetectedSubstring: "无法解析 Mach-O 头")
    }

    // MARK: 3. Extraction pipeline actually invokes architecture validation

    @Test("extractAndValidateApp rejects a bundle whose executable has the wrong architecture (validation is wired into extraction)")
    @MainActor
    func extractionPipelineValidatesExecutableArchitecture() async throws {
        let root = try UpdateAuditFixtures.makeTempDir("ExtractArch")
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.folio.tests.update.extractarch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let expectedID = SystemIntegrationManager.resolvedBundleIdentifier(for: .main)
        let manager = GitHubUpdateManager(bundle: .main, userDefaults: defaults)

        func makeZip(named name: String, executableData: Data) throws -> URL {
            let app = root.appendingPathComponent("\(name)/Folio.app", isDirectory: true)
            try UpdateAuditFixtures.makeAppBundle(at: app, bundleID: expectedID, executableData: executableData)
            let archive = root.appendingPathComponent("\(name).zip")
            try UpdateAuditFixtures.zipApp(at: app, to: archive)
            return archive
        }

        let armZip = try makeZip(named: "arm64", executableData: UpdateAuditFixtures.machOThin(architecture: .arm64))
        let x86Zip = try makeZip(named: "x86_64", executableData: UpdateAuditFixtures.machOThin(architecture: .x86_64))

        // Expected arm64: arm64 zip extracts; x86_64 zip is rejected by the real extraction path.
        let armStaging = root.appendingPathComponent("staging-arm", isDirectory: true)
        let extractedArm = try await manager.extractAndValidateApp(
            archiveURL: armZip,
            assetName: "Folio-update.zip",
            stagingDir: armStaging,
            expectedArchitecture: .arm64
        )
        #expect(FileManager.default.isExecutableFile(atPath: extractedArm.appendingPathComponent("Contents/MacOS/Folio").path))

        do {
            _ = try await manager.extractAndValidateApp(
                archiveURL: x86Zip,
                assetName: "Folio-update.zip",
                stagingDir: root.appendingPathComponent("staging-arm-wrong", isDirectory: true),
                expectedArchitecture: .arm64
            )
            Issue.record("Expected x86_64 executable to be rejected when expecting arm64")
        } catch let error as GitHubUpdateError {
            guard case .incompatibleExecutableArchitecture(let executable, let detected, let expected) = error else {
                Issue.record("Expected incompatibleExecutableArchitecture, got \(error)")
                return
            }
            #expect(executable == "Folio")
            #expect(detected.contains("x86_64"))
            #expect(expected == "arm64")
        }

        // Expected x86_64: x86_64 zip extracts; arm64 zip is rejected.
        let x86Staging = root.appendingPathComponent("staging-x86", isDirectory: true)
        _ = try await manager.extractAndValidateApp(
            archiveURL: x86Zip,
            assetName: "Folio-update.zip",
            stagingDir: x86Staging,
            expectedArchitecture: .x86_64
        )
        do {
            _ = try await manager.extractAndValidateApp(
                archiveURL: armZip,
                assetName: "Folio-update.zip",
                stagingDir: root.appendingPathComponent("staging-x86-wrong", isDirectory: true),
                expectedArchitecture: .x86_64
            )
            Issue.record("Expected arm64 executable to be rejected when expecting x86_64")
        } catch let error as GitHubUpdateError {
            guard case .incompatibleExecutableArchitecture(let executable, let detected, let expected) = error else {
                Issue.record("Expected incompatibleExecutableArchitecture, got \(error)")
                return
            }
            #expect(executable == "Folio")
            #expect(detected.contains("arm64"))
            #expect(expected == "x86_64")
        }

        // Default expectation is the current runtime architecture: the matching zip succeeds and
        // the opposite-architecture zip fails without an explicit parameter.
        let currentZip = RuntimeArchitecture.current == .arm64 ? armZip : x86Zip
        let otherZip = RuntimeArchitecture.current == .arm64 ? x86Zip : armZip
        _ = try await manager.extractAndValidateApp(
            archiveURL: currentZip,
            assetName: "Folio-update.zip",
            stagingDir: root.appendingPathComponent("staging-current", isDirectory: true)
        )
        do {
            _ = try await manager.extractAndValidateApp(
                archiveURL: otherZip,
                assetName: "Folio-update.zip",
                stagingDir: root.appendingPathComponent("staging-current-wrong", isDirectory: true)
            )
            Issue.record("Expected wrong-architecture executable to be rejected with the default expectation")
        } catch let error as GitHubUpdateError {
            guard case .incompatibleExecutableArchitecture(_, _, let expected) = error else {
                Issue.record("Expected incompatibleExecutableArchitecture, got \(error)")
                return
            }
            #expect(expected == RuntimeArchitecture.current.rawValue)
        }
    }

    // MARK: 4. Elevated osascript path: swap -> health -> cleanup / rollback

    @Test("Forced-elevation replacement path confirms health before cleaning backup and rolls back through the elevated helper")
    func replacementScriptElevatedPathSuccessAndRollback() throws {
        // --- Success: swap (elevated), health ok, cleanup (elevated) ---
        let successEnv = try UpdateAuditFixtures.makeReplacementEnvironment(label: "ElevatedSuccess")
        defer { try? FileManager.default.removeItem(at: successEnv.root) }

        let successResult = try UpdateAuditFixtures.runReplacementScript(
            for: successEnv,
            extraEnvironment: [
                "FOLIO_UPDATE_FORCE_ELEVATION": "1",
                "MOCK_PS_ALIVE": "1"
            ]
        )
        #expect(successResult.status == 0, "Unexpected output: \(successResult.output)")
        #expect(UpdateAuditFixtures.readText(at: successEnv.targetApp.appendingPathComponent("Contents/version.txt")) == "v2")
        #expect(UpdateAuditFixtures.inode(of: successEnv.targetApp) == successEnv.targetInodeBefore)
        #expect(UpdateAuditFixtures.logLines(at: successEnv.openLog).count == 1)
        let successPSLines = UpdateAuditFixtures.logLines(at: successEnv.psLog)
        #expect(successPSLines.count == 1)
        #expect(successPSLines.first?.contains("-axo pid=,command=") == true)

        let successElevation = UpdateAuditFixtures.logLines(at: successEnv.elevationLog)
        #expect(successElevation.count == 2)
        #expect(successElevation[0].contains(" swap"))
        #expect(successElevation[1].contains(" cleanup"))
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: successEnv.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: successEnv.stagingDir.path))

        // --- Rollback: swap (elevated), open fails first, rollback (elevated), old relaunched ---
        let rollbackEnv = try UpdateAuditFixtures.makeReplacementEnvironment(label: "ElevatedRollback")
        defer { try? FileManager.default.removeItem(at: rollbackEnv.root) }

        let rollbackResult = try UpdateAuditFixtures.runReplacementScript(
            for: rollbackEnv,
            extraEnvironment: [
                "FOLIO_UPDATE_FORCE_ELEVATION": "1",
                "MOCK_OPEN_FAIL_FIRST": "1"
            ]
        )
        #expect(rollbackResult.status == 2, "Unexpected output: \(rollbackResult.output)")
        #expect(UpdateAuditFixtures.readText(at: rollbackEnv.targetApp.appendingPathComponent("Contents/version.txt")) == "v1")
        #expect(FileManager.default.fileExists(atPath: rollbackEnv.targetApp.appendingPathComponent("Contents/Resources/v1-marker.txt").path))
        #expect(!FileManager.default.fileExists(atPath: rollbackEnv.targetApp.appendingPathComponent("Contents/Resources/v2-marker.txt").path))
        #expect(UpdateAuditFixtures.inode(of: rollbackEnv.targetApp) == rollbackEnv.targetInodeBefore)

        let rollbackOpenCalls = UpdateAuditFixtures.logLines(at: rollbackEnv.openLog)
        #expect(rollbackOpenCalls.count == 2)
        #expect(rollbackOpenCalls.allSatisfy { $0 == "open:\(rollbackEnv.targetApp.path)" })
        // Launch failed before the health check, so `ps` must not have been consulted.
        #expect(UpdateAuditFixtures.logLines(at: rollbackEnv.psLog).isEmpty)

        let rollbackElevation = UpdateAuditFixtures.logLines(at: rollbackEnv.elevationLog)
        #expect(rollbackElevation.count == 2)
        #expect(rollbackElevation[0].contains(" swap"))
        #expect(rollbackElevation[1].contains(" rollback"))
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: rollbackEnv.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rollbackEnv.stagingDir.path))
    }

    // MARK: 5. Whole-app backup branch rollback

    @Test("Replacement script restores a whole-app backup when the previous install had no Contents directory")
    func replacementScriptWholeAppBackupRollback() throws {
        let env = try UpdateAuditFixtures.makeReplacementEnvironment(label: "WholeAppRollback", wholeAppTarget: true)
        defer { try? FileManager.default.removeItem(at: env.root) }

        let result = try UpdateAuditFixtures.runReplacementScript(
            for: env,
            extraEnvironment: [
                "MOCK_OPEN_ALWAYS_FAIL": "1"
            ]
        )
        #expect(result.status == 2, "Unexpected output: \(result.output)")

        // The legacy app wrapper (no Contents) is restored, and the failed new app is removed.
        #expect(UpdateAuditFixtures.readText(at: env.targetApp.appendingPathComponent("legacy-marker.txt")) == "legacy-v1")
        #expect(!FileManager.default.fileExists(atPath: env.targetApp.appendingPathComponent("Contents").path))
        #expect(UpdateAuditFixtures.logLines(at: env.openLog).count == 2)
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: env.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: UpdateAuditFixtures.backupAppURL(for: env).path))
        #expect(!FileManager.default.fileExists(atPath: env.stagingDir.path))
    }

    @Test("Replacement script handles target app paths containing spaces")
    func replacementScriptHandlesPathsWithSpaces() throws {
        let env = try UpdateAuditFixtures.makeReplacementEnvironment(
            label: "Spaces",
            parentDirectoryName: "My Apps",
            targetAppName: "Folio App.app"
        )
        defer { try? FileManager.default.removeItem(at: env.root) }

        let result = try UpdateAuditFixtures.runReplacementScript(
            for: env,
            extraEnvironment: ["MOCK_PS_ALIVE": "1"]
        )
        #expect(result.status == 0, "Unexpected output: \(result.output)")
        #expect(UpdateAuditFixtures.readText(at: env.targetApp.appendingPathComponent("Contents/version.txt")) == "v2")
        #expect(UpdateAuditFixtures.inode(of: env.targetApp) == env.targetInodeBefore)
        #expect(UpdateAuditFixtures.logLines(at: env.openLog) == ["open:\(env.targetApp.path)"])
        #expect(UpdateAuditFixtures.logLines(at: env.psLog).count == 1)
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: env.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: env.stagingDir.path))
    }

    // MARK: 6. Swap failure relaunches the old app (R2-15)

    @Test("Swap second-move failure restores v1, relaunches the old app, cleans backup/staging and exits nonzero")
    func replacementScriptSwapFailureRelaunchesOldApp() throws {
        // --- Direct swap failure: backup moved aside, second move fails, backup restored ---
        let directEnv = try UpdateAuditFixtures.makeReplacementEnvironment(label: "SwapFailDirect")
        defer { try? FileManager.default.removeItem(at: directEnv.root) }

        let direct = try UpdateAuditFixtures.runReplacementScript(
            for: directEnv,
            extraEnvironment: ["FOLIO_UPDATE_SIMULATE_SWAP_FAILURE": "second-move"]
        )
        #expect(direct.status == 1, "Unexpected output: \(direct.output)")
        #expect(UpdateAuditFixtures.readText(at: directEnv.targetApp.appendingPathComponent("Contents/version.txt")) == "v1")
        #expect(FileManager.default.fileExists(atPath: directEnv.targetApp.appendingPathComponent("Contents/Resources/v1-marker.txt").path))
        #expect(!FileManager.default.fileExists(atPath: directEnv.targetApp.appendingPathComponent("Contents/Resources/v2-marker.txt").path))
        #expect(UpdateAuditFixtures.inode(of: directEnv.targetApp) == directEnv.targetInodeBefore)
        // The old version is relaunched after the failed swap; no health check / rollback needed.
        #expect(UpdateAuditFixtures.logLines(at: directEnv.openLog) == ["open:\(directEnv.targetApp.path)"])
        #expect(UpdateAuditFixtures.logLines(at: directEnv.psLog).isEmpty)
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: directEnv.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: UpdateAuditFixtures.backupContentsURL(for: directEnv).path))
        #expect(!FileManager.default.fileExists(atPath: directEnv.stagingDir.path))

        // --- Whole-app backup branch: target had no Contents/ directory ---
        let wholeAppEnv = try UpdateAuditFixtures.makeReplacementEnvironment(
            label: "SwapFailWholeApp",
            wholeAppTarget: true
        )
        defer { try? FileManager.default.removeItem(at: wholeAppEnv.root) }

        let wholeApp = try UpdateAuditFixtures.runReplacementScript(
            for: wholeAppEnv,
            extraEnvironment: ["FOLIO_UPDATE_SIMULATE_SWAP_FAILURE": "second-move"]
        )
        #expect(wholeApp.status == 1, "Unexpected output: \(wholeApp.output)")
        #expect(UpdateAuditFixtures.readText(at: wholeAppEnv.targetApp.appendingPathComponent("legacy-marker.txt")) == "legacy-v1")
        #expect(!FileManager.default.fileExists(atPath: wholeAppEnv.targetApp.appendingPathComponent("Contents").path))
        #expect(UpdateAuditFixtures.logLines(at: wholeAppEnv.openLog) == ["open:\(wholeAppEnv.targetApp.path)"])
        #expect(UpdateAuditFixtures.logLines(at: wholeAppEnv.psLog).isEmpty)
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: wholeAppEnv.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: wholeAppEnv.stagingDir.path))

        // --- Elevated swap failure: the privileged helper reports failure; old app is relaunched ---
        let elevatedEnv = try UpdateAuditFixtures.makeReplacementEnvironment(label: "SwapFailElevated")
        defer { try? FileManager.default.removeItem(at: elevatedEnv.root) }

        let elevated = try UpdateAuditFixtures.runReplacementScript(
            for: elevatedEnv,
            extraEnvironment: [
                "FOLIO_UPDATE_FORCE_ELEVATION": "1",
                "FOLIO_UPDATE_SIMULATE_SWAP_FAILURE": "second-move"
            ]
        )
        #expect(elevated.status == 1, "Unexpected output: \(elevated.output)")
        #expect(UpdateAuditFixtures.readText(at: elevatedEnv.targetApp.appendingPathComponent("Contents/version.txt")) == "v1")
        #expect(UpdateAuditFixtures.inode(of: elevatedEnv.targetApp) == elevatedEnv.targetInodeBefore)
        #expect(UpdateAuditFixtures.logLines(at: elevatedEnv.openLog) == ["open:\(elevatedEnv.targetApp.path)"])
        #expect(UpdateAuditFixtures.logLines(at: elevatedEnv.psLog).isEmpty)
        // Only the swap helper ran; replace_direct restored the backup itself, so no rollback op is needed.
        let elevatedOps = UpdateAuditFixtures.logLines(at: elevatedEnv.elevationLog)
        #expect(elevatedOps.count == 1)
        #expect(elevatedOps[0].contains(" swap"))
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: elevatedEnv.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: elevatedEnv.stagingDir.path))

        // --- User cancels the administrator authorization prompt: nothing changed, old app relaunched ---
        let cancelledEnv = try UpdateAuditFixtures.makeReplacementEnvironment(label: "SwapFailElevationCancelled")
        defer { try? FileManager.default.removeItem(at: cancelledEnv.root) }

        let cancelled = try UpdateAuditFixtures.runReplacementScript(
            for: cancelledEnv,
            extraEnvironment: [
                "FOLIO_UPDATE_FORCE_ELEVATION": "1",
                "MOCK_OSASCRIPT_FAIL": "1"
            ]
        )
        #expect(cancelled.status == 1, "Unexpected output: \(cancelled.output)")
        #expect(UpdateAuditFixtures.readText(at: cancelledEnv.targetApp.appendingPathComponent("Contents/version.txt")) == "v1")
        #expect(UpdateAuditFixtures.inode(of: cancelledEnv.targetApp) == cancelledEnv.targetInodeBefore)
        #expect(UpdateAuditFixtures.logLines(at: cancelledEnv.openLog) == ["open:\(cancelledEnv.targetApp.path)"])
        #expect(UpdateAuditFixtures.logLines(at: cancelledEnv.psLog).isEmpty)
        #expect(UpdateAuditFixtures.logLines(at: cancelledEnv.elevationLog).count == 1)
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: cancelledEnv.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: cancelledEnv.stagingDir.path))
    }

    // MARK: 7. Literal ps-based liveness (R2-15)

    @Test("Literal ps liveness treats regex metacharacters and spaces in the app path literally (real process + real ps)")
    func replacementScriptLiteralLivenessWithRealProcessAndSpecialPath() throws {
        // Path contains regex metacharacters that a `pgrep -f` pattern would mis-handle:
        // `Folio (2.0)+[test]` plus a space in the parent directory and a dot in the app name.
        let env = try UpdateAuditFixtures.makeReplacementEnvironment(
            label: "SpecialPathRealPS",
            parentDirectoryName: "Folio (2.0)+[test]",
            targetAppName: "Folio.app"
        )
        defer { try? FileManager.default.removeItem(at: env.root) }

        // Spawn a REAL process whose command literally starts with `<target>/Contents/MacOS/`.
        // A symlink to /bin/sleep keeps the valid platform signature while argv[0] stays the
        // symlink path (copying /bin/sleep itself can be SIGKILLed by AMFI on Apple Silicon).
        let executable = env.targetApp.appendingPathComponent("Contents/MacOS/Folio")
        try? FileManager.default.removeItem(at: executable)
        try FileManager.default.createSymbolicLink(
            at: executable,
            withDestinationURL: URL(fileURLWithPath: "/bin/sleep")
        )

        let sleeper = Process()
        sleeper.executableURL = executable
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer {
            sleeper.terminate()
            sleeper.waitUntilExit()
        }

        let literalPrefix = env.targetApp.path + "/Contents/MacOS/"
        let visible = UpdateAuditFixtures.waitForProcess(withLiteralCommandPrefix: literalPrefix)
        #expect(visible, "spawned process must be visible to real ps with the literal target prefix")
        try #require(visible)

        // `FOLIO_UPDATE_PS_BIN=/bin/ps` uses the real system ps; `MOCK_PS_ALIVE=0` would fail the
        // health check if the mock were used, so success proves the literal match worked.
        let result = try UpdateAuditFixtures.runReplacementScript(
            for: env,
            extraEnvironment: [
                "FOLIO_UPDATE_PS_BIN": "/bin/ps",
                "MOCK_PS_ALIVE": "0"
            ]
        )
        #expect(result.status == 0, "Unexpected output: \(result.output)")
        #expect(UpdateAuditFixtures.readText(at: env.targetApp.appendingPathComponent("Contents/version.txt")) == "v2")
        #expect(UpdateAuditFixtures.inode(of: env.targetApp) == env.targetInodeBefore)
        #expect(UpdateAuditFixtures.logLines(at: env.openLog) == ["open:\(env.targetApp.path)"])
        // Healthy: backup removed, staging removed, no rollback open call.
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: env.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: env.stagingDir.path))
    }

    @Test("Mock ps literal match keeps special-character and space-containing app paths healthy")
    func replacementScriptLiteralLivenessWithSpecialPathMockPS() throws {
        let env = try UpdateAuditFixtures.makeReplacementEnvironment(
            label: "SpecialPathMockPS",
            parentDirectoryName: "Folio (2.0)+[test]",
            targetAppName: "Folio App.app"
        )
        defer { try? FileManager.default.removeItem(at: env.root) }

        let result = try UpdateAuditFixtures.runReplacementScript(
            for: env,
            extraEnvironment: ["MOCK_PS_ALIVE": "1"]
        )
        #expect(result.status == 0, "Unexpected output: \(result.output)")
        #expect(UpdateAuditFixtures.readText(at: env.targetApp.appendingPathComponent("Contents/version.txt")) == "v2")
        #expect(UpdateAuditFixtures.inode(of: env.targetApp) == env.targetInodeBefore)
        #expect(UpdateAuditFixtures.logLines(at: env.openLog) == ["open:\(env.targetApp.path)"])
        #expect(UpdateAuditFixtures.logLines(at: env.psLog).count == 1)
        #expect(UpdateAuditFixtures.leftoverBackupArtifacts(nextTo: env.targetApp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: env.stagingDir.path))
    }

    // MARK: 8. Static script invariants

    @Test("Generated replacement script passes bash -n, retains the backup until health is confirmed, and exposes env overrides")
    func replacementScriptStaticInvariants() throws {
        let root = try UpdateAuditFixtures.makeTempDir("ScriptStatic")
        defer { try? FileManager.default.removeItem(at: root) }

        let script = GitHubUpdateManager.buildReplacementScript(
            targetPID: 98693,
            targetAppPath: "/Applications/Folio.app",
            newAppPath: "/tmp/FolioUpdate/Folio.app",
            stagingDirPath: "/tmp/FolioUpdate-ABC"
        )

        // Retains backup until the post-launch health check; no early deletion inside replace_direct.
        #expect(script.contains("BACKUP_CONTENTS=\"${TARGET_APP}.folio-contents-backup-${RUN_ID}\""))
        #expect(script.contains("launch_and_confirm_health"))
        #expect(script.contains("process_is_alive"))
        #expect(script.contains("\"$PS_BIN\" -axo pid=,command="))
        #expect(script.contains("case \"$command\" in"))
        #expect(script.contains("\"$TARGET_APP/Contents/MacOS/\"*)"))
        // pgrep -f regex matching is gone: liveness must be a literal prefix match.
        #expect(!script.lowercased().contains("pgrep"))
        #expect(!script.contains("FOLIO_UPDATE_PGREP_BIN"))
        // Swap failure also rolls back any leftover backup and relaunches the old app.
        #expect(script.contains("FOLIO_UPDATE_SIMULATE_SWAP_FAILURE"))
        #expect(script.contains("if [ -e \"$BACKUP_CONTENTS\" ] || [ -e \"$BACKUP_APP\" ]; then"))
        #expect(script.contains("\"$OPEN_BIN\" \"$TARGET_APP\" >/dev/null 2>&1 || true"))
        #expect(script.contains("run_privileged cleanup"))
        #expect(script.contains("run_privileged rollback"))
        #expect(script.contains("exit 1"))
        #expect(script.contains("exit 2"))
        #expect(script.contains("--privileged-op"))
        // Env overrides for launch/health/registration/elevation commands and grace delays.
        #expect(script.contains("FOLIO_UPDATE_OPEN_BIN"))
        #expect(script.contains("FOLIO_UPDATE_PS_BIN"))
        #expect(script.contains("FOLIO_UPDATE_LSREGISTER_BIN"))
        #expect(script.contains("FOLIO_UPDATE_OSASCRIPT_BIN"))
        #expect(script.contains("FOLIO_UPDATE_HEALTH_SECONDS"))
        #expect(script.contains("FOLIO_UPDATE_LAUNCH_DELAY_SECONDS"))
        // Inode-preservation: only Contents/ is swapped when both bundles have Contents/.
        #expect(script.contains("mv \"$TARGET_APP/Contents\" \"$BACKUP_CONTENTS\""))
        #expect(script.contains("mv \"$NEW_APP/Contents\" \"$TARGET_APP/Contents\""))
        // Never spawn a duplicate instance.
        #expect(!script.contains("/usr/bin/open -n"))
        #expect(!script.contains("\"$OPEN_BIN\" -n"))

        // `bash -n` syntax validation on the raw generated script (never executed here).
        let scriptURL = root.appendingPathComponent("generated.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-n", scriptURL.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "bash -n failed for generated replacement script")
    }
}

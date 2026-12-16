import CryptoKit
import Foundation
import Testing
@testable import FolioTerminalAndSystem

@Suite("GitHubUpdateManager & Release Updater Tests")
struct GitHubUpdateManagerTests {

    // MARK: - 1. SemanticVersion Parsing & Comparison

    @Test("SemanticVersion parses standard, prefixed, 2-part, prerelease, and build metadata strings")
    func semanticVersionParsingAndValidation() throws {
        let v1 = try #require(SemanticVersion(parsing: "v1.0.0"))
        #expect(v1.major == 1 && v1.minor == 0 && v1.patch == 0)
        #expect(v1.prerelease == nil)
        #expect(!v1.isPrerelease)
        #expect(v1.description == "1.0.0")

        let v2 = try #require(SemanticVersion(parsing: "  V2.3.4+build.2026  "))
        #expect(v2 == SemanticVersion(major: 2, minor: 3, patch: 4))

        let twoPart = try #require(SemanticVersion(parsing: "1.2"))
        #expect(twoPart == SemanticVersion(major: 1, minor: 2, patch: 0))

        let pre = try #require(SemanticVersion(parsing: "v1.2.0-beta.1"))
        #expect(pre.major == 1 && pre.minor == 2 && pre.patch == 0)
        #expect(pre.prerelease == "beta.1")
        #expect(pre.isPrerelease)
        #expect(pre.description == "1.2.0-beta.1")

        // Codable round-trip
        let encoded = try JSONEncoder().encode(pre)
        let decoded = try JSONDecoder().decode(SemanticVersion.self, from: encoded)
        #expect(decoded == pre)

        // Invalid strings must return nil
        let invalids = ["", "   ", "v", "1", "1.2.3.4", "1.2.a", "v1.0.0-", "1.0.0-beta..1", "release-1"]
        for raw in invalids {
            #expect(SemanticVersion(parsing: raw) == nil, "Expected nil for invalid version '\(raw)'")
        }
    }

    @Test("SemanticVersion comparison follows SemVer 2.0.0 precedence including prereleases")
    func semanticVersionOrdering() throws {
        let v100 = try #require(SemanticVersion(parsing: "v1.0.0"))
        let v101 = try #require(SemanticVersion(parsing: "1.0.1"))
        let v110 = try #require(SemanticVersion(parsing: "1.1.0"))
        let v200 = try #require(SemanticVersion(parsing: "2.0.0"))
        let v100Alpha = try #require(SemanticVersion(parsing: "1.0.0-alpha"))
        let v100Alpha1 = try #require(SemanticVersion(parsing: "1.0.0-alpha.1"))
        let v100Beta1 = try #require(SemanticVersion(parsing: "1.0.0-beta.1"))
        let v100Beta2 = try #require(SemanticVersion(parsing: "1.0.0-beta.2"))
        let v100Beta10 = try #require(SemanticVersion(parsing: "1.0.0-beta.10"))
        let v100Num = try #require(SemanticVersion(parsing: "1.0.0-1"))

        #expect(v100 < v101)
        #expect(v101 < v110)
        #expect(v110 < v200)
        #expect(!(v100 < v100))

        // Stable release > prerelease of same version
        #expect(v100Beta1 < v100)
        #expect(v100 > v100Beta1)

        // Numeric prerelease identifiers compare numerically (beta.2 < beta.10), not lexicographically
        #expect(v100Beta2 < v100Beta10)
        #expect(v100Alpha < v100Alpha1)
        #expect(v100Alpha1 < v100Beta1)
        // Numeric identifier < non-numeric identifier
        #expect(v100Num < v100Alpha)
    }

    // MARK: - 2. GitHubReleaseInfo JSON Decoding & Draft Filtering

    @Test("GitHubReleaseInfo decodes single release and release arrays while filtering drafts and invalid tags")
    func releaseJSONDecodingAndFiltering() throws {
        let singleJSON = """
        {
          "id": 1001,
          "tag_name": "v1.0.0",
          "name": "Folio v1.0.0",
          "body": "## Highlights\\n- Fast native browser",
          "draft": false,
          "prerelease": false,
          "published_at": "2026-11-25T06:00:00Z",
          "html_url": "https://github.com/15674852801/Folio/releases/tag/v1.0.0",
          "assets": [
            {
              "id": 501,
              "name": "Folio-v1.0.0-macos-arm64.zip",
              "size": 12345678,
              "content_type": "application/zip",
              "browser_download_url": "https://github.com/15674852801/Folio/releases/download/v1.0.0/Folio-v1.0.0-macos-arm64.zip"
            },
            {
              "id": 502,
              "name": "SHA256SUMS.txt",
              "size": 256,
              "content_type": "text/plain",
              "browser_download_url": "https://github.com/15674852801/Folio/releases/download/v1.0.0/SHA256SUMS.txt"
            }
          ]
        }
        """

        let single = try GitHubReleaseInfo.decodeRelease(from: Data(singleJSON.utf8))
        #expect(single.id == 1001)
        #expect(single.tagName == "v1.0.0")
        #expect(single.version == SemanticVersion(major: 1, minor: 0, patch: 0))
        #expect(single.title == "Folio v1.0.0")
        #expect(single.releaseNotes.contains("Fast native browser"))
        #expect(single.publishedAt != nil)
        #expect(!single.isPrerelease)
        #expect(single.assets.count == 2)

        let listJSON = """
        [
          {
            "id": 2001,
            "tag_name": "v1.1.0-rc.1",
            "name": "",
            "body": "Release candidate",
            "draft": false,
            "prerelease": false,
            "published_at": "2026-12-01T10:15:30.500Z",
            "html_url": "https://github.com/15674852801/Folio/releases/tag/v1.1.0-rc.1",
            "assets": []
          },
          {
            "id": 2002,
            "tag_name": "v1.2.0",
            "name": "Draft Release",
            "body": "Should be ignored",
            "draft": true,
            "prerelease": false,
            "html_url": "https://github.com/15674852801/Folio/releases/tag/v1.2.0",
            "assets": []
          },
          {
            "id": 2003,
            "tag_name": "nightly-snapshot",
            "name": "Invalid SemVer",
            "draft": false,
            "prerelease": true,
            "html_url": "https://github.com/15674852801/Folio/releases/tag/nightly-snapshot",
            "assets": []
          },
          {
            "id": 2004,
            "tag_name": "v1.0.0",
            "name": "Folio v1.0.0",
            "draft": false,
            "prerelease": false,
            "html_url": "https://github.com/15674852801/Folio/releases/tag/v1.0.0",
            "assets": []
          }
        ]
        """

        let decodedList = try GitHubReleaseInfo.decodeReleases(from: Data(listJSON.utf8))
        #expect(decodedList.count == 2)
        #expect(decodedList[0].tagName == "v1.1.0-rc.1")
        #expect(decodedList[0].title == "v1.1.0-rc.1") // empty name falls back to tagName
        #expect(decodedList[0].isPrerelease == true) // prerelease inferred from SemVer tag too
        #expect(decodedList[0].publishedAt != nil)
        #expect(decodedList[1].tagName == "v1.0.0")

        // Corrupt JSON throws invalidReleaseData
        #expect(throws: GitHubUpdateError.self) {
            _ = try GitHubReleaseInfo.decodeRelease(from: Data("{not valid json}".utf8))
        }
    }

    // MARK: - 3. Asset Selection Priority, Checksum & DMG Matching

    private func makeAsset(_ id: Int, _ name: String) -> GitHubReleaseAsset {
        GitHubReleaseAsset(
            id: id,
            name: name,
            size: 1024,
            browserDownloadURL: URL(string: "https://example.com/\(name)")!
        )
    }

    private func makeRelease(tag: String = "v1.1.0", assets: [GitHubReleaseAsset]) -> GitHubReleaseInfo {
        GitHubReleaseInfo(
            id: 42,
            tagName: tag,
            version: SemanticVersion(parsing: tag)!,
            title: "Folio \(tag)",
            releaseNotes: "## Notes",
            publishedAt: Date(),
            htmlURL: URL(string: "https://github.com/15674852801/Folio/releases/tag/\(tag)")!,
            isPrerelease: false,
            assets: assets
        )
    }

    @Test("selectPreferredUpdateAsset enforces architecture-safe priority tiers and excludes non-installable files")
    func assetSelectionPriority() {
        let nonInstallables = [
            makeAsset(1, "SHA256SUMS.txt"),
            makeAsset(2, "Folio-arm64.zip.sha256"),
            makeAsset(3, "Folio-arm64.zip.sig"),
            makeAsset(4, "latest-mac.blockmap")
        ]

        // Only excluded metadata files -> nil
        let metadataOnly = makeRelease(assets: nonInstallables)
        #expect(metadataOnly.selectPreferredUpdateAsset(architecture: "arm64") == nil)
        #expect(metadataOnly.checksumAsset?.name == "SHA256SUMS.txt")
        #expect(metadataOnly.preferredDMGAsset == nil)

        // Priority 1: arch-specific .zip beats universal .zip, generic .zip, and all .dmg
        let fullRelease = makeRelease(assets: nonInstallables + [
            makeAsset(10, "Folio-v1.1.0.dmg"),
            makeAsset(11, "Folio-v1.1.0-universal.dmg"),
            makeAsset(12, "Folio-v1.1.0-macos-arm64.dmg"),
            makeAsset(13, "Folio-v1.1.0.zip"),
            makeAsset(14, "Folio-v1.1.0-universal.zip"),
            makeAsset(15, "Folio-v1.1.0-macos-arm64.zip"),
            makeAsset(16, "Folio-v1.1.0-macos-x86_64.zip")
        ])
        #expect(fullRelease.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.zip")
        #expect(fullRelease.selectPreferredUpdateAsset(architecture: "x86_64")?.name == "Folio-v1.1.0-macos-x86_64.zip")
        #expect(fullRelease.checksumAsset?.name == "SHA256SUMS.txt")
        #expect(fullRelease.preferredDMGAsset?.name == "Folio-v1.1.0-macos-arm64.dmg" || fullRelease.preferredDMGAsset?.name == "Folio-v1.1.0-universal.dmg")

        // Priority 2: universal .zip beats generic .zip and arch .dmg
        let universalZipRelease = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-arm64.dmg"),
            makeAsset(2, "Folio-v1.1.0.zip"),
            makeAsset(3, "Folio-v1.1.0-universal.zip")
        ])
        #expect(universalZipRelease.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-universal.zip")

        // Architecture-tagged assets exist, so a correct-arch DMG wins over a generic ZIP
        // (generic assets are only used when the release has NO architecture-tagged assets).
        let genericZipRelease = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-arm64.dmg"),
            makeAsset(2, "Folio-v1.1.0.zip")
        ])
        #expect(genericZipRelease.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.dmg")
        #expect(genericZipRelease.selectPreferredUpdateAsset(architecture: "x86_64") == nil)

        // Priority 4: arch .dmg beats universal .dmg and generic .dmg when no .zip exists
        let archDmgRelease = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0.dmg"),
            makeAsset(2, "Folio-v1.1.0-universal.dmg"),
            makeAsset(3, "Folio-v1.1.0-macos-arm64.dmg")
        ])
        #expect(archDmgRelease.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.dmg")

        // Priority 5: universal .dmg beats generic .dmg
        let universalDmgRelease = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0.dmg"),
            makeAsset(2, "Folio-v1.1.0-universal.dmg")
        ])
        #expect(universalDmgRelease.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-universal.dmg")

        // Priority 6: generic .dmg fallback
        let genericDmgRelease = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0.dmg")
        ])
        #expect(genericDmgRelease.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0.dmg")

        // Alternate checksum manifest naming
        let altChecksum = makeRelease(assets: [makeAsset(1, "folio-v1.1.0-sha256.txt")])
        #expect(altChecksum.checksumAsset?.name == "folio-v1.1.0-sha256.txt")
    }

    @Test("selectPreferredUpdateAsset never selects a wrong-architecture package and honors the lead-approved policy")
    func assetSelectionArchitectureSafetyPolicy() {
        // Intel host with only an arm64 ZIP -> nil (must never pick a wrong-arch ZIP).
        let armOnly = makeRelease(assets: [makeAsset(1, "Folio-v1.1.0-macos-arm64.zip")])
        #expect(armOnly.selectPreferredUpdateAsset(architecture: "x86_64") == nil)
        #expect(armOnly.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.zip")

        // Intel host with arm64 ZIP + x86_64 DMG -> the correctly-architected DMG.
        let armZipIntelDmg = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-arm64.zip"),
            makeAsset(2, "Folio-v1.1.0-macos-x86_64.dmg")
        ])
        #expect(armZipIntelDmg.selectPreferredUpdateAsset(architecture: "x86_64")?.name == "Folio-v1.1.0-macos-x86_64.dmg")
        #expect(armZipIntelDmg.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.zip")

        // arm64 host with x86_64 ZIP + universal ZIP -> universal ZIP.
        let x86ZipUniversalZip = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-x86_64.zip"),
            makeAsset(2, "Folio-v1.1.0-universal.zip")
        ])
        #expect(x86ZipUniversalZip.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-universal.zip")
        #expect(x86ZipUniversalZip.selectPreferredUpdateAsset(architecture: "x86_64")?.name == "Folio-v1.1.0-macos-x86_64.zip")

        // Intel host with arm64 ZIP + generic ZIP -> nil (no fallback to unmarked generic assets).
        let armZipGenericZip = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-arm64.zip"),
            makeAsset(2, "Folio-v1.1.0.zip")
        ])
        #expect(armZipGenericZip.selectPreferredUpdateAsset(architecture: "x86_64") == nil)
        #expect(armZipGenericZip.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.zip")

        // A release with NO architecture-tagged assets still falls back to generic ZIP > generic DMG.
        let genericOnly = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0.dmg"),
            makeAsset(2, "Folio-v1.1.0.zip")
        ])
        #expect(genericOnly.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0.zip")
        #expect(genericOnly.selectPreferredUpdateAsset(architecture: "x86_64")?.name == "Folio-v1.1.0.zip")
        #expect(genericOnly.selectPreferredUpdateAsset(architecture: "arm64")?.name == genericOnly.selectPreferredUpdateAsset(architecture: "x86_64")?.name)

        // Tagged compatible assets rank: arch ZIP > universal ZIP > arch DMG > universal DMG.
        let ranks = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-universal.dmg"),
            makeAsset(2, "Folio-v1.1.0-macos-arm64.dmg"),
            makeAsset(3, "Folio-v1.1.0-universal.zip"),
            makeAsset(4, "Folio-v1.1.0-macos-arm64.zip")
        ])
        #expect(ranks.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.zip")
        // For Intel, the arm64 assets are excluded: universal ZIP > universal DMG.
        #expect(ranks.selectPreferredUpdateAsset(architecture: "x86_64")?.name == "Folio-v1.1.0-universal.zip")

        // Wrong-arch DMGs are excluded and a generic DMG is not used when tagged DMGs exist.
        let intelWrongDMGs = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-arm64.dmg"),
            makeAsset(2, "Folio-v1.1.0.dmg")
        ])
        #expect(intelWrongDMGs.selectPreferredUpdateAsset(architecture: "x86_64") == nil)
        #expect(intelWrongDMGs.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0-macos-arm64.dmg")
    }

    @Test("preferredDMGAsset excludes wrong-architecture DMGs and prefers arch-specific > universal > generic")
    func preferredDMGAssetConsistency() {
        let host = RuntimeArchitecture.current
        let opposite = host == .arm64 ? "x86_64" : "arm64"

        // Only a wrong-arch DMG + generic DMG: tagged DMGs exist, so no generic fallback; and the
        // wrong-arch DMG is never offered.
        let wrongPlusGeneric = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-\(opposite).dmg"),
            makeAsset(2, "Folio-v1.1.0.dmg")
        ])
        #expect(wrongPlusGeneric.preferredDMGAsset == nil)

        // Correct-arch DMG beats universal and generic.
        let allDMGs = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0.dmg"),
            makeAsset(2, "Folio-v1.1.0-universal.dmg"),
            makeAsset(3, "Folio-v1.1.0-macos-\(host.rawValue).dmg")
        ])
        #expect(allDMGs.preferredDMGAsset?.name == "Folio-v1.1.0-macos-\(host.rawValue).dmg")

        // Wrong-arch + universal: universal is compatible with both CPUs.
        let wrongPlusUniversal = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-\(opposite).dmg"),
            makeAsset(2, "Folio-v1.1.0-universal.dmg")
        ])
        #expect(wrongPlusUniversal.preferredDMGAsset?.name == "Folio-v1.1.0-universal.dmg")

        // No tagged DMGs at all -> generic DMG fallback.
        let genericOnly = makeRelease(assets: [makeAsset(1, "Folio-v1.1.0.dmg")])
        #expect(genericOnly.preferredDMGAsset?.name == "Folio-v1.1.0.dmg")

        // No DMG at all -> nil.
        let zipOnly = makeRelease(assets: [makeAsset(1, "Folio-v1.1.0-macos-\(host.rawValue).zip")])
        #expect(zipOnly.preferredDMGAsset == nil)
    }

    @Test("assetArchitectureTag parses markers case-insensitively and treats short x64/intel markers as standalone tokens")
    func assetArchitectureMarkerParsing() {
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-v1.0-macOS-ARM64.zip") == .arm64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-aarch64.dmg") == .arm64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-macOS-x86_64.zip") == .x86_64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-x86-64.zip") == .x86_64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-amd64.zip") == .x86_64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-macOS-x64.zip") == .x86_64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-Intel.zip") == .x86_64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-UNIVERSAL.zip") == .universal)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-universal-arm64-x86_64.zip") == .universal)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-v1.0.0.zip") == nil)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-v1.0.0.dmg") == nil)

        // "x86_64" must never be misread, and "x64"/"intel" must not match inside unrelated words.
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-x86_64.zip") == .x86_64)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-x86.zip") == nil)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-v1.0-intelligent.zip") == nil)
        #expect(GitHubReleaseInfo.assetArchitectureTag(for: "Folio-x64extra.zip") == nil)

        #expect(RuntimeArchitecture(identifier: "arm64e") == .arm64)
        #expect(RuntimeArchitecture(identifier: "AArch64") == .arm64)
        #expect(RuntimeArchitecture(identifier: "x86_64") == .x86_64)
        #expect(RuntimeArchitecture(identifier: "x64") == .x86_64)
        #expect(RuntimeArchitecture(identifier: "intel") == .x86_64)
        #expect(RuntimeArchitecture(identifier: "ppc") == nil)
    }

    @Test("downloadAndInstallUpdate fails with the explicit no-compatible-package error when all assets target another CPU")
    @MainActor
    func downloadReportsNoCompatibleAsset() async throws {
        let suiteName = "com.folio.tests.updater.noarch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = GitHubUpdateManager(bundle: .main, userDefaults: defaults)
        let wrongArch = GitHubReleaseInfo.currentArchitecture == "arm64" ? "x86_64" : "arm64"
        let release = makeRelease(tag: "v1.4.0", assets: [
            makeAsset(1, "Folio-v1.4.0-macos-\(wrongArch).zip"),
            makeAsset(2, "Folio-v1.4.0-macos-\(wrongArch).dmg")
        ])

        #expect(release.selectPreferredUpdateAsset() == nil)
        await manager.downloadAndInstallUpdate(release)

        guard case .failed(let message, let canOpenReleasePage) = manager.state else {
            Issue.record("Expected .failed state, got \(manager.state)")
            return
        }
        #expect(message.contains("未提供兼容当前架构"))
        #expect(message.contains(GitHubReleaseInfo.currentArchitecture))
        #expect(message.contains("Releases"))
        #expect(canOpenReleasePage == true)
        // The failure happens before any download starts.
        #expect(manager.activeDownloadController == nil)
        #expect(manager.activeDownloadIdentifier == nil)
    }

    // MARK: - 4. UpdateChecksumVerifier Manifest Parsing & Streaming File Hash

    @Test("UpdateChecksumVerifier parses SHA256SUMS formats and verifies real multi-chunk temp files")
    func checksumVerifierManifestAndStreamingFile() throws {
        let hexA = String(repeating: "A", count: 64)
        let hexB = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let hexC = String(repeating: "f", count: 64)

        let manifest = """
        # Comment line should be ignored

        \(hexA)  Folio-v1.0.0-macos-arm64.zip
        \(hexB) *./Folio-v1.0.0-macos-arm64.dmg
        \(hexC) ./nested/file.zip
        shorthex  ignored.zip
        \(String(repeating: "g", count: 64))  nonhex.zip
        """

        let parsed = UpdateChecksumVerifier.parseSHA256Sums(manifest)
        #expect(parsed.count == 3)
        #expect(parsed["Folio-v1.0.0-macos-arm64.zip"] == hexA.lowercased())
        #expect(parsed["Folio-v1.0.0-macos-arm64.dmg"] == hexB)
        #expect(parsed["nested/file.zip"] == hexC)
        #expect(parsed["ignored.zip"] == nil)
        #expect(parsed["nonhex.zip"] == nil)

        // Create a real temp file larger than the 64KB chunk size (200 KB) to test streaming SHA-256
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioChecksumTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var bytes = [UInt8](repeating: 0, count: 200 * 1024)
        for idx in bytes.indices {
            bytes[idx] = UInt8((idx &* 31 &+ 7) & 0xFF)
        }
        let payload = Data(bytes)
        let tempFile = tempDir.appendingPathComponent("sample-release.zip")
        try payload.write(to: tempFile)

        let computed = try UpdateChecksumVerifier.sha256Hex(of: tempFile)
        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        #expect(computed.count == 64)
        #expect(computed == expected)
    }

    // MARK: - 5. GitHubUpdateManager Preferences, Skip State & Bundled Changelog

    @Test("GitHubUpdateManager persists preferences, tracks skipVersion unread state, and exposes changelog")
    @MainActor
    func updateManagerPreferencesSkipAndChangelog() throws {
        let suiteName = "com.folio.tests.updater.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = GitHubUpdateManager(bundle: .main, userDefaults: defaults)
        #expect(manager.autoCheckEnabled == true)
        #expect(manager.includePrereleases == false)
        #expect(manager.skippedVersionTag == nil)
        #expect(manager.hasUnreadAvailableUpdate == false)
        #expect(!manager.repositorySlug.isEmpty)
        #expect(manager.releasesPageURL.absoluteString.contains("github.com"))
        #expect(!manager.bundledChangelogMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(manager.bundledChangelogMarkdown.contains("Folio"))

        // Simulate discovering a newer version
        let update = makeRelease(tag: "v1.2.0", assets: [makeAsset(1, "Folio-v1.2.0-macos-arm64.zip")])
        manager.availableUpdate = update
        manager.state = .updateAvailable(update)
        #expect(manager.hasUnreadAvailableUpdate == true)

        // Skipping version hides unread badge and resets state from .updateAvailable -> .idle
        manager.skipVersion(update)
        #expect(manager.skippedVersionTag == "v1.2.0")
        #expect(manager.hasUnreadAvailableUpdate == false)
        #expect(manager.state == .idle)

        // Clearing skipped version restores unread indicator
        manager.clearSkippedVersion()
        #expect(manager.skippedVersionTag == nil)
        #expect(manager.hasUnreadAvailableUpdate == true)

        // Toggle & verify UserDefaults persistence across fresh instance
        manager.autoCheckEnabled = false
        manager.includePrereleases = true
        manager.skipVersion(update)

        let reloaded = GitHubUpdateManager(bundle: .main, userDefaults: defaults)
        #expect(reloaded.autoCheckEnabled == false)
        #expect(reloaded.includePrereleases == true)
        #expect(reloaded.skippedVersionTag == "v1.2.0")
    }

    // MARK: - 6. Bundle Identifier Resolution & Update Bundle Validation (item 17 / 6.4)

    @Test("Bundle identifier resolution uses CFBundleIdentifier, falls back to com.folio.filemanager, and update-bundle validation follows it")
    @MainActor
    func bundleIdentifierResolutionAndUpdateValidation() async throws {
        let root = try UpdateAuditFixtures.makeTempDir("BundleID")
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.folio.tests.updater.bundleid.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Fallback: non-`.app` bundles (test bundles / CLI / non-app executables) and `.app`
        // bundles without a CFBundleIdentifier resolve to the canonical folio identifier.
        #expect(SystemIntegrationManager.folioBundleIdentifier == "com.folio.filemanager")
        let noIDApp = root.appendingPathComponent("NoIdentifier.app", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(at: noIDApp, bundleID: nil)
        let noIDBundle = try #require(Bundle(url: noIDApp))
        #expect(noIDBundle.bundleIdentifier == nil)
        #expect(SystemIntegrationManager.resolvedBundleIdentifier(for: noIDBundle) == "com.folio.filemanager")

        // A `*.xctest` bundle (like the test runner) has a non-nil CFBundleIdentifier in its
        // Contents/Info.plist, but it is not an `.app` bundle and must never leak that identifier
        // into NSFileViewer / update validation.
        let fakeXCTest = root.appendingPathComponent("FakeTests.xctest", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(at: fakeXCTest, bundleID: "filework.FakeTests")
        let fakeXCTestBundle = try #require(Bundle(url: fakeXCTest))
        #expect(fakeXCTestBundle.bundleIdentifier == "filework.FakeTests")
        #expect(SystemIntegrationManager.resolvedBundleIdentifier(for: fakeXCTestBundle) == "com.folio.filemanager")

        // Under `swift test` the fallback is unconditional and deterministic.
        #expect(SystemIntegrationManager.resolvedBundleIdentifier(for: .main) == "com.folio.filemanager")
        #expect(SystemIntegrationManager.currentBundleIdentifier == "com.folio.filemanager")
        #expect(GitHubUpdateManager(bundle: .main, userDefaults: defaults).expectedBundleIdentifier == "com.folio.filemanager")

        // 2. Custom CFBundleIdentifier is picked up from the injected running bundle.
        let customID = "com.example.folio.custom"
        let customApp = root.appendingPathComponent("Custom.app", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(
            at: customApp,
            bundleID: customID,
            version: "2.0.0",
            build: "7",
            executableData: UpdateAuditFixtures.machOThin(architecture: .current)
        )
        let customBundle = try #require(Bundle(url: customApp))
        #expect(customBundle.bundleIdentifier == customID)
        #expect(SystemIntegrationManager.resolvedBundleIdentifier(for: customBundle) == customID)

        let customManager = GitHubUpdateManager(bundle: customBundle, userDefaults: defaults)
        #expect(customManager.expectedBundleIdentifier == customID)
        #expect(customManager.currentVersionString == "2.0.0")
        #expect(customManager.currentBuildNumber == "7")

        func makeUpdateZip(named name: String, bundleID: String) throws -> URL {
            let app = root.appendingPathComponent("\(name)/Folio.app", isDirectory: true)
            try UpdateAuditFixtures.makeAppBundle(
                at: app,
                bundleID: bundleID,
                executableData: UpdateAuditFixtures.machOThin(architecture: .current)
            )
            let archive = root.appendingPathComponent("\(name).zip")
            try UpdateAuditFixtures.zipApp(at: app, to: archive)
            return archive
        }

        // 3. Update validation accepts a bundle with the custom ID and rejects a mismatched ID.
        let matchingZip = try makeUpdateZip(named: "matching", bundleID: customID)
        let extracted = try await customManager.extractAndValidateApp(
            archiveURL: matchingZip,
            assetName: "Folio-update.zip",
            stagingDir: root.appendingPathComponent("staging-matching", isDirectory: true)
        )
        #expect(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("Contents/Info.plist").path))

        let mismatchedZip = try makeUpdateZip(named: "mismatched", bundleID: "com.folio.filemanager")
        do {
            _ = try await customManager.extractAndValidateApp(
                archiveURL: mismatchedZip,
                assetName: "Folio-update.zip",
                stagingDir: root.appendingPathComponent("staging-mismatched", isDirectory: true)
            )
            Issue.record("Expected bundle identifier mismatch to be rejected for a custom-ID build")
        } catch let error as GitHubUpdateError {
            guard case .invalidApplicationBundle(let detail) = error else {
                Issue.record("Expected invalidApplicationBundle, got \(error)")
                return
            }
            #expect(detail.contains("应用标识符不匹配"))
            #expect(detail.contains(customID))
            #expect(detail.contains("com.folio.filemanager"))
        }

        // 4. A default-fallback manager accepts the canonical ID and rejects a foreign custom ID.
        let fallbackManager = GitHubUpdateManager(bundle: noIDBundle, userDefaults: defaults)
        #expect(fallbackManager.expectedBundleIdentifier == "com.folio.filemanager")
        let canonicalZip = try makeUpdateZip(named: "canonical", bundleID: "com.folio.filemanager")
        _ = try await fallbackManager.extractAndValidateApp(
            archiveURL: canonicalZip,
            assetName: "Folio-update.zip",
            stagingDir: root.appendingPathComponent("staging-canonical", isDirectory: true)
        )
        do {
            _ = try await fallbackManager.extractAndValidateApp(
                archiveURL: matchingZip,
                assetName: "Folio-update.zip",
                stagingDir: root.appendingPathComponent("staging-foreign", isDirectory: true)
            )
            Issue.record("Expected custom-ID bundle to be rejected by a default-ID manager")
        } catch let error as GitHubUpdateError {
            guard case .invalidApplicationBundle(let detail) = error else {
                Issue.record("Expected invalidApplicationBundle, got \(error)")
                return
            }
            #expect(detail.contains("com.folio.filemanager"))
            #expect(detail.contains(customID))
        }
    }

    // MARK: - 7. Download Generation / Cancellation Race (item 12 / P2-11)

    private final class ControllerLog: @unchecked Sendable {
        var controllers: [FakeUpdateDownloadController] = []
    }

    @MainActor
    private func makeRaceHarness() throws -> (manager: GitHubUpdateManager, log: ControllerLog, cleanup: () -> Void) {
        let suiteName = "com.folio.tests.updater.race.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        let manager = GitHubUpdateManager(bundle: .main, userDefaults: defaults)
        let log = ControllerLog()
        manager.downloadControllerFactory = { request, onProgress in
            let fake = FakeUpdateDownloadController(request: request, onProgress: onProgress)
            log.controllers.append(fake)
            return fake
        }
        return (manager, log, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @MainActor
    private func waitFor(_ condition: @MainActor () -> Bool, timeout: TimeInterval = 3.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private func downloadingReleaseID(_ state: UpdateState) -> Int? {
        if case .downloading(let release, _, _, _, _) = state { return release.id }
        return nil
    }

    private func downloadingProgress(_ state: UpdateState) -> Double? {
        if case .downloading(_, let progress, _, _, _) = state { return progress }
        return nil
    }

    @Test("P2-11: cancelling download 1 and immediately retrying is immune to download 1's late progress, failure and cleanup")
    @MainActor
    func cancelThenImmediateRetryIgnoresOldDownloadCallbacks() async throws {
        let harness = try makeRaceHarness()
        defer { harness.cleanup() }
        let manager = harness.manager
        let log = harness.log

        let assetName = "Folio-update-\(GitHubReleaseInfo.currentArchitecture).zip"
        let release1 = makeRelease(tag: "v1.2.0", assets: [makeAsset(1, assetName)])
        let release2 = makeRelease(tag: "v1.3.0", assets: [makeAsset(2, assetName)])

        let task1 = Task { await manager.downloadAndInstallUpdate(release1) }
        #expect(await waitFor { self.downloadingReleaseID(manager.state) == release1.id && log.controllers.count == 1 })
        let fake1 = try #require(log.controllers.first)
        let id1 = try #require(manager.activeDownloadIdentifier)
        #expect(manager.activeDownloadController === fake1)
        #expect(fake1.request.downloadID == id1)

        // Cancel download 1; state returns to downloadable and the slot is released immediately.
        manager.cancelDownload()
        #expect(manager.state == .updateAvailable(release1))
        #expect(manager.activeDownloadIdentifier == nil)
        #expect(manager.activeDownloadController == nil)
        #expect(fake1.cancellationCount == 1)

        // Immediately start download 2 (before download 1's task has woken up / cleaned up).
        let task2 = Task { await manager.downloadAndInstallUpdate(release2) }
        #expect(await waitFor { self.downloadingReleaseID(manager.state) == release2.id && log.controllers.count == 2 })
        let fake2 = try #require(log.controllers.last)
        let id2 = try #require(manager.activeDownloadIdentifier)
        #expect(id2 != id1)
        #expect(manager.activeDownloadController === fake2)
        #expect(fake2.request.downloadID == id2)

        // Download 2 progress applies.
        fake2.deliverProgress(progress: 0.25, receivedBytes: 250, totalBytes: 1000, bytesPerSecond: 50)
        #expect(await waitFor { self.downloadingProgress(manager.state) == 0.25 && self.downloadingReleaseID(manager.state) == release2.id })

        // Late progress callback from the cancelled download 1 must not overwrite download 2's state.
        fake1.deliverProgress(progress: 0.99, receivedBytes: 990, totalBytes: 1000, bytesPerSecond: 999)
        for _ in 0..<10 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(40))
        #expect(self.downloadingReleaseID(manager.state) == release2.id)
        #expect(self.downloadingProgress(manager.state) == 0.25)
        #expect(manager.activeDownloadController === fake2)
        #expect(manager.activeDownloadIdentifier == id2)

        // Late completion of the cancelled download 1 (cancelled error) must not write state or
        // clear download 2's controller, and its defer cleanup must not detach download 2.
        fake1.finishFailure(URLError(.cancelled))
        _ = await task1.value
        #expect(self.downloadingReleaseID(manager.state) == release2.id)
        #expect(self.downloadingProgress(manager.state) == 0.25)
        #expect(manager.activeDownloadController === fake2)
        #expect(manager.activeDownloadIdentifier == id2)
        #expect(log.controllers.count == 2)

        // Clean up download 2 so no continuation is left suspended.
        manager.cancelDownload()
        #expect(manager.state == .updateAvailable(release2))
        fake2.finishFailure(URLError(.cancelled))
        _ = await task2.value
        #expect(manager.state == .updateAvailable(release2))
        #expect(manager.activeDownloadIdentifier == nil)
        #expect(manager.activeDownloadController == nil)
        #expect(fake2.cancellationCount == 1)
    }

    @Test("P2-11: a late success completion from a superseded download cannot advance the new download's state machine")
    @MainActor
    func lateSuccessFromSupersededDownloadDoesNotAdvanceRetry() async throws {
        let harness = try makeRaceHarness()
        defer { harness.cleanup() }
        let manager = harness.manager
        let log = harness.log

        let assetName = "Folio-update-\(GitHubReleaseInfo.currentArchitecture).zip"
        let release1 = makeRelease(tag: "v1.2.0", assets: [makeAsset(1, assetName)])
        let release2 = makeRelease(tag: "v1.3.0", assets: [makeAsset(2, assetName)])

        let task1 = Task { await manager.downloadAndInstallUpdate(release1) }
        #expect(await waitFor { self.downloadingReleaseID(manager.state) == release1.id && log.controllers.count == 1 })
        let fake1 = try #require(log.controllers.first)
        manager.cancelDownload()
        #expect(manager.state == .updateAvailable(release1))

        let task2 = Task { await manager.downloadAndInstallUpdate(release2) }
        #expect(await waitFor { self.downloadingReleaseID(manager.state) == release2.id && log.controllers.count == 2 })
        let fake2 = try #require(log.controllers.last)
        let id2 = try #require(manager.activeDownloadIdentifier)

        fake2.deliverProgress(progress: 0.4, receivedBytes: 400, totalBytes: 1000, bytesPerSecond: 80)
        #expect(await waitFor { self.downloadingProgress(manager.state) == 0.4 })

        // The old generation's HTTP completion succeeds late; it must be discarded, not
        // transitioned into verifying/extracting/installing and not clear download 2's controller.
        let staleFile = FileManager.default.temporaryDirectory.appendingPathComponent("stale-\(UUID().uuidString).zip")
        fake1.finishSuccess(staleFile)
        _ = await task1.value
        #expect(self.downloadingReleaseID(manager.state) == release2.id)
        #expect(self.downloadingProgress(manager.state) == 0.4)
        #expect(manager.activeDownloadController === fake2)
        #expect(manager.activeDownloadIdentifier == id2)

        manager.cancelDownload()
        fake2.finishFailure(URLError(.cancelled))
        _ = await task2.value
        #expect(manager.state == .updateAvailable(release2))
        #expect(manager.activeDownloadIdentifier == nil)
        #expect(manager.activeDownloadController == nil)
    }

    @Test("P2-11: cancelled download ignores late progress and late non-cancellation failures without a retry")
    @MainActor
    func cancelledDownloadIgnoresLateCallbacksWithoutRetry() async throws {
        let harness = try makeRaceHarness()
        defer { harness.cleanup() }
        let manager = harness.manager
        let log = harness.log

        let release = makeRelease(tag: "v1.2.0", assets: [makeAsset(1, "Folio-update-\(GitHubReleaseInfo.currentArchitecture).zip")])
        let task = Task { await manager.downloadAndInstallUpdate(release) }
        #expect(await waitFor { self.downloadingReleaseID(manager.state) == release.id && log.controllers.count == 1 })
        let fake = try #require(log.controllers.first)

        fake.deliverProgress(progress: 0.3, receivedBytes: 300, totalBytes: 1000, bytesPerSecond: 30)
        #expect(await waitFor { self.downloadingProgress(manager.state) == 0.3 })

        manager.cancelDownload()
        #expect(manager.state == .updateAvailable(release))
        #expect(manager.activeDownloadIdentifier == nil)
        #expect(manager.activeDownloadController == nil)

        // Late progress after cancel must not re-enter the downloading state.
        fake.deliverProgress(progress: 0.9, receivedBytes: 900, totalBytes: 1000, bytesPerSecond: 900)
        for _ in 0..<10 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(40))
        #expect(manager.state == .updateAvailable(release))

        // A late non-cancellation error (e.g. connection reset arriving after cancel) must not
        // overwrite .updateAvailable with .failed.
        fake.finishFailure(URLError(.networkConnectionLost))
        _ = await task.value
        #expect(manager.state == .updateAvailable(release))
        #expect(manager.activeDownloadIdentifier == nil)
        #expect(manager.activeDownloadController == nil)
    }

    // MARK: - 8. Final Pre-Install Gate (R2-14)

    private final class MutableBox<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private struct InstallGateHarness {
        let manager: GitHubUpdateManager
        let release: GitHubReleaseInfo
        let root: URL
        let stagingRoot: URL
        let suiteName: String
        let launchCalls: MutableBox<[String]>
        let terminationCalls: MutableBox<Int>
        let pendingRecords: MutableBox<[String]>
        let stagingDirs: MutableBox<[URL]>

        func cleanup() {
            for dir in stagingDirs.value {
                try? FileManager.default.removeItem(at: dir)
            }
            try? FileManager.default.removeItem(at: root)
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
    }

    /// Builds a temp running `.app` (v1.0.0), a zip of a v2.0.0 update `.app`, a manager whose
    /// download controller writes that zip into the staging destination, and injectable
    /// launch / pending-update / termination seams so the real `downloadAndInstallUpdate` state
    /// machine can reach the install phase without touching the real app bundle or terminating
    /// the test runner.
    @MainActor
    private func makeInstallGateHarness(
        label: String,
        updateExecutableData: Data? = nil
    ) async throws -> InstallGateHarness {
        let root = try UpdateAuditFixtures.makeTempDir("InstallGate-\(label)")
        let stagingRoot = root.appendingPathComponent("staging-root", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let suiteName = "com.folio.tests.updater.gate.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)

        let bundleID = SystemIntegrationManager.resolvedBundleIdentifier(for: .main)
        let currentApp = root.appendingPathComponent("Current.app", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(
            at: currentApp,
            bundleID: bundleID,
            version: "1.0.0",
            build: "1",
            executableData: UpdateAuditFixtures.machOThin(architecture: .current)
        )
        let updateApp = root.appendingPathComponent("Update/Folio.app", isDirectory: true)
        try UpdateAuditFixtures.makeAppBundle(
            at: updateApp,
            bundleID: bundleID,
            version: "2.0.0",
            build: "2",
            executableData: updateExecutableData ?? UpdateAuditFixtures.machOThin(architecture: .current)
        )
        let updateZip = root.appendingPathComponent("Folio-update.zip")
        try UpdateAuditFixtures.zipApp(at: updateApp, to: updateZip)

        let currentBundle = try #require(Bundle(url: currentApp))
        let manager = GitHubUpdateManager(bundle: currentBundle, userDefaults: defaults)
        manager.stagingRootDirectoryOverride = stagingRoot
        manager.downloadControllerFactory = { request, _ in
            FileProducingDownloadController(request: request, payloadURL: updateZip)
        }

        let release = makeRelease(tag: "v2.0.0", assets: [
            makeAsset(1, "Folio-v2.0.0-macos-\(GitHubReleaseInfo.currentArchitecture).zip")
        ])

        let launchCalls = MutableBox<[String]>([])
        let terminationCalls = MutableBox<Int>(0)
        let pendingRecords = MutableBox<[String]>([])
        let stagingDirs = MutableBox<[URL]>([])

        manager.replacementLaunchHandler = { target, newApp, staging in
            launchCalls.value.append("\(target.lastPathComponent) <- \(newApp.lastPathComponent)")
            stagingDirs.value.append(staging)
        }
        manager.pendingUpdateRecorder = { from, target in
            pendingRecords.value.append("\(from)->\(target)")
        }
        manager.terminationHandler = {
            terminationCalls.value += 1
        }

        return InstallGateHarness(
            manager: manager,
            release: release,
            root: root,
            stagingRoot: stagingRoot,
            suiteName: suiteName,
            launchCalls: launchCalls,
            terminationCalls: terminationCalls,
            pendingRecords: pendingRecords,
            stagingDirs: stagingDirs
        )
    }

    @Test("R2-14: pre-install gate defers after download/extraction, cleans staging, and a retry passes the gate into launch + termination")
    @MainActor
    func preInstallGateDefersThenLaunchesOnRetry() async throws {
        let harness = try await makeInstallGateHarness(label: "DeferThenLaunch")
        defer { harness.cleanup() }
        let manager = harness.manager
        let release = harness.release

        // --- Gate holds: no launch, no pending-update marker, no termination, staging cleaned ---
        var gateCalls = 0
        let deferredOutcome = await manager.downloadAndInstallUpdate(release) {
            gateCalls += 1
            return false
        }
        #expect(deferredOutcome == .deferredForTransfers)
        #expect(gateCalls == 1)
        #expect(manager.state == .updateAvailable(release))
        #expect(harness.launchCalls.value.isEmpty)
        #expect(harness.terminationCalls.value == 0)
        #expect(harness.pendingRecords.value.isEmpty)
        #expect(harness.stagingDirs.value.isEmpty)
        #expect(manager.activeDownloadIdentifier == nil)
        #expect(manager.activeDownloadController == nil)
        let stagingAfterDefer = try FileManager.default.contentsOfDirectory(atPath: harness.stagingRoot.path)
        #expect(stagingAfterDefer.isEmpty, "a deferred attempt must clean its staging directory; found \(stagingAfterDefer)")

        // --- Retry: gate passes; the state machine extracts/validates again and reaches the seams ---
        let launchedOutcome = await manager.downloadAndInstallUpdate(release) {
            gateCalls += 1
            return true
        }
        #expect(launchedOutcome == .launched)
        #expect(gateCalls == 2)
        #expect(harness.launchCalls.value == ["Current.app <- Folio.app"])
        #expect(harness.terminationCalls.value == 1)
        #expect(harness.pendingRecords.value == ["1.0.0->2.0.0"])
        #expect(harness.stagingDirs.value.count == 1)
        #expect(manager.state == .installing(release: release))
        // The staging directory is preserved for the replacement script (the script removes it).
        #expect(FileManager.default.fileExists(atPath: harness.stagingRoot.path))
    }

    @Test("R2-14: no pre-install gate keeps the previous launch/terminate behaviour")
    @MainActor
    func installWithoutGateLaunchesAndTerminates() async throws {
        let harness = try await makeInstallGateHarness(label: "NoGate")
        defer { harness.cleanup() }

        let outcome = await harness.manager.downloadAndInstallUpdate(harness.release)
        #expect(outcome == .launched)
        #expect(harness.launchCalls.value == ["Current.app <- Folio.app"])
        #expect(harness.terminationCalls.value == 1)
        #expect(harness.pendingRecords.value == ["1.0.0->2.0.0"])
    }

    @Test("R2-14: extraction/architecture validation runs before the gate and the gate is not consulted on validation failure")
    @MainActor
    func preInstallGateNotConsultedWhenExtractionValidationFails() async throws {
        let opposite: RuntimeArchitecture = RuntimeArchitecture.current == .arm64 ? .x86_64 : .arm64
        let harness = try await makeInstallGateHarness(
            label: "WrongArchBeforeGate",
            updateExecutableData: UpdateAuditFixtures.machOThin(architecture: opposite)
        )
        defer { harness.cleanup() }

        var gateCalls = 0
        let outcome = await harness.manager.downloadAndInstallUpdate(harness.release) {
            gateCalls += 1
            return true
        }
        guard case .failed(let message) = outcome else {
            Issue.record("Expected .failed outcome, got \(outcome)")
            return
        }
        #expect(gateCalls == 0, "the pre-install gate must not run when extraction/validation fails")
        #expect(message.contains("架构校验失败"), "unexpected failure message: \(message)")
        guard case .failed(let stateMessage, _) = harness.manager.state else {
            Issue.record("Expected failed state, got \(harness.manager.state)")
            return
        }
        #expect(stateMessage.contains("架构校验失败"))
        #expect(harness.launchCalls.value.isEmpty)
        #expect(harness.terminationCalls.value == 0)
        #expect(harness.pendingRecords.value.isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: harness.stagingRoot.path)
        #expect(leftovers.isEmpty, "a validation failure must clean its staging directory; found \(leftovers)")
    }

    @Test("R2-14: a replacement-launch failure after a passing gate reports .failed and never records pending update or terminates")
    @MainActor
    func replacementLaunchFailureAfterGateReportsFailedWithoutTermination() async throws {
        let harness = try await makeInstallGateHarness(label: "LaunchFails")
        defer { harness.cleanup() }
        harness.manager.replacementLaunchHandler = { _, _, _ in
            throw GitHubUpdateError.installScriptFailed("模拟启动失败")
        }

        var gateCalls = 0
        let outcome = await harness.manager.downloadAndInstallUpdate(harness.release) {
            gateCalls += 1
            return true
        }
        #expect(gateCalls == 1)
        guard case .failed(let message) = outcome else {
            Issue.record("Expected .failed outcome, got \(outcome)")
            return
        }
        #expect(message.contains("模拟启动失败"))
        guard case .failed = harness.manager.state else {
            Issue.record("Expected failed state, got \(harness.manager.state)")
            return
        }
        #expect(harness.terminationCalls.value == 0)
        #expect(harness.pendingRecords.value.isEmpty)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: harness.stagingRoot.path)
        #expect(leftovers.isEmpty, "a launch failure must clean its staging directory; found \(leftovers)")
    }
}

/// Download controller that writes a prepared update zip into the manager's staging destination
/// and completes immediately (used by the R2-14 pre-install gate tests, which need the REAL
/// extraction/validation pipeline to run before the gate).
private final class FileProducingDownloadController: UpdateDownloadControlling, @unchecked Sendable {
    let request: UpdateDownloadRequest
    let payloadURL: URL

    init(request: UpdateDownloadRequest, payloadURL: URL) {
        self.request = request
        self.payloadURL = payloadURL
    }

    func download(from url: URL, userAgent: String) async throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: request.destinationURL.path) {
            try fm.removeItem(at: request.destinationURL)
        }
        try fm.copyItem(at: payloadURL, to: request.destinationURL)
        return request.destinationURL
    }

    func cancel() {}
}

/// Deterministic download controller used by the P2-11 generation/cancellation race tests.
/// `cancel()` records the cancellation but deliberately leaves the continuation suspended so the
/// test can deliver the cancelled download's late progress/completion at an exact point in time.
final class FakeUpdateDownloadController: UpdateDownloadControlling, @unchecked Sendable {
    let request: UpdateDownloadRequest
    let onProgress: @Sendable (Double, Int64, Int64, Double) -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var pendingResult: Result<URL, Error>?
    private var cancelCount = 0

    init(request: UpdateDownloadRequest, onProgress: @escaping @Sendable (Double, Int64, Int64, Double) -> Void) {
        self.request = request
        self.onProgress = onProgress
    }

    func download(from url: URL, userAgent: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            lock.lock()
            if let pendingResult {
                self.pendingResult = nil
                lock.unlock()
                switch pendingResult {
                case .success(let resumedURL):
                    continuation.resume(returning: resumedURL)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func cancel() {
        lock.lock()
        cancelCount += 1
        lock.unlock()
    }

    var cancellationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancelCount
    }

    func deliverProgress(progress: Double, receivedBytes: Int64 = 500, totalBytes: Int64 = 1000, bytesPerSecond: Double = 100) {
        onProgress(progress, receivedBytes, totalBytes, bytesPerSecond)
    }

    func finishSuccess(_ url: URL) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil {
            pendingResult = .success(url)
        }
        lock.unlock()
        continuation?.resume(returning: url)
    }

    func finishFailure(_ error: Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil {
            pendingResult = .failure(error)
        }
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}

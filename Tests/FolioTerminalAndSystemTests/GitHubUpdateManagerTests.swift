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

    @Test("selectPreferredUpdateAsset enforces 6-tier architecture priority and excludes non-installable files")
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

        // Priority 3: generic .zip beats arch .dmg
        let genericZipRelease = makeRelease(assets: [
            makeAsset(1, "Folio-v1.1.0-macos-arm64.dmg"),
            makeAsset(2, "Folio-v1.1.0.zip")
        ])
        #expect(genericZipRelease.selectPreferredUpdateAsset(architecture: "arm64")?.name == "Folio-v1.1.0.zip")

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
}

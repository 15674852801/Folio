import Foundation
@testable import FolioCore
import Testing

// MARK: - R3-08: SMB normalization idempotence regression
//
// `RemoteBookmark.normalizeSMB(shareName:basePath:)` rule:
//   * an explicit (non-empty) `shareName` is authoritative — `basePath` is NEVER stripped;
//   * only when `shareName` is nil/empty is the first `basePath` segment inferred as the share
//     and removed ONCE.
//
// This suite locks that rule across every path that touches persisted SMB bookmarks: raw JSON
// decode, `normalizedForStorage()` repeated calls, `RemoteBookmarkStore` load → save → reload →
// edit/save, `RemoteBookmark.init`, and the provider-level
// `RemoteFileProvider.smbMountedURL(for:remotePath:volumesDirectory:)` mapping.
//
// The critical legacy payload is `{shareName: nil, basePath: "/Public/Public/reports"}`: it must
// become `shareName == "Public"`, `basePath == "/Public/reports"` exactly once, and every later
// save/reload/edit cycle must keep that value (never dropping the legitimate `/Public` subfolder
// and never producing `/Public/Public/Public/...` through the mount mapping).

@Suite("R3SMBIdempotenceTests")
struct R3SMBIdempotenceTests {
    private static let legacyID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    // MARK: Helpers

    private func makeTempDirectory(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("R3SMBIdempotenceTests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestKeychain() -> KeychainCredentialStore {
        KeychainCredentialStore(service: "com.folio.filemanager.tests.r3smb.\(UUID().uuidString)")
    }

    private func legacyJSON(
        id: UUID = R3SMBIdempotenceTests.legacyID,
        name: String = "Legacy NAS",
        basePath: String,
        shareName: String? = nil
    ) -> Data {
        var fields: [String] = [
            "\"id\": \"\(id.uuidString)\"",
            "\"name\": \"\(name)\"",
            "\"protocolType\": \"smb\"",
            "\"host\": \"nas.local\"",
            "\"username\": \"guest\"",
            "\"basePath\": \"\(basePath)\"",
            "\"useTLS\": true"
        ]
        if let shareName {
            fields.append("\"shareName\": \"\(shareName)\"")
        }
        return Data("{\(fields.joined(separator: ","))}".utf8)
    }

    private func rawPersistedBookmarks(at storageURL: URL) throws -> [RemoteBookmark] {
        try JSONDecoder().decode([RemoteBookmark].self, from: Data(contentsOf: storageURL))
    }

    /// Asserts the canonical accessor identity (`smbShareName == "Public"`,
    /// `smbRelativeBasePath == "/Public/reports"`) and the `/Volumes/Public/Public/reports` mount
    /// mapping (one `Public` from the mount + one from the base path, never dropping a level and
    /// never adding a third). Works for raw legacy-decoded bookmarks too (accessors normalize at
    /// use without touching the raw stored fields).
    private func expectCanonicalReportsAccessors(_ bookmark: RemoteBookmark, volumes: URL) {
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/Public/reports")
        #expect(bookmark.rootURI.path == "/Public/reports")
        #expect(bookmark.rootURI == FileURI.remote(scheme: .smb, host: bookmark.id.uuidString, path: "/Public/reports"))

        let mounted = bookmark.smbMountedURL(remotePath: "/Public/reports", volumesDirectory: volumes)
        #expect(mounted?.path == volumes.appendingPathComponent("Public/Public/reports").path)
        #expect(mounted?.path.hasSuffix("/Public/Public/reports") == true)
        #expect(mounted?.path.contains("/Public/Public/Public") == false)

        let relative = mounted.map { String($0.path.dropFirst(volumes.path.count)) } ?? ""
        #expect(relative == "/Public/Public/reports", "every Public level must survive the mapping")

        let mountedRoot = bookmark.smbMountedURL(remotePath: "/", volumesDirectory: volumes)
        #expect(mountedRoot?.path == volumes.appendingPathComponent("Public").path)

        // Provider-level static helper must agree with the model mapping.
        let providerMounted = RemoteFileProvider.smbMountedURL(
            for: bookmark,
            remotePath: "/Public/reports",
            volumesDirectory: volumes
        )
        #expect(providerMounted?.path == mounted?.path)
    }

    /// Asserts the canonical model AND accessors: the raw stored fields are `shareName == "Public"`,
    /// `basePath == "/Public/reports"` and the mount mapping is `/Volumes/Public/Public/reports`.
    private func expectCanonicalReports(_ bookmark: RemoteBookmark, volumes: URL) {
        #expect(bookmark.shareName == "Public")
        #expect(bookmark.basePath == "/Public/reports")
        expectCanonicalReportsAccessors(bookmark, volumes: volumes)
    }

    // MARK: Legacy JSON decode + repeated normalizedForStorage

    @Test("R3-08: legacy {shareName:nil, basePath:/Public/Public/reports} decodes and normalizes once, then stays fixed")
    func legacyJSONDecodeAndRepeatedNormalization() throws {
        let volumes = try makeTempDirectory("Volumes")
        defer { try? FileManager.default.removeItem(at: volumes) }

        let decoded = try JSONDecoder().decode(RemoteBookmark.self, from: legacyJSON(basePath: "/Public/Public/reports"))
        // Raw persisted fields (Codable bypasses the normalizing init).
        #expect(decoded.shareName == nil)
        #expect(decoded.basePath == "/Public/Public/reports")
        // Accessors normalize at use (raw stored fields stay untouched until normalizedForStorage).
        #expect(decoded.smbShareName == "Public")
        #expect(decoded.smbRelativeBasePath == "/Public/reports")
        #expect(decoded.rootURI.path == "/Public/reports")
        expectCanonicalReportsAccessors(decoded, volumes: volumes)

        // normalizedForStorage() infers once and is a fixed point.
        var normalized = decoded.normalizedForStorage()
        expectCanonicalReports(normalized, volumes: volumes)
        for iteration in 0..<5 {
            let next = normalized.normalizedForStorage()
            #expect(next == normalized, "normalizedForStorage changed the model on iteration \(iteration)")
            expectCanonicalReports(next, volumes: volumes)
            normalized = next
        }
        // The raw persisted fields on the returned copy are normalized too (not only accessors).
        #expect(normalized.shareName == "Public")
        #expect(normalized.basePath == "/Public/reports")
    }

    // MARK: RemoteBookmarkStore load -> save -> reload -> edit/save -> allBookmarks

    @Test("R3-08: RemoteBookmarkStore load/save/reload/edit/save is idempotent for legacy /Public/Public/reports")
    func storeLoadSaveReloadEditIsIdempotent() throws {
        let base = try makeTempDirectory("Store")
        defer { try? FileManager.default.removeItem(at: base) }
        let volumes = base.appendingPathComponent("Volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        let storageURL = base.appendingPathComponent("remote-bookmarks.json")
        let keychain = makeTestKeychain()

        // Seed the persisted store with a raw legacy bookmark.
        let legacyPayload = Data("[\(String(data: legacyJSON(basePath: "/Public/Public/reports"), encoding: .utf8) ?? "")]".utf8)
        try legacyPayload.write(to: storageURL, options: .atomic)

        // 1. Store load migrates the legacy payload once and writes it back normalized.
        let loaded = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        #expect(loaded.allBookmarks().count == 1)
        let afterLoad = try #require(loaded.allBookmarks().first)
        #expect(afterLoad.id == Self.legacyID)
        expectCanonicalReports(afterLoad, volumes: volumes)

        let onDiskAfterLoad = try rawPersistedBookmarks(at: storageURL)
        #expect(onDiskAfterLoad.count == 1)
        #expect(onDiskAfterLoad[0].shareName == "Public")
        #expect(onDiskAfterLoad[0].basePath == "/Public/reports")

        // 2. Save/reload without edits: values unchanged.
        let reloaded = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        let afterReload = try #require(reloaded.allBookmarks().first)
        expectCanonicalReports(afterReload, volumes: volumes)

        // 3. Edit and save: the share-named base segment is preserved.
        var edited = afterReload
        edited.name = "Edited NAS"
        try reloaded.upsert(edited)
        let reloadedAfterEdit = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        let afterEdit = try #require(reloadedAfterEdit.allBookmarks().first)
        #expect(afterEdit.name == "Edited NAS")
        #expect(afterEdit.id == Self.legacyID)
        expectCanonicalReports(afterEdit, volumes: volumes)

        // 4. Saving the already-normalized model again (and again) is a fixed point.
        try reloadedAfterEdit.upsert(afterEdit)
        try reloadedAfterEdit.upsert(afterEdit)
        let reloadedAgain = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        #expect(reloadedAgain.allBookmarks().count == 1)
        let final = try #require(reloadedAgain.allBookmarks().first)
        expectCanonicalReports(final, volumes: volumes)
        #expect(final == afterEdit, "model changed across save/reload cycles")

        let onDiskFinal = try rawPersistedBookmarks(at: storageURL)
        #expect(onDiskFinal.count == 1)
        #expect(onDiskFinal[0].shareName == "Public")
        #expect(onDiskFinal[0].basePath == "/Public/reports")
    }

    // MARK: /Public/Public (share Public + base /Public)

    @Test("R3-08: legacy {shareName:nil, basePath:/Public/Public} becomes (Public, /Public) and stays fixed")
    func legacyDoublePublicBecomesSharePlusPublicBase() throws {
        let base = try makeTempDirectory("DoublePublic")
        defer { try? FileManager.default.removeItem(at: base) }
        let volumes = base.appendingPathComponent("Volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)

        let decoded = try JSONDecoder().decode(RemoteBookmark.self, from: legacyJSON(basePath: "/Public/Public"))
        #expect(decoded.shareName == nil)
        #expect(decoded.basePath == "/Public/Public")
        #expect(decoded.smbShareName == "Public")
        #expect(decoded.smbRelativeBasePath == "/Public")
        #expect(decoded.rootURI.path == "/Public")

        // Mount mapping: /Volumes/Public + base /Public = /Volumes/Public/Public.
        let mounted = try #require(decoded.smbMountedURL(remotePath: "/Public", volumesDirectory: volumes))
        #expect(mounted.path == volumes.appendingPathComponent("Public/Public").path)
        #expect(mounted.path.hasSuffix("/Public/Public"))
        let providerMounted = try #require(
            RemoteFileProvider.smbMountedURL(for: decoded, remotePath: "/Public", volumesDirectory: volumes)
        )
        #expect(providerMounted.path == mounted.path)

        // Repeated normalization never removes the second Public.
        var normalized = decoded.normalizedForStorage()
        #expect(normalized.shareName == "Public")
        #expect(normalized.basePath == "/Public")
        for _ in 0..<5 {
            let next = normalized.normalizedForStorage()
            #expect(next == normalized)
            #expect(next.shareName == "Public")
            #expect(next.basePath == "/Public")
            normalized = next
        }

        // Store round-trip: legacy payload -> load -> save -> reload -> edit/save.
        let storageURL = base.appendingPathComponent("remote-bookmarks.json")
        let keychain = makeTestKeychain()
        try Data("[\(String(data: legacyJSON(basePath: "/Public/Public"), encoding: .utf8) ?? "")]".utf8)
            .write(to: storageURL, options: .atomic)
        let store = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        let loaded = try #require(store.allBookmarks().first)
        #expect(loaded.shareName == "Public")
        #expect(loaded.basePath == "/Public")
        #expect(loaded.smbRelativeBasePath == "/Public")
        let mountedLoaded = try #require(loaded.smbMountedURL(remotePath: "/Public", volumesDirectory: volumes))
        #expect(mountedLoaded.path == volumes.appendingPathComponent("Public/Public").path)

        var edited = loaded
        edited.name = "Edited Double Public"
        try store.upsert(edited)
        let reloaded = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        let after = try #require(reloaded.allBookmarks().first)
        #expect(after.shareName == "Public")
        #expect(after.basePath == "/Public")
        #expect(after.name == "Edited Double Public")
    }

    // MARK: Explicit share never strips

    @Test("R3-08: explicit share Public + /Public/Public/reports keeps every segment through store reloads")
    func explicitShareRepeatedSegmentsStay() throws {
        let base = try makeTempDirectory("Explicit")
        defer { try? FileManager.default.removeItem(at: base) }
        let volumes = base.appendingPathComponent("Volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: volumes, withIntermediateDirectories: true)
        let storageURL = base.appendingPathComponent("remote-bookmarks.json")
        let keychain = makeTestKeychain()

        let decoded = try JSONDecoder().decode(
            RemoteBookmark.self,
            from: legacyJSON(basePath: "/Public/Public/reports", shareName: "Public")
        )
        #expect(decoded.shareName == "Public")
        #expect(decoded.basePath == "/Public/Public/reports")
        #expect(decoded.smbShareName == "Public")
        #expect(decoded.smbRelativeBasePath == "/Public/Public/reports")
        #expect(decoded.rootURI.path == "/Public/Public/reports")
        #expect(RemoteBookmark.normalizeSMB(shareName: "Public", basePath: "/Public/Public/reports").shareName == "Public")
        #expect(RemoteBookmark.normalizeSMB(shareName: "Public", basePath: "/Public/Public/reports").basePath == "/Public/Public/reports")

        // No level is ever dropped: one Public from the mount + two from the base path.
        let mounted = try #require(decoded.smbMountedURL(remotePath: "/Public/Public/reports", volumesDirectory: volumes))
        #expect(mounted.path == volumes.appendingPathComponent("Public/Public/Public/reports").path)
        #expect(mounted.path.hasSuffix("/Public/Public/Public/reports"))
        let providerMounted = try #require(
            RemoteFileProvider.smbMountedURL(for: decoded, remotePath: "/Public/Public/reports", volumesDirectory: volumes)
        )
        #expect(providerMounted.path == mounted.path)

        // Repeated normalize calls never strip.
        var normalized = decoded.normalizedForStorage()
        for _ in 0..<5 {
            #expect(normalized.shareName == "Public")
            #expect(normalized.basePath == "/Public/Public/reports")
            normalized = normalized.normalizedForStorage()
        }

        // Persist through the store: load -> save -> reload -> edit/save -> allBookmarks.
        try Data("[\(String(data: legacyJSON(basePath: "/Public/Public/reports", shareName: "Public"), encoding: .utf8) ?? "")]".utf8)
            .write(to: storageURL, options: .atomic)
        let store = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        let loaded = try #require(store.allBookmarks().first)
        #expect(loaded.shareName == "Public")
        #expect(loaded.basePath == "/Public/Public/reports")

        var edited = loaded
        edited.name = "Edited Explicit"
        try store.upsert(edited)
        let reloaded = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        let after = try #require(reloaded.allBookmarks().first)
        #expect(after.shareName == "Public")
        #expect(after.basePath == "/Public/Public/reports")
        #expect(after.name == "Edited Explicit")
        let mountedAfter = try #require(after.smbMountedURL(remotePath: "/Public/Public/reports", volumesDirectory: volumes))
        #expect(mountedAfter.path == volumes.appendingPathComponent("Public/Public/Public/reports").path)
    }

    // MARK: normalizeSMB fixed point table

    @Test("R3-08: normalizeSMB is a fixed point for inferred, explicit, root-only and repeated-segment inputs")
    func normalizeSMBFixedPointTable() {
        let cases: [(shareName: String?, basePath: String, expectedShare: String?, expectedBase: String)] = [
            // Legacy without explicit share: first segment inferred and removed ONCE.
            (nil, "/Public/media", "Public", "/media"),
            (nil, "/Public", "Public", "/"),
            (nil, "/Public/Public/reports", "Public", "/Public/reports"),
            (nil, "/Public/Public", "Public", "/Public"),
            (nil, "/", nil, "/"),
            ("", "/Public/media", "Public", "/media"),
            ("", "/Public/Public/reports", "Public", "/Public/reports"),
            // Explicit share: authoritative, basePath never stripped.
            ("Public", "/media", "Public", "/media"),
            ("Public", "/", "Public", "/"),
            ("Public", "/Public", "Public", "/Public"),
            ("Public", "/Public/media", "Public", "/Public/media"),
            ("Public", "/Public/Public/reports", "Public", "/Public/Public/reports"),
            ("Media", "/photos/2024", "Media", "/photos/2024")
        ]

        for entry in cases {
            var current = RemoteBookmark.normalizeSMB(shareName: entry.shareName, basePath: entry.basePath)
            #expect(current.shareName == entry.expectedShare, "shareName for (\(entry.shareName ?? "nil"), \(entry.basePath))")
            #expect(current.basePath == entry.expectedBase, "basePath for (\(entry.shareName ?? "nil"), \(entry.basePath))")
            for iteration in 0..<5 {
                let next = RemoteBookmark.normalizeSMB(shareName: current.shareName, basePath: current.basePath)
                #expect(
                    next.shareName == current.shareName && next.basePath == current.basePath,
                    "normalizeSMB not idempotent at iteration \(iteration) for (\(entry.shareName ?? "nil"), \(entry.basePath))"
                )
                current = next
            }
        }
    }

    // MARK: Model init never double-infers

    @Test("R3-08: RemoteBookmark init infers once and explicit-share init never strips")
    func modelInitNeverDoubleInfers() throws {
        let volumes = try makeTempDirectory("Volumes")
        defer { try? FileManager.default.removeItem(at: volumes) }

        // Inferring init.
        let inferred = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/Public/reports"
        )
        expectCanonicalReports(inferred, volumes: volumes)

        // Re-constructing the saved model the way the builder/sheet does (explicit share + saved
        // base path) must be identical: no second strip.
        let rebuilt = RemoteBookmark(
            id: inferred.id,
            name: inferred.name,
            protocolType: .smb,
            host: inferred.host,
            username: inferred.username,
            basePath: inferred.basePath,
            useTLS: inferred.useTLS,
            shareName: inferred.shareName
        )
        #expect(rebuilt == inferred)
        expectCanonicalReports(rebuilt, volumes: volumes)

        // Explicit share + legacy repeated payload stays verbatim.
        let explicit = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/Public/reports",
            shareName: "Public"
        )
        #expect(explicit.shareName == "Public")
        #expect(explicit.basePath == "/Public/Public/reports")
        #expect(explicit.smbRelativeBasePath == "/Public/Public/reports")
        #expect(explicit.rootURI.path == "/Public/Public/reports")
        #expect(explicit.normalizedForStorage() == explicit)
        let explicitMounted = try #require(explicit.smbMountedURL(remotePath: "/Public/Public/reports", volumesDirectory: volumes))
        #expect(explicitMounted.path == volumes.appendingPathComponent("Public/Public/Public/reports").path)

        // Classic inferred payload still works exactly as before.
        let classic = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/media"
        )
        #expect(classic.shareName == "Public")
        #expect(classic.basePath == "/media")
        #expect(classic.rootURI.path == "/media")
    }

    // MARK: Provider-level mapping

    @Test("R3-08: RemoteFileProvider.smbMountedURL maps raw legacy and normalized bookmarks identically")
    func providerLevelMappingIsIdempotent() throws {
        let volumes = try makeTempDirectory("Volumes")
        defer { try? FileManager.default.removeItem(at: volumes) }

        let rawLegacy = try JSONDecoder().decode(RemoteBookmark.self, from: legacyJSON(basePath: "/Public/Public/reports"))
        let normalized = rawLegacy.normalizedForStorage()

        for bookmark in [rawLegacy, normalized] {
            let mapped = try #require(
                RemoteFileProvider.smbMountedURL(
                    for: bookmark,
                    remotePath: "/Public/reports",
                    volumesDirectory: volumes
                )
            )
            #expect(mapped.path == volumes.appendingPathComponent("Public/Public/reports").path)
            #expect(mapped.path.hasSuffix("/Public/Public/reports"))
            #expect(!mapped.path.contains("/Public/Public/Public"))
        }
        #expect(
            RemoteFileProvider.smbMountedURL(for: rawLegacy, remotePath: "/Public/reports", volumesDirectory: volumes)
                == RemoteFileProvider.smbMountedURL(for: normalized, remotePath: "/Public/reports", volumesDirectory: volumes)
        )

        // Share root maps to the mount point itself.
        let root = try #require(RemoteFileProvider.smbMountedURL(for: rawLegacy, remotePath: "/", volumesDirectory: volumes))
        #expect(root.path == volumes.appendingPathComponent("Public").path)

        // Non-SMB bookmarks never SMB-map.
        let sftp = RemoteBookmark(
            name: "SFTP",
            protocolType: .sftp,
            host: "srv.example",
            basePath: "/Public/reports"
        )
        let sftpMapped = RemoteFileProvider.smbMountedURL(for: sftp, remotePath: "/Public/reports", volumesDirectory: volumes)
        #expect(sftpMapped == nil)

        // A shareless SMB bookmark cannot map to /Volumes.
        let shareless = RemoteBookmark(
            name: "Root Only",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/"
        )
        let sharelessMapped = RemoteFileProvider.smbMountedURL(for: shareless, remotePath: "/", volumesDirectory: volumes)
        #expect(sharelessMapped == nil)
    }
}

import FolioCore
import Foundation
import Testing

// MARK: - P1-16 / R3-08 Regression: SMB share / base path double-join and idempotence
//
// `RemoteBookmark` stores SMB paths relative to the share root while the share itself lives in
// `shareName`. A legacy bookmark could hold `basePath: "/Public/media"` with `shareName: nil`,
// which previously produced `/Volumes/Public/Public/media`.
//
// R3-08 idempotence rule (`normalizeSMB`):
//   * an EXPLICIT (non-empty) share name is authoritative: `basePath` is NEVER stripped, so
//     `shareName: "Public"` + `basePath: "/Public/media"` stays `(Public, /Public/media)` — a
//     legitimate subfolder named like the share survives every reload/save cycle;
//   * only when `shareName` is nil/empty is the first `basePath` segment inferred as the share and
//     removed ONCE: `/Public/media` -> (Public, /media); `/Public` -> (Public, /); `/` -> (nil, /);
//     `/Public/Public/reports` -> (Public, /Public/reports).
//
// Legacy persisted bookmarks decode through the synthesized `Codable` init (bypassing `init`),
// so `smbShareName` / `smbRelativeBasePath` / `rootURI` / `smbMountedURL` must normalize at use.
// `RemoteBookmarkStore` additionally migrates persisted payloads once via `normalizedForStorage()`.

@Suite("SMB bookmark normalization (P1-16)")
struct SMBBookmarkNormalizationTests {

    private func makeTempVolumes() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SMBBookmarkNormalizationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Newly constructed bookmarks (init normalizes)

    @Test("P1-16: inferred share from /Public/media strips the duplicate share prefix")
    func inferredShareStripsDuplicatePrefix() {
        let bookmark = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/media"
        )
        #expect(bookmark.shareName == "Public")
        #expect(bookmark.basePath == "/media")
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/media")
        #expect(bookmark.rootURI == FileURI.remote(scheme: .smb, host: bookmark.id.uuidString, path: "/media"))
        #expect(bookmark.rootURI.path == "/media")
    }

    @Test("P1-16: inferred share from /Public yields the share root")
    func inferredShareRoot() {
        let bookmark = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public"
        )
        #expect(bookmark.shareName == "Public")
        #expect(bookmark.basePath == "/")
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/")
        #expect(bookmark.rootURI.path == "/")
    }

    @Test("P1-16: explicit share wins and keeps a nested base path")
    func explicitShareKeepsNestedBasePath() {
        let bookmark = RemoteBookmark(
            name: "Media",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/photos",
            shareName: "Media"
        )
        #expect(bookmark.shareName == "Media")
        #expect(bookmark.basePath == "/photos")
        #expect(bookmark.smbShareName == "Media")
        #expect(bookmark.smbRelativeBasePath == "/photos")
        #expect(bookmark.rootURI.path == "/photos")
    }

    @Test("R3-08: explicit share never strips a share-named basePath segment")
    func explicitShareKeepsShareNamedBasePathSegment() {
        let bookmark = RemoteBookmark(
            name: "Public",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/media",
            shareName: "Public"
        )
        #expect(bookmark.shareName == "Public")
        #expect(bookmark.basePath == "/Public/media", "an explicit share makes basePath authoritative")
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/Public/media")
        #expect(bookmark.rootURI.path == "/Public/media")
    }

    @Test("R3-08: explicit share with basePath equal to the share name keeps that subfolder")
    func explicitShareWithShareNamedBasePathStays() {
        let bookmark = RemoteBookmark(
            name: "Public",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public",
            shareName: "Public"
        )
        #expect(bookmark.shareName == "Public")
        #expect(bookmark.basePath == "/Public")
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/Public")
        #expect(bookmark.rootURI.path == "/Public")
    }

    @Test("P1-16: root-only base path keeps no share and maps to the VFS root")
    func rootOnlyBasePath() {
        let bookmark = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/"
        )
        #expect(bookmark.shareName == nil)
        #expect(bookmark.basePath == "/")
        #expect(bookmark.smbShareName == nil)
        #expect(bookmark.smbRelativeBasePath == "/")
        #expect(bookmark.rootURI.path == "/")
        #expect(bookmark.smbMountedURL(remotePath: "/") == nil, "an SMB bookmark without a share cannot map to /Volumes")
    }

    @Test("P1-16: explicit share root maps to the share mount and ignores no duplicate prefix")
    func explicitShareRoot() throws {
        let volumes = try makeTempVolumes()
        defer { try? FileManager.default.removeItem(at: volumes) }
        let bookmark = RemoteBookmark(
            name: "Public",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/",
            shareName: "Public"
        )
        #expect(bookmark.smbShareName == "Public")
        #expect(bookmark.smbRelativeBasePath == "/")
        #expect(bookmark.rootURI.path == "/")

        let mountedRoot = try #require(bookmark.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(mountedRoot.path == volumes.appendingPathComponent("Public").path)

        let mountedClip = try #require(bookmark.smbMountedURL(remotePath: "/media/clip.mov", volumesDirectory: volumes))
        #expect(mountedClip.path == volumes.appendingPathComponent("Public/media/clip.mov").path)
        #expect(mountedClip.path.hasSuffix("/Public/media/clip.mov"))
        #expect(!mountedClip.path.contains("Public/Public"))
    }

    @Test("P1-16: explicit share with nested base path maps to /Volumes/<share>/<nested path>")
    func explicitShareNestedMapping() throws {
        let volumes = try makeTempVolumes()
        defer { try? FileManager.default.removeItem(at: volumes) }
        let bookmark = RemoteBookmark(
            name: "Media",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/photos/2024",
            shareName: "Media"
        )
        #expect(bookmark.rootURI.path == "/photos/2024")

        let mountedRoot = try #require(bookmark.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(mountedRoot.path == volumes.appendingPathComponent("Media").path)

        let mountedDir = try #require(bookmark.smbMountedURL(remotePath: "/photos/2024", volumesDirectory: volumes))
        #expect(mountedDir.path == volumes.appendingPathComponent("Media/photos/2024").path)

        let mountedFile = try #require(bookmark.smbMountedURL(remotePath: "/photos/2024/a.jpg", volumesDirectory: volumes))
        #expect(mountedFile.path == volumes.appendingPathComponent("Media/photos/2024/a.jpg").path)
        #expect(!mountedFile.path.contains("Media/Media"))
    }

    // MARK: - Legacy persisted bookmarks (Codable bypasses init)

    @Test("P1-16: legacy JSON bookmark with duplicated basePath normalizes at use without Public/Public")
    func legacyDecodedBookmarkNormalizesAtUse() throws {
        let volumes = try makeTempVolumes()
        defer { try? FileManager.default.removeItem(at: volumes) }
        let id = UUID()
        // Historical payload: no explicit share, basePath still embeds the share name.
        let json = """
        {
          "id": "\(id.uuidString)",
          "name": "Legacy NAS",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "guest",
          "basePath": "/Public/media",
          "useTLS": true
        }
        """
        let decoded = try JSONDecoder().decode(RemoteBookmark.self, from: Data(json.utf8))

        // Synthesized Codable keeps the raw persisted fields...
        #expect(decoded.id == id)
        #expect(decoded.shareName == nil)
        #expect(decoded.basePath == "/Public/media")
        // ...but every runtime accessor normalizes them.
        #expect(decoded.smbShareName == "Public")
        #expect(decoded.smbRelativeBasePath == "/media")
        #expect(decoded.rootURI == FileURI.remote(scheme: .smb, host: id.uuidString, path: "/media"))
        #expect(decoded.rootURI.path == "/media")

        let mountedClip = try #require(decoded.smbMountedURL(remotePath: "/media/clip.mov", volumesDirectory: volumes))
        #expect(mountedClip.path == volumes.appendingPathComponent("Public/media/clip.mov").path)
        #expect(mountedClip.path.hasSuffix("/Public/media/clip.mov"))
        #expect(!mountedClip.path.contains("Public/Public"))

        let mountedRoot = try #require(decoded.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(mountedRoot.path == volumes.appendingPathComponent("Public").path)
        #expect(mountedRoot.lastPathComponent == "Public")
    }

    @Test("R3-08: legacy JSON bookmark with explicit share keeps the full basePath (no triple Public)")
    func legacyDecodedExplicitShareKeepsBasePath() throws {
        let volumes = try makeTempVolumes()
        defer { try? FileManager.default.removeItem(at: volumes) }
        let id = UUID()
        let json = """
        {
          "id": "\(id.uuidString)",
          "name": "Legacy Public",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "guest",
          "basePath": "/Public/media",
          "useTLS": true,
          "shareName": "Public"
        }
        """
        let decoded = try JSONDecoder().decode(RemoteBookmark.self, from: Data(json.utf8))
        #expect(decoded.shareName == "Public")
        #expect(decoded.basePath == "/Public/media", "raw persisted field is untouched by Codable")
        #expect(decoded.smbShareName == "Public")
        // R3-08: an explicit share never strips the basePath, so the share-named subfolder stays.
        #expect(decoded.smbRelativeBasePath == "/Public/media")
        #expect(decoded.rootURI.path == "/Public/media")

        // remotePath is share-relative: one `Public` comes from the mount, one from the base path.
        let mountedClip = try #require(decoded.smbMountedURL(remotePath: "/Public/media/clip.mov", volumesDirectory: volumes))
        #expect(mountedClip.path == volumes.appendingPathComponent("Public/Public/media/clip.mov").path)
        #expect(mountedClip.path.hasSuffix("/Public/Public/media/clip.mov"))
        #expect(!mountedClip.path.contains("Public/Public/Public"))

        let mountedRoot = try #require(decoded.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(mountedRoot.path == volumes.appendingPathComponent("Public").path)
    }

    @Test("R3-08: legacy JSON bookmark with explicit share + /Public base stays /Public")
    func legacyDecodedExplicitShareWithShareNamedBaseStays() throws {
        let volumes = try makeTempVolumes()
        defer { try? FileManager.default.removeItem(at: volumes) }
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "name": "Legacy Public Subfolder",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "guest",
          "basePath": "/Public",
          "useTLS": true,
          "shareName": "Public"
        }
        """
        let decoded = try JSONDecoder().decode(RemoteBookmark.self, from: Data(json.utf8))
        #expect(decoded.smbShareName == "Public")
        #expect(decoded.smbRelativeBasePath == "/Public")
        #expect(decoded.rootURI.path == "/Public")

        let mounted = try #require(decoded.smbMountedURL(remotePath: "/Public", volumesDirectory: volumes))
        #expect(mounted.path == volumes.appendingPathComponent("Public/Public").path)
        #expect(mounted.path.hasSuffix("/Public/Public"))
    }

    @Test("P1-16: legacy JSON bookmark whose basePath is only the share maps to the share root")
    func legacyDecodedShareOnlyBasePath() throws {
        let volumes = try makeTempVolumes()
        defer { try? FileManager.default.removeItem(at: volumes) }
        let json = """
        {
          "id": "\(UUID().uuidString)",
          "name": "Legacy Public",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "guest",
          "basePath": "/Public",
          "useTLS": true
        }
        """
        let decoded = try JSONDecoder().decode(RemoteBookmark.self, from: Data(json.utf8))
        #expect(decoded.smbShareName == "Public")
        #expect(decoded.smbRelativeBasePath == "/")
        #expect(decoded.rootURI.path == "/")

        let mountedRoot = try #require(decoded.smbMountedURL(remotePath: "/", volumesDirectory: volumes))
        #expect(mountedRoot.path == volumes.appendingPathComponent("Public").path)
    }

    // MARK: - Non-SMB schemes are unaffected

    @Test("P1-16: non-SMB bookmarks keep their base path untouched and never SMB-map")
    func nonSMBBookmarksUnaffected() {
        let bookmark = RemoteBookmark(
            name: "SFTP",
            protocolType: .sftp,
            host: "srv.example",
            basePath: "/srv/data"
        )
        #expect(bookmark.shareName == nil)
        #expect(bookmark.basePath == "/srv/data")
        #expect(bookmark.smbShareName == nil)
        #expect(bookmark.smbRelativeBasePath == "/srv/data")
        #expect(bookmark.rootURI.path == "/srv/data")
        #expect(bookmark.smbMountedURL(remotePath: "/srv/data/a.txt") == nil)
    }
}

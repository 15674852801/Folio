import FolioCore
@testable import FolioApp
import Foundation
import Testing

// MARK: - P1-16 / R3-08 Regression: SMB share/base path double-join on the connection sheet save path
//
// The sheet used to hand raw `shareName` / `basePath` fields to `RemoteBookmark` without a
// testable seam. The save path now goes through `RemoteConnectionBookmarkBuilder`, which passes
// the raw trimmed values to `RemoteBookmark.init` so the model's SMB normalization runs:
//   * `/Public/media` + empty share -> share "Public", base "/media" (first segment inferred once);
//   * `/Public` + empty share       -> share "Public", base "/";
//   * `/Public/Public/reports` + empty share -> share "Public", base "/Public/reports";
//   * explicit "Media" + `/photos`  -> both kept;
//   * explicit "Public" + `/Public/media` -> BOTH kept as-is (R3-08: an explicit share never
//     strips basePath, so editing a saved bookmark cannot lose a share-named subfolder).
// The resulting bookmark must never map to `/Volumes/Public/Public/...` for an inferred/legacy
// payload, and must be stable across save -> edit -> save cycles.

@Suite("RemoteConnectionSheet bookmark save (P1-16)")
@MainActor
struct RemoteConnectionBookmarkBuilderTests {
    private func makeInput(
        name: String = "",
        protocolType: RemoteProtocol = .smb,
        host: String = "nas.local",
        basePath: String = "/",
        shareName: String = "",
        portText: String = "",
        username: String = "guest"
    ) -> RemoteConnectionFormInput {
        var input = RemoteConnectionFormInput()
        input.name = name
        input.protocolType = protocolType
        input.host = host
        input.basePath = basePath
        input.shareName = shareName
        input.portText = portText
        input.username = username
        return input
    }

    private func bookmark(from input: RemoteConnectionFormInput, editingID: UUID? = nil) throws -> RemoteBookmark {
        switch RemoteConnectionBookmarkBuilder.makeBookmark(from: input, editingID: editingID) {
        case .success(let bookmark):
            return bookmark
        case .failure(let error):
            Issue.record("Unexpected builder failure: \(error)")
            throw error
        }
    }

    @Test("P1-16: sheet input /Public/media with empty share saves as share Public + base /media")
    func inferredShareFromBasePath() throws {
        let saved = try bookmark(from: makeInput(basePath: "/Public/media", shareName: ""))
        #expect(saved.protocolType == .smb)
        #expect(saved.shareName == "Public")
        #expect(saved.basePath == "/media")
        #expect(saved.smbShareName == "Public")
        #expect(saved.smbRelativeBasePath == "/media")
        #expect(saved.rootURI.path == "/media")
        let volumes = try makeUniqueTempDir("RemoteConnectionBuilderVolumes")
        defer { try? FileManager.default.removeItem(at: volumes) }
        let mounted = try #require(saved.smbMountedURL(remotePath: "/media/clip.mov", volumesDirectory: volumes))
        #expect(mounted.path == volumes.appendingPathComponent("Public/media/clip.mov").path)
        #expect(!mounted.path.contains("Public/Public"))
    }

    @Test("P1-16: sheet input /Public with empty share saves as the share root")
    func inferredShareRoot() throws {
        let saved = try bookmark(from: makeInput(basePath: "/Public", shareName: ""))
        #expect(saved.shareName == "Public")
        #expect(saved.basePath == "/")
        #expect(saved.rootURI.path == "/")
    }

    @Test("P1-16: explicit share Media + /photos keeps both unchanged")
    func explicitShareWithNestedBasePath() throws {
        let saved = try bookmark(from: makeInput(basePath: "/photos", shareName: "Media"))
        #expect(saved.shareName == "Media")
        #expect(saved.basePath == "/photos")
        #expect(saved.smbShareName == "Media")
        #expect(saved.smbRelativeBasePath == "/photos")
        #expect(saved.rootURI.path == "/photos")
    }

    @Test("R3-08: explicit share Public + /Public/media keeps the full basePath")
    func explicitShareKeepsShareNamedBasePath() throws {
        let saved = try bookmark(from: makeInput(basePath: "/Public/media", shareName: "Public"))
        #expect(saved.shareName == "Public")
        #expect(saved.basePath == "/Public/media")
        #expect(saved.smbShareName == "Public")
        #expect(saved.smbRelativeBasePath == "/Public/media")
        #expect(saved.rootURI.path == "/Public/media")
        let volumes = try makeUniqueTempDir("RemoteConnectionBuilderVolumes")
        defer { try? FileManager.default.removeItem(at: volumes) }
        let mounted = try #require(saved.smbMountedURL(remotePath: "/Public/media/clip.mov", volumesDirectory: volumes))
        #expect(mounted.path == volumes.appendingPathComponent("Public/Public/media/clip.mov").path)
        #expect(!mounted.path.contains("Public/Public/Public"))
    }

    @Test("P1-16: base path / with empty share leaves no inferred share and maps to the VFS root")
    func rootOnlyBasePath() throws {
        let saved = try bookmark(from: makeInput(basePath: "/", shareName: ""))
        #expect(saved.shareName == nil)
        #expect(saved.basePath == "/")
        #expect(saved.smbShareName == nil)
        #expect(saved.rootURI.path == "/")
        #expect(saved.smbMountedURL(remotePath: "/") == nil)
    }

    @Test("P1-16: sheet trims host/basePath/share and falls back to the host for a blank name")
    func trimsFieldsAndFallsBackToHost() throws {
        let saved = try bookmark(from: makeInput(
            name: "   ",
            host: "  nas.local  ",
            basePath: "  /Public/media  ",
            shareName: "  Public  ",
            portText: " 445 ",
            username: " guest "
        ))
        #expect(saved.name == "nas.local")
        #expect(saved.host == "nas.local")
        #expect(saved.port == 445)
        #expect(saved.username == "guest")
        #expect(saved.shareName == "Public")
        // R3-08: the explicit share is authoritative, so `/Public/media` is preserved verbatim.
        #expect(saved.basePath == "/Public/media")
        #expect(saved.rootURI.path == "/Public/media")
    }

    @Test("P1-16: blank base path defaults to / and an explicit bookmark name is preserved")
    func blankBasePathAndName() throws {
        let saved = try bookmark(from: makeInput(name: "家庭 NAS", basePath: "   ", shareName: "Public"))
        #expect(saved.name == "家庭 NAS")
        #expect(saved.basePath == "/")
        #expect(saved.shareName == "Public")
        #expect(saved.rootURI.path == "/")
    }

    @Test("P1-16: non-SMB protocols keep their base path untouched")
    func nonSMBProtocolUnaffected() throws {
        let saved = try bookmark(from: makeInput(
            name: "SFTP",
            protocolType: .sftp,
            host: "srv.example",
            basePath: "/srv/data",
            shareName: "ignored-share"
        ))
        #expect(saved.protocolType == .sftp)
        #expect(saved.basePath == "/srv/data")
        #expect(saved.rootURI.path == "/srv/data")
        #expect(saved.smbMountedURL(remotePath: "/srv/data/a.txt") == nil)
    }

    @Test("P1-16: a blank host is rejected with the missing-host validation error and saves no bookmark")
    func missingHostFails() {
        let result = RemoteConnectionBookmarkBuilder.makeBookmark(from: makeInput(host: "   ", basePath: "/Public/media"))
        guard case .failure(let error) = result else {
            Issue.record("Expected .failure(.missingHost), got \(result)")
            return
        }
        #expect(error == .missingHost)
        #expect(error.errorDescription == "请输入服务器地址或主机名")
    }

    @Test("P1-16: editing an existing bookmark preserves its id")
    func editingPreservesID() throws {
        let id = UUID()
        let saved = try bookmark(from: makeInput(basePath: "/Public/media"), editingID: id)
        #expect(saved.id == id)
        #expect(saved.shareName == "Public")
        #expect(saved.basePath == "/media")
    }

    // MARK: - R3-08 Idempotence (save -> edit -> save)

    @Test("R3-08: empty-share form infers once, then editing the saved bookmark yields an identical model")
    func inferredShareRoundTripThenEditIsStable() throws {
        let volumes = try makeUniqueTempDir("RemoteConnectionBuilderVolumes")
        defer { try? FileManager.default.removeItem(at: volumes) }

        // First save from the form with an empty share: `/Public/Public/reports` infers the share
        // ONCE, leaving the legitimate `/Public` subfolder in basePath.
        let first = try bookmark(from: makeInput(
            name: "NAS",
            basePath: "/Public/Public/reports",
            shareName: ""
        ))
        #expect(first.shareName == "Public")
        #expect(first.basePath == "/Public/reports")
        #expect(first.smbShareName == "Public")
        #expect(first.smbRelativeBasePath == "/Public/reports")
        #expect(first.rootURI.path == "/Public/reports")
        let mountedFirst = try #require(first.smbMountedURL(remotePath: "/Public/reports", volumesDirectory: volumes))
        #expect(mountedFirst.path == volumes.appendingPathComponent("Public/Public/reports").path)
        #expect(!mountedFirst.path.contains("Public/Public/Public"))

        // Re-open the saved bookmark in the sheet: the form now carries the explicit share and the
        // normalized base path. Saving must not strip another `/Public` segment.
        let edited = try bookmark(from: makeInput(
            name: first.name,
            host: first.host,
            basePath: first.basePath,
            shareName: first.shareName ?? "",
            username: first.username
        ), editingID: first.id)
        #expect(edited.id == first.id)
        #expect(edited == first)
        #expect(edited.shareName == "Public")
        #expect(edited.basePath == "/Public/reports")
        #expect(edited.smbRelativeBasePath == "/Public/reports")
        let mountedEdited = try #require(edited.smbMountedURL(remotePath: "/Public/reports", volumesDirectory: volumes))
        #expect(mountedEdited.path == volumes.appendingPathComponent("Public/Public/reports").path)

        // A second edit/save cycle is a fixed point.
        let editedAgain = try bookmark(from: makeInput(
            name: edited.name,
            host: edited.host,
            basePath: edited.basePath,
            shareName: edited.shareName ?? "",
            username: edited.username
        ), editingID: edited.id)
        #expect(editedAgain == first)
    }

    @Test("R3-08: editing a legacy bookmark inferred from empty share keeps its share-named subfolder")
    func editingLegacyBookmarkNormalizesOnce() throws {
        let id = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "name": "Legacy NAS",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "guest",
          "basePath": "/Public/Public/reports",
          "useTLS": true
        }
        """
        let legacy = try JSONDecoder().decode(RemoteBookmark.self, from: Data(legacyJSON.utf8))
        #expect(legacy.shareName == nil)
        #expect(legacy.basePath == "/Public/Public/reports")

        // The sheet seeds its fields from the raw bookmark (empty share, legacy base path); saving
        // runs the one-time inference and preserves the id.
        let saved = try bookmark(from: makeInput(
            name: legacy.name,
            host: legacy.host,
            basePath: legacy.basePath,
            shareName: legacy.shareName ?? "",
            username: legacy.username
        ), editingID: legacy.id)
        #expect(saved.id == id)
        #expect(saved.shareName == "Public")
        #expect(saved.basePath == "/Public/reports")
        #expect(saved.rootURI.path == "/Public/reports")

        // Editing the saved bookmark again is stable.
        let edited = try bookmark(from: makeInput(
            name: saved.name,
            host: saved.host,
            basePath: saved.basePath,
            shareName: saved.shareName ?? "",
            username: saved.username
        ), editingID: saved.id)
        #expect(edited == saved)
    }

    @Test("R3-08: explicit share Public + /Public/Public/reports preserves every segment")
    func explicitSharePreservesRepeatedShareSegments() throws {
        let saved = try bookmark(from: makeInput(basePath: "/Public/Public/reports", shareName: "Public"))
        #expect(saved.shareName == "Public")
        #expect(saved.basePath == "/Public/Public/reports")
        #expect(saved.smbRelativeBasePath == "/Public/Public/reports")
        #expect(saved.rootURI.path == "/Public/Public/reports")
        let volumes = try makeUniqueTempDir("RemoteConnectionBuilderVolumes")
        defer { try? FileManager.default.removeItem(at: volumes) }
        let mounted = try #require(saved.smbMountedURL(remotePath: "/Public/Public/reports", volumesDirectory: volumes))
        #expect(mounted.path == volumes.appendingPathComponent("Public/Public/Public/reports").path)
    }
}

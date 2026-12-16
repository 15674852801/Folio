import Foundation
import Testing
@testable import FolioBrowserViews
import FolioCore

// MARK: - P1-07 Regression: Browser target resolution for folders, local archives, nested and remote archives
//
// `BrowserFormatters.browsableTargetURI(for:)` is the shared "open in new tab / other pane /
// context-menu open" target resolver used by every browser view (Miller, Icon, List, context menu).
// It must only navigate to:
//   * directories  -> the directory itself
//   * local archive files -> the archive root (`archive:///path/foo.zip!/`)
// Nested archive entries (`archive:///outer.zip!/inner.zip`) and remote archives
// (`sftp://host/foo.zip`) have no directly browsable local archive root: returning the raw
// `archive://outer!/inner.zip` URI would make the browser try to list a ZIP as a directory.
// Those items are materialized into a local working archive first by `WorkspaceViewModel`.

@Suite("Archive Browse Target (BrowserViews)")
struct ArchiveBrowseTargetTests {

    // MARK: - Fixtures

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveBrowseTargetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A real, small local archive file on disk (its bytes only need to exist for path resolution).
    private func makeLocalArchive(at url: URL) throws {
        try Data("PK\u{05}\u{06}".utf8).write(to: url)
    }

    // MARK: - P1-07: folders and local archives

    @Test("P1-07: browsableTargetURI keeps folders and maps local archive files to the archive root")
    func p1_07_browsableTargetFolderAndLocalArchive() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        // A real folder on disk.
        let folderURL = base.appendingPathComponent("资料", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let folderItem = FileItem(
            uri: FileURI.fileURL(folderURL),
            name: "资料",
            kind: .folder
        )
        #expect(BrowserFormatters.browsableTargetURI(for: folderItem) == folderItem.uri,
                "a folder must target itself")

        // A real local archive file.
        let archiveURL = base.appendingPathComponent("项目 归档.zip")
        try makeLocalArchive(at: archiveURL)
        let archiveItem = FileItem(
            uri: FileURI.fileURL(archiveURL),
            name: "项目 归档.zip",
            kind: .archive
        )
        let target = BrowserFormatters.browsableTargetURI(for: archiveItem)
        let root = try #require(target, "a local archive must have a browsable archive root")
        #expect(root.isArchive)
        #expect(root.archiveHostPath == archiveURL.path)
        #expect(root.archiveInnerPath == "")
        #expect(root == FileURI.archive(filePath: archiveURL.path, innerPath: ""))
        // The archive root must never be exposed as the raw percent-encoded file URI.
        #expect(root.rawValue.hasPrefix("archive://"))
        #expect(root.displayPath.hasSuffix("!/"))

        // A folder *inside* an archive (archive root / subdirectory) targets itself.
        let innerFolderURI = FileURI.archive(filePath: archiveURL.path, innerPath: "子目录")
        let innerFolderItem = FileItem(uri: innerFolderURI, name: "子目录", kind: .folder)
        #expect(BrowserFormatters.browsableTargetURI(for: innerFolderItem) == innerFolderURI,
                "an archive subfolder must target itself")
    }

    // MARK: - P1-07: nested and remote archives

    @Test("P1-07: browsableTargetURI returns nil for nested archive entries and remote archives")
    func p1_07_browsableTargetNestedAndRemoteArchives() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }

        let outerURL = base.appendingPathComponent("outer.zip")
        try makeLocalArchive(at: outerURL)
        let innerURL = base.appendingPathComponent("inner.zip")
        try makeLocalArchive(at: innerURL)

        // Nested archive *entry*: archive:///.../outer.zip!/inner.zip — not directly browsable.
        let nestedEntryURI = FileURI.archive(filePath: outerURL.path, innerPath: "inner.zip")
        let nestedItem = FileItem(uri: nestedEntryURI, name: "inner.zip", kind: .archive)
        #expect(nestedItem.isArchive)
        #expect(BrowserFormatters.browsableTargetURI(for: nestedItem) == nil,
                "nested archive entries must not be navigated as raw archive://…!/inner.zip")

        // Deeper nested archive entry.
        let deepNestedItem = FileItem(
            uri: FileURI.archive(filePath: outerURL.path, innerPath: "sub/inner.zip"),
            name: "inner.zip",
            kind: .archive
        )
        #expect(BrowserFormatters.browsableTargetURI(for: deepNestedItem) == nil)

        // Remote archive file (SFTP/WebDAV/S3/SMB): no local host to materialize from.
        for scheme in [FileScheme.sftp, .webdav, .s3, .smb] {
            let remoteURI = FileURI.remote(scheme: scheme, host: "srv", path: "/backup/data.zip")
            let remoteArchive = FileItem(uri: remoteURI, name: "data.zip", kind: .archive)
            #expect(remoteArchive.isArchive)
            #expect(BrowserFormatters.browsableTargetURI(for: remoteArchive) == nil,
                    "remote archive \(scheme.rawValue) must not be treated as a directly browsable local archive")
        }

        // A remote *folder* still targets itself.
        let remoteFolderURI = FileURI.remote(scheme: .sftp, host: "srv", path: "/backup")
        let remoteFolder = FileItem(uri: remoteFolderURI, name: "backup", kind: .folder)
        #expect(BrowserFormatters.browsableTargetURI(for: remoteFolder) == remoteFolderURI)

        // Ordinary files and remote non-archive files are not browsable targets.
        let plainFile = FileItem(
            uri: FileURI.fileURL(base.appendingPathComponent("notes.txt")),
            name: "notes.txt",
            kind: .regularFile
        )
        #expect(BrowserFormatters.browsableTargetURI(for: plainFile) == nil)

        let remotePlainFile = FileItem(
            uri: FileURI.remote(scheme: .sftp, host: "srv", path: "/backup/notes.txt"),
            name: "notes.txt",
            kind: .regularFile
        )
        #expect(BrowserFormatters.browsableTargetURI(for: remotePlainFile) == nil)
    }
}

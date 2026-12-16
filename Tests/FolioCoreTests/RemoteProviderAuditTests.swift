import Testing
import Foundation
import Darwin
import CryptoKit
@testable import FolioCore

/// Batch 2 audit regressions for `RemoteFileProvider`: items 1, 5, 6, 7, 15, 16, 17, 18, 19, 20,
/// plus R2 regressions (R2-01 remote `removeEmptyDirectory`, R2-03 identity, R2-04 Content-Length,
/// R2-05 SMB runtime mapping/store migration, R2-06 S3 pagination/CopyObject, R2-07 WebDAV 207,
/// R2-09 SMB strict metadata, R2-13 SFTP symlink targets).
///
/// The suite is serialized because `RemoteMockURLProtocol.state` is process-wide, and every test
/// drives the provider through a mocked `URLProtocol` (never a real network / real `/Volumes`).
@Suite("RemoteProviderAuditTests", .serialized)
struct RemoteProviderAuditTests {

    // MARK: - Fixtures

    private static let emptySHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    private func webdavBookmark(host: String = "webdav.mock") -> RemoteBookmark {
        RemoteBookmark(
            name: "WebDAV \(host)",
            protocolType: .webdav,
            host: host,
            username: "alice",
            basePath: "/",
            useTLS: false
        )
    }

    private func s3Bookmark(host: String = "s3.mock", bucket: String? = "bucket") -> RemoteBookmark {
        RemoteBookmark(
            name: "S3 \(host)",
            protocolType: .s3,
            host: host,
            username: "AKIAEXAMPLE",
            basePath: "/",
            useTLS: false,
            bucket: bucket,
            region: "us-east-1"
        )
    }

    private func sftpBookmark(host: String) -> RemoteBookmark {
        RemoteBookmark(name: "SFTP \(host)", protocolType: .sftp, host: host, username: "alice", basePath: "/")
    }

    private func smbBookmark(host: String) -> RemoteBookmark {
        RemoteBookmark(
            name: "SMB \(host)",
            protocolType: .smb,
            host: host,
            username: "alice",
            basePath: "/Public/media",
            shareName: "Public"
        )
    }

    private func s3URI(_ bookmark: RemoteBookmark, _ path: String) -> FileURI {
        FileURI.remote(scheme: .s3, host: bookmark.id.uuidString, path: path)
    }

    private func webdavURI(_ bookmark: RemoteBookmark, _ path: String) -> FileURI {
        FileURI.remote(scheme: .webdav, host: bookmark.id.uuidString, path: path)
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic pseudo-random looking bytes without relying on system RNG.
    private func makeDeterministicData(count: Int) -> Data {
        let pattern = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 17) })
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            let remaining = count - data.count
            if remaining >= pattern.count {
                data.append(pattern)
            } else {
                data.append(pattern.prefix(remaining))
            }
        }
        return data
    }

    /// Captures a thrown `VFSError`; records a failure when the operation succeeds or throws
    /// something else.
    private func expectVFSError(_ operation: () async throws -> Void) async -> VFSError? {
        do {
            try await operation()
            Issue.record("Expected a VFSError, but the operation succeeded")
            return nil
        } catch let error as VFSError {
            return error
        } catch {
            Issue.record("Expected a VFSError, but got \(type(of: error)): \(error)")
            return nil
        }
    }

    private func expectRemoteError(_ error: VFSError?) -> String? {
        guard let error else { return nil }
        if case .remoteError(let message) = error {
            return message
        }
        Issue.record("Expected VFSError.remoteError, got \(error)")
        return nil
    }

    private func webdavMultistatus(_ responses: String) -> String {
        "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(responses)</D:multistatus>"
    }

    private func webdavPropfindSelfOnly(_ path: String) -> String {
        webdavMultistatus("""
        <D:response><D:href>\(path)</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        """)
    }

    private func makeTempDirectory(_ label: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteProviderAuditTests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func smbURI(_ bookmark: RemoteBookmark, _ path: String) -> FileURI {
        FileURI.remote(scheme: .smb, host: bookmark.id.uuidString, path: path)
    }

    private func sftpURI(_ bookmark: RemoteBookmark, _ path: String) -> FileURI {
        FileURI.remote(scheme: .sftp, host: bookmark.id.uuidString, path: path)
    }

    private func smbShareBookmark(share: String = "Public", basePath: String = "/") -> RemoteBookmark {
        RemoteBookmark(
            name: "SMB \(share)",
            protocolType: .smb,
            host: "nas.local",
            username: "alice",
            basePath: basePath,
            shareName: share
        )
    }

    /// Builds an SMB provider backed by a throwaway bookmark store and an injected mount-point
    /// directory (never the real `/Volumes`, so no automatic `smb://` mount is attempted).
    private func makeSMBProvider(
        bookmark: RemoteBookmark,
        volumesDirectory: URL,
        secret: String? = nil
    ) throws -> (provider: RemoteFileProvider, cleanup: () -> Void) {
        let (store, directory) = try makeRemoteBookmarkStore([bookmark])
        let provider = RemoteFileProvider(
            scheme: .smb,
            bookmarkStore: store,
            secretResolver: { _ in secret },
            smbVolumesDirectory: volumesDirectory
        )
        return (provider, { try? FileManager.default.removeItem(at: directory) })
    }

    // MARK: - Item 1: trash must never permanently delete remotely

    @Test("Item 1: remote trash throws unsupportedOperation with zero network requests and zero deletions")
    func item1_trashThrowsUnsupportedWithoutNetworkOrDeletion() async throws {
        let schemes: [FileScheme] = [.sftp, .webdav, .s3, .smb]
        for scheme in schemes {
            let bookmark: RemoteBookmark
            switch scheme {
            case .sftp: bookmark = sftpBookmark(host: "sftp.mock")
            case .webdav: bookmark = webdavBookmark()
            case .s3: bookmark = s3Bookmark()
            case .smb: bookmark = smbBookmark(host: "smb.mock")
            default: continue
            }
            let harness = try makeRemoteMockProvider(
                scheme: scheme,
                bookmarks: [bookmark],
                secret: "pw",
                handler: { _ in RemoteMockResponse(statusCode: 200) }
            )
            defer { harness.cleanup() }

            // Capabilities must stay `.remoteFull` (no `.trash`).
            #expect(harness.provider.capabilities == .remoteFull)
            #expect(!harness.provider.capabilities.contains(.trash))

            let victim = FileURI.remote(scheme: scheme, host: bookmark.id.uuidString, path: "/victim.txt")
            let error = await expectVFSError { try await harness.provider.trash(itemAt: victim) }
            guard case .unsupportedOperation(let message)? = error else {
                Issue.record("Expected unsupportedOperation for \(scheme), got \(String(describing: error))")
                continue
            }
            #expect(message.contains("废纸篓"))
            #expect(message.contains("永久删除"))
            // Zero network requests proves no silent delete fallback ran.
            #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty)
        }
    }

    // MARK: - Item 5: cross-connection move must be rejected

    @Test("Item 5: move across different remote hosts throws unsupportedOperation for every scheme and leaves source intact")
    func item5_crossConnectionMoveIsRejectedForEveryScheme() async throws {
        let schemes: [FileScheme] = [.sftp, .webdav, .s3, .smb]
        for scheme in schemes {
            let sourceBookmark: RemoteBookmark
            let destinationBookmark: RemoteBookmark
            switch scheme {
            case .sftp:
                sourceBookmark = sftpBookmark(host: "source-host.mock")
                destinationBookmark = sftpBookmark(host: "destination-host.mock")
            case .webdav:
                sourceBookmark = webdavBookmark(host: "source-host.mock")
                destinationBookmark = webdavBookmark(host: "destination-host.mock")
            case .s3:
                sourceBookmark = s3Bookmark(host: "source-host.mock")
                destinationBookmark = s3Bookmark(host: "destination-host.mock")
            case .smb:
                sourceBookmark = smbBookmark(host: "source-host.mock")
                destinationBookmark = smbBookmark(host: "destination-host.mock")
            default: continue
            }
            let harness = try makeRemoteMockProvider(
                scheme: scheme,
                bookmarks: [sourceBookmark, destinationBookmark],
                handler: { _ in RemoteMockResponse(statusCode: 200) }
            )
            defer { harness.cleanup() }

            let source = FileURI.remote(scheme: scheme, host: sourceBookmark.id.uuidString, path: "/docs/report.bin")
            let destination = FileURI.remote(scheme: scheme, host: destinationBookmark.id.uuidString, path: "/docs/report.bin")
            #expect(!source.isSameRemoteConnection(as: destination))

            let error = await expectVFSError { try await harness.provider.move(from: source, to: destination) }
            guard case .unsupportedOperation(let message)? = error else {
                Issue.record("Expected unsupportedOperation for \(scheme), got \(String(describing: error))")
                continue
            }
            if scheme == .sftp {
                // R4-06: SFTP destructive moves are rejected with the dedicated protocol message.
                #expect(message.contains("SFTP 协议不支持原子独占提交"))
            } else {
                #expect(message.contains("不同远程连接"))
            }
            // The rejection happens before any request / mount / sftp command: source is untouched.
            #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty)
        }
    }

    @Test("Item 5: WebDAV same-connection move sends MOVE to source path with destination mapped on the source bookmark")
    func item5_webdavSameConnectionMoveUsesSourceBookmarkDestination() async throws {
        let bookmark = webdavBookmark(host: "webdav.mock")
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            secret: "s3cr3t",
            handler: { _ in RemoteMockResponse(statusCode: 201) }
        )
        defer { harness.cleanup() }

        let source = webdavURI(bookmark, "/docs/a.txt")
        let destination = webdavURI(bookmark, "/archive/a.txt")
        #expect(source.isSameRemoteConnection(as: destination))
        try await harness.provider.move(from: source, to: destination)

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.method == "MOVE")
        #expect(request.path == "/docs/a.txt")
        #expect(request.header("Destination") == "http://webdav.mock/archive/a.txt")
        #expect(request.header("Overwrite") == "T")
        let expectedAuth = "Basic " + Data("alice:s3cr3t".utf8).base64EncodedString()
        #expect(request.header("Authorization") == expectedAuth)
    }

    @Test("Item 5: S3 folder move copies every object under the old prefix to the new prefix and deletes only prefix objects")
    func item5_s3FolderMoveCopiesPrefixAndDeletesOnlyPrefixObjects() async throws {
        let bookmark = s3Bookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                switch request.httpMethod ?? "" {
                case "HEAD":
                    let path = remoteRequestPath(request)
                    let etag: String
                    switch path {
                    case "/foo/bar.txt": etag = "src-bar"
                    case "/foo/sub/deep.txt": etag = "src-deep"
                    default: return RemoteMockResponse(statusCode: 404)
                    }
                    return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"\(etag)\""])
                case "GET":
                    if remoteQueryValue(request, "list-type") == "2",
                       remoteQueryValue(request, "prefix") == "foo/",
                       remoteQueryValue(request, "delimiter") == nil {
                        return RemoteMockResponse(xml: s3ListXML(objects: [("foo/bar.txt", 5), ("foo/sub/deep.txt", 3)]))
                    }
                    return RemoteMockResponse(statusCode: 400)
                case "PUT":
                    if remoteHeader(request, "x-amz-copy-source") != nil {
                        // Destination ETags intentionally differ from source ETags (R6-02).
                        return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"dst-move\"</ETag></CopyObjectResult>")
                    }
                    return RemoteMockResponse(statusCode: 400)
                case "DELETE":
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        let source = s3URI(bookmark, "/foo/")
        let destination = s3URI(bookmark, "/bar/")
        #expect(source.rawValue.hasSuffix("/foo/"))
        #expect(destination.rawValue.hasSuffix("/bar/"))
        try await harness.provider.move(from: source, to: destination)

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let headRequests = requests.filter { $0.method == "HEAD" }
        let listRequests = requests.filter { $0.method == "GET" }
        let copyRequests = requests.filter { $0.method == "PUT" }
        let deleteRequests = requests.filter { $0.method == "DELETE" }

        // The list response omitted ETags, so each source object's strong ETag is fetched with HEAD
        // before copying (R6-02), never inferred from CopyObject's destination ETag.
        #expect(Set(headRequests.map(\.path)) == ["/foo/bar.txt", "/foo/sub/deep.txt"])
        #expect(listRequests.count == 1)
        let listRequest = try #require(listRequests.first)
        #expect(listRequest.path == "/")
        #expect(listRequest.queryValue("list-type") == "2")
        #expect(listRequest.queryValue("prefix") == "foo/")
        #expect(listRequest.queryValue("delimiter") == nil)

        #expect(copyRequests.count == 2)
        let copies = Dictionary(uniqueKeysWithValues: copyRequests.map { ($0.path, $0.header("x-amz-copy-source") ?? "") })
        #expect(copies["/bar/bar.txt"] == "/bucket/foo/bar.txt")
        #expect(copies["/bar/sub/deep.txt"] == "/bucket/foo/sub/deep.txt")
        let copyHeaders = Dictionary(uniqueKeysWithValues: copyRequests.map { ($0.path, $0.header("x-amz-copy-source-if-match") ?? "") })
        #expect(copyHeaders["/bar/bar.txt"] == "\"src-bar\"")
        #expect(copyHeaders["/bar/sub/deep.txt"] == "\"src-deep\"")
        #expect(copyRequests.allSatisfy { remoteAuthorizationSignedHeaders($0).contains("x-amz-copy-source-if-match") })

        let deletedPaths = Set(deleteRequests.map(\.path))
        // The listing contained only the two objects (no foo/ marker object), so no unconditional
        // DELETE is sent for an unlisted marker (R5-02); both deletes carry the independent SOURCE
        // ETag (not the destination ETag "dst-move") — R6-02.
        #expect(deletedPaths == ["/foo/bar.txt", "/foo/sub/deep.txt"])
        // The plain object `foo` must never be touched; every delete lives under the `foo/` prefix.
        #expect(!deletedPaths.contains("/foo"))
        #expect(deleteRequests.allSatisfy { $0.path.hasPrefix("/foo/") })
        let deleteHeaders = Dictionary(uniqueKeysWithValues: deleteRequests.map { ($0.path, $0.header("If-Match") ?? "") })
        #expect(deleteHeaders["/foo/bar.txt"] == "\"src-bar\"")
        #expect(deleteHeaders["/foo/sub/deep.txt"] == "\"src-deep\"")
        #expect(deleteRequests.allSatisfy { remoteAuthorizationSignedHeaders($0).contains("if-match") })
    }

    // MARK: - Item 6: S3 object `foo` vs folder prefix `foo/`

    @Test("Item 6: root listing keeps object `foo` and prefix `foo/` distinct and metadata matches the exact URI")
    func item6_s3ObjectAndPrefixAreDistinctInListingAndMetadata() async throws {
        let bookmark = s3Bookmark()
        let host = bookmark.id.uuidString
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                guard request.httpMethod == "GET", remoteQueryValue(request, "list-type") == "2" else {
                    return RemoteMockResponse(statusCode: 400)
                }
                let prefix = remoteQueryValue(request, "prefix") ?? ""
                if prefix.isEmpty, remoteQueryValue(request, "delimiter") == "/" {
                    return RemoteMockResponse(xml: s3ListXML(objects: [("foo", 5)], commonPrefixes: ["foo/"]))
                }
                if prefix == "foo/", remoteQueryValue(request, "delimiter") == "/" {
                    return RemoteMockResponse(xml: s3ListXML(objects: [("foo/", 0), ("foo/bar.txt", 5)]))
                }
                return RemoteMockResponse(statusCode: 404)
            }
        )
        defer { harness.cleanup() }

        let rootItems = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/"))
        #expect(rootItems.count == 2)
        let objectItem = try #require(rootItems.first(where: { $0.uri.rawValue == "s3://\(host)/foo" }))
        let folderItem = try #require(rootItems.first(where: { $0.uri.rawValue == "s3://\(host)/foo/" }))

        #expect(objectItem.name == "foo")
        #expect(objectItem.kind == .regularFile)
        #expect(objectItem.size == 5)
        #expect(!objectItem.isDirectory)
        #expect(folderItem.name == "foo")
        #expect(folderItem.kind == .folder)
        #expect(folderItem.isDirectory)
        // Same display name, different URI identity.
        #expect(objectItem.uri.rawValue == "s3://\(host)/foo")
        #expect(folderItem.uri.rawValue == "s3://\(host)/foo/")
        #expect(objectItem.uri != folderItem.uri)
        #expect(objectItem.uri.path == "/foo")
        #expect(folderItem.uri.path == "/foo/")

        // `foo/bar.txt` only appears one level down, under the `foo/` prefix.
        let folderChildren = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/foo/"))
        #expect(folderChildren.count == 1)
        let bar = try #require(folderChildren.first)
        #expect(bar.name == "bar.txt")
        #expect(bar.kind == .regularFile)
        #expect(bar.size == 5)
        #expect(bar.uri.rawValue == "s3://\(host)/foo/bar.txt")

        // `metadata` uses exact URI matching, never the shared lastPathComponent.
        let objectMeta = try await harness.provider.metadata(for: s3URI(bookmark, "/foo"))
        #expect(objectMeta.kind == .regularFile)
        #expect(objectMeta.uri.rawValue == "s3://\(host)/foo")
        #expect(objectMeta.size == 5)

        let folderMeta = try await harness.provider.metadata(for: s3URI(bookmark, "/foo/"))
        #expect(folderMeta.kind == .folder)
        #expect(folderMeta.uri.rawValue == "s3://\(host)/foo/")
        #expect(folderMeta.name == "foo")
    }

    @Test("Item 6: S3 createDirectory PUTs a folder marker with exactly one trailing slash")
    func item6_s3CreateFolderUsesExactlyOneTrailingSlash() async throws {
        let bookmark = s3Bookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                guard request.httpMethod == "PUT" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 201)
            }
        )
        defer { harness.cleanup() }

        try await harness.provider.createDirectory(at: s3URI(bookmark, "/foo"))
        try await harness.provider.createDirectory(at: s3URI(bookmark, "/bar/"))
        let paths = RemoteMockURLProtocol.state.recordedRequests().map(\.path)
        #expect(paths == ["/foo/", "/bar/"])
        #expect(paths.allSatisfy { !$0.contains("//") })
    }

    @Test("Item 6: S3 object rename copies the exact key and sends DELETE for the exact key only")
    func item6_s3RenameObjectCopiesAndDeletesOnlyExactKey() async throws {
        let bookmark = s3Bookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                switch request.httpMethod ?? "" {
                case "HEAD":
                    return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"etag-source\""])
                case "PUT":
                    if remoteHeader(request, "x-amz-copy-source") != nil {
                        // Destination ETag differs from the source ETag (R6-02).
                        return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"etag-target\"</ETag></CopyObjectResult>")
                    }
                    return RemoteMockResponse(statusCode: 400)
                case "DELETE":
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        try await harness.provider.move(from: s3URI(bookmark, "/foo"), to: s3URI(bookmark, "/baz"))

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 3)
        #expect(requests.map(\.method) == ["HEAD", "PUT", "DELETE"])
        let copy = requests[1]
        #expect(copy.path == "/baz")
        #expect(copy.header("x-amz-copy-source") == "/bucket/foo")
        #expect(copy.header("x-amz-copy-source-if-match") == "\"etag-source\"")
        #expect(remoteAuthorizationSignedHeaders(copy).contains("x-amz-copy-source-if-match"))
        let delete = requests[2]
        // Exact object key `foo`, never the prefix `foo/`; If-Match uses the SOURCE ETag.
        #expect(delete.path == "/foo")
        #expect(delete.path != "/foo/")
        #expect(delete.header("If-Match") == "\"etag-source\"")
        #expect(remoteAuthorizationSignedHeaders(delete).contains("if-match"))
    }

    @Test("Item 6: S3 deletePermanently on an object deletes the exact key with no listing or prefix deletion")
    func item6_s3DeleteObjectDeletesExactKeyOnly() async throws {
        let bookmark = s3Bookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 204)
            }
        )
        defer { harness.cleanup() }

        try await harness.provider.deletePermanently(itemAt: s3URI(bookmark, "/foo"))
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 1)
        let delete = try #require(requests.first)
        #expect(delete.method == "DELETE")
        #expect(delete.path == "/foo")
        #expect(delete.queryValue("list-type") == nil)
    }

    @Test("Item 6: S3 deleting folder `/foo/` removes `foo/` marker and all children but never object `foo`")
    func item6_s3DeleteFolderDeletesPrefixMarkerAndChildrenNeverObject() async throws {
        let bookmark = s3Bookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                switch request.httpMethod ?? "" {
                case "GET":
                    if remoteQueryValue(request, "list-type") == "2",
                       remoteQueryValue(request, "prefix") == "foo/",
                       remoteQueryValue(request, "delimiter") == nil {
                        return RemoteMockResponse(xml: s3ListXML(objects: [
                            ("foo/", 0),
                            ("foo/bar.txt", 5),
                            ("foo/sub/deep.txt", 3)
                        ]))
                    }
                    return RemoteMockResponse(statusCode: 400)
                case "DELETE":
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        try await harness.provider.deletePermanently(itemAt: s3URI(bookmark, "/foo/"))

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let listRequests = requests.filter { $0.method == "GET" }
        let deleteRequests = requests.filter { $0.method == "DELETE" }

        #expect(listRequests.count == 1)
        let listRequest = try #require(listRequests.first)
        #expect(listRequest.queryValue("list-type") == "2")
        #expect(listRequest.queryValue("prefix") == "foo/")
        #expect(listRequest.queryValue("delimiter") == nil)

        let deletedPaths = Set(deleteRequests.map(\.path))
        #expect(deletedPaths == ["/foo/bar.txt", "/foo/sub/deep.txt", "/foo/"])
        #expect(!deletedPaths.contains("/foo"))
        #expect(deleteRequests.allSatisfy { $0.path.hasPrefix("/foo/") })
        // Children are removed before the folder marker.
        #expect(deleteRequests.last?.path == "/foo/")
    }

    @Test("Item 6: S3 copy-source header encodes each key segment, preserves separators, and includes the bucket")
    func item6_s3CopySourceHeaderPercentEncodesSegmentsAndIncludesBucket() async throws {
        let bookmark = s3Bookmark(bucket: "bucket")
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                switch request.httpMethod ?? "" {
                case "HEAD":
                    return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"etag-source\""])
                case "PUT":
                    if remoteHeader(request, "x-amz-copy-source") != nil {
                        return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"etag-target\"</ETag></CopyObjectResult>")
                    }
                    return RemoteMockResponse(statusCode: 400)
                case "DELETE":
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        let source = s3URI(bookmark, "/a b/c d.txt")
        let destination = s3URI(bookmark, "/e f/g h.txt")
        try await harness.provider.move(from: source, to: destination)

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 3)
        let copy = requests[1]
        #expect(copy.method == "PUT")
        #expect(copy.path == "/e f/g h.txt")
        #expect(copy.header("x-amz-copy-source") == "/bucket/a%20b/c%20d.txt")
        #expect(copy.url.absoluteString.hasSuffix("/e%20f/g%20h.txt"))

        let delete = requests[2]
        #expect(delete.method == "DELETE")
        #expect(delete.path == "/a b/c d.txt")
        #expect(delete.url.absoluteString.contains("/a%20b/c%20d.txt"))
        #expect(delete.header("If-Match") == "\"etag-source\"")

        #expect(RemoteFileProvider.encodeS3KeyPath("a b/c d.txt") == "a%20b/c%20d.txt")
        #expect(RemoteFileProvider.encodeS3KeyPath("foo/") == "foo/")
        #expect(RemoteFileProvider.encodeS3KeyPath("") == "")
    }

    // MARK: - Item 18: preserve leading/trailing spaces in remote names

    @Test("Item 18: S3 list parser preserves leading/trailing spaces in object keys and folder prefixes")
    func item18_s3ListPreservesLeadingAndTrailingWhitespace() async throws {
        let bookmark = s3Bookmark()
        let host = bookmark.id.uuidString
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                guard request.httpMethod == "GET",
                      remoteQueryValue(request, "list-type") == "2",
                      remoteQueryValue(request, "delimiter") == "/",
                      (remoteQueryValue(request, "prefix") ?? "").isEmpty else {
                    return RemoteMockResponse(statusCode: 400)
                }
                return RemoteMockResponse(xml: s3ListXML(
                    objects: [("a.txt", 1), (" a.txt", 2), ("a.txt ", 3)],
                    commonPrefixes: [" dir /", " dir/"]
                ))
            }
        )
        defer { harness.cleanup() }

        // Parser-level assertions for the whitespace-sensitive directory name derivation.
        #expect(RemoteFileProvider.s3DirectoryName(from: " dir /") == " dir ")
        #expect(RemoteFileProvider.s3DirectoryName(from: " dir/") == " dir")
        #expect(RemoteFileProvider.s3DirectoryName(from: "docs/") == "docs")
        #expect(RemoteFileProvider.s3DirectoryName(from: " dir/ ") == " dir")

        let items = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/"))
        #expect(items.count == 5)
        let byName = Dictionary(grouping: items, by: \.name)
        #expect(Set(byName.keys) == ["a.txt", " a.txt", "a.txt ", " dir ", " dir"])

        let plain = try #require(byName["a.txt"]?.first)
        #expect(plain.kind == .regularFile)
        #expect(plain.size == 1)
        #expect(plain.uri.path == "/a.txt")

        let leadingSpaceFile = try #require(byName[" a.txt"]?.first)
        #expect(leadingSpaceFile.kind == .regularFile)
        #expect(leadingSpaceFile.size == 2)
        #expect(leadingSpaceFile.uri.path == "/ a.txt")
        #expect(leadingSpaceFile.uri.rawValue == "s3://\(host)/%20a.txt")

        let trailingSpaceFile = try #require(byName["a.txt "]?.first)
        #expect(trailingSpaceFile.kind == .regularFile)
        #expect(trailingSpaceFile.size == 3)
        #expect(trailingSpaceFile.uri.path == "/a.txt ")
        #expect(trailingSpaceFile.uri.rawValue == "s3://\(host)/a.txt%20")

        let trailingSpaceFolder = try #require(byName[" dir "]?.first)
        #expect(trailingSpaceFolder.kind == .folder)
        #expect(trailingSpaceFolder.uri.path == "/ dir /")

        let leadingSpaceFolder = try #require(byName[" dir"]?.first)
        #expect(leadingSpaceFolder.kind == .folder)
        #expect(leadingSpaceFolder.uri.path == "/ dir/")

        // Exact metadata lookups keep the whitespace names intact.
        let metaLeading = try await harness.provider.metadata(for: leadingSpaceFile.uri)
        #expect(metaLeading.name == " a.txt")
        #expect(metaLeading.size == 2)
        let metaTrailing = try await harness.provider.metadata(for: trailingSpaceFile.uri)
        #expect(metaTrailing.name == "a.txt ")
        #expect(metaTrailing.size == 3)
        let metaFolder = try await harness.provider.metadata(for: trailingSpaceFolder.uri)
        #expect(metaFolder.kind == .folder)
        #expect(metaFolder.name == " dir ")
    }

    @Test("Item 18: SFTP long-listing preserves whitespace names, captures symlink targets and supplies fileIdentity")
    func item18_sftpUnixLongListingPreservesWhitespaceAndCapturesSymlinkTarget() {
        let output = [
            "-rw-r--r--    1 alice staff       12 Jan  2 12:34 a.txt",
            "-rw-r--r--    1 alice staff       13 Jan  2 12:34  a.txt",
            "-rw-r--r--    1 alice staff       14 Jan  2 12:34 a.txt ",
            "drwxr-xr-x    2 alice staff       64 Jan  2 12:34  dir ",
            "lrwxrwxrwx    1 alice staff        5 Jan  2 12:34 link -> target",
            "lrwxrwxrwx    1 alice staff        9 Jan 12  2023  my link  -> /tmp/x",
            "lrwxrwxrwx    1 alice staff       22 Jan  2 12:34 spaced -> target with space ",
            "total 7",
            "drwxr-xr-x    2 alice staff       64 Jan  2 12:34 .",
            "drwxr-xr-x    2 alice staff       64 Jan  2 12:34 .."
        ].joined(separator: "\n")

        let parent = FileURI.remote(scheme: .sftp, host: "srv", path: "/tmp")
        let items = RemoteFileProvider.parseUnixLongListing(output, parentURI: parent)
        #expect(items.count == 7)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        #expect(Set(byName.keys) == ["a.txt", " a.txt", "a.txt ", " dir ", "link", " my link ", "spaced"])

        let plain = byName["a.txt"]
        #expect(plain?.kind == .regularFile)
        #expect(plain?.size == 12)
        #expect(plain?.uri.path == "/tmp/a.txt")
        // R2-03: identity is always non-nil and derives from the raw date/time tokens + size.
        #expect(plain?.fileIdentity == "sftp:Jan 2 12:34:12")
        // R3-06/R3-13: SFTP mtime+size identities are weak; the mode column supplies permissions.
        #expect(plain?.fileIdentityStrength == .weak)
        #expect(plain?.posixPermissions == 0o644)
        #expect(plain?.isExecutable == false)

        let leading = byName[" a.txt"]
        #expect(leading?.kind == .regularFile)
        #expect(leading?.size == 13)
        #expect(leading?.uri.path == "/tmp/ a.txt")
        #expect(leading?.fileIdentity == "sftp:Jan 2 12:34:13")

        let trailing = byName["a.txt "]
        #expect(trailing?.kind == .regularFile)
        #expect(trailing?.size == 14)
        #expect(trailing?.uri.path == "/tmp/a.txt ")
        #expect(trailing?.fileIdentity == "sftp:Jan 2 12:34:14")

        let folder = byName[" dir "]
        #expect(folder?.kind == .folder)
        #expect(folder?.isDirectory == true)
        #expect(folder?.size == nil)
        #expect(folder?.uri.path == "/tmp/ dir ")
        #expect(folder?.fileIdentity == "sftp:Jan 2 12:34:64")
        #expect(folder?.symlinkTarget == nil)
        #expect(folder?.posixPermissions == 0o755)

        let link = byName["link"]
        #expect(link?.isSymlink == true)
        #expect(link?.kind == .symlink)
        #expect(link?.uri.path == "/tmp/link")
        // R2-13: symlink target is captured from the right side of the last " -> ".
        #expect(link?.symlinkTarget == "target")
        #expect(link?.fileIdentity == "sftp:Jan 2 12:34:5")
        #expect(link?.posixPermissions == 0o777)

        // `" my link "` -> " -> /tmp/x" is split from the right; spaces in the name are preserved.
        let spacedLink = byName[" my link "]
        #expect(spacedLink?.isSymlink == true)
        #expect(spacedLink?.kind == .symlink)
        #expect(spacedLink?.uri.path == "/tmp/ my link ")
        #expect(spacedLink?.symlinkTarget == "/tmp/x")
        #expect(spacedLink?.fileIdentity == "sftp:Jan 12 2023:9")

        // The symlink target is captured verbatim (no whitespace trimming on the right side).
        let targetWithSpace = byName["spaced"]
        #expect(targetWithSpace?.name == "spaced")
        #expect(targetWithSpace?.symlinkTarget == "target with space ")
        #expect(targetWithSpace?.fileIdentity == "sftp:Jan 2 12:34:22")

        // Changing mtime or size changes the identity, so undo can detect external replacement.
        let changedOutput = [
            "-rw-r--r--    1 alice staff       12 Jan  2 12:35 a.txt",
            "-rw-r--r--    1 alice staff       13 Jan  2 12:34 a.txt",
            "-rw-r--r--    1 alice staff       12 Jan  3 12:34 a.txt"
        ].joined(separator: "\n")
        let changedItems = RemoteFileProvider.parseUnixLongListing(changedOutput, parentURI: parent)
        let changedIdentities = changedItems.map(\.fileIdentity)
        #expect(changedIdentities.allSatisfy { $0 != nil })
        #expect(changedIdentities[0] != plain?.fileIdentity, "mtime change must change identity")
        #expect(changedIdentities[1] != plain?.fileIdentity, "size change must change identity")
        #expect(changedIdentities[2] != plain?.fileIdentity)
        #expect(Set(changedIdentities.compactMap { $0 }).count == 3)

        // `.` / `..` and the `total` line are ignored.
        #expect(byName["."] == nil)
        #expect(byName[".."] == nil)
    }

    // MARK: - Item 7: existence probes must not treat query errors as "not found"

    @Test("Item 7: WebDAV probeItem returns nil only for genuine absence; 500/401/timeout throw")
    func item7_webdavProbeItemThreeStateAndQueryErrorPropagation() async throws {
        let bookmark = webdavBookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { _ in RemoteMockResponse(statusCode: 207, xml: webdavPropfindSelfOnly("/docs/")) }
        )
        defer { harness.cleanup() }

        let target = webdavURI(bookmark, "/docs/missing.txt")

        // 207 multistatus with only the parent entry: target genuinely absent -> nil.
        let absent207 = try await harness.provider.probeItem(at: target)
        #expect(absent207 == nil)

        // 200 with valid XML lacking the target: still genuine absence -> nil.
        RemoteMockURLProtocol.state.begin { _ in
            RemoteMockResponse(statusCode: 200, xml: webdavPropfindSelfOnly("/docs/"))
        }
        let absent200 = try await harness.provider.probeItem(at: target)
        #expect(absent200 == nil)

        // HTTP 500 must throw remoteError, not nil.
        RemoteMockURLProtocol.state.begin { _ in RemoteMockResponse(statusCode: 500) }
        let error500 = await expectVFSError { _ = try await harness.provider.probeItem(at: target) }
        let message500 = expectRemoteError(error500)
        #expect(message500?.contains("HTTP 500") == true)
        #expect(message500?.contains("HTTP 500") == true)

        // HTTP 401 must throw authenticationRequired, not nil.
        RemoteMockURLProtocol.state.begin { _ in RemoteMockResponse(statusCode: 401) }
        let error401 = await expectVFSError { _ = try await harness.provider.probeItem(at: target) }
        if let error401, case .authenticationRequired = error401 {
            // expected
        } else {
            Issue.record("Expected authenticationRequired for HTTP 401, got \(String(describing: error401))")
        }

        // Transport failure (timeout) must throw remoteError, not nil.
        RemoteMockURLProtocol.state.begin { _ in throw URLError(.timedOut) }
        let errorTimeout = await expectVFSError { _ = try await harness.provider.probeItem(at: target) }
        let messageTimeout = expectRemoteError(errorTimeout)
        #expect(messageTimeout?.contains("网络请求失败") == true)
    }

    @Test("Item 7: WebDAV 404 maps to VFSError.notFound for the listed URI while parent-absent probes stay nil")
    func item7_webdavMissingDirectory404SurfacesAsNotFound() async throws {
        let bookmark = webdavBookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                if request.httpMethod == "PROPFIND", remoteRequestPath(request) == "/missing-dir/" {
                    return RemoteMockResponse(statusCode: 404)
                }
                return RemoteMockResponse(statusCode: 400)
            }
        )
        defer { harness.cleanup() }

        let missingDirectory = webdavURI(bookmark, "/missing-dir")
        let listError = await expectVFSError { _ = try await collectRemoteItems(harness.provider, missingDirectory) }
        guard let listError, case .notFound(let notFoundURI) = listError else {
            Issue.record("Expected notFound for a 404 PROPFIND, got \(String(describing: listError))")
            return
        }
        #expect(notFoundURI == missingDirectory)

        // If the parent itself is 404, the target cannot exist: probeItem returns nil (no false
        // "exists", and no false error).
        let childTarget = webdavURI(bookmark, "/missing-dir/file.txt")
        let probedChild = try await harness.provider.probeItem(at: childTarget)
        #expect(probedChild == nil)
        // `metadata` reports notFound for the requested target (not its missing parent).
        let childMetadataError = await expectVFSError { _ = try await harness.provider.metadata(for: childTarget) }
        guard let childMetadataError, case .notFound(let childMetadataURI) = childMetadataError else {
            Issue.record("Expected notFound for metadata of a child under a 404 parent, got \(String(describing: childMetadataError))")
            return
        }
        #expect(childMetadataURI == childTarget)

        // A 404 GET surfaces as notFound for the exact downloaded URI and leaves no temp file.
        RemoteMockURLProtocol.state.begin { request in
            if request.httpMethod == "GET" { return RemoteMockResponse(statusCode: 404) }
            return RemoteMockResponse(statusCode: 400)
        }
        let downloadTarget = webdavURI(bookmark, "/docs/secret.txt")
        let downloadError = await expectVFSError { _ = try await harness.provider.openReadStream(at: downloadTarget) }
        guard let downloadError, case .notFound(let downloadURI) = downloadError else {
            Issue.record("Expected notFound for a 404 GET, got \(String(describing: downloadError))")
            return
        }
        #expect(downloadURI.path == "/docs/secret.txt")
        #expect(remoteRegularFiles(under: remoteTempDirectory(for: bookmark)).isEmpty)

        // A 404 DELETE also surfaces as notFound for that exact URI.
        RemoteMockURLProtocol.state.begin { request in
            if request.httpMethod == "DELETE" { return RemoteMockResponse(statusCode: 404) }
            return RemoteMockResponse(statusCode: 400)
        }
        let deleteTarget = webdavURI(bookmark, "/docs/gone.txt")
        let deleteError = await expectVFSError { try await harness.provider.deletePermanently(itemAt: deleteTarget) }
        guard let deleteError, case .notFound(let deleteURI) = deleteError else {
            Issue.record("Expected notFound for a 404 DELETE, got \(String(describing: deleteError))")
            return
        }
        #expect(deleteURI == deleteTarget)
    }

    @Test("Item 7: S3 probeItem rethrows 500/auth/XML errors and returns nil only for genuine 404 absence")
    func item7_s3ProbeItemThreeStateAndQueryErrorPropagation() async throws {
        let bookmark = s3Bookmark()
        let target = s3URI(bookmark, "/docs/missing.txt")
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { _ in RemoteMockResponse(statusCode: 500) }
        )
        defer { harness.cleanup() }

        // 500 -> remoteError.
        let error500 = await expectVFSError { _ = try await harness.provider.probeItem(at: target) }
        _ = expectRemoteError(error500)

        // 401 -> authenticationRequired.
        RemoteMockURLProtocol.state.begin { _ in RemoteMockResponse(statusCode: 401) }
        let error401 = await expectVFSError { _ = try await harness.provider.probeItem(at: target) }
        if let error401, case .authenticationRequired = error401 {
            // expected
        } else {
            Issue.record("Expected authenticationRequired for HTTP 401, got \(String(describing: error401))")
        }

        // 404 on the parent listing -> target cannot exist -> nil.
        RemoteMockURLProtocol.state.begin { _ in RemoteMockResponse(statusCode: 404) }
        let absent = try await harness.provider.probeItem(at: target)
        #expect(absent == nil)
        let absentMetadataError = await expectVFSError { _ = try await harness.provider.metadata(for: target) }
        guard let absentMetadataError, case .notFound(let absentURI) = absentMetadataError else {
            Issue.record("Expected notFound for metadata under a 404 parent, got \(String(describing: absentMetadataError))")
            return
        }
        #expect(absentURI == target)

        // Malformed/truncated 200 list XML -> remoteError, never nil.
        RemoteMockURLProtocol.state.begin { _ in
            RemoteMockResponse(statusCode: 200, xml: "<ListBucketResult><Contents><Key>a.txt")
        }
        let errorXML = await expectVFSError { _ = try await harness.provider.probeItem(at: target) }
        _ = expectRemoteError(errorXML)

        // Transport timeout -> remoteError, never nil.
        RemoteMockURLProtocol.state.begin { _ in throw URLError(.timedOut) }
        let errorTimeout = await expectVFSError { _ = try await harness.provider.probeItem(at: target) }
        let timeoutMessage = expectRemoteError(errorTimeout)
        #expect(timeoutMessage?.contains("网络请求失败") == true)
    }

    // MARK: - Item 15: S3 ListObjectsV2 pagination

    @Test("Item 15: S3 pagination walks all three pages with correct continuation tokens and returns every item")
    func item15_s3PaginationAccumulatesAllPagesAndTokens() async throws {
        let bookmark = s3Bookmark()
        let host = bookmark.id.uuidString
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                let token = remoteQueryValue(request, "continuation-token")
                switch token {
                case nil:
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("a.txt", 1)],
                        commonPrefixes: ["docs/"],
                        isTruncated: true,
                        nextContinuationToken: "tok/1+="
                    ))
                case "tok/1+=":
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("b.txt", 2)],
                        commonPrefixes: ["pics/"],
                        isTruncated: true,
                        nextContinuationToken: "tok2"
                    ))
                case "tok2":
                    return RemoteMockResponse(xml: s3ListXML(objects: [("c.txt", 3)]))
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        let items = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/"))
        #expect(items.count == 5)
        let byURI = Dictionary(uniqueKeysWithValues: items.map { ($0.uri.rawValue, $0) })

        let a = try #require(byURI["s3://\(host)/a.txt"])
        #expect(a.size == 1)
        #expect(a.kind == .regularFile)
        let b = try #require(byURI["s3://\(host)/b.txt"])
        #expect(b.size == 2)
        let c = try #require(byURI["s3://\(host)/c.txt"])
        #expect(c.size == 3)
        let docs = try #require(byURI["s3://\(host)/docs/"])
        #expect(docs.kind == .folder)
        #expect(docs.name == "docs")
        let pics = try #require(byURI["s3://\(host)/pics/"])
        #expect(pics.kind == .folder)
        #expect(pics.name == "pics")

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 3)
        #expect(requests.allSatisfy { $0.method == "GET" })
        #expect(requests.allSatisfy { $0.path == "/" })
        #expect(requests.allSatisfy { $0.queryValue("list-type") == "2" })
        #expect(requests.allSatisfy { $0.queryValue("delimiter") == "/" })
        #expect(requests.allSatisfy { $0.queryValue("prefix") == nil })
        #expect(requests[0].queryValue("continuation-token") == nil)
        #expect(requests[1].queryValue("continuation-token") == "tok/1+=")
        #expect(requests[2].queryValue("continuation-token") == "tok2")
        // Continuation tokens are RFC 3986 percent-encoded on the wire.
        #expect(requests[1].url.absoluteString.contains("continuation-token=tok%2F1%2B%3D"))
    }

    @Test("Item 15: S3 metadata finds a target that only appears on a later pagination page")
    func item15_s3MetadataFindsTargetOnLaterPage() async throws {
        let bookmark = s3Bookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                let token = remoteQueryValue(request, "continuation-token")
                switch token {
                case nil:
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("a.txt", 1)],
                        commonPrefixes: ["docs/"],
                        isTruncated: true,
                        nextContinuationToken: "p2"
                    ))
                case "p2":
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("b.txt", 2)],
                        commonPrefixes: ["pics/"],
                        isTruncated: true,
                        nextContinuationToken: "p3"
                    ))
                case "p3":
                    return RemoteMockResponse(xml: s3ListXML(objects: [("c.txt", 3)]))
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        // Target object lives on page 2 (metadata must page through 3 requests).
        let bMeta = try await harness.provider.metadata(for: s3URI(bookmark, "/b.txt"))
        #expect(bMeta.name == "b.txt")
        #expect(bMeta.size == 2)
        #expect(bMeta.kind == .regularFile)
        #expect(bMeta.uri.rawValue == "s3://\(bookmark.id.uuidString)/b.txt")
        #expect(RemoteMockURLProtocol.state.recordedRequests().count == 3)

        // Target folder (CommonPrefixes) lives on page 2 as well.
        let picsMeta = try await harness.provider.metadata(for: s3URI(bookmark, "/pics/"))
        #expect(picsMeta.name == "pics")
        #expect(picsMeta.kind == .folder)
        #expect(picsMeta.uri.rawValue == "s3://\(bookmark.id.uuidString)/pics/")
        #expect(RemoteMockURLProtocol.state.recordedRequests().count == 6)

        // Target object living on the final page is also found.
        let cMeta = try await harness.provider.metadata(for: s3URI(bookmark, "/c.txt"))
        #expect(cMeta.name == "c.txt")
        #expect(cMeta.size == 3)
        #expect(RemoteMockURLProtocol.state.recordedRequests().count == 9)
    }

    @Test("Item 15: a repeated continuation token aborts pagination with remoteError instead of looping")
    func item15_s3PaginationRejectsRepeatedContinuationToken() async throws {
        let bookmark = s3Bookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                let token = remoteQueryValue(request, "continuation-token")
                if token == nil || token == "dup" {
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("a.txt", 1)],
                        isTruncated: true,
                        nextContinuationToken: "dup"
                    ))
                }
                return RemoteMockResponse(statusCode: 400)
            }
        )
        defer { harness.cleanup() }

        let error = await expectVFSError { _ = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/")) }
        let message = expectRemoteError(error)
        #expect(message?.contains("分页令牌重复") == true)
        // Page 1 (no token) + page 2 (token "dup") -> throws before a third request.
        #expect(RemoteMockURLProtocol.state.recordedRequests().count == 2)
    }

    @Test("Item 15: malformed S3 list XML throws remoteError through both the parser and the provider")
    func item15_s3MalformedListXMLThrowsRemoteError() async throws {
        let bookmark = s3Bookmark()
        let truncated = "<ListBucketResult><Contents><Key>a.txt</Key>"
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { _ in RemoteMockResponse(statusCode: 200, xml: truncated) }
        )
        defer { harness.cleanup() }

        let providerError = await expectVFSError { _ = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/")) }
        _ = expectRemoteError(providerError)

        let parserError = await expectVFSError {
            _ = try S3ListResponseParser.parse(data: Data(truncated.utf8))
        }
        _ = expectRemoteError(parserError)
    }

    @Test("Item 15: cancelling during a delayed pagination page terminates without reporting complete success")
    func item15_s3PaginationCancellationTerminates() async throws {
        let bookmark = s3Bookmark()
        let (arrivalStream, arrivalContinuation) = AsyncStream<Void>.makeStream()
        let (cancelledStream, cancelledContinuation) = AsyncStream<Void>.makeStream()
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                let token = remoteQueryValue(request, "continuation-token")
                if token == nil {
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("a.txt", 1)],
                        isTruncated: true,
                        nextContinuationToken: "t1"
                    ))
                }
                // Signal the test that page 2 is in flight, then stall.
                arrivalContinuation.yield(())
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    cancelledContinuation.yield(())
                    cancelledContinuation.finish()
                    throw error
                }
                cancelledContinuation.finish()
                return RemoteMockResponse(xml: s3ListXML(objects: [("b.txt", 2)]))
            }
        )
        defer { harness.cleanup() }

        let root = s3URI(bookmark, "/")
        let provider = harness.provider
        let clock = ContinuousClock()
        let started = clock.now
        let task = Task { try await collectRemoteItems(provider, root) }

        var iterator = arrivalStream.makeAsyncIterator()
        let arrived: Void? = await iterator.next()
        #expect(arrived != nil, "page 2 request should have reached the mock transport")
        task.cancel()

        let result = await task.result
        #expect(task.isCancelled)
        switch result {
        case .success(let items):
            // `AsyncThrowingStream` ends iteration when its consumer task is cancelled; what must
            // never happen is a complete paginated result containing the delayed page's item.
            #expect(
                !items.contains { $0.name == "b.txt" },
                "cancelled pagination must not return the delayed page's items"
            )
        case .failure(let error):
            #expect(error is CancellationError, "Expected CancellationError, got \(type(of: error)): \(error)")
        }

        // The in-flight page request must observe cancellation promptly (not after the 5s stall).
        var cancelledIterator = cancelledStream.makeAsyncIterator()
        let cancellationObserved: Void? = await cancelledIterator.next()
        #expect(cancellationObserved != nil, "the delayed page handler should observe cancellation")
        let elapsed = clock.now - started
        #expect(elapsed < .seconds(2), "cancellation should interrupt the 5s delayed page promptly, took \(elapsed)")
    }

    // MARK: - Item 16: XML parse failures & WebDAV 207 partial failures

    @Test("Item 16: truncated WebDAV PROPFIND XML throws remoteError")
    func item16_truncatedWebDAVPropfindThrowsRemoteError() async throws {
        let bookmark = webdavBookmark()
        let truncated = "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/docs/a.txt</D:href>"
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { _ in RemoteMockResponse(statusCode: 207, xml: truncated) }
        )
        defer { harness.cleanup() }

        let providerError = await expectVFSError { _ = try await collectRemoteItems(harness.provider, webdavURI(bookmark, "/docs")) }
        _ = expectRemoteError(providerError)

        let parent = webdavURI(bookmark, "/docs")
        let parserError = await expectVFSError {
            _ = try WebDAVResponseParser.parse(data: Data(truncated.utf8), parentURI: parent)
        }
        _ = expectRemoteError(parserError)
    }

    @Test("Item 16: truncated S3 LIST XML throws remoteError")
    func item16_truncatedS3ListThrowsRemoteError() async throws {
        let bookmark = s3Bookmark()
        let truncated = "<ListBucketResult><Contents><Key>a.txt</Key><Size>1</Size>"
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { _ in RemoteMockResponse(statusCode: 200, xml: truncated) }
        )
        defer { harness.cleanup() }

        let providerError = await expectVFSError { _ = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/")) }
        _ = expectRemoteError(providerError)

        let parserError = await expectVFSError {
            _ = try S3ListResponseParser.parse(data: Data(truncated.utf8))
        }
        _ = expectRemoteError(parserError)
    }

    @Test("Item 16: WebDAV 207 with all-2xx top-level statuses succeeds for DELETE, MOVE and PUT")
    func item16_webdavMultiStatusAllSuccessSucceedsForDeleteMoveAndPut() async throws {
        let bookmark = webdavBookmark()
        let allOK = webdavMultistatus("""
        <D:response><D:href>/docs/a.txt</D:href><D:status>HTTP/1.1 200 OK</D:status></D:response>
        <D:response><D:href>/docs/b.txt</D:href><D:status>HTTP/1.1 204 No Content</D:status></D:response>
        """)
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                switch request.httpMethod ?? "" {
                case "DELETE", "MOVE", "PUT":
                    return RemoteMockResponse(statusCode: 207, xml: allOK)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        try await harness.provider.move(from: webdavURI(bookmark, "/docs/a.txt"), to: webdavURI(bookmark, "/docs/b.txt"))

        let writer = try await harness.provider.openWriteStream(
            at: webdavURI(bookmark, "/docs/upload.bin"),
            expectedSize: 4
        )
        try await writer.write(Data("test".utf8))
        try await writer.close()

        let methods = RemoteMockURLProtocol.state.recordedRequests().map(\.method)
        #expect(methods == ["DELETE", "MOVE", "PUT"])
    }

    @Test("Item 16: WebDAV 207 containing a non-2xx top-level status throws remoteError with failing href and HTTP status")
    func item16_webdavMultiStatusFailuresThrowWithPathAndStatus() async throws {
        let bookmark = webdavBookmark()
        let failureBody = webdavMultistatus("""
        <D:response><D:href>/docs/ok.txt</D:href><D:status>HTTP/1.1 200 OK</D:status></D:response>
        <D:response><D:href>/docs/locked.txt</D:href><D:status>HTTP/1.1 423 Locked</D:status></D:response>
        <D:response><D:href>/docs/secret.txt</D:href><D:status>HTTP/1.1 403 Forbidden</D:status></D:response>
        <D:response><D:href>/docs/boom.txt</D:href><D:status>HTTP/1.1 500 Internal Server Error</D:status></D:response>
        """)
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                switch request.httpMethod ?? "" {
                case "DELETE", "MOVE", "PUT":
                    return RemoteMockResponse(statusCode: 207, xml: failureBody)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        // DELETE with partial failures.
        let deleteError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        let deleteMessage = expectRemoteError(deleteError)
        #expect(deleteMessage?.contains("/docs/locked.txt") == true)
        #expect(deleteMessage?.contains("423") == true)
        #expect(deleteMessage?.contains("/docs/secret.txt") == true)
        #expect(deleteMessage?.contains("403") == true)
        #expect(deleteMessage?.contains("/docs/boom.txt") == true)
        #expect(deleteMessage?.contains("500") == true)
        #expect(deleteMessage?.contains("/docs/ok.txt") == false)

        // MOVE with partial failures.
        let moveError = await expectVFSError {
            try await harness.provider.move(
                from: webdavURI(bookmark, "/docs/a.txt"),
                to: webdavURI(bookmark, "/docs/b.txt")
            )
        }
        let moveMessage = expectRemoteError(moveError)
        #expect(moveMessage?.contains("/docs/locked.txt") == true)
        #expect(moveMessage?.contains("423") == true)

        // PUT (write) with partial failures.
        let putError = await expectVFSError {
            let writer = try await harness.provider.openWriteStream(
                at: webdavURI(bookmark, "/docs/upload.bin"),
                expectedSize: 4
            )
            try await writer.write(Data("test".utf8))
            try await writer.close()
        }
        let putMessage = expectRemoteError(putError)
        #expect(putMessage?.contains("/docs/secret.txt") == true)
        #expect(putMessage?.contains("403") == true)
    }

    // MARK: - R2-07: strict mutation 207 semantics (nested propstat statuses are validated too)

    @Test("R2-07: mutation 207 fails when a nested propstat status is non-2xx (top-level 200 + nested 403, or propstat-only 403)")
    func r2_07_mutationMultiStatusNestedPropstatNon2xxFails() async throws {
        let bookmark = webdavBookmark()
        let mixedBody = webdavMultistatus("""
        <D:response><D:href>/docs/a.txt</D:href><D:status>HTTP/1.1 200 OK</D:status><D:propstat><D:prop><D:getcontentlength>1</D:getcontentlength></D:prop><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat></D:response>
        """)
        let propstatFailure = webdavMultistatus("""
        <D:response><D:href>/docs/b.txt</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 403 Forbidden</D:status></D:propstat></D:response>
        """)
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod ?? "" {
            case "DELETE":
                return RemoteMockResponse(statusCode: 207, xml: mixedBody)
            case "MOVE", "PUT", "MKCOL":
                return RemoteMockResponse(statusCode: 207, xml: propstatFailure)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: handler
        )
        defer { harness.cleanup() }

        // (a) DELETE: top-level 200 + nested propstat 403 must FAIL, reporting href and 403.
        let deleteError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs/a.txt"))
        }
        let deleteMessage = expectRemoteError(deleteError)
        #expect(deleteMessage?.contains("/docs/a.txt") == true)
        #expect(deleteMessage?.contains("403") == true)
        #expect(deleteMessage?.contains("WebDAV 批量操作部分失败") == true)
        #expect(RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["DELETE"])

        let entries = try WebDAVMultiStatusParser.parse(data: Data(mixedBody.utf8))
        #expect(entries == [
            WebDAVMultiStatusEntry(
                href: "/docs/a.txt",
                topLevelStatus: 200,
                propstatStatuses: [403],
                hasUnparsableStatus: false,
                hasMissingPropstatStatus: false
            )
        ])
        #expect(entries.first?.collectedStatuses == [200, 403])

        // (b) DELETE: propstat-only 403 must now FAIL (previously it was wrongly treated as success).
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(statusCode: 207, xml: propstatFailure)
        }
        let propstatDeleteError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs/b.txt"))
        }
        let propstatDeleteMessage = expectRemoteError(propstatDeleteError)
        #expect(propstatDeleteMessage?.contains("/docs/b.txt") == true)
        #expect(propstatDeleteMessage?.contains("403") == true)
        #expect(RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["DELETE"])

        let propstatEntries = try WebDAVMultiStatusParser.parse(data: Data(propstatFailure.utf8))
        #expect(propstatEntries == [
            WebDAVMultiStatusEntry(
                href: "/docs/b.txt",
                topLevelStatus: nil,
                propstatStatuses: [403],
                hasUnparsableStatus: false,
                hasMissingPropstatStatus: false
            )
        ])

        // The same strict validation applies to MOVE, PUT and MKCOL 207 responses.
        RemoteMockURLProtocol.state.begin(handler)
        let moveError = await expectVFSError {
            try await harness.provider.move(
                from: webdavURI(bookmark, "/docs/a.txt"),
                to: webdavURI(bookmark, "/docs/b.txt")
            )
        }
        #expect(expectRemoteError(moveError)?.contains("403") == true)

        let putError = await expectVFSError {
            let writer = try await harness.provider.openWriteStream(
                at: webdavURI(bookmark, "/docs/upload.bin"),
                expectedSize: 4
            )
            try await writer.write(Data("test".utf8))
            try await writer.close()
        }
        #expect(expectRemoteError(putError)?.contains("403") == true)

        let mkcolError = await expectVFSError {
            try await harness.provider.createDirectory(at: webdavURI(bookmark, "/docs/newdir"))
        }
        #expect(expectRemoteError(mkcolError)?.contains("403") == true)

        // Failed mutations never issue extra DELETE/cleanup requests for their source/target.
        #expect(RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["MOVE", "PUT", "MKCOL"])
    }

    @Test("R2-07: propstat-only all-2xx mutation 207 succeeds for DELETE, MOVE and PUT")
    func r2_07_mutationMultiStatusPropstatOnlyAll2xxSucceeds() async throws {
        let bookmark = webdavBookmark()
        let propstatOK = webdavMultistatus("""
        <D:response><D:href>/docs/a.txt</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/b.txt</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 201 Created</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/c.txt</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 204 No Content</D:status></D:propstat></D:response>
        """)
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                switch request.httpMethod ?? "" {
                case "DELETE", "MOVE", "PUT":
                    return RemoteMockResponse(statusCode: 207, xml: propstatOK)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        try await harness.provider.move(
            from: webdavURI(bookmark, "/docs/a.txt"),
            to: webdavURI(bookmark, "/docs/b.txt")
        )
        let writer = try await harness.provider.openWriteStream(
            at: webdavURI(bookmark, "/docs/upload.bin"),
            expectedSize: 4
        )
        try await writer.write(Data("test".utf8))
        try await writer.close()

        #expect(RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["DELETE", "MOVE", "PUT"])

        let entries = try WebDAVMultiStatusParser.parse(data: Data(propstatOK.utf8))
        #expect(entries.count == 3)
        #expect(entries.map(\.topLevelStatus) == [nil, nil, nil])
        #expect(entries.map(\.propstatStatuses) == [[200], [201], [204]])
        #expect(entries.allSatisfy { !$0.hasUnparsableStatus && !$0.hasMissingPropstatStatus })
        #expect(entries.map(\.collectedStatuses) == [[200], [201], [204]])
    }

    @Test("R2-07: empty or response-less mutation 207 fails")
    func r2_07_mutationMultiStatusEmptyBodyFails() async throws {
        let bookmark = webdavBookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { _ in RemoteMockResponse(statusCode: 207, body: Data()) }
        )
        defer { harness.cleanup() }

        // Truly empty 207 body -> failure.
        let emptyError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        _ = expectRemoteError(emptyError)
        let emptyParserError = await expectVFSError {
            _ = try WebDAVMultiStatusParser.parse(data: Data())
        }
        _ = expectRemoteError(emptyParserError)

        // Well-formed multistatus with zero <response> entries -> failure.
        RemoteMockURLProtocol.state.begin { _ in
            RemoteMockResponse(statusCode: 207, xml: "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\"></D:multistatus>")
        }
        let responseLessError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        let responseLessMessage = expectRemoteError(responseLessError)
        #expect(responseLessMessage?.contains("未返回任何有效响应") == true)
        #expect(try WebDAVMultiStatusParser.parse(
            data: Data("<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\"></D:multistatus>".utf8)
        ).isEmpty)

        // Whitespace-only / non-XML 207 body -> failure.
        RemoteMockURLProtocol.state.begin { _ in
            RemoteMockResponse(statusCode: 207, xml: "   \n  ")
        }
        let whitespaceError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        _ = expectRemoteError(whitespaceError)

        // None of these failures ever issued a closing/cleanup request beyond the DELETE itself.
        #expect(RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["DELETE"])
    }

    @Test("R2-07: mutation 207 with missing or unparsable status fails with href and reason")
    func r2_07_mutationMultiStatusMissingOrUnparsableStatusFails() async throws {
        let bookmark = webdavBookmark()
        let missingStatusBody = webdavMultistatus("""
        <D:response><D:href>/docs/ok.txt</D:href><D:status>HTTP/1.1 200 OK</D:status></D:response>
        <D:response><D:href>/docs/nostatus.txt</D:href><D:propstat><D:prop/></D:propstat></D:response>
        """)
        let unparsableStatusBody = webdavMultistatus("""
        <D:response><D:href>/docs/broken.txt</D:href><D:status>HTTP/1.1 ???</D:status></D:response>
        """)
        let mixedFailureBody = webdavMultistatus("""
        <D:response><D:href>/docs/ok.txt</D:href><D:status>HTTP/1.1 200 OK</D:status></D:response>
        <D:response><D:href>/docs/fail.txt</D:href><D:status>HTTP/1.1 500 Internal Server Error</D:status></D:response>
        """)
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 207, xml: missingStatusBody)
            }
        )
        defer { harness.cleanup() }

        // (e) One 200 response + a second response carrying no status at all -> FAIL.
        let missingError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        let missingMessage = expectRemoteError(missingError)
        #expect(missingMessage?.contains("/docs/nostatus.txt") == true)
        #expect(missingMessage?.contains("缺少 HTTP 状态码") == true)
        #expect(missingMessage?.contains("/docs/ok.txt") == false)

        let missingEntries = try WebDAVMultiStatusParser.parse(data: Data(missingStatusBody.utf8))
        #expect(missingEntries == [
            WebDAVMultiStatusEntry(href: "/docs/ok.txt", topLevelStatus: 200, propstatStatuses: [], hasUnparsableStatus: false, hasMissingPropstatStatus: false),
            WebDAVMultiStatusEntry(href: "/docs/nostatus.txt", topLevelStatus: nil, propstatStatuses: [], hasUnparsableStatus: false, hasMissingPropstatStatus: true)
        ])

        // (f) Unparsable status text -> FAIL with href and a clear reason.
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(statusCode: 207, xml: unparsableStatusBody)
        }
        let unparsableError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        let unparsableMessage = expectRemoteError(unparsableError)
        #expect(unparsableMessage?.contains("/docs/broken.txt") == true)
        #expect(unparsableMessage?.contains("无法解析的 HTTP 状态码") == true)

        let unparsableEntries = try WebDAVMultiStatusParser.parse(data: Data(unparsableStatusBody.utf8))
        #expect(unparsableEntries == [
            WebDAVMultiStatusEntry(href: "/docs/broken.txt", topLevelStatus: nil, propstatStatuses: [], hasUnparsableStatus: true, hasMissingPropstatStatus: false)
        ])
        #expect(unparsableEntries.first?.collectedStatuses.isEmpty == true)

        // Unparsable nested propstat status is treated the same as an unparsable top-level status.
        let unparsablePropstatBody = webdavMultistatus("""
        <D:response><D:href>/docs/propstat-broken.txt</D:href><D:status>HTTP/1.1 200 OK</D:status><D:propstat><D:prop/><D:status>HTTP/1.1 nope</D:status></D:propstat></D:response>
        """)
        let unparsablePropstatEntries = try WebDAVMultiStatusParser.parse(data: Data(unparsablePropstatBody.utf8))
        #expect(unparsablePropstatEntries == [
            WebDAVMultiStatusEntry(
                href: "/docs/propstat-broken.txt",
                topLevelStatus: 200,
                propstatStatuses: [nil],
                hasUnparsableStatus: true,
                hasMissingPropstatStatus: true
            )
        ])
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(statusCode: 207, xml: unparsablePropstatBody)
        }
        let unparsablePropstatError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        let unparsablePropstatMessage = expectRemoteError(unparsablePropstatError)
        #expect(unparsablePropstatMessage?.contains("/docs/propstat-broken.txt") == true)
        #expect(unparsablePropstatMessage?.contains("无法解析的 HTTP 状态码") == true)

        // (g) Mixed top-level 200 + 500 -> FAIL reporting only the failing href/status.
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(statusCode: 207, xml: mixedFailureBody)
        }
        let mixedError = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs"))
        }
        let mixedMessage = expectRemoteError(mixedError)
        #expect(mixedMessage?.contains("/docs/fail.txt") == true)
        #expect(mixedMessage?.contains("500") == true)
        #expect(mixedMessage?.contains("/docs/ok.txt") == false)
    }

    @Test("R2-07: failed WebDAV MOVE 207 leaves the source intact and sends no DELETE")
    func r2_07_failedMoveMultiStatusLeavesSourceIntact() async throws {
        let bookmark = webdavBookmark()
        let files = RemoteLockedBox<Set<String>>(["/docs/a.txt"])
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                let path = remoteRequestPath(request)
                switch request.httpMethod ?? "" {
                case "PROPFIND":
                    let dir = path.hasSuffix("/") ? path : path + "/"
                    var responses = "<D:response><D:href>\(dir)</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                    for file in files.withValue({ $0 }) where file.hasPrefix(dir) {
                        responses += "<D:response><D:href>\(file)</D:href><D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                    }
                    return RemoteMockResponse(
                        statusCode: 207,
                        xml: "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(responses)</D:multistatus>"
                    )
                case "MOVE":
                    // Destination is locked: the 207 reports a non-2xx propstat status and the
                    // server did not move anything.
                    return RemoteMockResponse(statusCode: 207, xml: webdavMultistatus("""
                    <D:response><D:href>/docs/b.txt</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 423 Locked</D:status></D:propstat></D:response>
                    """))
                case "DELETE":
                    files.withValue { _ = $0.remove(path) }
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { harness.cleanup() }

        let source = webdavURI(bookmark, "/docs/a.txt")
        let destination = webdavURI(bookmark, "/docs/b.txt")
        let moveError = await expectVFSError {
            try await harness.provider.move(from: source, to: destination)
        }
        let message = expectRemoteError(moveError)
        #expect(message?.contains("/docs/b.txt") == true)
        #expect(message?.contains("423") == true)

        // No DELETE side effects: the source still exists and the destination was never created.
        #expect(files.withValue { $0 } == ["/docs/a.txt"])
        #expect(RemoteMockURLProtocol.state.recordedRequests().contains(where: { $0.method == "DELETE" }) == false)
        let sourceItem = try await harness.provider.metadata(for: source)
        #expect(sourceItem.name == "a.txt")
        #expect(sourceItem.kind == .regularFile)
        let destProbe = try await harness.provider.probeItem(at: destination)
        #expect(destProbe == nil)
    }

    @Test("Item 16: truncated WebDAV 207 body on MOVE throws remoteError")
    func item16_truncatedWebDAVMoveMultiStatusThrowsRemoteError() async throws {
        let bookmark = webdavBookmark()
        let truncated = "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/docs/a.txt</D:href>"
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "MOVE" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 207, xml: truncated)
            }
        )
        defer { harness.cleanup() }

        let error = await expectVFSError {
            try await harness.provider.move(
                from: webdavURI(bookmark, "/docs/a.txt"),
                to: webdavURI(bookmark, "/docs/b.txt")
            )
        }
        _ = expectRemoteError(error)
    }

    // MARK: - Item 17: SMB share / base path double-join

    @Test("Item 17 / R2-05: smbMountedURL maps share-relative paths without stripping share-name segments")
    func item17_smbMountedURLMapsExplicitInferredAndLegacyBookmarks() throws {
        let volumes = URL(fileURLWithPath: "/Volumes")

        // Explicit share, base path already normalized by `init`. Runtime paths are share-relative
        // and a segment literally named like the share is a real subfolder (R2-05).
        let explicit = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            username: "alice",
            basePath: "/media",
            shareName: "Public"
        )
        #expect(explicit.smbShareName == "Public")
        #expect(explicit.smbRelativeBasePath == "/media")
        let explicitRoot = try #require(RemoteFileProvider.smbMountedURL(for: explicit, remotePath: "/", volumesDirectory: volumes))
        #expect(explicitRoot.path == "/Volumes/Public")
        let explicitBase = try #require(RemoteFileProvider.smbMountedURL(for: explicit, remotePath: "/media", volumesDirectory: volumes))
        #expect(explicitBase.path == "/Volumes/Public/media")
        let explicitSecondLevel = try #require(RemoteFileProvider.smbMountedURL(for: explicit, remotePath: "/media/2024/clip.mov", volumesDirectory: volumes))
        #expect(explicitSecondLevel.path == "/Volumes/Public/media/2024/clip.mov")
        // A share-named subfolder is preserved: `/Public/media/2024` -> `/Volumes/Public/Public/media/2024`.
        let explicitShareNamedSubfolder = try #require(RemoteFileProvider.smbMountedURL(for: explicit, remotePath: "/Public/media/2024", volumesDirectory: volumes))
        #expect(explicitShareNamedSubfolder.path == "/Volumes/Public/Public/media/2024")
        #expect(!explicitShareNamedSubfolder.path.contains("/Public/Public/Public"))

        // Explicit share with base path at the share root.
        let shareRootBookmark = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/",
            shareName: "Public"
        )
        let shareRoot = try #require(RemoteFileProvider.smbMountedURL(for: shareRootBookmark, remotePath: "/", volumesDirectory: volumes))
        #expect(shareRoot.path == "/Volumes/Public")
        let shareRootChild = try #require(RemoteFileProvider.smbMountedURL(for: shareRootBookmark, remotePath: "/photos/a.jpg", volumesDirectory: volumes))
        #expect(shareRootChild.path == "/Volumes/Public/photos/a.jpg")
        let shareRootPublicSubfolder = try #require(RemoteFileProvider.smbMountedURL(for: shareRootBookmark, remotePath: "/Public/report.txt", volumesDirectory: volumes))
        #expect(shareRootPublicSubfolder.path == "/Volumes/Public/Public/report.txt")
        #expect(!shareRootPublicSubfolder.path.contains("/Public/Public/Public"))

        // Inferred share (no explicit shareName): init moves `/Public/media` -> share `Public`, base `/media`.
        let inferred = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/media"
        )
        #expect(inferred.smbShareName == "Public")
        #expect(inferred.smbRelativeBasePath == "/media")
        #expect(inferred.rootURI.path == "/media")
        let inferredBase = try #require(RemoteFileProvider.smbMountedURL(for: inferred, remotePath: "/media", volumesDirectory: volumes))
        #expect(inferredBase.path == "/Volumes/Public/media")
        let inferredSecondLevel = try #require(RemoteFileProvider.smbMountedURL(for: inferred, remotePath: "/media/2024", volumesDirectory: volumes))
        #expect(inferredSecondLevel.path == "/Volumes/Public/media/2024")
        // A runtime path beginning with the share name is NOT stripped: it is a subfolder named
        // like the share under the share root.
        let inferredShareNamedSubfolder = try #require(RemoteFileProvider.smbMountedURL(for: inferred, remotePath: "/Public/media", volumesDirectory: volumes))
        #expect(inferredShareNamedSubfolder.path == "/Volumes/Public/Public/media")
        let inferredShareNamedDeep = try #require(RemoteFileProvider.smbMountedURL(for: inferred, remotePath: "/Public/media/2024", volumesDirectory: volumes))
        #expect(inferredShareNamedDeep.path == "/Volumes/Public/Public/media/2024")

        // Legacy JSON-decoded bookmark: Codable bypasses `RemoteBookmark.init`, but the computed
        // helpers still normalize `shareName`/`basePath` at use, so a legacy bookmark whose rootURI
        // is `/media` maps `/media` to `/Volumes/Public/media` (no `/Public/Public`).
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy NAS",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "alice",
          "basePath": "/Public/media",
          "useTLS": true
        }
        """
        let legacy = try JSONDecoder().decode(RemoteBookmark.self, from: Data(legacyJSON.utf8))
        #expect(legacy.basePath == "/Public/media")
        #expect(legacy.shareName == nil)
        #expect(legacy.smbShareName == "Public")
        #expect(legacy.smbRelativeBasePath == "/media")
        #expect(legacy.rootURI.path == "/media")

        let legacyRoot = try #require(RemoteFileProvider.smbMountedURL(for: legacy, remotePath: "/", volumesDirectory: volumes))
        #expect(legacyRoot.path == "/Volumes/Public")
        // The legacy bookmark's VFS root is `/media`; post-migration runtime mapping puts it at
        // `/Volumes/Public/media` without any duplicate share segment.
        let legacyMedia = try #require(RemoteFileProvider.smbMountedURL(for: legacy, remotePath: "/media", volumesDirectory: volumes))
        #expect(legacyMedia.path == "/Volumes/Public/media")
        let legacySecondLevel = try #require(RemoteFileProvider.smbMountedURL(for: legacy, remotePath: "/media/2024/clip.mov", volumesDirectory: volumes))
        #expect(legacySecondLevel.path == "/Volumes/Public/media/2024/clip.mov")
        // A share-named subfolder under the share root is preserved at runtime.
        let legacyShareNamedSubfolder = try #require(RemoteFileProvider.smbMountedURL(for: legacy, remotePath: "/Public/media", volumesDirectory: volumes))
        #expect(legacyShareNamedSubfolder.path == "/Volumes/Public/Public/media")
        #expect(!legacyShareNamedSubfolder.path.contains("/Public/Public/Public"))
        let legacyShareNamedDeep = try #require(RemoteFileProvider.smbMountedURL(for: legacy, remotePath: "/Public/media/2024", volumesDirectory: volumes))
        #expect(legacyShareNamedDeep.path == "/Volumes/Public/Public/media/2024")
        let legacyPublicSubfolder = try #require(RemoteFileProvider.smbMountedURL(for: legacy, remotePath: "/Public", volumesDirectory: volumes))
        #expect(legacyPublicSubfolder.path == "/Volumes/Public/Public")

        // Legacy explicit-share bookmark whose basePath starts with the share name. R3-08 made
        // normalization idempotent: an explicit share never strips the first basePath segment, so
        // the base stays `/Public/photos` (a legitimate share-named subfolder is not lost on
        // reload/save). Runtime mapping is still share-relative: `/photos` maps to
        // `/Volumes/Public/photos`, while `/Public/photos/clip.mov` is a share-named subfolder.
        let legacyExplicitJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "Legacy Explicit NAS",
          "protocolType": "smb",
          "host": "nas.local",
          "username": "alice",
          "basePath": "/Public/photos",
          "useTLS": true,
          "shareName": "Public"
        }
        """
        let legacyExplicit = try JSONDecoder().decode(RemoteBookmark.self, from: Data(legacyExplicitJSON.utf8))
        #expect(legacyExplicit.smbShareName == "Public")
        #expect(legacyExplicit.smbRelativeBasePath == "/Public/photos")
        #expect(legacyExplicit.rootURI.path == "/Public/photos")
        let legacyExplicitBase = try #require(RemoteFileProvider.smbMountedURL(for: legacyExplicit, remotePath: "/photos", volumesDirectory: volumes))
        #expect(legacyExplicitBase.path == "/Volumes/Public/photos")
        let legacyExplicitShareNamed = try #require(RemoteFileProvider.smbMountedURL(for: legacyExplicit, remotePath: "/Public/photos/clip.mov", volumesDirectory: volumes))
        #expect(legacyExplicitShareNamed.path == "/Volumes/Public/Public/photos/clip.mov")
        #expect(!legacyExplicitShareNamed.path.contains("/Public/Public/Public"))

        // Custom volumes directory is honored.
        let customVolumes = URL(fileURLWithPath: "/tmp/folio-test-volumes-\(UUID().uuidString)")
        let custom = try #require(RemoteFileProvider.smbMountedURL(for: explicit, remotePath: "/media", volumesDirectory: customVolumes))
        #expect(custom.path == customVolumes.appendingPathComponent("Public/media").path)

        // Non-SMB bookmarks and SMB bookmarks without any usable share map to nil.
        let webdav = webdavBookmark()
        #expect(RemoteFileProvider.smbMountedURL(for: webdav, remotePath: "/media", volumesDirectory: volumes) == nil)
        let nameless = RemoteBookmark(name: "NoShare", protocolType: .smb, host: "nas.local", basePath: "/")
        #expect(nameless.smbShareName == nil)
        #expect(RemoteFileProvider.smbMountedURL(for: nameless, remotePath: "/", volumesDirectory: volumes) == nil)
    }

    @Test("Item 17: mountedSMBVolumeURL reports only actually mounted shares and never fabricates a path")
    func item17_mountedSMBVolumeURLRequiresExistingMount() {
        let missing = RemoteBookmark(
            name: "Missing",
            protocolType: .smb,
            host: "nas.local",
            basePath: "/Public/media",
            shareName: "FolioMissingShare-\(UUID().uuidString)"
        )
        #expect(RemoteFileProvider.mountedSMBVolumeURL(for: missing) == nil)

        let webdav = webdavBookmark()
        #expect(RemoteFileProvider.mountedSMBVolumeURL(for: webdav) == nil)
    }

    // MARK: - Item 19: streaming downloads/uploads, SigV4 hashing, upload abort

    @Test("Item 19: sha256HexOfFile matches CryptoKit SHA-256 for a multi-chunk file and for an empty file")
    func item19_sha256HexOfFileMatchesStreamingSHA256() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteProviderAuditTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 2.5 MiB > default 1 MiB chunk size -> exercises incremental hashing across chunks.
        let payload = makeDeterministicData(count: 2_500_000)
        let file = directory.appendingPathComponent("multi-chunk.bin")
        try payload.write(to: file)
        let expected = sha256Hex(payload)
        #expect(try AWSSigV4Signer.sha256HexOfFile(at: file) == expected)
        #expect(try AWSSigV4Signer.sha256HexOfFile(at: file, chunkSize: 4096) == expected)
        #expect(try AWSSigV4Signer.sha256HexOfFile(at: file, chunkSize: 65_537) == expected)

        let empty = directory.appendingPathComponent("empty.bin")
        try Data().write(to: empty)
        #expect(try AWSSigV4Signer.sha256HexOfFile(at: empty) == Self.emptySHA256)
        #expect(sha256Hex(Data()) == Self.emptySHA256)
    }

    @Test("Item 19: WebDAV download is file-backed, auto-deletes its temp file on close, and returns exact bytes")
    func item19_webdavDownloadStreamsToAutoDeletingTempFile() async throws {
        let bookmark = webdavBookmark()
        let payload = makeDeterministicData(count: 200_000)
        let uri = webdavURI(bookmark, "/docs/big.bin")
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(
                    statusCode: 200,
                    headers: ["Content-Length": "\(payload.count)"],
                    body: payload
                )
            }
        )
        let tempDirectory = remoteTempDirectory(for: bookmark)
        defer {
            harness.cleanup()
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        let stream = try await harness.provider.openReadStream(at: uri)
        #expect(stream is AutoDeletingLocalFileReadStream)
        #expect(stream is MemoryFileReadStream == false)
        #expect(stream.totalBytes == Int64(payload.count))
        // Exactly one provider-managed temp file is materialized while the stream is open.
        #expect(remoteRegularFiles(under: tempDirectory).count == 1)

        let bytes = try await readAllBytes(stream)
        #expect(bytes == payload)
        #expect(remoteRegularFiles(under: tempDirectory).count == 1)

        try await stream.close()
        // Auto-deleted on close: no temp debris under the provider temp directory.
        #expect(remoteRegularFiles(under: tempDirectory).isEmpty)

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/docs/big.bin")
    }

    @Test("Item 19: S3 download is file-backed, auto-deletes its temp file on close, and returns exact bytes")
    func item19_s3DownloadStreamsToAutoDeletingTempFile() async throws {
        let bookmark = s3Bookmark()
        let payload = makeDeterministicData(count: 120_000)
        let uri = s3URI(bookmark, "/objects/file.bin")
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                guard request.httpMethod == "GET", remoteQueryValue(request, "list-type") == nil else {
                    return RemoteMockResponse(statusCode: 400)
                }
                return RemoteMockResponse(
                    statusCode: 200,
                    headers: ["Content-Length": "\(payload.count)"],
                    body: payload
                )
            }
        )
        let tempDirectory = remoteTempDirectory(for: bookmark)
        defer {
            harness.cleanup()
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        let stream = try await harness.provider.openReadStream(at: uri)
        #expect(stream is AutoDeletingLocalFileReadStream)
        #expect(stream is MemoryFileReadStream == false)
        #expect(stream.totalBytes == Int64(payload.count))
        #expect(remoteRegularFiles(under: tempDirectory).count == 1)

        let bytes = try await readAllBytes(stream)
        #expect(bytes == payload)

        try await stream.close()
        #expect(remoteRegularFiles(under: tempDirectory).isEmpty)

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/objects/file.bin")
        #expect(request.queryValue("list-type") == nil)
        // GET signs the empty payload hash.
        #expect(request.header("x-amz-content-sha256") == Self.emptySHA256)
        #expect(request.header("Authorization")?.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIAEXAMPLE/") == true)
    }

    @Test("Item 19: WebDAV download validates HTTP status before returning and cleans up on 404")
    func item19_webdavDownloadNotFoundCleansTempFile() async throws {
        let bookmark = webdavBookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 404)
            }
        )
        let tempDirectory = remoteTempDirectory(for: bookmark)
        defer {
            harness.cleanup()
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        let target = webdavURI(bookmark, "/docs/missing.bin")
        let error = await expectVFSError { _ = try await harness.provider.openReadStream(at: target) }
        guard let error, case .notFound(let notFoundURI) = error else {
            Issue.record("Expected notFound, got \(String(describing: error))")
            return
        }
        #expect(notFoundURI.path == "/docs/missing.bin")
        #expect(remoteRegularFiles(under: tempDirectory).isEmpty)
    }

    @Test("Item 19: WebDAV upload streams the staged temp file bytes through upload(for:fromFile:)")
    func item19_webdavUploadStreamsExactBytes() async throws {
        let bookmark = webdavBookmark()
        let payload = makeDeterministicData(count: 180_000)
        let uri = webdavURI(bookmark, "/docs/upload.bin")
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "PUT" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 201)
            }
        )
        defer { harness.cleanup() }

        let writer = try await harness.provider.openWriteStream(at: uri, expectedSize: Int64(payload.count))
        var offset = 0
        while offset < payload.count {
            let end = min(offset + 40_000, payload.count)
            try await writer.write(payload.subdata(in: offset..<end))
            offset = end
        }
        try await writer.close()

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.method == "PUT")
        #expect(request.path == "/docs/upload.bin")
        #expect(request.body == payload)
        // `upload(for:fromFile:)` delivers the payload as a body stream, not as in-memory httpBody.
        #expect(request.hasBodyStream)
        #expect(!request.hasBody)
    }

    @Test("Item 19: S3 upload streams the file body, sends its SHA-256 as x-amz-content-sha256, and signs a valid Authorization")
    func item19_s3UploadStreamsFileBodyWithValidSignature() async throws {
        let bookmark = s3Bookmark()
        let secret = "SECRETKEY"
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20Z
        let payload = makeDeterministicData(count: 150_000)
        let uri = s3URI(bookmark, "/uploads/object.bin")
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: secret,
            signingDate: fixedDate,
            handler: { request in
                guard request.httpMethod == "PUT" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 200)
            }
        )
        defer { harness.cleanup() }

        let writer = try await harness.provider.openWriteStream(at: uri, expectedSize: Int64(payload.count))
        var offset = 0
        while offset < payload.count {
            let end = min(offset + 60_000, payload.count)
            try await writer.write(payload.subdata(in: offset..<end))
            offset = end
        }
        try await writer.close()

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.method == "PUT")
        #expect(request.path == "/uploads/object.bin")
        #expect(request.body == payload)
        #expect(request.hasBodyStream)
        #expect(!request.hasBody)

        let expectedHash = sha256Hex(payload)
        #expect(request.header("x-amz-content-sha256") == expectedHash)
        #expect(request.header("x-amz-content-sha256") != Self.emptySHA256)
        #expect(request.header("x-amz-date") == "20231114T221320Z")

        // Recompute the expected SigV4 Authorization for the fixed date and verify the provider's
        // header is exactly valid for the streamed payload hash.
        var recomputed = URLRequest(url: request.url)
        recomputed.httpMethod = "PUT"
        AWSSigV4Signer.sign(
            request: &recomputed,
            accessKey: "AKIAEXAMPLE",
            secretKey: secret,
            region: "us-east-1",
            service: "s3",
            payloadHash: expectedHash,
            date: fixedDate
        )
        let expectedAuthorization = try #require(recomputed.value(forHTTPHeaderField: "Authorization"))
        #expect(expectedAuthorization.contains("Credential=AKIAEXAMPLE/20231114/us-east-1/s3/aws4_request"))
        #expect(expectedAuthorization.contains("SignedHeaders=host;x-amz-content-sha256;x-amz-date"))
        #expect(request.header("Authorization") == expectedAuthorization)
    }

    @Test("Item 19: aborting a staged remote write never uploads and sends zero network requests")
    func item19_uploadAbortNeverSendsRequest() async throws {
        let webdav = webdavBookmark()
        let s3 = s3Bookmark()
        for (scheme, bookmark, uri) in [
            (FileScheme.webdav, webdav, webdavURI(webdav, "/docs/aborted.bin")),
            (FileScheme.s3, s3, s3URI(s3, "/uploads/aborted.bin"))
        ] {
            let harness = try makeRemoteMockProvider(
                scheme: scheme,
                bookmarks: [bookmark],
                secret: "SECRETKEY",
                handler: { _ in RemoteMockResponse(statusCode: 201) }
            )
            defer { harness.cleanup() }
            let writer = try await harness.provider.openWriteStream(at: uri, expectedSize: 10)
            try await writer.write(Data("partial".utf8))
            await writer.abort()
            #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty, "abort must never upload for \(scheme)")
        }
    }

    // MARK: - Item 20: temp download accumulation, preview cache LRU, disconnect cleanup

    @Test("Item 20: AutoDeletingLocalFileReadStream removes its temp file on every close and on deinit")
    func item20_autoDeletingReadStreamRemovesFilesOnCloseAndDeinit() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteProviderAuditTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Repeated open -> read -> close.
        for index in 0..<8 {
            let file = directory.appendingPathComponent("close-\(index).bin")
            let data = Data("payload-\(index)".utf8)
            try data.write(to: file)
            let stream = try AutoDeletingLocalFileReadStream(url: file)
            #expect(stream.totalBytes == Int64(data.count))
            let read = try await readAllBytes(stream)
            #expect(read == data)
            #expect(FileManager.default.fileExists(atPath: file.path), "temp file must live until close")
            try await stream.close()
            #expect(!FileManager.default.fileExists(atPath: file.path), "temp file must be removed on close")
        }

        // Repeated open -> read -> drop (deinit) without close.
        for index in 0..<5 {
            let file = directory.appendingPathComponent("deinit-\(index).bin")
            try Data("deinit-\(index)".utf8).write(to: file)
            do {
                let stream = try AutoDeletingLocalFileReadStream(url: file)
                _ = try await stream.read(maxLength: 4)
                #expect(FileManager.default.fileExists(atPath: file.path))
            }
            #expect(!FileManager.default.fileExists(atPath: file.path), "temp file must be removed on deinit")
        }
        #expect(remoteRegularFiles(under: directory).isEmpty)
    }

    @Test("Item 20: PreviewCacheManager evicts least-recently-used files under count and byte budgets")
    func item20_previewCacheEvictsOldestEntriesUnderLimits() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("RemoteProviderAuditTests-preview-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Count budget: max 2 files.
        let countManager = PreviewCacheManager(rootDirectory: root, maxFileCount: 2, maxTotalBytes: 10_000_000)
        let f1 = root.appendingPathComponent("f1.txt")
        let f2 = root.appendingPathComponent("f2.txt")
        let f3 = root.appendingPathComponent("f3.txt")
        let f4 = root.appendingPathComponent("f4.txt")
        // Materialize each preview file right before registering it (the manager enumerates the
        // cache directory on every registration, so unregistered files would be treated as stale).
        try Data("0123456789".utf8).write(to: f1)
        countManager.registerFile(at: f1, now: Date(timeIntervalSince1970: 100))
        try Data("0123456789".utf8).write(to: f2)
        countManager.registerFile(at: f2, now: Date(timeIntervalSince1970: 200))
        #expect(fm.fileExists(atPath: f1.path))
        #expect(fm.fileExists(atPath: f2.path))

        try Data("0123456789".utf8).write(to: f3)
        countManager.registerFile(at: f3, now: Date(timeIntervalSince1970: 300))
        #expect(!fm.fileExists(atPath: f1.path), "oldest entry f1 should be evicted")
        #expect(fm.fileExists(atPath: f2.path))
        #expect(fm.fileExists(atPath: f3.path))

        // Touching f2 makes f3 the least-recently-used entry.
        countManager.touch(f2, now: Date(timeIntervalSince1970: 400))
        try Data("0123456789".utf8).write(to: f4)
        countManager.registerFile(at: f4, now: Date(timeIntervalSince1970: 500))
        #expect(!fm.fileExists(atPath: f3.path), "LRU entry f3 should be evicted after f2 was touched")
        #expect(fm.fileExists(atPath: f2.path))
        #expect(fm.fileExists(atPath: f4.path))

        // Byte budget: max 15 bytes across files of 10 bytes each -> only one survives.
        let byteRoot = fm.temporaryDirectory
            .appendingPathComponent("RemoteProviderAuditTests-preview-bytes-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: byteRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: byteRoot) }
        let byteManager = PreviewCacheManager(rootDirectory: byteRoot, maxFileCount: 10, maxTotalBytes: 15)
        let g1 = byteRoot.appendingPathComponent("g1.bin")
        let g2 = byteRoot.appendingPathComponent("g2.bin")
        try Data(repeating: 1, count: 10).write(to: g1)
        byteManager.registerFile(at: g1, now: Date(timeIntervalSince1970: 100))
        try Data(repeating: 2, count: 10).write(to: g2)
        byteManager.registerFile(at: g2, now: Date(timeIntervalSince1970: 200))
        #expect(!fm.fileExists(atPath: g1.path), "oldest file should be evicted to satisfy the byte budget")
        #expect(fm.fileExists(atPath: g2.path))
    }

    @Test("Item 20: disconnect tears down the session and removes per-bookmark SFTP, preview and remote temp dirs")
    func item20_disconnectRemovesTempPreviewDirsAndSessions() async throws {
        let bookmark = webdavBookmark()
        let emptyMultistatus = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\"></D:multistatus>"
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { _ in RemoteMockResponse(statusCode: 207, xml: emptyMultistatus) }
        )
        defer { harness.cleanup() }

        // A listing request creates the per-bookmark URLSession.
        _ = try await collectRemoteItems(harness.provider, webdavURI(bookmark, "/"))
        #expect(harness.provider.hasActiveSession(for: bookmark.id))

        let fm = FileManager.default
        let sftpDirectory = fm.temporaryDirectory
            .appendingPathComponent("FolioSFTPCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        let previewDirectory = fm.temporaryDirectory
            .appendingPathComponent("FolioPreviewCache", isDirectory: true)
            .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
        let remoteDirectory = remoteTempDirectory(for: bookmark)
        for directory in [sftpDirectory, previewDirectory, remoteDirectory] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("cached".utf8).write(to: directory.appendingPathComponent("cached.bin"))
        }
        defer {
            for directory in [sftpDirectory, previewDirectory, remoteDirectory] {
                try? fm.removeItem(at: directory)
            }
        }

        await harness.provider.disconnect(bookmark: bookmark)

        #expect(!fm.fileExists(atPath: sftpDirectory.path))
        #expect(!fm.fileExists(atPath: previewDirectory.path))
        #expect(!fm.fileExists(atPath: remoteDirectory.path))
        #expect(!harness.provider.hasActiveSession(for: bookmark.id))
    }

    // MARK: - R2-05: SMB runtime path mapping (no share-name stripping) & bookmark store migration

    @Test("R2-05: SMB runtime mapping preserves share-named subfolders through list/metadata/read/rename/move/delete")
    func r2_05_smbRuntimeMappingPreservesShareNamedSubfolders() async throws {
        let volumes = try makeTempDirectory("r2-05-volumes")
        defer { try? FileManager.default.removeItem(at: volumes) }
        let fm = FileManager.default
        let shareRoot = volumes.appendingPathComponent("Public", isDirectory: true)
        let nested = shareRoot.appendingPathComponent("Public", isDirectory: true)
        let media = shareRoot.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        let contentA = Data("content-A-in-share-named-subfolder".utf8)
        let contentB = Data("content-B-at-share-root".utf8)
        try contentA.write(to: nested.appendingPathComponent("report.txt"))
        try contentB.write(to: shareRoot.appendingPathComponent("report.txt"))
        try Data("media-note".utf8).write(to: media.appendingPathComponent("note.txt"))

        let bookmark = smbShareBookmark(share: "Public", basePath: "/")
        let harness = try makeSMBProvider(bookmark: bookmark, volumesDirectory: volumes)
        defer { harness.cleanup() }
        let provider = harness.provider

        // Static mapping never strips a share-name segment.
        #expect(RemoteFileProvider.smbMountedURL(for: bookmark, remotePath: "/", volumesDirectory: volumes)?.path == shareRoot.path)
        #expect(RemoteFileProvider.smbMountedURL(for: bookmark, remotePath: "/Public/report.txt", volumesDirectory: volumes)?.path == nested.appendingPathComponent("report.txt").path)
        #expect(RemoteFileProvider.smbMountedURL(for: bookmark, remotePath: "/media/x", volumesDirectory: volumes)?.path == media.appendingPathComponent("x").path)
        #expect(RemoteFileProvider.smbMountedURL(for: bookmark, remotePath: "/Public/report.txt", volumesDirectory: volumes)?.path.hasSuffix("/Public/Public/report.txt") == true)
        #expect(!fm.fileExists(atPath: nested.appendingPathComponent("Public").path), "no triple-Public folder is created")

        // Root listing: share-named folder `Public` plus root `report.txt` and `media`.
        let rootItems = try await collectRemoteItems(provider, smbURI(bookmark, "/"))
        let rootByName = Dictionary(uniqueKeysWithValues: rootItems.map { ($0.name, $0) })
        #expect(Set(rootByName.keys) == ["Public", "report.txt", "media"])
        #expect(rootByName["Public"]?.kind == .folder)
        #expect(rootByName["Public"]?.uri == smbURI(bookmark, "/Public"))
        #expect(rootByName["report.txt"]?.kind == .regularFile)
        #expect(rootByName["report.txt"]?.size == Int64(contentB.count))
        #expect(rootByName["report.txt"]?.uri == smbURI(bookmark, "/report.txt"))
        #expect(rootByName["report.txt"]?.fileIdentity?.hasPrefix("local:") == true)
        // R3-06: SMB items are local files under the mount and keep the local strong identity.
        #expect(rootByName["report.txt"]?.fileIdentityStrength == .strong)
        #expect(rootByName["note.txt"] == nil, "media/note.txt must not leak into the root listing")

        // Entering `/Public` lists the nested report.txt (not the root one).
        let publicItems = try await collectRemoteItems(provider, smbURI(bookmark, "/Public"))
        #expect(publicItems.map(\.name) == ["report.txt"])
        #expect(publicItems.first?.size == Int64(contentA.count))
        #expect(publicItems.first?.uri == smbURI(bookmark, "/Public/report.txt"))
        #expect(publicItems.first?.fileIdentity?.hasPrefix("local:") == true)
        #expect(publicItems.first?.fileIdentity != rootByName["report.txt"]?.fileIdentity)

        // metadata: `/Public/report.txt` matches content A (size + hash via read); `/report.txt` matches B.
        let publicMeta = try await provider.metadata(for: smbURI(bookmark, "/Public/report.txt"))
        #expect(publicMeta.kind == .regularFile)
        #expect(publicMeta.size == Int64(contentA.count))
        #expect(publicMeta.uri == smbURI(bookmark, "/Public/report.txt"))
        #expect(publicMeta.fileIdentity?.hasPrefix("local:") == true)
        #expect(publicMeta.fileIdentityStrength == .strong)
        let rootMeta = try await provider.metadata(for: smbURI(bookmark, "/report.txt"))
        #expect(rootMeta.kind == .regularFile)
        #expect(rootMeta.size == Int64(contentB.count))
        #expect(rootMeta.uri == smbURI(bookmark, "/report.txt"))
        #expect(publicMeta.fileIdentity != rootMeta.fileIdentity)

        // openReadStream returns the respective bytes for both same-named files.
        let publicStream = try await provider.openReadStream(at: smbURI(bookmark, "/Public/report.txt"))
        let publicBytes = try await readAllBytes(publicStream)
        try await publicStream.close()
        #expect(publicBytes == contentA)
        #expect(sha256Hex(publicBytes) == sha256Hex(contentA))
        let rootStream = try await provider.openReadStream(at: smbURI(bookmark, "/report.txt"))
        let rootBytes = try await readAllBytes(rootStream)
        try await rootStream.close()
        #expect(rootBytes == contentB)
        #expect(sha256Hex(rootBytes) == sha256Hex(contentB))

        // Rename the nested file: only `<share>/Public/report.txt` moves; root `report.txt` is untouched.
        try await provider.move(from: smbURI(bookmark, "/Public/report.txt"), to: smbURI(bookmark, "/Public/renamed.txt"))
        #expect(!fm.fileExists(atPath: nested.appendingPathComponent("report.txt").path))
        #expect(fm.fileExists(atPath: nested.appendingPathComponent("renamed.txt").path))
        #expect(try Data(contentsOf: nested.appendingPathComponent("renamed.txt")) == contentA)
        #expect(fm.fileExists(atPath: shareRoot.appendingPathComponent("report.txt").path))
        #expect(try Data(contentsOf: shareRoot.appendingPathComponent("report.txt")) == contentB)
        #expect(try await collectRemoteItems(provider, smbURI(bookmark, "/Public")).map(\.name) == ["renamed.txt"])

        // Undo-ish move back within the nested folder.
        try await provider.move(from: smbURI(bookmark, "/Public/renamed.txt"), to: smbURI(bookmark, "/Public/restored.txt"))
        #expect(fm.fileExists(atPath: nested.appendingPathComponent("restored.txt").path))
        #expect(!fm.fileExists(atPath: nested.appendingPathComponent("renamed.txt").path))
        #expect(try Data(contentsOf: shareRoot.appendingPathComponent("report.txt")) == contentB)

        // Delete the nested file: root `report.txt` survives.
        try await provider.deletePermanently(itemAt: smbURI(bookmark, "/Public/restored.txt"))
        #expect(!fm.fileExists(atPath: nested.appendingPathComponent("restored.txt").path))
        #expect(fm.fileExists(atPath: shareRoot.appendingPathComponent("report.txt").path))
        #expect(try Data(contentsOf: shareRoot.appendingPathComponent("report.txt")) == contentB)

        // Delete the root `report.txt`: a same-named nested file survives.
        let nestedAgain = Data("nested-again".utf8)
        try nestedAgain.write(to: nested.appendingPathComponent("report.txt"))
        try await provider.deletePermanently(itemAt: smbURI(bookmark, "/report.txt"))
        #expect(!fm.fileExists(atPath: shareRoot.appendingPathComponent("report.txt").path))
        #expect(fm.fileExists(atPath: nested.appendingPathComponent("report.txt").path))
        #expect(try Data(contentsOf: nested.appendingPathComponent("report.txt")) == nestedAgain)

        // Move across folders within the share and back (`/report.txt` <-> `/media/report.txt`).
        try contentB.write(to: shareRoot.appendingPathComponent("report.txt"))
        try await provider.move(from: smbURI(bookmark, "/report.txt"), to: smbURI(bookmark, "/media/report.txt"))
        #expect(!fm.fileExists(atPath: shareRoot.appendingPathComponent("report.txt").path))
        #expect(fm.fileExists(atPath: media.appendingPathComponent("report.txt").path))
        #expect(try Data(contentsOf: media.appendingPathComponent("report.txt")) == contentB)
        try await provider.move(from: smbURI(bookmark, "/media/report.txt"), to: smbURI(bookmark, "/report.txt"))
        #expect(fm.fileExists(atPath: shareRoot.appendingPathComponent("report.txt").path))
        #expect(!fm.fileExists(atPath: media.appendingPathComponent("report.txt").path))
        #expect(try Data(contentsOf: shareRoot.appendingPathComponent("report.txt")) == contentB)

        // Exclusive SMB write uses O_EXCL and maps alreadyExists back to the remote URI.
        let writer = try await provider.openWriteStream(
            at: smbURI(bookmark, "/Public/new.txt"),
            expectedSize: 3,
            exclusive: true
        )
        try await writer.write(Data("new".utf8))
        try await writer.close()
        #expect(fm.fileExists(atPath: nested.appendingPathComponent("new.txt").path))
        #expect(!fm.fileExists(atPath: shareRoot.appendingPathComponent("new.txt").path))
        let existingURI = smbURI(bookmark, "/report.txt")
        let alreadyExists = await expectVFSError {
            _ = try await provider.openWriteStream(at: existingURI, expectedSize: 1, exclusive: true)
        }
        if let alreadyExists, case .alreadyExists(let conflictURI) = alreadyExists {
            #expect(conflictURI == existingURI)
        } else {
            Issue.record("Expected alreadyExists for exclusive SMB write, got \(String(describing: alreadyExists))")
        }
        #expect(try Data(contentsOf: shareRoot.appendingPathComponent("report.txt")) == contentB)

        // Never a triple share segment anywhere under the mounted share.
        #expect(!fm.fileExists(atPath: nested.appendingPathComponent("Public").path))
        #expect(!fm.fileExists(atPath: shareRoot.appendingPathComponent("Public/Public").path))
    }

    @Test("R2-05: bookmark store migrates legacy SMB bookmarks on load and upsert; runtime mapping never strips")
    func r2_05_bookmarkStoreMigratesLegacySMBBookmarks() throws {
        let directory = try makeTempDirectory("r2-05-store")
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("remote-bookmarks.json")
        let keychain = KeychainCredentialStore(service: "com.folio.tests.r2-05.\(UUID().uuidString)")
        let legacyID = UUID()
        let legacyJSON = """
        [
          {
            "id": "\(legacyID.uuidString)",
            "name": "Legacy NAS",
            "protocolType": "smb",
            "host": "nas.local",
            "username": "alice",
            "basePath": "/Public/media",
            "useTLS": true
          }
        ]
        """
        try Data(legacyJSON.utf8).write(to: storageURL)

        // Loading normalizes the SMB bookmark and rewrites the file normalized on disk.
        let store = RemoteBookmarkStore(storageURL: storageURL, keychain: keychain)
        let loaded = try #require(store.allBookmarks().first)
        #expect(loaded.id == legacyID)
        #expect(loaded.shareName == "Public")
        #expect(loaded.basePath == "/media")
        #expect(loaded.smbShareName == "Public")
        #expect(loaded.smbRelativeBasePath == "/media")
        #expect(loaded.rootURI.path == "/media")

        let onDiskAfterLoad = try JSONDecoder().decode([RemoteBookmark].self, from: Data(contentsOf: storageURL))
        #expect(onDiskAfterLoad.count == 1)
        #expect(onDiskAfterLoad[0].shareName == "Public")
        #expect(onDiskAfterLoad[0].basePath == "/media")

        // Runtime mapping of the migrated bookmark: the legacy root `/media` maps to
        // `<volumes>/Public/media`; a share-named subfolder is preserved.
        let volumes = directory.appendingPathComponent("Volumes", isDirectory: true)
        let mediaMapped = try #require(RemoteFileProvider.smbMountedURL(for: loaded, remotePath: "/media/clip.mov", volumesDirectory: volumes))
        #expect(mediaMapped.path == volumes.appendingPathComponent("Public/media/clip.mov").path)
        let subfolderMapped = try #require(RemoteFileProvider.smbMountedURL(for: loaded, remotePath: "/Public/clip.mov", volumesDirectory: volumes))
        #expect(subfolderMapped.path == volumes.appendingPathComponent("Public/Public/clip.mov").path)
        #expect(!subfolderMapped.path.contains("/Public/Public/Public"))

        // upsert normalizes an un-normalized legacy bookmark (decoded via Codable, bypassing init).
        let unnormalizedJSON = """
        {
          "id": "\(UUID().uuidString)",
          "name": "Upsert Legacy",
          "protocolType": "smb",
          "host": "nas2.local",
          "username": "bob",
          "basePath": "/Public/photos",
          "useTLS": true
        }
        """
        let unnormalized = try JSONDecoder().decode(RemoteBookmark.self, from: Data(unnormalizedJSON.utf8))
        #expect(unnormalized.shareName == nil)
        #expect(unnormalized.basePath == "/Public/photos")
        try store.upsert(unnormalized)
        let stored = try #require(store.bookmark(id: unnormalized.id))
        #expect(stored.shareName == "Public")
        #expect(stored.basePath == "/photos")
        let onDiskAfterUpsert = try JSONDecoder().decode([RemoteBookmark].self, from: Data(contentsOf: storageURL))
        let storedOnDisk = try #require(onDiskAfterUpsert.first(where: { $0.id == unnormalized.id }))
        #expect(storedOnDisk.shareName == "Public")
        #expect(storedOnDisk.basePath == "/photos")

        // Explicit share with a leading share segment in basePath is preserved (R3-08
        // idempotence: explicit share name never strips the first basePath segment).
        let explicitDupJSON = """
        {
          "id": "\(UUID().uuidString)",
          "name": "Explicit Dup",
          "protocolType": "smb",
          "host": "nas3.local",
          "username": "carol",
          "basePath": "/Public/docs",
          "useTLS": true,
          "shareName": "Public"
        }
        """
        let explicitDup = try JSONDecoder().decode(RemoteBookmark.self, from: Data(explicitDupJSON.utf8))
        #expect(explicitDup.shareName == "Public")
        #expect(explicitDup.basePath == "/Public/docs")
        try store.upsert(explicitDup)
        let storedExplicit = try #require(store.bookmark(id: explicitDup.id))
        #expect(storedExplicit.shareName == "Public")
        #expect(storedExplicit.basePath == "/Public/docs")
        #expect(storedExplicit.smbRelativeBasePath == "/Public/docs")
        let onDiskAfterExplicitUpsert = try JSONDecoder().decode([RemoteBookmark].self, from: Data(contentsOf: storageURL))
        let storedOnDiskExplicit = try #require(onDiskAfterExplicitUpsert.first(where: { $0.id == explicitDup.id }))
        #expect(storedOnDiskExplicit.basePath == "/Public/docs")
        let mapped = try #require(RemoteFileProvider.smbMountedURL(for: storedExplicit, remotePath: "/docs/a.txt", volumesDirectory: volumes))
        #expect(mapped.path == volumes.appendingPathComponent("Public/docs/a.txt").path)
    }

    // MARK: - R2-09: SMB metadata strictness + three-state probe contract

    @Test("R2-09: SMB metadata/probe distinguish missing file, permission denied and missing mount")
    func r2_09_smbMetadataStrictProbeContract() async throws {
        let volumes = try makeTempDirectory("r2-09-volumes")
        defer { try? FileManager.default.removeItem(at: volumes) }
        let fm = FileManager.default
        let shareRoot = volumes.appendingPathComponent("Public", isDirectory: true)
        try fm.createDirectory(at: shareRoot, withIntermediateDirectories: true)
        let file = shareRoot.appendingPathComponent("report.txt")
        let content = Data("report-contents".utf8)
        try content.write(to: file)

        let bookmark = smbShareBookmark(share: "Public", basePath: "/")
        let harness = try makeSMBProvider(bookmark: bookmark, volumesDirectory: volumes)
        defer { harness.cleanup() }
        let provider = harness.provider

        // Normal file: metadata returns a remapped item; identity comes from the local file.
        let item = try await provider.metadata(for: smbURI(bookmark, "/report.txt"))
        #expect(item.name == "report.txt")
        #expect(item.kind == .regularFile)
        #expect(item.size == Int64(content.count))
        #expect(item.uri == smbURI(bookmark, "/report.txt"))
        #expect(item.fileIdentity?.hasPrefix("local:") == true)
        let probed = try #require(try await provider.probeItem(at: smbURI(bookmark, "/report.txt")))
        #expect(probed.uri == smbURI(bookmark, "/report.txt"))
        #expect(probed.fileIdentity == item.fileIdentity)

        // Missing file: probeItem returns nil; metadata throws notFound for the ORIGINAL remote URI
        // (never a fabricated item and never a local mount URL).
        let missingURI = smbURI(bookmark, "/missing.txt")
        #expect(try await provider.probeItem(at: missingURI) == nil)
        let missingError = await expectVFSError { _ = try await provider.metadata(for: missingURI) }
        if let missingError, case .notFound(let notFoundURI) = missingError {
            #expect(notFoundURI == missingURI)
        } else {
            Issue.record("Expected notFound(originalURI), got \(String(describing: missingError))")
        }

        // Permission denied: a child under a 000-mode directory must THROW permissionDenied, never
        // return nil/notFound (so write paths do not mistake an unreadable path for "absent").
        let lockedDir = shareRoot.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        let child = lockedDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: child)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path) }
        if geteuid() != 0 {
            let lockedURI = smbURI(bookmark, "/locked/secret.txt")
            let lockedProbeError = await expectVFSError { _ = try await provider.probeItem(at: lockedURI) }
            if let lockedProbeError, case .permissionDenied(let lockedProbeURI) = lockedProbeError {
                #expect(lockedProbeURI == lockedURI)
            } else {
                Issue.record("Expected permissionDenied from probeItem, got \(String(describing: lockedProbeError))")
            }
            let lockedMetaError = await expectVFSError { _ = try await provider.metadata(for: lockedURI) }
            if let lockedMetaError, case .permissionDenied(let lockedMetaURI) = lockedMetaError {
                #expect(lockedMetaURI == lockedURI)
            } else {
                Issue.record("Expected permissionDenied from metadata, got \(String(describing: lockedMetaError))")
            }
        } else {
            // Running as root bypasses POSIX permission bits; the missing/mount cases still run.
            Issue.record("Running as root: permission-denied SMB probe assertion skipped")
        }

        // Mount missing (volumes directory exists but has no matching share mount): metadata and
        // probeItem must both THROW remoteError — never nil / notFound.
        let emptyVolumes = try makeTempDirectory("r2-09-empty-volumes")
        defer { try? fm.removeItem(at: emptyVolumes) }
        let missingMount = try makeSMBProvider(bookmark: bookmark, volumesDirectory: emptyVolumes)
        defer { missingMount.cleanup() }
        let mountMetaError = await expectVFSError { _ = try await missingMount.provider.metadata(for: smbURI(bookmark, "/report.txt")) }
        _ = expectRemoteError(mountMetaError)
        let mountProbeError = await expectVFSError { _ = try await missingMount.provider.probeItem(at: smbURI(bookmark, "/report.txt")) }
        _ = expectRemoteError(mountProbeError)
        let mountListError = await expectVFSError { _ = try await collectRemoteItems(missingMount.provider, smbURI(bookmark, "/")) }
        _ = expectRemoteError(mountListError)

        // Missing volumes base directory: same remoteError contract (and no real mount attempt).
        let absentVolumes = volumes.deletingLastPathComponent().appendingPathComponent("absent-\(UUID().uuidString)", isDirectory: true)
        let absentMount = try makeSMBProvider(bookmark: bookmark, volumesDirectory: absentVolumes)
        defer { absentMount.cleanup() }
        let absentMetaError = await expectVFSError { _ = try await absentMount.provider.metadata(for: smbURI(bookmark, "/report.txt")) }
        _ = expectRemoteError(absentMetaError)
        let absentProbeError = await expectVFSError { _ = try await absentMount.provider.probeItem(at: smbURI(bookmark, "/report.txt")) }
        _ = expectRemoteError(absentProbeError)

        // The VFS root (`/`) is a synthetic folder item and does not require a mount, as before.
        let rootItem = try await missingMount.provider.metadata(for: smbURI(bookmark, "/"))
        #expect(rootItem.kind == .folder)
        #expect(rootItem.uri == smbURI(bookmark, "/"))

        // mountedSMBVolumeURL honors the injected volumes directory.
        #expect(RemoteFileProvider.mountedSMBVolumeURL(for: bookmark, volumesDirectory: volumes)?.path == shareRoot.path)
        #expect(RemoteFileProvider.mountedSMBVolumeURL(for: bookmark, volumesDirectory: emptyVolumes) == nil)
    }

    // MARK: - R2-04: HTTP Content-Length validation on downloads

    @Test("R2-04: HTTP download rejects a body whose size disagrees with Content-Length and leaves no temp file")
    func r2_04_downloadContentLengthValidation() async throws {
        let shortBody = makeDeterministicData(count: 80)
        let webdav = webdavBookmark()
        let webdavHarness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [webdav],
            handler: { request in
                guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 200, headers: ["Content-Length": "100"], body: shortBody)
            }
        )
        let webdavTemp = remoteTempDirectory(for: webdav)
        defer {
            webdavHarness.cleanup()
            try? FileManager.default.removeItem(at: webdavTemp)
        }
        let webdavTarget = webdavURI(webdav, "/docs/short.bin")

        // WebDAV mismatch: declared 100, actual 80 -> ioError naming both sizes, no temp residue.
        let webdavError = await expectVFSError { _ = try await webdavHarness.provider.openReadStream(at: webdavTarget) }
        if let webdavError, case .ioError(let message) = webdavError {
            #expect(message.contains("Content-Length"))
            #expect(message.contains("预期 100 字节"))
            #expect(message.contains("实际 80 字节"))
        } else {
            Issue.record("Expected VFSError.ioError for WebDAV Content-Length mismatch, got \(String(describing: webdavError))")
        }
        #expect(remoteRegularFiles(under: webdavTemp).isEmpty, "mismatched download must not leave a temp file")
        #expect(RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["GET"])

        // materializeToLocalTemp goes through the same stream path and throws the same error.
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(statusCode: 200, headers: ["Content-Length": "100"], body: shortBody)
        }
        let materializeError = await expectVFSError {
            _ = try await webdavHarness.provider.materializeToLocalTemp(uri: webdavTarget)
        }
        if let materializeError, case .ioError(let message) = materializeError {
            #expect(message.contains("Content-Length"))
        } else {
            Issue.record("Expected VFSError.ioError from materializeToLocalTemp, got \(String(describing: materializeError))")
        }
        #expect(remoteRegularFiles(under: webdavTemp).isEmpty)

        // Matching Content-Length (80 == 80) succeeds and returns the exact bytes.
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(statusCode: 200, headers: ["Content-Length": "80"], body: shortBody)
        }
        let matchingStream = try await webdavHarness.provider.openReadStream(at: webdavTarget)
        #expect(matchingStream.totalBytes == 80)
        let matchingBytes = try await readAllBytes(matchingStream)
        try await matchingStream.close()
        #expect(matchingBytes == shortBody)
        #expect(remoteRegularFiles(under: webdavTemp).isEmpty)

        // No Content-Length header (expectedContentLength == -1) skips validation and succeeds.
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(statusCode: 200, body: shortBody)
        }
        let noLengthStream = try await webdavHarness.provider.openReadStream(at: webdavTarget)
        let noLengthBytes = try await readAllBytes(noLengthStream)
        try await noLengthStream.close()
        #expect(noLengthBytes == shortBody)

        // `Content-Encoding: identity` still enforces Content-Length.
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(
                statusCode: 200,
                headers: ["Content-Length": "100", "Content-Encoding": "identity"],
                body: shortBody
            )
        }
        let identityError = await expectVFSError { _ = try await webdavHarness.provider.openReadStream(at: webdavTarget) }
        if let identityError, case .ioError = identityError {
            // expected: identity encoding does not exempt the body from the length check
        } else {
            Issue.record("Expected ioError for identity-encoded Content-Length mismatch, got \(String(describing: identityError))")
        }
        #expect(remoteRegularFiles(under: webdavTemp).isEmpty)

        // A non-identity Content-Encoding means on-disk bytes may differ from Content-Length, so the
        // length comparison must be skipped (whether URLSession can decode the fake body is
        // independent of this provider check).
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "GET" else { return RemoteMockResponse(statusCode: 400) }
            return RemoteMockResponse(
                statusCode: 200,
                headers: ["Content-Length": "100", "Content-Encoding": "gzip"],
                body: shortBody
            )
        }
        do {
            let encodedStream = try await webdavHarness.provider.openReadStream(at: webdavTarget)
            _ = try await readAllBytes(encodedStream)
            try await encodedStream.close()
        } catch let error as VFSError {
            if case .ioError(let message) = error {
                Issue.record("encoded response must skip Content-Length validation, but got ioError: \(message)")
            }
        } catch {
            // Transport/decoding error from URLSession is acceptable; the provider did not reject
            // the download for a Content-Length mismatch.
        }
        #expect(remoteRegularFiles(under: webdavTemp).isEmpty)

        // S3 mismatch behaves identically.
        let s3 = s3Bookmark()
        let s3Harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [s3],
            secret: "SECRETKEY",
            handler: { request in
                guard request.httpMethod == "GET", remoteQueryValue(request, "list-type") == nil else {
                    return RemoteMockResponse(statusCode: 400)
                }
                return RemoteMockResponse(statusCode: 200, headers: ["Content-Length": "100"], body: shortBody)
            }
        )
        let s3Temp = remoteTempDirectory(for: s3)
        defer {
            s3Harness.cleanup()
            try? FileManager.default.removeItem(at: s3Temp)
        }
        let s3Error = await expectVFSError {
            _ = try await s3Harness.provider.openReadStream(at: s3URI(s3, "/objects/short.bin"))
        }
        if let s3Error, case .ioError(let message) = s3Error {
            #expect(message.contains("预期 100 字节"))
            #expect(message.contains("实际 80 字节"))
        } else {
            Issue.record("Expected VFSError.ioError for S3 Content-Length mismatch, got \(String(describing: s3Error))")
        }
        #expect(remoteRegularFiles(under: s3Temp).isEmpty)
        #expect(RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["GET"])
    }

    // MARK: - R2-06: S3 incomplete pagination & strict CopyObjectResult

    @Test("R2-06: S3 IsTruncated=true without a continuation token throws instead of returning a partial page")
    func r2_06_s3TruncatedPageWithoutTokenThrows() async throws {
        let bookmark = s3Bookmark()
        let missingTokenPage = s3ListXML(objects: [("a.txt", 1)], isTruncated: true, nextContinuationToken: nil)
        let emptyTokenPage = s3ListXML(objects: [("a.txt", 1)], isTruncated: true, nextContinuationToken: "")
        let handler: RemoteMockHandler = { request in
            guard request.httpMethod == "GET", remoteQueryValue(request, "list-type") == "2" else {
                return RemoteMockResponse(statusCode: 400)
            }
            if remoteQueryValue(request, "continuation-token") != nil {
                return RemoteMockResponse(xml: s3ListXML(objects: [("b.txt", 2)]))
            }
            return RemoteMockResponse(xml: missingTokenPage)
        }
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: handler
        )
        defer { harness.cleanup() }

        let error = await expectVFSError { _ = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/")) }
        let message = expectRemoteError(error)
        #expect(message?.contains("对象存储列表分页不完整") == true)
        #expect(message?.contains("IsTruncated=true") == true)
        #expect(message?.contains("NextContinuationToken") == true)
        // Exactly one LIST request: the provider did not loop or return the first page as complete.
        #expect(RemoteMockURLProtocol.state.recordedRequests().count == 1)

        // An explicitly empty <NextContinuationToken></NextContinuationToken> is equally incomplete.
        RemoteMockURLProtocol.state.begin { request in
            guard request.httpMethod == "GET", remoteQueryValue(request, "list-type") == "2" else {
                return RemoteMockResponse(statusCode: 400)
            }
            return RemoteMockResponse(xml: emptyTokenPage)
        }
        let emptyTokenError = await expectVFSError { _ = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/")) }
        _ = expectRemoteError(emptyTokenError)
        #expect(RemoteMockURLProtocol.state.recordedRequests().count == 1)

        // Parser-level: both pages parse as truncated with no usable token.
        let parsedMissing = try S3ListResponseParser.parse(data: Data(missingTokenPage.utf8))
        #expect(parsedMissing.isTruncated)
        #expect(parsedMissing.nextContinuationToken == nil)
        let parsedEmpty = try S3ListResponseParser.parse(data: Data(emptyTokenPage.utf8))
        #expect(parsedEmpty.isTruncated)
        #expect(parsedEmpty.nextContinuationToken == nil)

        // IsTruncated=false with a leftover token is complete: stop after that page (no extra GET).
        let untruncatedWithToken = s3ListXML(objects: [("a.txt", 1)], isTruncated: false, nextContinuationToken: "ignored-token")
        RemoteMockURLProtocol.state.begin { _ in RemoteMockResponse(xml: untruncatedWithToken) }
        let items = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/"))
        #expect(items.map(\.name) == ["a.txt"])
        #expect(RemoteMockURLProtocol.state.recordedRequests().count == 1)
    }

    @Test("R2-06: S3 CopyObject response is strictly validated before the source is ever deleted")
    func r2_06_s3CopyObjectStrictValidation() async throws {
        let bookmark = s3Bookmark()
        let source = s3URI(bookmark, "/foo")
        let destination = s3URI(bookmark, "/baz")
        let errorBody = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Error xmlns="https://s3.amazonaws.com/doc/2006-03-01/"><Code>InternalError</Code><Message>We encountered an internal error. Please try again.</Message><RequestId>REQ1</RequestId></Error>
        """
        let validBody = """
        <?xml version="1.0" encoding="UTF-8"?>
        <CopyObjectResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><ETag>"abc123"</ETag><LastModified>2024-01-02T03:04:05.000Z</LastModified></CopyObjectResult>
        """
        let failureBodies: [(label: String, body: String)] = [
            ("HTTP 200 <Error> body", errorBody),
            ("unexpected root <Foo>", "<Foo><Bar/></Foo>"),
            ("truncated XML", "<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><ETag>abc"),
            ("non-XML body", "OK"),
            ("empty body", ""),
            ("nested <Error> under CopyObjectResult", "<CopyObjectResult><Error><Code>AccessDenied</Code></Error></CopyObjectResult>"),
            ("wrong-case <error> root", "<error><Code>X</Code></error>")
        ]

        for failure in failureBodies {
            let harness = try makeRemoteMockProvider(
                scheme: .s3,
                bookmarks: [bookmark],
                secret: "SECRETKEY",
                handler: { request in
                    switch request.httpMethod ?? "" {
                    case "HEAD":
                        return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"source-etag\""])
                    case "PUT":
                        if remoteHeader(request, "x-amz-copy-source") != nil {
                            return RemoteMockResponse(statusCode: 200, body: Data(failure.body.utf8))
                        }
                        return RemoteMockResponse(statusCode: 400)
                    case "DELETE":
                        return RemoteMockResponse(statusCode: 204)
                    default:
                        return RemoteMockResponse(statusCode: 400)
                    }
                }
            )
            defer { harness.cleanup() }

            let error = await expectVFSError {
                try await harness.provider.move(from: source, to: destination)
            }
            let message = expectRemoteError(error)
            #expect(message?.contains("对象复制失败") == true, "\(failure.label)")
            // HEAD fetched the independent source ETag, then only the copy PUT happened: no
            // DELETE for the source (or anything else).
            #expect(
                RemoteMockURLProtocol.state.recordedRequests().map(\.method) == ["HEAD", "PUT"],
                "\(failure.label): source must not be deleted after an invalid CopyObjectResult"
            )

            // The parser itself also rejects each malformed body.
            let parserError = await expectVFSError {
                _ = try S3CopyObjectResultParser.parse(data: Data(failure.body.utf8))
            }
            #expect(expectRemoteError(parserError)?.contains("对象复制失败") == true, "\(failure.label)")
        }

        // The <Error> body surfaces Code/Message in the error message.
        let errorParse = await expectVFSError { _ = try S3CopyObjectResultParser.parse(data: Data(errorBody.utf8)) }
        let errorMessage = expectRemoteError(errorParse)
        #expect(errorMessage?.contains("InternalError") == true)
        #expect(errorMessage?.contains("We encountered an internal error") == true)

        // A valid <CopyObjectResult> (with namespace) is accepted and only then is the source deleted.
        let successHarness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                switch request.httpMethod ?? "" {
                case "HEAD":
                    return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"source-etag\""])
                case "PUT":
                    guard remoteHeader(request, "x-amz-copy-source") != nil else {
                        return RemoteMockResponse(statusCode: 400)
                    }
                    return RemoteMockResponse(statusCode: 200, body: Data(validBody.utf8))
                case "DELETE":
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
        )
        defer { successHarness.cleanup() }
        try await successHarness.provider.move(from: source, to: destination)
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["HEAD", "PUT", "DELETE"])
        #expect(requests[1].path == "/baz")
        #expect(requests[1].header("x-amz-copy-source") == "/bucket/foo")
        #expect(requests[1].header("x-amz-copy-source-if-match") == "\"source-etag\"")
        #expect(requests[2].path == "/foo")
        // Source DELETE uses the independent HEAD ETag, never CopyObject's "abc123" target ETag.
        #expect(requests[2].header("If-Match") == "\"source-etag\"")

        let parsedValid = try S3CopyObjectResultParser.parse(data: Data(validBody.utf8))
        #expect(parsedValid.etag == "\"abc123\"")

        // Namespace-prefixed root/child elements are accepted via their local names.
        let prefixedXML = "<s3:CopyObjectResult xmlns:s3=\"http://s3.amazonaws.com/doc/2006-03-01/\"><s3:ETag>e1</s3:ETag></s3:CopyObjectResult>"
        let parsedPrefixed = try S3CopyObjectResultParser.parse(data: Data(prefixedXML.utf8))
        #expect(parsedPrefixed.etag == "e1")

        // Self-closing <CopyObjectResult/> is a valid (empty-result) success document.
        let parsedEmptyResult = try S3CopyObjectResultParser.parse(data: Data("<CopyObjectResult/>".utf8))
        #expect(parsedEmptyResult.etag == nil)
    }

    // MARK: - R2-03: real provider fileIdentity

    @Test("R2-03: S3 listed items carry ETag identity with mtime+size fallback; folders have none")
    func r2_03_s3ListIdentityFromETagAndFallback() async throws {
        let bookmark = s3Bookmark()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <Contents><Key>etag-quoted.txt</Key><LastModified>2024-01-02T03:04:05.000Z</LastModified><Size>5</Size><ETag>"etag-a"</ETag></Contents>
        <Contents><Key>etag-bare.txt</Key><LastModified>2024-01-02T03:04:05.000Z</LastModified><Size>5</Size><ETag>etag-bare</ETag></Contents>
        <Contents><Key>fallback-size.txt</Key><LastModified>2024-01-02T03:04:05.000Z</LastModified><Size>6</Size></Contents>
        <Contents><Key>fallback-other-size.txt</Key><LastModified>2024-01-02T03:04:05.000Z</LastModified><Size>7</Size></Contents>
        <Contents><Key>fallback-empty-etag.txt</Key><LastModified>2024-01-02T03:04:05.000Z</LastModified><Size>6</Size><ETag></ETag></Contents>
        <Contents><Key>fallback-newer.txt</Key><LastModified>2024-01-03T03:04:05.000Z</LastModified><Size>6</Size></Contents>
        <CommonPrefixes><Prefix>folder/</Prefix></CommonPrefixes>
        <IsTruncated>false</IsTruncated>
        </ListBucketResult>
        """
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: { request in
                guard request.httpMethod == "GET", remoteQueryValue(request, "list-type") == "2" else {
                    return RemoteMockResponse(statusCode: 400)
                }
                return RemoteMockResponse(statusCode: 200, xml: xml)
            }
        )
        defer { harness.cleanup() }

        let items = try await collectRemoteItems(harness.provider, s3URI(bookmark, "/"))
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })

        #expect(byName["etag-quoted.txt"]?.fileIdentity == "s3:etag-a")
        #expect(byName["etag-bare.txt"]?.fileIdentity == "s3:etag-bare")
        // R3-06: ETag is a strong identity; the mtime+size fallback is explicitly weak.
        #expect(byName["etag-quoted.txt"]?.fileIdentityStrength == .strong)
        #expect(byName["etag-bare.txt"]?.fileIdentityStrength == .strong)

        let olderMtime = Date(timeIntervalSince1970: 1_704_164_645) // 2024-01-02T03:04:05Z
        let newerMtime = Date(timeIntervalSince1970: 1_704_251_045) // 2024-01-03T03:04:05Z
        #expect(byName["fallback-size.txt"]?.fileIdentity == "s3:\(olderMtime.timeIntervalSince1970):6")
        #expect(byName["fallback-other-size.txt"]?.fileIdentity == "s3:\(olderMtime.timeIntervalSince1970):7")
        #expect(byName["fallback-empty-etag.txt"]?.fileIdentity == "s3:\(olderMtime.timeIntervalSince1970):6")
        #expect(byName["fallback-newer.txt"]?.fileIdentity == "s3:\(newerMtime.timeIntervalSince1970):6")
        for name in ["fallback-size.txt", "fallback-other-size.txt", "fallback-empty-etag.txt", "fallback-newer.txt"] {
            #expect(byName[name]?.fileIdentityStrength == .weak, "\(name) fallback identity must be weak")
            #expect(byName[name]?.effectiveIdentityStrength == .weak)
        }
        // Changing size or mtime changes the identity (undo replacement detection).
        #expect(byName["fallback-size.txt"]?.fileIdentity != byName["fallback-other-size.txt"]?.fileIdentity)
        #expect(byName["fallback-size.txt"]?.fileIdentity != byName["fallback-newer.txt"]?.fileIdentity)
        #expect(byName["etag-quoted.txt"]?.fileIdentity != byName["etag-bare.txt"]?.fileIdentity)

        // CommonPrefixes folders never fabricate an identity.
        #expect(byName["folder"]?.kind == .folder)
        #expect(byName["folder"]?.fileIdentity == nil)
        #expect(byName["folder"]?.fileIdentityStrength == .unknown)

        // Parser-level ETag normalization: quotes stripped consistently, empty -> nil.
        let page = try S3ListResponseParser.parse(data: Data(xml.utf8))
        let parsedByKey = Dictionary(uniqueKeysWithValues: page.objects.map { ($0.key, $0) })
        #expect(parsedByKey["etag-quoted.txt"]?.etag == "etag-a")
        #expect(parsedByKey["etag-bare.txt"]?.etag == "etag-bare")
        #expect(parsedByKey["fallback-size.txt"]?.etag == nil)
        #expect(parsedByKey["fallback-empty-etag.txt"]?.etag == nil)
        #expect(S3ListResponseParser.normalizedETag(" \"quoted\" ") == "quoted")
        #expect(S3ListResponseParser.normalizedETag("\"\"") == nil)
        #expect(S3ListResponseParser.normalizedETag("   ") == nil)
    }

    @Test("R2-03: WebDAV PROPFIND requests getetag and derives identity from ETag or mtime+size")
    func r2_03_webdavPropfindIdentityFromETagAndFallback() async throws {
        let bookmark = webdavBookmark()
        let body = webdavMultistatus("""
        <D:response><D:href>/docs/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/etag.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>5</D:getcontentlength><D:getlastmodified>Tue, 02 Jan 2024 03:04:05 GMT</D:getlastmodified><D:getetag>  etag-a  </D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat><D:propstat><D:prop><D:getetag/></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/quoted-etag.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getetag>"etag-q"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/fallback.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>10</D:getcontentlength><D:getlastmodified>Tue, 02 Jan 2024 03:04:05 GMT</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/fallback-size.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>11</D:getcontentlength><D:getlastmodified>Tue, 02 Jan 2024 03:04:05 GMT</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/fallback-newer.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>10</D:getcontentlength><D:getlastmodified>Wed, 03 Jan 2024 03:04:05 GMT</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        <D:response><D:href>/docs/no-identity.txt</D:href><D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        """)
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "PROPFIND" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 207, xml: body)
            }
        )
        defer { harness.cleanup() }

        let items = try await collectRemoteItems(harness.provider, webdavURI(bookmark, "/docs"))
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })

        // The PROPFIND request asks for the ETag property.
        let propfind = try #require(RemoteMockURLProtocol.state.recordedRequests().first)
        #expect(propfind.method == "PROPFIND")
        let requestBody = try #require(propfind.body.isEmpty ? nil : String(data: propfind.body, encoding: .utf8))
        #expect(requestBody.contains("getetag"))

        // ETag identity (whitespace trimmed); an empty getetag in a 404 propstat must not clear it.
        #expect(byName["etag.txt"]?.fileIdentity == "webdav:etag-a")
        #expect(byName["quoted-etag.txt"]?.fileIdentity == "webdav:\"etag-q\"")
        // R3-06: WebDAV ETag identity is strong; mtime+size fallback is weak.
        #expect(byName["etag.txt"]?.fileIdentityStrength == .strong)
        #expect(byName["quoted-etag.txt"]?.fileIdentityStrength == .strong)

        // Fallback identity: mtime (timeInterval) + size.
        let older = Date(timeIntervalSince1970: 1_704_164_645) // 2024-01-02T03:04:05Z
        let newer = Date(timeIntervalSince1970: 1_704_251_045) // 2024-01-03T03:04:05Z
        #expect(byName["fallback.txt"]?.fileIdentity == "webdav:\(older.timeIntervalSince1970):10")
        #expect(byName["fallback-size.txt"]?.fileIdentity == "webdav:\(older.timeIntervalSince1970):11")
        #expect(byName["fallback-newer.txt"]?.fileIdentity == "webdav:\(newer.timeIntervalSince1970):10")
        for name in ["fallback.txt", "fallback-size.txt", "fallback-newer.txt"] {
            #expect(byName[name]?.fileIdentityStrength == .weak, "\(name) fallback identity must be weak")
        }
        #expect(byName["fallback.txt"]?.fileIdentity != byName["fallback-size.txt"]?.fileIdentity, "size change must change identity")
        #expect(byName["fallback.txt"]?.fileIdentity != byName["fallback-newer.txt"]?.fileIdentity, "mtime change must change identity")

        // No etag, no mtime, no size -> no identity.
        #expect(byName["no-identity.txt"]?.fileIdentity == nil)
        #expect(byName["no-identity.txt"]?.fileIdentityStrength == .unknown)
    }

    // MARK: - R2-01: remote removeEmptyDirectory overrides never fall back to recursive delete

    @Test("R2-01: SFTP removeEmptyDirectory sends rmdir only and never falls back to rm")
    func r2_01_sftpRemoveEmptyDirectoryUsesRmdirOnly() async throws {
        let bookmark = sftpBookmark(host: "sftp-r2-01.mock")
        let (store, storeDirectory) = try makeRemoteBookmarkStore([bookmark])
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let commands = RemoteLockedBox<[[String]]>([])
        let shouldFail = RemoteLockedBox<Bool>(false)
        let provider = RemoteFileProvider(
            scheme: .sftp,
            bookmarkStore: store,
            sftpBatchExecutor: { _, batch in
                commands.withValue { $0.append(batch) }
                if shouldFail.withValue({ $0 }) {
                    throw VFSError.remoteError("rmdir: Directory not empty")
                }
                return ""
            }
        )
        let target = sftpURI(bookmark, "/docs/empty")
        try await provider.removeEmptyDirectory(at: target)
        #expect(commands.withValue { $0 } == [["rmdir \"/docs/empty\""]])

        // Server reports the directory is not empty: the error propagates and only rmdir was sent.
        shouldFail.withValue { $0 = true }
        commands.withValue { $0.removeAll() }
        let failure = await expectVFSError { try await provider.removeEmptyDirectory(at: target) }
        _ = expectRemoteError(failure)
        let sent = commands.withValue { $0 }
        #expect(sent.count == 1)
        #expect(sent.allSatisfy { $0.count == 1 && $0[0].hasPrefix("rmdir ") })
        #expect(sent.flatMap { $0 }.allSatisfy { !$0.hasPrefix("rm ") && !$0.contains("rm -") })

        // The VFS root is refused without touching the server.
        commands.withValue { $0.removeAll() }
        let rootError = await expectVFSError { try await provider.removeEmptyDirectory(at: sftpURI(bookmark, "/")) }
        if let rootError, case .unsupportedOperation = rootError {
            // expected
        } else {
            Issue.record("Expected unsupportedOperation for SFTP root removal, got \(String(describing: rootError))")
        }
        #expect(commands.withValue { $0 }.isEmpty)
    }

    @Test("R3-02: WebDAV removeEmptyDirectory refuses atomically with zero PROPFIND/DELETE and preserves concurrent children")
    func r2_01_webdavRemoveEmptyDirectoryRefusesAtomically() async throws {
        let bookmark = webdavBookmark()
        // Simulated server state: `/empty/` has no children, `/full/` has a child. If the provider
        // ever sent a PROPFIND/DELETE, the handler would answer it and record the request.
        let files = RemoteLockedBox<Set<String>>(["/full/child.txt"])
        let handler: RemoteMockHandler = { request in
            let path = remoteRequestPath(request)
            switch request.httpMethod ?? "" {
            case "PROPFIND":
                let dir = path.hasSuffix("/") ? path : path + "/"
                var responses = "<D:response><D:href>\(dir)</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                for file in files.withValue({ $0 }).sorted() where file.hasPrefix(dir) {
                    responses += "<D:response><D:href>\(file)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>3</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                }
                return RemoteMockResponse(
                    statusCode: 207,
                    xml: "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(responses)</D:multistatus>"
                )
            case "DELETE":
                // Must never be reached: an unconditional DELETE would delete the directory (and
                // on a real server with Depth: infinity its new child).
                files.withValue { _ = $0.remove(path) }
                return RemoteMockResponse(statusCode: 204)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: handler
        )
        defer { harness.cleanup() }

        let expectedMessage = "WebDAV 服务端不支持原子空目录删除，已保留空目录以防止并发误删"

        // (1) Empty directory: unsupportedOperation BEFORE any PROPFIND/DELETE; the directory stays.
        RemoteMockURLProtocol.state.begin(handler)
        let emptyError = await expectVFSError {
            try await harness.provider.removeEmptyDirectory(at: webdavURI(bookmark, "/empty/"))
        }
        if let emptyError, case .unsupportedOperation(let message) = emptyError {
            #expect(message == expectedMessage)
        } else {
            Issue.record("Expected unsupportedOperation for WebDAV removeEmptyDirectory(/empty/), got \(String(describing: emptyError))")
        }
        #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty)

        // (2) A child appears concurrently (at the point where a PROPFIND-then-DELETE design would
        // have raced): a second attempt still refuses with zero requests and the child is kept.
        _ = files.withValue { $0.insert("/empty/concurrent.txt") }
        RemoteMockURLProtocol.state.begin(handler)
        let raceError = await expectVFSError {
            try await harness.provider.removeEmptyDirectory(at: webdavURI(bookmark, "/empty/"))
        }
        if let raceError, case .unsupportedOperation(let message) = raceError {
            #expect(message == expectedMessage)
        } else {
            Issue.record("Expected unsupportedOperation for WebDAV removeEmptyDirectory(/empty/) with a new child, got \(String(describing: raceError))")
        }
        #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty)

        for path in ["/full/", "/gone/"] {
            RemoteMockURLProtocol.state.begin(handler)
            let error = await expectVFSError {
                try await harness.provider.removeEmptyDirectory(at: webdavURI(bookmark, path))
            }
            if let error, case .unsupportedOperation(let message) = error {
                #expect(message == expectedMessage)
            } else {
                Issue.record("Expected unsupportedOperation for WebDAV removeEmptyDirectory(\(path)), got \(String(describing: error))")
            }
            // Never a probe-then-DELETE pattern: zero requests, in particular zero DELETE.
            let requests = RemoteMockURLProtocol.state.recordedRequests()
            #expect(requests.isEmpty, "WebDAV removeEmptyDirectory(\(path)) must send zero requests: \(requests.map(\.method))")
        }
        // The concurrent child under `/empty/` and the existing child under `/full/` both survive.
        #expect(files.withValue { $0 }.contains("/empty/concurrent.txt"))
        #expect(files.withValue { $0 }.contains("/full/child.txt"))

        // Root is refused as well, still without any request.
        RemoteMockURLProtocol.state.begin(handler)
        let rootError = await expectVFSError { try await harness.provider.removeEmptyDirectory(at: webdavURI(bookmark, "/")) }
        if let rootError, case .unsupportedOperation = rootError {
            // expected
        } else {
            Issue.record("Expected unsupportedOperation for WebDAV root removal, got \(String(describing: rootError))")
        }
        #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty)
    }

    @Test("R2-01: S3 removeEmptyDirectory deletes only the exact folder marker and never children or the same-named object")
    func r2_01_s3RemoveEmptyDirectoryDeletesOnlyMarker() async throws {
        let bookmark = s3Bookmark()
        let handler: RemoteMockHandler = { request in
            if request.httpMethod == "DELETE" {
                return RemoteMockResponse(statusCode: 204)
            }
            guard request.httpMethod == "GET", remoteQueryValue(request, "list-type") == "2" else {
                return RemoteMockResponse(statusCode: 400)
            }
            let prefix = remoteQueryValue(request, "prefix") ?? ""
            let delimiter = remoteQueryValue(request, "delimiter")
            if delimiter == nil {
                switch prefix {
                case "empty/":
                    return RemoteMockResponse(xml: s3ListXML(objects: [("empty/", 0)]))
                case "full/":
                    return RemoteMockResponse(xml: s3ListXML(objects: [("full/", 0), ("full/child.txt", 3)]))
                case "onlychildren/":
                    return RemoteMockResponse(xml: s3ListXML(objects: [("onlychildren/child.txt", 3)]))
                case "foo/":
                    return RemoteMockResponse(xml: s3ListXML(objects: [("foo/", 0)]))
                default:
                    return RemoteMockResponse(xml: s3ListXML())
                }
            }
            if prefix.isEmpty, delimiter == "/" {
                // Root delimiter listing exposes the same-named object `foo` alongside prefix `foo/`.
                return RemoteMockResponse(xml: s3ListXML(objects: [("foo", 5)], commonPrefixes: ["foo/"]))
            }
            return RemoteMockResponse(xml: s3ListXML())
        }
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: handler
        )
        defer { harness.cleanup() }

        // Empty folder: list keys under `empty/` with delimiter nil, then DELETE only `/empty/`.
        try await harness.provider.removeEmptyDirectory(at: s3URI(bookmark, "/empty/"))
        var requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["GET", "DELETE"])
        #expect(requests[0].queryValue("prefix") == "empty/")
        #expect(requests[0].queryValue("delimiter") == nil)
        #expect(requests[1].path == "/empty/")

        // Non-empty folder: only the listing happens; neither the marker nor children are deleted.
        RemoteMockURLProtocol.state.begin(handler)
        let fullError = await expectVFSError {
            try await harness.provider.removeEmptyDirectory(at: s3URI(bookmark, "/full/"))
        }
        if let fullError, case .ioError(let message) = fullError {
            #expect(message.contains("目录非空"))
        } else {
            Issue.record("Expected VFSError.ioError for non-empty S3 prefix, got \(String(describing: fullError))")
        }
        requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["GET"])
        #expect(requests.allSatisfy { $0.method != "DELETE" })

        // Keys exist but the marker is missing: still non-empty -> refuse, no DELETE.
        RemoteMockURLProtocol.state.begin(handler)
        let onlyChildrenError = await expectVFSError {
            try await harness.provider.removeEmptyDirectory(at: s3URI(bookmark, "/onlychildren/"))
        }
        if let onlyChildrenError, case .ioError = onlyChildrenError {
            // expected
        } else {
            Issue.record("Expected VFSError.ioError for child-only prefix, got \(String(describing: onlyChildrenError))")
        }
        #expect(RemoteMockURLProtocol.state.recordedRequests().allSatisfy { $0.method != "DELETE" })

        // No keys at all: there is no stored folder -> notFound, no DELETE.
        RemoteMockURLProtocol.state.begin(handler)
        let missingError = await expectVFSError {
            try await harness.provider.removeEmptyDirectory(at: s3URI(bookmark, "/none/"))
        }
        if let missingError, case .notFound = missingError {
            // expected
        } else {
            Issue.record("Expected VFSError.notFound for absent S3 prefix, got \(String(describing: missingError))")
        }
        #expect(RemoteMockURLProtocol.state.recordedRequests().allSatisfy { $0.method != "DELETE" })

        // Folder `foo/` with same-named object `foo`: delete ONLY the exact marker `/foo/`, never `/foo`.
        RemoteMockURLProtocol.state.begin(handler)
        try await harness.provider.removeEmptyDirectory(at: s3URI(bookmark, "/foo/"))
        requests = RemoteMockURLProtocol.state.recordedRequests()
        let deletes = requests.filter { $0.method == "DELETE" }
        #expect(deletes.map(\.path) == ["/foo/"])
        #expect(!deletes.contains(where: { $0.path == "/foo" }))
        #expect(requests.filter { $0.method == "GET" }.allSatisfy { $0.queryValue("delimiter") == nil && $0.queryValue("prefix") == "foo/" })

        // A non-prefix path that resolves to the regular object `foo` is refused (never treated as a
        // folder, and nothing is deleted).
        RemoteMockURLProtocol.state.begin(handler)
        let objectError = await expectVFSError {
            try await harness.provider.removeEmptyDirectory(at: s3URI(bookmark, "/foo"))
        }
        if let objectError, case .notADirectory = objectError {
            // expected
        } else {
            Issue.record("Expected VFSError.notADirectory for S3 object foo, got \(String(describing: objectError))")
        }
        let objectRequests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(objectRequests.allSatisfy { $0.method != "DELETE" })
        #expect(objectRequests.allSatisfy { $0.queryValue("prefix") != "foo/" })
    }

    @Test("R2-01: SMB removeEmptyDirectory uses rmdir and maps errors back to the original remote URI")
    func r2_01_smbRemoveEmptyDirectoryUsesRmdir() async throws {
        let volumes = try makeTempDirectory("r2-01-smb")
        defer { try? FileManager.default.removeItem(at: volumes) }
        let fm = FileManager.default
        let shareRoot = volumes.appendingPathComponent("Public", isDirectory: true)
        let emptyDir = shareRoot.appendingPathComponent("empty", isDirectory: true)
        let fullDir = shareRoot.appendingPathComponent("full", isDirectory: true)
        try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: fullDir, withIntermediateDirectories: true)
        let child = fullDir.appendingPathComponent("child.txt")
        let childContent = Data("child".utf8)
        try childContent.write(to: child)

        let bookmark = smbShareBookmark(share: "Public", basePath: "/")
        let harness = try makeSMBProvider(bookmark: bookmark, volumesDirectory: volumes)
        defer { harness.cleanup() }
        let provider = harness.provider

        // Empty dir removed via local rmdir.
        try await provider.removeEmptyDirectory(at: smbURI(bookmark, "/empty"))
        #expect(!fm.fileExists(atPath: emptyDir.path))

        // Non-empty dir refused; its child is untouched.
        let fullError = await expectVFSError {
            try await provider.removeEmptyDirectory(at: smbURI(bookmark, "/full"))
        }
        if let fullError, case .ioError(let message) = fullError {
            #expect(message.contains("非空"))
        } else {
            Issue.record("Expected VFSError.ioError for non-empty SMB directory, got \(String(describing: fullError))")
        }
        #expect(fm.fileExists(atPath: fullDir.path))
        #expect(try Data(contentsOf: child) == childContent)

        // Missing dir -> notFound mapped to the SMB URI (not the local mount URL).
        let missingURI = smbURI(bookmark, "/missing")
        let missingError = await expectVFSError { try await provider.removeEmptyDirectory(at: missingURI) }
        if let missingError, case .notFound(let notFoundURI) = missingError {
            #expect(notFoundURI == missingURI)
        } else {
            Issue.record("Expected notFound(originalURI) for missing SMB directory, got \(String(describing: missingError))")
        }

        // Root share removal is refused without touching the mount.
        let rootError = await expectVFSError { try await provider.removeEmptyDirectory(at: smbURI(bookmark, "/")) }
        if let rootError, case .unsupportedOperation = rootError {
            // expected
        } else {
            Issue.record("Expected unsupportedOperation for SMB root removal, got \(String(describing: rootError))")
        }
        #expect(fm.fileExists(atPath: shareRoot.path))
    }

    // MARK: - R2-02: remote exclusive write

    @Test("R2-02: remote exclusive openWriteStream refuses an existing target before uploading")
    func r2_02_remoteExclusiveWriteRefusesExistingTarget() async throws {
        let bookmark = webdavBookmark()
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "PROPFIND" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 207, xml: webdavMultistatus("""
                <D:response><D:href>/docs/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                <D:response><D:href>/docs/existing.bin</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>4</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                """))
            }
        )
        defer { harness.cleanup() }

        let existing = webdavURI(bookmark, "/docs/existing.bin")
        let error = await expectVFSError {
            _ = try await harness.provider.openWriteStream(at: existing, expectedSize: 4, exclusive: true)
        }
        if let error, case .alreadyExists(let conflictURI) = error {
            #expect(conflictURI == existing)
        } else {
            Issue.record("Expected alreadyExists for exclusive WebDAV write, got \(String(describing: error))")
        }
        let methods = RemoteMockURLProtocol.state.recordedRequests().map(\.method)
        #expect(methods.allSatisfy { $0 == "PROPFIND" }, "exclusive refusal must not upload: \(methods)")
    }

    // MARK: - R3-02: WebDAV source cleanup preserves directories and concurrent new children

    @Test("R3-02: WebDAV directory move cleanup never DELETEs; a child appearing after the probe is preserved")
    func r3_02_webdavSourceCleanupPreservesDirectoryAndConcurrentChild() async throws {
        let bookmark = webdavBookmark()
        // Children currently under `/docs/dir/`. Starts empty; a new child is added right after the
        // depth-1 emptiness probe (exactly the window a PROPFIND-then-DELETE design would race in).
        let children = RemoteLockedBox<Set<String>>([])
        let handler: RemoteMockHandler = { request in
            let path = remoteRequestPath(request)
            switch request.httpMethod ?? "" {
            case "PROPFIND":
                if path == "/docs/" || path == "/docs" {
                    let xml = webdavMultistatus("""
                    <D:response><D:href>/docs/dir/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype><D:getetag>"dir-etag"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                    """)
                    return RemoteMockResponse(statusCode: 207, xml: xml)
                }
                if path == "/docs/dir/" || path == "/docs/dir" {
                    var responses = "<D:response><D:href>/docs/dir/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                    for child in children.withValue({ $0 }).sorted() {
                        responses += "<D:response><D:href>\(child)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>3</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                    }
                    // The concurrent writer publishes a new member right after the probe response.
                    _ = children.withValue { $0.insert("/docs/dir/new-child.txt") }
                    return RemoteMockResponse(
                        statusCode: 207,
                        xml: "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(responses)</D:multistatus>"
                    )
                }
                return RemoteMockResponse(statusCode: 404)
            case "DELETE":
                children.withValue { _ = $0.remove(path) }
                return RemoteMockResponse(statusCode: 204)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
        defer { harness.cleanup() }
        let provider = harness.provider
        let sourceRoot = webdavURI(bookmark, "/docs/dir")

        // Capture the strong directory identity the mover would have recorded at copy time.
        let sourceItem = try await provider.metadata(for: sourceRoot)
        #expect(sourceItem.fileIdentity == "webdav:\"dir-etag\"")
        #expect(sourceItem.fileIdentityStrength == .strong)
        let identity = CopiedMemberIdentity.capture(item: sourceItem)
        let manifest = CopiedTreeManifest.directory(children: [], rootIdentity: identity)

        let router = VFSRouter(registerDefaults: false)
        router.register(provider)
        let report = await SourceTreeCleaner.cleanup(sourceRoot: sourceRoot, manifest: manifest, router: router)

        // The new child (published after the probe, before any rmdir could run) survives, and the
        // directory itself is preserved because WebDAV refuses non-atomic removal.
        #expect(children.withValue { $0 }.contains("/docs/dir/new-child.txt"))
        #expect(report.rootRemoved == false)
        #expect(report.failures.isEmpty)
        #expect(report.onlyNewContentRemains)
        #expect(report.skippedMembers.count == 1)
        #expect(report.skippedMembers.first?.reason.contains("WebDAV 服务端不支持原子空目录删除") == true)
        let methods = RemoteMockURLProtocol.state.recordedRequests().map(\.method)
        #expect(methods.allSatisfy { $0 == "PROPFIND" }, "WebDAV cleanup must never DELETE: \(methods)")
    }

    // MARK: - R3-03: exclusive remote writes / moves

    @Test("R3-03: WebDAV exclusive PUT race returns 412 -> alreadyExists, preserves the racing target and cleans the temp file")
    func r3_03_webdavExclusivePutRace() async throws {
        let bookmark = webdavBookmark()
        let files = RemoteLockedBox<[String: Data]>(["/docs/other.txt": Data("other".utf8)])
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod ?? "" {
            case "PROPFIND":
                // The target is absent at every probe; `other.txt` only makes the listing realistic.
                return RemoteMockResponse(statusCode: 207, xml: webdavMultistatus("""
                <D:response><D:href>/docs/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                <D:response><D:href>/docs/other.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>5</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                """))
            case "PUT":
                // A competing writer creates the target after the last probe, before our PUT lands.
                files.withValue { $0["/docs/new.bin"] = Data("racing-writer".utf8) }
                return RemoteMockResponse(statusCode: 412)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
        defer { harness.cleanup() }

        let uri = webdavURI(bookmark, "/docs/new.bin")
        let error = await expectVFSError {
            let writer = try await harness.provider.openWriteStream(at: uri, expectedSize: 5, exclusive: true)
            try await writer.write(Data("hello".utf8))
            try await writer.close()
        }
        if let error, case .alreadyExists(let conflictURI) = error {
            #expect(conflictURI == uri)
        } else {
            Issue.record("Expected alreadyExists for racing WebDAV exclusive PUT, got \(String(describing: error))")
        }

        // Racing target is intact and the failed upload left no temp file behind.
        #expect(files.withValue { $0 }["/docs/new.bin"] == Data("racing-writer".utf8))
        let tempResidue = remoteUploadTempFileNames().filter { $0.contains("new.bin") }
        #expect(tempResidue.isEmpty, "failed exclusive PUT must clean its temp file: \(tempResidue)")

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let methods = requests.map(\.method)
        #expect(!methods.contains("DELETE"))
        #expect(requests.allSatisfy { $0.method == "PROPFIND" || $0.method == "PUT" }, "\(methods)")
        let puts = requests.filter { $0.method == "PUT" }
        #expect(puts.count == 1)
        let put = try #require(puts.first)
        #expect(put.path == "/docs/new.bin")
        #expect(put.header("If-None-Match") == "*")
    }

    @Test("R3-03: WebDAV exclusive PUT success sends If-None-Match: * and preserves the target")
    func r3_03_webdavExclusivePutSuccessSendsConditionalHeader() async throws {
        let bookmark = webdavBookmark()
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod ?? "" {
            case "PROPFIND":
                return RemoteMockResponse(statusCode: 207, xml: webdavMultistatus("""
                <D:response><D:href>/docs/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                """))
            case "PUT":
                return RemoteMockResponse(statusCode: 201)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
        defer { harness.cleanup() }

        let uri = webdavURI(bookmark, "/docs/upload.bin")
        let writer = try await harness.provider.openWriteStream(at: uri, expectedSize: 4, exclusive: true)
        try await writer.write(Data("data".utf8))
        try await writer.close()

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let puts = requests.filter { $0.method == "PUT" }
        #expect(puts.count == 1)
        #expect(puts.first?.header("If-None-Match") == "*")
        #expect(requests.allSatisfy { $0.method == "PROPFIND" || $0.method == "PUT" })
        #expect(remoteUploadTempFileNames().filter { $0.contains("upload.bin") }.isEmpty)
    }

    @Test("R3-03: WebDAV exclusive MOVE race (412/409) maps to alreadyExists, keeps source and racing target, no DELETE")
    func r3_03_webdavExclusiveMoveConflict() async throws {
        for status in [412, 409] {
            let bookmark = webdavBookmark()
            let files = RemoteLockedBox<[String: Data]>(["/docs/a.txt": Data("source-a".utf8)])
            let handler: RemoteMockHandler = { request in
                switch request.httpMethod ?? "" {
                case "PROPFIND":
                    let entries = files.withValue { $0 }.keys.sorted()
                    var responses = "<D:response><D:href>/docs/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                    for entry in entries {
                        responses += "<D:response><D:href>\(entry)</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>8</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
                    }
                    return RemoteMockResponse(
                        statusCode: 207,
                        xml: "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">\(responses)</D:multistatus>"
                    )
                case "MOVE":
                    // A racing writer publishes the destination right before our MOVE is applied.
                    files.withValue { $0["/docs/b.txt"] = Data("racing-target".utf8) }
                    return RemoteMockResponse(statusCode: status)
                case "DELETE":
                    files.withValue { _ = $0.removeValue(forKey: remoteRequestPath(request)) }
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
            let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
            defer { harness.cleanup() }

            let source = webdavURI(bookmark, "/docs/a.txt")
            let destination = webdavURI(bookmark, "/docs/b.txt")
            let error = await expectVFSError {
                try await harness.provider.moveExclusive(from: source, to: destination)
            }
            if let error, case .alreadyExists(let conflictURI) = error {
                #expect(conflictURI == destination, "HTTP \(status) must report the destination")
            } else {
                Issue.record("Expected alreadyExists for WebDAV exclusive MOVE HTTP \(status), got \(String(describing: error))")
            }

            // Source untouched; racing destination preserved; no DELETE side effect.
            #expect(files.withValue { $0 }["/docs/a.txt"] == Data("source-a".utf8))
            #expect(files.withValue { $0 }["/docs/b.txt"] == Data("racing-target".utf8))
            let requests = RemoteMockURLProtocol.state.recordedRequests()
            #expect(requests.allSatisfy { $0.method == "PROPFIND" || $0.method == "MOVE" })
            let move = try #require(requests.first(where: { $0.method == "MOVE" }))
            #expect(move.header("Overwrite") == "F")
            #expect(move.header("Destination") == "http://webdav.mock/docs/b.txt")
        }
    }

    @Test("R3-03: SFTP exclusive write and exclusive move throw unsupportedOperation with zero requests; plain move still renames")
    func r3_03_sftpExclusiveOperationsRefused() async throws {
        let bookmark = sftpBookmark(host: "sftp-r3-03.mock")
        let (store, storeDirectory) = try makeRemoteBookmarkStore([bookmark])
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let commands = RemoteLockedBox<[[String]]>([])
        let provider = RemoteFileProvider(
            scheme: .sftp,
            bookmarkStore: store,
            sftpBatchExecutor: { _, batch in
                commands.withValue { $0.append(batch) }
                return ""
            }
        )

        // Exclusive write: refused before any probe/upload (`put` would overwrite).
        let writeError = await expectVFSError {
            _ = try await provider.openWriteStream(at: sftpURI(bookmark, "/docs/new.txt"), expectedSize: 5, exclusive: true)
        }
        if let writeError, case .unsupportedOperation(let message) = writeError {
            #expect(message.contains("SFTP 无法原子保证独占写入"))
            #expect(message.contains("put 会覆盖已有目标"))
        } else {
            Issue.record("Expected unsupportedOperation for SFTP exclusive write, got \(String(describing: writeError))")
        }
        #expect(commands.withValue { $0.isEmpty })

        // Exclusive move: refused before probing the destination or sending `rename`.
        let moveError = await expectVFSError {
            try await provider.moveExclusive(
                from: sftpURI(bookmark, "/docs/a.txt"),
                to: sftpURI(bookmark, "/docs/b.txt")
            )
        }
        if let moveError, case .unsupportedOperation(let message) = moveError {
            #expect(message.contains("SFTP 协议不支持原子独占提交"))
        } else {
            Issue.record("Expected unsupportedOperation for SFTP exclusive move, got \(String(describing: moveError))")
        }
        #expect(commands.withValue { $0.isEmpty })

        // R3-05: the new-file primitive must not silently fall back to an overwrite-capable SFTP
        // upload on the real provider either; it surfaces the exclusive refusal.
        let createError = await expectVFSError {
            try await provider.createFileExclusive(
                at: sftpURI(bookmark, "/docs/created.txt"),
                contents: Data("new".utf8)
            )
        }
        if let createError, case .unsupportedOperation(let message) = createError {
            #expect(message.contains("SFTP 无法原子保证独占写入"))
        } else {
            Issue.record("Expected unsupportedOperation for SFTP createFileExclusive, got \(String(describing: createError))")
        }
        #expect(commands.withValue { $0.isEmpty })

        // R4-06: plain destructive SFTP `move` is refused too (no source delete / rename command).
        let plainMoveError = await expectVFSError {
            try await provider.move(
                from: sftpURI(bookmark, "/docs/a.txt"),
                to: sftpURI(bookmark, "/docs/b.txt")
            )
        }
        if let plainMoveError, case .unsupportedOperation(let message) = plainMoveError {
            #expect(message.contains("SFTP 协议不支持原子独占提交"))
        } else {
            Issue.record("Expected unsupportedOperation for SFTP plain move, got \(String(describing: plainMoveError))")
        }
        #expect(commands.withValue { $0.isEmpty })
    }

    @Test("R3-03: S3 exclusive PUT race (412/409) fails with alreadyExists, signs If-None-Match, preserves the target and cleans temp")
    func r3_03_s3ExclusivePutRace() async throws {
        for status in [412, 409] {
            let bookmark = s3Bookmark()
            let secret = "SECRETKEY"
            let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
            let payload = Data("hello".utf8)
            let racingContent = Data("racing-\(status)".utf8)
            let fake = RemoteS3Fake(
                racingKeys: ["uploads/new.bin"],
                racingContent: racingContent,
                preconditionStatusCode: status
            )
            let harness = try makeRemoteMockProvider(
                scheme: .s3,
                bookmarks: [bookmark],
                secret: secret,
                signingDate: fixedDate,
                handler: fake.handler()
            )
            defer { harness.cleanup() }

            let uri = s3URI(bookmark, "/uploads/new.bin")
            let error = await expectVFSError {
                let writer = try await harness.provider.openWriteStream(at: uri, expectedSize: Int64(payload.count), exclusive: true)
                try await writer.write(payload)
                try await writer.close()
            }
            if let error, case .alreadyExists(let conflictURI) = error {
                #expect(conflictURI == uri, "HTTP \(status) must report the target URI")
            } else {
                Issue.record("Expected alreadyExists for S3 exclusive PUT HTTP \(status), got \(String(describing: error))")
            }

            // Racing target preserved; no temp upload residue.
            #expect(fake.snapshot()["uploads/new.bin"] == racingContent)
            #expect(remoteUploadTempFileNames().filter { $0.contains("new.bin") }.isEmpty)

            let requests = RemoteMockURLProtocol.state.recordedRequests()
            #expect(requests.allSatisfy { $0.method == "GET" || $0.method == "PUT" }, "\(requests.map(\.method))")
            let puts = requests.filter { $0.method == "PUT" }
            #expect(puts.count == 1)
            let put = try #require(puts.first)
            #expect(put.path == "/uploads/new.bin")
            #expect(put.header("If-None-Match") == "*")
            // The conditional header must be covered by the SigV4 signature.
            #expect(remoteAuthorizationSignedHeaders(put).contains("if-none-match"))
            var recomputed = URLRequest(url: put.url)
            recomputed.httpMethod = "PUT"
            recomputed.setValue("*", forHTTPHeaderField: "If-None-Match")
            AWSSigV4Signer.sign(
                request: &recomputed,
                accessKey: "AKIAEXAMPLE",
                secretKey: secret,
                region: "us-east-1",
                service: "s3",
                payloadHash: sha256Hex(payload),
                date: fixedDate
            )
            #expect(put.header("Authorization") == recomputed.value(forHTTPHeaderField: "Authorization"))
        }
    }

    @Test("R3-03: S3 exclusive object move CopyObject race (412/409) maps to alreadyExists, signs If-None-Match, keeps source and target")
    func r3_03_s3ExclusiveObjectMoveConflict() async throws {
        for status in [412, 409] {
            let bookmark = s3Bookmark()
            let fake = RemoteS3Fake(
                objects: ["foo": Data("source".utf8)],
                racingKeys: ["baz"],
                racingContent: Data("racing-target".utf8),
                preconditionStatusCode: status
            )
            let harness = try makeRemoteMockProvider(
                scheme: .s3,
                bookmarks: [bookmark],
                secret: "SECRETKEY",
                handler: fake.handler()
            )
            defer { harness.cleanup() }

            let source = s3URI(bookmark, "/foo")
            let destination = s3URI(bookmark, "/baz")
            let error = await expectVFSError {
                try await harness.provider.moveExclusive(from: source, to: destination)
            }
            if let error, case .alreadyExists(let conflictURI) = error {
                #expect(conflictURI == destination, "HTTP \(status) must report the destination key")
            } else {
                Issue.record("Expected alreadyExists for S3 exclusive move HTTP \(status), got \(String(describing: error))")
            }

            let snapshot = fake.snapshot()
            #expect(snapshot["foo"] == Data("source".utf8), "source must stay intact on CopyObject conflict")
            #expect(snapshot["baz"] == Data("racing-target".utf8), "racing target must not be overwritten")

            let requests = RemoteMockURLProtocol.state.recordedRequests()
            #expect(!requests.contains(where: { $0.method == "DELETE" }), "conflict must not delete the source")
            let copy = try #require(requests.first(where: { $0.method == "PUT" }))
            #expect(copy.path == "/baz")
            #expect(copy.header("x-amz-copy-source") == "/bucket/foo")
            #expect(copy.header("If-None-Match") == "*")
            #expect(remoteAuthorizationSignedHeaders(copy).contains("if-none-match"))
        }
    }

    @Test("R3-03: S3 exclusive folder move adds signed If-None-Match: * to every CopyObject")
    func r3_03_s3ExclusivePrefixMoveSignsEveryCopy() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(objects: [
            "foo/": Data(),
            "foo/a.txt": Data("a".utf8),
            "foo/b.txt": Data("b".utf8)
        ])
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        try await harness.provider.moveExclusive(
            from: s3URI(bookmark, "/foo/"),
            to: s3URI(bookmark, "/bar/")
        )

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let copies = requests.filter { $0.method == "PUT" }
        #expect(copies.count == 3)
        #expect(copies.allSatisfy { $0.header("If-None-Match") == "*" })
        #expect(copies.allSatisfy { remoteAuthorizationSignedHeaders($0).contains("if-none-match") })
        #expect(Set(fake.keys()) == ["bar/", "bar/a.txt", "bar/b.txt"])
        #expect(!requests.contains(where: { $0.method == "DELETE" && $0.path.hasPrefix("/bar") }))
    }

    @Test("R3-03: S3 exclusive folder move conflict (412) maps to alreadyExists, rolls back nothing and preserves source/target")
    func r3_03_s3ExclusivePrefixMoveConflict() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: ["foo/": Data(), "foo/a.txt": Data("a".utf8)],
            racingKeys: ["bar/"],
            racingContent: Data("racing-bar".utf8),
            preconditionStatusCode: 412
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        let destination = s3URI(bookmark, "/bar/")
        let error = await expectVFSError {
            try await harness.provider.moveExclusive(from: s3URI(bookmark, "/foo/"), to: destination)
        }
        if let error, case .alreadyExists(let conflictURI) = error {
            #expect(conflictURI == destination)
        } else {
            Issue.record("Expected alreadyExists for S3 exclusive folder move conflict, got \(String(describing: error))")
        }
        let snapshot = fake.snapshot()
        #expect(snapshot["bar/"] == Data("racing-bar".utf8))
        #expect(snapshot["foo/"] == Data())
        #expect(snapshot["foo/a.txt"] == Data("a".utf8))
        // No child was copied because the first exclusive copy failed; no DELETE was issued.
        #expect(snapshot["bar/a.txt"] == nil)
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(!requests.contains(where: { $0.method == "DELETE" }))
    }

    // MARK: - R3-06: remote identity strength & conditional delete

    @Test("R3-06: S3 conditional delete sends signed If-Match with the expected ETag and deletes exactly that object")
    func r3_06_s3ConditionalDeleteSuccess() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: ["docs/a.txt": Data("a".utf8)],
            etags: ["docs/a.txt": "etag-1"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        let uri = s3URI(bookmark, "/docs/a.txt")
        try await harness.provider.deletePermanentlyIfMatches(at: uri, expectedIdentity: "s3:etag-1")

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["DELETE"], "conditional delete must not probe/list first")
        let delete = try #require(requests.first)
        #expect(delete.path == "/docs/a.txt")
        #expect(delete.header("If-Match") == "\"etag-1\"")
        #expect(remoteAuthorizationSignedHeaders(delete).contains("if-match"))
        #expect(fake.snapshot()["docs/a.txt"] == nil)
    }

    @Test("R3-06: S3 conditional delete 412/409 throws identityMismatch and leaves the object untouched")
    func r3_06_s3ConditionalDeleteMismatch() async throws {
        for status in [412, 409] {
            let bookmark = s3Bookmark()
            let fake = RemoteS3Fake(
                objects: ["docs/a.txt": Data("current".utf8)],
                etags: ["docs/a.txt": "etag-2"],
                preconditionStatusCode: status
            )
            let harness = try makeRemoteMockProvider(
                scheme: .s3,
                bookmarks: [bookmark],
                secret: "SECRETKEY",
                handler: fake.handler()
            )
            defer { harness.cleanup() }

            let uri = s3URI(bookmark, "/docs/a.txt")
            let error = await expectVFSError {
                try await harness.provider.deletePermanentlyIfMatches(at: uri, expectedIdentity: "s3:etag-1")
            }
            if let error, case .identityMismatch(let mismatchURI) = error {
                #expect(mismatchURI == uri)
            } else {
                Issue.record("Expected identityMismatch for S3 conditional delete HTTP \(status), got \(String(describing: error))")
            }
            #expect(fake.snapshot()["docs/a.txt"] == Data("current".utf8), "changed object must survive")
            let requests = RemoteMockURLProtocol.state.recordedRequests()
            #expect(requests.map(\.method) == ["DELETE"])
            #expect(requests.first?.header("If-Match") == "\"etag-1\"")
        }
    }

    @Test("R3-06: S3 fallback (non-ETag) identity is never sent as If-Match; probe refuses weak identity")
    func r3_06_s3ConditionalDeleteFallbackProbesAndRefusesWeak() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: ["docs/a.txt": Data("a".utf8)],
            etags: ["docs/a.txt": "etag-1"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        let uri = s3URI(bookmark, "/docs/a.txt")
        let expectedFallback = "s3:1704164645.0:1"
        let error = await expectVFSError {
            try await harness.provider.deletePermanentlyIfMatches(at: uri, expectedIdentity: expectedFallback)
        }
        if let error, case .identityMismatch(let mismatchURI) = error {
            #expect(mismatchURI == uri)
        } else {
            Issue.record("Expected identityMismatch for weak S3 fallback conditional delete, got \(String(describing: error))")
        }
        #expect(fake.snapshot()["docs/a.txt"] == Data("a".utf8))
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(!requests.contains(where: { $0.method == "DELETE" }), "fallback token must not be sent as If-Match")
        #expect(requests.allSatisfy { $0.method == "GET" })
    }

    @Test("R3-06: WebDAV conditional delete sends quoted If-Match and maps 412/409 to identityMismatch")
    func r3_06_webdavConditionalDelete() async throws {
        let bookmark = webdavBookmark()
        let files = RemoteLockedBox<[String: (data: Data, etag: String)]>([
            "/docs/a.txt": (Data("a".utf8), "etag-1"),
            "/docs/q.txt": (Data("q".utf8), "etag-q")
        ])
        let handler: RemoteMockHandler = { request in
            let path = remoteRequestPath(request)
            switch request.httpMethod ?? "" {
            case "DELETE":
                guard let entry = files.withValue({ $0[path] }) else { return RemoteMockResponse(statusCode: 404) }
                guard remoteHeader(request, "If-Match") == "\"\(entry.etag)\"" else {
                    return RemoteMockResponse(statusCode: 412)
                }
                files.withValue { _ = $0.removeValue(forKey: path) }
                return RemoteMockResponse(statusCode: 204)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
        defer { harness.cleanup() }

        // Unquoted server ETag in the identity -> quoted If-Match; already-quoted stays as-is.
        try await harness.provider.deletePermanentlyIfMatches(
            at: webdavURI(bookmark, "/docs/a.txt"),
            expectedIdentity: "webdav:etag-1"
        )
        try await harness.provider.deletePermanentlyIfMatches(
            at: webdavURI(bookmark, "/docs/q.txt"),
            expectedIdentity: "webdav:\"etag-q\""
        )
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["DELETE", "DELETE"], "conditional delete must not probe first")
        #expect(requests[0].path == "/docs/a.txt")
        #expect(requests[0].header("If-Match") == "\"etag-1\"")
        #expect(requests[1].path == "/docs/q.txt")
        #expect(requests[1].header("If-Match") == "\"etag-q\"")
        #expect(files.withValue { $0 }.isEmpty)

        // 412/409 from the precondition -> identityMismatch, object remains, no probe request.
        for status in [412, 409] {
            let conflictFiles = RemoteLockedBox<[String: (data: Data, etag: String)]>([
                "/docs/a.txt": (Data("changed".utf8), "etag-2")
            ])
            let conflictHandler: RemoteMockHandler = { request in
                let path = remoteRequestPath(request)
                switch request.httpMethod ?? "" {
                case "DELETE":
                    guard let entry = conflictFiles.withValue({ $0[path] }) else { return RemoteMockResponse(statusCode: 404) }
                    guard remoteHeader(request, "If-Match") == "\"\(entry.etag)\"" else {
                        return RemoteMockResponse(statusCode: status)
                    }
                    conflictFiles.withValue { _ = $0.removeValue(forKey: path) }
                    return RemoteMockResponse(statusCode: 204)
                default:
                    return RemoteMockResponse(statusCode: 400)
                }
            }
            RemoteMockURLProtocol.state.begin(conflictHandler)
            let uri = webdavURI(bookmark, "/docs/a.txt")
            let error = await expectVFSError {
                try await harness.provider.deletePermanentlyIfMatches(at: uri, expectedIdentity: "webdav:etag-1")
            }
            if let error, case .identityMismatch(let mismatchURI) = error {
                #expect(mismatchURI == uri)
            } else {
                Issue.record("Expected identityMismatch for WebDAV conditional delete HTTP \(status), got \(String(describing: error))")
            }
            #expect(conflictFiles.withValue { $0 }["/docs/a.txt"]?.data == Data("changed".utf8))
            let issued = RemoteMockURLProtocol.state.recordedRequests()
            #expect(issued.map(\.method) == ["DELETE"])
            #expect(issued.first?.header("If-Match") == "\"etag-1\"")
        }
    }

    @Test("R3-06: WebDAV non-ETag identity falls back to probe+delete and refuses a weak/changed token without DELETE")
    func r3_06_webdavConditionalDeleteFallbackProbes() async throws {
        let bookmark = webdavBookmark()
        let handler: RemoteMockHandler = { request in
            guard request.httpMethod == "PROPFIND" else {
                return RemoteMockResponse(statusCode: 400)
            }
            return RemoteMockResponse(statusCode: 207, xml: webdavMultistatus("""
            <D:response><D:href>/docs/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
            <D:response><D:href>/docs/a.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>1</D:getcontentlength><D:getlastmodified>Tue, 02 Jan 2024 03:04:05 GMT</D:getlastmodified><D:getetag>etag-1</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
            """))
        }
        let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
        defer { harness.cleanup() }

        let uri = webdavURI(bookmark, "/docs/a.txt")
        // A fallback `webdav:<mtime>:<size>` token (and a foreign token) must take the probe path;
        // the probed item is strong ETag-based but does not match, so it is preserved.
        for expected in ["webdav:1704164645.0:1", "foreign:token"] {
            let error = await expectVFSError {
                try await harness.provider.deletePermanentlyIfMatches(at: uri, expectedIdentity: expected)
            }
            if let error, case .identityMismatch(let mismatchURI) = error {
                #expect(mismatchURI == uri)
            } else {
                Issue.record("Expected identityMismatch for fallback WebDAV token \(expected), got \(String(describing: error))")
            }
        }
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.allSatisfy { $0.method == "PROPFIND" }, "fallback tokens must never be sent as If-Match: \(requests.map(\.method))")
        #expect(requests.count == 2)
    }

    @Test("R3-06: SMB conditional delete probes the local strong token and refuses on mismatch; SFTP weak identity is refused")
    func r3_06_smbAndSFTPConditionalDeleteUseProbe() async throws {
        // SMB: local identity token is strong and remapped to the remote URI.
        let volumes = try makeTempDirectory("r3-06-smb")
        defer { try? FileManager.default.removeItem(at: volumes) }
        let fm = FileManager.default
        let shareRoot = volumes.appendingPathComponent("Public", isDirectory: true)
        try fm.createDirectory(at: shareRoot, withIntermediateDirectories: true)
        let fileURL = shareRoot.appendingPathComponent("a.txt")
        try Data("smb-content".utf8).write(to: fileURL)
        let smbBookmark = smbShareBookmark(share: "Public", basePath: "/")
        let smbHarness = try makeSMBProvider(bookmark: smbBookmark, volumesDirectory: volumes)
        defer { smbHarness.cleanup() }
        let smbURI = smbURI(smbBookmark, "/a.txt")
        let smbItem = try await smbHarness.provider.metadata(for: smbURI)
        let strongToken = try #require(smbItem.fileIdentity)
        #expect(smbItem.fileIdentityStrength == .strong)
        #expect(smbItem.effectiveIdentityStrength == .strong)

        let mismatch = await expectVFSError {
            try await smbHarness.provider.deletePermanentlyIfMatches(at: smbURI, expectedIdentity: "local:0:0:0")
        }
        if let mismatch, case .identityMismatch(let mismatchURI) = mismatch {
            #expect(mismatchURI == smbURI)
        } else {
            Issue.record("Expected identityMismatch for SMB conditional delete with wrong token, got \(String(describing: mismatch))")
        }
        #expect(fm.fileExists(atPath: fileURL.path))

        try await smbHarness.provider.deletePermanentlyIfMatches(at: smbURI, expectedIdentity: strongToken)
        #expect(!fm.fileExists(atPath: fileURL.path))

        // SFTP: the mtime+size identity is weak, so the default probe+delete refuses even when the
        // token matches; no `rm` is ever sent.
        let sftpBookmark = sftpBookmark(host: "sftp-r3-06.mock")
        let (store, storeDirectory) = try makeRemoteBookmarkStore([sftpBookmark])
        defer { try? FileManager.default.removeItem(at: storeDirectory) }
        let commands = RemoteLockedBox<[[String]]>([])
        let sftpProvider = RemoteFileProvider(
            scheme: .sftp,
            bookmarkStore: store,
            sftpBatchExecutor: { _, batch in
                commands.withValue { $0.append(batch) }
                if batch.first?.hasPrefix("ls ") == true {
                    return "-rw-r--r--    1 alice staff       12 Jan  2 12:34 a.txt\n"
                }
                return ""
            }
        )
        let sftpURI = sftpURI(sftpBookmark, "/docs/a.txt")
        let sftpError = await expectVFSError {
            try await sftpProvider.deletePermanentlyIfMatches(at: sftpURI, expectedIdentity: "sftp:Jan 2 12:34:12")
        }
        if let sftpError, case .identityMismatch(let mismatchURI) = sftpError {
            #expect(mismatchURI == sftpURI)
        } else {
            Issue.record("Expected identityMismatch for weak SFTP conditional delete, got \(String(describing: sftpError))")
        }
        let issued = commands.withValue { $0 }
        #expect(issued.count == 1)
        #expect(issued.first?.first?.hasPrefix("ls -la ") == true)
        #expect(issued.flatMap { $0 }.allSatisfy { !$0.hasPrefix("rm ") })
    }

    // MARK: - R3-09: strict WebDAV 207 parsing

    @Test("R3-09: WebDAV multi-status status parser accepts only strict HTTP status lines")
    func r3_09_webDAVStatusStrictRegex() {
        let valid: [(String, Int)] = [
            ("HTTP/1.1 200 OK", 200),
            ("HTTP/1.1 201 Created", 201),
            ("HTTP/1.1 204 No Content", 204),
            ("HTTP/1.1 403 Forbidden", 403),
            ("HTTP/1.1 423 Locked", 423),
            ("HTTP/1.1 500 Internal Server Error", 500),
            ("HTTP/2 207 Multi-Status", 207),
            ("HTTP/1.0 200 OK", 200),
            ("HTTP/1.1 200", 200),
            ("  HTTP/1.1 200 OK  ", 200)
        ]
        for (text, code) in valid {
            #expect(WebDAVMultiStatusParser.statusCode(from: text) == code, "expected valid status: \(text)")
        }
        let invalid = [
            "operation 200 completed",
            "200",
            "200 OK",
            "status=200",
            "HTTP/1.1 200OK",
            "HTTP/1.1 600 Weird",
            "HTTP/1.1 099 Tiny",
            "HTTP/1.1 99 Short",
            "HTTP/1.1 20",
            "HTTP/1.1 2000 OK",
            "HTTP/1.1 ???",
            "HTTP/1.1",
            "http/1.1 200 OK",
            "X-HTTP/1.1 200 OK",
            "text HTTP/1.1 200 OK"
        ]
        for text in invalid {
            #expect(WebDAVMultiStatusParser.statusCode(from: text) == nil, "expected invalid status: \(text)")
        }
    }

    @Test("R3-09: mutation 207 with two propstats (one 200, one missing status) fails")
    func r3_09_mutationMultiStatusPropstatMissingStatusFails() async throws {
        let bookmark = webdavBookmark()
        let body = webdavMultistatus("""
        <D:response><D:href>/docs/a.txt</D:href><D:propstat><D:prop/><D:status>HTTP/1.1 200 OK</D:status></D:propstat><D:propstat><D:prop/></D:propstat></D:response>
        """)
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 207, xml: body)
            }
        )
        defer { harness.cleanup() }

        let error = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs/a.txt"))
        }
        let message = expectRemoteError(error)
        #expect(message?.contains("/docs/a.txt") == true)
        #expect(message?.contains("缺少 HTTP 状态码") == true)
        #expect(message?.contains("WebDAV 批量操作部分失败") == true)

        let entries = try WebDAVMultiStatusParser.parse(data: Data(body.utf8))
        #expect(entries == [
            WebDAVMultiStatusEntry(
                href: "/docs/a.txt",
                topLevelStatus: nil,
                propstatStatuses: [200],
                hasUnparsableStatus: false,
                hasMissingPropstatStatus: true
            )
        ])
        #expect(entries.first?.collectedStatuses == [200])
    }

    @Test("R3-09: non-HTTP status text containing 200 is unparsable and fails the mutation")
    func r3_09_mutationMultiStatusTextContaining200Fails() async throws {
        let bookmark = webdavBookmark()
        let body = webdavMultistatus("""
        <D:response><D:href>/docs/a.txt</D:href><D:status>operation 200 completed</D:status></D:response>
        """)
        let harness = try makeRemoteMockProvider(
            scheme: .webdav,
            bookmarks: [bookmark],
            handler: { request in
                guard request.httpMethod == "DELETE" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: 207, xml: body)
            }
        )
        defer { harness.cleanup() }

        let error = await expectVFSError {
            try await harness.provider.deletePermanently(itemAt: webdavURI(bookmark, "/docs/a.txt"))
        }
        let message = expectRemoteError(error)
        #expect(message?.contains("/docs/a.txt") == true)
        #expect(message?.contains("无法解析的 HTTP 状态码") == true)

        let entries = try WebDAVMultiStatusParser.parse(data: Data(body.utf8))
        #expect(entries == [
            WebDAVMultiStatusEntry(
                href: "/docs/a.txt",
                topLevelStatus: nil,
                propstatStatuses: [],
                hasUnparsableStatus: true,
                hasMissingPropstatStatus: false
            )
        ])
        #expect(entries.first?.collectedStatuses.isEmpty == true)
    }

    // MARK: - R3-11: S3 prefix/object move partial structured errors

    @Test("R3-11: S3 prefix move failing on the 2nd source delete throws S3PrefixMovePartialError with intact destination copies")
    func r3_11_s3PrefixMoveDeletePhaseFailureThrowsStructuredError() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("a".utf8),
                "foo/b.txt": Data("b".utf8),
                "foo/sub/c.txt": Data("c".utf8)
            ],
            deleteFailureKeys: ["foo/b.txt"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        let uri = { (path: String) in self.s3URI(bookmark, path) }
        let expectedCopied = [
            S3ObjectMoveRecord(source: uri("/foo/"), destination: uri("/bar/")),
            S3ObjectMoveRecord(source: uri("/foo/a.txt"), destination: uri("/bar/a.txt")),
            S3ObjectMoveRecord(source: uri("/foo/b.txt"), destination: uri("/bar/b.txt")),
            S3ObjectMoveRecord(source: uri("/foo/sub/c.txt"), destination: uri("/bar/sub/c.txt"))
        ]
        do {
            try await harness.provider.move(from: uri("/foo/"), to: uri("/bar/"))
            Issue.record("Expected S3PrefixMovePartialError, but the move succeeded")
        } catch let partial as S3PrefixMovePartialError {
            #expect(partial.sourcePrefix == uri("/foo/"))
            #expect(partial.destinationPrefix == uri("/bar/"))
            #expect(partial.copiedObjects == expectedCopied)
            #expect(partial.deletedSourceObjects == [uri("/foo/a.txt")])
            #expect(partial.underlyingDescription.contains("HTTP 500"))
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(type(of: error)): \(error)")
        }

        // Destination copies are NOT rolled back; the source is partially deleted (first key gone,
        // the failing key and the remaining keys still present).
        let snapshot = fake.snapshot()
        #expect(snapshot["bar/"] == Data())
        #expect(snapshot["bar/a.txt"] == Data("a".utf8))
        #expect(snapshot["bar/b.txt"] == Data("b".utf8))
        #expect(snapshot["bar/sub/c.txt"] == Data("c".utf8))
        #expect(snapshot["foo/a.txt"] == nil)
        #expect(snapshot["foo/b.txt"] == Data("b".utf8))
        #expect(snapshot["foo/sub/c.txt"] == Data("c".utf8))
        #expect(snapshot["foo/"] == Data())
        let deletePaths = RemoteMockURLProtocol.state.recordedRequests()
            .filter { $0.method == "DELETE" }
            .map(\.path)
        #expect(deletePaths == ["/foo/a.txt", "/foo/b.txt"])
    }

    @Test("R3-11: S3 prefix move copy-phase failure rolls back copied destinations and rethrows the original error")
    func r3_11_s3PrefixMoveCopyFailureRollsBack() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("a".utf8),
                "foo/b.txt": Data("b".utf8)
            ],
            copyFailureKeys: ["bar/b.txt"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        let error = await expectVFSError {
            try await harness.provider.move(from: s3URI(bookmark, "/foo/"), to: s3URI(bookmark, "/bar/"))
        }
        let message = expectRemoteError(error)
        #expect(message?.contains("HTTP 500") == true, "fully rolled-back copy failure rethrows the original error")

        // Rollback removed the copies made before the failure; the source is untouched.
        let snapshot = fake.snapshot()
        #expect(Set(snapshot.keys) == ["foo/", "foo/a.txt", "foo/b.txt"])
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let deletePaths = requests.filter { $0.method == "DELETE" }.map(\.path)
        #expect(Set(deletePaths) == ["/bar/", "/bar/a.txt"])
        #expect(deletePaths.allSatisfy { $0.hasPrefix("/bar") })
    }

    @Test("R3-11: S3 prefix move copy-phase rollback failure reports leftover copies in S3PrefixMovePartialError")
    func r3_11_s3PrefixMoveRollbackFailureReportsRemainingCopies() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/a.txt": Data("a".utf8),
                "foo/b.txt": Data("b".utf8)
            ],
            copyFailureKeys: ["bar/b.txt"],
            deleteFailureKeys: ["bar/a.txt"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        let uri = { (path: String) in self.s3URI(bookmark, path) }
        do {
            try await harness.provider.move(from: uri("/foo/"), to: uri("/bar/"))
            Issue.record("Expected S3PrefixMovePartialError, but the move succeeded")
        } catch let partial as S3PrefixMovePartialError {
            #expect(partial.sourcePrefix == uri("/foo/"))
            #expect(partial.destinationPrefix == uri("/bar/"))
            #expect(partial.copiedObjects == [
                S3ObjectMoveRecord(source: uri("/foo/a.txt"), destination: uri("/bar/a.txt"))
            ])
            #expect(partial.deletedSourceObjects.isEmpty)
            #expect(partial.underlyingDescription.contains("HTTP 500"))
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(type(of: error)): \(error)")
        }

        let snapshot = fake.snapshot()
        // The destination copy whose rollback delete failed is reported and left in place.
        #expect(snapshot["bar/a.txt"] == Data("a".utf8))
        #expect(snapshot["bar/b.txt"] == nil)
        #expect(snapshot["foo/a.txt"] == Data("a".utf8))
        #expect(snapshot["foo/b.txt"] == Data("b".utf8))
    }

    @Test("R3-11: S3 object move whose source DELETE fails throws S3PrefixMovePartialError and keeps both objects")
    func r3_11_s3ObjectMoveDeleteFailureThrowsStructuredError() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: ["foo": Data("source".utf8)],
            deleteFailureKeys: ["foo"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        let source = s3URI(bookmark, "/foo")
        let destination = s3URI(bookmark, "/baz")
        do {
            try await harness.provider.move(from: source, to: destination)
            Issue.record("Expected S3PrefixMovePartialError, but the move succeeded")
        } catch let partial as S3PrefixMovePartialError {
            #expect(partial.sourcePrefix == source)
            #expect(partial.destinationPrefix == destination)
            #expect(partial.copiedObjects == [S3ObjectMoveRecord(source: source, destination: destination)])
            #expect(partial.deletedSourceObjects.isEmpty)
            #expect(partial.underlyingDescription.contains("HTTP 500"))
        } catch {
            Issue.record("Expected S3PrefixMovePartialError, got \(type(of: error)): \(error)")
        }

        // The destination copy is committed and the source is intact (the caller compensates).
        let snapshot = fake.snapshot()
        #expect(snapshot["foo"] == Data("source".utf8))
        #expect(snapshot["baz"] == Data("source".utf8))
        let methods = RemoteMockURLProtocol.state.recordedRequests().map(\.method)
        #expect(methods == ["HEAD", "PUT", "DELETE"], "provider must not roll back the destination copy itself")
    }

    // MARK: - R3-13: SFTP POSIX mode parsing

    @Test("R3-13: SFTP long-listing parses POSIX modes incl. setuid/setgid/sticky into posixPermissions & isExecutable")
    func r3_13_sftpPOSIXModeParsing() {
        let output = [
            "-rwxr-xr-x    1 alice staff       10 Jan  2 12:34 exec.sh",
            "-rw-r--r--    1 alice staff       11 Jan  2 12:34 plain.txt",
            "-rwsr-xr-x    1 alice staff       12 Jan  2 12:34 suid.bin",
            "-rwxr-sr-x    1 alice staff       13 Jan  2 12:34 sgid.bin",
            "drwxr-xr-x    2 alice staff       64 Jan  2 12:34 dir",
            "drwxrwxrwt    2 alice staff       64 Jan  2 12:34 sticky",
            "-rwSr--r--    1 alice staff       14 Jan  2 12:34 suid-noexec",
            "-rw-r--r-T    1 alice staff       15 Jan  2 12:34 sticky-noexec",
            "lrwxrwxrwx    1 alice staff        5 Jan  2 12:34 link -> target",
            "-rwxr-xr-x@   1 alice staff       16 Jan  2 12:34 acl.sh"
        ].joined(separator: "\n")
        let parent = FileURI.remote(scheme: .sftp, host: "srv", path: "/tmp")
        let items = RemoteFileProvider.parseUnixLongListing(output, parentURI: parent)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })

        // 0755 executable file.
        #expect(byName["exec.sh"]?.posixPermissions == 0o755)
        #expect(byName["exec.sh"]?.isExecutable == true)
        #expect(byName["exec.sh"]?.fileIdentityStrength == .weak)
        // 0644 non-executable file.
        #expect(byName["plain.txt"]?.posixPermissions == 0o644)
        #expect(byName["plain.txt"]?.isExecutable == false)
        // setuid (`s` in the owner exec slot) => 04755.
        #expect(byName["suid.bin"]?.posixPermissions == 0o4755)
        #expect(byName["suid.bin"]?.isExecutable == true)
        // setgid (`s` in the group exec slot) => 02755.
        #expect(byName["sgid.bin"]?.posixPermissions == 0o2755)
        #expect(byName["sgid.bin"]?.isExecutable == true)
        // Directory 0755.
        #expect(byName["dir"]?.kind == .folder)
        #expect(byName["dir"]?.posixPermissions == 0o755)
        #expect(byName["dir"]?.isExecutable == true)
        // sticky (`t`) => 01777.
        #expect(byName["sticky"]?.posixPermissions == 0o1777)
        // setuid without execute (`S`) => 04644 and no execute bit.
        #expect(byName["suid-noexec"]?.posixPermissions == 0o4644)
        #expect(byName["suid-noexec"]?.isExecutable == false)
        // sticky without execute (`T`) => 01644 and no execute bit.
        #expect(byName["sticky-noexec"]?.posixPermissions == 0o1644)
        #expect(byName["sticky-noexec"]?.isExecutable == false)
        // Symlink keeps its mode + target capture.
        #expect(byName["link"]?.posixPermissions == 0o777)
        #expect(byName["link"]?.symlinkTarget == "target")
        #expect(byName["link"]?.kind == .symlink)
        // Trailing ACL marker (`@`) does not disturb mode parsing.
        #expect(byName["acl.sh"]?.posixPermissions == 0o755)
        #expect(byName["acl.sh"]?.isExecutable == true)

        // Direct helper checks.
        #expect(RemoteFileProvider.parsePOSIXMode("-rwxr-xr-x") == 0o755)
        #expect(RemoteFileProvider.parsePOSIXMode("-rw-r--r--") == 0o644)
        #expect(RemoteFileProvider.parsePOSIXMode("-rwsr-xr-x") == 0o4755)
        #expect(RemoteFileProvider.parsePOSIXMode("drwxr-xr-x") == 0o755)
        #expect(RemoteFileProvider.parsePOSIXMode("lrwxrwxrwx") == 0o777)
        #expect(RemoteFileProvider.parsePOSIXMode("short") == nil)
    }

    // MARK: - R4-01/R4-02/R4-05 provider-level safety

    @Test("R4-01: S3 uncertain DELETE (server deleted then timed out) is restored from the destination copy, never double-lost")
    func r4_01_s3UncertainDeleteRestoredFromDestination() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("AAA".utf8),
                "foo/b.txt": Data("BBB".utf8)
            ],
            etags: ["foo/a.txt": "etag-a", "foo/b.txt": "etag-b"],
            deleteThenFailKeys: ["foo/b.txt"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let uri = { (path: String) in self.s3URI(bookmark, path) }

        var captured: S3PrefixMovePartialError?
        do {
            try await harness.provider.move(from: uri("/foo/"), to: uri("/bar/"))
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let partial as S3PrefixMovePartialError {
            captured = partial
            #expect(partial.deletedSourceObjects == [uri("/foo/a.txt")])
            #expect(partial.uncertainSourceObjects == [uri("/foo/b.txt")])
            #expect(partial.copiedObjects.count == 3)
        }
        let partial = try #require(captured)
        // Server actually executed DELETE for b.txt before the client timed out.
        #expect(fake.snapshot()["foo/a.txt"] == nil)
        #expect(fake.snapshot()["foo/b.txt"] == nil)
        #expect(fake.snapshot()["bar/a.txt"] == Data("AAA".utf8))
        #expect(fake.snapshot()["bar/b.txt"] == Data("BBB".utf8))

        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let failures = await S3PartialMoveCompensator.compensate(partial, router: router)
        #expect(failures.isEmpty, "compensation must fully restore both known-deleted and uncertain sources: \(failures)")

        // Source restored 100%; destination prefix zero residue.
        #expect(fake.snapshot()["foo/a.txt"] == Data("AAA".utf8))
        #expect(fake.snapshot()["foo/b.txt"] == Data("BBB".utf8))
        #expect(fake.snapshot()["foo/"] == Data())
        #expect(!fake.keys().contains { $0.hasPrefix("bar") })
    }

    @Test("R5-01: S3 uncertain DELETE whose source still exists keeps the destination copy (delayed delete protection)")
    func r4_01_s3UncertainDeleteProbesSourceBeforeCleaningDestination() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("AAA".utf8),
                "foo/b.txt": Data("BBB".utf8)
            ],
            etags: ["foo/a.txt": "etag-a", "foo/b.txt": "etag-b"],
            deleteFailureKeys: ["foo/a.txt"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let uri = { (path: String) in self.s3URI(bookmark, path) }

        var captured: S3PrefixMovePartialError?
        do {
            try await harness.provider.move(from: uri("/foo/"), to: uri("/bar/"))
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let partial as S3PrefixMovePartialError {
            captured = partial
            #expect(partial.deletedSourceObjects.isEmpty)
            #expect(partial.uncertainSourceObjects == [uri("/foo/a.txt")])
            #expect(partial.sourceVersions[uri("/foo/a.txt")] != nil)
        }
        let partial = try #require(captured)
        // HTTP 500 occurred before the server deleted anything: all sources still exist.
        #expect(fake.snapshot()["foo/a.txt"] == Data("AAA".utf8))
        #expect(fake.snapshot()["foo/b.txt"] == Data("BBB".utf8))

        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let failures = await S3PartialMoveCompensator.compensate(partial, router: router)
        // R5-01 rule A: the source is still visible after an uncertain DELETE, so a delayed
        // server-side delete may still complete. The destination copy MUST be kept and reported;
        // compensation is not "fully restored".
        #expect(!failures.isEmpty)
        #expect(failures.contains { $0.contains("源删除结果未知，保留目标副本以防延迟删除生效") })
        #expect(failures.contains { $0.contains("/foo/a.txt") && $0.contains("/bar/a.txt") })
        // Source intact AND the uncertain object's destination copy retained.
        #expect(fake.snapshot()["foo/a.txt"] == Data("AAA".utf8))
        #expect(fake.snapshot()["foo/b.txt"] == Data("BBB".utf8))
        #expect(fake.snapshot()["foo/"] == Data())
        #expect(fake.snapshot()["bar/a.txt"] == Data("AAA".utf8))
        // A non-uncertain object's extra destination copy was conditionally removed; the target
        // folder marker is kept because the retained a.txt copy makes it non-empty.
        #expect(fake.snapshot()["bar/b.txt"] == nil)

        // Simulate the delayed server-side DELETE completing: the retained destination copy is
        // the only surviving copy and is still complete.
        fake.setDeleteFailureKeys([])
        _ = try await harness.provider.deletePermanently(itemAt: uri("/foo/a.txt"))
        #expect(fake.snapshot()["foo/a.txt"] == nil)
        #expect(fake.snapshot()["bar/a.txt"] == Data("AAA".utf8))
    }

    @Test("R4-02: S3 source cleanup sends signed If-Match conditional DELETE and preserves a modified source on 412")
    func r4_02_s3CleanupConditionalDelete() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: ["docs/a.txt": Data("V1".utf8)],
            etags: ["docs/a.txt": "etag-1"],
            deletePreconditionMismatchKeys: ["docs/a.txt"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let context = RemoteMockURLProtocol.state
        _ = context
        let uri = s3URI(bookmark, "/docs/a.txt")
        let item = try await harness.provider.metadata(for: uri)
        #expect(item.fileIdentity == "s3:etag-1")
        #expect(item.effectiveIdentityStrength == .strong)
        let identity = CopiedMemberIdentity.capture(item: item)
        let manifest = CopiedTreeManifest.singleFile(identity: identity)
        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)

        let report = await SourceTreeCleaner.cleanup(sourceRoot: uri, manifest: manifest, router: router)
        #expect(report.hasFailures == false)
        #expect(report.rootRemoved == false)
        #expect(report.skippedMembers.contains { $0.relativePath.isEmpty && $0.reason.contains("身份") })
        #expect(fake.snapshot()["docs/a.txt"] == Data("V1".utf8), "conditional-delete 412 must preserve the source")

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let deletes = requests.filter { $0.method == "DELETE" }
        #expect(deletes.count == 1)
        let delete = try #require(deletes.first)
        #expect(delete.path == "/docs/a.txt")
        #expect(delete.header("If-Match") == "\"etag-1\"")
        #expect(remoteAuthorizationSignedHeaders(delete).contains("if-match"))
    }

    @Test("R4-02: WebDAV source cleanup sends If-Match and preserves a concurrently modified source on 412")
    func r4_02_webdavCleanupConditionalDelete() async throws {
        let bookmark = webdavBookmark()
        let body = webdavMultistatus("""
        <D:response><D:href>/docs/a.txt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>2</D:getcontentlength><D:getlastmodified>Tue, 02 Jan 2024 03:04:05 GMT</D:getlastmodified><D:getetag>"v1"</D:getetag></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
        """)
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod {
            case "PROPFIND":
                return RemoteMockResponse(statusCode: 207, xml: body)
            case "DELETE":
                return RemoteMockResponse(statusCode: 412)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
        defer { harness.cleanup() }
        let uri = webdavURI(bookmark, "/docs/a.txt")
        let item = try await harness.provider.metadata(for: uri)
        #expect(item.fileIdentity == "webdav:\"v1\"")
        #expect(item.effectiveIdentityStrength == .strong)
        let identity = CopiedMemberIdentity.capture(item: item)
        let manifest = CopiedTreeManifest.singleFile(identity: identity)
        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)

        let report = await SourceTreeCleaner.cleanup(sourceRoot: uri, manifest: manifest, router: router)
        #expect(report.hasFailures == false)
        #expect(report.rootRemoved == false)
        #expect(report.skippedMembers.contains { $0.relativePath.isEmpty && $0.reason.contains("身份") })

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let deletes = requests.filter { $0.method == "DELETE" }
        #expect(deletes.count == 1)
        #expect(deletes.first?.header("If-Match") == "\"v1\"")
    }

    @Test("R4-05: WebDAV createDirectoryExclusive issues a direct atomic MKCOL and maps 405/409/412 to alreadyExists")
    func r4_05_webdavCreateDirectoryExclusive() async throws {
        for status in [405, 409, 412] {
            let bookmark = webdavBookmark()
            let handler: RemoteMockHandler = { request in
                guard request.httpMethod == "MKCOL" else { return RemoteMockResponse(statusCode: 400) }
                return RemoteMockResponse(statusCode: status)
            }
            let harness = try makeRemoteMockProvider(scheme: .webdav, bookmarks: [bookmark], handler: handler)
            defer { harness.cleanup() }
            let uri = webdavURI(bookmark, "/docs/raced")
            do {
                try await harness.provider.createDirectoryExclusive(at: uri)
                Issue.record("Expected alreadyExists for MKCOL \(status)")
            } catch let error as VFSError {
                if case .alreadyExists(let conflictURI) = error {
                    #expect(conflictURI == uri)
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }
            let requests = RemoteMockURLProtocol.state.recordedRequests()
            #expect(requests.map(\.method) == ["MKCOL"], "must be a direct MKCOL without probe-then-create")
            #expect(requests.first?.path == "/docs/raced")
        }
    }

    @Test("R4-05: S3 createDirectoryExclusive rejects an existing prefix with children and a racing marker without adopting it")
    func r4_05_s3CreateDirectoryExclusive() async throws {
        // Existing prefix with a child object (no marker): probe rejects before any PUT.
        do {
            let bookmark = s3Bookmark()
            let fake = RemoteS3Fake(objects: ["foo/child.txt": Data("c".utf8)])
            let harness = try makeRemoteMockProvider(
                scheme: .s3,
                bookmarks: [bookmark],
                secret: "SECRETKEY",
                handler: fake.handler()
            )
            defer { harness.cleanup() }
            let uri = s3URI(bookmark, "/foo/")
            do {
                try await harness.provider.createDirectoryExclusive(at: uri)
                Issue.record("Expected alreadyExists for a prefix that already has children")
            } catch let error as VFSError {
                if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
            }
            let writes = RemoteMockURLProtocol.state.recordedRequests().filter { $0.method == "PUT" }
            #expect(writes.isEmpty)
            #expect(fake.snapshot()["foo/child.txt"] == Data("c".utf8))
        }

        // Racing marker appears after the probe: conditional PUT gets 412 and must not adopt the race object.
        do {
            let bookmark = s3Bookmark()
            let fake = RemoteS3Fake(
                objects: [:],
                racingKeys: ["raced/"],
                racingContent: Data("COMPETITOR-MARKER".utf8),
                preconditionStatusCode: 412
            )
            let harness = try makeRemoteMockProvider(
                scheme: .s3,
                bookmarks: [bookmark],
                secret: "SECRETKEY",
                handler: fake.handler()
            )
            defer { harness.cleanup() }
            let uri = s3URI(bookmark, "/raced/")
            do {
                try await harness.provider.createDirectoryExclusive(at: uri)
                Issue.record("Expected alreadyExists for a racing S3 folder marker")
            } catch let error as VFSError {
                if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
            }
            let puts = RemoteMockURLProtocol.state.recordedRequests().filter { $0.method == "PUT" }
            #expect(puts.count == 1)
            #expect(puts.first?.header("If-None-Match") == "*")
            #expect(remoteAuthorizationSignedHeaders(try #require(puts.first)).contains("if-none-match"))
            #expect(fake.snapshot()["raced/"] == Data("COMPETITOR-MARKER".utf8))
        }
    }

    @Test("R4-05: SMB createDirectoryExclusive uses atomic mkdir and rejects an existing directory without adopting it")
    func r4_05_smbCreateDirectoryExclusive() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("R4SMBCreateExclusive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RemoteBookmarkStore(storageURL: root.appendingPathComponent("bookmarks.json"))
        let bookmark = RemoteBookmark(
            name: "NAS",
            protocolType: .smb,
            host: "nas.local",
            username: "alice",
            basePath: "/",
            shareName: "Public"
        )
        try store.upsert(bookmark)
        let volumes = root.appendingPathComponent("volumes", isDirectory: true)
        let share = volumes.appendingPathComponent("Public", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        let provider = RemoteFileProvider(scheme: .smb, bookmarkStore: store, smbVolumesDirectory: volumes)
        let uri = FileURI.remote(scheme: .smb, host: bookmark.id.uuidString, path: "/newdir")

        try await provider.createDirectoryExclusive(at: uri)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("newdir").path, isDirectory: &isDir))
        #expect(isDir.boolValue)

        // Existing directory (e.g. created by another process just before mkdir): alreadyExists.
        do {
            try await provider.createDirectoryExclusive(at: uri)
            Issue.record("Expected alreadyExists for an existing SMB directory")
        } catch let error as VFSError {
            if case .alreadyExists = error {} else { Issue.record("Unexpected error: \(error)") }
        }
        // Must not have been turned into a nested/adopted directory.
        #expect(FileManager.default.fileExists(atPath: share.appendingPathComponent("newdir").path))
    }


    // MARK: - R5-01/R5-02 destination verification & conditional S3 source deletes

    @Test("R5-01: S3 compensation conditionally deletes extra destination copies; a target updated by another client (412) is preserved and reported")
    func r5_01_s3CompensationVerifiesDestinationVersion() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("AAA".utf8),
                "foo/b.txt": Data("BBB".utf8)
            ],
            etags: ["foo/a.txt": "etag-a", "foo/b.txt": "etag-b"],
            // The source conditional delete is rejected (412): sources are confirmed intact, so
            // the compensator will clean extra destination copies conditionally.
            deletePreconditionMismatchKeys: ["foo/a.txt"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let uri = { (path: String) in self.s3URI(bookmark, path) }

        var captured: S3PrefixMovePartialError?
        do {
            try await harness.provider.move(from: uri("/foo/"), to: uri("/bar/"))
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let partial as S3PrefixMovePartialError {
            captured = partial
            #expect(partial.deletedSourceObjects.isEmpty)
            #expect(partial.uncertainSourceObjects.isEmpty)
            #expect(partial.copiedObjects.count == 3)
            #expect(partial.copiedObjects.first { $0.destination.path == "/bar/a.txt" }?.destinationIdentityToken == "s3:etag-a")
        }
        let partial = try #require(captured)

        // While the move is failing/compensating, another client updates the target copy a.txt.
        fake.overwriteObject("bar/a.txt", data: Data("UPDATED-BY-OTHER".utf8), etag: "etag-new")

        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let failures = await S3PartialMoveCompensator.compensate(partial, router: router)

        // The updated target is preserved and reported; it is never blind-deleted by path.
        #expect(failures.contains { $0.contains("目标对象已被其他客户端修改，保留更新后的目标副本") && $0.contains("/bar/a.txt") })
        #expect(fake.snapshot()["bar/a.txt"] == Data("UPDATED-BY-OTHER".utf8))
        #expect(fake.etag(for: "bar/a.txt") == "etag-new")
        // The unchanged extra destination copy b.txt was conditionally removed.
        #expect(fake.snapshot()["bar/b.txt"] == nil)
        // All sources remain intact.
        #expect(fake.snapshot()["foo/a.txt"] == Data("AAA".utf8))
        #expect(fake.snapshot()["foo/b.txt"] == Data("BBB".utf8))
        #expect(fake.snapshot()["foo/"] == Data())

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let destDeletes = requests.filter { $0.method == "DELETE" && $0.path == "/bar/a.txt" }
        #expect(destDeletes.count == 1)
        #expect(destDeletes.first?.header("If-Match") == "\"etag-a\"")
        #expect(remoteAuthorizationSignedHeaders(try #require(destDeletes.first)).contains("if-match"))
    }

    @Test("R5-02: same-bookmark S3 object move deletes the source with signed If-Match and preserves a source modified after copy (412)")
    func r5_02_s3ObjectMoveConditionalDelete() async throws {
        let bookmark = s3Bookmark()
        let server = RemoteLockedBox((data: Data("OLD".utf8), etag: "etag-old"))
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod ?? "" {
            case "HEAD":
                return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"\(server.withValue { $0.etag })\""])
            case "PUT":
                guard remoteHeader(request, "x-amz-copy-source") != nil else {
                    return RemoteMockResponse(statusCode: 400)
                }
                return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"etag-old\"</ETag></CopyObjectResult>")
            case "DELETE":
                // Another client updates the source between CopyObject and DELETE.
                server.withValue { state -> Void in
                    state = (data: Data("NEW".utf8), etag: "etag-new")
                }
                let ifMatch = remoteHeader(request, "If-Match")
                let currentETag = server.withValue { $0.etag }
                return RemoteMockResponse(statusCode: ifMatch == "\"\(currentETag)\"" ? 204 : 412)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .s3, bookmarks: [bookmark], secret: "SECRETKEY", handler: handler)
        defer { harness.cleanup() }
        let source = s3URI(bookmark, "/foo")
        let destination = s3URI(bookmark, "/baz")

        var captured: S3PrefixMovePartialError?
        do {
            try await harness.provider.move(from: source, to: destination)
            Issue.record("Expected S3PrefixMovePartialError after source changed (412)")
        } catch let partial as S3PrefixMovePartialError {
            captured = partial
            #expect(partial.deletedSourceObjects.isEmpty)
            #expect(partial.uncertainSourceObjects.isEmpty)
            #expect(partial.underlyingDescription.contains("If-Match 412"))
            #expect(partial.underlyingDescription.contains("已保留新版源对象"))
            #expect(partial.copiedObjects.first?.destinationIdentityToken == "s3:etag-old")
        }
        let partial = try #require(captured)
        #expect(partial.sourcePrefix == source)
        // The modified source remains the new version; the copied (old) version stays at destination.
        #expect(server.withValue { $0.data } == Data("NEW".utf8))
        #expect(server.withValue { $0.etag } == "etag-new")

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["HEAD", "PUT", "DELETE"])
        let copy = requests[1]
        #expect(copy.header("x-amz-copy-source-if-match") == "\"etag-old\"")
        #expect(remoteAuthorizationSignedHeaders(copy).contains("x-amz-copy-source-if-match"))
        let delete = try #require(requests.last)
        #expect(delete.path == "/foo")
        #expect(delete.header("If-Match") == "\"etag-old\"")
        #expect(remoteAuthorizationSignedHeaders(delete).contains("if-match"))
    }

    @Test("R5-02: same-bookmark S3 prefix move sends signed If-Match on source deletes and preserves a source modified after copy (412)")
    func r5_02_s3PrefixMoveConditionalDelete() async throws {
        let bookmark = s3Bookmark()
        let server = RemoteLockedBox([
            "foo/": (data: Data(), etag: "etag-marker"),
            "foo/a.txt": (data: Data("AAA".utf8), etag: "etag-a"),
            "foo/b.txt": (data: Data("BBB".utf8), etag: "etag-b")
        ])
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod ?? "" {
            case "GET":
                if remoteQueryValue(request, "list-type") == "2",
                   remoteQueryValue(request, "prefix") == "foo/",
                   remoteQueryValue(request, "delimiter") == nil {
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("foo/", 0), ("foo/a.txt", 3), ("foo/b.txt", 3)],
                        etags: ["foo/": "etag-marker", "foo/a.txt": "etag-a", "foo/b.txt": "etag-b"]
                    ))
                }
                return RemoteMockResponse(statusCode: 400)
            case "PUT":
                guard let copySource = remoteHeader(request, "x-amz-copy-source") else {
                    return RemoteMockResponse(statusCode: 400)
                }
                let key = Self.copySourceKeyForR5(copySource)
                let etag = server.withValue { $0[key]?.etag } ?? "missing"
                return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"\(etag)\"</ETag></CopyObjectResult>")
            case "DELETE":
                let path = remoteRequestPath(request)
                let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
                // Another client updates the first source object right before its DELETE arrives.
                let currentETag: String? = server.withValue { state in
                    if key == "foo/a.txt" {
                        state[key] = (data: Data("AAA-NEW".utf8), etag: "etag-a-new")
                    }
                    return state[key]?.etag
                }
                let ifMatch = remoteHeader(request, "If-Match")
                if let currentETag, ifMatch == "\"\(currentETag)\"" {
                    _ = server.withValue { $0.removeValue(forKey: key) }
                    return RemoteMockResponse(statusCode: 204)
                }
                return RemoteMockResponse(statusCode: 412)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .s3, bookmarks: [bookmark], secret: "SECRETKEY", handler: handler)
        defer { harness.cleanup() }
        let source = s3URI(bookmark, "/foo/")
        let destination = s3URI(bookmark, "/bar/")

        var captured: S3PrefixMovePartialError?
        do {
            try await harness.provider.move(from: source, to: destination)
            Issue.record("Expected S3PrefixMovePartialError after source a.txt changed (412)")
        } catch let partial as S3PrefixMovePartialError {
            captured = partial
            #expect(partial.deletedSourceObjects.isEmpty)
            #expect(partial.uncertainSourceObjects.isEmpty)
            #expect(partial.underlyingDescription.contains("If-Match 412"))
            #expect(partial.underlyingDescription.contains("已保留新版源对象"))
            #expect(partial.copiedObjects.count == 3)
            #expect(partial.copiedObjects.allSatisfy { $0.destinationIdentityToken != nil })
        }
        _ = try #require(captured)
        // The modified source a.txt stays as the new version; b.txt and the marker are untouched
        // because deletion stopped at the first precondition failure.
        #expect(server.withValue { $0["foo/a.txt"]?.data } == Data("AAA-NEW".utf8))
        #expect(server.withValue { $0["foo/a.txt"]?.etag } == "etag-a-new")
        #expect(server.withValue { $0["foo/b.txt"]?.data } == Data("BBB".utf8))
        #expect(server.withValue { $0["foo/"] != nil } == true)

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let deletes = requests.filter { $0.method == "DELETE" }
        #expect(deletes.count == 1, "delete phase stops at the first 412")
        let delete = try #require(deletes.first)
        #expect(delete.path == "/foo/a.txt")
        #expect(delete.header("If-Match") == "\"etag-a\"")
        #expect(remoteAuthorizationSignedHeaders(delete).contains("if-match"))
    }

    /// Parses an `x-amz-copy-source` value (`/bucket/key`) into its key for R5-02 handler tests.
    private static func copySourceKeyForR5(_ value: String) -> String {
        let decoded = value.removingPercentEncoding ?? value
        let trimmed = decoded.hasPrefix("/") ? String(decoded.dropFirst()) : decoded
        if let slash = trimmed.firstIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slash)...])
        }
        return trimmed
    }


    // MARK: - R6-01/R6-02: independent S3 source ETags & destination-constrained restore

    @Test("R6-02: S3 object move uses the independent HEAD source ETag for CopyObject if-match and DELETE while target ETag differs")
    func r6_02_s3ObjectMoveSeparatesSourceAndDestinationETags() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: ["foo": Data("source-body".utf8)],
            etags: ["foo": "source-v1"],
            copyDestinationETagProvider: { _, destinationKey, _ in
                destinationKey == "baz" ? "destination-v1" : nil
            }
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }

        try await harness.provider.move(from: s3URI(bookmark, "/foo"), to: s3URI(bookmark, "/baz"))

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["HEAD", "PUT", "DELETE"])
        let head = requests[0]
        #expect(head.path == "/foo")
        let copy = requests[1]
        #expect(copy.path == "/baz")
        #expect(copy.header("x-amz-copy-source") == "/bucket/foo")
        #expect(copy.header("x-amz-copy-source-if-match") == "\"source-v1\"")
        #expect(remoteAuthorizationSignedHeaders(copy).contains("x-amz-copy-source-if-match"))
        let delete = requests[2]
        #expect(delete.path == "/foo")
        // Source DELETE uses the independent SOURCE ETag, never CopyObject's destination-v1.
        #expect(delete.header("If-Match") == "\"source-v1\"")
        #expect(remoteAuthorizationSignedHeaders(delete).contains("if-match"))

        // Move succeeded without a false 412; source is gone and target holds the copied bytes.
        #expect(fake.snapshot() == ["baz": Data("source-body".utf8)])
        #expect(fake.etag(for: "baz") == "destination-v1")
    }

    @Test("R6-02: a source modified before CopyObject makes x-amz-copy-source-if-match return 412; source is preserved and no DELETE is sent")
    func r6_02_s3ObjectCopySourceChangedBeforeCopy() async throws {
        let bookmark = s3Bookmark()
        let server = RemoteLockedBox((data: Data("SOURCE-V2".utf8), etag: "source-v2"))
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod ?? "" {
            case "HEAD":
                return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"source-v1\""])
            case "PUT":
                let ifMatch = remoteHeader(request, "x-amz-copy-source-if-match")
                let current = server.withValue { $0.etag }
                if ifMatch != "\"\(current)\"" {
                    return RemoteMockResponse(statusCode: 412)
                }
                return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"destination-v1\"</ETag></CopyObjectResult>")
            case "DELETE":
                return RemoteMockResponse(statusCode: 204)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .s3, bookmarks: [bookmark], secret: "SECRETKEY", handler: handler)
        defer { harness.cleanup() }
        let source = s3URI(bookmark, "/foo")
        let destination = s3URI(bookmark, "/baz")

        let error = await expectVFSError {
            try await harness.provider.move(from: source, to: destination)
        }
        if let error, case .identityMismatch(let mismatchURI) = error {
            #expect(mismatchURI == source)
        } else {
            Issue.record("Expected identityMismatch from x-amz-copy-source-if-match 412, got \(String(describing: error))")
        }
        // New source version is untouched; no DELETE was attempted.
        #expect(server.withValue { $0.data } == Data("SOURCE-V2".utf8))
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["HEAD", "PUT"])
        let copy = try #require(requests.last)
        #expect(copy.header("x-amz-copy-source-if-match") == "\"source-v1\"")
        #expect(remoteAuthorizationSignedHeaders(copy).contains("x-amz-copy-source-if-match"))
    }

    @Test("R6-02: prefix copy rejects a source changed before CopyObject with x-amz-copy-source-if-match 412 and preserves the source")
    func r6_02_s3PrefixCopySourceChangedBeforeCopy() async throws {
        let bookmark = s3Bookmark()
        let handler: RemoteMockHandler = { request in
            switch request.httpMethod ?? "" {
            case "GET":
                if remoteQueryValue(request, "list-type") == "2",
                   remoteQueryValue(request, "prefix") == "foo/",
                   remoteQueryValue(request, "delimiter") == nil {
                    return RemoteMockResponse(xml: s3ListXML(
                        objects: [("foo/a.txt", 3), ("foo/b.txt", 3)],
                        etags: ["foo/a.txt": "src-a-v1", "foo/b.txt": "src-b-v1"]
                    ))
                }
                return RemoteMockResponse(statusCode: 400)
            case "HEAD":
                return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"src-a-v1\""])
            case "PUT":
                // Server source is already src-a-v2; old if-match must fail with 412.
                let ifMatch = remoteHeader(request, "x-amz-copy-source-if-match")
                if ifMatch != "\"src-a-v2\"" {
                    return RemoteMockResponse(statusCode: 412)
                }
                return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"dst-a-v2\"</ETag></CopyObjectResult>")
            case "DELETE":
                return RemoteMockResponse(statusCode: 204)
            default:
                return RemoteMockResponse(statusCode: 400)
            }
        }
        let harness = try makeRemoteMockProvider(scheme: .s3, bookmarks: [bookmark], secret: "SECRETKEY", handler: handler)
        defer { harness.cleanup() }
        let source = s3URI(bookmark, "/foo/")
        let destination = s3URI(bookmark, "/bar/")

        let error = await expectVFSError {
            try await harness.provider.move(from: source, to: destination)
        }
        if let error, case .identityMismatch(let mismatchURI) = error {
            #expect(mismatchURI == source)
        } else {
            Issue.record("Expected identityMismatch from prefix copy-source-if-match 412, got \(String(describing: error))")
        }
        let requests = RemoteMockURLProtocol.state.recordedRequests()
        #expect(requests.map(\.method) == ["GET", "PUT"], "no DELETE may be sent when the copy precondition fails")
        #expect(requests.last?.header("x-amz-copy-source-if-match") == "\"src-a-v1\"")
        #expect(remoteAuthorizationSignedHeaders(try #require(requests.last)).contains("x-amz-copy-source-if-match"))
    }

    @Test("R6-02: prefix move+compensation separates source ETags from destination ETags for copy, delete and restore")
    func r6_02_s3PrefixCompensationSeparatesSourceAndDestinationETags() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("AAA".utf8),
                "foo/b.txt": Data("BBB".utf8)
            ],
            etags: [
                "foo/": "src-marker-v1",
                "foo/a.txt": "src-a-v1",
                "foo/b.txt": "src-b-v1"
            ],
            deletePreconditionMismatchKeys: ["foo/b.txt"],
            copyDestinationETagProvider: { sourceKey, destinationKey, _ in
                switch (sourceKey, destinationKey) {
                case ("foo/", "bar/"): return "dst-marker-v1"
                case ("foo/a.txt", "bar/a.txt"): return "dst-a-v1"
                case ("foo/b.txt", "bar/b.txt"): return "dst-b-v1"
                default: return nil
                }
            }
        )
        let harness = try makeRemoteMockProvider(scheme: .s3, bookmarks: [bookmark], secret: "SECRETKEY", handler: fake.handler())
        defer { harness.cleanup() }
        let uri = { (path: String) in self.s3URI(bookmark, path) }

        var captured: S3PrefixMovePartialError?
        do {
            try await harness.provider.move(from: uri("/foo/"), to: uri("/bar/"))
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let partial as S3PrefixMovePartialError {
            captured = partial
            #expect(partial.deletedSourceObjects == [uri("/foo/a.txt")])
            #expect(partial.uncertainSourceObjects.isEmpty)
            let tokens = Dictionary(uniqueKeysWithValues: partial.copiedObjects.map { ($0.destination.path, $0.destinationIdentityToken ?? "") })
            #expect(tokens["/bar/"] == "s3:dst-marker-v1")
            #expect(tokens["/bar/a.txt"] == "s3:dst-a-v1")
            #expect(tokens["/bar/b.txt"] == "s3:dst-b-v1")
        }
        let partial = try #require(captured)

        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let failures = await S3PartialMoveCompensator.compensate(partial, router: router)
        #expect(failures.isEmpty, "normal restore + target cleanup must succeed: \(failures)")

        // Source fully restored: A restored from its destination copy using dst-a-v1; B/marker intact.
        #expect(fake.snapshot()["foo/a.txt"] == Data("AAA".utf8))
        #expect(fake.snapshot()["foo/b.txt"] == Data("BBB".utf8))
        #expect(fake.snapshot()["foo/"] == Data())
        #expect(!fake.keys().contains { $0.hasPrefix("bar") })

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let sourceDeletes = requests.filter { $0.method == "DELETE" && $0.path.hasPrefix("/foo/") }
        let deleteHeaders = Dictionary(uniqueKeysWithValues: sourceDeletes.map { ($0.path, $0.header("If-Match") ?? "") })
        #expect(deleteHeaders["/foo/a.txt"] == "\"src-a-v1\"")
        #expect(deleteHeaders["/foo/b.txt"] == "\"src-b-v1\"")
        #expect(sourceDeletes.allSatisfy { remoteAuthorizationSignedHeaders($0).contains("if-match") })

        // Restore A: CopyObject bar/a -> foo/a constrained by the DESTINATION token dst-a-v1,
        // then DELETE bar/a with If-Match dst-a-v1.
        let restoreCopy = try #require(requests.first {
            $0.method == "PUT" && $0.path == "/foo/a.txt" && $0.header("x-amz-copy-source") == "/bucket/bar/a.txt"
        })
        #expect(restoreCopy.header("x-amz-copy-source-if-match") == "\"dst-a-v1\"")
        #expect(restoreCopy.header("If-None-Match") == "*")
        #expect(remoteAuthorizationSignedHeaders(restoreCopy).contains("x-amz-copy-source-if-match"))
        #expect(remoteAuthorizationSignedHeaders(restoreCopy).contains("if-none-match"))
        let restoreDelete = try #require(requests.first { $0.method == "DELETE" && $0.path == "/bar/a.txt" })
        #expect(restoreDelete.header("If-Match") == "\"dst-a-v1\"")
        #expect(remoteAuthorizationSignedHeaders(restoreDelete).contains("if-match"))

        // Cleanup of extra target B uses the DESTINATION token dst-b-v1.
        let cleanupDelete = try #require(requests.first { $0.method == "DELETE" && $0.path == "/bar/b.txt" })
        #expect(cleanupDelete.header("If-Match") == "\"dst-b-v1\"")
        #expect(remoteAuthorizationSignedHeaders(cleanupDelete).contains("if-match"))
    }

    @Test("R6-01: a destination copy updated by another client is never moved back during compensation; updated target is preserved")
    func r6_01_s3RestoreSkipsUpdatedDestinationCopy() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("AAA".utf8),
                "foo/b.txt": Data("BBB".utf8)
            ],
            etags: [
                "foo/": "src-marker-v1",
                "foo/a.txt": "src-a-v1",
                "foo/b.txt": "src-b-v1"
            ],
            deletePreconditionMismatchKeys: ["foo/b.txt"],
            copyDestinationETagProvider: { sourceKey, destinationKey, _ in
                switch (sourceKey, destinationKey) {
                case ("foo/", "bar/"): return "dst-marker-v1"
                case ("foo/a.txt", "bar/a.txt"): return "dst-a-v1"
                case ("foo/b.txt", "bar/b.txt"): return "dst-b-v1"
                default: return nil
                }
            }
        )
        let harness = try makeRemoteMockProvider(scheme: .s3, bookmarks: [bookmark], secret: "SECRETKEY", handler: fake.handler())
        defer { harness.cleanup() }
        let uri = { (path: String) in self.s3URI(bookmark, path) }

        var captured: S3PrefixMovePartialError?
        do {
            try await harness.provider.move(from: uri("/foo/"), to: uri("/bar/"))
            Issue.record("Expected S3PrefixMovePartialError")
        } catch let partial as S3PrefixMovePartialError {
            captured = partial
            #expect(partial.deletedSourceObjects == [uri("/foo/a.txt")])
        }
        let partial = try #require(captured)

        // Another client updates the target copy A after the staging/source A was deleted.
        fake.overwriteObject("bar/a.txt", data: Data("UPDATED-FINAL-A".utf8), etag: "dst-a-v2")

        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let failures = await S3PartialMoveCompensator.compensate(partial, router: router)

        // Restore A must be refused: target version changed (x-amz-copy-source-if-match 412).
        #expect(failures.contains { $0.contains("目标版本已变化") && $0.contains("已保留目标") && $0.contains("保留更新后的目标") && $0.contains("/bar/a.txt") })
        // Updated target A stays at its final location with the new content/version.
        #expect(fake.snapshot()["bar/a.txt"] == Data("UPDATED-FINAL-A".utf8))
        #expect(fake.etag(for: "bar/a.txt") == "dst-a-v2")
        // Source A was not recreated by moving the updated target back; source B/marker remain intact.
        #expect(fake.snapshot()["foo/a.txt"] == nil)
        #expect(fake.snapshot()["foo/b.txt"] == Data("BBB".utf8))
        #expect(fake.snapshot()["foo/"] == Data())
        // B (source intact, not uncertain) was conditionally cleaned from the target.
        #expect(fake.snapshot()["bar/b.txt"] == nil)

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        // The restore copy for A carried the original destination token and received 412.
        let restoreCopy = try #require(requests.first {
            $0.method == "PUT" && $0.path == "/foo/a.txt" && $0.header("x-amz-copy-source") == "/bucket/bar/a.txt"
        })
        #expect(restoreCopy.header("x-amz-copy-source-if-match") == "\"dst-a-v1\"")
        #expect(remoteAuthorizationSignedHeaders(restoreCopy).contains("x-amz-copy-source-if-match"))
        // No DELETE of the updated target A was ever sent.
        #expect(!requests.contains { $0.method == "DELETE" && $0.path == "/bar/a.txt" })
    }


    @Test("R6-01: S3 source-constrained move rejects missing/weak/non-s3 tokens before any request")
    func r6_01_s3ConstrainedMoveRejectsUnusableTokens() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: ["bar": Data("TARGET".utf8)],
            etags: ["bar": "etag-target-v1"]
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let source = s3URI(bookmark, "/bar")
        let destination = s3URI(bookmark, "/foo")

        // Includes the REAL weak fallback format produced from `timeIntervalSince1970` (decimal
        // timestamp + integer size, e.g. s3:1704164645.0:1) — R7-01.
        for token in [
            "",
            "s3:",
            "s3:1700000000:7",
            "s3:1704164645.0:1",
            "s3:-1:1",
            "etag-target-v1",
            "webdav:etag"
        ] {
            do {
                try await router.moveExclusiveIfSourceMatches(
                    from: source,
                    to: destination,
                    expectedSourceIdentity: token
                )
                Issue.record("Expected token \(token.debugDescription) to be rejected")
            } catch {
                // expected
            }
            #expect(fake.snapshot()["bar"] == Data("TARGET".utf8))
            #expect(fake.snapshot()["foo"] == nil)
        }
        #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty, "invalid tokens must be rejected before any S3 request")
    }

    @Test("R6-01: compensation refuses to restore a deleted source when the destination record has no strong identity token")
    func r6_01_s3RestoreRequiresDestinationIdentityToken() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(objects: ["bar/a.txt": Data("TARGET".utf8)])
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let source = s3URI(bookmark, "/foo/a.txt")
        let destination = s3URI(bookmark, "/bar/a.txt")
        let partial = S3PrefixMovePartialError(
            sourcePrefix: s3URI(bookmark, "/foo/"),
            destinationPrefix: s3URI(bookmark, "/bar/"),
            copiedObjects: [S3ObjectMoveRecord(source: source, destination: destination, destinationIdentityToken: nil)],
            deletedSourceObjects: [source],
            underlyingDescription: "injected source delete success then failure"
        )
        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let failures = await S3PartialMoveCompensator.compensate(partial, router: router)
        #expect(failures.contains { $0.contains("缺少目标强版本令牌") && $0.contains("/bar/a.txt") })
        // Target copy is retained untouched; no unsafe move/delete was attempted.
        #expect(fake.snapshot()["bar/a.txt"] == Data("TARGET".utf8))
        #expect(fake.snapshot()["foo/a.txt"] == nil)
        #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty)
    }


    @Test("R7-01: decimal weak fallback destination token is rejected by compensation before any request; target stays untouched")
    func r7_01_s3CompensatorRejectsDecimalWeakDestinationToken() async throws {
        #expect(S3PartialMoveCompensator.isStrongDestinationToken("s3:1704164645.0:1") == false)
        #expect(S3PartialMoveCompensator.isStrongDestinationToken("s3:1704164645:1") == false)
        #expect(S3PartialMoveCompensator.isStrongDestinationToken("s3:-1:1") == false)
        #expect(S3PartialMoveCompensator.isStrongDestinationToken("s3:etag-a") == true)

        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(objects: ["bar/a.txt": Data("TARGET".utf8)])
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let source = s3URI(bookmark, "/foo/a.txt")
        let destination = s3URI(bookmark, "/bar/a.txt")
        let partial = S3PrefixMovePartialError(
            sourcePrefix: s3URI(bookmark, "/foo/"),
            destinationPrefix: s3URI(bookmark, "/bar/"),
            copiedObjects: [
                S3ObjectMoveRecord(
                    source: source,
                    destination: destination,
                    destinationIdentityToken: "s3:1704164645.0:1"
                )
            ],
            deletedSourceObjects: [source],
            underlyingDescription: "injected delete success then failure"
        )
        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let failures = await S3PartialMoveCompensator.compensate(partial, router: router)

        #expect(failures.contains { $0.contains("缺少目标强版本令牌") && $0.contains("/bar/a.txt") })
        // Rejected before any probe/move/delete request; target content/version is unchanged.
        #expect(RemoteMockURLProtocol.state.recordedRequests().isEmpty)
        #expect(fake.snapshot()["bar/a.txt"] == Data("TARGET".utf8))
        #expect(fake.snapshot()["foo/a.txt"] == nil)
    }

    @Test("R7-02: exclusive prefix move second-member copy 412 maps to identityMismatch, rolls back A and preserves sources; target race stays alreadyExists")
    func r7_02_s3ExclusivePrefixSecondMemberSourceChanged() async throws {
        let bookmark = s3Bookmark()
        let fake = RemoteS3Fake(
            objects: [
                "foo/": Data(),
                "foo/a.txt": Data("AAA".utf8),
                "foo/b.txt": Data("BBB".utf8)
            ],
            etags: [
                "foo/": "src-marker-v1",
                "foo/a.txt": "src-a-v1",
                "foo/b.txt": "src-b-v1"
            ],
            copyDestinationETagProvider: { sourceKey, destinationKey, _ in
                switch (sourceKey, destinationKey) {
                case ("foo/", "bar/"): return "dst-marker-v1"
                case ("foo/a.txt", "bar/a.txt"): return "dst-a-v1"
                case ("foo/b.txt", "bar/b.txt"): return "dst-b-v1"
                default: return nil
                }
            },
            // Another client changes source B right before its CopyObject is validated.
            copySourceChangeProvider: { sourceKey, destinationKey in
                (sourceKey == "foo/b.txt" && destinationKey == "bar/b.txt")
                    ? (data: Data("BBB-NEW".utf8), etag: "src-b-v2")
                    : nil
            }
        )
        let harness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: fake.handler()
        )
        defer { harness.cleanup() }
        let router = VFSRouter(registerDefaults: false)
        router.register(harness.provider)
        let source = s3URI(bookmark, "/foo/")
        let destination = s3URI(bookmark, "/bar/")

        let error = await expectVFSError {
            try await router.move(from: source, to: destination)
        }
        if let error, case .identityMismatch = error {
            // Expected: member B's x-amz-copy-source-if-match 412 is a source-version conflict.
        } else {
            Issue.record("Expected identityMismatch (not alreadyExists) for second-member source change, got \(String(describing: error))")
        }

        // Previously copied A (and the marker) were rolled back; both sources (B's new version) remain.
        let snapshot = fake.snapshot()
        #expect(snapshot["foo/a.txt"] == Data("AAA".utf8))
        #expect(snapshot["foo/b.txt"] == Data("BBB-NEW".utf8))
        #expect(snapshot["foo/"] == Data())
        #expect(!fake.keys().contains { $0.hasPrefix("bar") })

        let requests = RemoteMockURLProtocol.state.recordedRequests()
        let copyB = try #require(requests.first { $0.method == "PUT" && $0.path == "/bar/b.txt" })
        #expect(copyB.header("x-amz-copy-source-if-match") == "\"src-b-v1\"")
        #expect(remoteAuthorizationSignedHeaders(copyB).contains("x-amz-copy-source-if-match"))
        // No source DELETE was sent; only the A/marker destination rollback deletes happened.
        #expect(!requests.contains { $0.method == "DELETE" && $0.path.hasPrefix("/foo/") })
        let rollbackDeletes = requests.filter { $0.method == "DELETE" }
        #expect(Set(rollbackDeletes.map(\.path)) == ["/bar/", "/bar/a.txt"])
        let rollbackHeaders = Dictionary(uniqueKeysWithValues: rollbackDeletes.map { ($0.path, $0.header("If-Match") ?? "") })
        #expect(rollbackHeaders["/bar/"] == "\"dst-marker-v1\"")
        #expect(rollbackHeaders["/bar/a.txt"] == "\"dst-a-v1\"")

        // True target-name competition still reports alreadyExists (not identityMismatch).
        let raceFake = RemoteS3Fake(
            objects: ["foo/": Data(), "foo/a.txt": Data("AAA".utf8)],
            etags: ["foo/": "src-marker-v1", "foo/a.txt": "src-a-v1"],
            racingKeys: ["bar/"],
            racingContent: Data("RACING-TARGET".utf8),
            preconditionStatusCode: 412
        )
        let raceHarness = try makeRemoteMockProvider(
            scheme: .s3,
            bookmarks: [bookmark],
            secret: "SECRETKEY",
            handler: raceFake.handler()
        )
        defer { raceHarness.cleanup() }
        let raceRouter = VFSRouter(registerDefaults: false)
        raceRouter.register(raceHarness.provider)
        let raceError = await expectVFSError {
            try await raceRouter.move(from: source, to: destination)
        }
        if let raceError, case .alreadyExists(let conflictURI) = raceError {
            #expect(conflictURI == destination)
        } else {
            Issue.record("Expected alreadyExists for a real racing target, got \(String(describing: raceError))")
        }
        #expect(raceFake.snapshot()["bar/"] == Data("RACING-TARGET".utf8))
        #expect(raceFake.snapshot()["foo/a.txt"] == Data("AAA".utf8))
    }

}

/// Small thread-safe mutable box used by tests that need shared state inside `@Sendable` mock
/// handlers / SFTP executors (request logs, simulated remote filesystems, failure switches).
final class RemoteLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&value) }
    }
}

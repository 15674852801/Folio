import Foundation
import Testing
@testable import FolioCore

// MARK: - Mock URLProtocol for RemoteFileProvider tests

/// A scripted HTTP response returned by `RemoteMockURLProtocol`.
struct RemoteMockResponse: Sendable {
    var statusCode: Int
    var headers: [String: String]
    var body: Data

    init(statusCode: Int = 200, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    init(statusCode: Int = 200, headers: [String: String] = [:], xml: String) {
        self.init(statusCode: statusCode, headers: headers, body: Data(xml.utf8))
    }
}

typealias RemoteMockHandler = @Sendable (URLRequest) async throws -> RemoteMockResponse

/// Snapshot of a request observed by `RemoteMockURLProtocol`, including the request body whether it
/// arrived as `httpBody` or as a stream (`upload(for:fromFile:)` exposes `httpBodyStream`).
struct RemoteRecordedRequest: Sendable {
    let method: String
    let url: URL
    let headers: [String: String]
    let body: Data
    let hasBodyStream: Bool
    let hasBody: Bool

    /// Request path with trailing slashes preserved and percent escapes decoded.
    ///
    /// `URL.path` strips a trailing `/` on this SDK (e.g. `/foo/` -> `/foo`), which would erase
    /// the S3 object-key vs folder-prefix distinction, so inspect the encoded path directly.
    var path: String { remotePath(of: url) }

    var queryItems: [URLQueryItem] {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    }

    func queryValue(_ name: String) -> String? {
        queryItems.first(where: { $0.name == name })?.value
    }

    func header(_ name: String) -> String? {
        headers.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
    }
}

/// Thread-safe handler + request log shared by every `RemoteMockURLProtocol` instance.
final class RemoteMockState: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: RemoteMockHandler?
    private var requests: [RemoteRecordedRequest] = []

    func begin(_ handler: @escaping RemoteMockHandler) {
        lock.withLock {
            self.handler = handler
            self.requests = []
        }
    }

    func record(_ request: RemoteRecordedRequest) -> RemoteMockHandler? {
        lock.withLock {
            requests.append(request)
            return handler
        }
    }

    func recordedRequests() -> [RemoteRecordedRequest] {
        lock.withLock { requests }
    }

    func reset() {
        lock.withLock {
            handler = nil
            requests = []
        }
    }
}

/// `URLProtocol` that serves deterministic, in-memory HTTP responses for a `URLSessionConfiguration`
/// injected into `RemoteFileProvider`. No test ever touches the network.
final class RemoteMockURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = RemoteMockState()

    private let lock = NSLock()
    private var loadingTask: Task<Void, Never>?
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let recorded = RemoteRecordedRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.readBody(from: request),
            hasBodyStream: request.httpBodyStream != nil,
            hasBody: request.httpBody != nil
        )
        guard let handler = Self.state.record(recorded) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        // Isolate the protocol instance in an explicitly `@Sendable` closure so the unstructured
        // `Task` only captures that Sendable closure (and never borrowed state from this scope).
        let deliver: @Sendable () async -> Void = { [weak self, handler, request, url] in
            guard let self, !self.stopped, !Task.isCancelled else { return }
            do {
                let mock = try await handler(request)
                guard !self.stopped, !Task.isCancelled else { return }
                guard let http = HTTPURLResponse(
                    url: url,
                    statusCode: mock.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: mock.headers
                ) else {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                if !mock.body.isEmpty {
                    self.client?.urlProtocol(self, didLoad: mock.body)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !self.stopped else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    return
                }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
        let task = Task { await deliver() }
        lock.withLock {
            if isStopped {
                task.cancel()
            } else {
                loadingTask = task
            }
        }
    }

    override func stopLoading() {
        lock.withLock {
            isStopped = true
            loadingTask?.cancel()
            loadingTask = nil
        }
    }

    private var stopped: Bool {
        lock.withLock { isStopped }
    }

    /// Reads the request body, falling back to `httpBodyStream` for upload tasks created with
    /// `URLSession.upload(for:fromFile:)`.
    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

// MARK: - Shared Test Helpers

/// Request-inspecting helpers usable inside a `RemoteMockHandler`.
func remoteQueryValue(_ request: URLRequest, _ name: String) -> String? {
    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
        .queryItems?
        .first(where: { $0.name == name })?
        .value
}

/// Path of a request URL with trailing slashes preserved and percent escapes decoded.
func remoteRequestPath(_ request: URLRequest) -> String {
    guard let url = request.url else { return "" }
    return remotePath(of: url)
}

private func remotePath(of url: URL) -> String {
    let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
    return encoded.removingPercentEncoding ?? encoded
}

func remoteHeader(_ request: URLRequest, _ name: String) -> String? {
    request.allHTTPHeaderFields?.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
}

/// Lowercased header names covered by an AWS SigV4 `Authorization` header's `SignedHeaders=` list.
func remoteAuthorizationSignedHeaders(_ request: URLRequest) -> [String] {
    guard let authorization = remoteHeader(request, "Authorization") else { return [] }
    return remoteSignedHeaderNames(fromAuthorization: authorization)
}

/// Lowercased header names covered by an AWS SigV4 `Authorization` header's `SignedHeaders=` list.
func remoteAuthorizationSignedHeaders(_ request: RemoteRecordedRequest) -> [String] {
    guard let authorization = request.header("Authorization") else { return [] }
    return remoteSignedHeaderNames(fromAuthorization: authorization)
}

private func remoteSignedHeaderNames(fromAuthorization authorization: String) -> [String] {
    guard let start = authorization.range(of: "SignedHeaders=") else {
        return []
    }
    let remainder = authorization[start.upperBound...]
    let end = remainder.firstIndex(of: ",") ?? remainder.endIndex
    return remainder[..<end].split(separator: ";").map { $0.lowercased() }
}

/// File names currently present in the provider's staged-upload directory (`FolioUploads`).
/// Used to assert a failed/aborted remote write leaves no temp residue.
func remoteUploadTempFileNames() -> Set<String> {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FolioUploads", isDirectory: true)
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return Set(names)
}

func makeRemoteMockConfiguration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RemoteMockURLProtocol.self]
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 30
    return config
}

/// Creates a disk-backed bookmark store under a unique temp directory so tests never read or write
/// the user's real `remote-bookmarks.json` / keychain. Secrets are injected via `secretResolver`.
func makeRemoteBookmarkStore(_ bookmarks: [RemoteBookmark]) throws -> (store: RemoteBookmarkStore, directory: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("RemoteProviderAuditTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let keychain = KeychainCredentialStore(service: "com.folio.tests.remote-provider.\(UUID().uuidString)")
    let store = RemoteBookmarkStore(
        storageURL: directory.appendingPathComponent("remote-bookmarks.json"),
        keychain: keychain
    )
    for bookmark in bookmarks {
        try store.upsert(bookmark)
    }
    return (store, directory)
}

/// Builds a `RemoteFileProvider` wired to the mock `URLProtocol`, a throwaway bookmark store, and
/// optional injected secret / signing date.
func makeRemoteMockProvider(
    scheme: FileScheme,
    bookmarks: [RemoteBookmark],
    secret: String? = nil,
    signingDate: Date? = nil,
    handler: @escaping RemoteMockHandler
) throws -> (provider: RemoteFileProvider, cleanup: () -> Void) {
    RemoteMockURLProtocol.state.begin(handler)
    let (store, directory) = try makeRemoteBookmarkStore(bookmarks)
    let fixedDate = signingDate
    let provider = RemoteFileProvider(
        scheme: scheme,
        bookmarkStore: store,
        sessionConfiguration: makeRemoteMockConfiguration(),
        secretResolver: { _ in secret },
        signingDateProvider: { fixedDate ?? Date() }
    )
    let cleanup: () -> Void = {
        RemoteMockURLProtocol.state.reset()
        try? FileManager.default.removeItem(at: directory)
    }
    return (provider, cleanup)
}

func collectRemoteItems(_ provider: RemoteFileProvider, _ uri: FileURI, includeHidden: Bool = true) async throws -> [FileItem] {
    var items: [FileItem] = []
    for try await batch in provider.listDirectory(at: uri, options: ListOptions(includeHidden: includeHidden)) {
        items.append(contentsOf: batch)
    }
    return items
}

func readAllBytes(_ stream: any FileReadStream) async throws -> Data {
    var data = Data()
    while true {
        let chunk = try await stream.read(maxLength: 64 * 1024)
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    return data
}

/// Regular files (recursively) under `directory`; empty when the directory does not exist.
func remoteRegularFiles(under directory: URL) -> [URL] {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
    ) else { return [] }
    var files: [URL] = []
    while let url = enumerator.nextObject() as? URL {
        if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            files.append(url)
        }
    }
    return files
}

/// The provider temp directory for WebDAV/S3 one-shot downloads.
func remoteTempDirectory(for bookmark: RemoteBookmark) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("FolioRemoteTemp", isDirectory: true)
        .appendingPathComponent(bookmark.id.uuidString, isDirectory: true)
}

/// Builds an S3 `ListObjectsV2` XML page from raw object keys / common prefixes.
func s3ListXML(
    objects: [(key: String, size: Int64)] = [],
    commonPrefixes: [String] = [],
    isTruncated: Bool = false,
    nextContinuationToken: String? = nil,
    etags: [String: String]? = nil
) -> String {
    var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
    for object in objects {
        var contents = "<Contents><Key>\(object.key)</Key><LastModified>2024-01-02T03:04:05.000Z</LastModified><Size>\(object.size)</Size>"
        if let etag = etags?[object.key], !etag.isEmpty {
            contents += "<ETag>\"\(etag)\"</ETag>"
        }
        contents += "</Contents>"
        xml += contents
    }
    for prefix in commonPrefixes {
        xml += "<CommonPrefixes><Prefix>\(prefix)</Prefix></CommonPrefixes>"
    }
    xml += "<IsTruncated>\(isTruncated ? "true" : "false")</IsTruncated>"
    if let token = nextContinuationToken {
        xml += "<NextContinuationToken>\(token)</NextContinuationToken>"
    }
    xml += "</ListBucketResult>"
    return xml
}

// MARK: - Stateful S3 Fake (R3-03 / R3-06 / R3-11)

/// Deterministic in-memory S3 HTTP fake for provider-level tests. It serves `ListObjectsV2`
/// (delimiter `nil` or `/`), `PutObject`, `CopyObject` (honouring `If-None-Match: *`) and
/// `DeleteObject` (honouring `If-Match` against stored ETags), and can inject failures/races per
/// key:
/// - `copyFailureKeys` / `putFailureKeys` / `deleteFailureKeys`: destinations/sources that answer
///   HTTP 500.
/// - `racingKeys`: destination keys that "appear right before" a conditional request: the fake
///   stores `racingContent` there and answers with `preconditionStatusCode` (412 or 409).
final class RemoteS3Fake: @unchecked Sendable {
    private let lock = NSLock()
    private var objects: [String: Data]
    private var etags: [String: String]
    private var racingKeys: Set<String>
    private let copyFailureKeys: Set<String>
    private let putFailureKeys: Set<String>
    private var deleteFailureKeys: Set<String>
    /// Keys whose DELETE is actually executed server-side and then answered with a transport
    /// timeout (simulates a lost DELETE response, R4-01).
    private var deleteThenFailKeys: Set<String>
    /// Keys whose conditional DELETE answers 412/409 without deleting (simulates a concurrent
    /// remote modification between verification and conditional delete, R4-02).
    private let deletePreconditionMismatchKeys: Set<String>
    private let racingContent: Data
    private let preconditionStatusCode: Int
    /// Optional R6-02 hook: generate the CopyObject destination ETag independently from the source
    /// ETag (models SSE-KMS / re-encryption / multipart copies).
    private let copyDestinationETagProvider: (@Sendable (_ sourceKey: String, _ destinationKey: String, _ sourceETag: String) -> String?)?
    /// Optional R7-02 hook: mutate the server-side source object right before a specific CopyObject
    /// is validated (simulates another client changing a later source member between copies).
    private let copySourceChangeProvider: (@Sendable (_ sourceKey: String, _ destinationKey: String) -> (data: Data, etag: String)?)?

    init(
        objects: [String: Data] = [:],
        etags: [String: String] = [:],
        copyFailureKeys: Set<String> = [],
        putFailureKeys: Set<String> = [],
        deleteFailureKeys: Set<String> = [],
        deleteThenFailKeys: Set<String> = [],
        deletePreconditionMismatchKeys: Set<String> = [],
        racingKeys: Set<String> = [],
        racingContent: Data = Data("racing-content".utf8),
        preconditionStatusCode: Int = 412,
        copyDestinationETagProvider: (@Sendable (_ sourceKey: String, _ destinationKey: String, _ sourceETag: String) -> String?)? = nil,
        copySourceChangeProvider: (@Sendable (_ sourceKey: String, _ destinationKey: String) -> (data: Data, etag: String)?)? = nil
    ) {
        self.objects = objects
        var seededETags = etags
        for (key, data) in objects where seededETags[key] == nil {
            seededETags[key] = Self.defaultETag(key: key, data: data)
        }
        self.etags = seededETags
        self.racingKeys = racingKeys
        self.copyFailureKeys = copyFailureKeys
        self.putFailureKeys = putFailureKeys
        self.deleteFailureKeys = deleteFailureKeys
        self.deleteThenFailKeys = deleteThenFailKeys
        self.deletePreconditionMismatchKeys = deletePreconditionMismatchKeys
        self.racingContent = racingContent
        self.preconditionStatusCode = preconditionStatusCode
        self.copyDestinationETagProvider = copyDestinationETagProvider
        self.copySourceChangeProvider = copySourceChangeProvider
    }

    private static func defaultETag(key: String, data: Data) -> String {
        "etag-\(key)"
    }

    /// Test helper: overwrite an object and its ETag (simulates an external remote edit).
    func overwriteObject(_ key: String, data: Data, etag: String? = nil) {
        lock.withLock {
            objects[key] = data
            etags[key] = etag ?? "etag-\(key)-updated-\(UUID().uuidString.prefix(8))"
        }
    }

    /// Test helper: current server-side ETag for a key.
    func etag(for key: String) -> String? {
        lock.withLock { etags[key] }
    }

    /// Test helper: server-side DELETE followed by a lost response (R4-01).
    func setDeleteThenFail(_ keys: Set<String>) {
        lock.withLock { deleteThenFailKeys = keys }
    }

    /// Test helper: configure which keys' DELETE answers HTTP 500 without deleting (R4-01/R5-01).
    func setDeleteFailureKeys(_ keys: Set<String>) {
        lock.withLock { deleteFailureKeys = keys }
    }

    func snapshot() -> [String: Data] {
        lock.withLock { objects }
    }

    func keys() -> Set<String> {
        lock.withLock { Set(objects.keys) }
    }

    func handler() -> RemoteMockHandler {
        { [weak self] request in
            guard let self else { return RemoteMockResponse(statusCode: 500) }
            if request.httpMethod == "DELETE" {
                let path = remoteRequestPath(request)
                let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
                let shouldFailAfterDelete: Bool = self.lock.withLock {
                    guard self.deleteThenFailKeys.remove(key) != nil else { return false }
                    self.objects.removeValue(forKey: key)
                    self.etags.removeValue(forKey: key)
                    return true
                }
                if shouldFailAfterDelete {
                    throw URLError(.timedOut)
                }
            }
            return self.handle(request)
        }
    }

    private func handle(_ request: URLRequest) -> RemoteMockResponse {
        switch request.httpMethod ?? "GET" {
        case "HEAD":
            let path = remoteRequestPath(request)
            let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
            lock.lock()
            defer { lock.unlock() }
            guard objects[key] != nil else {
                return RemoteMockResponse(statusCode: 404)
            }
            let etag = etags[key] ?? Self.defaultETag(key: key, data: objects[key] ?? Data())
            return RemoteMockResponse(statusCode: 200, headers: ["ETag": "\"\(etag)\""])
        case "GET":
            let prefix = remoteQueryValue(request, "prefix") ?? ""
            let delimiter = remoteQueryValue(request, "delimiter")
            return listResponse(prefix: prefix, delimiter: delimiter)
        case "PUT":
            if let copySource = remoteHeader(request, "x-amz-copy-source") {
                return handleCopy(request: request, copySource: copySource)
            }
            return handlePut(request: request)
        case "DELETE":
            return handleDelete(request: request)
        default:
            return RemoteMockResponse(statusCode: 400)
        }
    }

    private func listResponse(prefix: String, delimiter: String?) -> RemoteMockResponse {
        lock.lock()
        defer { lock.unlock() }
        var contents: [(key: String, size: Int64)] = []
        var commonPrefixes: [String] = []
        for key in objects.keys.sorted() where prefix.isEmpty || key.hasPrefix(prefix) {
            let remainder = String(key.dropFirst(prefix.count))
            if remainder.isEmpty {
                contents.append((key, Int64(objects[key]?.count ?? 0)))
                continue
            }
            if let delimiter, !delimiter.isEmpty, let slash = remainder.firstIndex(of: "/") {
                let candidate = prefix + String(remainder[..<slash]) + "/"
                if !commonPrefixes.contains(candidate) { commonPrefixes.append(candidate) }
            } else {
                contents.append((key, Int64(objects[key]?.count ?? 0)))
            }
        }
        let etagSnapshot = etags
        return RemoteMockResponse(xml: s3ListXML(objects: contents, commonPrefixes: commonPrefixes, etags: etagSnapshot))
    }

    private func handlePut(request: URLRequest) -> RemoteMockResponse {
        let path = remoteRequestPath(request)
        let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
        lock.lock()
        defer { lock.unlock() }
        if remoteHeader(request, "If-None-Match") != nil {
            if racingKeys.contains(key) || objects[key] != nil {
                racingKeys.remove(key)
                if objects[key] == nil {
                    objects[key] = racingContent
                    etags[key] = "etag-\(key)-racing"
                }
                return RemoteMockResponse(statusCode: preconditionStatusCode)
            }
        }
        if putFailureKeys.contains(key) {
            return RemoteMockResponse(statusCode: 500)
        }
        objects[key] = Data("uploaded:\(key)".utf8)
        etags[key] = "etag-\(key)-put-\(UUID().uuidString.prefix(8))"
        return RemoteMockResponse(statusCode: 201)
    }

    private func handleCopy(request: URLRequest, copySource: String) -> RemoteMockResponse {
        let path = remoteRequestPath(request)
        let destinationKey = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let sourceKey = Self.copySourceKey(copySource)
        lock.lock()
        defer { lock.unlock() }
        if remoteHeader(request, "If-None-Match") != nil {
            if racingKeys.contains(destinationKey) || objects[destinationKey] != nil {
                racingKeys.remove(destinationKey)
                if objects[destinationKey] == nil {
                    objects[destinationKey] = racingContent
                    etags[destinationKey] = "etag-\(destinationKey)-racing"
                }
                return RemoteMockResponse(statusCode: preconditionStatusCode)
            }
        }
        if copyFailureKeys.contains(destinationKey) {
            return RemoteMockResponse(statusCode: 500)
        }
        // R7-02: optionally simulate another client updating the source right before this copy.
        if let change = copySourceChangeProvider?(sourceKey, destinationKey) {
            objects[sourceKey] = change.data
            etags[sourceKey] = change.etag
        }
        guard let sourceData = objects[sourceKey] else {
            return RemoteMockResponse(statusCode: 404)
        }
        let sourceETag = etags[sourceKey] ?? Self.defaultETag(key: sourceKey, data: sourceData)
        // R6-02: validate `x-amz-copy-source-if-match` like S3. A mismatching source version
        // returns 412 without creating/modifying the destination.
        if let ifMatch = remoteHeader(request, "x-amz-copy-source-if-match") {
            let expected = "\"\(sourceETag)\""
            if ifMatch != expected {
                return RemoteMockResponse(statusCode: 412)
            }
        }
        // The CopyObject destination ETag may differ from the source ETag (SSE-KMS/re-encrypt/
        // multipart). Default to the source ETag when no provider is configured.
        let destinationETag = copyDestinationETagProvider?(sourceKey, destinationKey, sourceETag) ?? sourceETag
        objects[destinationKey] = sourceData
        etags[destinationKey] = destinationETag
        return RemoteMockResponse(statusCode: 200, xml: "<CopyObjectResult><ETag>\"\(destinationETag)\"</ETag></CopyObjectResult>")
    }

    private func handleDelete(request: URLRequest) -> RemoteMockResponse {
        let path = remoteRequestPath(request)
        let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
        lock.lock()
        defer { lock.unlock() }
        if deleteFailureKeys.contains(key) {
            return RemoteMockResponse(statusCode: 500)
        }
        if deletePreconditionMismatchKeys.contains(key) {
            return RemoteMockResponse(statusCode: preconditionStatusCode)
        }
        if let ifMatch = remoteHeader(request, "If-Match") {
            let expected = etags[key].map { "\"\($0)\"" } ?? "\"<none>\""
            if ifMatch != expected {
                return RemoteMockResponse(statusCode: preconditionStatusCode)
            }
        }
        objects.removeValue(forKey: key)
        etags.removeValue(forKey: key)
        return RemoteMockResponse(statusCode: 204)
    }

    /// Normalizes an `x-amz-copy-source` header value (`/bucket/key%20x`) to the stored object key.
    private static func copySourceKey(_ copySource: String) -> String {
        var value = copySource
        if value.hasPrefix("/") { value.removeFirst() }
        let prefix = "bucket/"
        if value.hasPrefix(prefix) { value.removeFirst(prefix.count) }
        return value.removingPercentEncoding ?? value
    }
}

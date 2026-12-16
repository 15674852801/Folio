import FolioCore
import Foundation
import Testing

// MARK: - Shared Test Support for FolioAppTests

/// Configurable in-memory provider used by the FolioApp regression tests.
///
/// Defaults model a remote VFS provider (`.remoteFull`: read/write/rename/move/delete, no Trash).
/// Listing is served verbatim from `setListedItems` so tests can inject duplicate URIs or S3
/// object/prefix pairs; `metadata` (and therefore `probeItem`) throws `probeError` when configured
/// and otherwise resolves seeded `existingItems` or `VFSError.notFound`.
final class AppTestMockProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme
    let capabilities: ProviderCapabilities

    private let lock = NSLock()
    private var listedItems: [FileURI: [FileItem]] = [:]
    private var existingItems: [FileURI: FileItem] = [:]
    private var probeError: (any Error)?
    private var _trashCalls: [FileURI] = []
    private var _deleteCalls: [FileURI] = []
    private var _createFileCalls: [FileURI] = []
    private var _createDirectoryCalls: [FileURI] = []
    private var failingDeleteURIs: Set<FileURI> = []
    private var listingBatches: [FileURI: [[FileItem]]] = [:]
    private var listingDelays: [FileURI: UInt64] = [:]

    init(scheme: FileScheme, capabilities: ProviderCapabilities = .remoteFull) {
        self.scheme = scheme
        self.capabilities = capabilities
    }

    // MARK: Configuration

    func setListedItems(_ items: [FileItem], for directory: FileURI) {
        lock.withLock { listedItems[directory] = items }
    }

    /// Serves `directory` as a sequence of streaming batches (yielded one at a time, with
    /// `batchDelayNanoseconds` between yields). Used to exercise progressive first paint and
    /// superseded-load / generation-guard behavior deterministically.
    func setListingBatches(
        _ batches: [[FileItem]],
        for directory: FileURI,
        batchDelayNanoseconds: UInt64 = 0
    ) {
        lock.withLock {
            listingBatches[directory] = batches
            if batchDelayNanoseconds > 0 {
                listingDelays[directory] = batchDelayNanoseconds
            } else {
                listingDelays.removeValue(forKey: directory)
            }
        }
    }

    /// Adds a delay before the single listing yield (for cancellation / in-flight load tests).
    func setListingDelay(nanoseconds: UInt64, for directory: FileURI) {
        lock.withLock {
            listingBatches[directory] = nil
            if nanoseconds > 0 {
                listingDelays[directory] = nanoseconds
            } else {
                listingDelays.removeValue(forKey: directory)
            }
        }
    }

    func clearListingBatches(for directory: FileURI) {
        lock.withLock {
            listingBatches.removeValue(forKey: directory)
            listingDelays.removeValue(forKey: directory)
        }
    }

    func seedExisting(_ item: FileItem) {
        lock.withLock { existingItems[item.uri] = item }
    }

    func setProbeError(_ error: Error?) {
        lock.withLock { probeError = error }
    }

    func failDelete(for uri: FileURI) {
        lock.withLock { _ = failingDeleteURIs.insert(uri) }
    }

    // MARK: Observation

    var trashCalls: [FileURI] { lock.withLock { _trashCalls } }
    var deleteCalls: [FileURI] { lock.withLock { _deleteCalls } }
    var createFileCalls: [FileURI] { lock.withLock { _createFileCalls } }
    var createDirectoryCalls: [FileURI] { lock.withLock { _createDirectoryCalls } }

    func isIntact(_ uri: FileURI) -> Bool {
        lock.withLock { existingItems[uri] != nil }
    }

    // MARK: FileSystemProvider

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let (batches, delay): ([[FileItem]], UInt64) = lock.withLock {
            let configured: [[FileItem]]
            if let explicit = listingBatches[uri] {
                configured = explicit.map { batch in
                    batch.filter { options.includeHidden || !$0.isHidden }
                }
            } else {
                let items = (listedItems[uri] ?? []).filter { options.includeHidden || !$0.isHidden }
                configured = items.isEmpty ? [] : [items]
            }
            return (configured, listingDelays[uri] ?? 0)
        }
        return AsyncThrowingStream { continuation in
            if batches.isEmpty {
                continuation.finish()
                return
            }
            if delay == 0 {
                for batch in batches where !batch.isEmpty {
                    continuation.yield(batch)
                }
                continuation.finish()
                return
            }
            let task = Task {
                for batch in batches {
                    try? await Task.sleep(nanoseconds: delay)
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }
                    if !batch.isEmpty {
                        continuation.yield(batch)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        try lock.withLock {
            if let probeError { throw probeError }
            if let item = existingItems[uri] { return item }
            throw VFSError.notFound(uri)
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        throw VFSError.unsupportedOperation("AppTestMockProvider does not support reads")
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        throw VFSError.unsupportedOperation("AppTestMockProvider does not support writes")
    }

    func createDirectory(at uri: FileURI) async throws {
        lock.withLock {
            _createDirectoryCalls.append(uri)
            existingItems[uri] = FileItem(uri: uri, name: uri.lastPathComponent, kind: .folder)
        }
    }

    func createFile(at uri: FileURI, contents: Data) async throws {
        lock.withLock {
            _createFileCalls.append(uri)
            existingItems[uri] = FileItem(
                uri: uri,
                name: uri.lastPathComponent,
                kind: .regularFile,
                size: Int64(contents.count)
            )
        }
    }

    /// R3-05: new-file creation now goes through the exclusive primitive; mirror the legacy mock
    /// behavior (the mock has no real race window) while keeping `createFileCalls` observable.
    func createFileExclusive(at uri: FileURI, contents: Data) async throws {
        try await createFile(at: uri, contents: contents)
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.unsupportedOperation("AppTestMockProvider does not support move")
    }

    func copy(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.unsupportedOperation("AppTestMockProvider does not support copy")
    }

    func trash(itemAt uri: FileURI) async throws {
        lock.withLock { _trashCalls.append(uri) }
        throw VFSError.unsupportedOperation("远程文件系统不支持移至废纸篓")
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        try lock.withLock {
            if failingDeleteURIs.contains(uri) {
                throw VFSError.remoteError("mock delete failure")
            }
            _deleteCalls.append(uri)
            guard existingItems.removeValue(forKey: uri) != nil else {
                throw VFSError.notFound(uri)
            }
        }
    }

    func removeEmptyDirectory(at uri: FileURI) async throws {
        throw VFSError.unsupportedOperation("AppTestMockProvider does not support rmdir")
    }

    func materializeToLocalTemp(uri: FileURI) async throws -> URL {
        throw VFSError.unsupportedOperation("AppTestMockProvider does not support materialize")
    }
}

/// Thread-safe recorder for the `@Sendable` confirmation handlers.
final class ConfirmationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let shouldConfirm: Bool
    private var _calls: [[FileURI]] = []
    private var _volumeNames: [String] = []

    init(shouldConfirm: Bool) {
        self.shouldConfirm = shouldConfirm
    }

    func record(_ uris: [FileURI], _ volumeName: String) -> Bool {
        lock.withLock {
            _calls.append(uris)
            _volumeNames.append(volumeName)
            return shouldConfirm
        }
    }

    var calls: [[FileURI]] { lock.withLock { _calls } }
    var volumeNames: [String] { lock.withLock { _volumeNames } }
}

/// Polls a main-actor condition until it becomes true or the timeout elapses. Used for
/// fire-and-forget `Task` entry points (`trashItems`, `createNewFile`, ...) and async pane loads.
@MainActor
func waitForCondition(timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

/// Creates a unique temporary directory and returns it (caller removes it in `defer`/`deinit`).
func makeUniqueTempDir(_ label: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

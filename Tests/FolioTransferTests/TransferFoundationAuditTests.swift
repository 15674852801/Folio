import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

/// Minimal remote-like provider used to exercise TrashCoordinator's supported-remote fallback.
private final class TrashProbeProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme
    let capabilities: ProviderCapabilities
    private let lock = NSLock()
    private var deleted: [String] = []
    private var trashed: [String] = []
    private let trashError: VFSError?

    init(scheme: FileScheme, capabilities: ProviderCapabilities, trashError: VFSError? = nil) {
        self.scheme = scheme
        self.capabilities = capabilities
        self.trashError = trashError
    }

    var deletedPaths: [String] { lock.withLock { deleted } }
    var trashedPaths: [String] { lock.withLock { trashed } }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        FileItem(uri: uri, name: uri.lastPathComponent, kind: .regularFile, size: 0)
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        MemoryFileReadStream(data: Data())
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        throw VFSError.unsupportedOperation("not needed")
    }

    func createDirectory(at uri: FileURI) async throws {}

    func move(from source: FileURI, to destination: FileURI) async throws {
        throw VFSError.unsupportedOperation("not needed")
    }

    func trash(itemAt uri: FileURI) async throws {
        lock.withLock { trashed.append(uri.path) }
        if let trashError { throw trashError }
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        lock.withLock { deleted.append(uri.path) }
    }
}

@Suite("Transfer Foundation — throwing keep-both probe")
struct TransferFoundationAuditTests {
    @Test("uniqueKeepBothURIThrowing propagates probe failures instead of treating the name as free")
    func keepBothProbeErrorPropagates() async {
        let target = FileURI.file("/tmp/FolioKeepBoth/photo.png")
        struct ProbeFailure: Error, Equatable {}
        do {
            _ = try await ConflictResolver.uniqueKeepBothURIThrowing(for: target, isDirectory: false) { _ in
                throw ProbeFailure()
            }
            Issue.record("Expected the probe error to propagate")
        } catch let error as ProbeFailure {
            #expect(error == ProbeFailure())
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("uniqueKeepBothURIThrowing skips occupied names and generates Finder-style suffixes")
    func keepBothSkipsOccupied() async throws {
        let target = FileURI.file("/tmp/FolioKeepBoth/report.tar.gz")
        let occupied: Set<FileURI> = [
            target,
            FileURI.file("/tmp/FolioKeepBoth/report 2.tar.gz"),
            FileURI.file("/tmp/FolioKeepBoth/report 3.tar.gz")
        ]
        let result = try await ConflictResolver.uniqueKeepBothURIThrowing(for: target, isDirectory: false) { uri in
            occupied.contains(uri)
        }
        #expect(result == FileURI.file("/tmp/FolioKeepBoth/report 4.tar.gz"))

        let folderTarget = FileURI.file("/tmp/FolioKeepBoth/Folder")
        let folderResult = try await ConflictResolver.uniqueKeepBothURIThrowing(for: folderTarget, isDirectory: true) { uri in
            uri == folderTarget
        }
        #expect(folderResult == FileURI.file("/tmp/FolioKeepBoth/Folder 2"))
    }

    @Test("TrashCoordinator reports an accurate partial result when trashing supported items fails after a confirmed permanent delete")
    @MainActor
    func trashCoordinatorPartialPermanentAndTrashFailure() async throws {
        let router = VFSRouter(registerDefaults: false)
        let unsupportedProvider = TrashProbeProvider(scheme: .sftp, capabilities: .remoteFull)
        let supportedProvider = TrashProbeProvider(
            scheme: .webdav,
            capabilities: [.read, .write, .move, .trash, .deletePermanently],
            trashError: .remoteError("mock trash failure")
        )
        router.register(unsupportedProvider)
        router.register(supportedProvider)
        let undo = UndoTransactionManager(router: router)
        let coordinator = TrashCoordinator(router: router, undoManager: undo)

        let unsupportedURI = FileURI.remote(scheme: .sftp, host: "srv-a", path: "/gone.txt")
        let supportedURI = FileURI.remote(scheme: .webdav, host: "srv-b", path: "/maybe-trash.txt")

        final class ConfirmationRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var uris: [FileURI] = []
            func record(_ newURIs: [FileURI]) { lock.withLock { uris = newURIs } }
            var snapshot: [FileURI] { lock.withLock { uris } }
        }
        let recorder = ConfirmationRecorder()
        do {
            _ = try await coordinator.trash(uris: [unsupportedURI, supportedURI]) { unsupported, _ in
                recorder.record(unsupported)
                return true
            }
            Issue.record("Expected partial failure when the supported Trash operation fails")
        } catch let error as TrashCoordinatorError {
            #expect(error == .partialPermanentDeletionAndTrashFailure(
                deletedCount: 1,
                underlying: "远程连接错误：mock trash failure"
            ))
            #expect(error.localizedDescription == "已永久删除 1 项，但后续移至废纸篓失败：远程连接错误：mock trash failure")
        }

        #expect(recorder.snapshot == [unsupportedURI])
        #expect(unsupportedProvider.deletedPaths == ["/gone.txt"])
        #expect(supportedProvider.trashedPaths == ["/maybe-trash.txt"])
        #expect(undo.undoStack.isEmpty)
    }
}

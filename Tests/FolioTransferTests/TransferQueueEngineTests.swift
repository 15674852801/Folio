import AppKit
import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - In-Memory Mock Provider for Cross-VFS & Deterministic Pause/Cancel Tests

private final class MockRemoteProvider: FileSystemProvider, @unchecked Sendable {
    let scheme: FileScheme
    let capabilities: ProviderCapabilities = .remoteFull

    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var directories: Set<String> = ["/"]
    private let readDelayNanoseconds: UInt64

    init(scheme: FileScheme = .sftp, readDelayNanoseconds: UInt64 = 0) {
        self.scheme = scheme
        self.readDelayNanoseconds = readDelayNanoseconds
    }

    func seedFile(path: String, data: Data) {
        lock.withLock {
            let norm = Self.normalize(path)
            files[norm] = data
            var parent = (norm as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "/" {
                directories.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
    }

    func readStoredFile(path: String) -> Data? {
        lock.withLock { files[Self.normalize(path)] }
    }

    func listDirectory(at uri: FileURI, options: ListOptions) -> AsyncThrowingStream<[FileItem], Error> {
        let dir = Self.normalize(uri.path)
        let host = uri.host ?? "mock"
        let items: [FileItem] = lock.withLock {
            var collected: [FileItem] = []
            for d in directories where d != "/" && (d as NSString).deletingLastPathComponent == dir {
                let name = (d as NSString).lastPathComponent
                collected.append(FileItem(
                    uri: FileURI.remote(scheme: scheme, host: host, path: d),
                    name: name,
                    kind: .folder
                ))
            }
            for (p, data) in files where (p as NSString).deletingLastPathComponent == dir {
                let name = (p as NSString).lastPathComponent
                collected.append(FileItem(
                    uri: FileURI.remote(scheme: scheme, host: host, path: p),
                    name: name,
                    kind: .regularFile,
                    size: Int64(data.count)
                ))
            }
            return options.apply(to: collected)
        }

        return AsyncThrowingStream { continuation in
            if !items.isEmpty {
                continuation.yield(items)
            }
            continuation.finish()
        }
    }

    func metadata(for uri: FileURI) async throws -> FileItem {
        let norm = Self.normalize(uri.path)
        return try lock.withLock {
            if directories.contains(norm) {
                return FileItem(
                    uri: uri,
                    name: norm == "/" ? "/" : (norm as NSString).lastPathComponent,
                    kind: .folder
                )
            }
            if let data = files[norm] {
                return FileItem(
                    uri: uri,
                    name: (norm as NSString).lastPathComponent,
                    kind: .regularFile,
                    size: Int64(data.count)
                )
            }
            throw VFSError.notFound(uri)
        }
    }

    func openReadStream(at uri: FileURI) async throws -> any FileReadStream {
        let norm = Self.normalize(uri.path)
        let data: Data = try lock.withLock {
            guard let existing = files[norm] else { throw VFSError.notFound(uri) }
            return existing
        }
        return ThrottledMemoryReadStream(data: data, delayNanoseconds: readDelayNanoseconds)
    }

    func openWriteStream(at uri: FileURI, expectedSize: Int64?) async throws -> any FileWriteStream {
        let norm = Self.normalize(uri.path)
        return CallbackWriteStream { [weak self] committedData in
            self?.seedFile(path: norm, data: committedData)
        }
    }

    func createDirectory(at uri: FileURI) async throws {
        lock.withLock {
            _ = directories.insert(Self.normalize(uri.path))
        }
    }

    func move(from source: FileURI, to destination: FileURI) async throws {
        let src = Self.normalize(source.path)
        let dst = Self.normalize(destination.path)
        try lock.withLock {
            guard let data = files.removeValue(forKey: src) else {
                throw VFSError.notFound(source)
            }
            files[dst] = data
        }
    }

    func trash(itemAt uri: FileURI) async throws {
        try await deletePermanently(itemAt: uri)
    }

    func deletePermanently(itemAt uri: FileURI) async throws {
        let norm = Self.normalize(uri.path)
        lock.withLock {
            files.removeValue(forKey: norm)
            directories.remove(norm)
        }
    }

    private static func normalize(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path.hasPrefix("/") ? path : "/\(path)"
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

private final class ThrottledMemoryReadStream: FileReadStream, @unchecked Sendable {
    private let data: Data
    private let delayNanoseconds: UInt64
    private let lock = NSLock()
    private var offset = 0

    var totalBytes: Int64? { Int64(data.count) }

    init(data: Data, delayNanoseconds: UInt64) {
        self.data = data
        self.delayNanoseconds = delayNanoseconds
    }

    func read(maxLength: Int) async throws -> Data {
        try Task.checkCancellation()
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        return lock.withLock {
            guard offset < data.count else { return Data() }
            let end = min(offset + maxLength, data.count)
            let chunk = data.subdata(in: offset..<end)
            offset = end
            return chunk
        }
    }

    func close() async throws {
        lock.withLock { offset = data.count }
    }
}

private final class CallbackWriteStream: FileWriteStream, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var closed = false
    private let onClose: @Sendable (Data) -> Void

    init(onClose: @escaping @Sendable (Data) -> Void) {
        self.onClose = onClose
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        lock.withLock { buffer.append(data) }
    }

    func close() async throws {
        let finalData: Data? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            return buffer
        }
        if let finalData {
            onClose(finalData)
        }
    }
}

// MARK: - TransferQueueEngine & ConflictResolver Tests

@Suite("TransferQueueEngine")
@MainActor
final class TransferQueueEngineTests {
    private let tempDir: URL

    init() throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioTransferQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeSubdir(_ name: String) throws -> FileURI {
        let url = tempDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return FileURI.fileURL(url)
    }

    private func writeFile(_ relativePath: String, data: Data) throws -> FileURI {
        let url = tempDir.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return FileURI.fileURL(url)
    }

    private func makeHarness(
        router: VFSRouter = .shared,
        chunkSize: Int = 64 * 1024
    ) -> (TransferQueueEngine, ConflictResolver, UndoTransactionManager, CutboardState, NSPasteboard) {
        let pb = NSPasteboard.withUniqueName()
        let resolver = ConflictResolver()
        let undo = UndoTransactionManager(router: router)
        let cutboard = CutboardState(pasteboard: pb)
        let engine = TransferQueueEngine(
            router: router,
            conflictResolver: resolver,
            undoManager: undo,
            cutboard: cutboard,
            maxConcurrentJobs: 2,
            chunkSize: chunkSize
        )
        return (engine, resolver, undo, cutboard, pb)
    }

    @Test("Local recursive copy streams bytes accurately and records history")
    func localRecursiveCopyAndHistorySnapshot() async throws {
        let (engine, _, _, _, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        _ = try makeSubdir("source/nested")
        let dstDir = try makeSubdir("dest")
        let payload = Data(repeating: 0xAB, count: 180 * 1024)
        _ = try writeFile("source/nested/big.bin", data: payload)
        _ = try writeFile("source/readme.txt", data: Data("hello folio".utf8))

        let rootSource = FileURI.fileURL(tempDir.appendingPathComponent("source"))
        let jobID = try #require(await engine.enqueueAsync(kind: .copy, sources: [rootSource], destinationDirectory: dstDir))
        let finalJob = await engine.waitForJob(jobID)

        #expect(finalJob?.status == .completed)
        #expect(finalJob?.progress == 1.0)
        #expect(engine.activeJobs.isEmpty)
        #expect(engine.historyJobs.first?.id == jobID)

        let copiedBin = tempDir.appendingPathComponent("dest/source/nested/big.bin")
        let copiedTxt = tempDir.appendingPathComponent("dest/source/readme.txt")
        #expect(try Data(contentsOf: copiedBin) == payload)
        #expect(try String(contentsOf: copiedTxt, encoding: .utf8) == "hello folio")
        #expect(FileManager.default.fileExists(atPath: rootSource.path))
    }

    @Test("Local atomic move integrates with CutboardState and UndoTransactionManager")
    func localAtomicMoveIntegratesWithCutboardAndUndo() async throws {
        let (engine, _, undo, cutboard, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        let srcFile = try writeFile("inbox/report.txt", data: Data("quarterly".utf8))
        let dstDir = try makeSubdir("archive")

        cutboard.cut([srcFile])
        #expect(cutboard.isCut(srcFile))

        let jobID = try #require(engine.pasteFromCutboard(to: dstDir))
        var snapshot = await engine.waitForJob(jobID)
        if snapshot == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
            snapshot = await engine.waitForJob(jobID)
        }
        #expect(snapshot?.status == .completed)

        let expectedDst = dstDir.appendingPathComponent("report.txt")
        #expect(!FileManager.default.fileExists(atPath: srcFile.path))
        #expect(FileManager.default.fileExists(atPath: expectedDst.path))
        #expect(!cutboard.isCut(srcFile))
        #expect(undo.canUndo)

        // Cmd+Z moves the file back!
        _ = try await undo.undo()
        #expect(FileManager.default.fileExists(atPath: srcFile.path))
        #expect(!FileManager.default.fileExists(atPath: expectedDst.path))
    }

    @Test("Interactive conflict resolution handles skip, replace, and keepBoth")
    func interactiveConflictSkipReplaceKeepBoth() async throws {
        let (engine, resolver, _, _, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        _ = try makeSubdir("src")
        let dstDir = try makeSubdir("dst")

        let srcA = try writeFile("src/a.txt", data: Data("NEW-A".utf8))
        let srcB = try writeFile("src/b.txt", data: Data("NEW-B".utf8))
        let srcC = try writeFile("src/c.txt", data: Data("NEW-C".utf8))

        let dstA = try writeFile("dst/a.txt", data: Data("OLD-A".utf8))
        let dstB = try writeFile("dst/b.txt", data: Data("OLD-B".utf8))
        let dstC = try writeFile("dst/c.txt", data: Data("OLD-C".utf8))

        let jobID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [srcA, srcB, srcC],
            destinationDirectory: dstDir
        ))

        // Conflict 1: a.txt -> skip
        let prompt1 = try await waitForActivePrompt(resolver: resolver)
        #expect(prompt1.fileName == "a.txt")
        #expect(prompt1.sourceSize == 5)
        #expect(prompt1.destinationSize == 5)
        resolver.resolveCurrent(with: .skip)

        // Conflict 2: b.txt -> replace
        let prompt2 = try await waitForActivePrompt(resolver: resolver, excludingID: prompt1.id)
        #expect(prompt2.fileName == "b.txt")
        resolver.resolveCurrent(with: .replace)

        // Conflict 3: c.txt -> keepBoth
        let prompt3 = try await waitForActivePrompt(resolver: resolver, excludingID: prompt2.id)
        #expect(prompt3.fileName == "c.txt")
        resolver.resolveCurrent(with: .keepBoth)

        let result = await engine.waitForJob(jobID)
        #expect(result?.status == .completed)

        #expect(try String(contentsOf: try #require(dstA.localFileURL), encoding: .utf8) == "OLD-A")
        #expect(try String(contentsOf: try #require(dstB.localFileURL), encoding: .utf8) == "NEW-B")
        #expect(try String(contentsOf: try #require(dstC.localFileURL), encoding: .utf8) == "OLD-C")
        let keepBothC = tempDir.appendingPathComponent("dst/c 2.txt")
        #expect(try String(contentsOf: keepBothC, encoding: .utf8) == "NEW-C")
    }

    @Test("Conflict mergeFolder and applyToAll auto-resolve subsequent conflicts")
    func conflictApplyToAllAndMergeFolder() async throws {
        let (engine, resolver, _, _, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        _ = try writeFile("srcFolder/shared.txt", data: Data("FROM-SRC".utf8))
        _ = try writeFile("srcFolder/onlySrc.txt", data: Data("ONLY-SRC".utf8))
        _ = try writeFile("srcFolder/shared2.txt", data: Data("FROM-SRC-2".utf8))

        _ = try writeFile("dst/srcFolder/shared.txt", data: Data("FROM-DST".utf8))
        _ = try writeFile("dst/srcFolder/shared2.txt", data: Data("FROM-DST-2".utf8))
        _ = try writeFile("dst/srcFolder/onlyDst.txt", data: Data("ONLY-DST".utf8))

        let srcFolder = FileURI.fileURL(tempDir.appendingPathComponent("srcFolder"))
        let dstDir = FileURI.fileURL(tempDir.appendingPathComponent("dst"))

        let jobID = try #require(await engine.enqueueAsync(kind: .copy, sources: [srcFolder], destinationDirectory: dstDir))

        // Folder conflict -> mergeFolder
        let folderPrompt = try await waitForActivePrompt(resolver: resolver)
        #expect(folderPrompt.isFolderConflict)
        #expect(folderPrompt.availableResolutions.contains(.mergeFolder))
        resolver.resolveCurrent(with: .mergeFolder, applyToAll: false)

        // First inner file conflict -> replace + applyToAll
        let filePrompt = try await waitForActivePrompt(resolver: resolver, excludingID: folderPrompt.id)
        #expect(!filePrompt.isFolderConflict)
        resolver.resolveCurrent(with: .replace, applyToAll: true)

        let result = await engine.waitForJob(jobID)
        #expect(result?.status == .completed)
        #expect(resolver.activePrompt == nil)

        #expect(try String(contentsOf: tempDir.appendingPathComponent("dst/srcFolder/shared.txt"), encoding: .utf8) == "FROM-SRC")
        #expect(try String(contentsOf: tempDir.appendingPathComponent("dst/srcFolder/shared2.txt"), encoding: .utf8) == "FROM-SRC-2")
        #expect(try String(contentsOf: tempDir.appendingPathComponent("dst/srcFolder/onlySrc.txt"), encoding: .utf8) == "ONLY-SRC")
        #expect(try String(contentsOf: tempDir.appendingPathComponent("dst/srcFolder/onlyDst.txt"), encoding: .utf8) == "ONLY-DST")
    }

    @Test("Cancelling a job while suspended on a conflict unblocks immediately")
    func cancelWhileSuspendedOnConflictPrompt() async throws {
        let (engine, resolver, _, _, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        let src = try writeFile("s/item.txt", data: Data("new".utf8))
        _ = try writeFile("d/item.txt", data: Data("old".utf8))
        let dstDir = FileURI.fileURL(tempDir.appendingPathComponent("d"))

        let jobID = try #require(await engine.enqueueAsync(kind: .copy, sources: [src], destinationDirectory: dstDir))
        _ = try await waitForActivePrompt(resolver: resolver)

        engine.cancel(jobID: jobID)
        let finalJob = await engine.waitForJob(jobID)

        #expect(finalJob?.status == .cancelled)
        #expect(resolver.activePrompt == nil)
    }

    @Test("Cross-provider upload and download streams seamlessly between Local and Remote providers")
    func crossProviderUploadAndDownloadStreaming() async throws {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let mockRemote = MockRemoteProvider(scheme: .sftp)
        router.register(mockRemote)

        let (engine, _, _, _, pb) = makeHarness(router: router, chunkSize: 16 * 1024)
        defer { pb.releaseGlobally() }

        let localPayload = Data((0..<(64 * 1024)).map { UInt8($0 % 251) })
        let localFile = try writeFile("upload-me.bin", data: localPayload)

        let remoteDir = FileURI.remote(scheme: .sftp, host: "srv", path: "/uploads")
        try await router.createDirectory(at: remoteDir)

        // Upload local -> mock SFTP
        let uploadID = try #require(await engine.enqueueAsync(kind: .upload, sources: [localFile], destinationDirectory: remoteDir))
        let uploadJob = await engine.waitForJob(uploadID)
        #expect(uploadJob?.status == .completed)
        #expect(mockRemote.readStoredFile(path: "/uploads/upload-me.bin") == localPayload)

        // Download mock SFTP -> local
        let remoteFile = remoteDir.appendingPathComponent("upload-me.bin")
        let downloadDir = try makeSubdir("downloads")
        let downloadID = try #require(await engine.enqueueAsync(kind: .download, sources: [remoteFile], destinationDirectory: downloadDir))
        let downloadJob = await engine.waitForJob(downloadID)
        #expect(downloadJob?.status == .completed)

        let downloadedURL = try #require(downloadDir.localFileURL).appendingPathComponent("upload-me.bin")
        #expect(try Data(contentsOf: downloadedURL) == localPayload)
    }

    @Test("Pause, resume, and mid-stream cancel with partial cleanup")
    func pauseResumeAndCancelMidStream() async throws {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        let slowRemote = MockRemoteProvider(scheme: .sftp, readDelayNanoseconds: 25_000_000)
        router.register(slowRemote)

        let payload = Data(repeating: 0x5A, count: 80 * 1024)
        slowRemote.seedFile(path: "/slow.bin", data: payload)

        let (engine, _, _, _, pb) = makeHarness(router: router, chunkSize: 8 * 1024)
        defer { pb.releaseGlobally() }

        let remoteFile = FileURI.remote(scheme: .sftp, host: "srv", path: "/slow.bin")
        let dstDir = try makeSubdir("dl-pause")

        // 1. Pause & Resume to completion
        let jobID = try #require(await engine.enqueueAsync(kind: .download, sources: [remoteFile], destinationDirectory: dstDir))
        try await Task.sleep(nanoseconds: 40_000_000)
        await engine.actor.pause(jobID: jobID)

        let pausedSnapshot = await engine.actor.currentSnapshot().activeJobs.first { $0.id == jobID }
        #expect(pausedSnapshot?.status == .paused)
        let bytesAtPause = pausedSnapshot?.completedBytes ?? 0

        try await Task.sleep(nanoseconds: 80_000_000)
        let stillPaused = await engine.actor.currentSnapshot().activeJobs.first { $0.id == jobID }
        #expect(stillPaused?.status == .paused)
        #expect((stillPaused?.completedBytes ?? 0) - bytesAtPause <= 8 * 1024)

        await engine.actor.resume(jobID: jobID)
        let finished = await engine.waitForJob(jobID)
        #expect(finished?.status == .completed)
        #expect(finished?.progress == 1.0)
        let dlFile = try #require(dstDir.localFileURL).appendingPathComponent("slow.bin")
        #expect(try Data(contentsOf: dlFile) == payload)

        // 2. Cancel mid-stream cleans up partial destination file
        let cancelDir = try makeSubdir("dl-cancel")
        let cancelID = try #require(await engine.enqueueAsync(kind: .download, sources: [remoteFile], destinationDirectory: cancelDir))
        try await Task.sleep(nanoseconds: 40_000_000)
        await engine.actor.cancel(jobID: cancelID)
        let cancelled = await engine.waitForJob(cancelID)

        #expect(cancelled?.status == .cancelled)
        let partialPath = try #require(cancelDir.localFileURL).appendingPathComponent("slow.bin").path
        #expect(!FileManager.default.fileExists(atPath: partialPath))
    }

    @Test("Moving a folder into itself fails safely")
    func cannotMoveFolderIntoItself() async throws {
        let (engine, _, _, _, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        let parent = try makeSubdir("parent")
        let child = try makeSubdir("parent/child")

        let jobID = try #require(await engine.enqueueAsync(kind: .move, sources: [parent], destinationDirectory: child))
        let job = await engine.waitForJob(jobID)
        if case .failed = job?.status {
            // Expected
        } else {
            Issue.record("Expected failed status when moving folder into itself, got \(String(describing: job?.status))")
        }
    }

    @Test("Copying into same directory auto-generates Finder-style keep-both copy")
    func copyToSameDirectoryUsesKeepBothAutomatically() async throws {
        let (engine, _, _, _, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        let file = try writeFile("same/photo.png", data: Data("PNG".utf8))
        let dir = file.deletingLastPathComponent

        let jobID = try #require(await engine.enqueueAsync(kind: .copy, sources: [file], destinationDirectory: dir))
        let job = await engine.waitForJob(jobID)

        #expect(job?.status == .completed)
        let dupURL = tempDir.appendingPathComponent("same/photo 2.png")
        #expect(FileManager.default.fileExists(atPath: dupURL.path))
        #expect(try String(contentsOf: dupURL, encoding: .utf8) == "PNG")
    }

    @Test("Compress and extract jobs execute end-to-end via ArchiveUtility")
    func compressAndExtractJobsEndToEnd() async throws {
        let (engine, _, _, _, pb) = makeHarness()
        defer { pb.releaseGlobally() }

        let srcFile = try writeFile("bundle/hello.txt", data: Data("zip-payload".utf8))
        let zipURI = FileURI.fileURL(tempDir.appendingPathComponent("bundle.zip"))
        // Extraction now picks a unique destination when the requested directory already exists,
        // so request an absent directory to get exactly `tempDir/extracted`.
        let extractDir = FileURI.fileURL(tempDir.appendingPathComponent("extracted"))

        let compressID = try #require(await engine.enqueueAsync(kind: .compress, sources: [srcFile], destinationDirectory: zipURI))
        let compressJob = await engine.waitForJob(compressID)
        #expect(compressJob?.status == .completed)
        #expect(FileManager.default.fileExists(atPath: zipURI.path))

        let extractID = try #require(await engine.enqueueAsync(kind: .extract, sources: [zipURI], destinationDirectory: extractDir))
        let extractJob = await engine.waitForJob(extractID)
        #expect(extractJob?.status == .completed)

        let extractedFile = tempDir.appendingPathComponent("extracted/hello.txt")
        #expect(try String(contentsOf: extractedFile, encoding: .utf8) == "zip-payload")
    }

    // MARK: - Helpers

    private func waitForActivePrompt(
        resolver: ConflictResolver,
        excludingID: UUID? = nil,
        timeoutSeconds: TimeInterval = 5.0
    ) async throws -> ConflictPrompt {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let prompt = resolver.activePrompt, prompt.id != excludingID {
                return prompt
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        Issue.record("Timed out waiting for ConflictPrompt")
        throw CancellationError()
    }
}

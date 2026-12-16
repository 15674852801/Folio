import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

// MARK: - R3-22: stored `isPausable` snapshot + actor background precompute
//
// `TransferJobSnapshot.isPausable` is a stored `Bool`: the actor evaluates ZIP pausability ONCE in
// the background when an `.extract` job is admitted (injected `pausabilityEvaluator`, production
// default `ArchiveUtility.isZIPExtractionPausable`). Rendering/reading a snapshot must never touch
// the disk or invoke the evaluator again, and enqueueing must stay off the MainActor.

private func makePausableTempDir(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@MainActor
private func pausableWaitForCondition(
    timeout: TimeInterval = 8,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

/// Waits for a job to reach a terminal state, tolerating the sync `enqueue` registration window.
@MainActor
private func pausableAwaitJob(
    _ engine: TransferQueueEngine,
    id: UUID,
    timeout: TimeInterval = 15
) async -> TransferJobSnapshot? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let job = await engine.waitForJob(id) {
            return job
        }
        if let history = engine.historyJobs.first(where: { $0.id == id }) {
            return history
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await engine.waitForJob(id)
}

/// Thread-safe count of `pausabilityEvaluator` invocations (no global mutable state).
private final class EvaluationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// Minimal multi-entry ZIP writer (stored/deflate/exotic method, optional traditional encryption
/// flag) so the tests can build real archives for `ArchiveUtility.isZIPExtractionPausable` (and
/// the R4-07 admission tests can build real failing/completing extraction fixtures).
func buildZIP(entries: [(name: String, data: Data, method: UInt16, encrypted: Bool)]) -> Data {
    func appendLE16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }
    func appendLE32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var crc = UInt32(index)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }
    func crc32(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    let dosTime: UInt16 = 0x6000
    let dosDate: UInt16 = 0x5822
    var archive = Data()
    var central = Data()

    for entry in entries {
        let flags: UInt16 = 0x0800 | (entry.encrypted ? 0x0001 : 0)
        let nameBytes = Data(entry.name.utf8)
        let crc = crc32(entry.data)
        let localOffset = UInt32(archive.count)

        appendLE32(0x0403_4B50, to: &archive)
        appendLE16(20, to: &archive)
        appendLE16(flags, to: &archive)
        appendLE16(entry.method, to: &archive)
        appendLE16(dosTime, to: &archive)
        appendLE16(dosDate, to: &archive)
        appendLE32(crc, to: &archive)
        appendLE32(UInt32(entry.data.count), to: &archive)
        appendLE32(UInt32(entry.data.count), to: &archive)
        appendLE16(UInt16(nameBytes.count), to: &archive)
        appendLE16(0, to: &archive)
        archive.append(nameBytes)
        archive.append(entry.data)

        appendLE32(0x0201_4B50, to: &central)
        appendLE16(0x031E, to: &central)
        appendLE16(20, to: &central)
        appendLE16(flags, to: &central)
        appendLE16(entry.method, to: &central)
        appendLE16(dosTime, to: &central)
        appendLE16(dosDate, to: &central)
        appendLE32(crc, to: &central)
        appendLE32(UInt32(entry.data.count), to: &central)
        appendLE32(UInt32(entry.data.count), to: &central)
        appendLE16(UInt16(nameBytes.count), to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE32(UInt32(0o100644) << 16, to: &central)
        appendLE32(localOffset, to: &central)
        central.append(nameBytes)
    }

    let centralOffset = UInt32(archive.count)
    archive.append(central)
    appendLE32(0x0605_4B50, to: &archive)
    appendLE16(0, to: &archive)
    appendLE16(0, to: &archive)
    appendLE16(UInt16(entries.count), to: &archive)
    appendLE16(UInt16(entries.count), to: &archive)
    appendLE32(UInt32(central.count), to: &archive)
    appendLE32(centralOffset, to: &archive)
    appendLE16(0, to: &archive)
    return archive
}

@Suite("R3-22: stored snapshot isPausable & background evaluation")
@MainActor
final class R3SnapshotPausableTests {
    private let root: URL

    init() throws {
        root = try makePausableTempDir("R3SnapshotPausable")
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Harness

    private func makeEngine(
        evaluator: @escaping @Sendable (String) -> Bool = { ArchiveUtility.isZIPExtractionPausable(atPath: $0) }
    ) -> TransferQueueEngine {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return TransferQueueEngine(
            router: router,
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: nil,
            maxConcurrentJobs: 1,
            pausabilityEvaluator: evaluator
        )
    }

    private func makeExtractDestination(_ name: String) throws -> FileURI {
        let dir = root.appendingPathComponent("extract-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return FileURI.fileURL(dir)
    }

    private func makeCountingEngine(_ counter: EvaluationCounter) -> TransferQueueEngine {
        makeEngine(evaluator: { path in
            counter.increment()
            return ArchiveUtility.isZIPExtractionPausable(atPath: path)
        })
    }

    // MARK: - (a) Real ZIP evaluation per job kind

    @Test("R3-22: native ZIP extract stores isPausable == true; exotic/encrypted/non-ZIP extract false; copy/move true; compress false")
    func engineStoresPausabilityPerKindAndZIPContent() async throws {
        let fm = FileManager.default
        let normalZip = root.appendingPathComponent("normal.zip")
        try buildZIP(entries: [("hello.txt", Data("hello-r3-22".utf8), 0, false)]).write(to: normalZip)
        let exoticZip = root.appendingPathComponent("exotic.zip")
        try buildZIP(entries: [("hello.txt", Data("hello-r3-22".utf8), 12, false)]).write(to: exoticZip)
        let encryptedZip = root.appendingPathComponent("encrypted.zip")
        try buildZIP(entries: [("hello.txt", Data("hello-r3-22".utf8), 0, true)]).write(to: encryptedZip)
        let notZip = root.appendingPathComponent("notzip.zip")
        try Data("this is not a zip archive".utf8).write(to: notZip)

        let counter = EvaluationCounter()
        let engine = makeCountingEngine(counter)

        // Native unencrypted stored ZIP → driven by the pausable native reader; evaluated once.
        let normalID = try #require(await engine.enqueueAsync(
            kind: .extract,
            sources: [FileURI.fileURL(normalZip)],
            destinationDirectory: try makeExtractDestination("normal")
        ))
        let normalFinal = await pausableAwaitJob(engine, id: normalID)
        #expect(normalFinal?.status == .completed)
        #expect(normalFinal?.isPausable == true)
        #expect(counter.value == 1, "one background ZIP evaluation for the native extract")

        // Exotic compression method (bzip2) requires external tools → not pausable.
        let exoticID = try #require(await engine.enqueueAsync(
            kind: .extract,
            sources: [FileURI.fileURL(exoticZip)],
            destinationDirectory: try makeExtractDestination("exotic")
        ))
        let exoticFinal = await pausableAwaitJob(engine, id: exoticID)
        #expect(exoticFinal?.isPausable == false)

        // Encrypted members cannot be paused → not pausable.
        let encryptedID = try #require(await engine.enqueueAsync(
            kind: .extract,
            sources: [FileURI.fileURL(encryptedZip)],
            destinationDirectory: try makeExtractDestination("encrypted")
        ))
        let encryptedFinal = await pausableAwaitJob(engine, id: encryptedID)
        #expect(encryptedFinal?.isPausable == false)

        // Not a ZIP at all → not pausable.
        let notZipID = try #require(await engine.enqueueAsync(
            kind: .extract,
            sources: [FileURI.fileURL(notZip)],
            destinationDirectory: try makeExtractDestination("notzip")
        ))
        let notZipFinal = await pausableAwaitJob(engine, id: notZipID)
        #expect(notZipFinal?.isPausable == false)
        #expect(counter.value == 4, "exactly one background evaluation per local extract job")

        // The stored value is carried into the published history snapshots.
        let history = engine.historyJobs
        #expect(history.first(where: { $0.id == normalID })?.isPausable == true)
        #expect(history.first(where: { $0.id == exoticID })?.isPausable == false)
        #expect(history.first(where: { $0.id == encryptedID })?.isPausable == false)
        #expect(history.first(where: { $0.id == notZipID })?.isPausable == false)

        // Stream-based copy / move are pausable without touching the ZIP evaluator.
        let copyID = try #require(await engine.enqueueAsync(
            kind: .copy,
            sources: [FileURI.fileURL(normalZip)],
            destinationDirectory: try makeExtractDestination("copy")
        ))
        let copyFinal = await pausableAwaitJob(engine, id: copyID)
        #expect(copyFinal?.status == .completed)
        #expect(copyFinal?.isPausable == true)

        let moveDestination = root.appendingPathComponent("move-dest", isDirectory: true)
        try fm.createDirectory(at: moveDestination, withIntermediateDirectories: true)
        let moveID = try #require(await engine.enqueueAsync(
            kind: .move,
            sources: [FileURI.fileURL(notZip)],
            destinationDirectory: FileURI.fileURL(moveDestination)
        ))
        let moveFinal = await pausableAwaitJob(engine, id: moveID)
        #expect(moveFinal?.status == .completed)
        #expect(moveFinal?.isPausable == true)

        // Compress runs a subprocess → never pausable, and never evaluates ZIP pausability.
        let compressDestination = FileURI.fileURL(root.appendingPathComponent("compressed-out.zip"))
        let compressID = try #require(await engine.enqueueAsync(
            kind: .compress,
            sources: [FileURI.fileURL(normalZip)],
            destinationDirectory: compressDestination
        ))
        let compressFinal = await pausableAwaitJob(engine, id: compressID)
        #expect(compressFinal?.status == .completed)
        #expect(compressFinal?.isPausable == false)
        #expect(counter.value == 4, "copy/move/compress must not run the ZIP pausability evaluator")
    }

    // MARK: - (b) Snapshot read loop never re-evaluates

    @Test("R3-22: 200 snapshot.activeJobs.isPausable reads never re-run the ZIP evaluator (one evaluation only)")
    func snapshotReadLoopDoesNotReevaluatePausability() async throws {
        let fm = FileManager.default
        // Enough entries that the native extraction stays active long enough to pause it; pausing
        // keeps the job in the active snapshot while we read it repeatedly.
        let entryCount = 2000
        let entries: [(name: String, data: Data, method: UInt16, encrypted: Bool)] = (0..<entryCount).map { index in
            ("dir/file-\(index).txt", Data("payload-\(index)".utf8), 0, false)
        }
        let zipURL = root.appendingPathComponent("many-\(entryCount).zip")
        try buildZIP(entries: entries).write(to: zipURL)
        let destURL = root.appendingPathComponent("many-dest", isDirectory: true)
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)

        let counter = EvaluationCounter()
        let engine = makeCountingEngine(counter)

        let jobID = try #require(await engine.enqueueAsync(
            kind: .extract,
            sources: [FileURI.fileURL(zipURL)],
            destinationDirectory: FileURI.fileURL(destURL)
        ))
        let appeared = await pausableWaitForCondition(timeout: 5) {
            engine.activeJobs.contains { $0.id == jobID }
        }
        #expect(appeared, "the extract job must be published to the active snapshot")
        #expect(counter.value == 1, "the background evaluator must have run exactly once before publish")

        engine.pause(jobID: jobID)
        let paused = await pausableWaitForCondition(timeout: 5) {
            engine.activeJobs.contains { $0.id == jobID && $0.status.isPaused }
        }
        #expect(paused, "the pausable native ZIP extract must reach .paused")

        // R3-22 read loop: 200 snapshot reads of the stored Bool must not call the evaluator again.
        var seenPausable: [Bool] = []
        let start = Date()
        for _ in 0..<200 {
            seenPausable = engine.snapshot.activeJobs.map(\.isPausable)
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(seenPausable == [true], "the paused extract's active snapshot must report stored isPausable == true")
        #expect(counter.value == 1, "snapshot reads must never invoke the ZIP evaluator again")
        #expect(elapsed < 0.5, "200 snapshot reads should be effectively instant, took \(elapsed)s")

        // The stored value survives into the final history snapshot after cancel/drain.
        engine.cancel(jobID: jobID)
        let drained = await pausableWaitForCondition(timeout: 10) { !engine.hasActiveJobs }
        #expect(drained, "cancelling the paused extract must drain it")
        let final = await pausableAwaitJob(engine, id: jobID)
        #expect(final?.isPausable == true)
        #expect(counter.value == 1, "cancel/drain must not re-evaluate pausability")
    }

    // MARK: - (c) Large-member ZIP: MainActor enqueue + snapshot reads stay cheap

    @Test("R3-22: a 6000-entry ZIP is admitted without MainActor parsing and snapshot reads stay cheap")
    func largeMemberZIPAdmissionAndSnapshotReadsAreFastOnMainActor() async throws {
        let fm = FileManager.default
        let entryCount = 6000
        let entries: [(name: String, data: Data, method: UInt16, encrypted: Bool)] = (0..<entryCount).map { index in
            ("members/f-\(index).txt", Data(), 0, false)
        }
        let zipURL = root.appendingPathComponent("large-\(entryCount).zip")
        try buildZIP(entries: entries).write(to: zipURL)
        let destURL = root.appendingPathComponent("large-dest", isDirectory: true)
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)

        let counter = EvaluationCounter()
        let engine = makeCountingEngine(counter)

        // Sync admission on the MainActor must return immediately: ZIP central-directory parsing
        // happens off-main in the actor's background evaluation, never in `enqueue` or a getter.
        let enqueueStart = Date()
        let jobID = try #require(engine.enqueueExtract(
            archiveURI: FileURI.fileURL(zipURL),
            to: FileURI.fileURL(destURL)
        ))
        let enqueueElapsed = Date().timeIntervalSince(enqueueStart)
        #expect(enqueueElapsed < 0.25, "sync enqueue must not parse the large ZIP on the MainActor (took \(enqueueElapsed)s)")

        // Wait for the background evaluation to finish and the job to be published (active or done).
        let published = await pausableWaitForCondition(timeout: 15) {
            engine.activeJobs.contains { $0.id == jobID } || engine.historyJobs.contains { $0.id == jobID }
        }
        #expect(published, "the large extract job should be published after background evaluation")
        #expect(counter.value == 1, "the large ZIP must be evaluated exactly once")
        let publishedJob = engine.activeJobs.first(where: { $0.id == jobID })
            ?? engine.historyJobs.first(where: { $0.id == jobID })
        #expect(publishedJob?.isPausable == true)

        // Snapshot reads on the MainActor stay cheap (no disk parse in the getter).
        let readStart = Date()
        for _ in 0..<100 {
            _ = engine.snapshot.activeJobs.map(\.isPausable)
        }
        let readElapsed = Date().timeIntervalSince(readStart)
        #expect(readElapsed < 0.25, "100 snapshot reads of the large job took \(readElapsed)s")
        #expect(counter.value == 1, "snapshot reads must not re-evaluate the large ZIP")

        // Do not wait for all 6000 files: cancel and drain.
        engine.cancel(jobID: jobID)
        let drained = await pausableWaitForCondition(timeout: 15) { !engine.hasActiveJobs }
        #expect(drained, "cancelling the large extract must drain it")
        #expect(counter.value == 1)
    }

    // MARK: - (d) Source invariants

    @Test("R3-22: TransferQueuePopover reads the stored job.isPausable and never inspects archives itself")
    func popoverReadsStoredPausablePropertyOnly() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let popoverSource = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioApp/Views/TransferQueuePopover.swift"),
            encoding: .utf8
        )
        #expect(popoverSource.contains("job.isPausable"))
        #expect(!popoverSource.contains("ArchiveUtility"))
        #expect(!popoverSource.contains("ZIPArchiveReader"))
        #expect(!popoverSource.contains("isZIPExtractionPausable"))

        // The snapshot type stores pausability; it must not expose a disk-parsing computed getter.
        let engineSource = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/FolioTransfer/TransferQueueEngine.swift"),
            encoding: .utf8
        )
        #expect(engineSource.contains("public let isPausable: Bool"))
        #expect(!engineSource.contains("public var isPausable: Bool {"))
    }
}

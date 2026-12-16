import Foundation
import Testing
import FolioCore
@testable import FolioTransfer

// MARK: - Archive Audit Regression Tests (Transfer Queue)
//
// Covers the transfer-queue half of the archive audit:
//   P0-02  enqueueCompress with an existing target -> unique actual destination, original intact,
//          `resultingDestinations` reports the real file, `snapshot.isPausable == false`.
//   P0-03  enqueueExtract into an existing directory -> unique actual destination, original intact.
//   P1-06  mid-run pause/resume/cancel of a 600+ entry ZIP extraction (native reader control),
//          pause ignored for non-pausable compress subprocess jobs, mid-run compress cancellation,
//          and `snapshot.isPausable` for copy / compress / zip extract / non-zip extract.
//
// Fixtures are raw stored ZIP bytes built in Swift (plus one real `.tar.gz` from `/usr/bin/bsdtar`).
// Every test has its own unique temp directory; tests are `@MainActor` because
// `TransferQueueEngine` is a main-actor observable facade and share one engine per test.

// MARK: - Main-Actor Polling Helpers

@MainActor
private func waitUntil(
    timeout: TimeInterval = 5.0,
    interval: UInt64 = 2_000_000,
    _ condition: () async -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: interval)
    }
    return await condition()
}

@MainActor
private func jobSnapshot(_ engine: TransferQueueEngine, _ id: UUID) async -> TransferJobSnapshot? {
    let snapshot = await engine.actor.currentSnapshot()
    if let active = snapshot.activeJobs.first(where: { $0.id == id }) { return active }
    return snapshot.historyJobs.first(where: { $0.id == id })
}

/// Waits until the job is registered on the actor (sync `enqueue*` wrappers register asynchronously),
/// then suspends until it reaches a terminal state.
@MainActor
private func waitForJob(
    _ engine: TransferQueueEngine,
    _ id: UUID,
    timeout: TimeInterval = 40
) async -> TransferJobSnapshot? {
    let registered = await waitUntil(timeout: 5, interval: 2_000_000) {
        let snapshot = await engine.actor.currentSnapshot()
        return snapshot.activeJobs.contains { $0.id == id } || snapshot.historyJobs.contains { $0.id == id }
    }
    guard registered else { return nil }
    return await engine.waitForJob(id)
}

// MARK: - Filesystem / Fixture Helpers

private func siblingEntries(in directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

private func stagingLeftovers(in directory: URL) -> [String] {
    siblingEntries(in: directory).filter { $0.contains(".folio-extract") || $0.contains(".folio-compress") }
}

private func appendLE16(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
}

private func appendLE32(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}

/// Minimal stored-only (method 0) ZIP writer for transfer fixtures. Deterministic; no extras.
private func storeZIP(_ entries: [(name: String, data: Data)]) -> Data {
    let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var crc = UInt32(index)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }
    func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    let dosTime: UInt16 = 0x6000
    let dosDate: UInt16 = 0x5822
    var local = Data()
    var central = Data()
    for entry in entries {
        let nameBytes = Data(entry.name.utf8)
        let data = entry.data
        let crc = crc32(data)
        let localOffset = UInt32(local.count)

        appendLE32(0x0403_4B50, to: &local)
        appendLE16(20, to: &local)
        appendLE16(0x0800, to: &local) // UTF-8 flag
        appendLE16(0, to: &local) // stored
        appendLE16(dosTime, to: &local)
        appendLE16(dosDate, to: &local)
        appendLE32(crc, to: &local)
        appendLE32(UInt32(data.count), to: &local)
        appendLE32(UInt32(data.count), to: &local)
        appendLE16(UInt16(nameBytes.count), to: &local)
        appendLE16(0, to: &local)
        local.append(nameBytes)
        local.append(data)

        appendLE32(0x0201_4B50, to: &central)
        appendLE16(0x031E, to: &central)
        appendLE16(20, to: &central)
        appendLE16(0x0800, to: &central)
        appendLE16(0, to: &central)
        appendLE16(dosTime, to: &central)
        appendLE16(dosDate, to: &central)
        appendLE32(crc, to: &central)
        appendLE32(UInt32(data.count), to: &central)
        appendLE32(UInt32(data.count), to: &central)
        appendLE16(UInt16(nameBytes.count), to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE32(UInt32(0o100644) << 16, to: &central)
        appendLE32(localOffset, to: &central)
        central.append(nameBytes)
    }

    var archive = Data()
    archive.append(local)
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

/// Tiled 64 KiB random block: incompressible for DEFLATE's 32 KiB window, so `zip` takes ~4 s for
/// 32 MiB — long enough to observe the hidden staging archive and cancel mid-run deterministically.
private func incompressibleData(byteCount: Int) -> Data {
    let blockSize = 64 * 1024
    var block = Data(count: blockSize)
    block.withUnsafeMutableBytes { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        var generator = SystemRandomNumberGenerator()
        for index in 0..<blockSize {
            bytes[index] = UInt8.random(in: 0...255, using: &generator)
        }
    }
    var data = Data(capacity: byteCount)
    while data.count < byteCount {
        let remaining = byteCount - data.count
        data.append(contentsOf: block.prefix(min(remaining, blockSize)))
    }
    return data
}

private func runBsdtar(_ arguments: [String], currentDirectory: URL? = nil) throws -> (status: Int32, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
    process.arguments = arguments
    if let currentDirectory {
        process.currentDirectoryURL = currentDirectory
    }
    var env = ProcessInfo.processInfo.environment
    env["LANG"] = "en_US.UTF-8"
    env["LC_CTYPE"] = "UTF-8"
    process.environment = env
    let errPipe = Pipe()
    process.standardError = errPipe
    process.standardOutput = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: stderr, as: UTF8.self))
}

// MARK: - Transfer Audit Suite

@Suite("Archive Transfer Audit (P0-02/P0-03/P1-06)")
@MainActor
final class ArchiveTransferAuditTests {
    private let tempDir: URL

    init() throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveTransferAuditTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeEngine(maxConcurrentJobs: Int = 1) -> TransferQueueEngine {
        TransferQueueEngine(
            router: VFSRouter(registerDefaults: true),
            conflictResolver: ConflictResolver(),
            undoManager: nil,
            cutboard: nil,
            maxConcurrentJobs: maxConcurrentJobs,
            chunkSize: 64 * 1024
        )
    }

    private func writeFile(_ relativePath: String, data: Data) throws -> URL {
        let url = tempDir.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    // MARK: P0-02: enqueueCompress with an existing target

    @Test("P0-02: enqueueCompress with an existing target completes to the unique actual destination and keeps the original intact")
    func p0_02_enqueueCompressWithExistingTargetCompletesToUniqueDestination() async throws {
        let work = tempDir.appendingPathComponent("compress-existing", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let source = work.appendingPathComponent("报告.txt")
        let sourceData = Data("compressed-payload\n".utf8)
        try sourceData.write(to: source)
        let existing = work.appendingPathComponent("归档.zip")
        let oldBytes = storeZIP([("old.txt", Data("OLD".utf8))])
        try oldBytes.write(to: existing)

        let engine = makeEngine()
        let jobID = try #require(engine.enqueueCompress(
            sources: [FileURI.fileURL(source)],
            to: FileURI.fileURL(existing)
        ))
        let final = try #require(await waitForJob(engine, jobID), "compress job must register and finish")
        #expect(final.status == .completed, "status: \(final.status), error: \(final.errorMessage ?? "-")")
        #expect(final.errorMessage == nil)
        #expect(final.isPausable == false, "compress jobs are subprocess-backed and must never be pausable")

        // The original target is untouched; the job wrote and reported the unique `归档 2.zip`.
        #expect(try Data(contentsOf: existing) == oldBytes, "existing target ZIP must never be modified")
        #expect(try Data(contentsOf: source) == sourceData, "source must remain intact")
        #expect(final.resultingDestinations.count == 1)
        let actualPath = try #require(final.resultingDestinations.first?.localFileURL?.path)
        let expectedPath = work.appendingPathComponent("归档 2.zip").path
        #expect(actualPath == expectedPath, "resultingDestinations must report the actual unique file, got \(actualPath)")
        #expect(FileManager.default.fileExists(atPath: expectedPath), "the unique archive file must exist")

        let reader = try ZIPArchiveReader(url: URL(fileURLWithPath: expectedPath))
        #expect(reader.entries.map(\.normalizedPath) == ["报告.txt"])
        let entry = try #require(reader.entries.first)
        #expect(try reader.readEntry(entry) == sourceData)

        #expect(stagingLeftovers(in: work).isEmpty, "no .folio-compress staging may remain: \(siblingEntries(in: work))")
        #expect(Set(siblingEntries(in: work)) == ["报告.txt", "归档.zip", "归档 2.zip"])
    }

    // MARK: P0-03: enqueueExtract into an existing directory

    @Test("P0-03: enqueueExtract into an existing directory lands in the unique actual destination and leaves the original untouched")
    func p0_03_enqueueExtractToExistingDirectoryUsesUniqueDestination() async throws {
        let work = tempDir.appendingPathComponent("extract-existing", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let zipURL = work.appendingPathComponent("bundle.zip")
        let archiveBytes = storeZIP([("hello.txt", Data("zip-payload".utf8))])
        try archiveBytes.write(to: zipURL)
        let existingDir = work.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let existingDoc = existingDir.appendingPathComponent("doc.txt")
        try Data("keep-me".utf8).write(to: existingDoc)

        let engine = makeEngine()
        let jobID = try #require(engine.enqueueExtract(
            archiveURI: FileURI.fileURL(zipURL),
            to: FileURI.fileURL(existingDir)
        ))
        let final = try #require(await waitForJob(engine, jobID), "extract job must register and finish")
        #expect(final.status == .completed, "status: \(final.status), error: \(final.errorMessage ?? "-")")
        #expect(final.errorMessage == nil)
        #expect(final.isPausable == true, "a local ZIP extraction driven by the native reader is pausable")

        #expect(try Data(contentsOf: existingDoc) == Data("keep-me".utf8), "pre-existing target directory must be untouched")
        #expect(Set(siblingEntries(in: existingDir)) == ["doc.txt"])
        #expect(final.resultingDestinations.count == 1)
        let actualPath = try #require(final.resultingDestinations.first?.localFileURL?.path)
        let expectedPath = work.appendingPathComponent("out 2").path
        #expect(actualPath == expectedPath, "resultingDestinations must report the actual unique directory, got \(actualPath)")
        #expect(try Data(contentsOf: URL(fileURLWithPath: expectedPath).appendingPathComponent("hello.txt")) == Data("zip-payload".utf8))

        #expect(stagingLeftovers(in: work).isEmpty, "no .folio-extract staging may remain: \(siblingEntries(in: work))")
        #expect(Set(siblingEntries(in: work)) == ["bundle.zip", "out", "out 2"])
    }

    // MARK: P1-06: 600+ entry ZIP extract pause / resume / cancel

    /// Builds a ~600-entry stored ZIP (plus one 16 MiB member placed early) so extraction lasts long
    /// enough for the snapshot poller to observe progress and pause it.
    private func makeLargeZIP(at url: URL) throws -> (totalEntries: Int, smallCount: Int, bigName: String, bigData: Data) {
        let smallCount = 600
        let bigName = "big.bin"
        let bigData = Data(repeating: 0x5A, count: 16 * 1024 * 1024)
        var entries: [(name: String, data: Data)] = []
        entries.reserveCapacity(smallCount + 1)
        for index in 0..<smallCount {
            let name = String(format: "entry-%03d.txt", index)
            let payload = Data(repeating: UInt8(index % 251), count: 512)
            entries.append((name, payload))
        }
        entries.insert((bigName, bigData), at: 30)
        try storeZIP(entries).write(to: url, options: .atomic)
        return (smallCount + 1, smallCount, bigName, bigData)
    }

    @Test("P1-06: 600+ entry ZIP extract job pauses, resumes to completion, and cancels cleanly while paused")
    func p1_06_extractJobPauseResumeAndCancel() async throws {
        let fm = FileManager.default
        let work = tempDir.appendingPathComponent("extract-control", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let zipURL = work.appendingPathComponent("multi.zip")
        let fixture = try makeLargeZIP(at: zipURL)
        let totalEntries = fixture.totalEntries
        let engine = makeEngine()

        // Job A: pause after the first completed entry, verify it holds, resume, verify completion.
        let resumeParent = work.appendingPathComponent("resume-case", isDirectory: true)
        try fm.createDirectory(at: resumeParent, withIntermediateDirectories: true)
        let resumeDest = resumeParent.appendingPathComponent("out", isDirectory: true)
        let resumeJob = try #require(engine.enqueueExtract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(resumeDest)))

        let sawProgress = await waitUntil(timeout: 12, interval: 2_000_000) {
            guard let job = await jobSnapshot(engine, resumeJob) else { return false }
            return !job.status.isTerminal && job.completedItems >= 1
        }
        #expect(sawProgress, "extraction must publish mid-run progress (completedItems >= 1) before finishing")

        await engine.actor.pause(jobID: resumeJob)
        let pausedObserved = await waitUntil(timeout: 4, interval: 2_000_000) {
            guard let job = await jobSnapshot(engine, resumeJob) else { return false }
            return job.status == .paused
        }
        #expect(pausedObserved, "pausing a ZIP extract job must eventually report status .paused")

        let pausedJob = try #require(await jobSnapshot(engine, resumeJob))
        #expect(pausedJob.status == .paused)
        #expect(pausedJob.completedItems >= 1, "pause must be observed after some progress, got \(pausedJob.completedItems)")
        #expect(pausedJob.totalItems == totalEntries, "progress must report \(totalEntries) entries, got \(pausedJob.totalItems)")
        #expect(pausedJob.completedItems < totalEntries, "job must not be complete when paused")

        // While paused: extraction is blocked, destination does not exist, staging stays hidden.
        try await Task.sleep(nanoseconds: 150_000_000)
        let stillPaused = try #require(await jobSnapshot(engine, resumeJob))
        #expect(stillPaused.status == .paused, "status must stay .paused while blocked, got \(stillPaused.status)")
        #expect(stillPaused.isPausable == true)
        #expect(!fm.fileExists(atPath: resumeDest.path), "destination must not appear while extraction is paused")
        #expect(stagingLeftovers(in: resumeParent).count >= 1,
                "paused extraction must still be staged in hidden siblings: \(siblingEntries(in: resumeParent))")

        await engine.actor.resume(jobID: resumeJob)
        let finalResume = try #require(await engine.waitForJob(resumeJob), "resumed job must finish")
        #expect(finalResume.status == .completed, "resumed extraction must complete, got \(finalResume.status) / \(finalResume.errorMessage ?? "-")")
        let resumeActual = try #require(finalResume.resultingDestinations.first?.localFileURL?.path)
        #expect(resumeActual == resumeDest.path, "resumed extraction must land at the requested free destination, got \(resumeActual)")
        let extractedNames = Set(siblingEntries(in: resumeDest))
        #expect(extractedNames.count == totalEntries, "all \(totalEntries) entries must be extracted, got \(extractedNames.count)")
        #expect(extractedNames.contains(fixture.bigName))
        #expect(extractedNames.contains("entry-000.txt"))
        #expect(extractedNames.contains("entry-599.txt"))
        #expect(try Data(contentsOf: resumeDest.appendingPathComponent(fixture.bigName)) == fixture.bigData)
        #expect(try Data(contentsOf: resumeDest.appendingPathComponent("entry-599.txt")) == Data(repeating: UInt8(599 % 251), count: 512))
        #expect(stagingLeftovers(in: resumeParent).isEmpty, "no staging may remain after success: \(siblingEntries(in: resumeParent))")
        #expect(Set(siblingEntries(in: resumeParent)) == ["out"])

        // Job B: pause, then cancel while paused -> .cancelled, destination absent, no staging leftovers.
        let cancelParent = work.appendingPathComponent("cancel-case", isDirectory: true)
        try fm.createDirectory(at: cancelParent, withIntermediateDirectories: true)
        let cancelDest = cancelParent.appendingPathComponent("out", isDirectory: true)
        let cancelJob = try #require(engine.enqueueExtract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(cancelDest)))

        let cancelProgress = await waitUntil(timeout: 12, interval: 2_000_000) {
            guard let job = await jobSnapshot(engine, cancelJob) else { return false }
            return !job.status.isTerminal && job.completedItems >= 1
        }
        #expect(cancelProgress, "cancel-case extraction must publish mid-run progress before finishing")

        await engine.actor.pause(jobID: cancelJob)
        let cancelPaused = await waitUntil(timeout: 4, interval: 2_000_000) {
            guard let job = await jobSnapshot(engine, cancelJob) else { return false }
            return job.status == .paused
        }
        #expect(cancelPaused, "cancel-case job must reach .paused before cancellation")
        try await Task.sleep(nanoseconds: 80_000_000)
        await engine.actor.cancel(jobID: cancelJob)
        let finalCancel = try #require(await engine.waitForJob(cancelJob), "cancelled job must finish")
        #expect(finalCancel.status == .cancelled, "cancelling a paused extract job must end .cancelled, got \(finalCancel.status)")
        #expect(finalCancel.errorMessage == nil)
        #expect(finalCancel.resultingDestinations.isEmpty)
        #expect(!fm.fileExists(atPath: cancelDest.path), "cancelled extraction must not leave a destination")
        #expect(stagingLeftovers(in: cancelParent).isEmpty, "cancelled extraction must remove staging: \(siblingEntries(in: cancelParent))")
        #expect(siblingEntries(in: cancelParent).isEmpty, "cancelled extraction must leave the parent empty: \(siblingEntries(in: cancelParent))")
    }

    // MARK: P1-06: compress job pause is ignored (non-pausable)

    @Test("P1-06: pausing a non-pausable compress job is ignored and never reports .paused")
    func p1_06_compressJobPauseIsIgnoredAndNotPausable() async throws {
        let fm = FileManager.default
        let work = tempDir.appendingPathComponent("compress-pause", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        // 8 MiB incompressible random data: zip takes ~1 s, so the pause request lands mid-run.
        let source = work.appendingPathComponent("big.bin")
        let bigData = incompressibleData(byteCount: 8 * 1024 * 1024)
        try bigData.write(to: source)
        let existing = work.appendingPathComponent("big.zip")
        let oldBytes = storeZIP([("old.txt", Data("OLD".utf8))])
        try oldBytes.write(to: existing)

        let engine = makeEngine()
        let jobID = try #require(engine.enqueueCompress(sources: [FileURI.fileURL(source)], to: FileURI.fileURL(existing)))

        let sawRunning = await waitUntil(timeout: 8, interval: 2_000_000) {
            guard let job = await jobSnapshot(engine, jobID) else { return false }
            return job.status == .running
        }
        #expect(sawRunning, "compress job must reach .running before we try to pause it")
        let activeBeforePause = try #require(await jobSnapshot(engine, jobID))
        #expect(activeBeforePause.isPausable == false)

        await engine.actor.pause(jobID: jobID)

        // Poll until terminal, recording every distinct status we observe (including .paused).
        var statuses: [TransferJobStatus] = []
        let finished = await waitUntil(timeout: 40, interval: 5_000_000) {
            let snapshot = await engine.actor.currentSnapshot()
            if let active = snapshot.activeJobs.first(where: { $0.id == jobID }) {
                if statuses.last != active.status { statuses.append(active.status) }
                return false
            }
            if let history = snapshot.historyJobs.first(where: { $0.id == jobID }) {
                if statuses.last != history.status { statuses.append(history.status) }
                return true
            }
            return false
        }
        if !finished {
            await engine.actor.cancelAll()
        }
        #expect(finished, "compress job must complete, observed statuses: \(statuses)")
        #expect(!statuses.contains(.paused), "a non-pausable compress job must never report .paused, observed: \(statuses)")

        let final = try #require(await jobSnapshot(engine, jobID))
        #expect(final.status == .completed, "compress job must complete after ignored pause, got \(final.status)")
        #expect(final.isPausable == false)
        #expect(try Data(contentsOf: existing) == oldBytes, "existing target must be unchanged")
        let actualPath = try #require(final.resultingDestinations.first?.localFileURL?.path)
        #expect(actualPath == work.appendingPathComponent("big 2.zip").path)
        #expect(fm.fileExists(atPath: actualPath))
        #expect(stagingLeftovers(in: work).isEmpty, "no .folio-compress staging may remain: \(siblingEntries(in: work))")
        #expect(Set(siblingEntries(in: work)) == ["big.bin", "big.zip", "big 2.zip"])
    }

    // MARK: P1-06: compress mid-run cancellation

    @Test("P1-06: cancelling a running 32 MiB compress cleans staging, keeps the existing target and leaves no destination")
    func p1_06_compressJobMidRunCancelCleansUp() async throws {
        let fm = FileManager.default
        let work = tempDir.appendingPathComponent("compress-cancel", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        // 96 MiB of incompressible data: `zip` runs for ~3 s, so the staging dir is observed and
        // the job cancelled while the subprocess is still working, even under heavy test load.
        let source = work.appendingPathComponent("archive-audit-96m.bin")
        let bigData = incompressibleData(byteCount: 96 * 1024 * 1024)
        try bigData.write(to: source)
        let existing = work.appendingPathComponent("big.zip")
        let oldBytes = storeZIP([("old.txt", Data("OLD".utf8))])
        try oldBytes.write(to: existing)

        // Snapshot the directory *before* enqueueing: compress creates a hidden staging directory
        // `.folio-compress-<uuid>/` (holding `archive.zip`, with zip's `zi*` temp directed inside
        // it) before launching zip. Baseline ordering guarantees a race with the spawned job can
        // never make the staging dir part of the baseline.
        let baselineEntries = Set(siblingEntries(in: work))
        #expect(baselineEntries == ["archive-audit-96m.bin", "big.zip"])
        let engine = makeEngine()
        let jobID = try #require(engine.enqueueCompress(sources: [FileURI.fileURL(source)], to: FileURI.fileURL(existing)))
        // Wait specifically for the hidden `.folio-compress-<uuid>/` staging directory (a committed
        // `big 2.zip` can never satisfy this), polling at 1 ms so cancel lands while zip runs.
        let sawStaging = await waitUntil(timeout: 15, interval: 1_000_000) {
            siblingEntries(in: work).contains { $0.hasPrefix(".folio-compress-") }
        }
        #expect(sawStaging, "compress must create its hidden .folio-compress-<uuid>/ staging dir before launching zip")
        let jobActiveAtCancel = await engine.actor.currentSnapshot().activeJobs.contains { $0.id == jobID }
        #expect(jobActiveAtCancel, "compress job must still be active when its staging dir is observed (96 MiB zip should still be running)")

        await engine.actor.cancel(jobID: jobID)
        let final = try #require(await engine.waitForJob(jobID), "cancelled compress job must finish")
        #expect(final.status == .cancelled, "cancelling a running compress must end .cancelled, got \(final.status) / \(final.errorMessage ?? "-")")
        #expect(final.resultingDestinations.isEmpty)

        #expect(try Data(contentsOf: existing) == oldBytes, "existing target must be unchanged after cancellation")
        #expect(!fm.fileExists(atPath: work.appendingPathComponent("big 2.zip").path),
                "no unique destination may be committed after cancellation")
        #expect(stagingLeftovers(in: work).isEmpty, "staging must be removed: \(siblingEntries(in: work))")
        #expect(Set(siblingEntries(in: work)) == baselineEntries,
                "only the source and existing target may remain (no temp/staging debris): \(siblingEntries(in: work))")
        #expect(try Data(contentsOf: source) == bigData, "the large source file must be intact")
    }

    // MARK: P1-06: snapshot.isPausable per job kind

    @Test("P1-06: snapshot.isPausable is true for copy and ZIP extract, false for compress and non-ZIP extract")
    func p1_06_snapshotIsPausableValues() async throws {
        let fm = FileManager.default
        let work = tempDir.appendingPathComponent("pausable", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let engine = makeEngine()

        // 1. copy -> pausable.
        let copySource = work.appendingPathComponent("copy-src.bin")
        let copyPayload = Data(repeating: 0xAB, count: 64 * 1024)
        try copyPayload.write(to: copySource)
        let copyDest = work.appendingPathComponent("copy-dst", isDirectory: true)
        let copyJob = try #require(engine.enqueueCopy(
            sources: [FileURI.fileURL(copySource)],
            to: FileURI.fileURL(copyDest)
        ))
        let copyFinal = try #require(await waitForJob(engine, copyJob))
        #expect(copyFinal.status == .completed, "copy failed: \(copyFinal.errorMessage ?? "-")")
        #expect(copyFinal.isPausable == true, "copy jobs are stream-based and pausable")
        #expect(try Data(contentsOf: copyDest.appendingPathComponent("copy-src.bin")) == copyPayload)

        // 2. compress -> NOT pausable.
        let compressTarget = work.appendingPathComponent("c.zip")
        let compressJob = try #require(engine.enqueueCompress(
            sources: [FileURI.fileURL(copySource)],
            to: FileURI.fileURL(compressTarget)
        ))
        let compressFinal = try #require(await waitForJob(engine, compressJob))
        #expect(compressFinal.status == .completed, "compress failed: \(compressFinal.errorMessage ?? "-")")
        #expect(compressFinal.isPausable == false, "compress jobs run subprocesses and are not pausable")
        #expect(fm.fileExists(atPath: compressTarget.path))

        // 3. ZIP extract -> pausable (native reader honors ArchiveOperationControl).
        let zipURL = work.appendingPathComponent("z.zip")
        try storeZIP([("a.txt", Data("alpha".utf8))]).write(to: zipURL)
        let zipDest = work.appendingPathComponent("z-out", isDirectory: true)
        let zipJob = try #require(engine.enqueueExtract(archiveURI: FileURI.fileURL(zipURL), to: FileURI.fileURL(zipDest)))
        let zipFinal = try #require(await waitForJob(engine, zipJob))
        #expect(zipFinal.status == .completed, "ZIP extract failed: \(zipFinal.errorMessage ?? "-")")
        #expect(zipFinal.isPausable == true, "native ZIP extraction is pausable")
        #expect(try Data(contentsOf: zipDest.appendingPathComponent("a.txt")) == Data("alpha".utf8))

        // 4. non-ZIP (.tar.gz) extract -> NOT pausable (bsdtar subprocess).
        let tarStaging = work.appendingPathComponent("tar-staging", isDirectory: true)
        try fm.createDirectory(at: tarStaging, withIntermediateDirectories: true)
        try Data("tar-alpha".utf8).write(to: tarStaging.appendingPathComponent("a.txt"))
        let tarURL = work.appendingPathComponent("t.tar.gz")
        let tarResult = try runBsdtar(["-czf", tarURL.path, "--", "a.txt"], currentDirectory: tarStaging)
        #expect(tarResult.status == 0, "bsdtar tar.gz fixture failed: \(tarResult.stderr)")
        let tarDest = work.appendingPathComponent("t-out", isDirectory: true)
        let tarJob = try #require(engine.enqueueExtract(archiveURI: FileURI.fileURL(tarURL), to: FileURI.fileURL(tarDest)))
        let tarFinal = try #require(await waitForJob(engine, tarJob))
        #expect(tarFinal.status == .completed, "tar.gz extract failed: \(tarFinal.errorMessage ?? "-")")
        #expect(tarFinal.isPausable == false, "non-ZIP extraction shells out to bsdtar and is not pausable")
        #expect(try Data(contentsOf: tarDest.appendingPathComponent("a.txt")) == Data("tar-alpha".utf8))

        // History snapshots expose the same computed values.
        let snapshot = await engine.actor.currentSnapshot()
        let byID = Dictionary(uniqueKeysWithValues: snapshot.historyJobs.map { ($0.id, $0) })
        #expect(byID[copyJob]?.isPausable == true)
        #expect(byID[compressJob]?.isPausable == false)
        #expect(byID[zipJob]?.isPausable == true)
        #expect(byID[tarJob]?.isPausable == false)
    }
}

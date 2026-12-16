import Foundation
import Testing
@testable import FolioCore

// MARK: - Helpers

private func makeTempRoot(_ label: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    func increment() {
        lock.withLock { storage += 1 }
    }

    var value: Int {
        lock.withLock { storage }
    }
}

private final class StepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [Int] = []

    func record(_ step: Int) {
        lock.withLock { steps.append(step) }
    }

    var count: Int {
        lock.withLock { steps.count }
    }

    var lastStep: Int? {
        lock.withLock { steps.last }
    }

    var isStrictlyIncreasing: Bool {
        lock.withLock {
            zip(steps, steps.dropFirst()).allSatisfy { $0 < $1 }
        }
    }
}

// MARK: - Minimal Raw ZIP Builder (store entries; flags and method controllable)

private struct RawZIPEntrySpec {
    let name: String
    let payload: Data
    let method: UInt16
    let encrypted: Bool
    let utf8: Bool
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

private let testCRC32Table: [UInt32] = (0..<256).map { index -> UInt32 in
    var crc = UInt32(index)
    for _ in 0..<8 {
        crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
    }
    return crc
}

private func testCRC32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
        crc = testCRC32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFF_FFFF
}

/// Builds a complete non-ZIP64 archive (local headers + central directory + EOCD). Content is
/// stored verbatim; for exotic methods the reader only needs the central directory to classify
/// pausability. Fixed DOS timestamp keeps fixtures deterministic.
private func buildRawZIP(_ entries: [RawZIPEntrySpec]) -> Data {
    let dosTime: UInt16 = 0x6000
    let dosDate: UInt16 = 0x5822
    var local = Data()
    var central = Data()
    var offsets: [Int] = []
    offsets.reserveCapacity(entries.count)

    for entry in entries {
        let name = Data(entry.name.utf8)
        let payload = entry.payload
        let crc = testCRC32(payload)
        let flags: UInt16 = (entry.utf8 ? 0x0800 : 0) | (entry.encrypted ? 0x0001 : 0)
        let localOffset = local.count
        offsets.append(localOffset)

        // Local file header (30 bytes + name + data).
        appendLE32(0x0403_4B50, to: &local)
        appendLE16(20, to: &local)
        appendLE16(flags, to: &local)
        appendLE16(entry.method, to: &local)
        appendLE16(dosTime, to: &local)
        appendLE16(dosDate, to: &local)
        appendLE32(crc, to: &local)
        appendLE32(UInt32(payload.count), to: &local)
        appendLE32(UInt32(payload.count), to: &local)
        appendLE16(UInt16(name.count), to: &local)
        appendLE16(0, to: &local)
        local.append(name)
        local.append(payload)

        // Central directory header (46 bytes + name).
        appendLE32(0x0201_4B50, to: &central)
        appendLE16(0x031E, to: &central) // made by UNIX, v3.0
        appendLE16(20, to: &central)
        appendLE16(flags, to: &central)
        appendLE16(entry.method, to: &central)
        appendLE16(dosTime, to: &central)
        appendLE16(dosDate, to: &central)
        appendLE32(crc, to: &central)
        appendLE32(UInt32(payload.count), to: &central)
        appendLE32(UInt32(payload.count), to: &central)
        appendLE16(UInt16(name.count), to: &central)
        appendLE16(0, to: &central) // extra length
        appendLE16(0, to: &central) // comment length
        appendLE16(0, to: &central) // disk number start
        appendLE16(0, to: &central) // internal attributes
        appendLE32(0, to: &central) // external attributes
        appendLE32(UInt32(localOffset), to: &central)
        central.append(name)
    }

    let centralDirectoryOffset = local.count
    var archive = local
    archive.append(central)
    appendLE32(0x0605_4B50, to: &archive)
    appendLE16(0, to: &archive) // disk number
    appendLE16(0, to: &archive) // central directory start disk
    appendLE16(UInt16(entries.count), to: &archive)
    appendLE16(UInt16(entries.count), to: &archive)
    appendLE32(UInt32(central.count), to: &archive)
    appendLE32(UInt32(centralDirectoryOffset), to: &archive)
    appendLE16(0, to: &archive) // comment length
    return archive
}

// MARK: - Tests

@Suite("R3 Archive Pausability Probe & Deterministic Cancellation Tests")
struct R3ArchivePausabilityProbeTests {
    private struct PausabilityFixture {
        let root: URL
        let nativeZIP: URL
        let encryptedZIP: URL
        let exoticZIP: URL
        let plainFile: URL
    }

    private func makeFixture() throws -> PausabilityFixture {
        let root = try makeTempRoot("R3PausabilityProbe")
        let nativeZIP = root.appendingPathComponent("native.zip")
        let encryptedZIP = root.appendingPathComponent("encrypted.zip")
        let exoticZIP = root.appendingPathComponent("exotic.zip")
        let plainFile = root.appendingPathComponent("not-a-zip.txt")

        try buildRawZIP([
            RawZIPEntrySpec(name: "a.txt", payload: Data("hello".utf8), method: 0, encrypted: false, utf8: true),
            RawZIPEntrySpec(name: "dir/b.txt", payload: Data("world".utf8), method: 0, encrypted: false, utf8: true)
        ]).write(to: nativeZIP)
        try buildRawZIP([
            RawZIPEntrySpec(name: "secret.txt", payload: Data("secret".utf8), method: 0, encrypted: true, utf8: true)
        ]).write(to: encryptedZIP)
        try buildRawZIP([
            RawZIPEntrySpec(name: "b.bin", payload: Data([0x01, 0x02, 0x03, 0x04]), method: 12, encrypted: false, utf8: true)
        ]).write(to: exoticZIP)
        try Data("plain text, not a zip".utf8).write(to: plainFile)

        return PausabilityFixture(
            root: root,
            nativeZIP: nativeZIP,
            encryptedZIP: encryptedZIP,
            exoticZIP: exoticZIP,
            plainFile: plainFile
        )
    }

    @Test("isZIPExtractionPausable classifies native/encrypted/exotic/non-ZIP and constructs one reader per call")
    func pausabilityClassificationAndReaderConstructionCount() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // Sanity: the native fixture really is a ZIP archive the reader accepts.
        let reader = try ZIPArchiveReader(url: fixture.nativeZIP)
        #expect(reader.entries.map(\.name) == ["a.txt", "dir/b.txt"])
        #expect(!reader.entries.contains { $0.isEncrypted })

        let cases: [(path: String, expected: Bool)] = [
            (fixture.nativeZIP.path, true),
            (fixture.encryptedZIP.path, false),
            (fixture.exoticZIP.path, false),
            (fixture.plainFile.path, false)
        ]

        for testCase in cases {
            let counter = LockedCounter()
            let result = ArchivePausabilityProbe.$onReaderConstructed.withValue({
                counter.increment()
            }) {
                ArchiveUtility.isZIPExtractionPausable(atPath: testCase.path)
            }
            #expect(result == testCase.expected, "unexpected pausability for \(testCase.path)")
            #expect(
                counter.value == 1,
                "each pausability evaluation must construct at most one ZIPArchiveReader (path: \(testCase.path), count: \(counter.value))"
            )
        }
    }

    @Test("Task-local reader-construction counts stay isolated across concurrent tasks")
    func probeCountsAreIsolatedAcrossConcurrentTasks() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let nativeCounter = LockedCounter()
        let encryptedCounter = LockedCounter()
        let exoticCounter = LockedCounter()

        let nativeTask = Task {
            ArchivePausabilityProbe.$onReaderConstructed.withValue({
                nativeCounter.increment()
            }) {
                ArchiveUtility.isZIPExtractionPausable(atPath: fixture.nativeZIP.path)
            }
        }
        let encryptedTask = Task {
            ArchivePausabilityProbe.$onReaderConstructed.withValue({
                encryptedCounter.increment()
            }) {
                ArchiveUtility.isZIPExtractionPausable(atPath: fixture.encryptedZIP.path)
            }
        }
        let exoticTask = Task {
            ArchivePausabilityProbe.$onReaderConstructed.withValue({
                exoticCounter.increment()
            }) {
                ArchiveUtility.isZIPExtractionPausable(atPath: fixture.exoticZIP.path)
            }
        }

        let results = await (nativeTask.value, encryptedTask.value, exoticTask.value)
        #expect(results.0 == true)
        #expect(results.1 == false)
        #expect(results.2 == false)
        // Each task only observes its own TaskLocal counter; no process-global static is shared.
        #expect(nativeCounter.value == 1)
        #expect(encryptedCounter.value == 1)
        #expect(exoticCounter.value == 1)

        // Outside any withValue scope the probe is nil and classification still works.
        #expect(ArchivePausabilityProbe.onReaderConstructed == nil)
        #expect(ArchiveUtility.isZIPExtractionPausable(atPath: fixture.nativeZIP.path) == true)
        #expect(nativeCounter.value == 1)
    }

    @Test("ArchiveFileProvider.namingStepObserver observes preprocessing steps without changing results")
    func providerNamingStepObserverPreservesResults() async throws {
        let root = try makeTempRoot("R3ProviderStepObserver")
        defer { try? FileManager.default.removeItem(at: root) }
        let zipURL = root.appendingPathComponent("dupes.zip")
        try buildRawZIP([
            RawZIPEntrySpec(name: "dup.txt", payload: Data("first".utf8), method: 0, encrypted: false, utf8: true),
            RawZIPEntrySpec(name: "dup.txt", payload: Data("second".utf8), method: 0, encrypted: false, utf8: true),
            RawZIPEntrySpec(name: "other.txt", payload: Data("other".utf8), method: 0, encrypted: false, utf8: true)
        ]).write(to: zipURL)
        let archiveURI = FileURI.archive(filePath: zipURL.path, innerPath: "")

        // Baseline: default provider with no observer (production path).
        let baselineRouter = VFSRouter(registerDefaults: true)
        let baselineItems = try await baselineRouter.listAllItems(at: archiveURI)
        #expect(Set(baselineItems.map(\.name)) == ["dup.txt", "dup (2).txt", "other.txt"])
        #expect(baselineItems.count == 3)

        // Dedicated provider instance with the instance-level step observer installed.
        let provider = ArchiveFileProvider()
        #expect(provider.namingStepObserver == nil)
        let recorder = StepRecorder()
        provider.namingStepObserver = { step in recorder.record(step) }

        let observedRouter = VFSRouter(registerDefaults: false)
        observedRouter.register(provider)
        let observedItems = try await observedRouter.listAllItems(at: archiveURI)

        #expect(observedItems.map(\.name) == baselineItems.map(\.name))
        #expect(observedItems.map(\.uri) == baselineItems.map(\.uri))
        #expect(observedItems.count == 3)
        #expect(recorder.count > 0, "namingStepObserver must be invoked while building the index")
        #expect(recorder.isStrictlyIncreasing, "step numbers must increase monotonically")
        #expect(recorder.lastStep == recorder.count, "one step per disambiguation tick")
        #expect(recorder.count >= 3, "at least the 3-member preprocessing pass must be observed")

        // Clearing the observer restores the production hook-free path; a fresh provider caches
        // the same result with no observer invocations.
        provider.namingStepObserver = nil
        #expect(provider.namingStepObserver == nil)
        let freshProvider = ArchiveFileProvider()
        let freshRouter = VFSRouter(registerDefaults: false)
        freshRouter.register(freshProvider)
        let freshItems = try await freshRouter.listAllItems(at: archiveURI)
        #expect(freshItems.map(\.name) == baselineItems.map(\.name))
    }

    @Test("40,000-entry ArchiveNaming disambiguation aborts deterministically mid-preprocessing")
    func direct40kDisambiguationAbortsMidPreprocessing() async throws {
        let entryCount = 40_000
        let cancelStep = 400
        // Folded mode (case-insensitive) exercises the most preprocessing passes; the first pass
        // runs steps 1...entryCount and is where the gate cancels.
        let paths = (0..<entryCount).map { index in
            "Folder_\(index % 100)/file_\(index).txt"
        }
        let dirs = [Bool](repeating: false, count: entryCount)
        let syms = [Bool](repeating: false, count: entryCount)

        // Pure non-blocking cancellation gate: the task starts by awaiting the async start gate;
        // the test arms `task.cancel()` and then opens the gate. When `onStep` reaches
        // `cancelStep`, the synchronous hook fires the already-armed `Task.cancel()` (a
        // thread-safe, non-blocking flag update) and the checkpoint immediately after the hook
        // throws. No thread is ever put to sleep.
        let gate = StepCancellationGate(targetStep: cancelStep)
        let task = Task { () -> Result<Int, Error> in
            await gate.startGate.wait()
            defer { gate.markFinished() }
            do {
                let output = try ArchiveNaming.disambiguatePathsCancellable(
                    paths,
                    directoryFlags: dirs,
                    symlinkFlags: syms,
                    caseSensitive: false,
                    onStep: { step in gate.observe(step) }
                )
                return .success(output.count)
            } catch {
                return .failure(error)
            }
        }
        gate.arm { task.cancel() }
        await gate.startGate.open()
        let outcome = await task.value
        let afterCancel = gate.elapsedSinceCancellation ?? .infinity

        switch outcome {
        case .success(let count):
            Issue.record("cancelled 40k disambiguation silently completed with \(count) entries instead of throwing CancellationError")
        case .failure(let error):
            #expect(error is CancellationError,
                    "mid-preprocessing cancellation must throw CancellationError, got \(String(describing: error))")
        }
        #expect(gate.hasEntered, "disambiguation must reach the cancellation step inside preprocessing")
        #expect(gate.sawTaskCancellation, "the gate must fire cancellation at the preprocessing step")
        #expect(gate.didObserveTaskCancellation, "the task must observe Task.isCancelled at the checkpoint")
        #expect(gate.maxObservedStep == cancelStep)
        #expect(gate.observedStepCount == cancelStep)
        #expect(gate.maxObservedStep < entryCount / 10, "abort must happen far below the 40,000 entries")
        #expect(afterCancel < 2.0, "cancelled disambiguation must return promptly, took \(afterCancel)s")
    }
}

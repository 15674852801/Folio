import Darwin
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

private func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

/// Appends bytes to an existing file in place: the file's size changes while every parent
/// directory's own mtime stays untouched (the R2-23/R3-23 stale-cache scenario).
private func appendInPlace(_ url: URL, bytes: Int, fill: UInt8 = 0x7E) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(repeating: fill, count: bytes))
}

/// Gates the **first** computation reaching `FolderSizeCalculator.enumerationHook` until the test
/// releases it; later computations pass through immediately.
///
/// This lets the tests deterministically order two computations for the same URI: the first one
/// has already read the old directory total and is held before its cache write, while the second
/// one runs to completion and writes the newer total. No sleeps or timing assumptions are needed.
private actor ComputeHookGate {
    private(set) var calls = 0
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    /// Suspends until the first computation reaches `enumerationHook`. Pure continuation-based
    /// signalling (no polling timeout), so the test stays deterministic under scheduler load.
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if entered {
                continuation.resume()
            } else {
                enteredWaiters.append(continuation)
            }
        }
    }

    func hook(_ uri: FileURI) async {
        calls += 1
        guard calls == 1 else { return }
        entered = true
        let pendingEntered = enteredWaiters
        enteredWaiters = []
        for waiter in pendingEntered {
            waiter.resume()
        }
        if released { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if released {
                continuation.resume()
            } else {
                releaseWaiters.append(continuation)
            }
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private struct NestedFolder {
    let root: URL
    let folder: URL
    let deep: URL
    let file: URL
    let uri: FileURI

    init(label: String) throws {
        root = try makeTempRoot(label)
        folder = root.appendingPathComponent("folder", isDirectory: true)
        deep = folder.appendingPathComponent("deep", isDirectory: true)
        try makeDirectory(deep)
        file = deep.appendingPathComponent("data.bin")
        try Data(repeating: 0x11, count: 16 * 1024).write(to: file)
        uri = FileURI.file(folder.path)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}

// MARK: - R3-23 Compute Generation Tests

@Suite("R3 Folder Size Compute Generation Tests")
struct R3FolderSizeComputeGenerationTests {
    @Test("Late older forceRefresh cannot overwrite a newer forceRefresh's cached size")
    func lateOlderForceRefreshDoesNotOverwriteNewer() async throws {
        let folder = try NestedFolder(label: "R3ComputeGenOlderNewer")
        defer { folder.cleanUp() }

        let calculator = FolderSizeCalculator()
        let uri = folder.uri
        // Baseline: compute and cache the old total before installing the gate.
        let baseline = try await calculator.size(for: uri)
        #expect(await calculator.cachedSize(for: uri) == baseline)

        let gate = ComputeHookGate()
        calculator.enumerationHook = { uri in await gate.hook(uri) }

        // Request 1 (older): forceRefresh computes the OLD total, then blocks at the hook before
        // it can write the cache.
        let olderRequest = Task { try await calculator.size(for: uri, forceRefresh: true) }
        await gate.waitUntilEntered()
        #expect(await calculator.inFlightCount == 1)
        #expect(await calculator.cachedSize(for: uri) == nil, "forceRefresh evicts the old entry before recomputing")

        // Grow the deep file in place while request 1 is held (no directory mtime changes).
        try appendInPlace(folder.file, bytes: 64 * 1024)

        // Request 2 (newer): forceRefresh computes the NEW total and writes it first.
        let newerRequest = Task { try await calculator.size(for: uri, forceRefresh: true) }
        let newerTotal = try await newerRequest.value
        #expect(newerTotal > baseline)
        #expect(await calculator.cachedSize(for: uri) == newerTotal)
        #expect(await calculator.inFlightCount == 1, "request 1 is still held in flight")
        #expect(await gate.calls == 2)

        // Let request 1 finish: it returns its old total but its generation was superseded, so it
        // must not overwrite the newer cached size.
        await gate.release()
        let olderTotal = try await olderRequest.value
        #expect(olderTotal == baseline, "request 1 computed the pre-growth total")

        let cachedAfter = await calculator.cachedSize(for: uri)
        #expect(cachedAfter == newerTotal, "late older request must never overwrite the newer result")
        let subsequent = try await calculator.size(for: uri)
        #expect(subsequent == newerTotal)
        #expect(await calculator.cachedEntryCount == 1)
        #expect(await calculator.inFlightCount == 0)
        #expect(await calculator.trackedComputeGenerationCount == 1)
        #expect(await gate.calls == 2)
    }

    @Test("cachedSize(forceRefresh: true) supersedes an in-flight computation so it cannot write later")
    func cachedSizeForceRefreshInvalidatesInFlight() async throws {
        let folder = try NestedFolder(label: "R3ComputeGenCachedForce")
        defer { folder.cleanUp() }

        let calculator = FolderSizeCalculator()
        let uri = folder.uri
        let gate = ComputeHookGate()
        calculator.enumerationHook = { uri in await gate.hook(uri) }

        // Older in-flight computation: computes the old total, then blocks before caching.
        let olderRequest = Task { try await calculator.size(for: uri, forceRefresh: true) }
        await gate.waitUntilEntered()
        #expect(await calculator.inFlightCount == 1)

        try appendInPlace(folder.file, bytes: 64 * 1024)

        // A forced cache lookup bypasses/evicts and advances the URI's compute generation, so the
        // older in-flight request is superseded even though no newer `size` ran.
        let bypassed = await calculator.cachedSize(for: uri, forceRefresh: true)
        #expect(bypassed == nil)
        #expect(await calculator.cachedSize(for: uri) == nil)

        await gate.release()
        let olderTotal = try await olderRequest.value
        // The older request returns its pre-growth total, but it must not be cached.
        #expect(olderTotal >= 16 * 1024)
        #expect(await calculator.cachedSize(for: uri) == nil)
        #expect(await calculator.cachedEntryCount == 0)
        #expect(await calculator.inFlightCount == 0)
        #expect(await calculator.trackedComputeGenerationCount == 0, "generation bookkeeping is pruned once nothing is cached or in flight")

        // A fresh computation reads the grown file and caches the new total.
        let fresh = try await calculator.size(for: uri)
        #expect(fresh > olderTotal)
        #expect(await calculator.cachedSize(for: uri) == fresh)
        #expect(await calculator.cachedEntryCount == 1)
    }

    @Test("clearCache rejects in-flight pre-clear computations even when nothing else runs afterwards")
    func clearCacheRejectsInFlightPreClearComputation() async throws {
        let folder = try NestedFolder(label: "R3ComputeGenClearCache")
        defer { folder.cleanUp() }

        let calculator = FolderSizeCalculator()
        let uri = folder.uri
        let gate = ComputeHookGate()
        calculator.enumerationHook = { uri in await gate.hook(uri) }

        let preClearRequest = Task { try await calculator.size(for: uri, forceRefresh: true) }
        await gate.waitUntilEntered()

        try appendInPlace(folder.file, bytes: 64 * 1024)
        let versionBeforeClear = await calculator.invalidationVersion
        await calculator.clearCache()
        let versionAfterClear = await calculator.invalidationVersion
        #expect(versionAfterClear == versionBeforeClear &+ 1)
        #expect(await calculator.cachedEntryCount == 0)

        await gate.release()
        let preClearTotal = try await preClearRequest.value
        #expect(preClearTotal >= 16 * 1024)

        // Neither the new compute epoch nor the new cache generation accepts the pre-clear total.
        #expect(await calculator.cachedSize(for: uri) == nil)
        #expect(await calculator.cachedEntryCount == 0)
        #expect(await calculator.inFlightCount == 0)
        #expect(await calculator.trackedComputeGenerationCount == 0)

        let fresh = try await calculator.size(for: uri)
        #expect(fresh > preClearTotal)
        #expect(await calculator.cachedSize(for: uri) == fresh)
    }

    @Test("clearCache rejects a pre-clear computation even when a post-clear computation caches first")
    func clearCachePreClearCannotOverwritePostClear() async throws {
        let folder = try NestedFolder(label: "R3ComputeGenClearCacheRace")
        defer { folder.cleanUp() }

        let calculator = FolderSizeCalculator()
        let uri = folder.uri
        let gate = ComputeHookGate()
        calculator.enumerationHook = { uri in await gate.hook(uri) }

        let preClearRequest = Task { try await calculator.size(for: uri, forceRefresh: true) }
        await gate.waitUntilEntered()

        try appendInPlace(folder.file, bytes: 64 * 1024)
        await calculator.clearCache()

        // Post-clear request runs while the pre-clear one is still held in flight.
        let postClearRequest = Task { try await calculator.size(for: uri, forceRefresh: true) }
        let postClearTotal = try await postClearRequest.value
        #expect(postClearTotal >= 64 * 1024)
        #expect(await calculator.cachedSize(for: uri) == postClearTotal)

        await gate.release()
        let preClearTotal = try await preClearRequest.value
        #expect(preClearTotal < postClearTotal, "pre-clear request computed the pre-growth total")

        let cachedAfter = await calculator.cachedSize(for: uri)
        #expect(cachedAfter == postClearTotal, "pre-clear computation must not overwrite the post-clear result")
        #expect(await calculator.cachedEntryCount == 1)
        #expect(await calculator.inFlightCount == 0)
        #expect(await calculator.trackedComputeGenerationCount == 1)
    }

    @Test("Normal non-forced concurrent requests let the latest computation win and cache hits stay cached")
    func nonForcedConcurrentRequestsLatestWins() async throws {
        let folder = try NestedFolder(label: "R3ComputeGenNonForced")
        defer { folder.cleanUp() }

        let calculator = FolderSizeCalculator()
        let uri = folder.uri
        let gate = ComputeHookGate()
        calculator.enumerationHook = { uri in await gate.hook(uri) }

        // Request 1: cache miss, computes the OLD total, then blocks at the hook.
        let olderRequest = Task { try await calculator.size(for: uri) }
        await gate.waitUntilEntered()

        try appendInPlace(folder.file, bytes: 64 * 1024)

        // Request 2: still a cache miss, computes the NEW total and caches it first.
        let newerRequest = Task { try await calculator.size(for: uri) }
        let newerTotal = try await newerRequest.value
        #expect(newerTotal >= 64 * 1024)
        #expect(await calculator.cachedSize(for: uri) == newerTotal)

        await gate.release()
        let olderTotal = try await olderRequest.value
        #expect(olderTotal < newerTotal)
        #expect(await calculator.cachedSize(for: uri) == newerTotal, "late older non-forced request must not overwrite the newer total")

        // A follow-up normal read is served from the cache without computing (hook not called again).
        let hit = try await calculator.size(for: uri)
        #expect(hit == newerTotal)
        #expect(await gate.calls == 2)
        #expect(await calculator.inFlightCount == 0)
        #expect(await calculator.cachedEntryCount == 1)
    }

    @Test("Compute generations are scoped per URI: a newer computation for another URI never blocks this one")
    func computeGenerationsAreScopedPerURI() async throws {
        let root = try makeTempRoot("R3ComputeGenScoped")
        defer { try? FileManager.default.removeItem(at: root) }

        let dirA = root.appendingPathComponent("a", isDirectory: true)
        let dirB = root.appendingPathComponent("b", isDirectory: true)
        try makeDirectory(dirA)
        try makeDirectory(dirB)
        try Data(repeating: 0x21, count: 16 * 1024).write(to: dirA.appendingPathComponent("a.bin"))
        try Data(repeating: 0x22, count: 32 * 1024).write(to: dirB.appendingPathComponent("b.bin"))

        let calculator = FolderSizeCalculator()
        let uriA = FileURI.file(dirA.path)
        let uriB = FileURI.file(dirB.path)
        let gate = ComputeHookGate()
        calculator.enumerationHook = { _ in await gate.hook(uriA) }

        // A's computation is held at the hook; B's computation starts later (higher global
        // generation counter) and completes first.
        let requestA = Task { try await calculator.size(for: uriA, forceRefresh: true) }
        await gate.waitUntilEntered()

        let totalB = try await calculator.size(for: uriB, forceRefresh: true)
        #expect(totalB > 0)
        #expect(await calculator.cachedSize(for: uriB) == totalB)

        await gate.release()
        let totalA = try await requestA.value
        #expect(totalA > 0)

        // A is still its URI's latest generation, so it caches normally despite B's newer global
        // generation counter; B stays cached too.
        #expect(await calculator.cachedSize(for: uriA) == totalA)
        #expect(await calculator.cachedSize(for: uriB) == totalB)
        #expect(await calculator.cachedEntryCount == 2)
        #expect(await calculator.trackedComputeGenerationCount == 2)
        #expect(await calculator.inFlightCount == 0)
    }

    @Test("Default hook is nil and does not change normal compute/cache behavior")
    func defaultHookIsNilAndBehaviorUnchanged() async throws {
        let folder = try NestedFolder(label: "R3ComputeGenDefaultHook")
        defer { folder.cleanUp() }

        let calculator = FolderSizeCalculator()
        #expect(calculator.enumerationHook == nil)

        let first = try await calculator.size(for: folder.uri)
        let second = try await calculator.size(for: folder.uri)
        #expect(first == second)
        #expect(await calculator.cachedSize(for: folder.uri) == first)
        #expect(await calculator.cachedEntryCount == 1)
        #expect(await calculator.inFlightCount == 0)
        #expect(await calculator.trackedComputeGenerationCount == 1)
    }
}

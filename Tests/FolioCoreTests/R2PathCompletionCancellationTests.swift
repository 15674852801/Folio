import FolioCore
import Foundation
import Testing

// MARK: - R2-21 PathJumpResolver.completions cancellation signal
//
// `completions` now accepts an injectable `isCancelled` signal (defaulting to `Task.isCancelled`)
// and checks it before/after enumeration, on every child entry, and before sorting, so a cancelled
// off-main suggestion request stops enumerating early instead of doing the full scan + sort.

@Suite("R2-21 path completion cancellation")
final class R2PathCompletionCancellationTests {
    private let directory: URL
    private let fileCount = 200

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("R2PathCompletion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0..<fileCount {
            let name = String(format: "cand-%03d.txt", index)
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private var query: String {
        directory.path + "/cand"
    }

    /// Thread-safe cancellation probe: reports `true` once `cancelAfter` checks have been observed
    /// (or never when `cancelAfter < 0`) and counts every `isCancelled` invocation.
    private final class CancellationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private let cancelAfter: Int
        private var _count = 0

        init(cancelAfter: Int) {
            self.cancelAfter = cancelAfter
        }

        var count: Int { lock.withLock { _count } }

        func check() -> Bool {
            lock.withLock {
                _count += 1
                return cancelAfter >= 0 && _count > cancelAfter
            }
        }
    }

    // MARK: Cancellation behavior

    @Test("R2-21: an already-cancelled signal returns no candidates without enumerating")
    func alreadyCancelledSignalReturnsEmpty() {
        let counter = CancellationCounter(cancelAfter: 0)
        let result = PathJumpResolver.completions(
            for: query,
            includeHidden: false,
            limit: 20,
            isCancelled: { counter.check() }
        )
        #expect(result.isEmpty)
        #expect(counter.count == 1, "the pre-enumeration check must short-circuit before any disk scan")
    }

    @Test("R2-21: cancelling mid-enumeration stops early and returns no partial candidates")
    func midEnumerationCancellationStopsEarly() {
        let counter = CancellationCounter(cancelAfter: 10)
        let result = PathJumpResolver.completions(
            for: query,
            includeHidden: false,
            limit: 20,
            isCancelled: { counter.check() }
        )
        #expect(result.isEmpty, "cancelled enumeration must not publish partial candidates")
        // 2 pre-loop checks + one check per child entry; cancellation triggers on the 11th check.
        #expect(counter.count >= 11)
        #expect(counter.count <= 12)
        #expect(counter.count < fileCount, "enumeration must stop well before scanning the whole directory")
    }

    @Test("R2-21: cancellation before sorting returns empty and skips ranking")
    func cancellationBeforeSortingReturnsEmpty() {
        // Full run: 1 initial + 1 post-enumeration + N child checks + 1 pre-sort + 1 post-sort.
        let fullCounter = CancellationCounter(cancelAfter: -1)
        let full = PathJumpResolver.completions(
            for: query,
            includeHidden: false,
            limit: 20,
            isCancelled: { fullCounter.check() }
        )
        #expect(full.count == 20, "an uncancelled run still returns the ranked limit")
        let fullChecks = fullCounter.count
        #expect(fullChecks == fileCount + 4)

        // Cancel on the pre-sort check (checks 1...fullChecks-2 pass; check fullChecks-1 cancels).
        let beforeSortCounter = CancellationCounter(cancelAfter: fullChecks - 2)
        let cancelled = PathJumpResolver.completions(
            for: query,
            includeHidden: false,
            limit: 20,
            isCancelled: { beforeSortCounter.check() }
        )
        #expect(cancelled.isEmpty)
        #expect(beforeSortCounter.count == fullChecks - 1, "must stop at the pre-sort cancellation check")
    }

    @Test("R2-21: default and injectable non-cancelled signals produce identical ranked results")
    func nonCancelledSignalMatchesDefaultRanking() {
        let baseline = PathJumpResolver.completions(
            for: query,
            includeHidden: false,
            limit: 20
        )
        let withSignal = PathJumpResolver.completions(
            for: query,
            includeHidden: false,
            limit: 20,
            isCancelled: { false }
        )
        #expect(withSignal == baseline)
        #expect(baseline.count == 20)
        #expect(baseline.first?.name == "cand-000.txt")
    }
}

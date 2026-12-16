import AppKit
import FolioCore
@testable import FolioApp
import Foundation
import Testing

// MARK: - R2-21 suggestion cancellation: detached enumeration must really stop
//
// `PathSuggestionController` used to await `Task.detached { resolver(...) }.value`; cancelling the
// outer task left the detached enumeration running to completion. The detached enumeration task is
// now held and cancelled immediately from `cancel()` / new requests, and its resolver observes the
// same cancellation signal (`isCancelled`), so enumeration stops early and stale results never
// reach `candidates`.

@Suite("R2-21 path suggestion cancellation")
@MainActor
final class R2PathSuggestionCancellationTests {
    private let tempDir: URL

    init() throws {
        tempDir = try makeUniqueTempDir("R2SuggestionCancelTests")
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Probes

    /// Deterministic long-running resolver probe. Each iteration checks `isCancelled`; every 100th
    /// iteration records progress and sleeps 1ms so the main actor has a wide cancellation window.
    private final class SlowEnumerationProbe: @unchecked Sendable {
        let iterationCount: Int
        private let lock = NSLock()
        private var checksByQuery: [String: Int] = [:]
        private var started: Set<String> = []
        private var finished: Set<String> = []

        init(iterationCount: Int) {
            self.iterationCount = iterationCount
        }

        func run(query: String, isCancelled: @Sendable () -> Bool) -> [PathCompletionCandidate] {
            lock.withLock { _ = started.insert(query) }
            defer { lock.withLock { _ = finished.insert(query) } }
            var index = 0
            while index < iterationCount {
                if isCancelled() {
                    lock.withLock { checksByQuery[query] = index + 1 }
                    return []
                }
                index += 1
                if index % 100 == 0 {
                    lock.withLock { checksByQuery[query] = index }
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }
            lock.withLock { checksByQuery[query] = iterationCount }
            return [PathCompletionCandidate(
                name: query,
                path: "/\(query)",
                uri: FileURI.file("/\(query)"),
                isDirectory: false,
                isHidden: false
            )]
        }

        func checks(_ query: String) -> Int { lock.withLock { checksByQuery[query] ?? 0 } }
        func hasStarted(_ query: String) -> Bool { lock.withLock { started.contains(query) } }
        func hasFinished(_ query: String) -> Bool { lock.withLock { finished.contains(query) } }
    }

    private func makeController(probe: SlowEnumerationProbe, debounceNanoseconds: UInt64 = 5_000_000) -> PathSuggestionController {
        PathSuggestionController(debounceNanoseconds: debounceNanoseconds) { query, _, _, _, isCancelled in
            probe.run(query: query, isCancelled: isCancelled)
        }
    }

    // MARK: Cancellation

    @Test("R2-21: cancel() cancels the detached enumeration early and never publishes candidates")
    func cancelStopsDetachedEnumerationEarly() async throws {
        let probe = SlowEnumerationProbe(iterationCount: 20_000)
        let controller = makeController(probe: probe)

        controller.request(query: "big-query", baseDirectoryURI: nil, includeHidden: false)
        let started = await waitForCondition(timeout: 2) { probe.hasStarted("big-query") }
        #expect(started)

        controller.cancel()
        let finished = await waitForCondition(timeout: 2) { probe.hasFinished("big-query") }
        #expect(finished, "cancel() must cancel the detached enumeration, not only the outer task")

        let checks = probe.checks("big-query")
        #expect(checks > 0)
        #expect(checks < probe.iterationCount / 2, "enumeration must stop well before scanning the whole work list")
        #expect(controller.candidates.isEmpty)
        #expect(controller.appliedResultCount == 0)
        #expect(!controller.isLoading)

        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(controller.candidates.isEmpty, "cancelled enumeration must never publish stale candidates")
        #expect(controller.appliedResultCount == 0)
        #expect(!controller.isLoading)
    }

    @Test("R2-21: rapid input then cancel stops both the superseded and the current enumeration")
    func rapidInputThenCancelStopsBothEnumerations() async throws {
        let probe = SlowEnumerationProbe(iterationCount: 20_000)
        let controller = makeController(probe: probe)

        controller.request(query: "alpha", baseDirectoryURI: nil, includeHidden: false)
        let alphaStarted = await waitForCondition(timeout: 2) { probe.hasStarted("alpha") }
        #expect(alphaStarted)

        // New input supersedes alpha (cancels its detached enumeration) and starts beta after debounce.
        controller.request(query: "beta", baseDirectoryURI: nil, includeHidden: false)
        let switched = await waitForCondition(timeout: 2) {
            probe.hasFinished("alpha") && probe.hasStarted("beta")
        }
        #expect(switched, "new input must cancel the older detached enumeration and start the newer one")
        #expect(probe.checks("alpha") < probe.iterationCount / 2)

        controller.cancel()
        let betaFinished = await waitForCondition(timeout: 2) { probe.hasFinished("beta") }
        #expect(betaFinished, "cancel() must stop the current detached enumeration as well")
        #expect(probe.checks("beta") < probe.iterationCount / 2)

        #expect(controller.candidates.isEmpty)
        #expect(controller.appliedResultCount == 0)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(controller.candidates.isEmpty, "neither superseded nor cancelled enumeration may publish")
        #expect(controller.appliedResultCount == 0)
    }

    @Test("R2-21: rapid input then cancel with the real disk resolver never publishes stale candidates")
    func realResolverCancelNeverPublishesStaleCandidates() async throws {
        for index in 0..<200 {
            let name = String(format: "cand-%03d.txt", index)
            try Data("x".utf8).write(to: tempDir.appendingPathComponent(name))
        }
        let controller = PathSuggestionController(debounceNanoseconds: 5_000_000)
        let query = tempDir.appendingPathComponent("cand").path

        controller.request(query: query, baseDirectoryURI: nil, includeHidden: false)
        let started = await waitForCondition(timeout: 2) { controller.startedRequestCount == 1 }
        #expect(started)
        controller.cancel()
        let appliedAtCancel = controller.appliedResultCount

        // Any late result from the cancelled enumeration must be dropped by the generation guard.
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(controller.candidates.isEmpty)
        #expect(controller.appliedResultCount == appliedAtCancel, "a cancelled real-disk enumeration must not apply late")
        #expect(!controller.isLoading)
    }
}

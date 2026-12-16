import AppKit
import FolioCore
@testable import FolioApp
import Foundation
import Testing

// MARK: - P2-05 Regression: Go-To-Path completions are debounced, cancellable & off-main
//
// `GoToPathOverlayView` used to call `PathJumpResolver.completions` synchronously on the main
// thread for every keystroke (enumerating the directory and sorting candidates). Completions now go
// through `PathSuggestionController`: debounced (~60ms), superseding earlier requests, enumerating
// on a detached task, and publishing only when the request generation still matches.

@Suite("Go-To-Path suggestion controller (P2-05)")
@MainActor
final class PathSuggestionControllerTests {
    private let tempDir: URL
    private let tempURI: FileURI

    init() throws {
        tempDir = try makeUniqueTempDir("PathSuggestionTests")
        try Data("a".utf8).write(to: tempDir.appendingPathComponent("Alpha.txt"))
        try Data("b".utf8).write(to: tempDir.appendingPathComponent("alphabet.md"))
        try Data("c".utf8).write(to: tempDir.appendingPathComponent("alpine.txt"))
        try Data("d".utf8).write(to: tempDir.appendingPathComponent("beta.swift"))
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent("Sub", isDirectory: true),
            withIntermediateDirectories: true
        )
        tempURI = FileURI.fileURL(tempDir)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func candidate(_ name: String) -> PathCompletionCandidate {
        PathCompletionCandidate(
            name: name,
            path: "/\(name)",
            uri: FileURI.file("/\(name)"),
            isDirectory: false,
            isHidden: false
        )
    }

    // MARK: Real disk enumeration off the main thread

    @Test("P2-05: suggestions arrive asynchronously from disk and match PathJumpResolver.completions")
    func realDiskSuggestionsArriveAsynchronously() async throws {
        let controller = PathSuggestionController()
        let query = tempDir.appendingPathComponent("al").path
        let expected = PathJumpResolver.completions(
            for: query,
            baseDirectoryURI: nil,
            includeHidden: false,
            limit: 20
        )
        #expect(!expected.isEmpty)

        controller.request(query: query, baseDirectoryURI: nil, includeHidden: false)
        // The request itself must not enumerate/sort synchronously on the caller.
        #expect(controller.isLoading)
        #expect(controller.candidates.isEmpty)
        #expect(controller.appliedResultCount == 0)

        let arrived = await waitForCondition(timeout: 3) { controller.candidates == expected }
        #expect(arrived, "candidates should match the resolver's ranked output")
        #expect(controller.appliedResultCount == 1)
        #expect(controller.startedRequestCount == 1)
        #expect(!controller.isLoading)
        #expect(Set(controller.candidates.map(\.name)) == ["Alpha.txt", "alphabet.md", "alpine.txt"])
    }

    @Test("P2-05: rapid keystrokes coalesce into one debounced request for the latest query")
    func rapidKeystrokesCoalesce() async throws {
        let controller = PathSuggestionController()
        let base = tempDir.path + "/"
        for suffix in ["a", "al", "alp", "alph", "alphabet"] {
            controller.request(query: base + suffix, baseDirectoryURI: nil, includeHidden: false)
        }
        #expect(controller.requestedCount == 5)
        #expect(controller.startedRequestCount == 0, "debounce must not start enumeration synchronously")

        let expected = PathJumpResolver.completions(
            for: base + "alphabet",
            baseDirectoryURI: nil,
            includeHidden: false,
            limit: 20
        )
        let arrived = await waitForCondition(timeout: 3) { controller.candidates == expected }
        #expect(arrived)
        #expect(controller.startedRequestCount == 1, "only the latest query should reach disk enumeration")
        #expect(controller.appliedResultCount == 1)
        #expect(controller.droppedStaleResultCount == 0)
        #expect(controller.candidates.map(\.name) == ["alphabet.md"])
    }

    // MARK: Cancellation / supersession

    @Test("P2-05: a slower superseded request is dropped and never overwrites newer candidates")
    func slowSupersededRequestIsDropped() async throws {
        let controller = PathSuggestionController(debounceNanoseconds: 10_000_000) { query, _, _, _, _ in
            if query.contains("slow") {
                Thread.sleep(forTimeInterval: 0.15)
                return [PathCompletionCandidate(
                    name: "slow",
                    path: "/slow",
                    uri: FileURI.file("/slow"),
                    isDirectory: false,
                    isHidden: false
                )]
            }
            return [PathCompletionCandidate(
                name: "fast",
                path: "/fast",
                uri: FileURI.file("/fast"),
                isDirectory: false,
                isHidden: false
            )]
        }

        controller.request(query: "slow", baseDirectoryURI: nil, includeHidden: false)
        let startedSlow = await waitForCondition(timeout: 2) { controller.startedRequestCount == 1 }
        #expect(startedSlow)

        controller.request(query: "fast", baseDirectoryURI: nil, includeHidden: false)
        let fastApplied = await waitForCondition(timeout: 2) {
            controller.candidates == [self.candidate("fast")]
        }
        #expect(fastApplied)

        // Let the slow detached request finish; its result must be dropped by the generation guard.
        let dropped = await waitForCondition(timeout: 2) { controller.droppedStaleResultCount >= 1 }
        #expect(dropped, "late result from the superseded request must be dropped")
        #expect(controller.candidates == [candidate("fast")])
        #expect(controller.appliedResultCount == 1)
        #expect(controller.startedRequestCount == 2)
        #expect(!controller.isLoading)
        // Give any further late work time to (incorrectly) land, then re-assert.
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(controller.candidates == [candidate("fast")])
        #expect(controller.appliedResultCount == 1)
    }

    @Test("P2-05: cancelling an in-flight request clears candidates and drops its late result")
    func cancellingInFlightRequestDropsResult() async throws {
        let controller = PathSuggestionController(debounceNanoseconds: 10_000_000) { _, _, _, _, _ in
            Thread.sleep(forTimeInterval: 0.15)
            return [PathCompletionCandidate(
                name: "late",
                path: "/late",
                uri: FileURI.file("/late"),
                isDirectory: false,
                isHidden: false
            )]
        }
        controller.request(query: "anything", baseDirectoryURI: nil, includeHidden: false)
        let started = await waitForCondition(timeout: 2) { controller.startedRequestCount == 1 }
        #expect(started)
        #expect(controller.isLoading)

        controller.cancel()
        #expect(!controller.isLoading)
        #expect(controller.candidates.isEmpty)

        let dropped = await waitForCondition(timeout: 2) { controller.droppedStaleResultCount >= 1 }
        #expect(dropped, "cancelled request's late result must be dropped")
        try? await Task.sleep(nanoseconds: 120_000_000)
        #expect(controller.candidates.isEmpty)
        #expect(controller.appliedResultCount == 0)
        #expect(!controller.isLoading)
    }

    @Test("P2-05: cancelling during debounce prevents enumeration; empty query clears candidates")
    func cancelDuringDebounceAndEmptyQuery() async throws {
        let controller = PathSuggestionController(debounceNanoseconds: 80_000_000)
        controller.request(query: tempDir.path + "/al", baseDirectoryURI: nil, includeHidden: false)
        #expect(controller.isLoading)
        controller.cancel()
        #expect(!controller.isLoading)
        try? await Task.sleep(nanoseconds: 220_000_000)
        #expect(controller.startedRequestCount == 0, "cancelled debounce must never enumerate")
        #expect(controller.appliedResultCount == 0)
        #expect(controller.candidates.isEmpty)

        // Apply a real result, then verify an empty query clears it immediately.
        let fast = PathSuggestionController(debounceNanoseconds: 5_000_000)
        let query = tempDir.appendingPathComponent("al").path
        fast.request(query: query, baseDirectoryURI: nil, includeHidden: false)
        let arrived = await waitForCondition(timeout: 3) { !fast.candidates.isEmpty }
        #expect(arrived)
        fast.request(query: "   ", baseDirectoryURI: nil, includeHidden: false)
        #expect(fast.candidates.isEmpty)
        #expect(!fast.isLoading)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(fast.candidates.isEmpty)
        #expect(!fast.isLoading)
    }
}

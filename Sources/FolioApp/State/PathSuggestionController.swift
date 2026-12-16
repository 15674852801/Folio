import Foundation
import Observation
import FolioCore

/// Debounced, cancellable loader for Go-To-Path completions.
///
/// The overlay used to call `PathJumpResolver.completions` synchronously for every keystroke,
/// enumerating the directory and sorting candidates on the main thread. This controller instead:
///   * debounces input (`debounceNanoseconds`, default 60ms) so rapid keystrokes coalesce;
///   * cancels/supersedes earlier requests as soon as new input arrives;
///   * performs disk enumeration + ranking on a detached task (off the main actor);
///   * publishes results on the main actor only when the request generation still matches, so a
///     slow earlier query can never overwrite a newer query's candidates.
@MainActor
@Observable
public final class PathSuggestionController {
    /// Current candidates for the latest applied query.
    public private(set) var candidates: [PathCompletionCandidate] = []

    /// `true` while a debounced request is pending or a detached load is in flight.
    public private(set) var isLoading: Bool = false

    // MARK: Test / Diagnostic Hooks

    /// Number of `request` calls accepted (including those superseded during debounce).
    public private(set) var requestedCount: Int = 0
    /// Number of requests that finished debouncing and started disk enumeration.
    public private(set) var startedRequestCount: Int = 0
    /// Number of results applied to `candidates`.
    public private(set) var appliedResultCount: Int = 0
    /// Number of late results dropped because a newer request/cancellation superseded them.
    public private(set) var droppedStaleResultCount: Int = 0

    /// Resolver signature: `(query, baseDirectoryURI, includeHidden, limit, isCancelled)`.
    /// `isCancelled` observes cancellation of the background enumeration task.
    private typealias Resolver = @Sendable (String, FileURI?, Bool, Int, @Sendable () -> Bool) -> [PathCompletionCandidate]

    @ObservationIgnored private let debounceNanoseconds: UInt64
    @ObservationIgnored private let limit: Int
    @ObservationIgnored private let resolver: Resolver
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var enumerationTask: Task<[PathCompletionCandidate], Never>?

    public init(
        debounceNanoseconds: UInt64 = 60_000_000,
        limit: Int = 20,
        resolver: @escaping @Sendable (String, FileURI?, Bool, Int, @Sendable () -> Bool) -> [PathCompletionCandidate] = { query, baseDirectoryURI, includeHidden, limit, isCancelled in
            PathJumpResolver.completions(
                for: query,
                baseDirectoryURI: baseDirectoryURI,
                includeHidden: includeHidden,
                limit: limit,
                isCancelled: isCancelled
            )
        }
    ) {
        self.debounceNanoseconds = debounceNanoseconds
        self.limit = limit
        self.resolver = resolver
    }

    /// Schedules a debounced suggestion request for `query`. Any pending/in-flight request is
    /// superseded; an empty/whitespace query clears candidates immediately.
    public func request(query: String, baseDirectoryURI: FileURI?, includeHidden: Bool) {
        generation &+= 1
        let requestedGeneration = generation
        requestedCount += 1
        debounceTask?.cancel()
        loadTask?.cancel()
        enumerationTask?.cancel()
        debounceTask = nil
        loadTask = nil
        enumerationTask = nil

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isLoading = false
            if !candidates.isEmpty {
                candidates = []
            }
            return
        }

        isLoading = true
        let delay = debounceNanoseconds
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.generation == requestedGeneration else { return }
                self.startLoad(
                    query: query,
                    baseDirectoryURI: baseDirectoryURI,
                    includeHidden: includeHidden,
                    generation: requestedGeneration
                )
            }
        }
    }

    /// Cancels any pending/in-flight request and clears candidates (e.g. when the overlay closes).
    public func cancel() {
        generation &+= 1
        debounceTask?.cancel()
        loadTask?.cancel()
        enumerationTask?.cancel()
        debounceTask = nil
        loadTask = nil
        enumerationTask = nil
        isLoading = false
        if !candidates.isEmpty {
            candidates = []
        }
    }

    /// Cancels and clears candidates without bumping `requestedCount` (alias for dismissal).
    public func reset() {
        cancel()
    }

    // MARK: - Off-main loading

    private func startLoad(
        query: String,
        baseDirectoryURI: FileURI?,
        includeHidden: Bool,
        generation requestedGeneration: UInt64
    ) {
        startedRequestCount += 1
        let resolver = self.resolver
        let limit = self.limit
        // Run enumeration/ranking in a cancellable detached task whose handle is cancelled
        // immediately when a new request supersedes this one or `cancel()` is called; the resolver
        // observes the same cancellation through the `isCancelled` closure it receives.
        let work = Task.detached(priority: .userInitiated) {
            resolver(query, baseDirectoryURI, includeHidden, limit, { Task.isCancelled })
        }
        enumerationTask = work
        loadTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            await MainActor.run {
                guard let self else { return }
                // Generation guard is authoritative: even a result from a detached task that could
                // not be interrupted must never overwrite newer input's candidates.
                guard self.generation == requestedGeneration else {
                    self.droppedStaleResultCount += 1
                    return
                }
                self.enumerationTask = nil
                self.loadTask = nil
                self.isLoading = false
                self.appliedResultCount += 1
                if self.candidates != result {
                    self.candidates = result
                }
            }
        }
    }

    deinit {
        debounceTask?.cancel()
        loadTask?.cancel()
        enumerationTask?.cancel()
    }
}

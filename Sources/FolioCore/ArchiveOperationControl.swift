import Foundation

// MARK: - Cooperative Pause / Cancel Control for Archive Operations

/// Thread-safe cooperative control used by long-running archive operations.
///
/// `checkpoint()` is called at member boundaries and inside streamed read/write loops:
/// - while paused it blocks (in short timed waits so Task cancellation is still observed),
/// - when cancelled (either via `cancel()` or `Task.cancel()`) it throws `CancellationError`.
///
/// Subprocess-backed stages (`zip`, `bsdtar`) cannot be suspended, so the transfer engine
/// marks those jobs as non-pausable and cancels via `SubprocessRunner`'s task-cancellation
/// handler, which terminates the child process.
public final class ArchiveOperationControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var cancelled = false

    public init() {}

    public var isPaused: Bool {
        condition.lock()
        defer { condition.unlock() }
        return paused
    }

    public var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    public func pause() {
        condition.lock()
        paused = true
        condition.unlock()
    }

    public func resume() {
        condition.lock()
        paused = false
        condition.broadcast()
        condition.unlock()
    }

    public func cancel() {
        condition.lock()
        cancelled = true
        paused = false
        condition.broadcast()
        condition.unlock()
    }

    /// Throws `CancellationError` if the operation or current Task was cancelled; otherwise
    /// blocks while paused and returns when resumed.
    public func checkpoint() throws {
        if Task.isCancelled { throw CancellationError() }
        condition.lock()
        defer { condition.unlock() }
        while true {
            if cancelled || Task.isCancelled {
                throw CancellationError()
            }
            if !paused { return }
            // Timed wait keeps Task cancellation observable while paused.
            _ = condition.wait(until: Date().addingTimeInterval(0.05))
        }
    }
}

// MARK: - Progress Reporting

/// Progress snapshot for archive compression/extraction.
public struct ArchiveOperationProgress: Sendable, Equatable {
    public let completedEntries: Int
    public let totalEntries: Int
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let currentEntryName: String?

    public init(
        completedEntries: Int,
        totalEntries: Int,
        completedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        currentEntryName: String? = nil
    ) {
        self.completedEntries = completedEntries
        self.totalEntries = totalEntries
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.currentEntryName = currentEntryName
    }
}

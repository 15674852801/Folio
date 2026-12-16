import Foundation
import Testing
@testable import FolioCore

// MARK: - R3-21: streaming subprocess cancellation / error termination

private enum StreamingProbeError: Error, Equatable {
    case consumerRejected
}

private final class StreamingTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add(_ amount: Int) {
        lock.withLock { value += amount }
    }
    var total: Int {
        lock.withLock { value }
    }
}

@Suite("R3 streaming subprocess pipeline")
struct R3StreamingProcessTests {
    @Test("R3-21: cancelling a Task terminates a running streaming child and propagates CancellationError promptly")
    func streamingTaskCancellationTerminatesChild() async throws {
        let task = Task<Result<Int, Error>, Never> {
            do {
                let result = try await SubprocessRunner.runStreaming(
                    executable: "/bin/cat",
                    arguments: [],
                    timeout: 30,
                    stdinProducer: { handle, isCancelled in
                        var byte: UInt8 = 0
                        for _ in 0..<2_000 {
                            if isCancelled() { throw CancellationError() }
                            try handle.write(contentsOf: Data([byte]))
                            byte &+= 1
                            Thread.sleep(forTimeInterval: 0.002)
                        }
                        try handle.close()
                    },
                    stdoutConsumer: { _, _ in
                        // Drain; the producer feeds one byte at a time.
                    }
                )
                return .success(Int(result.terminationStatus))
            } catch {
                return .failure(error)
            }
        }
        try await Task.sleep(nanoseconds: 40_000_000)
        // Measure from the cancel request, not from task creation: under heavy build/CI load the
        // child Task may not be scheduled for several seconds before cancellation is requested.
        let cancelStartedAt = Date()
        task.cancel()
        let outcome = await task.value
        let afterCancel = Date().timeIntervalSince(cancelStartedAt)

        switch outcome {
        case .success(let status):
            Issue.record("cancelled streaming child silently completed with status \(status)")
        case .failure(let error):
            #expect(error is CancellationError, "expected CancellationError, got \(String(describing: error))")
        }
        #expect(afterCancel < 5.0, "cancelling the streaming pipeline must return promptly, took \(afterCancel)s after cancel")
    }

    @Test("R3-21: a stdout consumer error terminates the streaming child and rethrows the original error promptly")
    func streamingConsumerErrorTerminatesChild() async throws {
        let startedAt = Date()
        let task = Task<Result<Int, Error>, Never> {
            do {
                _ = try await SubprocessRunner.runStreaming(
                    executable: "/bin/cat",
                    arguments: [],
                    timeout: 30,
                    stdinProducer: { handle, isCancelled in
                        for index in 0..<5_000 {
                            if isCancelled() { throw CancellationError() }
                            try handle.write(contentsOf: Data(repeating: UInt8(index & 0xFF), count: 256))
                            if index % 8 == 0 { Thread.sleep(forTimeInterval: 0.002) }
                        }
                        try handle.close()
                    },
                    stdoutConsumer: { chunk, _ in
                        if !chunk.isEmpty { throw StreamingProbeError.consumerRejected }
                    }
                )
                return .success(0)
            } catch {
                return .failure(error)
            }
        }
        let outcome = await task.value
        let elapsed = Date().timeIntervalSince(startedAt)
        switch outcome {
        case .success:
            Issue.record("consumer error must not be swallowed")
        case .failure(let error):
            #expect((error as? StreamingProbeError) == .consumerRejected,
                    "expected the consumer error to propagate unchanged, got \(String(describing: error))")
        }
        #expect(elapsed < 10.0, "consumer failure must terminate the child promptly, took \(elapsed)s")
    }

    @Test("R3-21: streaming runner forwards many chunks incrementally and reports exit status/stderr")
    func streamingRunnerForwardsChunksAndStatus() async throws {
        let chunkCount = 64
        let chunkSize = 8 * 1024
        let received = StreamingTestCounter()
        let result = try await SubprocessRunner.runStreaming(
            executable: "/bin/cat",
            arguments: [],
            timeout: 30,
            stdinProducer: { handle, isCancelled in
                let payload = Data(repeating: 0x5A, count: chunkSize)
                for _ in 0..<chunkCount {
                    if isCancelled() { throw CancellationError() }
                    try handle.write(contentsOf: payload)
                }
                try handle.close()
            },
            stdoutConsumer: { chunk, _ in
                received.add(chunk.count)
            }
        )
        #expect(result.terminationStatus == 0)
        #expect(received.total == chunkCount * chunkSize)
        #expect(result.stderr.isEmpty)
    }
}

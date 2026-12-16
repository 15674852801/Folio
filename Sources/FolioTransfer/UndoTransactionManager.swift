import FolioCore
import Foundation
import Observation

// MARK: - Transfer & Transaction Errors

public enum TransferError: Error, LocalizedError, Sendable, Equatable {
    case sourceNotFound(FileURI)
    case destinationAlreadyExists(FileURI)
    case cannotMoveIntoSelf(source: FileURI, destination: FileURI)
    case batchRenameCollision([String])
    case invalidRegex(String)
    case invalidFilename(String)
    case undoUnavailable(String)
    case undoConflict(String)
    case trashNotSupportedOnVolume(volumeName: String, uris: [FileURI])
    case cancelled
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .sourceNotFound(let uri):
            return "找不到源文件：\(uri.displayPath)"
        case .destinationAlreadyExists(let uri):
            return "目标位置已存在同名项目：\(uri.displayPath)"
        case .cannotMoveIntoSelf(let src, let dst):
            return "不能将「\(src.lastPathComponent)」移动或复制到其自身目录「\(dst.displayPath)」内"
        case .batchRenameCollision(let names):
            return "批量重命名存在名称冲突：\(names.joined(separator: "、"))"
        case .invalidRegex(let msg):
            return "正则表达式无效：\(msg)"
        case .invalidFilename(let name):
            return "无效的文件名：「\(name)」"
        case .undoUnavailable(let msg):
            return "无法撤销：\(msg)"
        case .undoConflict(let msg):
            return "撤销冲突：\(msg)"
        case .trashNotSupportedOnVolume(let volumeName, _):
            return "宗卷「\(volumeName)」没有废纸篓，无法移至废纸篓"
        case .cancelled:
            return "传输任务已取消"
        case .ioFailure(let msg):
            return "文件操作失败：\(msg)"
        }
    }
}

// MARK: - Undo Identity Errors (R3-06)

/// Errors raised when an undo operation refuses to proceed because the recorded identity of a
/// created file cannot be verified strongly enough to prove the target is still the same object.
///
/// The message always tells the user which file is affected and asks for manual confirmation
/// ("人工确认") rather than silently deleting a possibly unrelated file.
public enum UndoError: Error, LocalizedError, Sendable, Equatable {
    /// The created file was recorded with a weak or unknown identity, so an in-place edit can no
    /// longer be distinguished from an external replacement at the same path (R3-06).
    case unverifiableFileIdentity(uri: FileURI, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unverifiableFileIdentity(let uri, let reason):
            return "无法验证文件身份，已拒绝撤销以避免误删无关文件：\(uri.displayPath)（\(reason)）。请人工确认该文件是否仍是新建时的文件后再处理。"
        }
    }
}

/// Thrown when a remote conditional DELETE has an unknown outcome AND the read-only source probe
/// also cannot confirm whether the source still exists. The local snapshot is intentionally kept so
/// at least one complete copy survives; the transaction stays on the undo stack and can be retried.
public struct UndoUnknownDeleteOutcomeError: Error, LocalizedError, Sendable {
    public let uri: FileURI
    public let snapshotPath: String
    public let snapshotURLPath: String
    public let underlyingDescription: String

    public init(uri: FileURI, snapshotPath: String, snapshotURLPath: String, underlyingDescription: String) {
        self.uri = uri
        self.snapshotPath = snapshotPath
        self.snapshotURLPath = snapshotURLPath
        self.underlyingDescription = underlyingDescription
    }

    public var errorDescription: String? {
        "远程文件删除结果未知，无法确认源是否已被删除；已保留撤销快照「\(snapshotPath)」（\(snapshotURLPath)），未丢弃任何一份完整数据。请检查远端文件后重试撤销。底层错误：\(underlyingDescription)"
    }
}

// MARK: - Transaction Records

/// Represents a single source-to-destination move or rename pair.
public struct RenamePair: Sendable, Hashable, Codable {
    public let from: FileURI
    public let to: FileURI

    public init(from: FileURI, to: FileURI) {
        self.from = from
        self.to = to
    }

    public var reversed: RenamePair {
        RenamePair(from: to, to: from)
    }
}

/// Captures an item moved to the macOS Trash along with its exact recovery path inside `~/.Trash`.
public struct TrashRecord: Sendable, Hashable, Codable {
    public let originalURI: FileURI
    public let trashedURI: FileURI

    public init(originalURI: FileURI, trashedURI: FileURI) {
        self.originalURI = originalURI
        self.trashedURI = trashedURI
    }
}

/// Reversible file system operation recorded on `UndoTransactionManager`.
public enum UndoOperation: Sendable, Hashable, Codable {
    case rename(from: FileURI, to: FileURI)
    case batchRename(pairs: [RenamePair])
    case move(pairs: [RenamePair])
    case createFile(uri: FileURI, contents: Data)
    /// A created file whose CURRENT version has been captured in `UndoSnapshotStore` before the
    /// original was removed. Redo restores the bytes from `snapshotPath`; the snapshot is
    /// discarded only after a verified restore. `createFile(uri:contents:)` is kept for
    /// backwards compatibility with persisted transactions and callers that record raw bytes.
    case createFileSnapshot(uri: FileURI, snapshotPath: String)
    /// A created file whose identity at creation time was captured (R2-03). Undoing it refuses to
    /// snapshot/remove the item unless the current item still carries the same `fileIdentity`, so
    /// an unrelated file that replaced the created path is never deleted.
    case createFileTracked(uri: FileURI, contents: Data, identity: String)
    /// A created file whose current version was snapshotted before undo; `identity` is carried
    /// forward for diagnostics and the next redo cycle (R2-03).
    case createFileSnapshotTracked(uri: FileURI, snapshotPath: String, identity: String)
    case createFolder(uri: FileURI)
    case moveToTrash(records: [TrashRecord])
}

/// A single entry on the Cmd+Z / Cmd+Shift+Z undo/redo stack.
public struct UndoTransaction: Identifiable, Sendable, Hashable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let title: String
    public var operation: UndoOperation
    /// Source directories removed by a merge-move even though they produced no file move pair
    /// (empty or nested-empty source folders). Undo recreates them; redo removes them again
    /// (R2-18). Optional on decode for compatibility with previously encoded transactions.
    public var removedEmptyDirectories: [FileURI]
    /// Identity strength recorded when a created file was tracked (R3-06). Optional on decode for
    /// compatibility with previously encoded transactions; when `nil` callers fall back to the
    /// identity-token prefix rule (`meta:`/`sftp:` → weak, otherwise strong).
    public var createFileIdentityStrength: FileIdentityStrength?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        title: String,
        operation: UndoOperation,
        removedEmptyDirectories: [FileURI] = [],
        createFileIdentityStrength: FileIdentityStrength? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
        self.operation = operation
        self.removedEmptyDirectories = removedEmptyDirectories
        self.createFileIdentityStrength = createFileIdentityStrength
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case title
        case operation
        case removedEmptyDirectories
        case createFileIdentityStrength
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        self.title = try container.decode(String.self, forKey: .title)
        self.operation = try container.decode(UndoOperation.self, forKey: .operation)
        self.removedEmptyDirectories = try container.decodeIfPresent([FileURI].self, forKey: .removedEmptyDirectories) ?? []
        self.createFileIdentityStrength = try container.decodeIfPresent(
            FileIdentityStrength.self,
            forKey: .createFileIdentityStrength
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(title, forKey: .title)
        try container.encode(operation, forKey: .operation)
        if !removedEmptyDirectories.isEmpty {
            try container.encode(removedEmptyDirectories, forKey: .removedEmptyDirectories)
        }
        if let createFileIdentityStrength {
            try container.encode(createFileIdentityStrength, forKey: .createFileIdentityStrength)
        }
    }

    public static func rename(from: FileURI, to: FileURI) -> UndoTransaction {
        UndoTransaction(
            title: "重命名「\(from.lastPathComponent)」",
            operation: .rename(from: from, to: to)
        )
    }

    public static func batchRename(pairs: [RenamePair]) -> UndoTransaction {
        UndoTransaction(
            title: "批量重命名 (\(pairs.count) 项)",
            operation: .batchRename(pairs: pairs)
        )
    }

    public static func move(
        pairs: [RenamePair],
        removedEmptyDirectories: [FileURI] = []
    ) -> UndoTransaction {
        let title: String
        if pairs.count == 1 {
            title = "移动「\(pairs[0].from.lastPathComponent)」"
        } else if !pairs.isEmpty {
            title = "移动 \(pairs.count) 项"
        } else {
            title = "移动 \(removedEmptyDirectories.count) 个空文件夹"
        }
        return UndoTransaction(
            title: title,
            operation: .move(pairs: pairs),
            removedEmptyDirectories: removedEmptyDirectories
        )
    }

    public static func createFile(uri: FileURI, contents: Data = Data()) -> UndoTransaction {
        UndoTransaction(
            title: "新建文件「\(uri.lastPathComponent)」",
            operation: .createFile(uri: uri, contents: contents)
        )
    }

    public static func createFileSnapshot(uri: FileURI, snapshotPath: String) -> UndoTransaction {
        UndoTransaction(
            title: "新建文件「\(uri.lastPathComponent)」",
            operation: .createFileSnapshot(uri: uri, snapshotPath: snapshotPath)
        )
    }

    /// Records a created file together with its creation-time `fileIdentity` (R2-03) and the
    /// strength of that identity (R3-06). `strength == nil` keeps the legacy token-prefix fallback.
    public static func createFileTracked(
        uri: FileURI,
        contents: Data = Data(),
        identity: String,
        strength: FileIdentityStrength? = nil
    ) -> UndoTransaction {
        UndoTransaction(
            title: "新建文件「\(uri.lastPathComponent)」",
            operation: .createFileTracked(uri: uri, contents: contents, identity: identity),
            createFileIdentityStrength: strength
        )
    }

    /// Records a created file whose current version was snapshotted before undo (R2-03); `strength`
    /// is carried on the transaction for R3-06 identity verification.
    public static func createFileSnapshotTracked(
        uri: FileURI,
        snapshotPath: String,
        identity: String,
        strength: FileIdentityStrength? = nil
    ) -> UndoTransaction {
        UndoTransaction(
            title: "新建文件「\(uri.lastPathComponent)」",
            operation: .createFileSnapshotTracked(uri: uri, snapshotPath: snapshotPath, identity: identity),
            createFileIdentityStrength: strength
        )
    }

    public static func createFolder(uri: FileURI) -> UndoTransaction {
        UndoTransaction(
            title: "新建文件夹「\(uri.lastPathComponent)」",
            operation: .createFolder(uri: uri)
        )
    }

    public static func moveToTrash(records: [TrashRecord]) -> UndoTransaction {
        let title = records.count == 1
            ? "移至废纸篓「\(records[0].originalURI.lastPathComponent)」"
            : "移至废纸篓 (\(records.count) 项)"
        return UndoTransaction(title: title, operation: .moveToTrash(records: records))
    }
}

// MARK: - Two-Phase Atomic Batch Mover

/// Thrown when an `AtomicBatchMover` batch failed AND one or more rollback moves also failed.
///
/// Rollback failures are never swallowed: callers receive both the original failure and every
/// rollback failure so a half-restored batch can be surfaced to the user (R2-08).
public struct AtomicBatchRollbackError: Error, LocalizedError, Sendable {
    public let originalDescription: String
    public let rollbackFailures: [String]

    public init(originalDescription: String, rollbackFailures: [String]) {
        self.originalDescription = originalDescription
        self.rollbackFailures = rollbackFailures
    }

    public var errorDescription: String? {
        let failures = rollbackFailures.joined(separator: "；")
        return "批量操作失败：\(originalDescription)；回滚未完全成功（\(rollbackFailures.count) 项）：\(failures)"
    }
}

/// Thrown when a move undo/redo failed AND its automatic compensation could not restore the
/// pre-operation state (R3-14).
///
/// `remainingTransaction` is built from live probes of the disk state: it contains only the
/// pairs/directories that still need to be undone (or redone). Callers push that transaction back
/// onto the undo/redo stack instead of the stale full transaction so the history matches reality.
public struct UndoCompensationError: Error, LocalizedError, Sendable {
    public let underlyingDescription: String
    public let compensationFailures: [String]
    public let remainingTransaction: UndoTransaction?

    public init(
        underlyingDescription: String,
        compensationFailures: [String],
        remainingTransaction: UndoTransaction?
    ) {
        self.underlyingDescription = underlyingDescription
        self.compensationFailures = compensationFailures
        self.remainingTransaction = remainingTransaction
    }

    public var errorDescription: String? {
        let failures = compensationFailures.joined(separator: "；")
        let remaining: String
        if let remainingTransaction {
            remaining = "剩余事务：\(remainingTransaction.title)"
        } else {
            remaining = "无剩余可撤销/重做项"
        }
        return "移动操作失败且自动补偿未完全成功：\(underlyingDescription)；补偿失败（\(compensationFailures.count) 项）：\(failures)；\(remaining)"
    }
}

/// Executes multi-item renames/moves atomically using two-phase temporary staging with full rollback on error.
///
/// Handles:
/// - Cyclic swaps (`a.txt -> b.txt`, `b.txt -> a.txt`)
/// - Overlapping chains (`a.txt -> b.txt`, `b.txt -> c.txt`)
/// - Case-only renames on case-insensitive APFS (`readme.md -> README.md`)
/// - Rollback of all previously moved items if any single item fails
public enum AtomicBatchMover {
    private struct ComparisonKey: Hashable {
        let parent: FileURI
        let nameKey: String

        init(uri: FileURI) {
            self.parent = uri.deletingLastPathComponent
            // macOS local APFS is typically case-insensitive; treat local names case-insensitively for safety.
            // S3 has no real directories: object `foo` and prefix `foo/` are distinct keys, so the
            // trailing slash is part of the S3 name identity (R2-08).
            if uri.isLocal {
                self.nameKey = uri.lastPathComponent.lowercased()
            } else if uri.isS3DirectoryPrefix {
                self.nameKey = uri.lastPathComponent + "/"
            } else {
                self.nameKey = uri.lastPathComponent
            }
        }
    }

    public static func execute(pairs: [RenamePair], router: VFSRouter = .shared) async throws {
        let effective = pairs.filter { $0.from != $0.to }
        guard !effective.isEmpty else { return }

        // 1. Validate uniqueness of destinations within the batch.
        var seenDestinations: Set<ComparisonKey> = []
        var duplicates: [String] = []
        for pair in effective {
            let key = ComparisonKey(uri: pair.to)
            if !seenDestinations.insert(key).inserted {
                duplicates.append(pair.to.lastPathComponent)
            }
        }
        if !duplicates.isEmpty {
            throw TransferError.batchRenameCollision(duplicates)
        }

        // 2. Validate all sources exist and no external non-source destination exists.
        // Three-state probes: a failed query (timeout / auth / network) aborts the whole batch
        // instead of being mistaken for "destination is free" and clobbering an existing item.
        let sourceKeys = Set(effective.map { ComparisonKey(uri: $0.from) })
        for pair in effective {
            guard try await router.probeItem(at: pair.from) != nil else {
                throw TransferError.sourceNotFound(pair.from)
            }
            let destKey = ComparisonKey(uri: pair.to)
            if !sourceKeys.contains(destKey) {
                if try await router.probeItem(at: pair.to) != nil {
                    throw TransferError.destinationAlreadyExists(pair.to)
                }
            }
        }

        // Fast path for a single non-case-only move/rename without staging overhead when safe.
        if effective.count == 1 {
            let pair = effective[0]
            let sameCaseInsensitivePath = ComparisonKey(uri: pair.from) == ComparisonKey(uri: pair.to)
            if !sameCaseInsensitivePath {
                try await ensureParentDirectoryExists(for: pair.to, router: router)
                do {
                    try await router.move(from: pair.from, to: pair.to)
                } catch let partial as S3PrefixMovePartialError {
                    // R3-11: the provider copied objects and then failed while deleting sources.
                    // Restore deleted source objects from their destination copies and remove the
                    // extra destination copies before surfacing the original failure.
                    let compensationFailures = await compensatePartialPrefixMove(partial, router: router)
                    throw rollbackAwareError(original: partial, rollbackFailures: compensationFailures)
                }
                return
            }
        }

        // 3. Phase 1: Stage every source to a unique sibling temporary URI.
        var staged: [(pair: RenamePair, tempURI: FileURI)] = []
        staged.reserveCapacity(effective.count)
        let batchToken = UUID().uuidString.prefix(8)

        var phaseOneFailure: Error?
        var phaseOneCompensationFailures: [String] = []
        do {
            for (index, pair) in effective.enumerated() {
                try Task.checkCancellation()
                let parent = pair.from.deletingLastPathComponent
                let tempName = ".folio-stage-\(batchToken)-\(index)-\(UUID().uuidString.prefix(6))"
                // Preserve S3 directory identity: a prefix temp URI keeps its trailing slash so a
                // directory move never turns into a same-named object move (R2-08).
                let isDirectory = pair.from.isS3DirectoryPrefix || pair.to.isS3DirectoryPrefix
                let tempURI = parent.appendingPathComponent(tempName, isDirectory: isDirectory)
                do {
                    try await router.move(from: pair.from, to: tempURI)
                } catch let partial as S3PrefixMovePartialError {
                    // R3-11: compensate the current failed move (restore source objects from their
                    // temp copies, drop extra temp copies); the current pair is not in `staged`.
                    phaseOneFailure = partial
                    phaseOneCompensationFailures = await compensatePartialPrefixMove(partial, router: router)
                    break
                }
                staged.append((pair, tempURI))
            }
        } catch {
            phaseOneFailure = error
        }

        if let phaseOneFailure {
            // Roll back any already-staged items in reverse order. Rollback failures (including
            // partial-prefix compensation failures) are collected and reported together with the
            // original failure instead of being swallowed (R2-08, R3-11).
            var rollbackFailures = phaseOneCompensationFailures
            for entry in staged.reversed() {
                do {
                    try await router.move(from: entry.tempURI, to: entry.pair.from)
                } catch {
                    rollbackFailures.append(rollbackFailureDescription(
                        from: entry.tempURI,
                        to: entry.pair.from,
                        error: error
                    ))
                }
            }
            throw rollbackAwareError(original: phaseOneFailure, rollbackFailures: rollbackFailures)
        }

        // 4. Phase 2: Move each staged temporary URI into its final destination.
        var finalized: [(pair: RenamePair, tempURI: FileURI)] = []
        finalized.reserveCapacity(staged.count)

        var phaseTwoFailure: Error?
        var phaseTwoCompensationFailures: [String] = []
        do {
            for entry in staged {
                try Task.checkCancellation()
                do {
                    try await ensureParentDirectoryExists(for: entry.pair.to, router: router)
                    try await router.move(from: entry.tempURI, to: entry.pair.to)
                } catch let partial as S3PrefixMovePartialError {
                    // R3-11: restore the current pair's temp copies (or remove extra final copies)
                    // before the normal rollback moves the finalized/staged entries back.
                    phaseTwoFailure = partial
                    phaseTwoCompensationFailures = await compensatePartialPrefixMove(partial, router: router)
                    break
                }
                finalized.append(entry)
            }
        } catch {
            phaseTwoFailure = error
        }

        if let phaseTwoFailure {
            // Roll back finalized items back to their temp URIs, then restore every staged item to original source.
            var rollbackFailures = phaseTwoCompensationFailures
            for done in finalized.reversed() {
                do {
                    try await router.move(from: done.pair.to, to: done.tempURI)
                } catch {
                    rollbackFailures.append(rollbackFailureDescription(
                        from: done.pair.to,
                        to: done.tempURI,
                        error: error
                    ))
                }
            }
            for entry in staged.reversed() {
                do {
                    try await router.move(from: entry.tempURI, to: entry.pair.from)
                } catch {
                    rollbackFailures.append(rollbackFailureDescription(
                        from: entry.tempURI,
                        to: entry.pair.from,
                        error: error
                    ))
                }
            }
            throw rollbackAwareError(original: phaseTwoFailure, rollbackFailures: rollbackFailures)
        }
    }

    // MARK: - S3 Partial Prefix Move Compensation (R3-11)

    /// Compensates the *current* failed S3 prefix/object move reported by
    /// `S3PrefixMovePartialError`: deleted source objects are restored by moving their destination
    /// copies back; destination copies whose source is still intact are removed (non-directory
    /// objects with `removeNonDirectoryItem`, directory markers with `removeEmptyDirectory` once
    /// their children are gone). Non-directory records are processed first so directory markers
    /// can be removed/restored after they become empty.
    ///
    /// - Returns: human-readable descriptions of every compensation step that failed. An empty
    ///   array means the disk was fully restored for this failed move.
    private static func compensatePartialPrefixMove(
        _ partial: S3PrefixMovePartialError,
        router: VFSRouter
    ) async -> [String] {
        await S3PartialMoveCompensator.compensate(partial, router: router)
    }

    private static func rollbackFailureDescription(from: FileURI, to: FileURI, error: Error) -> String {
        "\(from.displayPath) → \(to.displayPath)：\(error.localizedDescription)"
    }

    /// Returns the original failure unchanged when every rollback move succeeded; otherwise wraps
    /// both the original and rollback failures in `AtomicBatchRollbackError`.
    private static func rollbackAwareError(original: Error, rollbackFailures: [String]) -> Error {
        guard !rollbackFailures.isEmpty else { return original }
        return AtomicBatchRollbackError(
            originalDescription: original.localizedDescription,
            rollbackFailures: rollbackFailures
        )
    }

    private static func ensureParentDirectoryExists(for uri: FileURI, router: VFSRouter) async throws {
        let parent = uri.deletingLastPathComponent
        if let parentItem = try await router.probeItem(at: parent) {
            guard parentItem.isPhysicalDirectory else {
                throw VFSError.notADirectory(parent)
            }
        } else {
            try await router.createDirectory(at: parent)
        }
    }
}

// MARK: - Undo / Redo Transaction Manager

/// Manages Folio's Cmd+Z / Cmd+Shift+Z transaction stack for rename, batch rename, move, create file/folder, and trash.
@MainActor
@Observable
public final class UndoTransactionManager {
    public static let shared = UndoTransactionManager()

    public private(set) var undoStack: [UndoTransaction] = []
    public private(set) var redoStack: [UndoTransaction] = []
    public private(set) var isExecuting: Bool = false
    public private(set) var lastError: String?

    public let maxHistoryCount: Int

    @ObservationIgnored
    private let router: VFSRouter

    /// Managed snapshot store used to keep later edits to a created file across undo/redo.
    @ObservationIgnored
    public let snapshotStore: UndoSnapshotStore

    public init(
        router: VFSRouter = .shared,
        maxHistoryCount: Int = 100,
        snapshotStore: UndoSnapshotStore = .shared
    ) {
        self.router = router
        self.maxHistoryCount = max(1, maxHistoryCount)
        self.snapshotStore = snapshotStore
    }

    // MARK: - Computed Properties

    public var canUndo: Bool {
        !undoStack.isEmpty && !isExecuting
    }

    public var canRedo: Bool {
        !redoStack.isEmpty && !isExecuting
    }

    public var undoActionTitle: String? {
        guard let top = undoStack.last else { return nil }
        return "撤销\(top.title)"
    }

    public var redoActionTitle: String? {
        guard let top = redoStack.last else { return nil }
        return "重做\(top.title)"
    }

    // MARK: - History Management

    /// Records a completed reversible transaction onto the undo stack and clears redo history.
    public func record(_ transaction: UndoTransaction) {
        // R4-06: never keep an undo entry for a destructive move that would require an unsafe SFTP
        // write-back. (Entry points reject earlier; this guards the history layer as a last resort.)
        if case .move(let pairs) = transaction.operation {
            // R5-06: unconditional SFTP rejection — no filename or internal-scope exemption.
            let unsafe = pairs.contains { pair in
                SafeMovePolicy.involvesSFTP(pair.from) || SafeMovePolicy.involvesSFTP(pair.to)
            }
            if unsafe {
                lastError = SafeMovePolicy.sftpUnsupportedMessage
                return
            }
        }
        // Redo entries are discarded when a new operation is recorded; release their snapshots.
        discardSnapshots(in: redoStack)
        undoStack.append(transaction)
        if undoStack.count > maxHistoryCount {
            let overflow = undoStack.count - maxHistoryCount
            discardSnapshots(in: Array(undoStack.prefix(overflow)))
            undoStack.removeFirst(overflow)
        }
        redoStack.removeAll()
        lastError = nil
    }

    public func clearHistory() {
        discardSnapshots(in: undoStack)
        discardSnapshots(in: redoStack)
        undoStack.removeAll()
        redoStack.removeAll()
        lastError = nil
    }

    private func discardSnapshots(in transactions: [UndoTransaction]) {
        for transaction in transactions {
            switch transaction.operation {
            case .createFileSnapshot(_, let snapshotPath),
                 .createFileSnapshotTracked(_, let snapshotPath, _):
                snapshotStore.discardSnapshot(at: snapshotPath)
            default:
                break
            }
        }
    }

    // MARK: - Undo & Redo Execution

    /// Reverts the most recent transaction and pushes it onto the redo stack.
    @discardableResult
    public func undo() async throws -> UndoTransaction? {
        guard !isExecuting else {
            throw TransferError.undoUnavailable("另一个撤销或重做操作正在执行中")
        }
        guard var transaction = undoStack.popLast() else {
            return nil
        }

        isExecuting = true
        lastError = nil
        defer { isExecuting = false }

        do {
            try await executeInverse(of: &transaction)
            redoStack.append(transaction)
            return transaction
        } catch let compensation as UndoCompensationError {
            // R3-14: compensation could not restore the pre-undo state, so push only the work that
            // actually remains according to live probes (never the stale full transaction).
            if let remaining = compensation.remainingTransaction {
                undoStack.append(remaining)
            }
            lastError = compensation.localizedDescription
            throw compensation
        } catch {
            // Restore onto undo stack so the transaction is not lost on recoverable errors.
            undoStack.append(transaction)
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Re-applies the most recently undone transaction and pushes it back onto the undo stack.
    @discardableResult
    public func redo() async throws -> UndoTransaction? {
        guard !isExecuting else {
            throw TransferError.undoUnavailable("另一个撤销或重做操作正在执行中")
        }
        guard var transaction = redoStack.popLast() else {
            return nil
        }

        isExecuting = true
        lastError = nil
        defer { isExecuting = false }

        do {
            try await executeForward(of: &transaction)
            undoStack.append(transaction)
            return transaction
        } catch let compensation as UndoCompensationError {
            // R3-14: mirror undo() — push only the remaining redo work described by live probes.
            if let remaining = compensation.remainingTransaction {
                redoStack.append(remaining)
            }
            lastError = compensation.localizedDescription
            throw compensation
        } catch {
            redoStack.append(transaction)
            lastError = error.localizedDescription
            throw error
        }
    }

    // MARK: - Convenience Undoable File Operations

    public func performRename(from source: FileURI, to destination: FileURI) async throws {
        guard source != destination else { return }
        try await AtomicBatchMover.execute(pairs: [RenamePair(from: source, to: destination)], router: router)
        record(.rename(from: source, to: destination))
    }

    public func performBatchRename(pairs: [RenamePair]) async throws {
        let effective = pairs.filter { $0.from != $0.to }
        guard !effective.isEmpty else { return }
        try await AtomicBatchMover.execute(pairs: effective, router: router)
        record(.batchRename(pairs: effective))
    }

    public func performMove(pairs: [RenamePair]) async throws {
        let effective = pairs.filter { $0.from != $0.to }
        guard !effective.isEmpty else { return }
        try Self.ensureUndoableMove(pairs: effective)
        try await AtomicBatchMover.execute(pairs: effective, router: router)
        record(.move(pairs: effective))
    }

    /// R4-06: rejects destructive moves involving SFTP before any source is deleted or any undo
    /// entry is recorded (SFTP cannot accept the exclusive write-back an undo would require).
    private static func ensureUndoableMove(pairs: [RenamePair]) throws {
        for pair in pairs where SafeMovePolicy.involvesSFTP(pair.from) || SafeMovePolicy.involvesSFTP(pair.to) {
            // R5-06: undo moves are user-level destructive moves; never exempt SFTP.
            throw VFSError.unsupportedOperation(SafeMovePolicy.sftpUnsupportedMessage)
        }
    }

    /// Moves file pairs while also recording source empty directories that were removed by a
    /// merge-move, so undo recreates them and redo removes them again (R2-18).
    public func performMove(pairs: [RenamePair], removedEmptyDirectories: [FileURI]) async throws {
        let effective = pairs.filter { $0.from != $0.to }
        guard !effective.isEmpty || !removedEmptyDirectories.isEmpty else { return }
        try Self.ensureUndoableMove(pairs: effective)
        if !effective.isEmpty {
            try await AtomicBatchMover.execute(pairs: effective, router: router)
        }
        record(.move(pairs: effective, removedEmptyDirectories: removedEmptyDirectories))
    }

    public func performCreateFile(at uri: FileURI, contents: Data = Data()) async throws {
        // R3-05: create exclusively so a racing file at the same URI is never truncated or
        // overwritten; the provider's `alreadyExists` maps to the UI-facing conflict error.
        try await createFileExclusiveMappingExists(at: uri, contents: contents)
        // Capture the new file's identity AND its strength so a later undo can tell an in-place edit
        // apart from an external replacement at the same path (R2-03, R3-06). The operation is
        // ALWAYS identity-tracked; when no identity can be derived the token is empty and the
        // strength is `.unknown`, which makes undo refuse rather than delete blindly.
        let identity = await probedCreateIdentity(at: uri)
        record(UndoTransaction.createFileTracked(
            uri: uri,
            contents: contents,
            identity: identity.token,
            strength: identity.strength
        ))
    }

    public func performCreateDirectory(at uri: FileURI) async throws {
        // R3-05: exclusive creation — an existing directory (or a racing creation) is reported as a
        // conflict instead of being silently reused.
        try await createDirectoryExclusiveMappingExists(at: uri)
        record(.createFolder(uri: uri))
    }

    /// Moves local items to macOS Trash while capturing exact recovery URLs for Cmd+Z restore.
    /// - On File Provider cloud drives where macOS moves an item to cloud trash without returning a
    ///   local `~/.Trash` recovery path, succeeds cleanly without recording a local undo entry.
    /// - On mounted volumes that have no Trash (e.g. WebDAV, 115Mac, macFUSE, rclone), throws
    ///   `TransferError.trashNotSupportedOnVolume` so callers can prompt for immediate deletion.
    /// - Non-local VFS items fall back to `router.trash(itemAt:)`.
    ///
    /// Every URI is validated BEFORE anything is mutated: if any URI sits on a provider/volume
    /// without Trash support, `TransferError.trashNotSupportedOnVolume` is thrown and every item
    /// (including supported local ones) is left untouched.
    @discardableResult
    public func performTrash(uris: [FileURI]) async throws -> [TrashRecord] {
        guard !uris.isEmpty else { return [] }

        // Preserve caller order while removing duplicates so no item is trashed twice.
        var seenURIs: Set<FileURI> = []
        let targets = uris.filter { seenURIs.insert($0).inserted }

        // Pre-validate Trash support for ALL URIs before mutating a single item.
        let unsupported = targets.filter { !router.supportsTrash(for: $0) }
        if let firstUnsupported = unsupported.first {
            throw TransferError.trashNotSupportedOnVolume(
                volumeName: TrashCoordinator.volumeDisplayName(for: firstUnsupported),
                uris: unsupported
            )
        }

        // Pre-validate existence with throwing probes so a missing later item cannot leave earlier
        // items already trashed with no undo record.
        for uri in targets {
            guard try await router.probeItem(at: uri) != nil else {
                throw TransferError.sourceNotFound(uri)
            }
        }

        var records: [TrashRecord] = []
        records.reserveCapacity(targets.count)

        for (index, uri) in targets.enumerated() {
            if let localURL = uri.localFileURL {
                do {
                    if let trashedURL = try Self.trashLocalItem(at: localURL) {
                        records.append(TrashRecord(originalURI: uri, trashedURI: FileURI.fileURL(trashedURL)))
                    }
                } catch {
                    if Self.isTrashUnsupportedError(error) {
                        if !records.isEmpty {
                            record(.moveToTrash(records: records))
                        }
                        let volumeName = TrashCoordinator.volumeDisplayName(for: uri)
                        let remaining = Array(targets[index...])
                        throw TransferError.trashNotSupportedOnVolume(volumeName: volumeName, uris: remaining)
                    }
                    // Persist the undo entry for items already trashed before propagating.
                    if !records.isEmpty {
                        record(.moveToTrash(records: records))
                    }
                    throw error
                }
            } else {
                try await router.trash(itemAt: uri)
            }
        }

        if !records.isEmpty {
            record(.moveToTrash(records: records))
        }
        return records
    }

    // MARK: - Private Execution Helpers

    private func executeInverse(of transaction: inout UndoTransaction) async throws {
        switch transaction.operation {
        case .rename(let from, let to):
            try await AtomicBatchMover.execute(pairs: [RenamePair(from: to, to: from)], router: router)

        case .batchRename(let pairs):
            let reversedPairs = pairs.reversed().map(\.reversed)
            try await AtomicBatchMover.execute(pairs: reversedPairs, router: router)

        case .move(let pairs):
            let reversedPairs = pairs.reversed().map(\.reversed)
            let removedDirectories = transaction.removedEmptyDirectories
            // Validate every removed empty folder BEFORE moving any file so a conflict leaves the
            // whole transaction untouched (R2-18). Also remember which removed directories are
            // absent right now: those are the ones this undo may recreate (explicitly or as a
            // parent of restored files) and must remove again if a later step fails (R3-14).
            let absentDirectoriesBeforeUndo = try await validateRemovedDirectoriesForUndo(removedDirectories)
            var movedBackPairs: [RenamePair] = []
            var createdDirectories: [FileURI] = []
            do {
                if !reversedPairs.isEmpty {
                    try await AtomicBatchMover.execute(pairs: reversedPairs, router: router)
                    movedBackPairs = reversedPairs
                }
                try await recreateRemovedEmptyDirectories(
                    removedDirectories,
                    createdDirs: &createdDirectories
                )
            } catch {
                // If the move-back batch itself failed with an incomplete rollback, the disk may
                // not match the pre-undo state: never restore the stale full transaction; report
                // exactly the work that probes show still remains (R3-14).
                if let rollbackError = error as? AtomicBatchRollbackError {
                    let remaining = await remainingTransactionForUndo(
                        pairs: pairs,
                        removedDirectories: removedDirectories
                    )
                    throw UndoCompensationError(
                        underlyingDescription: rollbackError.localizedDescription,
                        compensationFailures: rollbackError.rollbackFailures,
                        remainingTransaction: remaining
                    )
                }
                // R3-14: a failed undo must leave the disk exactly as it was before this undo. Move
                // the already-restored files back to their destinations and remove the empty
                // directories this undo created. If compensation succeeds the original error is
                // rethrown and undo() restores the full transaction; otherwise the caller receives
                // an UndoCompensationError carrying only the work that still remains.
                if let compensationError = await compensateFailedMoveUndo(
                    movedBackPairs: movedBackPairs,
                    createdDirectories: createdDirectories,
                    absentDirectoriesBeforeUndo: absentDirectoriesBeforeUndo,
                    originalPairs: pairs,
                    removedDirectories: removedDirectories,
                    originalError: error
                ) {
                    throw compensationError
                }
                throw error
            }

        case .createFile(let uri, _), .createFileSnapshot(let uri, _):
            // Legacy untracked operations (manually recorded or persisted before R2-03) keep the
            // R2 type-only behavior: verify the target is still a regular file, snapshot it and
            // remove it. They carry no identity token, so no token comparison is possible.
            try await undoLegacyCreatedFile(uri: uri, transaction: &transaction)

        case .createFileTracked(let uri, _, _), .createFileSnapshotTracked(let uri, _, _):
            // Identity-tracked created file (R2-03, R3-06): only a STRONG identity matching the
            // recorded token may be snapshotted and deleted. Weak/unknown records are refused
            // outright because a same-size/same-mtime replacement cannot be distinguished.
            try await undoTrackedCreatedFile(uri: uri, transaction: &transaction)

        case .createFolder(let uri):
            guard let item = try await router.probeItem(at: uri) else {
                throw TransferError.undoConflict("找不到要撤销的新建文件夹：\(uri.displayPath)")
            }
            guard item.isPhysicalDirectory else {
                throw TransferError.undoConflict("目标已不是文件夹：\(uri.displayPath)")
            }
            let children = try await router.listAllItems(at: uri, options: ListOptions(includeHidden: true))
            guard children.isEmpty else {
                throw TransferError.undoConflict("文件夹「\(uri.lastPathComponent)」非空，无法安全撤销新建")
            }
            // `rmdir` semantics: a child that appeared after listing makes this throw and keeps
            // the folder (and its children) intact instead of recursively deleting them.
            try await router.removeEmptyDirectory(at: uri)

        case .moveToTrash(let records):
            for record in records.reversed() {
                guard try await router.probeItem(at: record.trashedURI) != nil else {
                    throw TransferError.undoConflict("废纸篓中已找不到「\(record.originalURI.lastPathComponent)」，可能已被清倒")
                }
                if try await router.probeItem(at: record.originalURI) != nil {
                    throw TransferError.destinationAlreadyExists(record.originalURI)
                }
            }
            let restorePairs = records.reversed().map { RenamePair(from: $0.trashedURI, to: $0.originalURI) }
            try await AtomicBatchMover.execute(pairs: restorePairs, router: router)
        }
    }

    private func executeForward(of transaction: inout UndoTransaction) async throws {
        switch transaction.operation {
        case .rename(let from, let to):
            try await AtomicBatchMover.execute(pairs: [RenamePair(from: from, to: to)], router: router)

        case .batchRename(let pairs):
            try await AtomicBatchMover.execute(pairs: pairs, router: router)

        case .move(let pairs):
            let removedDirectories = transaction.removedEmptyDirectories
            // If a removed empty folder path is now occupied by a non-directory, abort before moving
            // anything so redo never clobbers an unrelated file (R2-18).
            try await validateRemovedDirectoriesForRedo(removedDirectories)
            var pairsMoved = false
            var removedDirectoriesDone: [FileURI] = []
            do {
                if !pairs.isEmpty {
                    try await AtomicBatchMover.execute(pairs: pairs, router: router)
                    pairsMoved = true
                }
                try await removeRemovedEmptyDirectories(
                    removedDirectories,
                    removedDirsDone: &removedDirectoriesDone
                )
            } catch {
                // Incomplete pair rollback: never restore the stale full transaction; report the
                // remaining redo work according to live probes (R3-14).
                if let rollbackError = error as? AtomicBatchRollbackError {
                    let remaining = await remainingTransactionForRedo(
                        pairs: pairs,
                        removedDirectories: removedDirectories
                    )
                    throw UndoCompensationError(
                        underlyingDescription: rollbackError.localizedDescription,
                        compensationFailures: rollbackError.rollbackFailures,
                        remainingTransaction: remaining
                    )
                }
                // R3-14: if pair moves already happened (or some empty dirs were already removed),
                // compensate so the disk returns to the post-undo state: recreate the removed empty
                // dirs parent-first, then move the pairs back. A pair-move failure is handled by
                // AtomicBatchMover's own rollback, so no move compensation is needed for it.
                guard pairsMoved || !removedDirectoriesDone.isEmpty else { throw error }
                if let compensationError = await compensateFailedMoveRedo(
                    movedPairs: pairs,
                    removedDirectoriesDone: removedDirectoriesDone,
                    removedDirectories: removedDirectories,
                    originalError: error
                ) {
                    throw compensationError
                }
                throw error
            }

        case .createFile(let uri, let contents):
            // R3-05: redo forward must not overwrite a racing/competing target.
            try await createFileExclusiveMappingExists(at: uri, contents: contents)

        case .createFileTracked(let uri, let contents, _):
            // R3-05: redo forward must not overwrite a racing/competing target. R3-06: capture the
            // re-created file's identity AND strength from a fresh probe (never carry the stale
            // creation token forward blindly).
            try await createFileExclusiveMappingExists(at: uri, contents: contents)
            let recreated = await probedCreateIdentity(at: uri)
            transaction.operation = .createFileTracked(
                uri: uri,
                contents: contents,
                identity: recreated.token
            )
            transaction.createFileIdentityStrength = recreated.strength

        case .createFileSnapshot(let uri, let snapshotPath):
            // Redo restores the snapshot captured at undo time, so later edits survive the round
            // trip. The target must be free; the snapshot is kept if the restore fails.
            try await restoreSnapshotForRedo(uri: uri, snapshotPath: snapshotPath)
            // Restored from the snapshot (which is now discarded); a subsequent undo will snapshot
            // the current file again, so the raw-contents variant is the correct resting state.
            transaction.operation = .createFile(uri: uri, contents: Data())

        case .createFileSnapshotTracked(let uri, let snapshotPath, _):
            // Same verified restore as the legacy snapshot variant, then capture the restored
            // file's identity + strength so a subsequent undo re-validates against the current item
            // (R2-03, R3-06). A failed/unknown probe records `.unknown`, so a later undo refuses
            // instead of deleting based on a stale token.
            try await restoreSnapshotForRedo(uri: uri, snapshotPath: snapshotPath)
            let recreated = await probedCreateIdentity(at: uri)
            transaction.operation = .createFileTracked(
                uri: uri,
                contents: Data(),
                identity: recreated.token
            )
            transaction.createFileIdentityStrength = recreated.strength

        case .createFolder(let uri):
            // R3-05: exclusive directory creation (never reuses a racing directory).
            try await createDirectoryExclusiveMappingExists(at: uri)

        case .moveToTrash(let records):
            var updatedRecords: [TrashRecord] = []
            updatedRecords.reserveCapacity(records.count)
            for record in records {
                guard let localURL = record.originalURI.localFileURL else {
                    try await router.trash(itemAt: record.originalURI)
                    continue
                }
                guard try await router.probeItem(at: record.originalURI) != nil else {
                    throw TransferError.sourceNotFound(record.originalURI)
                }
                if let newTrashedURL = try Self.trashLocalItem(at: localURL) {
                    updatedRecords.append(TrashRecord(originalURI: record.originalURI, trashedURI: FileURI.fileURL(newTrashedURL)))
                }
            }
            transaction.operation = .moveToTrash(records: updatedRecords)
        }
    }

    // MARK: - Created-File Identity Helpers (R2-03)

    /// Version token used to tell an in-place edit apart from an external replacement at a created
    /// path (R2-03).
    ///
    /// Prefers the provider-supplied `FileItem.fileIdentity` (local `dev:ino`, SFTP/WebDAV/S3
    /// ETag etc.). Remote items whose provider does not populate it still get a fallback token
    /// derived from the item metadata (`kind` + `size` + `modifiedAt`). R3-06 records such a
    /// metadata-derived token as WEAK, and undo refuses weak/unknown identities because a
    /// same-size/same-mtime replacement cannot be distinguished from an in-place edit. Local items
    /// without an identity return `nil`.
    public nonisolated static func effectiveIdentity(for item: FileItem, uri: FileURI) -> String? {
        if let identity = item.fileIdentity { return identity }
        guard uri.isRemote else { return nil }
        let sizeToken = item.size.map(String.init) ?? "-"
        let modifiedToken = item.modifiedAt.map { String($0.timeIntervalSince1970) } ?? "-"
        return "meta:\(item.kind.rawValue):\(sizeToken):\(modifiedToken)"
    }

    /// Instance accessor for `effectiveIdentity(for:uri:)`.
    public nonisolated func effectiveIdentity(for item: FileItem, uri: FileURI) -> String? {
        Self.effectiveIdentity(for: item, uri: uri)
    }

    /// Probes `uri` and captures the identity token + strength for a created file (R3-06).
    ///
    /// - Strong: the provider reports `.strong` AND supplies a non-empty token.
    /// - Weak: no strong token, but a token can still be derived (`fileIdentity` or the
    ///   metadata fallback `meta:<kind>:<size>:<mtime>` for remote items).
    /// - Unknown: the probe failed or no identity token can be derived at all (empty token).
    private func probedCreateIdentity(at uri: FileURI) async -> (token: String, strength: FileIdentityStrength) {
        guard let item = try? await router.probeItem(at: uri) else {
            return ("", .unknown)
        }
        if item.effectiveIdentityStrength == .strong, let token = item.fileIdentity, !token.isEmpty {
            return (token, .strong)
        }
        if let token = Self.effectiveIdentity(for: item, uri: uri), !token.isEmpty {
            return (token, .weak)
        }
        return ("", .unknown)
    }

    /// The creation-time identity recorded on an identity-tracked create-file operation, if any.
    private static func trackedIdentity(of operation: UndoOperation) -> String? {
        switch operation {
        case .createFileTracked(_, _, let identity), .createFileSnapshotTracked(_, _, let identity):
            return identity
        default:
            return nil
        }
    }

    /// Strength recorded for an identity-tracked create-file transaction (R3-06).
    ///
    /// Uses the explicit field when present; otherwise falls back to the token prefix rule for
    /// transactions persisted/manually recorded before the field existed: `meta:`/`sftp:` tokens
    /// and `webdav:`/`s3:` metadata fallbacks (`<mtime>:<size>`) are treated as weak; local
    /// `dev:ino:birth`, ETags and other tokens are treated as strong.
    private static func recordedCreateFileStrength(for transaction: UndoTransaction) -> FileIdentityStrength? {
        if let explicit = transaction.createFileIdentityStrength { return explicit }
        guard let identity = trackedIdentity(of: transaction.operation) else { return nil }
        if identity.hasPrefix("meta:") || identity.hasPrefix("sftp:") { return .weak }
        if identity.hasPrefix("webdav:") || identity.hasPrefix("s3:") {
            let suffix = identity.dropFirst(identity.hasPrefix("webdav:") ? 7 : 3)
            let parts = suffix.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, parts.allSatisfy({ Int64($0) != nil || $0 == "-1" }) {
                return .weak
            }
        }
        return .strong
    }

    /// Maps a provider `alreadyExists` to the UI-facing conflict error while rethrowing everything
    /// else unchanged (R3-05).
    private func createFileExclusiveMappingExists(at uri: FileURI, contents: Data) async throws {
        do {
            try await router.createFileExclusive(at: uri, contents: contents)
        } catch let error as VFSError {
            if case .alreadyExists = error {
                throw TransferError.destinationAlreadyExists(uri)
            }
            throw error
        }
    }

    /// Exclusive directory creation with `alreadyExists` mapped to `destinationAlreadyExists`
    /// (R3-05).
    private func createDirectoryExclusiveMappingExists(at uri: FileURI) async throws {
        do {
            try await router.createDirectoryExclusive(at: uri)
        } catch let error as VFSError {
            if case .alreadyExists = error {
                throw TransferError.destinationAlreadyExists(uri)
            }
            throw error
        }
    }

    /// Undo of a legacy untracked created-file operation (R2-03 behavior kept for compatibility).
    private func undoLegacyCreatedFile(uri: FileURI, transaction: inout UndoTransaction) async throws {
        guard let currentItem = try await router.probeItem(at: uri) else {
            throw TransferError.undoConflict("找不到要撤销的新建文件：\(uri.displayPath)")
        }
        guard Self.isRestorableCreatedFile(currentItem) else {
            throw TransferError.undoConflict(
                "目标已不是新建时的普通文件类型：\(uri.displayPath)（\(currentItem.typeDescription)）"
            )
        }
        if let localURL = uri.localFileURL {
            // Local snapshot: atomic rename when possible, verified stream copy otherwise. The
            // original is removed inside the store only after a verified snapshot exists.
            let snapshotPath = try await snapshotStore.snapshotLocalFile(currentURL: localURL, uri: uri)
            transaction.operation = .createFileSnapshot(uri: uri, snapshotPath: snapshotPath)
            return
        }
        // Remote snapshot: stream the current bytes first; if that fails the remote is untouched.
        let snapshotPath = try await snapshotStore.snapshotRemoteFile(
            uri: uri,
            expectedSize: currentItem.size,
            router: router
        )
        do {
            try await router.deletePermanently(itemAt: uri)
        } catch {
            snapshotStore.discardSnapshot(at: snapshotPath)
            throw error
        }
        transaction.operation = .createFileSnapshot(uri: uri, snapshotPath: snapshotPath)
    }

    /// Undo of an identity-tracked created file (R3-06).
    ///
    /// - Weak/unknown recorded identity → `UndoError.unverifiableFileIdentity`; nothing is
    ///   snapshotted or deleted and the target stays untouched.
    /// - Strong identity → the current item must still report `.strong` with the exact recorded
    ///   token (otherwise `TransferError.undoConflict`). Local snapshots move the file via
    ///   `snapshotLocalFile`; remote snapshots are re-validated after streaming and deleted with
    ///   the conditional delete primitive.
    private func undoTrackedCreatedFile(uri: FileURI, transaction: inout UndoTransaction) async throws {
        let recordedStrength = Self.recordedCreateFileStrength(for: transaction) ?? .unknown
        let recordedIdentity = Self.trackedIdentity(of: transaction.operation) ?? ""
        guard recordedStrength == .strong, !recordedIdentity.isEmpty else {
            throw UndoError.unverifiableFileIdentity(
                uri: uri,
                reason: Self.unverifiableIdentityReason(strength: recordedStrength)
            )
        }

        guard let currentItem = try await router.probeItem(at: uri) else {
            throw TransferError.undoConflict("找不到要撤销的新建文件：\(uri.displayPath)")
        }
        guard Self.isRestorableCreatedFile(currentItem) else {
            throw TransferError.undoConflict(
                "目标已不是新建时的普通文件类型：\(uri.displayPath)（\(currentItem.typeDescription)）"
            )
        }
        // A strong identity can only be verified against a still-strong, identical token. A
        // provider that downgraded to weak/unknown (or a changed token) is treated as a conflict.
        guard currentItem.effectiveIdentityStrength == .strong,
              let currentToken = currentItem.fileIdentity,
              currentToken == recordedIdentity else {
            throw TransferError.undoConflict(
                "文件身份已变化（可能已被外部替换），已拒绝撤销以避免误删无关文件：\(uri.displayPath)"
            )
        }

        if let localURL = uri.localFileURL {
            // Local path unchanged from R2: identity was checked above, then the snapshot move
            // captures the current bytes and removes the original.
            let snapshotPath = try await snapshotStore.snapshotLocalFile(
                currentURL: localURL,
                uri: uri,
                expectedIdentityToken: recordedIdentity
            )
            transaction.operation = .createFileSnapshotTracked(
                uri: uri,
                snapshotPath: snapshotPath,
                identity: recordedIdentity
            )
            transaction.createFileIdentityStrength = recordedStrength
            return
        }

        // Remote snapshot: stream the current bytes first; if that fails the remote is untouched.
        let snapshotPath = try await snapshotStore.snapshotRemoteFile(
            uri: uri,
            expectedSize: currentItem.size,
            router: router
        )
        // Re-probe AFTER the snapshot: the object may have been replaced while it was streamed.
        // Only a still-strong identity equal to the recorded token may be deleted; otherwise the
        // snapshot is discarded and the target is left intact.
        let revalidated: FileItem?
        do {
            revalidated = try await router.probeItem(at: uri)
        } catch {
            snapshotStore.discardSnapshot(at: snapshotPath)
            throw TransferError.undoConflict(
                "无法重新确认远程文件身份，已拒绝删除以免误删无关文件：\(uri.displayPath)"
            )
        }
        guard let revalidated else {
            snapshotStore.discardSnapshot(at: snapshotPath)
            throw TransferError.undoConflict(
                "远程文件在快照期间已消失，已拒绝删除以免误删无关文件：\(uri.displayPath)"
            )
        }
        guard revalidated.effectiveIdentityStrength == .strong,
              let revalidatedToken = revalidated.fileIdentity,
              revalidatedToken == recordedIdentity else {
            snapshotStore.discardSnapshot(at: snapshotPath)
            throw TransferError.undoConflict(
                "远程文件在快照期间发生变化，已拒绝删除以免误删无关文件：\(uri.displayPath)"
            )
        }
        // Defence in depth for provider mock/weak-version backends whose strong token does not
        // change on in-place edits: the byte size must not have changed while the snapshot was
        // streamed, and a known modification date must still match the pre-snapshot item.
        if revalidated.size != currentItem.size
            || (currentItem.modifiedAt != nil && revalidated.modifiedAt != nil
                && revalidated.modifiedAt != currentItem.modifiedAt) {
            snapshotStore.discardSnapshot(at: snapshotPath)
            throw TransferError.undoConflict(
                "远程文件在快照期间发生变化，已拒绝删除以免误删无关文件：\(uri.displayPath)"
            )
        }
        do {
            // Conditional delete: providers with If-Match / strong identity checks refuse a
            // racing replacement atomically instead of deleting by path alone.
            try await router.deletePermanentlyIfMatches(at: uri, expectedIdentity: recordedIdentity)
        } catch {
            // R4-01: only a definite rejection (the server explicitly did not delete) may discard
            // the local snapshot. A network/timeout/5xx failure has an unknown outcome: the server
            // may already have deleted the source, so the snapshot may be the only surviving copy.
            switch error.remoteMutationFailureKind {
            case .confirmedAbsent:
                // Source is confirmed gone; the snapshot is kept as the redo snapshot and undo
                // completes successfully below.
                break
            case .definiteRejection:
                snapshotStore.discardSnapshot(at: snapshotPath)
                if let vfs = error as? VFSError, case .identityMismatch = vfs {
                    throw TransferError.undoConflict(
                        "文件身份已变化（删除前条件校验未通过），已拒绝删除以免误删无关文件：\(uri.displayPath)"
                    )
                }
                throw error
            case .uncertain:
                // R5-01 rule A: a DELETE whose result is unknown may still be queued server-side
                // and complete moments later. Only a read-only probe confirming the source is gone
                // lets undo complete with the snapshot kept as the redo snapshot. If the source is
                // still visible OR the probe fails/is inconsistent, NEVER discard the local
                // snapshot: the delayed delete could turn the visible source into nothing and the
                // snapshot may be the only surviving copy. Keep it, report its full path, and
                // restore the original transaction (the outer undo catch does that).
                let probeResult: Result<FileItem?, Error>
                do {
                    probeResult = .success(try await router.probeItem(at: uri))
                } catch {
                    probeResult = .failure(error)
                }
                switch probeResult {
                case .failure(let probeError):
                    throw UndoUnknownDeleteOutcomeError(
                        uri: uri,
                        snapshotPath: snapshotPath,
                        snapshotURLPath: snapshotStore.resolveURL(for: snapshotPath).path,
                        underlyingDescription: "删除错误：\(error.localizedDescription)；重新探测源失败：\(probeError.localizedDescription)；已保留本地撤销快照以防延迟删除生效"
                    )
                case .success(nil):
                    // The server actually deleted the source: keep the snapshot as the redo
                    // snapshot and finish the undo (data always has at least one complete copy).
                    break
                case .success(let current?):
                    // Source still visible (or replaced): the DELETE result is unknown, so it may
                    // still complete later. Keep both the source and the local snapshot.
                    let detail = current.effectiveIdentityStrength == .strong
                        && current.fileIdentity == recordedIdentity
                        && current.size == currentItem.size
                        ? "源对象当前仍存在且与已快照版本一致，但 DELETE 结果未知"
                        : "源对象当前仍存在但身份/大小与已快照版本不一致，且 DELETE 结果未知"
                    throw UndoUnknownDeleteOutcomeError(
                        uri: uri,
                        snapshotPath: snapshotPath,
                        snapshotURLPath: snapshotStore.resolveURL(for: snapshotPath).path,
                        underlyingDescription: "删除错误：\(error.localizedDescription)；\(detail)；已保留本地撤销快照以防延迟删除生效"
                    )
                }
            }
        }
        transaction.operation = .createFileSnapshotTracked(
            uri: uri,
            snapshotPath: snapshotPath,
            identity: recordedIdentity
        )
        transaction.createFileIdentityStrength = recordedStrength
    }

    private static func unverifiableIdentityReason(strength: FileIdentityStrength) -> String {
        switch strength {
        case .strong:
            return "创建时记录的文件身份为空，无法验证当前文件是否仍是新建时的文件"
        case .weak:
            return "创建时只能读取到弱身份（仅依据大小、修改时间等元数据），无法区分原位编辑与外部替换"
        case .unknown:
            return "创建时未能读取文件身份信息，无法验证当前文件是否仍是新建时的文件"
        }
    }

    /// Restores a captured snapshot to `uri` for redo. The target must be free; the snapshot is
    /// kept if the restore fails and discarded only after a verified restore.
    private func restoreSnapshotForRedo(uri: FileURI, snapshotPath: String) async throws {
        guard snapshotStore.snapshotExists(at: snapshotPath) else {
            throw TransferError.undoConflict("撤销快照文件已丢失，无法重做：\(uri.displayPath)")
        }
        if try await router.probeItem(at: uri) != nil {
            throw TransferError.destinationAlreadyExists(uri)
        }
        if uri.isLocal {
            try await snapshotStore.restoreLocalSnapshot(snapshotPath: snapshotPath, to: uri)
        } else {
            try await snapshotStore.restoreRemoteSnapshot(snapshotPath: snapshotPath, to: uri, router: router)
        }
    }

    // MARK: - Removed Empty Directory Restoration (R2-18)

    /// True when `candidate` is `folder` itself or a descendant path of it on the same connection.
    private static func isSameOrDescendant(candidate: FileURI, ofFolder folder: FileURI) -> Bool {
        if candidate.isLocal && folder.isLocal {
            let folderPath = folder.path.hasSuffix("/") && folder.path.count > 1 ? String(folder.path.dropLast()) : folder.path
            let candidatePath = candidate.path
            if folderPath == "/" { return true }
            return candidatePath == folderPath || candidatePath.hasPrefix(folderPath + "/")
        }
        guard candidate.scheme == folder.scheme else { return false }
        let candidateHost = (candidate.host ?? "").lowercased()
        let folderHost = (folder.host ?? "").lowercased()
        guard candidateHost == folderHost else { return false }
        func normalized(_ path: String) -> String {
            var p = path.hasPrefix("/") ? path : "/\(path)"
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return p
        }
        let folderPath = normalized(folder.path)
        let candidatePath = normalized(candidate.path)
        if folderPath == "/" { return true }
        return candidatePath == folderPath || candidatePath.hasPrefix(folderPath + "/")
    }

    /// Deduplicated, parent-first ordering (used to recreate removed empty directories).
    private static func directoriesParentFirst(_ directories: [FileURI]) -> [FileURI] {
        var seen: Set<FileURI> = []
        let unique = directories.filter { seen.insert($0).inserted }
        return unique.sorted { lhs, rhs in
            let lhsDepth = lhs.path.split(separator: "/").count
            let rhsDepth = rhs.path.split(separator: "/").count
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            return lhs.path < rhs.path
        }
    }

    /// Deduplicated, deepest-first ordering (used to remove recreated empty directories on redo).
    private static func directoriesDeepestFirst(_ directories: [FileURI]) -> [FileURI] {
        var seen: Set<FileURI> = []
        let unique = directories.filter { seen.insert($0).inserted }
        return unique.sorted { lhs, rhs in
            let lhsDepth = lhs.path.split(separator: "/").count
            let rhsDepth = rhs.path.split(separator: "/").count
            if lhsDepth != rhsDepth { return lhsDepth > rhsDepth }
            return lhs.path < rhs.path
        }
    }

    private static func removedEmptyDirectoryConflictMessage(for uri: FileURI) -> String {
        "无法还原空文件夹「\(uri.displayPath)」：原路径已被文件占用"
    }

    /// Undo pre-flight: every removed empty directory must be absent or still a directory.
    ///
    /// - Returns: the deduplicated removed directories that are absent right now, in parent-first
    ///   order. These are the directories this undo will recreate (explicitly or as a parent of
    ///   restored files) and must remove again if a later step fails (R3-14).
    private func validateRemovedDirectoriesForUndo(_ directories: [FileURI]) async throws -> [FileURI] {
        var absent: [FileURI] = []
        for directory in Self.directoriesParentFirst(directories) {
            if let item = try await router.probeItem(at: directory) {
                guard item.isPhysicalDirectory else {
                    throw TransferError.undoConflict(Self.removedEmptyDirectoryConflictMessage(for: directory))
                }
            } else {
                absent.append(directory)
            }
        }
        return absent
    }

    /// Redo pre-flight: a removed empty directory path now occupied by a non-directory is a
    /// conflict; an existing directory (possibly holding new files) is fine and will be kept.
    private func validateRemovedDirectoriesForRedo(_ directories: [FileURI]) async throws {
        for directory in Self.directoriesParentFirst(directories) {
            if let item = try await router.probeItem(at: directory) {
                guard item.isPhysicalDirectory else {
                    throw TransferError.undoConflict(
                        "无法重做移动操作：空文件夹原路径已被文件占用「\(directory.displayPath)」"
                    )
                }
            }
        }
    }

    /// Recreates every removed empty directory (parent-first). Directories that already exist —
    /// for example because restoring moved files recreated them as parents — are left untouched
    /// and are NOT recorded in `createdDirs` (they were not created by this undo).
    private func recreateRemovedEmptyDirectories(
        _ directories: [FileURI],
        createdDirs: inout [FileURI]
    ) async throws {
        for directory in Self.directoriesParentFirst(directories) {
            if let item = try await router.probeItem(at: directory) {
                guard item.isPhysicalDirectory else {
                    throw TransferError.undoConflict(Self.removedEmptyDirectoryConflictMessage(for: directory))
                }
                continue
            }
            do {
                try await router.createDirectory(at: directory)
                createdDirs.append(directory)
            } catch {
                // A racing creation is fine when it produced a directory; otherwise surface it.
                if let item = try? await router.probeItem(at: directory) {
                    if item.isPhysicalDirectory { continue }
                    throw TransferError.undoConflict(Self.removedEmptyDirectoryConflictMessage(for: directory))
                }
                throw error
            }
        }
    }

    /// Removes recreated empty directories again on redo (deepest-first). New content is never
    /// deleted: a non-empty directory (or a path now occupied by a file) is kept silently. A
    /// directory confirmed empty that still fails `rmdir` for another reason rethrows.
    ///
    /// `removedDirsDone` records the directories this redo actually removed so a later failure can
    /// recreate exactly those during compensation (R3-14).
    private func removeRemovedEmptyDirectories(
        _ directories: [FileURI],
        removedDirsDone: inout [FileURI]
    ) async throws {
        for directory in Self.directoriesDeepestFirst(directories) {
            do {
                try await router.removeEmptyDirectory(at: directory)
                removedDirsDone.append(directory)
            } catch let error as VFSError {
                if case .notFound = error { continue }
                try await handleRemoveEmptyDirectoryFailure(directory: directory, error: error)
            } catch {
                try await handleRemoveEmptyDirectoryFailure(directory: directory, error: error)
            }
        }
    }

    private func handleRemoveEmptyDirectoryFailure(directory: FileURI, error: Error) async throws {
        let item: FileItem?
        do {
            item = try await router.probeItem(at: directory)
        } catch let probeError as VFSError {
            if case .notFound = probeError { return }
            throw error
        } catch {
            throw error
        }
        // Already gone: nothing left to keep or report.
        guard let item else { return }
        // A path now occupied by a non-directory is new content: keep it, never delete it.
        guard item.isPhysicalDirectory else { return }
        // A non-empty directory holds new content: keep it silently.
        do {
            let children = try await router.listAllItems(at: directory, options: ListOptions(includeHidden: true))
            if !children.isEmpty { return }
        } catch let listError as VFSError {
            if case .notFound = listError { return }
            throw error
        } catch {
            throw error
        }
        // The directory still exists and is confirmed empty yet could not be removed: surface it.
        throw error
    }

    // MARK: - Move Undo/Redo Compensation (R3-14)

    /// Compensates a failed `.move` undo: moves already-restored files back to their destinations
    /// and removes the removed directories this undo recreated (explicitly or as parents), so the
    /// disk returns to the pre-undo state.
    ///
    /// - Returns: `nil` when compensation fully succeeded (caller rethrows the original error and
    ///   `undo()` restores the full transaction); otherwise an `UndoCompensationError` carrying
    ///   live probes of the work that still remains.
    private func compensateFailedMoveUndo(
        movedBackPairs: [RenamePair],
        createdDirectories: [FileURI],
        absentDirectoriesBeforeUndo: [FileURI],
        originalPairs: [RenamePair],
        removedDirectories: [FileURI],
        originalError: Error
    ) async -> UndoCompensationError? {
        var failures: [String] = []
        if !movedBackPairs.isEmpty {
            do {
                try await AtomicBatchMover.execute(pairs: movedBackPairs.map(\.reversed), router: router)
            } catch {
                failures.append("恢复已移回的文件失败：\(error.localizedDescription)")
            }
        }
        // Any removed directory absent before this undo and present now was created by it (either
        // explicitly or as a parent of the moved-back files), so it must be removed again.
        var candidates: [FileURI] = []
        var seen: Set<FileURI> = []
        for directory in createdDirectories + absentDirectoriesBeforeUndo {
            guard seen.insert(directory).inserted else { continue }
            candidates.append(directory)
        }
        for directory in Self.directoriesDeepestFirst(candidates) {
            let item: FileItem?
            do {
                item = try await router.probeItem(at: directory)
            } catch {
                failures.append("检查本次撤销新建的空文件夹「\(directory.displayPath)」失败：\(error.localizedDescription)")
                continue
            }
            // Still absent: it was never created, so there is nothing to remove.
            guard let item else { continue }
            guard item.isPhysicalDirectory else {
                failures.append("无法还原空文件夹状态（原路径已被文件占用）「\(directory.displayPath)」")
                continue
            }
            do {
                try await router.removeEmptyDirectory(at: directory)
            } catch let error as VFSError {
                if case .notFound = error { continue }
                failures.append("移除本次撤销新建的空文件夹「\(directory.displayPath)」失败：\(error.localizedDescription)")
            } catch {
                failures.append("移除本次撤销新建的空文件夹「\(directory.displayPath)」失败：\(error.localizedDescription)")
            }
        }
        guard !failures.isEmpty else { return nil }
        let remaining = await remainingTransactionForUndo(pairs: originalPairs, removedDirectories: removedDirectories)
        return UndoCompensationError(
            underlyingDescription: originalError.localizedDescription,
            compensationFailures: failures,
            remainingTransaction: remaining
        )
    }

    /// Compensates a failed `.move` redo: recreates the empty directories this redo removed
    /// (parent-first), then moves the pairs back to their post-undo locations.
    private func compensateFailedMoveRedo(
        movedPairs: [RenamePair],
        removedDirectoriesDone: [FileURI],
        removedDirectories: [FileURI],
        originalError: Error
    ) async -> UndoCompensationError? {
        var failures: [String] = []
        for directory in Self.directoriesParentFirst(removedDirectoriesDone) {
            do {
                if let item = try await router.probeItem(at: directory) {
                    if item.isPhysicalDirectory { continue }
                    failures.append("重建空文件夹失败（原路径已被文件占用）「\(directory.displayPath)」")
                    continue
                }
                try await router.createDirectory(at: directory)
            } catch {
                if let item = try? await router.probeItem(at: directory), item.isPhysicalDirectory { continue }
                failures.append("重建空文件夹「\(directory.displayPath)」失败：\(error.localizedDescription)")
            }
        }
        if !movedPairs.isEmpty {
            do {
                try await AtomicBatchMover.execute(pairs: movedPairs.map(\.reversed), router: router)
            } catch {
                failures.append("恢复已移走的文件失败：\(error.localizedDescription)")
            }
        }
        guard !failures.isEmpty else { return nil }
        let remaining = await remainingTransactionForRedo(pairs: movedPairs, removedDirectories: removedDirectories)
        return UndoCompensationError(
            underlyingDescription: originalError.localizedDescription,
            compensationFailures: failures,
            remainingTransaction: remaining
        )
    }

    /// Builds the undo work that still remains according to live probes: pairs whose destination
    /// (`pair.to`) still exists, plus removed directories that are still absent (or unprobeable).
    private func remainingTransactionForUndo(
        pairs: [RenamePair],
        removedDirectories: [FileURI]
    ) async -> UndoTransaction? {
        var remainingPairs: [RenamePair] = []
        for pair in pairs {
            let stillAtDestination: Bool
            do {
                stillAtDestination = try await router.probeItem(at: pair.to) != nil
            } catch {
                // Unknown probe: keep the pair so undo work is never silently dropped.
                stillAtDestination = true
            }
            if stillAtDestination { remainingPairs.append(pair) }
        }
        var remainingDirectories: [FileURI] = []
        for directory in Self.directoriesParentFirst(removedDirectories) {
            let item = try? await router.probeItem(at: directory)
            if item == nil { remainingDirectories.append(directory) }
        }
        guard !remainingPairs.isEmpty || !remainingDirectories.isEmpty else { return nil }
        return UndoTransaction.move(pairs: remainingPairs, removedEmptyDirectories: remainingDirectories)
    }

    /// Builds the redo work that still remains according to live probes: pairs still at their
    /// source (`pair.from` exists && `pair.to` absent), plus listed removed directories that still
    /// exist and are confirmed empty.
    private func remainingTransactionForRedo(
        pairs: [RenamePair],
        removedDirectories: [FileURI]
    ) async -> UndoTransaction? {
        var remainingPairs: [RenamePair] = []
        for pair in pairs {
            let sourceExists: Bool
            let destinationExists: Bool
            do {
                sourceExists = try await router.probeItem(at: pair.from) != nil
                destinationExists = try await router.probeItem(at: pair.to) != nil
            } catch {
                remainingPairs.append(pair)
                continue
            }
            if sourceExists && !destinationExists { remainingPairs.append(pair) }
        }
        // Directories that will become removable once the remaining pairs move out of them must
        // stay in the remaining transaction, otherwise a retry would leave an empty parent folder
        // behind (e.g. the source root that currently holds the restored file). Walk deepest-first
        // so a parent can rely on child directories marked removable.
        let remainingSourceURIs = remainingPairs.map(\.from)
        let removedSet = Set(removedDirectories)
        var removable: Set<FileURI> = []
        for directory in Self.directoriesDeepestFirst(removedDirectories) {
            guard let item = try? await router.probeItem(at: directory), item.isPhysicalDirectory else { continue }
            let children: [FileItem]
            do {
                children = try await router.listAllItems(at: directory, options: ListOptions(includeHidden: true))
            } catch {
                // Cannot enumerate: keep it conservatively only when it is a listed removed dir whose
                // content is entirely covered by remaining pair sources.
                continue
            }
            let childrenWillBeGone = children.allSatisfy { child in
                if child.isPhysicalDirectory, removedSet.contains(child.uri), removable.contains(child.uri) {
                    return true
                }
                // The child is (or contains) a source that the remaining redo will move away.
                return remainingSourceURIs.contains { source in
                    source == child.uri || Self.isSameOrDescendant(candidate: source, ofFolder: child.uri)
                }
            }
            if childrenWillBeGone { removable.insert(directory) }
        }
        let remainingDirectories = Self.directoriesParentFirst(removedDirectories).filter { removable.contains($0) }
        guard !remainingPairs.isEmpty || !remainingDirectories.isEmpty else { return nil }
        return UndoTransaction.move(pairs: remainingPairs, removedEmptyDirectories: remainingDirectories)
    }

    /// Whether the item currently at a created-file path is still a regular file that can be
    /// snapshotted and removed. Directories, symlinks, volumes and unknown kinds are refused so
    /// undo can never delete something that replaced the created file with a different kind.
    private static func isRestorableCreatedFile(_ item: FileItem) -> Bool {
        guard !item.isPhysicalDirectory, !item.isSymbolicLink else { return false }
        switch item.kind {
        case .regularFile, .archive, .alias:
            return true
        case .folder, .application, .package, .volume, .symlink, .unknown:
            return false
        }
    }

    /// Detects macOS Foundation / POSIX errors indicating the target volume has no Trash
    /// (e.g. `NSFeatureUnsupportedError` 3328 on WebDAV / 115Mac / FUSE / SMB mounts).
    public nonisolated static func isTrashUnsupportedError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFeatureUnsupportedError {
            return true
        }
        if nsErr.domain == NSPOSIXErrorDomain && [Int(ENOTSUP), Int(EOPNOTSUPP), Int(EXDEV)].contains(nsErr.code) {
            return true
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? Error,
           isTrashUnsupportedError(underlying) {
            return true
        }
        let desc = nsErr.localizedDescription.lowercased()
        if desc.contains("没有废纸篓")
            || desc.contains("doesn't have a trash")
            || desc.contains("doesn’t have a trash")
            || (desc.contains("trash") && (desc.contains("doesn't have one") || desc.contains("doesn’t have one") || desc.contains("not supported"))) {
            return true
        }
        return false
    }

    private static func trashLocalItem(at url: URL) throws -> URL? {
        var resultingNSURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingNSURL)
        return resultingNSURL as URL?
    }
}

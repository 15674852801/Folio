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
    case createFolder(uri: FileURI)
    case moveToTrash(records: [TrashRecord])
}

/// A single entry on the Cmd+Z / Cmd+Shift+Z undo/redo stack.
public struct UndoTransaction: Identifiable, Sendable, Hashable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let title: String
    public var operation: UndoOperation

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        title: String,
        operation: UndoOperation
    ) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
        self.operation = operation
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

    public static func move(pairs: [RenamePair]) -> UndoTransaction {
        let title = pairs.count == 1
            ? "移动「\(pairs[0].from.lastPathComponent)」"
            : "移动 \(pairs.count) 项"
        return UndoTransaction(title: title, operation: .move(pairs: pairs))
    }

    public static func createFile(uri: FileURI, contents: Data = Data()) -> UndoTransaction {
        UndoTransaction(
            title: "新建文件「\(uri.lastPathComponent)」",
            operation: .createFile(uri: uri, contents: contents)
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
            self.nameKey = uri.isLocal ? uri.lastPathComponent.lowercased() : uri.lastPathComponent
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
        let sourceKeys = Set(effective.map { ComparisonKey(uri: $0.from) })
        for pair in effective {
            guard await router.exists(at: pair.from) else {
                throw TransferError.sourceNotFound(pair.from)
            }
            let destKey = ComparisonKey(uri: pair.to)
            if !sourceKeys.contains(destKey) {
                if await router.exists(at: pair.to) {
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
                try await router.move(from: pair.from, to: pair.to)
                return
            }
        }

        // 3. Phase 1: Stage every source to a unique sibling temporary URI.
        var staged: [(pair: RenamePair, tempURI: FileURI)] = []
        staged.reserveCapacity(effective.count)
        let batchToken = UUID().uuidString.prefix(8)

        do {
            for (index, pair) in effective.enumerated() {
                try Task.checkCancellation()
                let parent = pair.from.deletingLastPathComponent
                let tempName = ".folio-stage-\(batchToken)-\(index)-\(UUID().uuidString.prefix(6))"
                let tempURI = parent.appendingPathComponent(tempName)
                try await router.move(from: pair.from, to: tempURI)
                staged.append((pair, tempURI))
            }
        } catch {
            // Roll back any already-staged items in reverse order.
            for entry in staged.reversed() {
                try? await router.move(from: entry.tempURI, to: entry.pair.from)
            }
            throw error
        }

        // 4. Phase 2: Move each staged temporary URI into its final destination.
        var finalized: [(pair: RenamePair, tempURI: FileURI)] = []
        finalized.reserveCapacity(staged.count)

        do {
            for entry in staged {
                try Task.checkCancellation()
                try await ensureParentDirectoryExists(for: entry.pair.to, router: router)
                try await router.move(from: entry.tempURI, to: entry.pair.to)
                finalized.append(entry)
            }
        } catch {
            // Roll back finalized items back to their temp URIs, then restore every staged item to original source.
            for done in finalized.reversed() {
                try? await router.move(from: done.pair.to, to: done.tempURI)
            }
            for entry in staged.reversed() {
                try? await router.move(from: entry.tempURI, to: entry.pair.from)
            }
            throw error
        }
    }

    private static func ensureParentDirectoryExists(for uri: FileURI, router: VFSRouter) async throws {
        let parent = uri.deletingLastPathComponent
        if !(await router.exists(at: parent)) {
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

    public init(router: VFSRouter = .shared, maxHistoryCount: Int = 100) {
        self.router = router
        self.maxHistoryCount = max(1, maxHistoryCount)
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
        undoStack.append(transaction)
        if undoStack.count > maxHistoryCount {
            undoStack.removeFirst(undoStack.count - maxHistoryCount)
        }
        redoStack.removeAll()
        lastError = nil
    }

    public func clearHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
        lastError = nil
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
        try await AtomicBatchMover.execute(pairs: effective, router: router)
        record(.move(pairs: effective))
    }

    public func performCreateFile(at uri: FileURI, contents: Data = Data()) async throws {
        if await router.exists(at: uri) {
            throw TransferError.destinationAlreadyExists(uri)
        }
        try await router.createFile(at: uri, contents: contents)
        record(.createFile(uri: uri, contents: contents))
    }

    public func performCreateDirectory(at uri: FileURI) async throws {
        if await router.exists(at: uri) {
            throw TransferError.destinationAlreadyExists(uri)
        }
        try await router.createDirectory(at: uri)
        record(.createFolder(uri: uri))
    }

    /// Moves local items to macOS Trash while capturing exact recovery URLs for Cmd+Z restore.
    /// - On File Provider cloud drives where macOS moves an item to cloud trash without returning a
    ///   local `~/.Trash` recovery path, succeeds cleanly without recording a local undo entry.
    /// - On mounted volumes that have no Trash (e.g. WebDAV, 115Mac, macFUSE, rclone), throws
    ///   `TransferError.trashNotSupportedOnVolume` so callers can prompt for immediate deletion.
    /// - Non-local VFS items fall back to `router.trash(itemAt:)`.
    @discardableResult
    public func performTrash(uris: [FileURI]) async throws -> [TrashRecord] {
        guard !uris.isEmpty else { return [] }
        var records: [TrashRecord] = []
        records.reserveCapacity(uris.count)

        for (index, uri) in uris.enumerated() {
            if let localURL = uri.localFileURL {
                guard FileManager.default.fileExists(atPath: localURL.path) else {
                    throw TransferError.sourceNotFound(uri)
                }
                do {
                    if let trashedURL = try Self.trashLocalItem(at: localURL) {
                        records.append(TrashRecord(originalURI: uri, trashedURI: FileURI.fileURL(trashedURL)))
                    }
                } catch {
                    if Self.isTrashUnsupportedError(error) {
                        if !records.isEmpty {
                            record(.moveToTrash(records: records))
                        }
                        let volumeName = VolumeManager.volumeName(for: uri) ?? "当前挂载卷宗"
                        let remaining = Array(uris[index...])
                        throw TransferError.trashNotSupportedOnVolume(volumeName: volumeName, uris: remaining)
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
            try await AtomicBatchMover.execute(pairs: reversedPairs, router: router)

        case .createFile(let uri, let savedContents):
            guard await router.exists(at: uri) else {
                throw TransferError.undoConflict("找不到要撤销的新建文件：\(uri.displayPath)")
            }
            // Snapshot current bytes (up to 20 MB) before removal so Redo restores any edits.
            var updatedContents = savedContents
            if let localURL = uri.localFileURL,
               let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
               let size = (attrs[.size] as? NSNumber)?.int64Value,
               size <= 20 * 1024 * 1024,
               let currentData = try? Data(contentsOf: localURL) {
                updatedContents = currentData
            }
            try await router.deletePermanently(itemAt: uri)
            transaction.operation = .createFile(uri: uri, contents: updatedContents)

        case .createFolder(let uri):
            guard await router.exists(at: uri) else {
                throw TransferError.undoConflict("找不到要撤销的新建文件夹：\(uri.displayPath)")
            }
            let children = try await router.listAllItems(at: uri, options: ListOptions(includeHidden: true))
            guard children.isEmpty else {
                throw TransferError.undoConflict("文件夹「\(uri.lastPathComponent)」非空，无法安全撤销新建")
            }
            try await router.deletePermanently(itemAt: uri)

        case .moveToTrash(let records):
            for record in records.reversed() {
                guard await router.exists(at: record.trashedURI) else {
                    throw TransferError.undoConflict("废纸篓中已找不到「\(record.originalURI.lastPathComponent)」，可能已被清倒")
                }
                if await router.exists(at: record.originalURI) {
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
            try await AtomicBatchMover.execute(pairs: pairs, router: router)

        case .createFile(let uri, let contents):
            if await router.exists(at: uri) {
                throw TransferError.destinationAlreadyExists(uri)
            }
            try await router.createFile(at: uri, contents: contents)

        case .createFolder(let uri):
            if await router.exists(at: uri) {
                throw TransferError.destinationAlreadyExists(uri)
            }
            try await router.createDirectory(at: uri)

        case .moveToTrash(let records):
            var updatedRecords: [TrashRecord] = []
            updatedRecords.reserveCapacity(records.count)
            for record in records {
                guard let localURL = record.originalURI.localFileURL else {
                    try await router.trash(itemAt: record.originalURI)
                    continue
                }
                guard FileManager.default.fileExists(atPath: localURL.path) else {
                    throw TransferError.sourceNotFound(record.originalURI)
                }
                if let newTrashedURL = try Self.trashLocalItem(at: localURL) {
                    updatedRecords.append(TrashRecord(originalURI: record.originalURI, trashedURI: FileURI.fileURL(newTrashedURL)))
                }
            }
            transaction.operation = .moveToTrash(records: updatedRecords)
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

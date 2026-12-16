import FolioCore
import Foundation

/// Result of a user-initiated "move to Trash" request.
public enum TrashOutcome: Sendable, Equatable {
    /// Nothing was requested.
    case empty
    /// The user declined the permanent-delete confirmation; no database/file operation ran.
    case cancelled
    /// `records` were moved to the macOS Trash (reversible with ⌘Z); `permanentlyDeletedCount`
    /// unsupported items were deleted permanently after explicit confirmation.
    case completed(records: [TrashRecord], permanentlyDeletedCount: Int)

    public var trashedCount: Int {
        switch self {
        case .completed(let records, _): return records.count
        default: return 0
        }
    }
    public var permanentlyDeletedCount: Int {
        switch self {
        case .completed(_, let count): return count
        default: return 0
        }
    }
}

/// Central policy for "移至废纸篓" across local volumes and remote VFS providers.
///
/// - Items on filesystems with a Trash capability (local volumes with a real `~/.Trash`) go
///   through `UndoTransactionManager.performTrash` so ⌘Z can restore them.
/// - Items on remote VFS providers (SFTP / WebDAV / S3 / SMB) or mounted volumes without a Trash
///   never silently fall back to permanent deletion: the caller must first present an explicit
///   permanent-delete confirmation. Declining performs zero operations.
@MainActor
public final class TrashCoordinator {
    public let router: VFSRouter
    public let undoManager: UndoTransactionManager

    public init(router: VFSRouter = .shared, undoManager: UndoTransactionManager) {
        self.router = router
        self.undoManager = undoManager
    }

    /// Partitions `uris` by Trash support, asks for confirmation when any item cannot be trashed,
    /// and then executes only what the user confirmed.
    ///
    /// - Parameter confirmPermanentDeletion: presents the permanent-delete confirmation for the
    ///   unsupported items and their storage/volume display name. Returning `false` cancels the
    ///   entire request before any item is modified.
    public func trash(
        uris: [FileURI],
        confirmPermanentDeletion: @Sendable ([FileURI], String) async -> Bool
    ) async throws -> TrashOutcome {
        var seen: Set<FileURI> = []
        let unique = uris.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { return .empty }

        let supported = unique.filter { router.supportsTrash(for: $0) }
        let unsupported = unique.filter { !router.supportsTrash(for: $0) }

        var permanentlyDeleted = 0
        if !unsupported.isEmpty {
            let displayName = Self.volumeDisplayName(for: unsupported[0])
            let confirmed = await confirmPermanentDeletion(unsupported, displayName)
            guard confirmed else { return .cancelled }
            for (index, uri) in unsupported.enumerated() {
                try Task.checkCancellation()
                do {
                    try await router.deletePermanently(itemAt: uri)
                } catch {
                    if index > 0 {
                        // Surface how many were already removed so the caller can report accurately.
                        throw TrashCoordinatorError.partialPermanentDeletion(
                            deletedCount: index,
                            underlying: error.localizedDescription
                        )
                    }
                    throw error
                }
                permanentlyDeleted += 1
            }
        }

        var records: [TrashRecord] = []
        if !supported.isEmpty {
            do {
                records = try await undoManager.performTrash(uris: supported)
            } catch {
                if permanentlyDeleted > 0 {
                    // Unsupported items were already permanently deleted after confirmation; report
                    // that count accurately instead of a generic "move to Trash failed" message.
                    throw TrashCoordinatorError.partialPermanentDeletionAndTrashFailure(
                        deletedCount: permanentlyDeleted,
                        underlying: error.localizedDescription
                    )
                }
                throw error
            }
        }
        return .completed(records: records, permanentlyDeletedCount: permanentlyDeleted)
    }

    /// Human-readable storage name used in the permanent-delete confirmation.
    public static func volumeDisplayName(for uri: FileURI) -> String {
        if let localName = VolumeManager.volumeName(for: uri), !localName.isEmpty {
            return localName
        }
        if let host = uri.host, !host.isEmpty {
            if let bookmark = RemoteBookmarkStore.shared.bookmark(forHost: host), !bookmark.name.isEmpty {
                return bookmark.name
            }
            return host
        }
        return uri.scheme.displayBadge ?? "当前存储位置"
    }
}

public enum TrashCoordinatorError: Error, LocalizedError, Sendable, Equatable {
    case partialPermanentDeletion(deletedCount: Int, underlying: String)
    /// Unsupported items were permanently deleted after confirmation, but moving the remaining
    /// supported items to the Trash then failed.
    case partialPermanentDeletionAndTrashFailure(deletedCount: Int, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .partialPermanentDeletion(let deletedCount, let underlying):
            return "已永久删除 \(deletedCount) 项，但后续删除失败：\(underlying)"
        case .partialPermanentDeletionAndTrashFailure(let deletedCount, let underlying):
            return "已永久删除 \(deletedCount) 项，但后续移至废纸篓失败：\(underlying)"
        }
    }
}

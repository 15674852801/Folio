import FolioCore
import Foundation
import Observation

/// User-selected strategy when a transfer destination already exists.
public enum ConflictResolution: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case skip
    case replace
    case keepBoth
    case mergeFolder

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .skip: return "跳过"
        case .replace: return "替换"
        case .keepBoth: return "保留两者"
        case .mergeFolder: return "合并文件夹"
        }
    }
}

/// Resolution paired with whether it should automatically apply to remaining conflicts in the same job.
public struct ConflictDecision: Sendable, Hashable, Codable {
    public let resolution: ConflictResolution
    public let applyToAll: Bool

    public init(resolution: ConflictResolution, applyToAll: Bool = false) {
        self.resolution = resolution
        self.applyToAll = applyToAll
    }
}

/// Metadata payload surfaced to the UI when a destination conflict suspends a transfer job.
public struct ConflictPrompt: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let jobID: UUID
    public let sourceURI: FileURI
    public let destinationURI: FileURI
    public let sourceItem: FileItem?
    public let destinationItem: FileItem?
    public let isFolderConflict: Bool
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        jobID: UUID,
        sourceURI: FileURI,
        destinationURI: FileURI,
        sourceItem: FileItem? = nil,
        destinationItem: FileItem? = nil,
        isFolderConflict: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.jobID = jobID
        self.sourceURI = sourceURI
        self.destinationURI = destinationURI
        self.sourceItem = sourceItem
        self.destinationItem = destinationItem
        self.isFolderConflict = isFolderConflict
        self.createdAt = createdAt
    }

    public var fileName: String {
        destinationItem?.name ?? destinationURI.lastPathComponent
    }

    public var sourceSize: Int64? {
        sourceItem?.size
    }

    public var destinationSize: Int64? {
        destinationItem?.size
    }

    public var sourceModifiedAt: Date? {
        sourceItem?.modifiedAt
    }

    public var destinationModifiedAt: Date? {
        destinationItem?.modifiedAt
    }

    public var availableResolutions: [ConflictResolution] {
        if isFolderConflict {
            return [.mergeFolder, .replace, .keepBoth, .skip]
        }
        return [.replace, .keepBoth, .skip]
    }
}

/// Async conflict suspension coordinator bridging background `TransferQueueEngine` jobs with SwiftUI conflict modals.
///
/// Supports:
/// - FIFO queuing of multiple concurrent conflicts across jobs
/// - Cancellation-safe continuation resumption (cancelling a transfer job unblocks immediately)
/// - Per-job `applyToAll` policies (separating `.mergeFolder` folder policies from general file/item policies)
/// - Optional programmatic `automaticHandler` for headless execution or custom rules
@MainActor
@Observable
public final class ConflictResolver {
    public static let shared = ConflictResolver()

    public private(set) var activePrompt: ConflictPrompt?
    public private(set) var pendingPrompts: [ConflictPrompt] = []

    /// Optional automated handler (useful for non-interactive operations or unit testing).
    @ObservationIgnored
    public var automaticHandler: (@Sendable (ConflictPrompt) async -> ConflictDecision)?

    @ObservationIgnored
    private var continuations: [UUID: CheckedContinuation<ConflictDecision, Error>] = [:]

    @ObservationIgnored
    private var cancelledIDs: Set<UUID> = []

    @ObservationIgnored
    private var jobGlobalPolicy: [UUID: ConflictResolution] = [:]

    @ObservationIgnored
    private var jobFolderPolicy: [UUID: ConflictResolution] = [:]

    public init(automaticHandler: (@Sendable (ConflictPrompt) async -> ConflictDecision)? = nil) {
        self.automaticHandler = automaticHandler
    }

    public var hasActiveConflict: Bool {
        activePrompt != nil
    }

    public var pendingCount: Int {
        pendingPrompts.count
    }

    // MARK: - Policy Management

    /// Pre-configures a default resolution policy for all conflicts in a given job.
    public func setPolicy(_ resolution: ConflictResolution?, forJob jobID: UUID) {
        guard let resolution else {
            clearPolicy(forJob: jobID)
            return
        }
        if resolution == .mergeFolder {
            jobFolderPolicy[jobID] = .mergeFolder
        } else {
            jobGlobalPolicy[jobID] = resolution
        }
    }

    /// Clears saved `applyToAll` policies after a job completes or is cancelled.
    public func clearPolicy(forJob jobID: UUID) {
        jobGlobalPolicy.removeValue(forKey: jobID)
        jobFolderPolicy.removeValue(forKey: jobID)
    }

    private func cachedPolicy(for prompt: ConflictPrompt) -> ConflictResolution? {
        if prompt.isFolderConflict, let folderPolicy = jobFolderPolicy[prompt.jobID] {
            return folderPolicy
        }
        if let globalPolicy = jobGlobalPolicy[prompt.jobID] {
            return globalPolicy
        }
        return nil
    }

    private func storePolicy(_ resolution: ConflictResolution, for prompt: ConflictPrompt) {
        if resolution == .mergeFolder {
            jobFolderPolicy[prompt.jobID] = .mergeFolder
        } else {
            jobGlobalPolicy[prompt.jobID] = resolution
        }
    }

    // MARK: - Async Resolution API

    /// Suspends the caller until a conflict decision is available (or returns immediately if an `applyToAll` policy applies).
    public func requestResolution(for prompt: ConflictPrompt) async throws -> ConflictDecision {
        try Task.checkCancellation()

        if let existingPolicy = cachedPolicy(for: prompt) {
            return ConflictDecision(resolution: existingPolicy, applyToAll: true)
        }

        if let handler = automaticHandler {
            let decision = await handler(prompt)
            try Task.checkCancellation()
            if decision.applyToAll {
                storePolicy(decision.resolution, for: prompt)
            }
            return decision
        }

        let promptID = prompt.id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ConflictDecision, Error>) in
                if cancelledIDs.remove(promptID) != nil || Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // Re-check policy right before enqueueing in case another conflict for the same job just set applyToAll.
                if let existingPolicy = cachedPolicy(for: prompt) {
                    continuation.resume(returning: ConflictDecision(resolution: existingPolicy, applyToAll: true))
                    return
                }
                pendingPrompts.append(prompt)
                continuations[promptID] = continuation
                activePrompt = pendingPrompts.first
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPrompt(id: promptID)
            }
        }
    }

    /// Resolves the currently presented conflict prompt.
    public func resolveCurrent(with resolution: ConflictResolution, applyToAll: Bool = false) {
        guard let current = activePrompt else { return }
        resolve(promptID: current.id, with: resolution, applyToAll: applyToAll)
    }

    /// Resolves a specific queued conflict prompt by ID and applies `applyToAll` to any matching queued prompts for the same job.
    public func resolve(promptID: UUID, with resolution: ConflictResolution, applyToAll: Bool = false) {
        guard let index = pendingPrompts.firstIndex(where: { $0.id == promptID }) else { return }
        let prompt = pendingPrompts.remove(at: index)
        let decision = ConflictDecision(resolution: resolution, applyToAll: applyToAll)

        if applyToAll {
            storePolicy(resolution, for: prompt)
        }

        if let continuation = continuations.removeValue(forKey: promptID) {
            continuation.resume(returning: decision)
        }

        // Automatically settle any additional queued prompts for the same job that now match the policy.
        if applyToAll {
            var remaining: [ConflictPrompt] = []
            for queued in pendingPrompts {
                if queued.jobID == prompt.jobID, let policy = cachedPolicy(for: queued) {
                    if let cont = continuations.removeValue(forKey: queued.id) {
                        cont.resume(returning: ConflictDecision(resolution: policy, applyToAll: true))
                    }
                } else {
                    remaining.append(queued)
                }
            }
            pendingPrompts = remaining
        }

        activePrompt = pendingPrompts.first
    }

    /// Cancels a single suspended conflict prompt, resuming its waiter with `CancellationError`.
    public func cancelPrompt(id: UUID) {
        if let index = pendingPrompts.firstIndex(where: { $0.id == id }) {
            pendingPrompts.remove(at: index)
            if let continuation = continuations.removeValue(forKey: id) {
                continuation.resume(throwing: CancellationError())
            }
            activePrompt = pendingPrompts.first
        } else {
            // Cancelled before entering continuation body; remember briefly so enqueue catches it immediately.
            if cancelledIDs.count > 256 {
                cancelledIDs.removeAll()
            }
            cancelledIDs.insert(id)
        }
    }

    /// Cancels every suspended conflict prompt belonging to `jobID` and clears its saved policies.
    public func cancelAll(forJob jobID: UUID) {
        clearPolicy(forJob: jobID)
        var remaining: [ConflictPrompt] = []
        for prompt in pendingPrompts {
            if prompt.jobID == jobID {
                if let cont = continuations.removeValue(forKey: prompt.id) {
                    cont.resume(throwing: CancellationError())
                }
            } else {
                remaining.append(prompt)
            }
        }
        pendingPrompts = remaining
        activePrompt = pendingPrompts.first
    }

    // MARK: - Keep-Both Name Generation

    /// Generates a non-colliding sibling URI following macOS Finder conventions (`name 2.ext`, `name 3.ext`, ...).
    public static func uniqueKeepBothURI(
        for uri: FileURI,
        isDirectory: Bool = false,
        isolation: isolated (any Actor)? = #isolation,
        exists: (FileURI) async -> Bool
    ) async -> FileURI {
        let parent = uri.deletingLastPathComponent
        let originalName = uri.lastPathComponent
        let (stem, extSuffix) = splitStemAndExtension(name: originalName, isDirectory: isDirectory)

        for counter in 2...10_000 {
            let candidateName = "\(stem) \(counter)\(extSuffix)"
            let candidateURI = parent.appendingPathComponent(candidateName, isDirectory: isDirectory)
            if !(await exists(candidateURI)) {
                return candidateURI
            }
        }

        let fallback = "\(stem) \(UUID().uuidString.prefix(8))\(extSuffix)"
        return parent.appendingPathComponent(fallback, isDirectory: isDirectory)
    }

    /// Throwing variant of `uniqueKeepBothURI` that uses a three-state existence probe.
    /// A failed probe (timeout, auth error, network failure) aborts the search instead of being
    /// mistaken for "name is free", so a conflicted name can never be silently overwritten.
    public static func uniqueKeepBothURIThrowing(
        for uri: FileURI,
        isDirectory: Bool = false,
        probe: (FileURI) async throws -> Bool
    ) async throws -> FileURI {
        let parent = uri.deletingLastPathComponent
        let originalName = uri.lastPathComponent
        let (stem, extSuffix) = splitStemAndExtension(name: originalName, isDirectory: isDirectory)

        for counter in 2...10_000 {
            let candidateName = "\(stem) \(counter)\(extSuffix)"
            let candidateURI = parent.appendingPathComponent(candidateName, isDirectory: isDirectory)
            let occupied = try await probe(candidateURI)
            if !occupied {
                return candidateURI
            }
        }

        let fallback = "\(stem) \(UUID().uuidString.prefix(8))\(extSuffix)"
        return parent.appendingPathComponent(fallback, isDirectory: isDirectory)
    }

    nonisolated static func splitStemAndExtension(name: String, isDirectory: Bool) -> (stem: String, extWithDot: String) {
        if isDirectory {
            return (name, "")
        }
        // Single-dot hidden files like `.gitignore` or `.env` have no extension.
        if name.hasPrefix(".") && !name.dropFirst().contains(".") {
            return (name, "")
        }
        let lower = name.lowercased()
        for compound in [".tar.gz", ".tar.bz2", ".tar.xz"] where lower.hasSuffix(compound) && name.count > compound.count {
            let splitIndex = name.index(name.endIndex, offsetBy: -compound.count)
            return (String(name[..<splitIndex]), String(name[splitIndex...]))
        }
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else {
            return (name, "")
        }
        let stem = (name as NSString).deletingPathExtension
        return (stem, ".\(ext)")
    }
}

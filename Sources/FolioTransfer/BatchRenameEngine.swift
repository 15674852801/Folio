import FolioCore
import Foundation

// MARK: - Batch Rename Rule Models

/// Controls which portion of each filename is transformed by batch rename rules.
public enum NameTargetScope: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case baseNameOnly
    case fullName
    case extensionOnly

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .baseNameOnly: return "仅文件名（保留扩展名）"
        case .fullName: return "完整名称（含扩展名）"
        case .extensionOnly: return "仅扩展名"
        }
    }
}

/// Text case transformation strategies.
public enum CaseTransform: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case none
    case lowercase
    case uppercase
    case capitalized
    case titleCase
    case camelCase
    case snakeCase
    case kebabCase

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .none: return "保持不变"
        case .lowercase: return "全小写 (lowercase)"
        case .uppercase: return "全大写 (UPPERCASE)"
        case .capitalized: return "首字母大写"
        case .titleCase: return "标题风格 (Title Case)"
        case .camelCase: return "小驼峰 (camelCase)"
        case .snakeCase: return "蛇形命名 (snake_case)"
        case .kebabCase: return "短横线 (kebab-case)"
        }
    }
}

/// Where sequential numbering should be inserted relative to the target name.
public enum SequencePlacement: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case none
    case prefix
    case suffix
    case replaceName

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .none: return "不添加序号"
        case .prefix: return "作为前缀"
        case .suffix: return "作为后缀"
        case .replaceName: return "替换为序号"
        }
    }
}

/// Configuration for sequential numbering (`start`, `step`, `padding`, `separator`).
public struct SequenceOptions: Sendable, Hashable, Codable {
    /// Supported zero-padding range. Values outside this range (for example from persisted or
    /// programmatically built specs) are clamped defensively at format time.
    public static let paddingRange: ClosedRange<Int> = 1...12

    public var placement: SequencePlacement
    public var start: Int
    public var step: Int
    public var padding: Int
    public var separator: String

    public init(
        placement: SequencePlacement = .none,
        start: Int = 1,
        step: Int = 1,
        padding: Int = 3,
        separator: String = "_"
    ) {
        self.placement = placement
        self.start = start
        self.step = step
        self.padding = Self.clampedPadding(padding)
        self.separator = separator
    }

    /// Clamps a padding value into `paddingRange` so formatting can never allocate an unbounded string.
    public static func clampedPadding(_ padding: Int) -> Int {
        max(paddingRange.lowerBound, min(paddingRange.upperBound, padding))
    }

    /// Computes `start + index * step` using checked arithmetic. Returns `nil` instead of trapping
    /// when the product or the sum is not representable as `Int`.
    public func sequenceValue(atIndex index: Int) -> Int? {
        let (product, productOverflow) = step.multipliedReportingOverflow(by: index)
        guard !productOverflow else { return nil }
        let (sum, sumOverflow) = start.addingReportingOverflow(product)
        guard !sumOverflow else { return nil }
        return sum
    }

    /// Formats a concrete sequence value with zero padding while preserving its sign.
    ///
    /// Uses `Int.magnitude` (`UInt`) so even `Int.min` formats as `-9223372036854775808` without
    /// trapping (unlike `abs(Int.min)`).
    public func formattedNumber(forValue value: Int) -> String {
        let digits = String(value.magnitude)
        let width = Self.clampedPadding(padding)
        let padded = digits.count < width
            ? String(repeating: "0", count: width - digits.count) + digits
            : digits
        return value < 0 ? "-\(padded)" : padded
    }

    /// Overflow-safe zero-padded sequence number for the item at `index`.
    ///
    /// Returns `nil` when `start + index * step` overflows `Int`; callers must surface a
    /// validation error instead of renaming with a bogus number.
    public func formattedNumber(atIndex index: Int) -> String? {
        guard let value = sequenceValue(atIndex: index) else { return nil }
        return formattedNumber(forValue: value)
    }
}

/// Which timestamp feeds date tokens (`{YYYY}`, `{MM}`, `{DD}`, `{date}`, `{datetime}`, etc.).
public enum DateTokenSource: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case modifiedDate
    case createdDate
    case currentDate

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .modifiedDate: return "修改日期"
        case .createdDate: return "创建日期"
        case .currentDate: return "当前日期"
        }
    }
}

/// Individual composable transformation rule for `BatchRenameEngine`.
public enum BatchRenameRule: Sendable, Hashable, Codable {
    case findReplace(find: String, replace: String, caseSensitive: Bool = false)
    case regexReplace(pattern: String, template: String, caseSensitive: Bool = false)
    case addPrefix(String)
    case addSuffix(String)
    case caseTransform(CaseTransform)
    case sequentialNumber(SequenceOptions)
    case expandDateTokens(source: DateTokenSource = .modifiedDate, referenceDate: Date? = nil)
    case customTemplate(String)
}

/// Form-friendly configuration struct ideal for binding directly to SwiftUI `BatchRenameSheet`.
///
/// Supported tokens inside `prefix`, `suffix`, `replaceText`, and `customTemplate`:
/// `{YYYY}`, `{YY}`, `{MM}`, `{DD}`, `{HH}`, `{mm}`, `{ss}`, `{date}`, `{datetime}`, `{name}`, `{ext}`, `{parent}`, `{n}`, `{seq}`.
public struct BatchRenameSpec: Sendable, Hashable, Codable {
    public var scope: NameTargetScope
    public var prefix: String
    public var suffix: String
    public var findText: String
    public var replaceText: String
    public var useRegex: Bool
    public var caseSensitive: Bool
    public var caseTransform: CaseTransform
    public var sequence: SequenceOptions
    public var enableDateTokens: Bool
    public var dateTokenSource: DateTokenSource
    public var customTemplate: String
    public var referenceDate: Date?
    public var extraRules: [BatchRenameRule]

    public init(
        scope: NameTargetScope = .baseNameOnly,
        prefix: String = "",
        suffix: String = "",
        findText: String = "",
        replaceText: String = "",
        useRegex: Bool = false,
        caseSensitive: Bool = false,
        caseTransform: CaseTransform = .none,
        sequence: SequenceOptions = SequenceOptions(),
        enableDateTokens: Bool = true,
        dateTokenSource: DateTokenSource = .modifiedDate,
        customTemplate: String = "",
        referenceDate: Date? = nil,
        extraRules: [BatchRenameRule] = []
    ) {
        self.scope = scope
        self.prefix = prefix
        self.suffix = suffix
        self.findText = findText
        self.replaceText = replaceText
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.caseTransform = caseTransform
        self.sequence = sequence
        self.enableDateTokens = enableDateTokens
        self.dateTokenSource = dateTokenSource
        self.customTemplate = customTemplate
        self.referenceDate = referenceDate
        self.extraRules = extraRules
    }

    public func toRules() -> [BatchRenameRule] {
        var rules: [BatchRenameRule] = []

        if !customTemplate.isEmpty {
            rules.append(.customTemplate(customTemplate))
        }

        if !findText.isEmpty {
            if useRegex {
                rules.append(.regexReplace(pattern: findText, template: replaceText, caseSensitive: caseSensitive))
            } else {
                rules.append(.findReplace(find: findText, replace: replaceText, caseSensitive: caseSensitive))
            }
        }

        if caseTransform != .none {
            rules.append(.caseTransform(caseTransform))
        }

        if !prefix.isEmpty {
            rules.append(.addPrefix(prefix))
        }

        if !suffix.isEmpty {
            rules.append(.addSuffix(suffix))
        }

        if sequence.placement != .none {
            rules.append(.sequentialNumber(sequence))
        }

        if enableDateTokens {
            rules.append(.expandDateTokens(source: dateTokenSource, referenceDate: referenceDate))
        }

        rules.append(contentsOf: extraRules)
        return rules
    }
}

// MARK: - Preview & Collision Models

public enum RenameItemStatus: Sendable, Hashable {
    case unchanged
    case ready
    case invalidName(String)
    case duplicateTarget(conflictingWith: String)
    case existsOnDisk
    case regexError(String)
    /// The sequential-number expression `start + index * step` overflowed `Int`, so this row has
    /// no safe target name. The associated value explains which row/parameters overflowed.
    case sequenceOverflow(String)

    public var isError: Bool {
        switch self {
        case .unchanged, .ready:
            return false
        case .invalidName, .duplicateTarget, .existsOnDisk, .regexError, .sequenceOverflow:
            return true
        }
    }

    public var localizedMessage: String? {
        switch self {
        case .unchanged:
            return "无变化"
        case .ready:
            return nil
        case .invalidName(let reason):
            return "文件名无效：\(reason)"
        case .duplicateTarget(let other):
            return "与「\(other)」重名冲突"
        case .existsOnDisk:
            return "目标位置已存在同名文件"
        case .regexError(let msg):
            return "正则错误：\(msg)"
        case .sequenceOverflow(let reason):
            return "序号溢出：\(reason)"
        }
    }
}

public struct BatchRenamePreviewItem: Identifiable, Sendable, Hashable {
    public var id: FileURI { originalItem.uri }
    public let originalItem: FileItem
    public let originalName: String
    public let proposedName: String
    public let proposedURI: FileURI
    public let status: RenameItemStatus

    public var originalURI: FileURI { originalItem.uri }
    public var isChanged: Bool { originalName != proposedName }

    public init(
        originalItem: FileItem,
        originalName: String,
        proposedName: String,
        proposedURI: FileURI,
        status: RenameItemStatus
    ) {
        self.originalItem = originalItem
        self.originalName = originalName
        self.proposedName = proposedName
        self.proposedURI = proposedURI
        self.status = status
    }
}

public struct BatchRenamePlan: Sendable, Hashable {
    public let items: [BatchRenamePreviewItem]
    public let regexValidationError: String?

    public init(items: [BatchRenamePreviewItem], regexValidationError: String? = nil) {
        self.items = items
        self.regexValidationError = regexValidationError
    }

    public var changedCount: Int {
        items.filter { $0.isChanged && !$0.status.isError }.count
    }

    public var conflictCount: Int {
        items.filter {
            switch $0.status {
            case .duplicateTarget, .existsOnDisk: return true
            case .unchanged, .ready, .invalidName, .regexError, .sequenceOverflow: return false
            }
        }.count
    }

    public var errorCount: Int {
        items.filter { $0.status.isError }.count
    }

    public var hasConflicts: Bool {
        conflictCount > 0
    }

    public var canExecute: Bool {
        regexValidationError == nil && errorCount == 0 && changedCount > 0
    }

    /// First row-level sequence-overflow explanation, if any. Used by the sheet to surface a
    /// plan-level message and by `execute` to refuse stale overflow plans.
    public var sequenceOverflowMessage: String? {
        for item in items {
            if case .sequenceOverflow(let message) = item.status {
                return message
            }
        }
        return nil
    }

    public var renamePairs: [RenamePair] {
        items.compactMap { entry in
            switch entry.status {
            case .ready:
                guard entry.isChanged else { return nil }
                return RenamePair(from: entry.originalURI, to: entry.proposedURI)
            case .unchanged, .invalidName, .duplicateTarget, .existsOnDisk, .regexError, .sequenceOverflow:
                return nil
            }
        }
    }
}

/// Errors raised by batch rename planning/execution that are not plain transfer failures.
public enum BatchRenameError: Error, LocalizedError, Sendable, Equatable {
    /// A row's sequence number (`start + index * step`) cannot be represented as `Int`.
    case sequenceOverflow(String)

    public var errorDescription: String? {
        switch self {
        case .sequenceOverflow(let message):
            return "批量重命名序号溢出：\(message)"
        }
    }
}

// MARK: - Batch Rename Engine

/// Pure functional preview + atomic executable batch rename engine with collision detection and Undo integration.
public enum BatchRenameEngine {
    private struct SiblingKey: Hashable {
        let parent: FileURI
        let normalizedName: String
        /// S3 object-vs-prefix category (R3-10).
        ///
        /// S3 has no real directories: an object key `foo` and a folder prefix `foo/` are distinct
        /// siblings even though both display the name `foo`. Every other provider keeps the
        /// historical name-only identity (always `false` here), so a file and a folder with the same
        /// name still collide locally, on SMB/SFTP/WebDAV and in archives.
        let isS3DirectoryPrefix: Bool

        init(parent: FileURI, normalizedName: String, isS3DirectoryPrefix: Bool = false) {
            self.parent = parent
            self.normalizedName = normalizedName
            self.isS3DirectoryPrefix = isS3DirectoryPrefix
        }
    }

    /// Category bit for `SiblingKey`: true only for an S3 folder prefix.
    ///
    /// The trailing `/` of the (original or proposed) URI is the canonical S3 identity marker.
    /// `fallbackIsDirectory` covers hand-built/cached S3 folder items whose URI lacks the trailing
    /// slash; it is ignored for every non-S3 scheme so local/other collision behavior is unchanged.
    private static func s3DirectoryPrefixCategory(for uri: FileURI, fallbackIsDirectory: Bool = false) -> Bool {
        guard uri.scheme == .s3, uri.path != "/" else { return false }
        return uri.isS3DirectoryPrefix || fallbackIsDirectory
    }

    // MARK: - Pure Functional Preview

    /// Computes a live before->after rename preview synchronously with full collision & validity analysis.
    public static func preview(
        items: [FileItem],
        spec: BatchRenameSpec,
        existingSiblingNames: Set<String> = [],
        caseInsensitiveComparison: Bool = true,
        timeZone: TimeZone = .current
    ) -> BatchRenamePlan {
        preview(
            items: items,
            rules: spec.toRules(),
            scope: spec.scope,
            sequenceDefaults: spec.sequence,
            dateSource: spec.dateTokenSource,
            referenceDate: spec.referenceDate,
            existingSiblingNames: existingSiblingNames,
            caseInsensitiveComparison: caseInsensitiveComparison,
            timeZone: timeZone
        )
    }

    /// Computes a live rename preview from an explicit ordered pipeline of `BatchRenameRule`s.
    public static func preview(
        items: [FileItem],
        rules: [BatchRenameRule],
        scope: NameTargetScope = .baseNameOnly,
        sequenceDefaults: SequenceOptions = SequenceOptions(placement: .none, start: 1, step: 1, padding: 3),
        dateSource: DateTokenSource = .modifiedDate,
        referenceDate: Date? = nil,
        existingSiblingNames: Set<String> = [],
        caseInsensitiveComparison: Bool = true,
        timeZone: TimeZone = .current
    ) -> BatchRenamePlan {
        // Pre-compile regex rules once to validate syntax upfront.
        var compiledRegexes: [Int: NSRegularExpression] = [:]
        for (ruleIdx, rule) in rules.enumerated() {
            if case .regexReplace(let pattern, _, let caseSensitive) = rule, !pattern.isEmpty {
                let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
                do {
                    compiledRegexes[ruleIdx] = try NSRegularExpression(pattern: pattern, options: options)
                } catch {
                    let message = error.localizedDescription
                    let failedItems = items.map { item in
                        BatchRenamePreviewItem(
                            originalItem: item,
                            originalName: item.name,
                            proposedName: item.name,
                            proposedURI: item.uri,
                            status: .regexError(message)
                        )
                    }
                    return BatchRenamePlan(items: failedItems, regexValidationError: message)
                }
            }
        }

        // First pass: transform every filename independently.
        var drafts: [(item: FileItem, proposedName: String, proposedURI: FileURI, initialError: RenameItemStatus?)] = []
        drafts.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            let applied = applyRules(
                rules,
                compiledRegexes: compiledRegexes,
                to: item,
                index: index,
                scope: scope,
                sequenceDefaults: sequenceDefaults,
                defaultDateSource: dateSource,
                defaultReferenceDate: referenceDate,
                timeZone: timeZone
            )

            let proposedName = applied.name
            let validationError: RenameItemStatus?
            if let sequenceOverflow = applied.sequenceOverflow {
                validationError = .sequenceOverflow(sequenceOverflow)
            } else {
                validationError = validateFilename(proposedName)
            }
            let parent = item.uri.deletingLastPathComponent
            // R3-10: keep the S3 folder-prefix trailing slash on the proposed URI so renaming a
            // folder `foo/` -> `bar/` never degrades into a same-named object key `bar`. For every
            // other scheme `appendingPathComponent` ignores `isDirectory` (or treats directories as
            // plain paths), so behavior is unchanged.
            let proposedIsDirectory = item.isDirectory || item.uri.isS3DirectoryPrefix
            let proposedURI = validationError == nil
                ? parent.appendingPathComponent(proposedName, isDirectory: proposedIsDirectory)
                : item.uri

            drafts.append((item, proposedName, proposedURI, validationError))
        }

        // Second pass: detect intra-batch collisions and external sibling collisions.
        func normalize(_ name: String) -> String {
            caseInsensitiveComparison ? name.lowercased() : name
        }

        // Count target buckets per parent directory. The S3 object/prefix category is part of the
        // key so `foo` (object) and `foo/` (prefix) can be renamed to `bar` and `bar/` in the same
        // batch without being reported as duplicates (R3-10).
        var targetBuckets: [SiblingKey: [Int]] = [:]
        for (idx, draft) in drafts.enumerated() where draft.initialError == nil {
            let key = SiblingKey(
                parent: draft.item.uri.deletingLastPathComponent,
                normalizedName: normalize(draft.proposedName),
                isS3DirectoryPrefix: s3DirectoryPrefixCategory(
                    for: draft.proposedURI,
                    fallbackIsDirectory: draft.item.isDirectory
                )
            )
            targetBuckets[key, default: []].append(idx)
        }

        // Keys of source files that are vacating their current slot (moving to a different normalized key).
        var vacatedSourceKeys: Set<SiblingKey> = []
        for draft in drafts where draft.initialError == nil {
            let srcKey = SiblingKey(
                parent: draft.item.uri.deletingLastPathComponent,
                normalizedName: normalize(draft.item.name),
                isS3DirectoryPrefix: s3DirectoryPrefixCategory(
                    for: draft.item.uri,
                    fallbackIsDirectory: draft.item.isDirectory
                )
            )
            let dstKey = SiblingKey(
                parent: draft.item.uri.deletingLastPathComponent,
                normalizedName: normalize(draft.proposedName),
                isS3DirectoryPrefix: s3DirectoryPrefixCategory(
                    for: draft.proposedURI,
                    fallbackIsDirectory: draft.item.isDirectory
                )
            )
            if srcKey != dstKey {
                vacatedSourceKeys.insert(srcKey)
            }
        }

        let normalizedExistingNames = Set(existingSiblingNames.map(normalize))

        var previewItems: [BatchRenamePreviewItem] = []
        previewItems.reserveCapacity(drafts.count)

        for (idx, draft) in drafts.enumerated() {
            let status: RenameItemStatus
            if let err = draft.initialError {
                status = err
            } else {
                let parent = draft.item.uri.deletingLastPathComponent
                let srcNorm = normalize(draft.item.name)
                let dstNorm = normalize(draft.proposedName)
                let dstKey = SiblingKey(
                    parent: parent,
                    normalizedName: dstNorm,
                    isS3DirectoryPrefix: s3DirectoryPrefixCategory(
                        for: draft.proposedURI,
                        fallbackIsDirectory: draft.item.isDirectory
                    )
                )
                let bucket = targetBuckets[dstKey] ?? []

                if draft.proposedName == draft.item.name {
                    status = .unchanged
                } else if bucket.count > 1 {
                    let otherIdx = bucket.first { $0 != idx } ?? idx
                    let otherName = drafts[otherIdx].item.name
                    status = .duplicateTarget(conflictingWith: otherName)
                } else if dstNorm != srcNorm,
                          normalizedExistingNames.contains(dstNorm),
                          !vacatedSourceKeys.contains(dstKey) {
                    status = .existsOnDisk
                } else {
                    status = .ready
                }
            }

            previewItems.append(BatchRenamePreviewItem(
                originalItem: draft.item,
                originalName: draft.item.name,
                proposedName: draft.proposedName,
                proposedURI: draft.proposedURI,
                status: status
            ))
        }

        return BatchRenamePlan(items: previewItems, regexValidationError: nil)
    }

    /// Computes a rename preview and checks the actual filesystem (via `VFSRouter`) for pre-existing sibling collisions.
    public static func previewCheckingDisk(
        items: [FileItem],
        spec: BatchRenameSpec,
        router: VFSRouter = .shared
    ) async -> BatchRenamePlan {
        let basePlan = preview(items: items, spec: spec)
        return await annotateDiskCollisions(plan: basePlan, router: router)
    }

    public static func previewCheckingDisk(
        items: [FileItem],
        rules: [BatchRenameRule],
        scope: NameTargetScope = .baseNameOnly,
        router: VFSRouter = .shared
    ) async -> BatchRenamePlan {
        let basePlan = preview(items: items, rules: rules, scope: scope)
        return await annotateDiskCollisions(plan: basePlan, router: router)
    }

    // MARK: - Atomic Execution

    /// Atomically executes a validated `BatchRenamePlan` and registers the batch with `UndoTransactionManager`.
    @discardableResult
    public static func execute(
        plan: BatchRenamePlan,
        router: VFSRouter = .shared,
        undoManager: UndoTransactionManager? = nil
    ) async throws -> [RenamePair] {
        if let regexErr = plan.regexValidationError {
            throw TransferError.invalidRegex(regexErr)
        }

        // Defensive: a stale plan may still carry rows whose sequence number overflowed. Refuse
        // before touching the filesystem or building rename pairs.
        if let overflowMessage = plan.sequenceOverflowMessage {
            throw BatchRenameError.sequenceOverflow(overflowMessage)
        }

        // Check for pre-existing plan errors.
        let checkedPlan = await annotateDiskCollisions(plan: plan, router: router)
        var collidingNames: [String] = []
        for entry in checkedPlan.items {
            switch entry.status {
            case .invalidName(let reason):
                throw TransferError.invalidFilename("\(entry.proposedName) (\(reason))")
            case .regexError(let msg):
                throw TransferError.invalidRegex(msg)
            case .sequenceOverflow(let reason):
                throw BatchRenameError.sequenceOverflow(reason)
            case .duplicateTarget, .existsOnDisk:
                collidingNames.append(entry.proposedName)
            case .unchanged, .ready:
                break
            }
        }
        if !collidingNames.isEmpty {
            throw TransferError.batchRenameCollision(collidingNames)
        }

        let pairs = checkedPlan.renamePairs
        guard !pairs.isEmpty else { return [] }

        try await AtomicBatchMover.execute(pairs: pairs, router: router)

        if let undoManager {
            await MainActor.run {
                undoManager.record(.batchRename(pairs: pairs))
            }
        }

        return pairs
    }

    /// Convenience helper combining `preview` + `execute` in a single call.
    @discardableResult
    public static func execute(
        items: [FileItem],
        spec: BatchRenameSpec,
        router: VFSRouter = .shared,
        undoManager: UndoTransactionManager? = nil
    ) async throws -> [RenamePair] {
        let plan = preview(items: items, spec: spec)
        return try await execute(plan: plan, router: router, undoManager: undoManager)
    }

    // MARK: - Internal Transformation Pipeline

    private static func annotateDiskCollisions(plan: BatchRenamePlan, router: VFSRouter) async -> BatchRenamePlan {
        guard plan.regexValidationError == nil else { return plan }

        // Build vacated source keys (case-insensitive for local URIs, S3 object/prefix category
        // aware so a same-named object and prefix are separate slots — R3-10).
        func keyFor(_ uri: FileURI, fallbackIsDirectory: Bool = false) -> SiblingKey {
            let name = uri.isLocal ? uri.lastPathComponent.lowercased() : uri.lastPathComponent
            return SiblingKey(
                parent: uri.deletingLastPathComponent,
                normalizedName: name,
                isS3DirectoryPrefix: s3DirectoryPrefixCategory(for: uri, fallbackIsDirectory: fallbackIsDirectory)
            )
        }

        var vacatedKeys: Set<SiblingKey> = []
        for entry in plan.items where entry.status == .ready && entry.isChanged {
            let srcKey = keyFor(entry.originalURI, fallbackIsDirectory: entry.originalItem.isDirectory)
            let dstKey = keyFor(entry.proposedURI, fallbackIsDirectory: entry.originalItem.isDirectory)
            if srcKey != dstKey {
                vacatedKeys.insert(srcKey)
            }
        }

        var updated: [BatchRenamePreviewItem] = []
        updated.reserveCapacity(plan.items.count)

        for entry in plan.items {
            if entry.status == .ready && entry.isChanged {
                let srcKey = keyFor(entry.originalURI, fallbackIsDirectory: entry.originalItem.isDirectory)
                let dstKey = keyFor(entry.proposedURI, fallbackIsDirectory: entry.originalItem.isDirectory)
                if srcKey != dstKey, !vacatedKeys.contains(dstKey), await router.exists(at: entry.proposedURI) {
                    updated.append(BatchRenamePreviewItem(
                        originalItem: entry.originalItem,
                        originalName: entry.originalName,
                        proposedName: entry.proposedName,
                        proposedURI: entry.proposedURI,
                        status: .existsOnDisk
                    ))
                    continue
                }
            }
            updated.append(entry)
        }

        return BatchRenamePlan(items: updated, regexValidationError: nil)
    }

    private static func applyRules(
        _ rules: [BatchRenameRule],
        compiledRegexes: [Int: NSRegularExpression],
        to item: FileItem,
        index: Int,
        scope: NameTargetScope,
        sequenceDefaults: SequenceOptions,
        defaultDateSource: DateTokenSource,
        defaultReferenceDate: Date?,
        timeZone: TimeZone
    ) -> (name: String, sequenceOverflow: String?) {
        let (origStem, origExtWithDot) = ConflictResolver.splitStemAndExtension(
            name: item.name,
            isDirectory: item.isDirectory
        )
        let origExt = origExtWithDot.hasPrefix(".") ? String(origExtWithDot.dropFirst()) : origExtWithDot

        var working: String
        switch scope {
        case .baseNameOnly:
            working = origStem
        case .fullName:
            working = item.name
        case .extensionOnly:
            working = origExt
        }

        // Capture active sequence options if a sequentialNumber rule exists, for `{n}` / `{seq}` token expansion.
        let activeSequence: SequenceOptions = rules.compactMap {
            if case .sequentialNumber(let opts) = $0 { return opts }
            return nil
        }.first ?? sequenceDefaults

        for (ruleIdx, rule) in rules.enumerated() {
            switch rule {
            case .customTemplate(let template):
                let expansion = expandTokens(
                    in: template,
                    item: item,
                    originalStem: origStem,
                    originalExt: origExt,
                    index: index,
                    sequence: activeSequence,
                    dateSource: defaultDateSource,
                    referenceDate: defaultReferenceDate,
                    timeZone: timeZone
                )
                if let overflow = expansion.sequenceOverflow {
                    return (item.name, overflow)
                }
                working = expansion.text

            case .findReplace(let find, let replace, let caseSensitive):
                guard !find.isEmpty else { continue }
                let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
                working = working.replacingOccurrences(of: find, with: replace, options: options)

            case .regexReplace(_, let template, _):
                guard let regex = compiledRegexes[ruleIdx] else { continue }
                let range = NSRange(working.startIndex..<working.endIndex, in: working)
                working = regex.stringByReplacingMatches(in: working, options: [], range: range, withTemplate: template)

            case .addPrefix(let prefix):
                working = prefix + working

            case .addSuffix(let suffix):
                working = working + suffix

            case .caseTransform(let transform):
                working = applyCaseTransform(transform, to: working)

            case .sequentialNumber(let seq):
                guard let numberStr = seq.formattedNumber(atIndex: index) else {
                    return (item.name, sequenceOverflowMessage(sequence: seq, index: index))
                }
                switch seq.placement {
                case .none:
                    break
                case .prefix:
                    working = working.isEmpty ? numberStr : "\(numberStr)\(seq.separator)\(working)"
                case .suffix:
                    working = working.isEmpty ? numberStr : "\(working)\(seq.separator)\(numberStr)"
                case .replaceName:
                    working = numberStr
                }

            case .expandDateTokens(let source, let refDate):
                let expansion = expandTokens(
                    in: working,
                    item: item,
                    originalStem: origStem,
                    originalExt: origExt,
                    index: index,
                    sequence: activeSequence,
                    dateSource: source,
                    referenceDate: refDate ?? defaultReferenceDate,
                    timeZone: timeZone
                )
                if let overflow = expansion.sequenceOverflow {
                    return (item.name, overflow)
                }
                working = expansion.text
            }
        }

        switch scope {
        case .baseNameOnly:
            return (working + origExtWithDot, nil)
        case .fullName:
            return (working, nil)
        case .extensionOnly:
            let cleanExt = working.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if item.isDirectory {
                return (item.name, nil)
            }
            return (cleanExt.isEmpty ? origStem : "\(origStem).\(cleanExt)", nil)
        }
    }

    /// Human-readable reason for a sequence overflow row, shared by the rule pipeline and token expansion.
    private static func sequenceOverflowMessage(sequence: SequenceOptions, index: Int) -> String {
        "第 \(index + 1) 项的序号超出整数范围（起始值 \(sequence.start)，步长 \(sequence.step)）"
    }

    private static func expandTokens(
        in input: String,
        item: FileItem,
        originalStem: String,
        originalExt: String,
        index: Int,
        sequence: SequenceOptions,
        dateSource: DateTokenSource,
        referenceDate: Date?,
        timeZone: TimeZone
    ) -> (text: String, sequenceOverflow: String?) {
        guard input.contains("{") else { return (input, nil) }

        let chosenDate: Date
        switch dateSource {
        case .modifiedDate:
            chosenDate = item.modifiedAt ?? item.createdAt ?? referenceDate ?? Date()
        case .createdDate:
            chosenDate = item.createdAt ?? item.modifiedAt ?? referenceDate ?? Date()
        case .currentDate:
            chosenDate = referenceDate ?? Date()
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: chosenDate)

        let yyyy = String(format: "%04d", comps.year ?? 1970)
        let yy = String(yyyy.suffix(2))
        let mm = String(format: "%02d", comps.month ?? 1)
        let dd = String(format: "%02d", comps.day ?? 1)
        let hh = String(format: "%02d", comps.hour ?? 0)
        let min = String(format: "%02d", comps.minute ?? 0)
        let ss = String(format: "%02d", comps.second ?? 0)
        let parentName = item.uri.deletingLastPathComponent.lastPathComponent

        let replacements: [(String, String)] = [
            ("{YYYY}", yyyy),
            ("{YY}", yy),
            ("{MM}", mm),
            ("{DD}", dd),
            ("{HH}", hh),
            ("{mm}", min),
            ("{ss}", ss),
            ("{date}", "\(yyyy)-\(mm)-\(dd)"),
            ("{datetime}", "\(yyyy)-\(mm)-\(dd)_\(hh)-\(min)-\(ss)"),
            ("{name}", originalStem),
            ("{ext}", originalExt),
            ("{parent}", parentName == "/" ? "" : parentName)
        ]

        var output = input
        for (token, value) in replacements where output.contains(token) {
            output = output.replacingOccurrences(of: token, with: value)
        }

        // Sequence tokens are expanded last (preserving the historical replacement order) and only
        // when they actually occur in the output, so an unused `{seq}`/`{n}` configuration never
        // triggers a spurious overflow error. An overflowing token invalidates the row instead of
        // silently substituting a bogus number.
        for token in ["{seq}", "{n}"] where output.contains(token) {
            guard let seqStr = sequence.formattedNumber(atIndex: index) else {
                return (input, sequenceOverflowMessage(sequence: sequence, index: index))
            }
            output = output.replacingOccurrences(of: token, with: seqStr)
        }
        return (output, nil)
    }

    public static func applyCaseTransform(_ transform: CaseTransform, to text: String) -> String {
        guard !text.isEmpty else { return text }
        switch transform {
        case .none:
            return text
        case .lowercase:
            return text.lowercased()
        case .uppercase:
            return text.uppercased()
        case .capitalized:
            guard let first = text.first else { return text }
            return String(first).uppercased() + text.dropFirst().lowercased()
        case .titleCase:
            return text.localizedCapitalized
        case .camelCase:
            let words = splitIntoWords(text)
            guard let first = words.first else { return text }
            let head = first.lowercased()
            let tail = words.dropFirst().map { word -> String in
                guard let ch = word.first else { return "" }
                return String(ch).uppercased() + word.dropFirst().lowercased()
            }
            return ([head] + tail).joined()
        case .snakeCase:
            return splitIntoWords(text).map { $0.lowercased() }.joined(separator: "_")
        case .kebabCase:
            return splitIntoWords(text).map { $0.lowercased() }.joined(separator: "-")
        }
    }

    /// Splits identifiers across separators (`_`, `-`, spaces, `.`) and camelCase boundaries.
    private static func splitIntoWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(text)

        for i in chars.indices {
            let ch = chars[i]
            if ch == "_" || ch == "-" || ch == " " || ch == "." {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                continue
            }
            if !current.isEmpty, ch.isUppercase {
                let prev = chars[i - 1]
                let nextIsLower = (i + 1 < chars.count) && chars[i + 1].isLowercase
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                    words.append(current)
                    current = ""
                }
            }
            current.append(ch)
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    private static func validateFilename(_ name: String) -> RenameItemStatus? {
        if name.isEmpty {
            return .invalidName("文件名不能为空")
        }
        if name == "." || name == ".." {
            return .invalidName("不能使用系统保留名称「\(name)」")
        }
        if name.contains("/") {
            return .invalidName("文件名不能包含斜杠「/」")
        }
        if name.contains("\0") {
            return .invalidName("文件名包含非法空字符")
        }
        return nil
    }
}

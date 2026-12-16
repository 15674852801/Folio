import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

/// Regression tests for Batch 2 item 9 (P0-11): batch-rename sequence integer overflow must never
/// trap, must surface a row-level validation error, and must block execution.
@Suite("BatchRenameAudit (sequence overflow)")
final class BatchRenameAuditTests {
    private let tempDir: URL

    init() throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioBatchRenameAudit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeItem(name: String, kind: FileKind = .regularFile) -> FileItem {
        let uri = FileURI.fileURL(tempDir.appendingPathComponent(name))
        return FileItem(
            uri: uri,
            name: name,
            kind: kind,
            size: kind.isDirectoryLike ? nil : 10
        )
    }

    private func makeItems(_ names: [String]) -> [FileItem] {
        names.map { makeItem(name: $0) }
    }

    /// Mirrors the engine's row-level overflow reason so tests assert exact, user-visible messages.
    private func overflowReason(row: Int, start: Int, step: Int) -> String {
        "第 \(row) 项的序号超出整数范围（起始值 \(start)，步长 \(step)）"
    }

    // MARK: - SequenceOptions formatting

    @Test("SequenceOptions formatting regression: positive, negative, padding 1/12 and large values")
    func sequenceOptionsFormattingRegression() {
        // Positive zero-padded sequence.
        let positive = SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 3)
        #expect(positive.formattedNumber(atIndex: 0) == "001")
        #expect(positive.formattedNumber(atIndex: 9) == "010")
        #expect(positive.formattedNumber(atIndex: 99) == "100")
        #expect(positive.formattedNumber(atIndex: 100) == "101")

        // Negative step keeps signs and pads the magnitude, not the sign.
        let negative = SequenceOptions(placement: .suffix, start: 5, step: -2, padding: 3)
        #expect(negative.formattedNumber(atIndex: 0) == "005")
        #expect(negative.formattedNumber(atIndex: 1) == "003")
        #expect(negative.formattedNumber(atIndex: 2) == "001")
        #expect(negative.formattedNumber(atIndex: 3) == "-001")
        #expect(negative.formattedNumber(atIndex: 4) == "-003")
        #expect(negative.formattedNumber(atIndex: 5) == "-005")

        // Values wider than the padding are not truncated.
        let wide = SequenceOptions(start: 1, step: 10, padding: 3)
        #expect(wide.formattedNumber(atIndex: 0) == "001")
        #expect(wide.formattedNumber(atIndex: 9) == "091")
        #expect(wide.formattedNumber(atIndex: 10) == "101")
        #expect(wide.formattedNumber(atIndex: 100) == "1001")

        // Padding boundaries 1 and 12.
        let noPad = SequenceOptions(start: 0, step: 1, padding: 1)
        #expect(noPad.formattedNumber(atIndex: 0) == "0")
        #expect(noPad.formattedNumber(atIndex: 9) == "9")
        let maxPad = SequenceOptions(start: 1, step: 1, padding: 12)
        #expect(maxPad.formattedNumber(atIndex: 0) == "000000000001")
        #expect(maxPad.formattedNumber(atIndex: 11) == "000000000012")
        #expect(SequenceOptions.paddingRange == 1...12)

        // Boundary values format without trapping (Int.min used to trap via abs(Int.min)).
        let minStart = SequenceOptions(start: Int.min, step: 0, padding: 3)
        #expect(minStart.formattedNumber(atIndex: 0) == "-9223372036854775808")
        #expect(minStart.formattedNumber(atIndex: 500) == "-9223372036854775808")
        let maxStart = SequenceOptions(start: Int.max, step: 0, padding: 3)
        #expect(maxStart.formattedNumber(atIndex: 0) == "9223372036854775807")
        #expect(maxStart.formattedNumber(atIndex: 500) == "9223372036854775807")
    }

    @Test("SequenceOptions overflow boundaries return nil instead of trapping")
    func sequenceOptionsOverflowBoundaries() {
        // Int.max start + 1 step: only index 0 is representable.
        let maxStart = SequenceOptions(start: Int.max, step: 1, padding: 3)
        #expect(maxStart.formattedNumber(atIndex: 0) == "9223372036854775807")
        #expect(maxStart.formattedNumber(atIndex: 1) == nil)
        #expect(maxStart.formattedNumber(atIndex: 2) == nil)
        #expect(maxStart.sequenceValue(atIndex: 1) == nil)

        // Int.min start with negative step underflows at the next row.
        let minStart = SequenceOptions(start: Int.min, step: -1, padding: 3)
        #expect(minStart.formattedNumber(atIndex: 0) == "-9223372036854775808")
        #expect(minStart.formattedNumber(atIndex: 1) == nil)

        // Huge step: product overflows immediately after the representable rows.
        let maxStep = SequenceOptions(start: 0, step: Int.max, padding: 3)
        #expect(maxStep.formattedNumber(atIndex: 0) == "000")
        #expect(maxStep.formattedNumber(atIndex: 1) == "9223372036854775807")
        #expect(maxStep.formattedNumber(atIndex: 2) == nil)

        let nearlyMaxStep = SequenceOptions(start: 1, step: Int.max, padding: 3)
        #expect(nearlyMaxStep.formattedNumber(atIndex: 0) == "001")
        #expect(nearlyMaxStep.formattedNumber(atIndex: 1) == nil)

        // Int.min step: index 1 is representable, index 2 overflows the product.
        let minStep = SequenceOptions(start: 0, step: Int.min, padding: 3)
        #expect(minStep.formattedNumber(atIndex: 0) == "000")
        #expect(minStep.formattedNumber(atIndex: 1) == "-9223372036854775808")
        #expect(minStep.formattedNumber(atIndex: 2) == nil)

        // Huge negative step with non-zero start underflows at index 1.
        let nearlyMinStep = SequenceOptions(start: -1, step: Int.min, padding: 3)
        #expect(nearlyMinStep.formattedNumber(atIndex: 0) == "-001")
        #expect(nearlyMinStep.formattedNumber(atIndex: 1) == nil)
    }

    // MARK: - Preview: overflow reported at row level, plan blocked

    @Test("Int.max start with step 1: first row is valid, later rows overflow and block execution")
    func intMaxStartOverflowsLaterRows() {
        let items = makeItems(["a.txt", "b.txt", "c.txt"])
        let spec = BatchRenameSpec(
            sequence: SequenceOptions(placement: .suffix, start: Int.max, step: 1, padding: 3)
        )
        let plan = BatchRenameEngine.preview(items: items, spec: spec)

        #expect(plan.items.count == 3)
        #expect(plan.items[0].status == .ready)
        #expect(plan.items[0].proposedName == "a_9223372036854775807.txt")
        #expect(plan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        #expect(plan.items[1].proposedName == "b.txt")
        #expect(plan.items[1].proposedURI == items[1].uri)
        #expect(plan.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: Int.max, step: 1)))
        #expect(plan.items[2].proposedName == "c.txt")

        #expect(plan.errorCount == 2)
        #expect(plan.conflictCount == 0)
        #expect(plan.changedCount == 1)
        #expect(!plan.canExecute)
        // Overflow rows are excluded from `renamePairs`; only the representable ready row remains.
        // `execute` still refuses the whole plan because `canExecute == false` (see execute test).
        #expect(plan.renamePairs == [RenamePair(from: items[0].uri, to: plan.items[0].proposedURI)])
        #expect(!plan.renamePairs.contains { $0.from == items[1].uri || $0.from == items[2].uri })
        #expect(plan.items[1].status.isError)
        #expect(plan.items[1].status.localizedMessage == "序号溢出：\(overflowReason(row: 2, start: Int.max, step: 1))")
        #expect(plan.sequenceOverflowMessage == overflowReason(row: 2, start: Int.max, step: 1))

        // The valid first row alone is executable; its proposal never makes it into the pair list.
        let firstOnlyPlan = BatchRenameEngine.preview(items: [items[0]], spec: spec)
        #expect(firstOnlyPlan.canExecute)
        #expect(firstOnlyPlan.renamePairs == [
            RenamePair(from: items[0].uri, to: firstOnlyPlan.items[0].proposedURI)
        ])
    }

    @Test("Normal negative step formats negatives with padding and stays executable")
    func negativeStepSequenceFormatsNegatives() {
        let items = makeItems(["a.txt", "b.txt", "c.txt", "d.txt", "e.txt"])
        let spec = BatchRenameSpec(
            sequence: SequenceOptions(placement: .suffix, start: 5, step: -2, padding: 3)
        )
        let plan = BatchRenameEngine.preview(items: items, spec: spec)

        #expect(plan.items.map(\.proposedName) == [
            "a_005.txt",
            "b_003.txt",
            "c_001.txt",
            "d_-001.txt",
            "e_-003.txt"
        ])
        #expect(plan.items.allSatisfy { $0.status == .ready })
        #expect(plan.errorCount == 0)
        #expect(plan.changedCount == 5)
        #expect(plan.canExecute)
        #expect(plan.sequenceOverflowMessage == nil)
    }

    @Test("Int.min start traps neither formatting nor preview; negative step underflows at row 2")
    func intMinStartAndNegativeStepUnderflow() {
        let items = makeItems(["a.txt", "b.txt"])
        let spec = BatchRenameSpec(
            sequence: SequenceOptions(placement: .replaceName, start: Int.min, step: -1, padding: 3)
        )
        let plan = BatchRenameEngine.preview(items: items, spec: spec)

        #expect(plan.items[0].status == .ready)
        #expect(plan.items[0].proposedName == "-9223372036854775808.txt")
        #expect(plan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.min, step: -1)))
        #expect(plan.items[1].proposedName == "b.txt")
        #expect(plan.errorCount == 1)
        #expect(plan.changedCount == 1)
        #expect(!plan.canExecute)
        #expect(plan.renamePairs == [RenamePair(from: items[0].uri, to: plan.items[0].proposedURI)])
        #expect(!plan.renamePairs.contains { $0.from == items[1].uri })
    }

    @Test("Huge positive and negative steps overflow safely instead of trapping")
    func hugeStepOverflow() {
        let items = makeItems(["a.txt", "b.txt", "c.txt"])

        // step = Int.max, start = 1: row 1 is valid, row 2 overflows (1 + Int.max).
        let maxStepPlan = BatchRenameEngine.preview(
            items: Array(items.prefix(2)),
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .prefix, start: 1, step: Int.max, padding: 3))
        )
        #expect(maxStepPlan.items[0].status == .ready)
        #expect(maxStepPlan.items[0].proposedName == "001_a.txt")
        #expect(maxStepPlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: 1, step: Int.max)))
        #expect(!maxStepPlan.canExecute)

        // step = Int.max, start = 0: rows 1 and 2 are representable, row 3 overflows the product.
        let maxStepFromZero = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .prefix, start: 0, step: Int.max, padding: 3))
        )
        #expect(maxStepFromZero.items[0].proposedName == "000_a.txt")
        #expect(maxStepFromZero.items[0].status == .ready)
        #expect(maxStepFromZero.items[1].proposedName == "9223372036854775807_b.txt")
        #expect(maxStepFromZero.items[1].status == .ready)
        #expect(maxStepFromZero.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: 0, step: Int.max)))
        #expect(maxStepFromZero.errorCount == 1)
        #expect(maxStepFromZero.changedCount == 2)
        #expect(!maxStepFromZero.canExecute)

        // step = Int.min, start = 0: row 2 lands on Int.min, row 3 overflows the product.
        let minStepPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .prefix, start: 0, step: Int.min, padding: 3))
        )
        #expect(minStepPlan.items[0].proposedName == "000_a.txt")
        #expect(minStepPlan.items[1].proposedName == "-9223372036854775808_b.txt")
        #expect(minStepPlan.items[1].status == .ready)
        #expect(minStepPlan.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: 0, step: Int.min)))
        #expect(minStepPlan.errorCount == 1)
        #expect(!minStepPlan.canExecute)

        // Negative step of Int.min with start -1 underflows on row 2.
        let underflowPlan = BatchRenameEngine.preview(
            items: Array(items.prefix(2)),
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .prefix, start: -1, step: Int.min, padding: 3))
        )
        #expect(underflowPlan.items[0].proposedName == "-001_a.txt")
        #expect(underflowPlan.items[0].status == .ready)
        #expect(underflowPlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: -1, step: Int.min)))
    }

    @Test("Sequence tokens ({seq}/{n}) and all placements surface overflow instead of trapping")
    func tokensAndPlacementsOverflow() {
        let items = makeItems(["alpha.txt", "beta.txt", "gamma.txt"])

        // {seq} and {n} inside customTemplate with overflow starting at row 2.
        let templatePlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(
                sequence: SequenceOptions(placement: .none, start: Int.max, step: 1, padding: 3),
                customTemplate: "item_{seq}_{n}_{name}"
            )
        )
        #expect(templatePlan.items[0].status == .ready)
        #expect(templatePlan.items[0].proposedName == "item_9223372036854775807_9223372036854775807_alpha.txt")
        #expect(templatePlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        #expect(templatePlan.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: Int.max, step: 1)))
        #expect(templatePlan.errorCount == 2)
        #expect(!templatePlan.canExecute)

        // {seq} in the prefix (expanded by the date/token pass) overflows rows 2+.
        let prefixTokenPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(
                prefix: "{seq}_",
                sequence: SequenceOptions(placement: .none, start: Int.max, step: 1, padding: 3)
            )
        )
        #expect(prefixTokenPlan.items[0].proposedName == "9223372036854775807_alpha.txt")
        #expect(prefixTokenPlan.items[0].status == .ready)
        #expect(prefixTokenPlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        #expect(prefixTokenPlan.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: Int.max, step: 1)))
        #expect(!prefixTokenPlan.canExecute)

        // {n} in the suffix is expanded normally without overflow.
        let suffixTokenPlan = BatchRenameEngine.preview(
            items: Array(items.prefix(2)),
            spec: BatchRenameSpec(
                suffix: "_{n}",
                sequence: SequenceOptions(placement: .none, start: 5, step: 2, padding: 4)
            )
        )
        #expect(suffixTokenPlan.items.map(\.proposedName) == ["alpha_0005.txt", "beta_0007.txt"])
        #expect(suffixTokenPlan.canExecute)

        // replaceName placement with overflow.
        let replacePlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .replaceName, start: Int.max, step: 1, padding: 3))
        )
        #expect(replacePlan.items[0].proposedName == "9223372036854775807.txt")
        #expect(replacePlan.items[0].status == .ready)
        #expect(replacePlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        #expect(replacePlan.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: Int.max, step: 1)))

        // suffix placement with overflow.
        let suffixPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .suffix, start: Int.max, step: 1, padding: 3))
        )
        #expect(suffixPlan.items[0].proposedName == "alpha_9223372036854775807.txt")
        #expect(suffixPlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        #expect(suffixPlan.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: Int.max, step: 1)))

        // prefix placement with overflow.
        let prefixPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .prefix, start: Int.max, step: 1, padding: 3))
        )
        #expect(prefixPlan.items[0].proposedName == "9223372036854775807_alpha.txt")
        #expect(prefixPlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        #expect(prefixPlan.items[2].status == .sequenceOverflow(overflowReason(row: 3, start: Int.max, step: 1)))
    }

    @Test("An unused sequence configuration (placement none, no tokens) never triggers overflow")
    func unusedSequenceDoesNotTriggerOverflow() {
        let items = makeItems(["alpha.txt", "beta.txt", "gamma.txt"])

        // Huge start/step with no sequence placement and no sequence tokens: sequence is not used.
        let prefixOnlyPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(
                prefix: "p_",
                sequence: SequenceOptions(placement: .none, start: Int.max, step: 1)
            )
        )
        #expect(prefixOnlyPlan.items.map(\.proposedName) == ["p_alpha.txt", "p_beta.txt", "p_gamma.txt"])
        #expect(prefixOnlyPlan.errorCount == 0)
        #expect(prefixOnlyPlan.canExecute)

        let templateNameOnlyPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(
                sequence: SequenceOptions(placement: .none, start: Int.max, step: 1),
                customTemplate: "{name}"
            )
        )
        #expect(templateNameOnlyPlan.errorCount == 0)
        #expect(templateNameOnlyPlan.items.allSatisfy { $0.status == .unchanged })
        #expect(templateNameOnlyPlan.sequenceOverflowMessage == nil)
    }

    @Test("start = Int.max with step 0 repeats the same valid value for every row")
    func startIntMaxStepZeroBoundary() {
        let items = makeItems(["a.txt", "b.txt", "c.txt"])

        // Distinct names via suffix placement: all rows valid, no overflow.
        let suffixPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .suffix, start: Int.max, step: 0, padding: 3))
        )
        #expect(suffixPlan.items.map(\.proposedName) == [
            "a_9223372036854775807.txt",
            "b_9223372036854775807.txt",
            "c_9223372036854775807.txt"
        ])
        #expect(suffixPlan.errorCount == 0)
        #expect(suffixPlan.conflictCount == 0)
        #expect(suffixPlan.changedCount == 3)
        #expect(suffixPlan.canExecute)
        #expect(suffixPlan.sequenceOverflowMessage == nil)

        // Int.min with step 0 is equally valid and never traps in `abs`.
        let minPlan = BatchRenameEngine.preview(
            items: Array(items.prefix(2)),
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .suffix, start: Int.min, step: 0, padding: 3))
        )
        #expect(minPlan.items.map(\.proposedName) == [
            "a_-9223372036854775808.txt",
            "b_-9223372036854775808.txt"
        ])
        #expect(minPlan.errorCount == 0)
        #expect(minPlan.canExecute)

        // replaceName with step 0 collapses every row onto the same target: duplicate conflict, not overflow.
        let replacePlan = BatchRenameEngine.preview(
            items: Array(items.prefix(2)),
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .replaceName, start: Int.max, step: 0, padding: 3))
        )
        #expect(replacePlan.items.map(\.proposedName) == ["9223372036854775807.txt", "9223372036854775807.txt"])
        #expect(replacePlan.sequenceOverflowMessage == nil)
        #expect(replacePlan.conflictCount == 2)
        #expect(replacePlan.errorCount == 2)
        #expect(replacePlan.changedCount == 0)
        #expect(!replacePlan.canExecute)
        for entry in replacePlan.items {
            if case .duplicateTarget = entry.status {
                // Expected duplicate target conflict.
            } else {
                Issue.record("Expected duplicateTarget status, got \(entry.status)")
            }
        }
    }

    @Test("Padding boundaries 1 and 12 are honored and out-of-range padding is clamped safely")
    func paddingMinMax() {
        let items = makeItems(["a.txt", "b.txt"])

        let minPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 1))
        )
        #expect(minPlan.items.map(\.proposedName) == ["a_1.txt", "b_2.txt"])
        #expect(minPlan.canExecute)

        let maxPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 12))
        )
        #expect(maxPlan.items.map(\.proposedName) == ["a_000000000001.txt", "b_000000000002.txt"])
        #expect(maxPlan.canExecute)

        // Init clamps out-of-range padding.
        #expect(SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 0).padding == 1)
        #expect(SequenceOptions(placement: .suffix, start: 1, step: 1, padding: -5).padding == 1)
        #expect(SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 99).padding == 12)
        #expect(SequenceOptions(placement: .suffix, start: 1, step: 1, padding: Int.max).padding == 12)

        // Padding mutated after init (or decoded from persisted JSON bypassing init) is clamped at
        // format time so it can never allocate an unbounded padding string.
        var mutated = SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 3)
        mutated.padding = 0
        #expect(mutated.formattedNumber(atIndex: 0) == "1")
        mutated.padding = -100
        #expect(mutated.formattedNumber(atIndex: 0) == "1")
        mutated.padding = 1_000_000
        #expect(mutated.formattedNumber(atIndex: 0) == "000000000001")
        mutated.padding = Int.max
        #expect(mutated.formattedNumber(atIndex: 0) == "000000000001")

        let mutatedPlan = BatchRenameEngine.preview(
            items: [items[0]],
            spec: BatchRenameSpec(sequence: mutated)
        )
        #expect(mutatedPlan.items[0].proposedName == "a_000000000001.txt")
        #expect(mutatedPlan.canExecute)
    }

    @Test("120+ items: normal batch succeeds while overflow starts at the exact representable row")
    func manyItemsOverflowBoundary() {
        let names = (0..<120).map { String(format: "file%03d.txt", $0) }
        let items = makeItems(names)

        // Normal large batch: every row formatted, executable.
        let normalPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 4))
        )
        #expect(normalPlan.items.count == 120)
        #expect(normalPlan.items[0].proposedName == "file000_0001.txt")
        #expect(normalPlan.items[119].proposedName == "file119_0120.txt")
        #expect(normalPlan.items.allSatisfy { $0.status == .ready })
        #expect(normalPlan.errorCount == 0)
        #expect(normalPlan.changedCount == 120)
        #expect(normalPlan.canExecute)

        // Starting 10 below Int.max: rows 1...11 are representable, rows 12...120 overflow.
        let edgeStart = Int.max - 10
        let overflowPlan = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(sequence: SequenceOptions(placement: .suffix, start: edgeStart, step: 1, padding: 4))
        )
        #expect(overflowPlan.items.count == 120)
        #expect(overflowPlan.items[0].proposedName == "file000_\(edgeStart).txt")
        #expect(overflowPlan.items[9].proposedName == "file009_9223372036854775806.txt")
        #expect(overflowPlan.items[9].status == .ready)
        #expect(overflowPlan.items[10].proposedName == "file010_9223372036854775807.txt")
        #expect(overflowPlan.items[10].status == .ready)
        #expect(overflowPlan.items[11].status == .sequenceOverflow(overflowReason(row: 12, start: edgeStart, step: 1)))
        #expect(overflowPlan.items[11].proposedName == "file011.txt")
        #expect(overflowPlan.items[119].status == .sequenceOverflow(overflowReason(row: 120, start: edgeStart, step: 1)))
        #expect(overflowPlan.errorCount == 109)
        #expect(overflowPlan.changedCount == 11)
        #expect(!overflowPlan.canExecute)
        // Only the 11 representable rows feed `renamePairs`; overflow rows are never included.
        #expect(overflowPlan.renamePairs.count == 11)
        #expect(overflowPlan.renamePairs == overflowPlan.items.prefix(11).map {
            RenamePair(from: $0.originalURI, to: $0.proposedURI)
        })
        #expect(!overflowPlan.renamePairs.contains { $0.from == overflowPlan.items[11].originalURI })
        #expect(overflowPlan.sequenceOverflowMessage == overflowReason(row: 12, start: edgeStart, step: 1))
    }

    // MARK: - Execution refusal (defensive, stale plan)

    @Test("execute refuses a plan containing sequence overflow, leaves files untouched, and records no undo")
    @MainActor
    func executeRefusesOverflowPlan() async throws {
        let names = ["alpha.txt", "beta.txt", "gamma.txt"]
        for name in names {
            try Data("payload-\(name)".utf8).write(to: tempDir.appendingPathComponent(name))
        }
        let items = try names.map { name in
            try #require(LocalFileProvider.buildFileItem(from: tempDir.appendingPathComponent(name)))
        }
        let spec = BatchRenameSpec(
            sequence: SequenceOptions(placement: .suffix, start: Int.max, step: 1, padding: 3)
        )
        let plan = BatchRenameEngine.preview(items: items, spec: spec)
        #expect(!plan.canExecute)
        #expect(plan.items[0].status == .ready)
        #expect(plan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))

        // Even the disk-checked preview keeps the overflow status and stays non-executable.
        let checkedPlan = await BatchRenameEngine.previewCheckingDisk(items: items, spec: spec, router: .shared)
        #expect(checkedPlan.items[1].status == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        #expect(checkedPlan.sequenceOverflowMessage == overflowReason(row: 2, start: Int.max, step: 1))
        #expect(!checkedPlan.canExecute)

        let undo = UndoTransactionManager(router: .shared)

        // 1) A stale plan passed straight to `execute` must throw a clear BatchRenameError.
        do {
            _ = try await BatchRenameEngine.execute(plan: plan, router: .shared, undoManager: undo)
            Issue.record("execute(plan:) must refuse a plan containing sequence overflow")
        } catch let error as BatchRenameError {
            #expect(error == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
            #expect(error.localizedDescription == "批量重命名序号溢出：\(overflowReason(row: 2, start: Int.max, step: 1))")
            #expect(error.localizedDescription.contains("序号溢出"))
        } catch {
            Issue.record("Expected BatchRenameError.sequenceOverflow, got \(error)")
        }

        // 2) The convenience execute(items:spec:) must refuse as well.
        do {
            _ = try await BatchRenameEngine.execute(items: items, spec: spec, router: .shared, undoManager: undo)
            Issue.record("execute(items:spec:) must refuse a spec whose sequence overflows")
        } catch let error as BatchRenameError {
            #expect(error == .sequenceOverflow(overflowReason(row: 2, start: Int.max, step: 1)))
        } catch {
            Issue.record("Expected BatchRenameError.sequenceOverflow, got \(error)")
        }

        // 3) No partial rename may have happened (the valid first row must not be renamed either).
        let remaining = try FileManager.default.contentsOfDirectory(atPath: tempDir.path).sorted()
        #expect(remaining == ["alpha.txt", "beta.txt", "gamma.txt"])
        for name in names {
            let content = try String(contentsOf: tempDir.appendingPathComponent(name), encoding: .utf8)
            #expect(content == "payload-\(name)")
        }
        #expect(!undo.canUndo)

        // 4) Recovery: fixing the sequence to a representable range makes the same items executable.
        let safeSpec = BatchRenameSpec(
            sequence: SequenceOptions(placement: .suffix, start: 1, step: 1, padding: 3)
        )
        let safePlan = BatchRenameEngine.preview(items: items, spec: safeSpec)
        #expect(safePlan.canExecute)
        let pairs = try await BatchRenameEngine.execute(plan: safePlan, router: .shared, undoManager: undo)
        #expect(pairs.count == 3)
        let renamed = try FileManager.default.contentsOfDirectory(atPath: tempDir.path).sorted()
        #expect(renamed == ["alpha_001.txt", "beta_002.txt", "gamma_003.txt"])
        #expect(undo.canUndo)
    }
}

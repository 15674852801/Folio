import FolioCore
@testable import FolioTransfer
import Foundation
import Testing

@Suite("BatchRenameEngine")
final class BatchRenameEngineTests {
    private let tempDir: URL

    init() throws {
        self.tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FolioBatchRenameTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeItem(
        name: String,
        kind: FileKind = .regularFile,
        createdAt: Date? = nil,
        modifiedAt: Date? = nil
    ) -> FileItem {
        let uri = FileURI.fileURL(tempDir.appendingPathComponent(name))
        return FileItem(
            uri: uri,
            name: name,
            kind: kind,
            size: kind.isDirectoryLike ? nil : 10,
            createdAt: createdAt,
            modifiedAt: modifiedAt
        )
    }

    private func createDiskFile(_ name: String, content: String = "hello") throws -> FileItem {
        let url = tempDir.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        return try #require(LocalFileProvider.buildFileItem(from: url))
    }

    @Test("Prefix and suffix preserve extensions, compound archives, dotfiles, and folders")
    func prefixSuffixPreservesExtensions() {
        let items = [
            makeItem(name: "report.pdf"),
            makeItem(name: "backup.tar.gz"),
            makeItem(name: ".gitignore"),
            makeItem(name: "Docs", kind: .folder)
        ]

        let spec = BatchRenameSpec(scope: .baseNameOnly, prefix: "2026_", suffix: "_final")
        let plan = BatchRenameEngine.preview(items: items, spec: spec)

        #expect(plan.canExecute)
        #expect(plan.changedCount == 4)
        #expect(plan.items.map(\.proposedName) == [
            "2026_report_final.pdf",
            "2026_backup_final.tar.gz",
            "2026_.gitignore_final",
            "2026_Docs_final"
        ])
    }

    @Test("Find and replace supports case-sensitive and case-insensitive modes")
    func findAndReplaceCaseSensitivity() {
        let items = [
            makeItem(name: "Photo_IMG_01.jpg"),
            makeItem(name: "photo_img_02.jpg")
        ]

        let insensitive = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(findText: "img", replaceText: "PIC", caseSensitive: false)
        )
        #expect(insensitive.items.map(\.proposedName) == ["Photo_PIC_01.jpg", "photo_PIC_02.jpg"])

        let sensitive = BatchRenameEngine.preview(
            items: items,
            spec: BatchRenameSpec(findText: "img", replaceText: "PIC", caseSensitive: true)
        )
        #expect(sensitive.items.map(\.proposedName) == ["Photo_IMG_01.jpg", "photo_PIC_02.jpg"])
        #expect(sensitive.items[0].status == .unchanged)
        #expect(sensitive.items[1].status == .ready)
    }

    @Test("Regex capture groups transform names and invalid patterns report validation errors")
    func regexCaptureGroupsAndInvalidValidation() {
        let items = [
            makeItem(name: "IMG_2026_001.png"),
            makeItem(name: "IMG_2025_042.png")
        ]

        let spec = BatchRenameSpec(
            findText: #"^([A-Z]+)_(\d{4})_(\d+)$"#,
            replaceText: "$2-$3-$1",
            useRegex: true,
            caseSensitive: true
        )
        let plan = BatchRenameEngine.preview(items: items, spec: spec)

        #expect(plan.regexValidationError == nil)
        #expect(plan.canExecute)
        #expect(plan.items.map(\.proposedName) == [
            "2026-001-IMG.png",
            "2025-042-IMG.png"
        ])

        let invalidSpec = BatchRenameSpec(findText: "([unclosed", replaceText: "$1", useRegex: true)
        let invalidPlan = BatchRenameEngine.preview(items: items, spec: invalidSpec)
        #expect(invalidPlan.regexValidationError != nil)
        #expect(!invalidPlan.canExecute)
        #expect(invalidPlan.errorCount == 2)
    }

    @Test("Sequential numbering supports start, step, padding, and template tokens")
    func sequentialNumberingStartStepPadding() {
        let items = [
            makeItem(name: "alpha.txt"),
            makeItem(name: "beta.txt"),
            makeItem(name: "gamma.txt")
        ]

        let suffixSpec = BatchRenameSpec(
            sequence: SequenceOptions(placement: .suffix, start: 10, step: 5, padding: 4, separator: "-")
        )
        let suffixPlan = BatchRenameEngine.preview(items: items, spec: suffixSpec)
        #expect(suffixPlan.items.map(\.proposedName) == [
            "alpha-0010.txt",
            "beta-0015.txt",
            "gamma-0020.txt"
        ])

        let templateSpec = BatchRenameSpec(
            sequence: SequenceOptions(placement: .none, start: 1, step: 2, padding: 3),
            customTemplate: "shot_{n}_{name}"
        )
        let templatePlan = BatchRenameEngine.preview(items: items, spec: templateSpec)
        #expect(templatePlan.items.map(\.proposedName) == [
            "shot_001_alpha.txt",
            "shot_003_beta.txt",
            "shot_005_gamma.txt"
        ])
    }

    @Test("Case transform covers all case styles")
    func caseTransforms() {
        #expect(BatchRenameEngine.applyCaseTransform(.lowercase, to: "HelloWorld") == "helloworld")
        #expect(BatchRenameEngine.applyCaseTransform(.uppercase, to: "HelloWorld") == "HELLOWORLD")
        #expect(BatchRenameEngine.applyCaseTransform(.capitalized, to: "hELLO world") == "Hello world")
        #expect(BatchRenameEngine.applyCaseTransform(.camelCase, to: "user_profile-card item") == "userProfileCardItem")
        #expect(BatchRenameEngine.applyCaseTransform(.snakeCase, to: "HTTPServerConfig") == "http_server_config")
        #expect(BatchRenameEngine.applyCaseTransform(.kebabCase, to: "myAwesomeFile Name") == "my-awesome-file-name")
    }

    @Test("Date tokens expand modified and created timestamps deterministically")
    func dateTokensExpansion() throws {
        var utcCal = Calendar(identifier: .gregorian)
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        utcCal.timeZone = utc
        let modDate = try #require(utcCal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 9, minute: 5, second: 7)))
        let createdDate = try #require(utcCal.date(from: DateComponents(year: 2024, month: 3, day: 8, hour: 14, minute: 30, second: 0)))

        let item = makeItem(name: "notes.md", createdAt: createdDate, modifiedAt: modDate)

        let modSpec = BatchRenameSpec(
            prefix: "{YYYY}-{MM}-{DD}_",
            suffix: "_{HH}{mm}{ss}",
            enableDateTokens: true,
            dateTokenSource: .modifiedDate
        )
        let modPlan = BatchRenameEngine.preview(items: [item], spec: modSpec, timeZone: utc)
        #expect(modPlan.items.first?.proposedName == "2026-11-25_notes_090507.md")

        let createdSpec = BatchRenameSpec(
            enableDateTokens: true,
            dateTokenSource: .createdDate,
            customTemplate: "{date}_{name}"
        )
        let createdPlan = BatchRenameEngine.preview(items: [item], spec: createdSpec, timeZone: utc)
        #expect(createdPlan.items.first?.proposedName == "2024-03-08_notes.md")
    }

    @Test("Collision detection catches intra-batch duplicates and case-insensitive collisions")
    func intraBatchAndCaseInsensitiveCollisions() {
        let items = [
            makeItem(name: "a.txt"),
            makeItem(name: "b.txt")
        ]

        let dupPlan = BatchRenameEngine.preview(items: items, spec: BatchRenameSpec(customTemplate: "same"))
        #expect(dupPlan.hasConflicts)
        #expect(!dupPlan.canExecute)
        #expect(dupPlan.conflictCount == 2)

        let caseItems = [
            makeItem(name: "Report_1.txt"),
            makeItem(name: "report_2.txt")
        ]
        let caseSpec = BatchRenameSpec(findText: #"_\d+"#, replaceText: "", useRegex: true)
        let casePlan = BatchRenameEngine.preview(items: caseItems, spec: caseSpec, caseInsensitiveComparison: true)
        #expect(casePlan.hasConflicts)
        #expect(!casePlan.canExecute)
    }

    @Test("External sibling collisions are caught while cyclic swaps are allowed")
    func externalSiblingCollisionAndCyclicSwapAllowed() {
        let items = [
            makeItem(name: "a.txt"),
            makeItem(name: "b.txt")
        ]

        let externalPlan = BatchRenameEngine.preview(
            items: [makeItem(name: "a.txt")],
            spec: BatchRenameSpec(customTemplate: "existing"),
            existingSiblingNames: ["a.txt", "existing.txt"]
        )
        #expect(externalPlan.items.first?.status == .existsOnDisk)
        #expect(!externalPlan.canExecute)

        let swapRules: [BatchRenameRule] = [
            .regexReplace(pattern: "^a$", template: "__TMP__"),
            .regexReplace(pattern: "^b$", template: "a"),
            .regexReplace(pattern: "^__TMP__$", template: "b")
        ]
        let swapPlan = BatchRenameEngine.preview(
            items: items,
            rules: swapRules,
            existingSiblingNames: ["a.txt", "b.txt"]
        )
        #expect(!swapPlan.hasConflicts)
        #expect(swapPlan.canExecute)
        #expect(swapPlan.items.map(\.proposedName) == ["b.txt", "a.txt"])
    }

    @Test("Invalid filenames containing slash are rejected")
    func invalidFilenameDetection() {
        let items = [makeItem(name: "ok.txt")]
        let slashPlan = BatchRenameEngine.preview(items: items, spec: BatchRenameSpec(prefix: "bad/name_"))
        #expect(!slashPlan.canExecute)
        if case .invalidName = slashPlan.items[0].status {
            // Expected
        } else {
            Issue.record("Expected invalidName status, got \(slashPlan.items[0].status)")
        }
    }

    @Test("Atomic disk execution handles cyclic swaps, APFS case-only renames, and Undo/Redo")
    @MainActor
    func atomicExecutionCyclicSwapCaseOnlyAndUndoRedo() async throws {
        let itemA = try createDiskFile("a.txt", content: "content-A")
        let itemB = try createDiskFile("b.txt", content: "content-B")
        let itemCase = try createDiskFile("readme.md", content: "content-MD")

        let undoManager = UndoTransactionManager(router: .shared)

        // 1. Cyclic swap a.txt <-> b.txt on real disk
        let swapRules: [BatchRenameRule] = [
            .regexReplace(pattern: "^a$", template: "__SWAP__"),
            .regexReplace(pattern: "^b$", template: "a"),
            .regexReplace(pattern: "^__SWAP__$", template: "b")
        ]
        let swapPlan = await BatchRenameEngine.previewCheckingDisk(items: [itemA, itemB], rules: swapRules)
        #expect(swapPlan.canExecute)

        let executedPairs = try await BatchRenameEngine.execute(plan: swapPlan, undoManager: undoManager)
        #expect(executedPairs.count == 2)
        #expect(try String(contentsOf: tempDir.appendingPathComponent("a.txt"), encoding: .utf8) == "content-B")
        #expect(try String(contentsOf: tempDir.appendingPathComponent("b.txt"), encoding: .utf8) == "content-A")
        #expect(undoManager.canUndo)

        // Undo restores original contents
        _ = try await undoManager.undo()
        #expect(try String(contentsOf: tempDir.appendingPathComponent("a.txt"), encoding: .utf8) == "content-A")
        #expect(try String(contentsOf: tempDir.appendingPathComponent("b.txt"), encoding: .utf8) == "content-B")
        #expect(undoManager.canRedo)

        // Redo re-swaps cleanly
        _ = try await undoManager.redo()
        #expect(try String(contentsOf: tempDir.appendingPathComponent("a.txt"), encoding: .utf8) == "content-B")
        #expect(try String(contentsOf: tempDir.appendingPathComponent("b.txt"), encoding: .utf8) == "content-A")

        // 2. Case-only rename on APFS (`readme.md` -> `README.md`)
        let caseSpec = BatchRenameSpec(caseTransform: .uppercase)
        let casePlan = await BatchRenameEngine.previewCheckingDisk(items: [itemCase], spec: caseSpec)
        #expect(casePlan.canExecute)
        _ = try await BatchRenameEngine.execute(plan: casePlan, undoManager: undoManager)

        let diskNames = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(diskNames.contains("README.md"))
        #expect(try String(contentsOf: tempDir.appendingPathComponent("README.md"), encoding: .utf8) == "content-MD")

        // Undo case-only rename
        _ = try await undoManager.undo()
        let restoredNames = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(restoredNames.contains("readme.md"))
    }
}

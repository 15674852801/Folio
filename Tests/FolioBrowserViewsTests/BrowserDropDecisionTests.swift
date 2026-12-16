import Foundation
import Testing
import FolioCore
@testable import FolioBrowserViews

// MARK: - Batch 3 / Item 2: drag & drop copy-vs-move decision
//
// Views must never decide copy/move from a screen-time `isCopy` guess. `BrowserDropDecision`
// centralizes the safety rules; all three views expose the same resolver and call the option-aware
// `browserHandleDrop(sourceURIs:into:optionPressed:)` delegate method. The protocol extension's
// default implementation keeps legacy delegates (only implementing the `isCopy:` method) working.

@Suite("Browser drop copy/move decision (item 2)")
@MainActor
final class BrowserDropDecisionTests {

    // MARK: Fixtures

    private func makeTempDir(_ label: String = "base") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrowserDropDecisionTests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeFile(named name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    /// A same-volume source file + destination folder pair inside `base`.
    private func sameVolumePair(in base: URL) throws -> (source: FileURI, destination: FileURI) {
        let srcDir = base.appendingPathComponent("src", isDirectory: true)
        let destDir = base.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let fileURL = try makeFile(named: "a.txt", in: srcDir)
        return (FileURI.fileURL(fileURL), FileURI.fileURL(destDir))
    }

    private let remoteSource = FileURI.remote(scheme: .webdav, host: "srv", path: "/work/a.txt")
    private let remoteDestination = FileURI.remote(scheme: .webdav, host: "srv", path: "/dest")

    // MARK: Rules

    @Test("same-volume local drop with writable destination and no Option resolves to move")
    func sameVolumeMove() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)

        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: true
            ) == .move
        )
        #expect(BrowserDropDecision.isSameLocalVolume(pair.source, pair.destination))
    }

    @Test("R4-06: SFTP sources always resolve to a non-destructive copy, even for same-host destinations")
    func sftpSourcesAlwaysCopy() {
        let sftpSource = FileURI.remote(scheme: .sftp, host: "sftp-host", path: "/work/a.txt")
        let sftpDestination = FileURI.remote(scheme: .sftp, host: "sftp-host", path: "/dest")
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [sftpSource],
                destinationURI: sftpDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
        let localDestination = FileURI.fileURL(FileManager.default.temporaryDirectory)
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [sftpSource],
                destinationURI: localDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("Option forces copy even for a same-volume local drop")
    func optionForcesCopy() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)

        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source],
                destinationURI: pair.destination,
                optionPressed: true,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("non-writable destination forces copy")
    func nonWritableDestinationForcesCopy() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)

        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: false
            ) == .copy
        )
    }

    @Test("archive source or archive destination always forces copy")
    func archiveForcesCopy() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)
        let archiveSource = FileURI.archive(filePath: base.appendingPathComponent("demo.zip").path, innerPath: "readme.txt")
        #expect(archiveSource.isArchive)

        // Read-only archive entry -> local folder.
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [archiveSource],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
        // Local file -> archive location (scheme mismatch / read-only).
        let archiveDestination = FileURI.archive(filePath: base.appendingPathComponent("demo.zip").path, innerPath: "inbox")
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source],
                destinationURI: archiveDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("cross-protocol drops always resolve to copy")
    func crossProtocolForcesCopy() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)

        // local -> remote
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source],
                destinationURI: remoteDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
        // remote -> local
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [remoteSource],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
        // remote sftp -> remote smb
        let smbDestination = FileURI.remote(scheme: .smb, host: "srv", path: "/dest")
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [remoteSource],
                destinationURI: smbDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("local sources on different volumes resolve to copy (compared by st_dev)")
    func differentLocalVolumeForcesCopy() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let dest = try sameVolumePair(in: base).destination

        // `/dev/null` lives on a different device (devfs) than the temp directory volume.
        let devSource = FileURI.file("/dev/null")
        #expect(FileManager.default.fileExists(atPath: "/dev/null"))
        #expect(!BrowserDropDecision.isSameLocalVolume(devSource, dest))
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [devSource],
                destinationURI: dest,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("failed stat is treated as a different volume and degrades to copy")
    func statFailureDegradesToCopy() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)
        let missingSource = FileURI.file(base.appendingPathComponent("does-not-exist-\(UUID().uuidString)").path)

        #expect(!BrowserDropDecision.isSameLocalVolume(missingSource, pair.destination))
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [missingSource],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("remote drop moves only for the same scheme and host; different host copies")
    func remoteHostRule() {
        // Same scheme + same host -> in-place move.
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [remoteSource],
                destinationURI: remoteDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .move
        )
        // Same scheme + different host -> copy (different connection / file system).
        let otherHostDestination = FileURI.remote(scheme: .webdav, host: "other-srv", path: "/dest")
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [remoteSource],
                destinationURI: otherHostDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
        // Host comparison is case-insensitive.
        let upperHostDestination = FileURI.remote(scheme: .webdav, host: "SRV", path: "/dest")
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [remoteSource],
                destinationURI: upperHostDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .move
        )
        // Remote source with missing host cannot prove same connection -> copy.
        let hostlessSource = FileURI(rawValue: "sftp:///a.txt")
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [hostlessSource],
                destinationURI: remoteDestination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("a mixed batch that requires copy makes the whole operation a copy")
    func mixedBatch() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)
        let secondLocalURL = try makeFile(named: "b.txt", in: base.appendingPathComponent("src"))
        let secondLocal = FileURI.fileURL(secondLocalURL)
        let archiveSource = FileURI.archive(filePath: base.appendingPathComponent("demo.zip").path, innerPath: "a.txt")

        // All same-volume local sources -> move.
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source, secondLocal],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: true
            ) == .move
        )
        // One archive source in the batch -> whole batch copies.
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source, archiveSource],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
        // One source on another volume in the batch -> whole batch copies.
        let devSource = FileURI.file("/dev/null")
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [pair.source, devSource],
                destinationURI: pair.destination,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    @Test("empty drop source list falls back to copy")
    func emptyBatch() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let dest = FileURI.fileURL(base)
        #expect(
            BrowserDropDecision.operation(
                sourceURIs: [],
                destinationURI: dest,
                optionPressed: false,
                destinationWritable: true
            ) == .copy
        )
    }

    // MARK: Validation helpers

    @Test("isValidDrop(operation:) matches the legacy isCopy: variant and rejects no-op moves")
    func validationMatchesOperation() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)
        let parentOfSource = pair.source.deletingLastPathComponent

        // Dropping a file into its own parent: a move is a no-op and invalid; a copy is allowed.
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [pair.source], into: parentOfSource, isCopy: false))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [pair.source], into: parentOfSource, operation: .move))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [pair.source], into: parentOfSource, isCopy: true))
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [pair.source], into: parentOfSource, operation: .copy))

        // Normal sibling-folder move.
        #expect(BrowserFormatters.isValidDrop(sourceURIs: [pair.source], into: pair.destination, operation: .move))

        // Self-drop and drop-into-own-descendant are invalid even as copies.
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [pair.destination], into: pair.destination, operation: .copy))
        let descendant = FileURI.file(base.appendingPathComponent("dest/nested").path)
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [pair.destination], into: descendant, isCopy: true))
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [pair.destination], into: descendant, operation: .copy))

        // Empty sources are never a valid drop.
        #expect(!BrowserFormatters.isValidDrop(sourceURIs: [], into: pair.destination, operation: .copy))
    }

    @Test("destinationIsWritable reflects provider capability and local directory writability")
    func destinationWritabilityProbe() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let router = VFSRouter(registerDefaults: true)

        #expect(BrowserDropDecision.destinationIsWritable(FileURI.fileURL(base), using: router))
        let missing = FileURI.file(base.appendingPathComponent("missing-dir").path)
        #expect(!BrowserDropDecision.destinationIsWritable(missing, using: router))

        // Archive provider is read-only.
        let archiveDestination = FileURI.archive(
            filePath: base.appendingPathComponent("demo.zip").path,
            innerPath: "inbox"
        )
        #expect(!BrowserDropDecision.destinationIsWritable(archiveDestination, using: router))

        // An unregistered scheme has no write capability.
        let emptyRouter = VFSRouter(registerDefaults: false)
        #expect(!BrowserDropDecision.destinationIsWritable(FileURI.fileURL(base), using: emptyRouter))
    }

    // MARK: Cross-view consistency

    @Test("all three views resolve identical drop operations for the same inputs")
    func crossViewConsistency() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)
        let secondLocal = FileURI.fileURL(try makeFile(named: "b.txt", in: base.appendingPathComponent("src")))
        let archiveSource = FileURI.archive(filePath: base.appendingPathComponent("demo.zip").path, innerPath: "a.txt")
        let archiveDestination = FileURI.archive(filePath: base.appendingPathComponent("demo.zip").path, innerPath: "inbox")
        let devSource = FileURI.file("/dev/null")
        let otherHostDestination = FileURI.remote(scheme: .webdav, host: "other-srv", path: "/dest")

        struct Case {
            let name: String
            let sources: [FileURI]
            let destination: FileURI
            let option: Bool
            let writable: Bool
            let expected: BrowserDropOperation
        }

        let cases: [Case] = [
            Case(name: "same-volume move", sources: [pair.source], destination: pair.destination, option: false, writable: true, expected: .move),
            Case(name: "option copy", sources: [pair.source], destination: pair.destination, option: true, writable: true, expected: .copy),
            Case(name: "non-writable copy", sources: [pair.source], destination: pair.destination, option: false, writable: false, expected: .copy),
            Case(name: "archive source copy", sources: [archiveSource], destination: pair.destination, option: false, writable: true, expected: .copy),
            Case(name: "archive destination copy", sources: [pair.source], destination: archiveDestination, option: false, writable: true, expected: .copy),
            Case(name: "different volume copy", sources: [devSource], destination: pair.destination, option: false, writable: true, expected: .copy),
            Case(name: "remote same host move", sources: [remoteSource], destination: remoteDestination, option: false, writable: true, expected: .move),
            Case(name: "remote other host copy", sources: [remoteSource], destination: otherHostDestination, option: false, writable: true, expected: .copy),
            Case(name: "mixed local move", sources: [pair.source, secondLocal], destination: pair.destination, option: false, writable: true, expected: .move),
            Case(name: "mixed archive copy", sources: [pair.source, archiveSource], destination: pair.destination, option: false, writable: true, expected: .copy)
        ]

        for testCase in cases {
            let declared = BrowserDropDecision.operation(
                sourceURIs: testCase.sources,
                destinationURI: testCase.destination,
                optionPressed: testCase.option,
                destinationWritable: testCase.writable
            )
            #expect(declared == testCase.expected, "\(testCase.name): BrowserDropDecision")

            let list = HierarchicalListView.resolveDropOperation(
                sourceURIs: testCase.sources,
                destinationURI: testCase.destination,
                optionPressed: testCase.option,
                destinationWritable: testCase.writable
            )
            let grid = IconGridView.resolveDropOperation(
                sourceURIs: testCase.sources,
                destinationURI: testCase.destination,
                optionPressed: testCase.option,
                destinationWritable: testCase.writable
            )
            let columns = MillerColumnsView.resolveDropOperation(
                sourceURIs: testCase.sources,
                destinationURI: testCase.destination,
                optionPressed: testCase.option,
                destinationWritable: testCase.writable
            )
            #expect(list == testCase.expected, "\(testCase.name): list view")
            #expect(grid == testCase.expected, "\(testCase.name): grid view")
            #expect(columns == testCase.expected, "\(testCase.name): Miller view")
            #expect(list == grid && grid == columns, "\(testCase.name): views disagree")
        }
    }

    // MARK: Legacy delegate compatibility

    @MainActor
    private final class LegacyDropDelegate: BrowserActionDelegate {
        var availableTerminals: [ExternalToolDescriptor] = []
        var availableEditors: [ExternalToolDescriptor] = []
        var canPaste: Bool = false
        var isReadOnlyDirectory: Bool = false

        private(set) var legacyCalls: [(sourceURIs: [FileURI], destinationURI: FileURI, isCopy: Bool)] = []

        func browserDidFocusPane() {}
        func browserDidSelect(items: [FileItem]) {}
        func browserOpen(item: FileItem) {}
        func browserOpen(items: [FileItem], withApplication appURL: URL) {}
        func browserOpenInNewTab(uri: FileURI) {}
        func browserOpenInOtherPane(uri: FileURI) {}
        func browserBrowseArchive(item: FileItem) {}
        func browserCopyAbsolutePath(items: [FileItem], shellEscaped: Bool) {}
        func browserOpenInTerminal(directoryURI: FileURI, tool: ExternalToolDescriptor?) {}
        func browserOpenInEditor(items: [FileItem], tool: ExternalToolDescriptor?) {}
        func browserCreateNewFolder(in parentURI: FileURI) {}
        func browserCreateNewFile(in parentURI: FileURI, template: NewFileTemplateKind) {}
        func browserCut(items: [FileItem]) {}
        func browserCopy(items: [FileItem]) {}
        func browserPaste(into destinationURI: FileURI) {}
        func browserDuplicate(items: [FileItem]) {}
        func browserTrash(items: [FileItem]) {}
        func browserDeletePermanently(items: [FileItem]) {}
        func browserRename(item: FileItem, to newName: String) {}
        func browserRequestBatchRename(items: [FileItem]) {}
        func browserQuickLook(items: [FileItem]) {}
        func browserShowInspector(for item: FileItem) {}
        func browserCompressToZIP(items: [FileItem], destinationDirectory: FileURI) {}
        func browserExtractArchive(item: FileItem, to destinationDirectory: FileURI) {}
        func browserToggleTag(_ tag: TagColor, on items: [FileItem]) {}
        func browserChangeSort(field: SortField, ascending: Bool) {}
        func browserToggleTreeGuides() {}
        func browserToggleGroupByKind() {}

        // Legacy requirement only: the option-aware method must come from the default implementation.
        func browserHandleDrop(sourceURIs: [FileURI], into destinationURI: FileURI, isCopy: Bool) {
            legacyCalls.append((sourceURIs: sourceURIs, destinationURI: destinationURI, isCopy: isCopy))
        }
    }

    @Test("default option-aware delegate implementation resolves and forwards to legacy isCopy: hook")
    func defaultDelegateForwards() throws {
        let base = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: base) }
        let pair = try sameVolumePair(in: base)
        let delegate = LegacyDropDelegate()
        let archiveSource = FileURI.archive(filePath: base.appendingPathComponent("demo.zip").path, innerPath: "a.txt")

        // Same-volume local drop without Option -> resolved move -> legacy isCopy: false.
        delegate.browserHandleDrop(sourceURIs: [pair.source], into: pair.destination, optionPressed: false)
        #expect(delegate.legacyCalls.count == 1)
        #expect(delegate.legacyCalls.last?.isCopy == false)
        #expect(delegate.legacyCalls.last?.sourceURIs == [pair.source])
        #expect(delegate.legacyCalls.last?.destinationURI == pair.destination)

        // Option pressed -> copy.
        delegate.browserHandleDrop(sourceURIs: [pair.source], into: pair.destination, optionPressed: true)
        #expect(delegate.legacyCalls.last?.isCopy == true)

        // Archive source -> copy even without Option.
        delegate.browserHandleDrop(sourceURIs: [archiveSource], into: pair.destination, optionPressed: false)
        #expect(delegate.legacyCalls.last?.isCopy == true)

        // Cross-protocol -> copy.
        delegate.browserHandleDrop(sourceURIs: [pair.source], into: remoteDestination, optionPressed: false)
        #expect(delegate.legacyCalls.last?.isCopy == true)

        // The legacy method itself remains callable for old call sites.
        delegate.browserHandleDrop(sourceURIs: [pair.source], into: pair.destination, isCopy: true)
        #expect(delegate.legacyCalls.count == 5)
        #expect(delegate.legacyCalls.last?.isCopy == true)
    }
}

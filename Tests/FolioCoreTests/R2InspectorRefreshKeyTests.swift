import Foundation
import Testing
@testable import FolioCore

// MARK: - Helpers

private func makeTempRoot(_ label: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
}

private func appendInPlace(_ url: URL, bytes: Int, fill: UInt8 = 0x7E) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(repeating: fill, count: bytes))
}

private let inspectorDir = FileURI.file("/tmp/folio-r2-inspector/dir")
private let otherDir = FileURI.file("/tmp/folio-r2-inspector/other")
private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

private func makeFileItem(
    _ name: String,
    size: Int64? = 100,
    modifiedAt: Date? = baseDate,
    directory: String = "/tmp/folio-r2-inspector/dir"
) -> FileItem {
    FileItem(
        uri: FileURI.file("\(directory)/\(name)"),
        name: name,
        kind: .regularFile,
        size: size,
        modifiedAt: modifiedAt,
        typeDescription: "文件"
    )
}

// MARK: - R2-23 Inspector Refresh Key Tests

@Suite("R2 Inspector Load Key & Refresh Directive Tests")
struct R2InspectorRefreshKeyTests {
    // MARK: Key identity

    @Test("Same URI with unchanged size, modifiedAt, and refreshEpoch produces a stable key")
    func stableKeyForSameInputs() {
        let item = makeFileItem("report.txt")
        let keyA = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyB = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 0)
        #expect(keyA == keyB)
        #expect(keyA.hashValue == keyB.hashValue)
        #expect(Set([keyA, keyB]).count == 1)

        // The explicit-field initializer matches the item convenience initializer.
        let explicit = InspectorLoadKey(
            selectedURI: item.uri,
            directoryURI: inspectorDir,
            selectedSize: item.size,
            selectedModifiedAt: item.modifiedAt,
            refreshEpoch: 0
        )
        #expect(explicit == keyA)

        // Directory view (no selection) is also stable for identical inputs.
        let dirKeyA = InspectorLoadKey(item: nil, directoryURI: inspectorDir, refreshEpoch: 0)
        let dirKeyB = InspectorLoadKey(item: nil, directoryURI: inspectorDir, refreshEpoch: 0)
        #expect(dirKeyA == dirKeyB)
        #expect(dirKeyA != keyA)
    }

    @Test("Key changes for the same URI when size or modifiedAt changes")
    func keyChangesOnSameURIContentFingerprint() {
        let original = makeFileItem("report.txt", size: 100, modifiedAt: baseDate)
        let grown = makeFileItem("report.txt", size: 4096, modifiedAt: baseDate)
        let touched = makeFileItem("report.txt", size: 100, modifiedAt: baseDate.addingTimeInterval(5))
        let noSize = makeFileItem("report.txt", size: nil, modifiedAt: baseDate)

        let keyOriginal = InspectorLoadKey(item: original, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyGrown = InspectorLoadKey(item: grown, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyTouched = InspectorLoadKey(item: touched, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyNoSize = InspectorLoadKey(item: noSize, directoryURI: inspectorDir, refreshEpoch: 0)

        #expect(keyOriginal.selectedURI == keyGrown.selectedURI)
        #expect(keyGrown != keyOriginal)
        #expect(keyTouched != keyOriginal)
        #expect(keyNoSize != keyOriginal)
        #expect(Set([keyOriginal, keyGrown, keyTouched, keyNoSize]).count == 4)
    }

    @Test("Key changes for the same URI when refreshEpoch bumps")
    func keyChangesOnRefreshEpoch() {
        let item = makeFileItem("report.txt")
        let keyEpoch0 = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyEpoch1 = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 1)
        let keyEpoch2 = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 2)

        #expect(keyEpoch1 != keyEpoch0)
        #expect(keyEpoch2 != keyEpoch1)
        #expect(keyEpoch1.refreshEpoch == 1)
        #expect(keyEpoch1.selectedURI == keyEpoch0.selectedURI)
        #expect(keyEpoch1.selectedSize == keyEpoch0.selectedSize)
        #expect(keyEpoch1.selectedModifiedAt == keyEpoch0.selectedModifiedAt)
    }

    // MARK: Force refresh derivation

    @Test("requiresForceRefresh is false for the first load and for ordinary navigation")
    func noForceRefreshOnFirstLoadOrNavigation() {
        let itemA = makeFileItem("a.txt", size: 100, modifiedAt: baseDate)
        let itemB = makeFileItem("b.txt", size: 200, modifiedAt: baseDate.addingTimeInterval(10))
        let keyA = InspectorLoadKey(item: itemA, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyB = InspectorLoadKey(item: itemB, directoryURI: inspectorDir, refreshEpoch: 0)

        #expect(!keyA.requiresForceRefresh(comparedTo: nil))
        #expect(!keyA.requiresForceRefresh(comparedTo: keyA))
        // Navigating to a different URI never forces a refresh, even with different size/mtime.
        #expect(!keyB.requiresForceRefresh(comparedTo: keyA))
        // Directory navigation at the same epoch does not force either.
        let dirA = InspectorLoadKey(item: nil, directoryURI: inspectorDir, refreshEpoch: 0)
        let dirB = InspectorLoadKey(item: nil, directoryURI: otherDir, refreshEpoch: 0)
        #expect(!dirA.requiresForceRefresh(comparedTo: nil))
        #expect(!dirB.requiresForceRefresh(comparedTo: dirA))
    }

    @Test("requiresForceRefresh is true on epoch bump or same-URI content fingerprint change")
    func forceRefreshDerivedFromKeyChange() {
        let item = makeFileItem("report.txt", size: 100, modifiedAt: baseDate)
        let keyBase = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 0)

        // Epoch bump with identical selection.
        let keyEpoch = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 1)
        #expect(keyEpoch.requiresForceRefresh(comparedTo: keyBase))

        // Same URI, size changed.
        let keyGrown = InspectorLoadKey(
            item: makeFileItem("report.txt", size: 4096, modifiedAt: baseDate),
            directoryURI: inspectorDir,
            refreshEpoch: 0
        )
        #expect(keyGrown.requiresForceRefresh(comparedTo: keyBase))

        // Same URI, modifiedAt changed.
        let keyTouched = InspectorLoadKey(
            item: makeFileItem("report.txt", size: 100, modifiedAt: baseDate.addingTimeInterval(1)),
            directoryURI: inspectorDir,
            refreshEpoch: 0
        )
        #expect(keyTouched.requiresForceRefresh(comparedTo: keyBase))

        // Directory view: epoch bump forces; identical key does not.
        let dirEpoch0 = InspectorLoadKey(item: nil, directoryURI: inspectorDir, refreshEpoch: 0)
        let dirEpoch1 = InspectorLoadKey(item: nil, directoryURI: inspectorDir, refreshEpoch: 1)
        #expect(dirEpoch1.requiresForceRefresh(comparedTo: dirEpoch0))
        #expect(!dirEpoch0.requiresForceRefresh(comparedTo: dirEpoch0))

        // A same-URI item key returned to after a refresh still sees the epoch change.
        let keyReturnedEpoch = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 1)
        #expect(keyReturnedEpoch.requiresForceRefresh(comparedTo: keyBase))
    }

    // MARK: Refresh directive

    @Test("Directory size recomputes only on a same-directory epoch refresh while active")
    func directoryRefreshDirective() {
        let dirEpoch0 = InspectorLoadKey(item: nil, directoryURI: inspectorDir, refreshEpoch: 0)
        let dirEpoch1 = InspectorLoadKey(item: nil, directoryURI: inspectorDir, refreshEpoch: 1)

        // Same directory, epoch bumped, directory size was displayed/computing: force + recompute.
        let active = dirEpoch1.refreshDirective(comparedTo: dirEpoch0, wasDirectorySizeActive: true)
        #expect(active.forceSizeRefresh)
        #expect(active.recomputeDirectorySize)

        // Same directory, epoch bumped, nothing was displayed: force the cache bypass, no auto
        // recompute (the manual "计算目录大小" button remains).
        let inactive = dirEpoch1.refreshDirective(comparedTo: dirEpoch0, wasDirectorySizeActive: false)
        #expect(inactive.forceSizeRefresh)
        #expect(!inactive.recomputeDirectorySize)

        // No epoch/key change: nothing is forced.
        let unchanged = dirEpoch1.refreshDirective(comparedTo: dirEpoch1, wasDirectorySizeActive: true)
        #expect(!unchanged.forceSizeRefresh)
        #expect(!unchanged.recomputeDirectorySize)

        // Navigation to a different directory while the epoch also changed: bypass the new
        // directory's cache, but do not auto-recompute the old directory's active size.
        let otherEpoch1 = InspectorLoadKey(item: nil, directoryURI: otherDir, refreshEpoch: 1)
        let navigated = otherEpoch1.refreshDirective(comparedTo: dirEpoch0, wasDirectorySizeActive: true)
        #expect(navigated.forceSizeRefresh)
        #expect(!navigated.recomputeDirectorySize)

        // First load never forces.
        let first = dirEpoch0.refreshDirective(comparedTo: nil, wasDirectorySizeActive: true)
        #expect(!first.forceSizeRefresh)
        #expect(!first.recomputeDirectorySize)
    }

    @Test("Item selection refreshes use forceSizeRefresh for folder size, never directory recompute")
    func itemSelectionRefreshDirective() {
        let item = makeFileItem("report.txt", size: 100, modifiedAt: baseDate)
        let keyEpoch0 = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyTouched = InspectorLoadKey(
            item: makeFileItem("report.txt", size: 100, modifiedAt: baseDate.addingTimeInterval(3)),
            directoryURI: inspectorDir,
            refreshEpoch: 0
        )

        let touched = keyTouched.refreshDirective(comparedTo: keyEpoch0, wasDirectorySizeActive: true)
        #expect(touched.forceSizeRefresh)
        #expect(!touched.recomputeDirectorySize)

        let epochBumped = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 1)
            .refreshDirective(comparedTo: keyEpoch0, wasDirectorySizeActive: true)
        #expect(epochBumped.forceSizeRefresh)
        #expect(!epochBumped.recomputeDirectorySize)

        let unchanged = keyEpoch0.refreshDirective(comparedTo: keyEpoch0, wasDirectorySizeActive: true)
        #expect(!unchanged.forceSizeRefresh)
        #expect(!unchanged.recomputeDirectorySize)
    }

    // MARK: Gate interaction

    @Test("A refresh epoch bump opens a new request generation and rejects old token results")
    func gateRejectsOldTokenAfterRefresh() {
        let item = makeFileItem("report.txt")
        let keyEpoch0 = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyEpoch1 = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 1)

        var gate = InspectorRequestGate()
        let token0 = gate.begin(
            selectedURI: keyEpoch0.selectedURI,
            directoryURI: keyEpoch0.directoryURI
        )
        #expect(gate.isCurrent(token0))

        // Key changed (same URI, epoch bump): begin a new generation before loading again.
        #expect(keyEpoch1 != keyEpoch0)
        let token1 = gate.begin(
            selectedURI: keyEpoch1.selectedURI,
            directoryURI: keyEpoch1.directoryURI
        )

        #expect(!gate.isCurrent(token0))
        #expect(gate.isCurrent(token1))
        #expect(token1.generation > token0.generation)
        // Even the identity + generation check rejects the pre-refresh token.
        #expect(!gate.isCurrent(token0, selectedURI: item.uri, directoryURI: inspectorDir))
        #expect(gate.isCurrent(token1, selectedURI: item.uri, directoryURI: inspectorDir))
    }

    @Test("A same-URI content fingerprint change also rejects the old token")
    func gateRejectsOldTokenAfterContentChange() {
        let item = makeFileItem("report.txt", size: 100, modifiedAt: baseDate)
        let keyOld = InspectorLoadKey(item: item, directoryURI: inspectorDir, refreshEpoch: 0)
        let keyNew = InspectorLoadKey(
            item: makeFileItem("report.txt", size: 4096, modifiedAt: baseDate),
            directoryURI: inspectorDir,
            refreshEpoch: 0
        )
        #expect(keyNew != keyOld)
        #expect(keyNew.requiresForceRefresh(comparedTo: keyOld))

        var gate = InspectorRequestGate()
        let tokenOld = gate.begin(selectedURI: keyOld.selectedURI, directoryURI: keyOld.directoryURI)
        let tokenNew = gate.begin(selectedURI: keyNew.selectedURI, directoryURI: keyNew.directoryURI)
        #expect(!gate.isCurrent(tokenOld))
        #expect(gate.isCurrent(tokenNew))
    }

    // MARK: Headless Inspector folder-size / directory-size flow

    @Test("Refresh epoch forces a stale same-URI folder size to recompute; old result is rejected")
    @MainActor
    func refreshEpochRecomputesFolderSize() async throws {
        let root = try makeTempRoot("R2InspectorFolderSize")
        defer { try? FileManager.default.removeItem(at: root) }

        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let deep = folder.appendingPathComponent("deep", isDirectory: true)
        try makeDirectory(deep)
        let file = deep.appendingPathComponent("data.bin")
        try Data(repeating: 0x22, count: 16 * 1024).write(to: file)

        let directoryURI = FileURI.file(folder.path)
        let calculator = FolderSizeCalculator()
        var gate = InspectorRequestGate()

        // Load 1 (epoch 0): no previous key, so no forced refresh; the cache is empty -> compute.
        let item0 = try #require(LocalFileProvider.buildFileItem(from: folder))
        let key0 = InspectorLoadKey(item: item0, directoryURI: directoryURI, refreshEpoch: 0)
        let token0 = gate.begin(selectedURI: key0.selectedURI, directoryURI: key0.directoryURI)
        let directive0 = key0.refreshDirective(comparedTo: nil, wasDirectorySizeActive: false)
        #expect(!directive0.forceSizeRefresh)

        var displayedFolderSize: Int64?
        if let cached = await calculator.cachedSize(for: item0.uri, forceRefresh: directive0.forceSizeRefresh) {
            displayedFolderSize = cached
        } else {
            displayedFolderSize = try? await calculator.size(for: item0.uri, forceRefresh: directive0.forceSizeRefresh)
        }
        let size0 = try #require(displayedFolderSize)
        #expect(gate.isCurrent(token0))

        // Deep in-place growth: the folder's own mtime (and therefore the pane's item identity)
        // does not change. Without a refresh epoch bump the key would stay identical and the
        // stale cached size would be served forever.
        try appendInPlace(file, bytes: 64 * 1024)
        let itemUnchangedIdentity = try #require(LocalFileProvider.buildFileItem(from: folder))
        #expect(itemUnchangedIdentity.modifiedAt == item0.modifiedAt)
        #expect(itemUnchangedIdentity.size == item0.size)
        let staleKey = InspectorLoadKey(item: itemUnchangedIdentity, directoryURI: directoryURI, refreshEpoch: 0)
        #expect(staleKey == key0)
        let staleCached = await calculator.cachedSize(for: itemUnchangedIdentity.uri)
        #expect(staleCached == size0)

        // A pane refresh bumps refreshEpoch; the pane re-reports the same folder item.
        let key1 = InspectorLoadKey(item: itemUnchangedIdentity, directoryURI: directoryURI, refreshEpoch: 1)
        #expect(key1 != key0)
        #expect(key1.requiresForceRefresh(comparedTo: key0))

        let token1 = gate.begin(selectedURI: key1.selectedURI, directoryURI: key1.directoryURI)
        // The pre-refresh in-flight result must be rejected by the gate.
        var oldResultApplied = false
        if gate.isCurrent(token0) {
            displayedFolderSize = size0
            oldResultApplied = true
        }
        #expect(!oldResultApplied)
        #expect(!gate.isCurrent(token0))
        #expect(gate.isCurrent(token1))

        // The refresh directive forces the folder-size lookup to bypass and evict the cache.
        let directive1 = key1.refreshDirective(comparedTo: key0, wasDirectorySizeActive: false)
        #expect(directive1.forceSizeRefresh)
        let forcedCache = await calculator.cachedSize(for: itemUnchangedIdentity.uri, forceRefresh: directive1.forceSizeRefresh)
        #expect(forcedCache == nil)
        let recomputed = try await calculator.size(
            for: itemUnchangedIdentity.uri,
            forceRefresh: directive1.forceSizeRefresh
        )
        #expect(recomputed > size0)
        if gate.isCurrent(token1) {
            displayedFolderSize = recomputed
        }
        #expect(displayedFolderSize == recomputed)
        #expect(await calculator.cachedSize(for: itemUnchangedIdentity.uri) == recomputed)
    }

    @Test("Refresh epoch recomputes a displayed directory size with forceRefresh and a new token")
    @MainActor
    func refreshEpochRecomputesDirectorySize() async throws {
        let root = try makeTempRoot("R2InspectorDirectorySize")
        defer { try? FileManager.default.removeItem(at: root) }

        let dir = root.appendingPathComponent("dir", isDirectory: true)
        let deep = dir.appendingPathComponent("deep", isDirectory: true)
        try makeDirectory(deep)
        let file = deep.appendingPathComponent("data.bin")
        try Data(repeating: 0x33, count: 16 * 1024).write(to: file)

        let directoryURI = FileURI.file(dir.path)
        let calculator = FolderSizeCalculator()
        var gate = InspectorRequestGate()

        // Directory view at epoch 0: user computes the directory size (initial state: no cache,
        // nothing displayed yet).
        let key0 = InspectorLoadKey(item: nil, directoryURI: directoryURI, refreshEpoch: 0)
        let token0 = gate.begin(selectedURI: key0.selectedURI, directoryURI: key0.directoryURI)
        #expect(await calculator.cachedSize(for: directoryURI) == nil)
        let oldSize = try await calculator.size(for: directoryURI)
        var displayedDirectorySize: Int64? = oldSize
        #expect(gate.isCurrent(token0))

        // Deep in-place growth + refresh epoch bump while the directory size is displayed.
        try appendInPlace(file, bytes: 64 * 1024)
        let key1 = InspectorLoadKey(item: nil, directoryURI: directoryURI, refreshEpoch: 1)
        #expect(key1 != key0)

        let token1 = gate.begin(selectedURI: key1.selectedURI, directoryURI: key1.directoryURI)
        let directive = key1.refreshDirective(comparedTo: key0, wasDirectorySizeActive: displayedDirectorySize != nil)
        #expect(directive.forceSizeRefresh)
        #expect(directive.recomputeDirectorySize)

        // The old generation cannot overwrite the new one.
        var oldApplied = false
        if gate.isCurrent(token0) {
            displayedDirectorySize = oldSize
            oldApplied = true
        }
        #expect(!oldApplied)

        // Mirrors `loadCurrentDirectoryMetadata` -> `computeCurrentDirectorySize(forceRefresh: true,
        // token: token1)`.
        let recomputed = try await calculator.size(for: directoryURI, forceRefresh: directive.forceSizeRefresh)
        #expect(recomputed > oldSize)
        if gate.isCurrent(token1) {
            displayedDirectorySize = recomputed
        }
        #expect(displayedDirectorySize == recomputed)
        #expect(await calculator.cachedSize(for: directoryURI) == recomputed)

        // An epoch bump while no directory size is displayed does not auto-recompute; it only
        // bypasses/evicts the cache so a manual compute cannot serve a stale value.
        let key2 = InspectorLoadKey(item: nil, directoryURI: directoryURI, refreshEpoch: 2)
        let idleDirective = key2.refreshDirective(comparedTo: key1, wasDirectorySizeActive: false)
        #expect(idleDirective.forceSizeRefresh)
        #expect(!idleDirective.recomputeDirectorySize)
        let evicted = await calculator.cachedSize(for: directoryURI, forceRefresh: idleDirective.forceSizeRefresh)
        #expect(evicted == nil)
        let manual = try await calculator.size(for: directoryURI, forceRefresh: false)
        #expect(manual == recomputed)
    }
}

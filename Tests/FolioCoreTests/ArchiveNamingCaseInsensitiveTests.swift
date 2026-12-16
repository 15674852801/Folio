import Foundation
import Testing
@testable import FolioCore

// MARK: - ArchiveNaming R2-11 / R2-19 coverage
//
// R2-11: archive member disambiguation must account for case-insensitive destination volumes
//        (default APFS), where `A.txt` / `a.txt`, file-vs-folder prefixes and differently-cased
//        folder spellings would otherwise collide on disk.
// R2-19: disambiguation must be O(N * depth) with hash-set lookups (no full-list prefix scan) so
//        large archives disambiguate in linear time, and must honor cooperative cancellation.
//
// Tests cover: file-file folded collisions, file-vs-directory folded prefix conflicts, folder
// case merging, explicit directory canonicalization/duplicates, symlink prefix pinning, folded
// reserved names / implicit parent prefixes, exact-case compatibility (`caseSensitive: true` and
// the default), `volumeSupportsCaseSensitiveNames`, 10k-entry performance, and cancellation.

@Suite("ArchiveNaming case-insensitive disambiguation (R2-11 / R2-19)")
struct ArchiveNamingCaseInsensitiveTests {

    // MARK: - Helpers

    /// Folded full-path key, trailing slash ignored (trailing slashes are output decoration only).
    private func foldedCore(_ path: String) -> String {
        var core = path
        while core.hasSuffix("/") { core.removeLast() }
        return ArchiveNaming.caseInsensitiveKey(core)
    }

    private func expectUniqueFoldedPaths(_ outputs: [String]) {
        let keys = outputs.map(foldedCore)
        #expect(Set(keys).count == keys.count, "folded output paths must be unique, got \(outputs)")
    }

    /// A non-directory, non-symlink member must never be a folded proper ancestor of another
    /// output; otherwise the folder implied by the child collides with the file on disk.
    private func expectNoNonDirectoryPrefixes(
        _ outputs: [String],
        directoryFlags: [Bool],
        symlinkFlags: [Bool]
    ) {
        // O(N * depth): count how many outputs need each folded proper-ancestor folder prefix,
        // then flag any non-directory, non-symlink output whose own folded path is such a prefix.
        // This mirrors the old full-list scan without an O(N^2) pair loop (important for 10k).
        let keys = outputs.map(foldedCore)
        var ancestorCounts: [String: Int] = [:]
        ancestorCounts.reserveCapacity(outputs.count * 2)
        for key in keys {
            let absolute = key.hasPrefix("/")
            let body = absolute ? String(key.dropFirst()) : key
            let parts = body.split(separator: "/").map(String.init)
            guard parts.count > 1 else { continue }
            var prefix = ""
            for position in 0..<(parts.count - 1) {
                let component = parts[position]
                if position == 0 {
                    prefix = absolute ? "/" + component : component
                } else {
                    prefix += "/" + component
                }
                ancestorCounts[prefix, default: 0] += 1
            }
        }
        for i in outputs.indices where !directoryFlags[i] && !symlinkFlags[i] {
            if let count = ancestorCounts[keys[i]], count > 0 {
                Issue.record("non-directory output \(outputs[i]) is a folded prefix of another output")
            }
        }
    }

    /// An output leaf must either keep the raw leaf spelling (folded-equal, so only folder casing
    /// or a suffix changed) or be the `disambiguatedLeaf` form of the raw leaf.
    private func expectLeafPreservedOrSuffixed(_ raw: String, _ output: String) {
        func leaf(_ path: String) -> String {
            var core = path
            while core.hasSuffix("/") { core.removeLast() }
            return (core as NSString).lastPathComponent
        }
        let rawLeaf = leaf(raw)
        let outLeaf = leaf(output)
        if ArchiveNaming.caseInsensitiveKey(rawLeaf) == ArchiveNaming.caseInsensitiveKey(outLeaf) { return }
        let split = ArchiveNaming.splitStemAndExtension(name: rawLeaf)
        let foldedOut = ArchiveNaming.caseInsensitiveKey(outLeaf)
        let foldedStem = ArchiveNaming.caseInsensitiveKey(split.stem)
        let foldedExt = ArchiveNaming.caseInsensitiveKey(split.extWithDot)
        #expect(
            foldedOut.hasPrefix(foldedStem + " (") && foldedOut.hasSuffix(foldedExt),
            "leaf \(rawLeaf) -> \(outLeaf) is neither preserved nor suffixed"
        )
    }

    private func disambiguate(
        _ paths: [String],
        dirs: [Bool]? = nil,
        syms: [Bool]? = nil,
        caseSensitive: Bool = false
    ) -> [String] {
        ArchiveNaming.disambiguatePaths(
            paths,
            directoryFlags: dirs,
            symlinkFlags: syms,
            caseSensitive: caseSensitive
        )
    }

    // MARK: - File-file folded collisions

    @Test("R2-11: file duplicates are folded; first keeps its spelling, later ones get a suffix preserving their case")
    func fileFileFoldedCollisions() {
        var out = disambiguate(["A.txt", "a.txt"], dirs: [false, false])
        #expect(out == ["A.txt", "a (2).txt"])
        expectUniqueFoldedPaths(out)

        out = disambiguate(["a.txt", "A.txt"], dirs: [false, false])
        #expect(out == ["a.txt", "A (2).txt"])

        out = disambiguate(["A.txt", "a.txt", "A.txt"], dirs: [false, false, false])
        #expect(out == ["A.txt", "a (2).txt", "A (3).txt"])

        out = disambiguate(["same.txt", "same.txt", "same.txt"], dirs: [false, false, false])
        #expect(out == ["same.txt", "same (2).txt", "same (3).txt"])

        // Spaces still distinguish names exactly, as in the exact-case behavior.
        out = disambiguate(["a.txt", " a.txt", "a.txt "], dirs: [false, false, false])
        #expect(out == ["a.txt", " a.txt", "a.txt "])

        // Compound extensions keep their whole extension in the suffix.
        out = disambiguate(["archive.tar.gz", "ARCHIVE.TAR.GZ"], dirs: [false, false])
        #expect(out == ["archive.tar.gz", "ARCHIVE (2).TAR.GZ"])
        expectUniqueFoldedPaths(out)

        // Hidden dotfiles without a second dot are treated as stem-only names.
        out = disambiguate([".gitignore", ".GITIGNORE"], dirs: [false, false])
        #expect(out == [".gitignore", ".GITIGNORE (2)"])

        // Folding is Unicode precomposed + lowercased: NFC and NFD spellings collide.
        out = disambiguate(["Café.txt", "Cafe\u{301}.txt"], dirs: [false, false])
        #expect(out == ["Café.txt", "Cafe\u{301} (2).txt"])
        #expect(ArchiveNaming.caseInsensitiveKey("Café.TXT") == "café.txt")
        #expect(ArchiveNaming.caseInsensitiveKey("Cafe\u{301}.txt") == "café.txt")

        // Deterministic for a given input order.
        let input = ["x.txt", "X.txt", "x (2).txt", "x.txt"]
        let once = disambiguate(input, dirs: [false, false, false, false])
        #expect(once == disambiguate(input, dirs: [false, false, false, false]))
        expectUniqueFoldedPaths(once)
    }

    @Test("R2-11: reserved real names are checked with folded keys so candidates cannot steal them")
    func foldedReservedNames() {
        // `FOO (2).TXT` reserves folded `foo (2).txt`, so the duplicate skips (2) and lands on (3).
        var out = disambiguate(["foo.txt", "foo.txt", "FOO (2).TXT"], dirs: [false, false, false])
        #expect(out == ["foo.txt", "foo (3).txt", "FOO (2).TXT"])
        expectUniqueFoldedPaths(out)

        // Exact-case reserved-name behavior is unchanged when the reserved spelling matches.
        out = disambiguate(["foo.txt", "foo.txt", "foo (2).txt"], dirs: [false, false, false])
        #expect(out == ["foo.txt", "foo (3).txt", "foo (2).txt"])

        // Implicit parent prefixes are reserved folded too: `a (2)/x` keeps `a (2)` free.
        out = disambiguate(["a", "a", "a (2)/x"], dirs: [false, false, false])
        #expect(out == ["a", "a (3)", "a (2)/x"])

        out = disambiguate(["x", "x", "X (2)/y"], dirs: [false, false, false])
        #expect(out == ["x", "x (3)", "X (2)/y"])

        // A candidate for an explicit directory also cannot take a folded implicit prefix.
        out = disambiguate(["Dir/", "dir/", "DIR (2)/x"], dirs: [true, true, false])
        #expect(out == ["Dir/", "Dir (3)/", "DIR (2)/x"])
        expectUniqueFoldedPaths(out)

        // A file candidate cannot steal a later real (folded) directory name.
        out = disambiguate(["a", "a", "a (2)"], dirs: [false, false, true])
        #expect(out == ["a", "a (3)", "a (2)"])
    }

    // MARK: - File vs directory prefix conflicts

    @Test("R2-11: file-vs-directory prefix conflicts are detected case-insensitively and rename the file")
    func foldedFileDirectoryPrefixConflicts() {
        // File `Foo` collides with the folder implied by `foo/bar.txt` even though the file comes
        // first: the file is renamed, the folder keeps `foo`, both members survive.
        var out = disambiguate(["Foo", "foo/bar.txt"], dirs: [false, false])
        #expect(out == ["Foo (2)", "foo/bar.txt"])
        expectNoNonDirectoryPrefixes(out, directoryFlags: [false, false], symlinkFlags: [false, false])
        expectUniqueFoldedPaths(out)

        out = disambiguate(["foo/bar.txt", "Foo"], dirs: [false, false])
        #expect(out == ["foo/bar.txt", "Foo (2)"])
        expectNoNonDirectoryPrefixes(out, directoryFlags: [false, false], symlinkFlags: [false, false])

        // The renamed file never steals a reserved raw name.
        out = disambiguate(["Foo", "foo/bar.txt", "Foo (2)"], dirs: [false, false, false])
        #expect(out == ["Foo (3)", "foo/bar.txt", "Foo (2)"])

        // Deeper path: the folder spelling is first-seen (`p/Foo`), the conflicting file moves.
        out = disambiguate(["p/Foo/Bar", "p/foo/bar/x"], dirs: [false, false])
        #expect(out == ["p/Foo/Bar (2)", "p/Foo/bar/x"])
        expectNoNonDirectoryPrefixes(out, directoryFlags: [false, false], symlinkFlags: [false, false])

        // Two duplicate files plus a child: both file occurrences move, folder and child stay.
        out = disambiguate(["Foo", "Foo", "Foo/x"], dirs: [false, false, false])
        #expect(out == ["Foo (2)", "Foo (3)", "Foo/x"])
        expectNoNonDirectoryPrefixes(
            out,
            directoryFlags: [false, false, false],
            symlinkFlags: [false, false, false]
        )

        // Real file first, explicit directory second, child third: the file still moves.
        out = disambiguate(["foo", "Foo/", "Foo/x"], dirs: [false, true, false])
        #expect(out == ["foo (2)", "Foo/", "Foo/x"])
    }

    // MARK: - Folder case merging

    @Test("R2-11: differently-cased folder prefixes merge onto the first-seen folder spelling")
    func folderCaseMerging() {
        var out = disambiguate(["Dir/x", "dir/y"], dirs: [false, false])
        #expect(out == ["Dir/x", "Dir/y"])
        expectUniqueFoldedPaths(out)

        out = disambiguate(["dir/x", "Dir/y"], dirs: [false, false])
        #expect(out == ["dir/x", "dir/y"])

        out = disambiguate(["Dir/a", "dir/a"], dirs: [false, false])
        #expect(out == ["Dir/a", "Dir/a (2)"])

        out = disambiguate(["dir/a", "Dir/a"], dirs: [false, false])
        #expect(out == ["dir/a", "dir/a (2)"])

        out = disambiguate(["Dir/a", "dir/a", "DIR/a"], dirs: [false, false, false])
        #expect(out == ["Dir/a", "Dir/a (2)", "Dir/a (3)"])

        // Multi-level folders merge component by component onto the first-seen spelling.
        out = disambiguate(["A/B/x", "a/b/y", "a/B/z"], dirs: [false, false, false])
        #expect(out == ["A/B/x", "A/B/y", "A/B/z"])

        // Folder identity is per parent: unrelated `P/Foo` and `Q/foo` keep their own casing.
        out = disambiguate(["P/Foo/x", "Q/foo/y"], dirs: [false, false])
        #expect(out == ["P/Foo/x", "Q/foo/y"])
    }

    // MARK: - Explicit directories

    @Test("R2-11: explicit directory members canonicalize and merge deterministically")
    func explicitDirectoryCanonicalization() {
        // Duplicate explicit directories: first spelling wins, later duplicate is canonicalized and suffixed.
        var out = disambiguate(["Dir/", "dir/"], dirs: [true, true])
        #expect(out == ["Dir/", "Dir (2)/"])
        expectUniqueFoldedPaths(out)

        out = disambiguate(["dir/", "Dir/"], dirs: [true, true])
        #expect(out == ["dir/", "dir (2)/"])

        out = disambiguate(["Dir", "dir"], dirs: [true, true])
        #expect(out == ["Dir", "Dir (2)"])

        // An explicit directory merges into a folder implied by a child (no suffix), and its
        // spelling follows the first-seen folder casing.
        out = disambiguate(["Dir/", "dir/x"], dirs: [true, false])
        #expect(out == ["Dir/", "Dir/x"])

        out = disambiguate(["dir/", "Dir/x"], dirs: [true, false])
        #expect(out == ["dir/", "dir/x"])

        out = disambiguate(["Dir/x", "dir/"], dirs: [false, true])
        #expect(out == ["Dir/x", "Dir/"])
        expectUniqueFoldedPaths(out)

        // Explicit directory vs. file with the same folded name: first-seen member keeps the name.
        out = disambiguate(["foo/", "Foo"], dirs: [true, false])
        #expect(out == ["foo/", "Foo (2)"])

        out = disambiguate(["Foo", "foo/"], dirs: [false, true])
        #expect(out == ["Foo", "foo (2)/"])

        // A second explicit directory for a folder that already has a child still gets a suffix.
        out = disambiguate(["foo/", "foo/x", "foo/"], dirs: [true, false, true])
        #expect(out == ["foo/", "foo/x", "foo (2)/"])

        out = disambiguate(["Dir/", "dir/x", "dir/"], dirs: [true, false, true])
        #expect(out == ["Dir/", "Dir/x", "Dir (2)/"])

        // File first, directory + child later: the file moves, directory and child keep the folder.
        out = disambiguate(["foo", "Foo/", "Foo/x"], dirs: [false, true, false])
        #expect(out == ["foo (2)", "Foo/", "Foo/x"])

        // File + child + explicit directory spelled with the child's case: directory merges into
        // the child-implied folder, file moves.
        out = disambiguate(["Foo", "foo/bar.txt", "Foo/"], dirs: [false, false, true])
        #expect(out == ["Foo (2)", "foo/bar.txt", "foo/"])
        expectUniqueFoldedPaths(out)
    }

    // MARK: - Symlinks

    @Test("R2-11: symlink prefixes stay untouched and children anchor to the symlink spelling")
    func symlinkPrefixesStayUntouched() {
        // Child keeps its raw casing below the symlink but anchors to the symlink's spelling so
        // the extractor's exact-path ancestor guard still recognizes the symlink.
        var out = disambiguate(["Link", "link/child.txt"], dirs: [false, false], syms: [true, false])
        #expect(out == ["Link", "Link/child.txt"])
        #expect(ArchiveNaming.caseInsensitiveKey(out[1]).hasPrefix(ArchiveNaming.caseInsensitiveKey(out[0]) + "/"))

        out = disambiguate(["link/child.txt", "Link"], dirs: [false, false], syms: [false, true])
        #expect(out == ["Link/child.txt", "Link"])

        out = disambiguate(["link", "link/child.txt"], dirs: [false, false], syms: [true, false])
        #expect(out == ["link", "link/child.txt"])

        // A non-symlink member at the symlink's folded path is renamed away: the symlink keeps
        // the prefix untouched (zip-slip safety).
        out = disambiguate(["link/", "Link", "link/x"], dirs: [true, false, false], syms: [false, true, false])
        #expect(out == ["link (2)/", "Link", "Link/x"])
        expectUniqueFoldedPaths(out)

        // A file/folder sharing a folded name with a symlink that has no descendants still
        // disambiguates by first-seen.
        out = disambiguate(["Link", "link"], dirs: [false, false], syms: [true, false])
        #expect(out == ["Link", "link (2)"])

        out = disambiguate(["link", "Link"], dirs: [false, false], syms: [false, true])
        #expect(out == ["link", "Link (2)"])

        out = disambiguate(["Link", "link/"], dirs: [false, true], syms: [true, false])
        #expect(out == ["Link", "link (2)/"])

        out = disambiguate(["link/", "Link"], dirs: [true, false], syms: [false, true])
        #expect(out == ["link/", "Link (2)"])

        // Nested symlinks anchor to their nearest symlink ancestor.
        out = disambiguate(["a", "A/B", "a/b/c"], dirs: [false, false, false], syms: [true, true, false])
        #expect(out == ["a", "a/B", "a/B/c"])

        // Intermediate folders below the symlink follow first-seen folder casing; the symlink
        // prefix itself is untouched.
        out = disambiguate(
            ["Link", "link/Sub/x", "LINK/sub/y"],
            dirs: [false, false, false],
            syms: [true, false, false]
        )
        #expect(out == ["Link", "Link/Sub/x", "Link/Sub/y"])
        expectUniqueFoldedPaths(out)

        // Symlink leaf itself is never case-canonicalized (duplicates still get a suffix).
        out = disambiguate(["Foo", "foo/bar.txt", "Foo"], dirs: [false, false, false])
        #expect(out == ["Foo (2)", "foo/bar.txt", "Foo (3)"])
    }

    // MARK: - Case-sensitive compatibility

    @Test("caseSensitive: true (and the default) preserves distinct-case names and historical results")
    func caseSensitivePreservesDistinctCaseNames() {
        // Different-case names remain distinct on a case-sensitive destination.
        #expect(disambiguate(["A.txt", "a.txt"], dirs: [false, false], caseSensitive: true) == ["A.txt", "a.txt"])
        #expect(disambiguate(["Dir/x", "dir/y"], dirs: [false, false], caseSensitive: true) == ["Dir/x", "dir/y"])
        #expect(disambiguate(["Dir/a", "dir/a"], dirs: [false, false], caseSensitive: true) == ["Dir/a", "dir/a"])
        #expect(disambiguate(["Dir/", "dir/"], dirs: [true, true], caseSensitive: true) == ["Dir/", "dir/"])
        #expect(disambiguate(["Foo", "foo/bar.txt"], dirs: [false, false], caseSensitive: true) == ["Foo", "foo/bar.txt"])
        // Exact-case prefix conflicts still use the exact raw prefix: the third member `foo` (file)
        // is a prefix of `foo/bar.txt` (folder `foo` implied), so it is the one that moves.
        #expect(disambiguate(["Foo", "foo/bar.txt", "foo"], dirs: [false, false, false], caseSensitive: true)
            == ["Foo", "foo/bar.txt", "foo (2)"])

        // Exact duplicate paths still disambiguate exactly as before.
        #expect(disambiguate(["foo.txt", "foo.txt", "foo (2).txt"], dirs: [false, false, false], caseSensitive: true)
            == ["foo.txt", "foo (3).txt", "foo (2).txt"])
        #expect(disambiguate(["d/", "d/"], dirs: [false, false], caseSensitive: true) == ["d (2)/", "d (3)/"])
        #expect(disambiguate(["same.txt", "same.txt", "same.txt", "same.txt"], dirs: [false, false, false, false], caseSensitive: true)
            == ["same.txt", "same (2).txt", "same (3).txt", "same (4).txt"])

        // Exact-case prefix conflicts still rename the file member.
        #expect(disambiguate(["x", "x/y.txt"], dirs: [false, false], caseSensitive: true) == ["x (2)", "x/y.txt"])
        #expect(disambiguate(["x", "x/y.txt", "x (2)"], dirs: [false, false, false], caseSensitive: true)
            == ["x (3)", "x/y.txt", "x (2)"])
        #expect(disambiguate(["link", "link/child"], dirs: [false, false], syms: [true, false], caseSensitive: true)
            == ["link", "link/child"])

        // The default parameter is exact-case: omit `caseSensitive` on ArchiveNaming directly.
        let paths = ["Dir/x", "dir/y", "Foo", "foo/bar.txt"]
        let dirs = [false, false, false, false]
        let explicitCaseSensitive = ArchiveNaming.disambiguatePaths(
            paths,
            directoryFlags: dirs,
            caseSensitive: true
        )
        #expect(ArchiveNaming.disambiguatePaths(paths, directoryFlags: dirs) == explicitCaseSensitive)
        #expect(explicitCaseSensitive == ["Dir/x", "dir/y", "Foo", "foo/bar.txt"])
        #expect(disambiguate(paths, dirs: dirs, caseSensitive: false) == ["Dir/x", "Dir/y", "Foo (2)", "foo/bar.txt"])

        // Historical simple overload (no directory flags, exact-case, same-path collisions only).
        #expect(ArchiveNaming.disambiguatePaths(["A.txt", "a.txt"]) == ["A.txt", "a.txt"])
        #expect(ArchiveNaming.disambiguatePaths(["foo.txt", "foo.txt", "foo (2).txt"])
            == ["foo.txt", "foo (3).txt", "foo (2).txt"])
        #expect(ArchiveNaming.disambiguatePaths(["d/", "d/"]) == ["d/", "d (2)/"])
        #expect(ArchiveNaming.disambiguatePaths(["x", "x/y.txt"]) == ["x", "x/y.txt"])
        #expect(ArchiveNaming.disambiguatePaths(["a.txt", " a.txt", "a.txt "]) == ["a.txt", " a.txt", "a.txt "])
        #expect(ArchiveNaming.disambiguatePaths(["dup.txt", "dup.txt"]) == ["dup.txt", "dup (2).txt"])
    }

    // MARK: - Volume probe

    @Test("volumeSupportsCaseSensitiveNames: existing volume, missing descendants and unknown fallback")
    func volumeSupportsCaseSensitiveNamesProbe() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArchiveNamingVolumeProbe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let expectedValue = try base.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames
        guard let expected = expectedValue else {
            Issue.record("volumeSupportsCaseSensitiveNamesKey unavailable for test volume")
            return
        }
        // Existing destination directory resolves to its volume's setting.
        #expect(ArchiveNaming.volumeSupportsCaseSensitiveNames(for: base) == expected)

        // A not-yet-created extraction destination walks up to an existing ancestor on the same
        // volume (the destination folder is normally created after the case check).
        let missingDestination = base
            .appendingPathComponent("does-not-exist", isDirectory: true)
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent("dest", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: missingDestination.path))
        #expect(ArchiveNaming.volumeSupportsCaseSensitiveNames(for: missingDestination) == expected)

        // Root resolves directly.
        let root = URL(fileURLWithPath: "/")
        let rootExpectedValue = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames
        guard let rootExpected = rootExpectedValue else {
            Issue.record("volumeSupportsCaseSensitiveNamesKey unavailable for root volume")
            return
        }
        #expect(ArchiveNaming.volumeSupportsCaseSensitiveNames(for: root) == rootExpected)

        // Non-file URLs are unknown -> conservative `true` (never fold case unless known).
        #expect(ArchiveNaming.volumeSupportsCaseSensitiveNames(for: URL(string: "https://example.com/archive/dest")!))
        #expect(ArchiveNaming.volumeSupportsCaseSensitiveNames(for: URL(string: "ftp://example.com/a/b")!))
    }

    // MARK: - Performance (R2-19)

    @Test("R2-19: 10,000 flat entries with collisions disambiguate in linear time")
    func tenThousandFlatEntriesPerformance() {
        // 6,750 unique + 1,000 case-variant pairs (2,000) + 500 same-name duplicates +
        // 250 reserved-name triples (750) = 10,000 members.
        let uniqueCount = 6_750
        let pairCount = 1_000
        let duplicateCount = 500
        let reservedTripleCount = 250
        let total = uniqueCount + pairCount * 2 + duplicateCount + reservedTripleCount * 3
        #expect(total == 10_000)

        var paths: [String] = []
        paths.reserveCapacity(total)
        for i in 0..<uniqueCount { paths.append("file_\(i).txt") }
        for i in 0..<pairCount {
            paths.append("Dup_\(i).txt")
            paths.append("dup_\(i).txt")
        }
        for _ in 0..<duplicateCount { paths.append("collision.txt") }
        for i in 0..<reservedTripleCount {
            paths.append("reserved_\(i).txt")
            paths.append("reserved_\(i).txt")
            paths.append("RESERVED_\(i) (2).TXT")
        }
        let dirs = [Bool](repeating: false, count: total)
        let syms = [Bool](repeating: false, count: total)

        let clock = ContinuousClock()
        var caseSensitiveOutput: [String] = []
        let caseSensitiveElapsed = clock.measure {
            caseSensitiveOutput = ArchiveNaming.disambiguatePaths(
                paths,
                directoryFlags: dirs,
                symlinkFlags: syms,
                caseSensitive: true
            )
        }
        var caseInsensitiveOutput: [String] = []
        let caseInsensitiveElapsed = clock.measure {
            caseInsensitiveOutput = ArchiveNaming.disambiguatePaths(
                paths,
                directoryFlags: dirs,
                symlinkFlags: syms,
                caseSensitive: false
            )
        }

        // Correctness: unique files untouched; folded pairs get the second-case suffix; duplicate
        // counter runs linearly to (500); reserved folded names force the (3) skip.
        #expect(caseInsensitiveOutput.count == total)
        #expect(Array(caseInsensitiveOutput[0..<uniqueCount]) == Array(paths[0..<uniqueCount]))
        let pairBase = uniqueCount
        for i in 0..<pairCount {
            #expect(caseInsensitiveOutput[pairBase + i * 2] == "Dup_\(i).txt")
            #expect(caseInsensitiveOutput[pairBase + i * 2 + 1] == "dup_\(i) (2).txt")
        }
        let duplicateBase = pairBase + pairCount * 2
        #expect(caseInsensitiveOutput[duplicateBase] == "collision.txt")
        for k in 1..<duplicateCount {
            #expect(caseInsensitiveOutput[duplicateBase + k] == "collision (\(k + 1)).txt")
        }
        let reservedBase = duplicateBase + duplicateCount
        for i in 0..<reservedTripleCount {
            #expect(caseInsensitiveOutput[reservedBase + i * 3] == "reserved_\(i).txt")
            #expect(caseInsensitiveOutput[reservedBase + i * 3 + 1] == "reserved_\(i) (3).txt")
            #expect(caseInsensitiveOutput[reservedBase + i * 3 + 2] == "RESERVED_\(i) (2).TXT")
        }
        expectUniqueFoldedPaths(caseInsensitiveOutput)

        // Exact-case mode keeps the case-variant pairs and reserved names distinct; duplicates and
        // collision counters behave the same.
        #expect(caseSensitiveOutput.count == total)
        for i in 0..<pairCount {
            #expect(caseSensitiveOutput[pairBase + i * 2] == "Dup_\(i).txt")
            #expect(caseSensitiveOutput[pairBase + i * 2 + 1] == "dup_\(i).txt")
        }
        for k in 1..<duplicateCount {
            #expect(caseSensitiveOutput[duplicateBase + k] == "collision (\(k + 1)).txt")
        }
        for i in 0..<reservedTripleCount {
            #expect(caseSensitiveOutput[reservedBase + i * 3 + 1] == "reserved_\(i) (2).txt")
            #expect(caseSensitiveOutput[reservedBase + i * 3 + 2] == "RESERVED_\(i) (2).TXT")
        }

        // Generous threshold: linear implementation measures well under 0.1s in debug builds on
        // this machine; 1.5s leaves ample headroom for loaded CI while still catching O(N^2)
        // regressions (the old per-file full-list prefix scan would blow past it at 10k members).
        let limit = 1.5
        #expect(
            seconds(caseSensitiveElapsed) < limit,
            "case-sensitive 10k disambiguation took \(seconds(caseSensitiveElapsed))s (limit \(limit)s)"
        )
        #expect(
            seconds(caseInsensitiveElapsed) < limit,
            "case-insensitive 10k disambiguation took \(seconds(caseInsensitiveElapsed))s (limit \(limit)s)"
        )
    }

    @Test("R2-19: nested entries with folded prefixes, prefix conflicts and symlink children scale linearly")
    func nestedEntriesPerformance() {
        var paths: [String] = []
        var dirs: [Bool] = []
        var syms: [Bool] = []
        func add(_ path: String, dir: Bool = false, sym: Bool = false) {
            paths.append(path)
            dirs.append(dir)
            syms.append(sym)
        }
        // 2,000: folder case pairs.
        for i in 0..<1_000 {
            add("Folder_\(i)/a.txt")
            add("folder_\(i)/A.txt")
        }
        // 2,000: file-vs-directory folded prefix conflicts.
        for i in 0..<1_000 {
            add("conflict_\(i)")
            add("conflict_\(i)/child.txt")
        }
        // 2,000: symlink + child below it.
        for i in 0..<1_000 {
            add("Link_\(i)", sym: true)
            add("link_\(i)/child.txt")
        }
        // 3,000: three-level folder case merging.
        for i in 0..<1_000 {
            add("Tree_\(i)/Sub/x")
            add("tree_\(i)/sub/y")
            add("TREE_\(i)/SUB/z")
        }
        // 1,000: flat members.
        for i in 0..<1_000 { add("flat_\(i).txt") }
        #expect(paths.count == 10_000)
        #expect(dirs.count == paths.count)
        #expect(syms.count == paths.count)

        let clock = ContinuousClock()
        var output: [String] = []
        let elapsed = clock.measure {
            output = ArchiveNaming.disambiguatePaths(
                paths,
                directoryFlags: dirs,
                symlinkFlags: syms,
                caseSensitive: false
            )
        }

        #expect(output.count == 10_000)
        expectUniqueFoldedPaths(output)
        expectNoNonDirectoryPrefixes(output, directoryFlags: dirs, symlinkFlags: syms)

        let folderBase = 0
        for i in 0..<1_000 {
            #expect(output[folderBase + i * 2] == "Folder_\(i)/a.txt")
            #expect(output[folderBase + i * 2 + 1] == "Folder_\(i)/A (2).txt")
        }
        let conflictBase = 2_000
        for i in 0..<1_000 {
            #expect(output[conflictBase + i * 2] == "conflict_\(i) (2)")
            #expect(output[conflictBase + i * 2 + 1] == "conflict_\(i)/child.txt")
        }
        let linkBase = 4_000
        for i in 0..<1_000 {
            #expect(output[linkBase + i * 2] == "Link_\(i)")
            #expect(output[linkBase + i * 2 + 1] == "Link_\(i)/child.txt")
        }
        let treeBase = 6_000
        for i in 0..<1_000 {
            #expect(output[treeBase + i * 3] == "Tree_\(i)/Sub/x")
            #expect(output[treeBase + i * 3 + 1] == "Tree_\(i)/Sub/y")
            #expect(output[treeBase + i * 3 + 2] == "Tree_\(i)/Sub/z")
        }
        let flatBase = 9_000
        for i in 0..<1_000 {
            #expect(output[flatBase + i] == "flat_\(i).txt")
        }

        let limit = 1.5
        #expect(
            seconds(elapsed) < limit,
            "nested 10k disambiguation took \(seconds(elapsed))s (limit \(limit)s)"
        )
    }

    // MARK: - Cancellation

    @Test("R2-19: cancellable disambiguation honors pre-cancelled control, Task cancellation and pause+cancel")
    func cancellableHonorsCancellation() async throws {
        // 1,200 members: 600 case-variant folder pairs, enough to cross several 256-entry checkpoints.
        let paths: [String] = (0..<600).flatMap { i in
            ["Folder_\(i)/a.txt", "folder_\(i)/A.txt"]
        }
        let dirs = [Bool](repeating: false, count: paths.count)

        // 1. Pre-cancelled ArchiveOperationControl (non-empty input).
        let cancelledControl = ArchiveOperationControl()
        cancelledControl.cancel()
        var controlError: Error?
        do {
            _ = try ArchiveNaming.disambiguatePathsCancellable(
                paths,
                directoryFlags: dirs,
                caseSensitive: false,
                control: cancelledControl
            )
        } catch {
            controlError = error
        }
        #expect(controlError is CancellationError, "cancelled control must throw CancellationError, got \(String(describing: controlError))")

        // 1b. Even an empty input checks cancellation at entry.
        var emptyError: Error?
        do {
            _ = try ArchiveNaming.disambiguatePathsCancellable(
                [],
                directoryFlags: [],
                caseSensitive: false,
                control: cancelledControl
            )
        } catch {
            emptyError = error
        }
        #expect(emptyError is CancellationError)

        // 2. A Task cancelled before the call (no control supplied): Task cancellation is observed.
        let preCancelledTask = Task<[String], Error> {
            while !Task.isCancelled { await Task.yield() }
            return try ArchiveNaming.disambiguatePathsCancellable(
                paths,
                directoryFlags: dirs,
                caseSensitive: false
            )
        }
        preCancelledTask.cancel()
        var taskError: Error?
        do {
            _ = try await preCancelledTask.value
        } catch {
            taskError = error
        }
        #expect(taskError is CancellationError, "pre-cancelled Task must throw CancellationError, got \(String(describing: taskError))")

        // 3. A paused control blocks at the first checkpoint; cancel() releases it with CancellationError.
        let pauseControl = ArchiveOperationControl()
        pauseControl.pause()
        let pausedTask = Task {
            try ArchiveNaming.disambiguatePathsCancellable(
                paths,
                directoryFlags: dirs,
                caseSensitive: false,
                control: pauseControl
            )
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(pauseControl.isPaused, "control should still be paused while the task waits at a checkpoint")
        pauseControl.cancel()
        var pauseError: Error?
        do {
            _ = try await pausedTask.value
        } catch {
            pauseError = error
        }
        #expect(pauseError is CancellationError, "cancelling a paused control must throw CancellationError, got \(String(describing: pauseError))")
        #expect(pauseControl.isCancelled)

        // 4. Uncancelled cancellable variant returns the same paths as the non-throwing variant.
        let cancellableOutput = try ArchiveNaming.disambiguatePathsCancellable(
            paths,
            directoryFlags: dirs,
            symlinkFlags: [],
            caseSensitive: false
        )
        let plainOutput = ArchiveNaming.disambiguatePaths(
            paths,
            directoryFlags: dirs,
            symlinkFlags: [],
            caseSensitive: false
        )
        #expect(cancellableOutput == plainOutput)
        #expect(cancellableOutput.count == paths.count)

        // 5. The non-throwing variant performs no cancellation checks (it delegates with no
        //    cancellation hook), so it still succeeds inside an already-cancelled Task.
        let cancelledButNonThrowing = Task<[String], Never> {
            while !Task.isCancelled { await Task.yield() }
            return ArchiveNaming.disambiguatePaths(
                paths,
                directoryFlags: dirs,
                symlinkFlags: [],
                caseSensitive: false
            )
        }
        cancelledButNonThrowing.cancel()
        let plainResult = await cancelledButNonThrowing.value
        #expect(plainResult == plainOutput)
    }

    @Test("R3-22: deterministic step hook cancels inside an ArchiveNaming preprocessing pass (no 'already finished' allowance)")
    func deterministicPreprocessingCancellation() throws {
        // 4,000 members: the third preprocessing pass runs at steps 8,001...12,000 in both
        // exact-case and folded mode. Cancelling at step 10,500 proves cancellation is observed
        // mid-preprocessing, not merely at member boundaries or after completion.
        let paths = (0..<2_000).flatMap { index in
            ["Folder_\(index)/file.txt", "folder_\(index)/other.txt"]
        }
        let dirs = [Bool](repeating: false, count: paths.count)
        let syms = [Bool](repeating: false, count: paths.count)
        let cancelStep = 10_500

        for caseSensitive in [false, true] {
            let control = ArchiveOperationControl()
            let probe = ArchiveNamingStepProbe(cancelAt: cancelStep, control: control)
            var error: Error?
            do {
                _ = try ArchiveNaming.disambiguatePathsCancellable(
                    paths,
                    directoryFlags: dirs,
                    symlinkFlags: syms,
                    caseSensitive: caseSensitive,
                    control: control,
                    onStep: { step in probe.observe(step) }
                )
            } catch let caught {
                error = caught
            }
            #expect(error is CancellationError,
                    "caseSensitive=\(caseSensitive): mid-preprocessing cancel must throw CancellationError, got \(String(describing: error))")
            #expect(probe.observed == cancelStep,
                    "caseSensitive=\(caseSensitive): hook should stop exactly at step \(cancelStep), observed \(probe.observed)")
            #expect(control.isCancelled)
        }
    }

    // MARK: - Deterministic randomized invariants

    @Test("R2-11: folded invariants hold across randomized archive orders (fixed seed)")
    func randomizedFoldedInvariants() {
        let atoms = [
            "a", "A", "b", "B", "Foo", "foo", "BAR", "bar",
            "a.txt", "A.txt", "a (2).txt", "x", "X", "Dir", "dir",
            "Sub", "sub", "data.bin", "DATA.BIN"
        ]
        var rng = ArchiveNamingLCG(seed: 0xC0FF_EE00_1234_5678)
        for iteration in 0..<300 {
            let count = 1 + Int(rng.next() % 7)
            var paths: [String] = []
            for _ in 0..<count {
                let depth = 1 + Int(rng.next() % 3)
                var comps: [String] = []
                for _ in 0..<depth { comps.append(atoms[Int(rng.next() % UInt64(atoms.count))]) }
                paths.append(comps.joined(separator: "/"))
            }
            let dirs = (0..<count).map { _ in rng.next() % 2 == 0 }
            let syms = (0..<count).map { _ in rng.next() % 5 == 0 }

            let output = ArchiveNaming.disambiguatePaths(
                paths,
                directoryFlags: dirs,
                symlinkFlags: syms,
                caseSensitive: false
            )
            #expect(output.count == count, "iteration \(iteration): count changed for \(paths)")
            expectUniqueFoldedPaths(output)
            expectNoNonDirectoryPrefixes(output, directoryFlags: dirs, symlinkFlags: syms)
            for i in output.indices {
                expectLeafPreservedOrSuffixed(paths[i], output[i])
            }

            // Folder spelling is canonical per folded folder identity.
            var parentSpelling: [String: String] = [:]
            for member in output {
                var core = member
                while core.hasSuffix("/") { core.removeLast() }
                let comps = core.split(separator: "/").map(String.init)
                guard comps.count > 1 else { continue }
                let parent = comps.dropLast().joined(separator: "/")
                let parentFolded = comps.dropLast()
                    .map { ArchiveNaming.caseInsensitiveKey($0) }
                    .joined(separator: "/")
                if let existing = parentSpelling[parentFolded] {
                    #expect(existing == parent, "iteration \(iteration): folder spelling split \(existing) vs \(parent) in \(output)")
                } else {
                    parentSpelling[parentFolded] = parent
                }
            }

            // Deterministic for the same input order.
            let again = ArchiveNaming.disambiguatePaths(
                paths,
                directoryFlags: dirs,
                symlinkFlags: syms,
                caseSensitive: false
            )
            #expect(again == output, "iteration \(iteration): non-deterministic output for \(paths)")
        }
    }
}

// MARK: - File-private helpers

private func seconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
}

/// Tiny fixed-seed LCG so the randomized invariant test is reproducible and dependency-free.
/// Thread-safe step observer used by the deterministic mid-preprocessing cancellation test.
private final class ArchiveNamingStepProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let cancelAt: Int
    private let control: ArchiveOperationControl

    init(cancelAt: Int, control: ArchiveOperationControl) {
        self.cancelAt = cancelAt
        self.control = control
    }

    var observed: Int {
        lock.withLock { count }
    }

    func observe(_ step: Int) {
        lock.withLock { count += 1 }
        if step >= cancelAt {
            control.cancel()
        }
    }
}

private struct ArchiveNamingLCG {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

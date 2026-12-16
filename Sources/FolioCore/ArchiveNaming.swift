import Foundation
import Darwin

// MARK: - Archive Destination Naming & Staged Commit

public enum ArchiveNamingError: Error, LocalizedError, Sendable {
    case destinationExists(URL)
    case moveFailed(URL, String)

    public var errorDescription: String? {
        switch self {
        case .destinationExists(let url):
            return "目标已存在：\(url.path)"
        case .moveFailed(let url, let reason):
            return "无法提交到 \(url.path)：\(reason)"
        }
    }
}

/// Deterministic, collision-free naming for archive outputs and archive member display paths.
///
/// Two suffix styles are used intentionally:
/// - Destination files/directories created by compression/extraction use Finder-style
///   `name 2.ext` (e.g. `报告 2.zip`, `archive 2`) so repeated operations never overwrite
///   an existing ZIP or user folder.
/// - Duplicate member names inside one archive are kept together with `name (2).ext`
///   (e.g. `foo (2).txt`), matching the audit's stable disambiguation example.
public enum ArchiveNaming {
    /// Splits a filename into its stem and extension, treating hidden dotfiles without a
    /// second dot and compound `.tar.*` extensions as having no/compound extension.
    public static func splitStemAndExtension(
        name: String,
        isDirectory: Bool = false
    ) -> (stem: String, extWithDot: String) {
        if isDirectory { return (name, "") }
        if name.hasPrefix(".") && !name.dropFirst().contains(".") {
            return (name, "")
        }
        let lower = name.lowercased()
        for compound in [".tar.gz", ".tar.bz2", ".tar.xz"] where lower.hasSuffix(compound) && name.count > compound.count {
            let splitIndex = name.index(name.endIndex, offsetBy: -compound.count)
            return (String(name[..<splitIndex]), String(name[splitIndex...]))
        }
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return (name, "") }
        let stem = (name as NSString).deletingPathExtension
        return (stem, ".\(ext)")
    }

    /// `foo.txt` + 2 -> `foo (2).txt`; `dir` + 2 -> `dir (2)`.
    public static func disambiguatedLeaf(_ leaf: String, counter: Int) -> String {
        let (stem, ext) = splitStemAndExtension(name: leaf, isDirectory: false)
        return "\(stem) (\(counter))\(ext)"
    }

    /// Assigns unique display/navigation paths to archive members in archive order.
    ///
    /// The first occurrence keeps its name. Later collisions receive a stable ` (N)` suffix
    /// before the extension. Candidate names never steal a raw path reserved by another entry,
    /// so a real `foo (2).txt` and a duplicate `foo.txt` both remain addressable. The function
    /// is deterministic for a given input order and is shared by the provider listing and ZIP
    /// full-extraction so both expose identical names.
    ///
    /// This convenience overload keeps the historical exact-case (`caseSensitive: true`)
    /// behaviour and resolves only same-path collisions. Use
    /// `disambiguatePaths(_:directoryFlags:symlinkFlags:caseSensitive:)` (or the cancellable
    /// variant) to pass directory/symlink flags and the destination volume's case sensitivity.
    public static func disambiguatePaths(_ paths: [String]) -> [String] {
        disambiguatePaths(paths, directoryFlags: nil, symlinkFlags: nil, caseSensitive: true)
    }

    /// Directory-aware variant used by the provider index and ZIP extraction plan.
    ///
    /// Besides same-path collisions it resolves file-vs-directory prefix conflicts (e.g. a file
    /// member `x` plus a child `x/y.txt`): the non-directory `x` is renamed to `x (2)` while the
    /// child keeps `x/y.txt` (with an implicit `x` folder), so both members survive extraction
    /// instead of the file content being replaced by a directory. `directoryFlags` must be
    /// parallel to `paths`; when omitted only same-path collisions are disambiguated.
    ///
    /// - Parameter caseSensitive: `true` (the default) preserves the historical exact-case
    ///   behaviour byte-for-byte. `false` targets a case-insensitive destination volume (e.g.
    ///   default APFS) and folds every collision/reservation check with
    ///   `caseInsensitiveKey(_:)` (precomposed, lowercased):
    ///   - `A.txt` + `a.txt` -> `A.txt` + `a (2).txt` (suffix keeps the raw leaf's case).
    ///   - file `Foo` + child `foo/bar.txt` -> file `Foo (2)` (prefix conflicts are detected
    ///     case-insensitively), folder `foo`, child `foo/bar.txt`.
    ///   - different-case directory prefixes merge onto the first-seen folder spelling:
    ///     `Dir/x` + `dir/y` -> `Dir/x` + `Dir/y`; `Dir/a` + `dir/a` -> `Dir/a` + `Dir/a (2)`.
    ///   - explicit directory members are canonicalized to the first-seen folder spelling and
    ///     suffixed deterministically when they duplicate an explicit directory; a directory
    ///     that only matches a folder implied by a child merges into that folder (`Dir/x` +
    ///     `dir/` -> `Dir/x` + `Dir/`).
    ///   - symlink paths (and any member below a symlink prefix) are never merged/renamed by
    ///     folder canonicalization or prefix conflicts; children below a symlink are anchored to
    ///     the symlink's resolved spelling so the extractor's exact-path zip-slip guard still
    ///     sees the symlink as their ancestor. A non-symlink member at a symlink prefix that has
    ///     descendants is renamed instead, so the symlink keeps the prefix untouched.
    ///   - candidate names never collide (folded) with any raw member path or any implicit
    ///     parent folder, mirroring the exact-case reserved-name guarantee.
    public static func disambiguatePaths(
        _ paths: [String],
        directoryFlags: [Bool]?,
        symlinkFlags: [Bool]? = nil,
        caseSensitive: Bool = true
    ) -> [String] {
        let flags: [Bool]? = (directoryFlags?.count == paths.count) ? directoryFlags : nil
        let symlinks: [Bool]? = (symlinkFlags?.count == paths.count) ? symlinkFlags : nil
        // The non-throwing entry point passes no cancellation hook, so the core cannot throw.
        return try! disambiguatePathsCore(
            paths,
            directoryFlags: flags,
            symlinkFlags: symlinks,
            caseSensitive: caseSensitive,
            control: nil,
            checkCancellation: false,
            onStep: nil
        )
    }

    /// Cancellation-aware variant of `disambiguatePaths(_:directoryFlags:symlinkFlags:caseSensitive:)`.
    ///
    /// Behavior and results are identical to the non-throwing variant, except that it observes
    /// cooperative cancellation in **every** preprocessing and assignment pass:
    /// `Task.checkCancellation()` and `control?.checkpoint()` are evaluated before the first
    /// member and then every 256 loop iterations, so a pre-cancelled task,
    /// `ArchiveOperationControl.cancel()` and a paused control are honored during preprocessing as
    /// well as at member boundaries. Throws `CancellationError` when cancelled (or paused-then-
    /// cancelled).
    ///
    /// - Parameter onStep: Optional deterministic observation hook. When provided it is invoked
    ///   once per loop iteration with a monotonically increasing step number and cancellation is
    ///   checked immediately after every invocation; tests can therefore cancel a control at an
    ///   arbitrary step N and assert `CancellationError`. Production callers pass `nil`, keeping
    ///   the 256-iteration checkpoint interval and zero hook overhead.
    public static func disambiguatePathsCancellable(
        _ paths: [String],
        directoryFlags: [Bool]? = nil,
        symlinkFlags: [Bool]? = nil,
        caseSensitive: Bool = true,
        control: ArchiveOperationControl? = nil,
        onStep: (@Sendable (Int) -> Void)? = nil
    ) throws -> [String] {
        let flags: [Bool]? = (directoryFlags?.count == paths.count) ? directoryFlags : nil
        let symlinks: [Bool]? = (symlinkFlags?.count == paths.count) ? symlinkFlags : nil
        return try disambiguatePathsCore(
            paths,
            directoryFlags: flags,
            symlinkFlags: symlinks,
            caseSensitive: caseSensitive,
            control: control,
            checkCancellation: true,
            onStep: onStep
        )
    }

    /// Folds a path or component for case-insensitive comparison on a case-insensitive volume.
    ///
    /// Uses full Unicode case folding (`folding(options: [.caseInsensitive])`) followed by NFC
    /// composition, matching APFS/HFS+ case-insensitive semantics for non-ASCII pairs that
    /// `lowercased()` alone misses (`ß` ↔ `SS`, `ﬁ` ↔ `fi`, `Σ` ↔ `ς`, `ſ` ↔ `s`, ...), then
    /// lowercases as a stable canonical form. APFS/HFS+ also case-folds the historic Cyrillic
    /// Extended-C letters U+1C80..U+1C88 to their modern equivalents; those nine mappings are
    /// applied explicitly because Foundation's Unicode folding does not include them.
    ///
    /// Exposed so the provider listing and ZIP extractor can compare member paths and symlink
    /// ancestors with the exact same normalization used by case-insensitive disambiguation.
    public static func caseInsensitiveKey(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
            .lowercased()
        guard folded.unicodeScalars.contains(where: { $0.value >= 0x1C80 && $0.value <= 0x1C88 }) else {
            return folded
        }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(folded.unicodeScalars.count)
        for scalar in folded.unicodeScalars {
            scalars.append(apfsLegacyCyrillicCaseFold[scalar] ?? scalar)
        }
        return String(scalars)
    }

    /// APFS/HFS+ case-folding equivalents for Cyrillic Extended-C (U+1C80..U+1C88), which
    /// Foundation's `.caseInsensitive` folding leaves unchanged.
    private static let apfsLegacyCyrillicCaseFold: [Unicode.Scalar: Unicode.Scalar] = [
        "\u{1C80}": "\u{0432}", // ᲀ -> в
        "\u{1C81}": "\u{0434}", // ᲁ -> д
        "\u{1C82}": "\u{043E}", // ᲂ -> о
        "\u{1C83}": "\u{0441}", // ᲃ -> с
        "\u{1C84}": "\u{0442}", // ᲄ -> т
        "\u{1C85}": "\u{0442}", // ᲅ -> т
        "\u{1C86}": "\u{044A}", // ᲆ -> ъ
        "\u{1C87}": "\u{0463}", // ᲇ -> ѣ
        "\u{1C88}": "\u{A64B}"  // ᲈ -> ꙋ
    ]

    /// Reports whether the volume that would host `url` supports case-sensitive names.
    ///
    /// `url` need not exist: the lookup walks up to the nearest existing ancestor (the archive
    /// destination folder is often created after this check) and reads
    /// `URLResourceKey.volumeSupportsCaseSensitiveNamesKey`. When the key cannot be read (unknown
    /// volume, non-file URL, or no existing ancestor) the conservative answer is `true` — treat
    /// names as case-sensitive so distinct-case members are never merged unless the volume is
    /// positively known to fold case.
    public static func volumeSupportsCaseSensitiveNames(for url: URL) -> Bool {
        guard url.isFileURL else { return true }
        var probe = url.standardizedFileURL
        if probe.path.isEmpty {
            probe = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        }
        while true {
            let path = probe.path
            if !path.isEmpty, fileSystemEntryExists(path) {
                if let values = try? probe.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
                   let supports = values.volumeSupportsCaseSensitiveNames {
                    return supports
                }
                // An existing ancestor on an unreadable volume: keep walking up (same volume root
                // usually answers, otherwise the unknown -> true default applies).
            }
            let parent = probe.deletingLastPathComponent()
            if parent.path == path || path == "/" { break }
            probe = parent
        }
        return true
    }

    // MARK: - Disambiguation Internals

    /// Number of members between cooperative cancellation checkpoints while disambiguating.
    private static let disambiguationCheckpointInterval = 256

    /// Identifies a leaf's suffix counter sequence. Members with the same key generate the same
    /// candidate sequence, so the next counter can be cached instead of re-probing from 2 for
    /// every duplicate (keeps heavy duplicate archives linear rather than quadratic).
    private struct CounterBaseKey: Hashable {
        let parent: String
        let leaf: String
    }

    private static func disambiguationCheckpoint(_ control: ArchiveOperationControl?) throws {
        try Task.checkCancellation()
        try control?.checkpoint()
    }

    /// Advances the per-disambiguation step counter and performs cooperative cancellation.
    ///
    /// Without an observation hook (production) cancellation is checked every
    /// `disambiguationCheckpointInterval` iterations across all preprocessing/assignment passes.
    /// With `onStep` (tests) the hook runs on every iteration and cancellation is checked
    /// immediately after it, allowing deterministic mid-pass cancellation at any step N.
    private static func disambiguationTick(
        step: Int,
        onStep: (@Sendable (Int) -> Void)?,
        control: ArchiveOperationControl?,
        checkCancellation: Bool
    ) throws {
        if let onStep {
            onStep(step)
            if checkCancellation { try disambiguationCheckpoint(control) }
        } else if checkCancellation, step % disambiguationCheckpointInterval == 0 {
            try disambiguationCheckpoint(control)
        }
    }

    private static func joinedDisambiguatedPath(parent: String, leaf: String) -> String {
        if parent.isEmpty { return leaf }
        if parent == "/" { return "/" + leaf }
        return parent + "/" + leaf
    }

    private static func disambiguatePathsCore(
        _ paths: [String],
        directoryFlags: [Bool]?,
        symlinkFlags: [Bool]?,
        caseSensitive: Bool,
        control: ArchiveOperationControl?,
        checkCancellation: Bool,
        onStep: (@Sendable (Int) -> Void)?
    ) throws -> [String] {
        if checkCancellation {
            try disambiguationCheckpoint(control)
        }
        if caseSensitive {
            return try disambiguateCaseSensitivePaths(
                paths,
                directoryFlags: directoryFlags,
                symlinkFlags: symlinkFlags,
                control: control,
                checkCancellation: checkCancellation,
                onStep: onStep
            )
        }
        return try disambiguateCaseInsensitivePaths(
            paths,
            directoryFlags: directoryFlags,
            symlinkFlags: symlinkFlags,
            control: control,
            checkCancellation: checkCancellation,
            onStep: onStep
        )
    }

    /// Exact-case disambiguation. Preserves the historical algorithm and results, but the
    /// file-vs-directory prefix conflict detection is hash-set based (O(N * depth)) instead of
    /// scanning every other path per member (O(N^2)).
    private static func disambiguateCaseSensitivePaths(
        _ paths: [String],
        directoryFlags: [Bool]?,
        symlinkFlags: [Bool]?,
        control: ArchiveOperationControl?,
        checkCancellation: Bool,
        onStep: (@Sendable (Int) -> Void)?
    ) throws -> [String] {
        let reserved = Set(paths)
        var step = 0
        // Parent-directory prefixes implied by raw member paths (e.g. `x (2)` for `x (2)/z.txt`).
        // A renamed file must not take a name that another member needs as an implicit directory.
        var reservedPrefixes = Set<String>()
        reservedPrefixes.reserveCapacity(paths.count * 2)
        for path in paths {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard parts.count > 1 else { continue }
            var prefix = ""
            for part in parts.dropLast() {
                prefix = prefix.isEmpty ? part : prefix + "/" + part
                reservedPrefixes.insert(prefix)
            }
        }
        var used = Set<String>()
        used.reserveCapacity(paths.count * 2)

        // A regular-file member that is also a path prefix of another member cannot coexist
        // with that member's implicit directory; rename the file member even on first sight.
        // Symlinks are left alone: the extractor already refuses to write through an extracted
        // symlink component (the child entry is skipped), which keeps the archive's symlink
        // semantics intact for hostile `link -> dir` + `link/child` layouts.
        //
        // Exact equivalence to the old O(N^2) scan `exists other: other.hasPrefix(path + "/")`:
        // count how many raw paths have each slash-terminated prefix. A path ending in "/" is its
        // own prefix and must not count itself; any other contributor makes it a prefix conflict.
        var prefixConflicts = [Bool](repeating: false, count: paths.count)
        if let flags = directoryFlags {
            var slashPrefixCounts: [String: Int] = [:]
            slashPrefixCounts.reserveCapacity(paths.count * 2)
            for path in paths {
                step += 1
                try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
                var running = ""
                for character in path {
                    running.append(character)
                    if character == "/" {
                        slashPrefixCounts[running, default: 0] += 1
                    }
                }
            }
            for index in paths.indices {
                step += 1
                try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
                guard !flags[index], !(symlinkFlags?[index] ?? false) else { continue }
                let path = paths[index]
                guard !path.isEmpty else { continue }
                let neededPrefix = path.hasSuffix("/") ? path : path + "/"
                let contributors = slashPrefixCounts[neededPrefix] ?? 0
                let selfContribution = path.hasSuffix("/") ? 1 : 0
                if contributors > selfContribution {
                    prefixConflicts[index] = true
                }
            }
        }

        var nextCounter: [CounterBaseKey: Int] = [:]
        var result: [String] = []
        result.reserveCapacity(paths.count)
        for (index, path) in paths.enumerated() {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            if !prefixConflicts[index], used.insert(path).inserted {
                result.append(path)
                continue
            }
            let trailingSlash = path.hasSuffix("/")
            let trimmed = trailingSlash ? String(path.dropLast()) : path
            let ns = trimmed as NSString
            let parent = ns.deletingLastPathComponent
            let leaf = ns.lastPathComponent
            let hasParent = !parent.isEmpty && parent != "." && parent != "/"
            let baseKey = CounterBaseKey(parent: hasParent ? parent : "", leaf: leaf)
            var counter = nextCounter[baseKey] ?? 2
            var chosen: String?
            while counter < 10_000 {
                let candidateLeaf = disambiguatedLeaf(leaf, counter: counter)
                let candidate: String
                if hasParent {
                    candidate = parent == "/" ? "/\(candidateLeaf)" : "\(parent)/\(candidateLeaf)"
                } else {
                    candidate = candidateLeaf
                }
                if !used.contains(candidate),
                   !reserved.contains(candidate),
                   !reservedPrefixes.contains(candidate) {
                    used.insert(candidate)
                    chosen = candidate
                    nextCounter[baseKey] = counter + 1
                    break
                }
                counter += 1
            }
            if let chosen {
                result.append(trailingSlash ? chosen + "/" : chosen)
            } else {
                nextCounter[baseKey] = 10_000
                let fallbackLeaf = "\(leaf) (\(UUID().uuidString.prefix(8)))"
                let fallback = hasParent ? "\(parent)/\(fallbackLeaf)" : fallbackLeaf
                used.insert(fallback)
                result.append(trailingSlash ? fallback + "/" : fallback)
            }
        }
        return result
    }

    /// Case-insensitive disambiguation for case-insensitive destination volumes (default APFS).
    ///
    /// All collision, reservation and prefix checks use folded keys (`caseInsensitiveKey`), and
    /// folder prefixes are canonicalized to the first-seen spelling per folder identity so the
    /// provider listing and extraction plan agree on one folder name. The algorithm is a small
    /// number of linear passes plus hash lookups per component/member (O(N * depth)); no member
    /// ever scans the full member list.
    private static func disambiguateCaseInsensitivePaths(
        _ paths: [String],
        directoryFlags: [Bool]?,
        symlinkFlags: [Bool]?,
        control: ArchiveOperationControl?,
        checkCancellation: Bool,
        onStep: (@Sendable (Int) -> Void)?
    ) throws -> [String] {
        let count = paths.count
        var step = 0
        var trailingSlashes = [Bool](repeating: false, count: count)
        var absoluteFlags = [Bool](repeating: false, count: count)
        var components = [[String]](repeating: [], count: count)
        var foldedComponents = [[String]](repeating: [], count: count)
        var foldedCoreKeys = [String](repeating: "", count: count)
        var explicitDirectoryFlags = [Bool](repeating: false, count: count)
        var symlinkFlagsResolved = [Bool](repeating: false, count: count)
        var literalFlags = [Bool](repeating: false, count: count)

        // 1. Parse every member into normalized path components (trailing slashes are preserved
        //    for the output spelling only; repeated slashes and `.` segments collapse).
        for index in paths.indices {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            let raw = paths[index]
            let hasTrailingSlash = raw.hasSuffix("/")
            trailingSlashes[index] = hasTrailingSlash
            var core = raw
            while core.hasSuffix("/") { core.removeLast() }
            let isAbsolute = core.hasPrefix("/")
            if isAbsolute {
                while core.hasPrefix("/") { core.removeFirst() }
            }
            var parsedComponents: [String] = []
            for part in core.split(separator: "/", omittingEmptySubsequences: true) {
                let component = String(part)
                if component == "." { continue }
                parsedComponents.append(component)
            }
            let isSymlink = symlinkFlags?[index] ?? false
            symlinkFlagsResolved[index] = isSymlink
            if parsedComponents.isEmpty {
                // Empty or root-only member: treat as an opaque literal path.
                literalFlags[index] = true
                foldedCoreKeys[index] = caseInsensitiveKey(raw)
                continue
            }
            absoluteFlags[index] = isAbsolute
            components[index] = parsedComponents
            let folded = parsedComponents.map(caseInsensitiveKey)
            foldedComponents[index] = folded
            foldedCoreKeys[index] = (isAbsolute ? "/" : "") + folded.joined(separator: "/")
            if let directoryFlags {
                explicitDirectoryFlags[index] = directoryFlags[index] && !isSymlink
            } else {
                // Without directory flags a trailing slash is the only directory hint available;
                // prefix-conflict renaming stays disabled in that mode (same as exact-case).
                explicitDirectoryFlags[index] = hasTrailingSlash && !isSymlink
            }
        }

        func foldedPrefix(of index: Int, componentCount: Int) -> String {
            let marker = absoluteFlags[index] ? "/" : ""
            if componentCount <= 0 { return marker }
            return marker + foldedComponents[index][0..<componentCount].joined(separator: "/")
        }

        // 2. Folded reservation sets: every raw member path and every implicit parent folder.
        var reservedFullFoldeds = Set<String>()
        var implicitFolderFoldeds = Set<String>()
        var symlinkFoldeds = Set<String>()
        reservedFullFoldeds.reserveCapacity(count * 2)
        implicitFolderFoldeds.reserveCapacity(count * 2)
        for index in paths.indices {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            let foldedCore = foldedCoreKeys[index]
            reservedFullFoldeds.insert(foldedCore)
            if symlinkFlagsResolved[index] {
                symlinkFoldeds.insert(foldedCore)
            }
            guard !literalFlags[index] else { continue }
            let folded = foldedComponents[index]
            guard folded.count > 1 else { continue }
            let marker = absoluteFlags[index] ? "/" : ""
            var prefix = ""
            for position in 0..<(folded.count - 1) {
                prefix = position == 0 ? marker + folded[position] : prefix + "/" + folded[position]
                implicitFolderFoldeds.insert(prefix)
            }
        }
        // Symlink prefixes that actually have descendants must be preserved untouched (zip-slip
        // safety): children below them anchor to the symlink spelling and non-symlink members
        // that would take the symlink's folded path are renamed instead.
        let symlinkOwnedFoldeds = symlinkFoldeds.intersection(implicitFolderFoldeds)

        // 3. For every member, find the nearest symlink ancestor (folded). Members below a symlink
        //    are pinned: their folder prefixes are not merged with real folders and they keep the
        //    raw remainder below the symlink so the extractor's exact-path symlink guard matches.
        var symlinkAnchorDepths = [Int](repeating: 0, count: count)
        for index in paths.indices where !literalFlags[index] {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            let folded = foldedComponents[index]
            guard folded.count > 1 else { continue }
            let marker = absoluteFlags[index] ? "/" : ""
            var prefix = ""
            var depth = 0
            var nearest = 0
            for position in 0..<(folded.count - 1) {
                prefix = position == 0 ? marker + folded[position] : prefix + "/" + folded[position]
                depth += 1
                if symlinkFoldeds.contains(prefix) { nearest = depth }
            }
            symlinkAnchorDepths[index] = nearest
        }

        // 4. Canonical folder spelling registry: folded parent prefix -> (folded component ->
        //    first-seen component spelling). Parent folders of every member and the leaf of every
        //    explicit directory define folder casing; file/symlink leaves never dictate folder
        //    spelling. For members below a symlink only the intermediate folders below the anchor
        //    participate: the symlink component itself stays untouched.
        var folderComponents: [String: [String: String]] = [:]
        folderComponents.reserveCapacity(count)
        for index in paths.indices where !literalFlags[index] {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            let memberComponents = components[index]
            let folded = foldedComponents[index]
            let marker = absoluteFlags[index] ? "/" : ""
            let anchor = symlinkAnchorDepths[index]
            let limit = explicitDirectoryFlags[index] ? memberComponents.count : memberComponents.count - 1
            var prefix = ""
            for position in 0..<limit {
                let parentKey = position == 0 ? marker : prefix
                if position >= anchor {
                    let componentKey = folded[position]
                    if folderComponents[parentKey]?[componentKey] == nil {
                        folderComponents[parentKey, default: [:]][componentKey] = memberComponents[position]
                    }
                }
                prefix = position == 0 ? marker + folded[position] : prefix + "/" + folded[position]
            }
        }

        func canonicalizedComponents(of index: Int, useCanonicalLeaf: Bool) -> [String] {
            let memberComponents = components[index]
            let folded = foldedComponents[index]
            let marker = absoluteFlags[index] ? "/" : ""
            var canonical: [String] = []
            canonical.reserveCapacity(memberComponents.count)
            var prefix = ""
            for position in 0..<memberComponents.count {
                let parentKey = position == 0 ? marker : prefix
                let isLeaf = position == memberComponents.count - 1
                if isLeaf && !useCanonicalLeaf {
                    canonical.append(memberComponents[position])
                } else {
                    canonical.append(folderComponents[parentKey]?[folded[position]] ?? memberComponents[position])
                }
                prefix = position == 0 ? marker + folded[position] : prefix + "/" + folded[position]
            }
            return canonical
        }

        // 5. Resolve the output spelling of every symlink member once (shallowest first, so a
        //    nested symlink can anchor to its symlink ancestor's resolved spelling). The first
        //    symlink for a folded path owns that folded path; duplicate symlinks get a suffix in
        //    the main pass. Symlink outputs are anchored to the canonical folder casing above
        //    them while the symlink's own leaf spelling stays untouched.
        var symlinkOutputs: [String: String] = [:]
        symlinkOutputs.reserveCapacity(symlinkFoldeds.count)
        // For a member below a symlink anchor, resolve the anchor's output spelling plus the
        // canonicalized parent path below it and the raw leaf. Intermediate folders below the
        // symlink follow first-seen folder casing while the symlink prefix itself is untouched.
        func anchoredPathParts(of index: Int, anchor: Int) -> (parentPath: String, leaf: String) {
            let memberComponents = components[index]
            let folded = foldedComponents[index]
            let anchorFolded = foldedPrefix(of: index, componentCount: anchor)
            let anchorOutput = symlinkOutputs[anchorFolded]
                ?? (absoluteFlags[index] ? "/" : "") + folded[0..<anchor].joined(separator: "/")
            let remainder = Array(memberComponents[anchor...])
            let intermediate = remainder.dropLast()
            var canonicalIntermediate: [String] = []
            canonicalIntermediate.reserveCapacity(intermediate.count)
            var prefix = anchorFolded
            for offset in 0..<intermediate.count {
                let position = anchor + offset
                canonicalIntermediate.append(folderComponents[prefix]?[folded[position]] ?? intermediate[offset])
                prefix += "/" + folded[position]
            }
            let parentPath = canonicalIntermediate.isEmpty
                ? anchorOutput
                : joinedDisambiguatedPath(parent: anchorOutput, leaf: canonicalIntermediate.joined(separator: "/"))
            return (parentPath, remainder[remainder.count - 1])
        }
        let symlinkEntryIndices = paths.indices
            .filter { symlinkFlagsResolved[$0] && !literalFlags[$0] }
            .sorted { lhs, rhs in
                if symlinkAnchorDepths[lhs] != symlinkAnchorDepths[rhs] {
                    return symlinkAnchorDepths[lhs] < symlinkAnchorDepths[rhs]
                }
                return lhs < rhs
            }
        for index in symlinkEntryIndices {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            let foldedCore = foldedCoreKeys[index]
            if symlinkOutputs[foldedCore] != nil { continue }
            let anchor = symlinkAnchorDepths[index]
            let output: String
            if anchor > 0 {
                let parts = anchoredPathParts(of: index, anchor: anchor)
                output = joinedDisambiguatedPath(parent: parts.parentPath, leaf: parts.leaf)
            } else {
                let canonical = canonicalizedComponents(of: index, useCanonicalLeaf: false)
                let parentBody = canonical.dropLast().joined(separator: "/")
                let marker = absoluteFlags[index] ? "/" : ""
                let parentPath = parentBody.isEmpty ? marker : marker + parentBody
                output = joinedDisambiguatedPath(parent: parentPath, leaf: canonical[canonical.count - 1])
            }
            symlinkOutputs[foldedCore] = output
        }

        // 6. Assign outputs in archive order. `usedFullFoldeds` holds every full path already
        //    emitted (files, symlinks, explicit directories); implicit folders are covered by
        //    `implicitFolderFoldeds`, which together with `reservedFullFoldeds` keeps candidates
        //    from stealing a real member or an implicit folder.
        var usedFullFoldeds = Set<String>()
        usedFullFoldeds.reserveCapacity(count * 2)
        var explicitDirectoryFoldeds = Set<String>()
        explicitDirectoryFoldeds.reserveCapacity(16)
        var nextCounter: [CounterBaseKey: Int] = [:]
        var result: [String] = []
        result.reserveCapacity(count)

        for index in paths.indices {
            step += 1
            try disambiguationTick(step: step, onStep: onStep, control: control, checkCancellation: checkCancellation)
            let raw = paths[index]
            if literalFlags[index] {
                let key = foldedCoreKeys[index]
                if usedFullFoldeds.insert(key).inserted {
                    result.append(raw)
                    continue
                }
                var chosenLiteral: String?
                var counter = 2
                while counter < 10_000 {
                    let candidate = "\(raw) (\(counter))"
                    let candidateKey = caseInsensitiveKey(candidate)
                    if !usedFullFoldeds.contains(candidateKey),
                       !reservedFullFoldeds.contains(candidateKey),
                       !implicitFolderFoldeds.contains(candidateKey) {
                        usedFullFoldeds.insert(candidateKey)
                        chosenLiteral = candidate
                        break
                    }
                    counter += 1
                }
                if let chosenLiteral {
                    result.append(chosenLiteral)
                } else {
                    let fallback = "\(raw) (\(UUID().uuidString.prefix(8)))"
                    usedFullFoldeds.insert(caseInsensitiveKey(fallback))
                    result.append(fallback)
                }
                continue
            }

            let memberComponents = components[index]
            let foldedCore = foldedCoreKeys[index]
            let isSymlink = symlinkFlagsResolved[index]
            let isDirectory = explicitDirectoryFlags[index]
            let anchor = symlinkAnchorDepths[index]
            let trailingSlash = trailingSlashes[index]

            let parentPath: String
            let baseLeaf: String
            // Folded parent prefix (with root marker) identifies the candidate counter sequence.
            let parentFolded = foldedPrefix(of: index, componentCount: memberComponents.count - 1)
            if anchor > 0 {
                let parts = anchoredPathParts(of: index, anchor: anchor)
                parentPath = parts.parentPath
                baseLeaf = parts.leaf
            } else {
                let canonical = canonicalizedComponents(of: index, useCanonicalLeaf: isDirectory)
                let canonicalParent = canonical.dropLast()
                let marker = absoluteFlags[index] ? "/" : ""
                parentPath = canonicalParent.isEmpty ? marker : marker + canonicalParent.joined(separator: "/")
                baseLeaf = canonical[canonical.count - 1]
            }
            let baseOutput = joinedDisambiguatedPath(parent: parentPath, leaf: baseLeaf)

            // Prefix/ownership rules that force a rename even on first sight:
            // - a non-directory, non-symlink member that is (case-insensitively) an implicit
            //   folder prefix of another member (e.g. file `Foo` + child `foo/bar.txt`);
            // - a non-symlink member sitting exactly on a symlink prefix that has descendants
            //   (the symlink keeps that path untouched for zip-slip safety).
            let forcedRename: Bool
            if isSymlink {
                forcedRename = false
            } else if isDirectory {
                forcedRename = symlinkOwnedFoldeds.contains(foldedCore)
            } else if directoryFlags != nil {
                forcedRename = implicitFolderFoldeds.contains(foldedCore)
            } else {
                forcedRename = false
            }

            let canKeepBase: Bool
            if forcedRename {
                canKeepBase = false
            } else if isDirectory {
                // An explicit directory merges into a folder that is only implied by children
                // (same folded path, not yet a real full-path member); it only gets a suffix when
                // it duplicates an already-emitted member or explicit directory.
                canKeepBase = !usedFullFoldeds.contains(foldedCore) && !explicitDirectoryFoldeds.contains(foldedCore)
            } else {
                canKeepBase = !usedFullFoldeds.contains(foldedCore)
            }

            if canKeepBase {
                usedFullFoldeds.insert(foldedCore)
                if isDirectory { explicitDirectoryFoldeds.insert(foldedCore) }
                result.append(trailingSlash ? baseOutput + "/" : baseOutput)
                continue
            }

            let baseKey = CounterBaseKey(parent: parentFolded, leaf: baseLeaf)
            var counter = nextCounter[baseKey] ?? 2
            var chosenCore: String?
            var chosenLeaf: String?
            while counter < 10_000 {
                let candidateLeaf = disambiguatedLeaf(baseLeaf, counter: counter)
                let candidateCore = joinedDisambiguatedPath(parent: parentPath, leaf: candidateLeaf)
                let candidateFold = caseInsensitiveKey(candidateCore)
                if !usedFullFoldeds.contains(candidateFold),
                   !reservedFullFoldeds.contains(candidateFold),
                   !implicitFolderFoldeds.contains(candidateFold) {
                    chosenCore = candidateCore
                    chosenLeaf = candidateLeaf
                    nextCounter[baseKey] = counter + 1
                    break
                }
                counter += 1
            }
            if let chosenCore, let chosenLeaf {
                let chosenFold = caseInsensitiveKey(chosenCore)
                usedFullFoldeds.insert(chosenFold)
                if isDirectory {
                    explicitDirectoryFoldeds.insert(chosenFold)
                    // A renamed explicit directory is a real folder; let later members whose raw
                    // path uses that suffixed folder inherit the chosen spelling.
                    folderComponents[parentFolded, default: [:]][caseInsensitiveKey(chosenLeaf)] = chosenLeaf
                }
                result.append(trailingSlash ? chosenCore + "/" : chosenCore)
            } else {
                nextCounter[baseKey] = 10_000
                let fallbackLeaf = "\(baseLeaf) (\(UUID().uuidString.prefix(8)))"
                let fallbackCore = joinedDisambiguatedPath(parent: parentPath, leaf: fallbackLeaf)
                let fallbackFold = caseInsensitiveKey(fallbackCore)
                usedFullFoldeds.insert(fallbackFold)
                if isDirectory {
                    explicitDirectoryFoldeds.insert(fallbackFold)
                    folderComponents[parentFolded, default: [:]][caseInsensitiveKey(fallbackLeaf)] = fallbackLeaf
                }
                result.append(trailingSlash ? fallbackCore + "/" : fallbackCore)
            }
        }
        return result
    }

    /// Returns a non-conflicting URL for a new file or directory, using Finder-style
    /// `name 2.ext` suffixes. `excluding` treats the given source URLs as occupied even if they
    /// are not currently visible via `fileExists` (e.g. a source being compressed onto itself).
    public static func uniqueItemURL(
        preferred: URL,
        isDirectory: Bool = false,
        excluding: [URL] = []
    ) -> URL {
        let excluded = Set(excluding.map { $0.standardizedFileURL.path })
        func isFree(_ url: URL) -> Bool {
            if excluded.contains(url.standardizedFileURL.path) { return false }
            return !fileSystemEntryExists(url.path)
        }
        if isFree(preferred) { return preferred }

        let parent = preferred.deletingLastPathComponent()
        let name = preferred.lastPathComponent
        let (stem, ext) = splitStemAndExtension(name: name, isDirectory: isDirectory)
        for counter in 2...10_000 {
            let candidate = parent.appendingPathComponent("\(stem) \(counter)\(ext)")
            if isFree(candidate) { return candidate }
        }
        let fallbackName = "\(stem) \(UUID().uuidString.prefix(8))\(ext)"
        return parent.appendingPathComponent(fallbackName)
    }

    /// Unique `.zip` destination for compression. `baseName` is the preferred archive stem
    /// (e.g. `报告` -> `报告.zip`, then `报告 2.zip` when occupied). Existing files, folders,
    /// symlinks and any URL in `excluding` are treated as occupied and never overwritten.
    public static func uniqueArchiveFileURL(
        baseName: String,
        in directory: URL,
        excluding: [URL] = []
    ) -> URL {
        let cleaned = baseName.isEmpty ? "归档" : baseName
        let fileName = cleaned.lowercased().hasSuffix(".zip") ? cleaned : "\(cleaned).zip"
        return uniqueItemURL(
            preferred: directory.appendingPathComponent(fileName),
            isDirectory: false,
            excluding: excluding
        )
    }

    /// Unique extraction destination directory (e.g. `archive` -> `archive 2` when occupied).
    public static func uniqueExtractionDirectoryURL(
        baseName: String,
        in directory: URL,
        excluding: [URL] = []
    ) -> URL {
        let cleaned = baseName.isEmpty ? "解压结果" : baseName
        return uniqueItemURL(
            preferred: directory.appendingPathComponent(cleaned, isDirectory: true),
            isDirectory: true,
            excluding: excluding
        )
    }

    /// Atomically commits a fully-written staging file or directory to a destination that must
    /// not exist. Uses `renamex_np(RENAME_EXCL)` so an existing destination is never overwritten,
    /// even if another process created it after the unique name was chosen.
    public static func commitStagedItem(at stagingURL: URL, to destinationURL: URL) throws {
        if renamex_np(stagingURL.path, destinationURL.path, UInt32(RENAME_EXCL)) == 0 {
            return
        }
        let code = errno
        if code == EEXIST {
            throw ArchiveNamingError.destinationExists(destinationURL)
        }
        throw ArchiveNamingError.moveFailed(destinationURL, String(cString: strerror(code)))
    }

    /// `lstat`-based existence check: a dangling symlink still occupies the name.
    public static func fileSystemEntryExists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// True when a raw ZIP member name is safe to extract relative to the archive root.
    ///
    /// Mirrors `ZIPArchiveReader`'s zip-slip policy so the provider listing and full extraction
    /// agree on which hostile entries exist: rejects empty/NUL names, absolute paths (`/` or `\`),
    /// Windows drive-qualified paths (`C:` / `C:/` / `C:\`), and `..` components under either
    /// separator. Backslashes remain literal filename characters when they are not traversal
    /// separators (e.g. `back\slash.txt` is allowed and extracted literally).
    public static func isSafeExtractionRelativeName(_ rawName: String) -> Bool {
        if rawName.isEmpty || rawName.contains("\u{0}") { return false }
        let slashed = rawName.replacingOccurrences(of: "\\", with: "/")
        if slashed.hasPrefix("/") { return false }
        let scalars = Array(slashed.unicodeScalars)
        if scalars.count >= 2 {
            let first = scalars[0].value
            let second = scalars[1].value
            let isAlpha = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A)
            if isAlpha, second == 0x3A { // ASCII letter + ':'
                if scalars.count == 2 || scalars[2] == "/" || scalars[2] == "\\" {
                    return false
                }
            }
        }
        for part in slashed.split(separator: "/", omittingEmptySubsequences: true) {
            if part == ".." { return false }
        }
        return true
    }
}

import Foundation
import Testing
@testable import FolioCore

// MARK: - R4-09: lazy working-copy cleanup content hashing
//
// Cleanup must not hash active or unaffected copies. Hashing is observable through the
// `@TaskLocal` `ArchiveWorkingCopy.onContentHashComputed` hook (no process-global mutable state),
// and only happens for eviction candidates whose cheap size/mtime checks are both unchanged.

@Suite("R4-09: lazy working-copy cleanup hashing")
struct R4WorkingCopyLazyCleanupTests {

    // MARK: Fixtures

    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeTempRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private struct BaselineCopy {
        let directory: URL
        let payload: URL
        let baseline: ArchiveWorkingCopy.WorkingCopyBaseline
    }

    @discardableResult
    private func createBaselineCopy(
        named name: String,
        in root: URL,
        content: String,
        payloadName: String = "document.txt"
    ) throws -> BaselineCopy {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = dir.appendingPathComponent(payloadName)
        try Data(content.utf8).write(to: payload)
        let baseline = try ArchiveWorkingCopy.writeBaseline(forFileAt: payload, inCopyDirectory: dir)
        return BaselineCopy(directory: dir, payload: payload, baseline: baseline)
    }

    private func setModificationDate(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func ageCopy(_ copy: BaselineCopy, to date: Date) throws {
        try setModificationDate(copy.payload, date)
        try setModificationDate(copy.directory, date)
    }

    /// Rewrites the payload while keeping the copy's mtime at `date`. When the replacement has the
    /// same byte length, only a content hash can detect the change (size and mtime are unchanged).
    private func overwrite(_ copy: BaselineCopy, with content: String, keepingMtime date: Date) throws {
        try Data(content.utf8).write(to: copy.payload)
        try setModificationDate(copy.payload, date)
        try setModificationDate(copy.directory, date)
    }

    private func canonicalPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        return (parent as NSString).appendingPathComponent(url.lastPathComponent)
    }

    private func canonicalPaths(_ urls: [URL]) -> Set<String> {
        Set(urls.map(canonicalPath))
    }

    private func canonicalPaths(_ urls: Set<URL>) -> Set<String> {
        Set(urls.map(canonicalPath))
    }

    /// Thread-safe recorder for `ArchiveWorkingCopy.onContentHashComputed` observations.
    private final class HashRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []

        func record(_ url: URL) {
            let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            let path = (parent as NSString).appendingPathComponent(url.lastPathComponent)
            lock.withLock { paths.append(path) }
        }

        var recorded: [String] {
            lock.withLock { paths }
        }

        func count(for url: URL) -> Int {
            let parent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            let path = (parent as NSString).appendingPathComponent(url.lastPathComponent)
            return lock.withLock { paths.filter { $0 == path }.count }
        }
    }

    private func cleanupCounted(
        recorder: HashRecorder,
        _ body: () -> [URL]
    ) -> [URL] {
        ArchiveWorkingCopy.$onContentHashComputed.withValue({ url in recorder.record(url) }) {
            body()
        }
    }

    // MARK: Tests

    @Test("R4-09: active copies and unneeded non-candidates are never hashed; only the capacity-eviction candidate is")
    func activeAndUnneededCopiesAreNeverHashed() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("R4LazyActive")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow

        // 5 copies, all younger than maxAge (24h). Two are active; one is inside the recency grace
        // window; one is older than the other non-active copies.
        let activeOne = try createBaselineCopy(named: "active-1", in: root, content: "active-one-content")
        try ageCopy(activeOne, to: now.addingTimeInterval(-7 * 3600))
        let activeTwo = try createBaselineCopy(named: "active-2", in: root, content: "active-two-content")
        try ageCopy(activeTwo, to: now.addingTimeInterval(-6 * 3600))
        let candidate = try createBaselineCopy(named: "candidate", in: root, content: "candidate-content")
        try ageCopy(candidate, to: now.addingTimeInterval(-5 * 3600))
        let unneeded = try createBaselineCopy(named: "unneeded", in: root, content: "unneeded-content")
        try ageCopy(unneeded, to: now.addingTimeInterval(-4 * 3600))
        let recent = try createBaselineCopy(named: "recent", in: root, content: "recent-content")
        try ageCopy(recent, to: now.addingTimeInterval(-10 * 60))
        let activeURLs: Set<URL> = [activeOne.directory, activeTwo.directory]

        // Pass 1: no age expiry and no capacity pressure -> nothing is hashed at all.
        let quietRecorder = HashRecorder()
        let quietRemoved = cleanupCounted(recorder: quietRecorder) {
            ArchiveWorkingCopy.cleanupStaleWorkingCopies(
                in: root,
                maxCount: 30,
                maxAge: 24 * 3600,
                recentGracePeriod: 3600,
                now: now,
                activeURLs: activeURLs
            )
        }
        #expect(quietRemoved.isEmpty)
        #expect(quietRecorder.recorded.isEmpty,
                "active and unexpired copies with no capacity pressure must not be hashed, hashed: \(quietRecorder.recorded)")

        // Pass 2: capacity 4 with 5 copies -> excess 1. Both active copies are skipped; the oldest
        // non-protected copy (`candidate`) is hashed once and evicted; `unneeded` and `recent` are
        // kept without being hashed.
        let recorder = HashRecorder()
        let removed = cleanupCounted(recorder: recorder) {
            ArchiveWorkingCopy.cleanupStaleWorkingCopies(
                in: root,
                maxCount: 4,
                maxAge: 24 * 3600,
                recentGracePeriod: 3600,
                now: now,
                activeURLs: activeURLs
            )
        }
        #expect(canonicalPaths(removed) == canonicalPaths([candidate.directory]))
        #expect(recorder.count(for: candidate.payload) == 1, "the eviction candidate must be hashed exactly once")
        #expect(recorder.count(for: activeOne.payload) == 0, "active copy must never be hashed")
        #expect(recorder.count(for: activeTwo.payload) == 0, "active copy must never be hashed")
        #expect(recorder.count(for: unneeded.payload) == 0, "kept non-candidate must never be hashed")
        #expect(recorder.count(for: recent.payload) == 0, "recent non-candidate must never be hashed")
        #expect(recorder.recorded.count == 1, "exactly one SHA-256 computation is expected, got: \(recorder.recorded)")

        #expect(fm.fileExists(atPath: activeOne.directory.path))
        #expect(fm.fileExists(atPath: activeTwo.directory.path))
        #expect(fm.fileExists(atPath: unneeded.directory.path))
        #expect(fm.fileExists(atPath: recent.directory.path))
        #expect(!fm.fileExists(atPath: candidate.directory.path))
    }

    @Test("R4-09: expired candidates hash at most once; same-size same-mtime tamper is detected and retained, unmodified candidate reclaimed, size/mtime changes skip hashing")
    func expiredCandidatesHashOnlyWhenSizeAndMtimeAreUnchanged() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("R4LazyExpired")
        defer {
            ArchiveWorkingCopy.resetActiveWorkingCopiesForTesting(in: root)
            try? fm.removeItem(at: root)
        }
        let now = fixedNow
        let oldDate = now.addingTimeInterval(-2 * 3600)

        // Same-length rewrite with the mtime kept old: only SHA-256 can detect it.
        let sameSizeTampered = try createBaselineCopy(
            named: "same-size-tampered",
            in: root,
            content: "original-content"
        )
        try ageCopy(sameSizeTampered, to: oldDate)
        try overwrite(sameSizeTampered, with: "tampered-content", keepingMtime: oldDate)

        // Size differs: the cheap size check detects modification without hashing.
        let sizeChanged = try createBaselineCopy(
            named: "size-changed",
            in: root,
            content: "original-content"
        )
        try ageCopy(sizeChanged, to: oldDate)
        try overwrite(sizeChanged, with: "tampered-content-with-more-bytes", keepingMtime: oldDate)

        // Unmodified expired candidate: hashed once, then reclaimed.
        let unmodifiedOld = try createBaselineCopy(
            named: "unmodified-old",
            in: root,
            content: "unchanged-content"
        )
        try ageCopy(unmodifiedOld, to: oldDate)

        // Recent copy: not age-eligible; must never be hashed.
        let recent = try createBaselineCopy(
            named: "recent",
            in: root,
            content: "recent-content"
        )
        try ageCopy(recent, to: now.addingTimeInterval(-10 * 60))

        // Active modified copy: excluded before any baseline/hash work.
        let activeModified = try createBaselineCopy(
            named: "active-modified",
            in: root,
            content: "original-content"
        )
        try ageCopy(activeModified, to: oldDate)
        try overwrite(activeModified, with: "tampered-content", keepingMtime: oldDate)
        let activeURLs: Set<URL> = [activeModified.directory]

        let recorder = HashRecorder()
        let removed = cleanupCounted(recorder: recorder) {
            ArchiveWorkingCopy.cleanupStaleWorkingCopies(
                in: root,
                maxCount: 30,
                maxAge: 3600,
                recentGracePeriod: 3600,
                now: now,
                activeURLs: activeURLs
            )
        }

        #expect(canonicalPaths(removed) == canonicalPaths([unmodifiedOld.directory]),
                "only the unmodified expired candidate is reclaimed, got: \(removed)")
        #expect(fm.fileExists(atPath: sameSizeTampered.directory.path),
                "same-size same-mtime tamper must be detected by SHA-256 and retained")
        #expect(try Data(contentsOf: sameSizeTampered.payload) == Data("tampered-content".utf8))
        #expect(fm.fileExists(atPath: sizeChanged.directory.path),
                "size mismatch must be detected by the cheap size check and retained")
        #expect(fm.fileExists(atPath: activeModified.directory.path), "active copy is never removed")
        #expect(fm.fileExists(atPath: recent.directory.path), "recent copy is never removed")
        #expect(!fm.fileExists(atPath: unmodifiedOld.directory.path))

        #expect(recorder.count(for: sameSizeTampered.payload) == 1,
                "the same-size same-mtime candidate needs one SHA-256 check")
        #expect(recorder.count(for: unmodifiedOld.payload) == 1,
                "the unmodified expired candidate needs one SHA-256 check before removal")
        #expect(recorder.count(for: sizeChanged.payload) == 0,
                "a size mismatch must short-circuit before hashing")
        #expect(recorder.count(for: recent.payload) == 0, "recent copy must never be hashed")
        #expect(recorder.count(for: activeModified.payload) == 0, "active copy must never be hashed")
        #expect(recorder.recorded.count == 2,
                "only the two same-size same-mtime candidates are hashed, got: \(recorder.recorded)")
    }

    @Test("R4-09: isExternallyModified checks size and mtime before hashing; same-size unchanged-mtime changes hash once")
    func cheapSizeAndMtimeChecksPrecedeHash() throws {
        let root = try makeTempRoot("R4LazyCheapChecks")
        defer { try? FileManager.default.removeItem(at: root) }

        // Size mismatch: modified by metadata, zero hashes.
        let sizeMismatch = try createBaselineCopy(named: "size-mismatch", in: root, content: "original-content")
        try Data("tampered-content-longer".utf8).write(to: sizeMismatch.payload)
        try setModificationDate(sizeMismatch.payload, Date(timeIntervalSince1970: sizeMismatch.baseline.baselineModificationDate - 100))
        let sizeRecorder = HashRecorder()
        let sizeResult = ArchiveWorkingCopy.$onContentHashComputed.withValue({ sizeRecorder.record($0) }) {
            ArchiveWorkingCopy.isExternallyModified(
                copyDirectory: sizeMismatch.directory,
                baseline: sizeMismatch.baseline
            )
        }
        #expect(sizeResult)
        #expect(sizeRecorder.recorded.isEmpty, "size mismatch must not compute a hash")

        // Newer mtime (same size, different content): modified by mtime, zero hashes.
        let mtimeNewer = try createBaselineCopy(named: "mtime-newer", in: root, content: "original-content")
        try Data("tampered-content".utf8).write(to: mtimeNewer.payload)
        try setModificationDate(
            mtimeNewer.payload,
            Date(timeIntervalSince1970: mtimeNewer.baseline.baselineModificationDate + 10)
        )
        let mtimeRecorder = HashRecorder()
        let mtimeResult = ArchiveWorkingCopy.$onContentHashComputed.withValue({ mtimeRecorder.record($0) }) {
            ArchiveWorkingCopy.isExternallyModified(
                copyDirectory: mtimeNewer.directory,
                baseline: mtimeNewer.baseline
            )
        }
        #expect(mtimeResult)
        #expect(mtimeRecorder.recorded.isEmpty, "a newer mtime must not compute a hash")

        // Same size and older/unchanged mtime, content changed: one hash detects the tamper.
        let contentChanged = try createBaselineCopy(named: "content-changed", in: root, content: "original-content")
        try Data("tampered-content".utf8).write(to: contentChanged.payload)
        try setModificationDate(
            contentChanged.payload,
            Date(timeIntervalSince1970: contentChanged.baseline.baselineModificationDate - 100)
        )
        let changedRecorder = HashRecorder()
        let changedResult = ArchiveWorkingCopy.$onContentHashComputed.withValue({ changedRecorder.record($0) }) {
            ArchiveWorkingCopy.isExternallyModified(
                copyDirectory: contentChanged.directory,
                baseline: contentChanged.baseline
            )
        }
        #expect(changedResult)
        #expect(changedRecorder.count(for: contentChanged.payload) == 1)

        // Same size and older/unchanged mtime, content intact: one hash proves it is unmodified.
        let unchanged = try createBaselineCopy(named: "unchanged", in: root, content: "original-content")
        try setModificationDate(
            unchanged.payload,
            Date(timeIntervalSince1970: unchanged.baseline.baselineModificationDate - 100)
        )
        let unchangedRecorder = HashRecorder()
        let unchangedResult = ArchiveWorkingCopy.$onContentHashComputed.withValue({ unchangedRecorder.record($0) }) {
            ArchiveWorkingCopy.isExternallyModified(
                copyDirectory: unchanged.directory,
                baseline: unchanged.baseline
            )
        }
        #expect(!unchangedResult)
        #expect(unchangedRecorder.count(for: unchanged.payload) == 1)
    }

    @Test("R4-09: capacity eviction checks modified candidates lazily and never evicts a same-size tampered copy")
    func capacityEvictionProtectsModifiedCandidateLazily() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("R4LazyCapacity")
        defer { try? fm.removeItem(at: root) }
        let now = fixedNow

        let active = try createBaselineCopy(named: "active", in: root, content: "active-content")
        try ageCopy(active, to: now.addingTimeInterval(-6 * 3600))
        let modified = try createBaselineCopy(named: "modified", in: root, content: "original-content")
        try ageCopy(modified, to: now.addingTimeInterval(-5 * 3600))
        try overwrite(modified, with: "tampered-content", keepingMtime: now.addingTimeInterval(-5 * 3600))
        let oldestUnmodified = try createBaselineCopy(named: "oldest-unmodified", in: root, content: "unchanged-content")
        try ageCopy(oldestUnmodified, to: now.addingTimeInterval(-4 * 3600))
        let newerUnmodified = try createBaselineCopy(named: "newer-unmodified", in: root, content: "unchanged-content")
        try ageCopy(newerUnmodified, to: now.addingTimeInterval(-2 * 3600))
        let recent = try createBaselineCopy(named: "recent", in: root, content: "recent-content")
        try ageCopy(recent, to: now.addingTimeInterval(-10 * 60))

        // 5 copies, capacity 3 -> excess 2. Active is skipped; modified is hashed once, found
        // modified and protected (excess stays 2); the two oldest unmodified copies are hashed and
        // evicted; recent is never hashed.
        let recorder = HashRecorder()
        let removed = cleanupCounted(recorder: recorder) {
            ArchiveWorkingCopy.cleanupStaleWorkingCopies(
                in: root,
                maxCount: 3,
                maxAge: 24 * 3600,
                recentGracePeriod: 3600,
                now: now,
                activeURLs: [active.directory]
            )
        }

        #expect(canonicalPaths(removed) == canonicalPaths([oldestUnmodified.directory, newerUnmodified.directory]))
        #expect(fm.fileExists(atPath: modified.directory.path), "a modified copy must never be capacity-evicted")
        #expect(try Data(contentsOf: modified.payload) == Data("tampered-content".utf8))
        #expect(fm.fileExists(atPath: active.directory.path))
        #expect(fm.fileExists(atPath: recent.directory.path))
        #expect(recorder.count(for: modified.payload) == 1)
        #expect(recorder.count(for: oldestUnmodified.payload) == 1)
        #expect(recorder.count(for: newerUnmodified.payload) == 1)
        #expect(recorder.count(for: active.payload) == 0)
        #expect(recorder.count(for: recent.payload) == 0)
        #expect(recorder.recorded.count == 3)
    }
}

import AppKit
import FolioCore
import FolioTransfer
@testable import FolioApp
import Foundation
import Testing

// MARK: - R4-09: opportunistic working-copy cleanup runs off the main thread
//
// `WorkspaceViewModel.cleanupWorkingCopiesOpportunistically()` must never scan the working-copy
// root or hash copies on the MainActor. These tests exercise the real detached cleanup path
// against an isolated root (no shared TMPDIR pollution) and observe completion + thread context
// through the `workingCopyCleanupObserver` seam.

@Suite("R4-09: background working-copy cleanup", .serialized)
@MainActor
final class R4WorkingCopyBackgroundCleanupTests {
    private let base: URL

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("R4WorkingCopyBackgroundCleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    private struct CleanupObservation: Sendable {
        let isMainThread: Bool
        let activeURLs: Set<URL>
        let removed: [URL]
    }

    private final class ObservationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: CleanupObservation?

        func record(_ value: CleanupObservation) {
            lock.withLock { storage = value }
        }

        var value: CleanupObservation? {
            lock.withLock { storage }
        }
    }

    private struct StartupCleanupObservation: Sendable {
        let isMainThread: Bool
        let workspaces: [URL]
        let workingCopies: [URL]
    }

    private final class StartupObservationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: StartupCleanupObservation?

        func record(_ value: StartupCleanupObservation) {
            lock.withLock { storage = value }
        }

        var value: StartupCleanupObservation? {
            lock.withLock { storage }
        }
    }

    private struct HashObservation: Sendable {
        let url: URL
        let isMainThread: Bool
    }

    private final class HashObservationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [HashObservation] = []

        func record(_ value: HashObservation) {
            lock.withLock { storage.append(value) }
        }

        var values: [HashObservation] {
            lock.withLock { storage }
        }
    }

    private func waitForCondition(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func makeWorkspace(initialURI: FileURI) -> WorkspaceViewModel {
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        return WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: initialURI,
            scheduleBackgroundWork: false
        )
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

    @discardableResult
    private func makeManualCopy(named name: String, in root: URL, modified: Date) throws -> URL {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = dir.appendingPathComponent("document.txt")
        try Data("manual-working-copy".utf8).write(to: payload)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: payload.path)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: dir.path)
        return dir
    }

    /// Creates a working-copy directory carrying a persisted baseline fingerprint using only the
    /// public register/unregister path (which captures a baseline for a sole-payload directory),
    /// then ages it to `modified`. The copy is left inactive.
    @discardableResult
    private func makeBaselineCopy(
        named name: String,
        in root: URL,
        content: String,
        modified: Date
    ) throws -> (directory: URL, payload: URL) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = dir.appendingPathComponent("document.txt")
        try Data(content.utf8).write(to: payload)
        ArchiveWorkingCopy.registerActiveWorkingCopy(dir)
        ArchiveWorkingCopy.unregisterActiveWorkingCopy(dir)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: payload.path)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: dir.path)
        return (dir, payload)
    }

    private func overwriteKeepingMtime(
        _ copy: (directory: URL, payload: URL),
        content: String,
        modified: Date
    ) throws {
        try Data(content.utf8).write(to: copy.payload)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: copy.payload.path)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: copy.directory.path)
    }

    @Test("R4-09: real opportunistic cleanup runs off the main thread, removes stale copies and protects active ones")
    func opportunisticCleanupRunsOffMainThread() async throws {
        let fm = FileManager.default
        let now = Date()
        let root = base.appendingPathComponent("isolated-working-copies", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Default policy is maxAge 7d / maxCount 30 with a 1h recency grace.
        let stale = try makeManualCopy(named: "stale-old", in: root, modified: now.addingTimeInterval(-10 * 24 * 3600))
        let recent = try makeManualCopy(named: "recent", in: root, modified: now.addingTimeInterval(-10 * 60))
        let activeOld = try makeManualCopy(named: "active-old", in: root, modified: now.addingTimeInterval(-10 * 24 * 3600))
        // Register as active before the cleanup snapshot; this also captures a baseline sidecar.
        ArchiveWorkingCopy.registerActiveWorkingCopy(activeOld)
        defer { ArchiveWorkingCopy.unregisterActiveWorkingCopy(activeOld) }

        let workspace = makeWorkspace(initialURI: FileURI.fileURL(base))
        workspace.workingCopyCleanupRootDirectory = root
        let observation = ObservationBox()
        workspace.workingCopyCleanupObserver = { activeURLs, removed in
            observation.record(CleanupObservation(
                isMainThread: Thread.isMainThread,
                activeURLs: activeURLs,
                removed: removed
            ))
        }

        // Trigger the production opportunistic cleanup through a real non-local open.
        let remoteURI = FileURI.remote(scheme: .sftp, host: "cleanup-host", path: "/report.txt")
        let remoteItem = FileItem(uri: remoteURI, name: "report.txt", kind: .regularFile, size: 4)
        var openedURLs: [URL] = []
        workspace.workingCopyMaker = { [base] _ in
            let url = base.appendingPathComponent("opened-copy-\(UUID().uuidString.prefix(6)).txt")
            try Data("copy".utf8).write(to: url)
            return url
        }
        workspace.workingCopyOpenHandler = { url, editor in
            #expect(editor == nil)
            openedURLs.append(url)
            return true
        }
        defer {
            for url in openedURLs {
                ArchiveWorkingCopy.unregisterActiveWorkingCopy(url)
            }
        }

        workspace.openItem(remoteItem)
        let observed = await waitForCondition(timeout: 8) { observation.value != nil }
        #expect(observed, "the detached real cleanup must finish and report through the observer")
        #expect(workspace.toastMessage == WorkspaceViewModel.workingCopyRemoteToast)

        let result = try #require(observation.value)
        #expect(!result.isMainThread, "real working-copy cleanup must run off the main thread")
        #expect(canonicalPaths(result.removed) == canonicalPaths([stale]),
                "only the stale inactive copy may be removed, got: \(result.removed)")
        #expect(!fm.fileExists(atPath: stale.path), "the stale copy must be removed by the real cleanup")
        #expect(fm.fileExists(atPath: activeOld.path), "the registered active copy must survive")
        #expect(fm.fileExists(atPath: recent.path), "the recent copy must survive")

        let openedURL = try #require(openedURLs.first)
        #expect(canonicalPaths(result.activeURLs).contains(canonicalPath(activeOld)),
                "the cleanup snapshot must include the registered active old copy")
        #expect(canonicalPaths(result.activeURLs).contains(canonicalPath(openedURL)),
                "the cleanup snapshot must include the just-opened working copy")
    }

    @Test("R5-07: real WorkspaceViewModel.init(scheduleBackgroundWork: true) runs startup cleanup and every candidate SHA-256 off the main thread")
    func startupCleanupRunsOffMainThreadAtRealInit() async throws {
        let fm = FileManager.default
        let now = Date()
        let root = base.appendingPathComponent("startup-copies", isDirectory: true)
        let workspacesRoot = base.appendingPathComponent("startup-workspaces", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspacesRoot, withIntermediateDirectories: true)

        // 5 baseline working copies, capacity 3, none age-expired (maxAge 24h), grace 1h:
        //   active (6h) + modified (5h, same-size same-mtime tamper) + unmodified 4h/3h/2h
        // Excess 2 -> oldest unmodified (4h, 3h) are reclaimed; active, modified and newer
        // unmodified survive. Candidate hashing happens for modified 5h, unmodified 4h and 3h.
        let active = try makeBaselineCopy(
            named: "active-copy",
            in: root,
            content: "active-original-content",
            modified: now.addingTimeInterval(-6 * 3600)
        )
        ArchiveWorkingCopy.registerActiveWorkingCopy(active.directory)
        defer { ArchiveWorkingCopy.unregisterActiveWorkingCopy(active.directory) }
        let modified = try makeBaselineCopy(
            named: "modified-copy",
            in: root,
            content: "original-content",
            modified: now.addingTimeInterval(-5 * 3600)
        )
        // Same length (16 bytes), same old mtime: only SHA-256 can detect this tamper.
        try overwriteKeepingMtime(
            modified,
            content: "tampered-content",
            modified: now.addingTimeInterval(-5 * 3600)
        )
        let unmodifiedOld = try makeBaselineCopy(
            named: "unmodified-old",
            in: root,
            content: "unchanged-content",
            modified: now.addingTimeInterval(-4 * 3600)
        )
        let unmodifiedMid = try makeBaselineCopy(
            named: "unmodified-mid",
            in: root,
            content: "unchanged-content",
            modified: now.addingTimeInterval(-3 * 3600)
        )
        let unmodifiedNew = try makeBaselineCopy(
            named: "unmodified-new",
            in: root,
            content: "unchanged-content",
            modified: now.addingTimeInterval(-2 * 3600)
        )

        let startupObservation = StartupObservationBox()
        let hashObservation = HashObservationBox()
        let router = VFSRouter(registerDefaults: false)
        router.register(LocalFileProvider())
        // R5-07: exercise the real production init path with background work enabled, injecting
        // only the isolated cleanup roots/limits and completion/hash observers.
        // The init's launch-side effects are fire-and-forget; the detached startup cleanup copies
        // all inputs/observers it needs, so the workspace value itself need not outlive the call.
        _ = WorkspaceViewModel(
            router: router,
            cutboard: CutboardState(pasteboard: NSPasteboard.withUniqueName()),
            undoManager: UndoTransactionManager(router: router),
            initialDirectoryURI: FileURI.fileURL(base),
            scheduleBackgroundWork: true,
            startupCleanupWorkspaceDirectory: workspacesRoot,
            startupCleanupWorkingCopiesDirectory: root,
            startupCleanupWorkingCopyMaxCount: 3,
            startupCleanupWorkingCopyMaxAge: 24 * 3600,
            startupCleanupWorkingCopyRecentGracePeriod: 3600,
            startupCleanupObserver: { workspaces, workingCopies in
                startupObservation.record(StartupCleanupObservation(
                    isMainThread: Thread.isMainThread,
                    workspaces: workspaces,
                    workingCopies: workingCopies
                ))
            },
            startupCleanupHashObserver: { url in
                hashObservation.record(HashObservation(url: url, isMainThread: Thread.isMainThread))
            }
        )
        let observed = await waitForCondition(timeout: 15) { startupObservation.value != nil }
        #expect(observed, "detached startup cleanup must finish and report through the observer")
        let result = try #require(startupObservation.value)
        #expect(!result.isMainThread, "startup temporary cleanup must run off the main thread")
        #expect(result.workspaces.isEmpty, "isolated workspace root is empty")
        #expect(canonicalPaths(result.workingCopies) == canonicalPaths([unmodifiedOld.directory, unmodifiedMid.directory]),
                "capacity eviction must reclaim only the oldest unmodified copies, got: \(result.workingCopies)")

        // Active and modified copies survive; only excess unmodified copies are reclaimed.
        #expect(fm.fileExists(atPath: active.directory.path), "active copy must survive startup cleanup")
        #expect(fm.fileExists(atPath: modified.directory.path), "modified copy must survive startup cleanup")
        #expect(fm.fileExists(atPath: unmodifiedNew.directory.path), "newest unmodified copy fits within capacity")
        #expect(!fm.fileExists(atPath: unmodifiedOld.directory.path))
        #expect(!fm.fileExists(atPath: unmodifiedMid.directory.path))
        #expect(try Data(contentsOf: modified.payload) == Data("tampered-content".utf8))

        // Every SHA-256 computed during startup cleanup must happen off the main thread.
        let hashes = hashObservation.values
        #expect(!hashes.isEmpty, "capacity candidates must be hashed during startup cleanup")
        #expect(hashes.allSatisfy { !$0.isMainThread }, "candidate SHA-256 must never run on the main thread")
        #expect(hashes.filter(\.isMainThread).isEmpty, "main-thread hash count must be zero")
        #expect(hashes.contains { canonicalPath($0.url) == canonicalPath(modified.payload) },
                "the same-size tampered candidate must be hashed once")
        #expect(!hashes.contains { canonicalPath($0.url) == canonicalPath(active.payload) },
                "the active copy must not be hashed")
        #expect(!hashes.contains { canonicalPath($0.url) == canonicalPath(unmodifiedNew.payload) },
                "the non-evicted newer copy must not be hashed")
    }
}

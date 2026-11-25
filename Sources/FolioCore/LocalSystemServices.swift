import Foundation
import AppKit
import CoreServices

// MARK: - Subprocess Helper

struct ProcessResult: Sendable {
    let terminationStatus: Int32
    let stdout: Data
    let stderr: Data

    var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

enum SubprocessRunner {
    static func run(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        timeout: TimeInterval = 30
    ) async throws -> ProcessResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executable)
                    process.arguments = arguments
                    if let cwd = currentDirectory {
                        process.currentDirectoryURL = cwd
                    }
                    if let env = environment {
                        var merged = ProcessInfo.processInfo.environment
                        for (k, v) in env { merged[k] = v }
                        process.environment = merged
                    }

                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    process.standardOutput = outPipe
                    process.standardError = errPipe

                    var inPipe: Pipe?
                    if stdinData != nil {
                        let pipe = Pipe()
                        process.standardInput = pipe
                        inPipe = pipe
                    } else {
                        process.standardInput = FileHandle.nullDevice
                    }

                    final class PipeState: @unchecked Sendable {
                        let lock = NSLock()
                        var outData = Data()
                        var errData = Data()
                        var finished = false
                    }
                    let state = PipeState()

                    let outHandle = outPipe.fileHandleForReading
                    let errHandle = errPipe.fileHandleForReading
                    let group = DispatchGroup()

                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let data = outHandle.readDataToEndOfFile()
                        state.lock.withLock { state.outData = data }
                        group.leave()
                    }

                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let data = errHandle.readDataToEndOfFile()
                        state.lock.withLock { state.errData = data }
                        group.leave()
                    }

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: VFSError.ioError("Failed to launch \(executable): \(error.localizedDescription)"))
                        return
                    }

                    if let data = stdinData, let pipe = inPipe {
                        DispatchQueue.global(qos: .userInitiated).async {
                            try? pipe.fileHandleForWriting.write(contentsOf: data)
                            try? pipe.fileHandleForWriting.close()
                        }
                    }

                    let timeoutWorkItem = DispatchWorkItem {
                        let shouldTerminate = state.lock.withLock { !state.finished }
                        if shouldTerminate && process.isRunning {
                            process.terminate()
                        }
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)

                    process.waitUntilExit()
                    timeoutWorkItem.cancel()
                    group.wait()

                    let result = state.lock.withLock { () -> ProcessResult in
                        state.finished = true
                        return ProcessResult(
                            terminationStatus: process.terminationStatus,
                            stdout: state.outData,
                            stderr: state.errData
                        )
                    }
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            // Task cancellation handled cooperatively by callers checking Task.checkCancellation().
        }
    }
}

// MARK: - FSEvents Directory Watcher (with DispatchSource fallback)

final class FSEventsWatcherBox: @unchecked Sendable {
    let targetURI: FileURI
    let targetPath: String
    let resolvedTargetPath: String
    let continuation: AsyncStream<FileSystemEvent>.Continuation
    private let lock = NSLock()
    var stream: FSEventStreamRef?
    let queue: DispatchQueue

    init(targetURI: FileURI, continuation: AsyncStream<FileSystemEvent>.Continuation) {
        self.targetURI = targetURI
        self.targetPath = Self.normalizePath(targetURI.path)
        self.resolvedTargetPath = Self.normalizePath(Self.resolveCanonicalPath(targetURI.path))
        self.continuation = continuation
        self.queue = DispatchQueue(label: "com.folio.fsevents.\(UUID().uuidString)", qos: .utility)
    }

    static func resolveCanonicalPath(_ raw: String) -> String {
        if let cPtr = Darwin.realpath(raw, nil) {
            defer { free(cPtr) }
            return String(cString: cPtr)
        }
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    }

    static func normalizePath(_ raw: String) -> String {
        var path = raw
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    func isTargetDirectory(_ normalizedPath: String) -> Bool {
        normalizedPath == targetPath || normalizedPath == resolvedTargetPath
    }

    func isDirectChild(_ normalizedPath: String) -> Bool {
        guard !isTargetDirectory(normalizedPath) else { return false }
        let parent = Self.normalizePath((normalizedPath as NSString).deletingLastPathComponent)
        return parent == targetPath || parent == resolvedTargetPath
    }

    func isAncestorOrSame(_ normalizedPath: String) -> Bool {
        if isTargetDirectory(normalizedPath) { return true }
        let prefix = normalizedPath == "/" ? "/" : normalizedPath + "/"
        return targetPath.hasPrefix(prefix) || resolvedTargetPath.hasPrefix(prefix)
    }

    func start(path: String) -> Bool {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let pathsToWatch = [resolvedTargetPath as CFString] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagFileEvents
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
            guard let info = clientCallBackInfo else { return }
            let box = Unmanaged<FSEventsWatcherBox>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []

            let rescanFlags = FSEventStreamEventFlags(
                kFSEventStreamEventFlagRootChanged |
                kFSEventStreamEventFlagMount |
                kFSEventStreamEventFlagUnmount
            )
            let mustScanFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
            let removedFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)
            let createdFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
            let renamedFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)
            let modifiedFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
            let xattrOrFinderFlag = FSEventStreamEventFlags(
                kFSEventStreamEventFlagItemXattrMod |
                kFSEventStreamEventFlagItemFinderInfoMod |
                kFSEventStreamEventFlagItemChangeOwner
            )
            let inodeMetaFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod)
            let isDirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)

            var needsReload = false

            for idx in 0..<min(numEvents, paths.count) {
                let normChanged = FSEventsWatcherBox.normalizePath(paths[idx])
                let flag = eventFlags[idx]

                // Root moved/unmounted or mount boundary changed -> reload current directory.
                if (flag & rescanFlags) != 0 {
                    if box.isAncestorOrSame(normChanged) || box.isDirectChild(normChanged) {
                        needsReload = true
                    }
                    continue
                }

                // Kernel dropped events: only rescan if it affects the watched directory itself or an ancestor.
                if (flag & mustScanFlag) != 0 {
                    if box.isAncestorOrSame(normChanged) {
                        needsReload = true
                    }
                    continue
                }

                // Events on the watched directory itself: ignore pure metadata/mtime touches;
                // only reload if the watched directory itself was removed or renamed.
                if box.isTargetDirectory(normChanged) {
                    if (flag & (removedFlag | renamedFlag)) != 0 {
                        needsReload = true
                    }
                    continue
                }

                // Strictly ignore deep subtree noise (e.g., ~/Library/**, .git/**, build caches).
                guard box.isDirectChild(normChanged) else {
                    continue
                }

                let childName = (normChanged as NSString).lastPathComponent
                let childURI = box.targetURI.appendingPathComponent(childName)

                let hasCreated = (flag & createdFlag) != 0
                let hasRemoved = (flag & removedFlag) != 0
                let hasRenamed = (flag & renamedFlag) != 0
                let hasModified = (flag & modifiedFlag) != 0
                let hasXattr = (flag & xattrOrFinderFlag) != 0
                let hasInodeMeta = (flag & inodeMetaFlag) != 0
                let isDirEvent = (flag & isDirFlag) != 0

                if hasCreated && hasRemoved {
                    if FileManager.default.fileExists(atPath: normChanged) {
                        box.continuation.yield(.created(childURI))
                    } else {
                        box.continuation.yield(.deleted(childURI))
                    }
                } else if hasRemoved {
                    box.continuation.yield(.deleted(childURI))
                } else if hasCreated {
                    box.continuation.yield(.created(childURI))
                } else if hasRenamed {
                    needsReload = true
                } else if hasModified || hasXattr {
                    box.continuation.yield(.modified(childURI))
                } else if hasInodeMeta && !isDirEvent {
                    // Ignore pure directory inode mtime churn caused by background activity inside child dirs.
                    box.continuation.yield(.modified(childURI))
                }
            }

            if needsReload {
                box.continuation.yield(.directoryReloadNeeded(box.targetURI))
            }
        }

        guard let streamRef = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.20,
            flags
        ) else {
            return false
        }

        FSEventStreamSetDispatchQueue(streamRef, queue)
        guard FSEventStreamStart(streamRef) else {
            FSEventStreamInvalidate(streamRef)
            FSEventStreamRelease(streamRef)
            return false
        }
        lock.withLock {
            self.stream = streamRef
        }
        return true
    }

    func stop() {
        let currentStream: FSEventStreamRef? = lock.withLock {
            let s = stream
            stream = nil
            return s
        }
        guard let s = currentStream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
    }
}

public enum DirectoryWatcher {
    public static func watch(uri: FileURI) -> AsyncStream<FileSystemEvent> {
        AsyncStream { continuation in
            guard let url = uri.localFileURL else {
                continuation.finish()
                return
            }

            let box = FSEventsWatcherBox(targetURI: uri, continuation: continuation)
            if box.start(path: url.path) {
                continuation.onTermination = { _ in
                    box.stop()
                }
                return
            }

            // Fallback to DispatchSourceFileSystemObject if FSEvents is unavailable for this path.
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else {
                continuation.finish()
                return
            }
            let queue = DispatchQueue(label: "com.folio.watcher.\(UUID().uuidString)", qos: .utility)
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename, .extend, .attrib],
                queue: queue
            )
            source.setEventHandler {
                continuation.yield(.directoryReloadNeeded(uri))
            }
            source.setCancelHandler {
                close(fd)
            }
            continuation.onTermination = { _ in
                source.cancel()
            }
            source.resume()
        }
    }
}

// MARK: - NSWorkspace Volume Eject & Mount Observation

enum VolumeEjectBridge {
    static func eject(url: URL) async throws {
        try await MainActor.run {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: url)
            } catch {
                throw VFSError.ioError("无法安全推出卷宗 \(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
    }

    static func observe() -> AsyncStream<[MountedVolume]> {
        final class ObserverBox: @unchecked Sendable {
            var tokens: [NSObjectProtocol] = []
            func removeAll() {
                let current = tokens
                tokens = []
                DispatchQueue.main.async {
                    let nc = NSWorkspace.shared.notificationCenter
                    for token in current {
                        nc.removeObserver(token)
                    }
                }
            }
        }

        return AsyncStream { continuation in
            continuation.yield(VolumeManager.mountedVolumes())
            let box = ObserverBox()
            let nc = NSWorkspace.shared.notificationCenter
            let names: [NSNotification.Name] = [
                NSWorkspace.didMountNotification,
                NSWorkspace.didUnmountNotification,
                NSWorkspace.didRenameVolumeNotification
            ]
            box.tokens = names.map { name in
                nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                    continuation.yield(VolumeManager.mountedVolumes())
                }
            }
            continuation.onTermination = { _ in
                box.removeAll()
            }
        }
    }
}

// MARK: - Spotlight Search Runner (NSMetadataQuery)

final class SpotlightQueryHolder: @unchecked Sendable {
    var query: NSMetadataQuery?
    var observers: [NSObjectProtocol] = []

    func stop() {
        let q = query
        let obs = observers
        query = nil
        observers = []
        DispatchQueue.main.async {
            for token in obs {
                NotificationCenter.default.removeObserver(token)
            }
            q?.stop()
        }
    }
}

enum SpotlightSearchRunner {
    static func search(query rawQuery: String, scope: FileURI?, limit: Int) -> AsyncStream<[FileItem]> {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return AsyncStream { $0.finish() }
        }

        return AsyncStream { continuation in
            let holder = SpotlightQueryHolder()
            continuation.onTermination = { _ in
                holder.stop()
            }

            DispatchQueue.main.async {
                let mdQuery = NSMetadataQuery()
                holder.query = mdQuery

                if let scopeURL = scope?.localFileURL {
                    mdQuery.searchScopes = [scopeURL]
                } else {
                    mdQuery.searchScopes = [NSMetadataQueryIndexedLocalComputerScope]
                }

                // Match display name or filesystem filename case- and diacritic-insensitively.
                mdQuery.predicate = NSPredicate(
                    format: "(%K CONTAINS[cd] %@) OR (%K CONTAINS[cd] %@)",
                    NSMetadataItemDisplayNameKey, trimmed,
                    NSMetadataItemFSNameKey, trimmed
                )
                mdQuery.sortDescriptors = [
                    NSSortDescriptor(key: NSMetadataItemFSContentChangeDateKey, ascending: false)
                ]

                let emitResults: @Sendable () -> Void = {
                    DispatchQueue.main.async {
                        guard let q = holder.query else { return }
                        q.disableUpdates()
                        let count = min(q.resultCount, max(1, limit))
                        var items: [FileItem] = []
                        items.reserveCapacity(count)
                        for i in 0..<count {
                            if let mdItem = q.result(at: i) as? NSMetadataItem,
                               let path = mdItem.value(forAttribute: NSMetadataItemPathKey) as? String {
                                let url = URL(fileURLWithPath: path)
                                if let fileItem = LocalFileProvider.buildFileItem(from: url) {
                                    items.append(fileItem)
                                }
                            }
                        }
                        q.enableUpdates()
                        continuation.yield(items)
                    }
                }

                let nc = NotificationCenter.default
                let updateObs = nc.addObserver(
                    forName: .NSMetadataQueryGatheringProgress,
                    object: mdQuery,
                    queue: .main
                ) { _ in
                    emitResults()
                }
                let finishObs = nc.addObserver(
                    forName: .NSMetadataQueryDidFinishGathering,
                    object: mdQuery,
                    queue: .main
                ) { _ in
                    emitResults()
                    holder.stop()
                    continuation.finish()
                }
                holder.observers = [updateObs, finishObs]

                if !mdQuery.start() {
                    holder.stop()
                    continuation.finish()
                }
            }
        }
    }
}

// MARK: - Git Status Async Probe

enum GitStatusProbe {
    private static var gitExecutable: String {
        let cltGit = "/Library/Developer/CommandLineTools/usr/bin/git"
        if FileManager.default.isExecutableFile(atPath: cltGit) {
            return cltGit
        }
        return "/usr/bin/git"
    }

    static func findGitRoot(startingAt url: URL) -> URL? {
        var current = url.standardizedFileURL
        let fm = FileManager.default
        var depth = 0
        while depth < 64 {
            let dotGit = current.appendingPathComponent(".git")
            if fm.fileExists(atPath: dotGit.path) {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
            depth += 1
        }
        return nil
    }

    static func probe(at url: URL) async -> GitRepoSummary? {
        guard let repoRoot = findGitRoot(startingAt: url) else {
            return nil
        }

        // Brief debounce to avoid spawning git repeatedly during rapid navigation.
        try? await Task.sleep(nanoseconds: 50_000_000)
        if Task.isCancelled { return nil }

        guard let result = try? await SubprocessRunner.run(
            executable: gitExecutable,
            arguments: [
                "-C", repoRoot.path,
                "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=normal"
            ],
            environment: ["DEVELOPER_DIR": "/Library/Developer/CommandLineTools"],
            timeout: 8
        ), result.terminationStatus == 0 else {
            return nil
        }

        return parsePorcelainV2(data: result.stdout, repoRoot: repoRoot)
    }

    private static func parsePorcelainV2(data: Data, repoRoot: URL) -> GitRepoSummary {
        var branch = "HEAD"
        var ahead = 0
        var behind = 0
        var statuses: [String: GitFileStatus] = [:]
        var changedCount = 0
        var degraded = false

        let rawRecords = data.split(separator: 0, omittingEmptySubsequences: true)
        let rootPath = repoRoot.standardizedFileURL.path

        var idx = 0
        while idx < rawRecords.count {
            guard let record = String(data: Data(rawRecords[idx]), encoding: .utf8) else {
                idx += 1
                continue
            }

            if record.hasPrefix("# branch.head ") {
                let name = String(record.dropFirst("# branch.head ".count))
                branch = name == "(detached)" ? "HEAD" : name
            } else if record.hasPrefix("# branch.ab ") {
                let parts = record.dropFirst("# branch.ab ".count).split(separator: " ")
                if parts.count >= 2 {
                    ahead = abs(Int(parts[0]) ?? 0)
                    behind = abs(Int(parts[1]) ?? 0)
                }
            } else if record.hasPrefix("1 ") {
                changedCount += 1
                if changedCount > 20_000 {
                    degraded = true
                } else {
                    let fields = record.split(separator: " ", maxSplits: 8)
                    if fields.count >= 9 {
                        let xy = String(fields[1])
                        let relPath = String(fields[8])
                        let status = mapXY(xy)
                        recordStatus(status, relativePath: relPath, repoRootPath: rootPath, into: &statuses)
                    }
                }
            } else if record.hasPrefix("2 ") {
                changedCount += 1
                if changedCount > 20_000 {
                    degraded = true
                } else {
                    let fields = record.split(separator: " ", maxSplits: 9)
                    if fields.count >= 10 {
                        let xy = String(fields[1])
                        let relPath = String(fields[9])
                        let status: GitFileStatus = xy.contains("R") ? .renamed : (xy.contains("C") ? .copied : mapXY(xy))
                        recordStatus(status, relativePath: relPath, repoRootPath: rootPath, into: &statuses)
                    }
                }
                // Next NUL-terminated entry in porcelain v2 is original path; skip it.
                idx += 1
            } else if record.hasPrefix("u ") {
                changedCount += 1
                if changedCount <= 20_000 {
                    let fields = record.split(separator: " ", maxSplits: 10)
                    if fields.count >= 11 {
                        recordStatus(.conflict, relativePath: String(fields[10]), repoRootPath: rootPath, into: &statuses)
                    }
                }
            } else if record.hasPrefix("? ") {
                changedCount += 1
                if changedCount > 20_000 {
                    degraded = true
                } else {
                    let relPath = String(record.dropFirst(2))
                    recordStatus(.untracked, relativePath: relPath, repoRootPath: rootPath, into: &statuses)
                }
            }
            idx += 1
        }

        if degraded {
            statuses.removeAll()
        }

        return GitRepoSummary(
            rootURI: FileURI.file(rootPath),
            branch: branch,
            ahead: ahead,
            behind: behind,
            changedCount: changedCount,
            isDegradedLargeRepo: degraded,
            fileStatuses: statuses
        )
    }

    private static func mapXY(_ xy: String) -> GitFileStatus {
        if xy.contains("U") { return .conflict }
        if xy.contains("D") { return .deleted }
        if xy.contains("A") { return .added }
        if xy.contains("R") { return .renamed }
        if xy.contains("C") { return .copied }
        if xy.contains("M") { return .modified }
        return .modified
    }

    private static func recordStatus(
        _ status: GitFileStatus,
        relativePath: String,
        repoRootPath: String,
        into statuses: inout [String: GitFileStatus]
    ) {
        let trimmedRel = relativePath.hasSuffix("/") ? String(relativePath.dropLast()) : relativePath
        let absPath = repoRootPath == "/" ? "/\(trimmedRel)" : "\(repoRootPath)/\(trimmedRel)"
        statuses[absPath] = status

        // Propagate modified/dirty indicator up to ancestor folders inside the repo.
        var parent = (absPath as NSString).deletingLastPathComponent
        while parent.count > repoRootPath.count && parent.hasPrefix(repoRootPath) {
            if statuses[parent] == nil {
                statuses[parent] = .modified
            }
            let nextParent = (parent as NSString).deletingLastPathComponent
            if nextParent == parent { break }
            parent = nextParent
        }
    }
}

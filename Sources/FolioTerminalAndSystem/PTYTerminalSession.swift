import AppKit
import Darwin
import FolioCore
import Foundation
import Observation
import os

/// Thread-safe POSIX PTY descriptor and child process controller.
private final class PTYHandleBox: @unchecked Sendable {
    private struct State {
        var masterFD: Int32 = -1
        var childPID: pid_t = 0
        var readSource: DispatchSourceRead?
        var readQueue: DispatchQueue?
        var writeQueue: PTYWriteQueue?
        var zdotdirURL: URL?
    }

    /// Identifies the dedicated read queue so `terminate()` can barrier on it from any thread
    /// without deadlocking when it is already running on that queue.
    static let readQueueKey = DispatchSpecificKey<UInt8>()

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func attachAndStartReading(
        masterFD: Int32,
        childPID: pid_t,
        zdotdirURL: URL?,
        queue: DispatchQueue,
        onData: @escaping @Sendable (Data, Bool) -> Void,
        onClosed: @escaping @Sendable () -> Void,
        onWriteOverflow: @escaping @Sendable () -> Void
    ) {
        // All descriptor writes go through the bounded, non-blocking write queue on its own
        // serial queue; the main thread only enqueues.
        let writeQueue = PTYWriteQueue(fd: masterFD, onOverflow: onWriteOverflow)

        let source = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var tempBuf = [UInt8](repeating: 0, count: 8192)
            var collected = Data()

            while true {
                // Stop before touching the descriptor once terminate() has detached it; this
                // keeps a late read handler from using an fd that is about to be closed.
                guard self.isFDCurrent(masterFD) else { return }
                let n = Darwin.read(masterFD, &tempBuf, tempBuf.count)
                if n > 0 {
                    collected.append(contentsOf: tempBuf[0..<n])
                } else if n == 0 {
                    onClosed()
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    }
                    if errno == EINTR {
                        continue
                    }
                    // EIO on macOS PTY indicates slave side closed (shell exited)
                    onClosed()
                    return
                }
            }

            if !collected.isEmpty {
                let busy = !self.isShellIdle()
                onData(collected, busy)
            }
        }

        lock.withLock { state in
            state.masterFD = masterFD
            state.childPID = childPID
            state.readSource = source
            state.readQueue = queue
            state.writeQueue = writeQueue
            state.zdotdirURL = zdotdirURL
        }
        source.resume()
    }

    /// Non-blocking enqueue: returns immediately, even for large pastes into a process that is
    /// not currently reading its input. The write queue drains asynchronously on its own queue.
    func write(_ data: Data) {
        let writeQueue = lock.withLock { $0.writeQueue }
        writeQueue?.enqueue(data)
    }

    /// True while `fd` is still the attached master descriptor (not detached by `terminate()`).
    func isFDCurrent(_ fd: Int32) -> Bool {
        lock.withLock { $0.masterFD == fd }
    }

    func resize(rows: UInt16, cols: UInt16) {
        let fd = lock.withLock { $0.masterFD }
        guard fd >= 0 else { return }
        var ws = winsize(
            ws_row: max(4, rows),
            ws_col: max(20, cols),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        _ = ioctl(fd, TIOCSWINSZ, &ws)
    }

    /// Uses `tcgetpgrp` on the PTY master fd to determine whether `zsh` itself owns the foreground
    /// (idle prompt) versus a child foreground command (`npm`, `vim`, `ssh`, etc.).
    func isShellIdle() -> Bool {
        let (fd, pid) = lock.withLock { ($0.masterFD, $0.childPID) }
        guard fd >= 0, pid > 0 else { return false }
        let fgPgrp = tcgetpgrp(fd)
        return fgPgrp == pid
    }

    func checkChildExited() -> Int32? {
        let pid = lock.withLock { $0.childPID }
        guard pid > 0 else { return nil }
        var status: Int32 = 0
        let waited = waitpid(pid, &status, WNOHANG)
        if waited == pid {
            lock.withLock { $0.childPID = 0 }
            return (status >> 8) & 0xFF
        }
        return nil
    }

    func terminate() {
        let snapshot = lock.withLock { state -> State in
            let copy = state
            state.masterFD = -1
            state.childPID = 0
            state.readSource = nil
            state.readQueue = nil
            state.writeQueue = nil
            state.zdotdirURL = nil
            return copy
        }

        // 1. Detach the read source and wait for any in-flight read handler to observe
        //    `masterFD == -1` and exit before the descriptor is closed.
        snapshot.readSource?.cancel()
        if let readQueue = snapshot.readQueue,
           DispatchQueue.getSpecific(key: Self.readQueueKey) == nil {
            readQueue.sync {}
        }

        // 2. Cancel the write queue: it clears pending bytes, cancels its write source, barriers
        //    on the write queue, and finally closes the master fd exactly once (no use-after-close
        //    from either handler).
        if let writeQueue = snapshot.writeQueue {
            writeQueue.cancelAndClose()
        } else if snapshot.masterFD >= 0 {
            Darwin.close(snapshot.masterFD)
        }

        if snapshot.childPID > 0 {
            Darwin.kill(snapshot.childPID, SIGHUP)
            var status: Int32 = 0
            _ = waitpid(snapshot.childPID, &status, WNOHANG)
        }
        if let zdot = snapshot.zdotdirURL {
            try? FileManager.default.removeItem(at: zdot)
        }
    }

    deinit {
        terminate()
    }
}

/// Manages a live macOS interactive `zsh` PTY session spawned via Darwin `forkpty()`
/// with bidirectional directory synchronization (active pane <-> shell via `tcgetpgrp` + OSC 7).
@MainActor
@Observable
public final class PTYTerminalSession {
    public private(set) var isRunning: Bool = false
    public private(set) var currentDirectory: URL
    public private(set) var terminalTitle: String = "zsh"
    public private(set) var hasForegroundProcess: Bool = false
    public private(set) var exitCode: Int32?
    public private(set) var commandHistory: [String] = []
    public private(set) var outputVersion: UInt64 = 0

    /// When enabled, navigating the active file pane silently `cd`s the shell whenever zsh is idle.
    public var isDirectorySyncEnabled: Bool = true

    /// When enabled, running `cd` inside the terminal fires `onDirectoryChangedFromTerminal`.
    public var isReverseSyncEnabled: Bool = true

    /// Fired whenever zsh emits an OSC 7 directory change initiated inside the terminal.
    public var onDirectoryChangedFromTerminal: ((FileURI) -> Void)?

    public var currentDirectoryURI: FileURI {
        FileURI.fileURL(currentDirectory)
    }

    public var isShellIdle: Bool {
        isRunning && handleBox.isShellIdle()
    }

    public let buffer = ANSITerminalBuffer()

    private let handleBox = PTYHandleBox()
    private let readQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.folio.terminal.pty.read", qos: .userInitiated)
        queue.setSpecific(key: PTYHandleBox.readQueueKey, value: 1)
        return queue
    }()
    private var lastProgrammaticSyncPath: String?
    private var lastProgrammaticSyncDate: Date = .distantPast
    private var lastRows: UInt16 = 24
    private var lastCols: UInt16 = 100

    public init(initialDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.currentDirectory = initialDirectory.standardizedFileURL
    }

    deinit {
        handleBox.terminate()
    }

    // MARK: - Lifecycle

    /// Starts an interactive `zsh` PTY session in the given directory (or currentDirectory if nil).
    public func start(in directory: URL? = nil) {
        stop()

        let startDir: URL
        if let dir = directory, FileManager.default.fileExists(atPath: dir.path) {
            startDir = dir.standardizedFileURL
        } else if FileManager.default.fileExists(atPath: currentDirectory.path) {
            startDir = currentDirectory.standardizedFileURL
        } else {
            startDir = FileManager.default.homeDirectoryForCurrentUser
        }

        currentDirectory = startDir
        exitCode = nil
        hasForegroundProcess = false
        buffer.clear()

        let zdotdirURL = createShellIntegrationZdotdir()

        // Prepare C-safe strings BEFORE forkpty() so child only calls async-signal-safe POSIX APIs.
        let shellPath = "/bin/zsh"
        let execPathC = strdup(shellPath)
        let cwdC = strdup(startDir.path)

        var argvC: [UnsafeMutablePointer<CChar>?] = [
            strdup(shellPath),
            strdup("-i"),
            nil
        ]

        var envDict = ProcessInfo.processInfo.environment
        envDict["TERM"] = "xterm-256color"
        envDict["COLORTERM"] = "truecolor"
        envDict["CLICOLOR"] = "1"
        envDict["TERM_PROGRAM"] = "Folio"
        if envDict["LANG"] == nil {
            envDict["LANG"] = "en_US.UTF-8"
        }
        if let existingZdot = envDict["ZDOTDIR"], !existingZdot.isEmpty {
            envDict["FOLIO_ORIG_ZDOTDIR"] = existingZdot
        } else {
            envDict.removeValue(forKey: "FOLIO_ORIG_ZDOTDIR")
        }
        if let zdotdirURL {
            envDict["ZDOTDIR"] = zdotdirURL.path
        }

        var envpC: [UnsafeMutablePointer<CChar>?] = envDict.map { key, value in
            strdup("\(key)=\(value)")
        }
        envpC.append(nil)

        var masterFD: Int32 = -1
        var ws = winsize(ws_row: lastRows, ws_col: lastCols, ws_xpixel: 0, ws_ypixel: 0)
        let pid = forkpty(&masterFD, nil, nil, &ws)

        if pid == 0 {
            // Child process: strictly async-signal-safe calls only.
            if let cwdC {
                _ = Darwin.chdir(cwdC)
            }
            if let execPathC {
                execve(execPathC, &argvC, &envpC)
            }
            Darwin._exit(127)
        }

        // Parent process: free all duplicated C strings immediately.
        if let execPathC { free(execPathC) }
        if let cwdC { free(cwdC) }
        for ptr in argvC where ptr != nil { free(ptr) }
        for ptr in envpC where ptr != nil { free(ptr) }

        guard pid > 0, masterFD >= 0 else {
            if let zdotdirURL {
                try? FileManager.default.removeItem(at: zdotdirURL)
            }
            isRunning = false
            appendSystemNotice("[无法启动 zsh 终端会话]")
            return
        }

        // Configure master fd as non-blocking & close-on-exec.
        let flags = fcntl(masterFD, F_GETFL)
        if flags >= 0 {
            _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)
        }
        _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)

        isRunning = true
        handleBox.attachAndStartReading(
            masterFD: masterFD,
            childPID: pid,
            zdotdirURL: zdotdirURL,
            queue: readQueue,
            onData: { [weak self] chunk, busy in
                Task { @MainActor [weak self] in
                    self?.consumeOutputChunk(chunk, isForegroundBusy: busy)
                }
            },
            onClosed: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handlePTYClosed()
                }
            },
            onWriteOverflow: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleWriteBufferOverflow()
                }
            }
        )
    }

    public func stop() {
        handleBox.terminate()
        isRunning = false
        hasForegroundProcess = false
    }

    public func restart(in directory: URL? = nil) {
        start(in: directory ?? currentDirectory)
    }

    // MARK: - Input & Control

    /// Enqueues text for the PTY. Returns immediately, even for large pastes: `handleBox.write`
    /// only buffers bytes on the bounded write queue, which flushes asynchronously off the main
    /// thread.
    public func sendInput(_ text: String) {
        guard isRunning, let data = text.data(using: .utf8) else { return }
        handleBox.write(data)
        refreshForegroundStateSoon()
    }

    /// Enqueues raw bytes for the PTY without blocking the main thread.
    public func sendData(_ data: Data) {
        guard isRunning else { return }
        handleBox.write(data)
        refreshForegroundStateSoon()
    }

    /// Sends a full shell command line followed by Return, recording it in `commandHistory`.
    public func sendCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, commandHistory.last != trimmed {
            commandHistory.append(trimmed)
            if commandHistory.count > 200 {
                commandHistory.removeFirst(commandHistory.count - 200)
            }
        }
        sendInput(command + "\r")
    }

    /// Sends `Ctrl+C` (SIGINT) to interrupt any running foreground command.
    public func sendInterrupt() {
        sendInput("\u{03}")
    }

    /// Clears the terminal scrollback and triggers zsh to redraw a clean prompt.
    public func clearScreen() {
        buffer.clear()
        outputVersion &+= 1
        if isRunning {
            sendInput("\u{0C}") // Ctrl+L
        }
    }

    /// Updates the PTY window dimensions (`TIOCSWINSZ`).
    public func resize(rows: Int, cols: Int) {
        let r = UInt16(clamping: max(4, rows))
        let c = UInt16(clamping: max(20, cols))
        guard r != lastRows || c != lastCols else { return }
        lastRows = r
        lastCols = c
        handleBox.resize(rows: r, cols: c)
    }

    // MARK: - Bidirectional Directory Sync

    /// Synchronizes the terminal's working directory to match Folio's active pane,
    /// ONLY when directory sync is enabled and the shell is idle (checked via `tcgetpgrp`).
    public func syncDirectory(to uri: FileURI) {
        guard uri.isLocal, let localURL = uri.localFileURL else { return }
        syncDirectory(to: localURL)
    }

    public func syncDirectory(to url: URL) {
        guard isDirectorySyncEnabled else { return }
        let normalized = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized.path, isDirectory: &isDir),
              isDir.boolValue else {
            return
        }

        if !isRunning {
            currentDirectory = normalized
            return
        }

        guard normalized.path != currentDirectory.standardizedFileURL.path else { return }

        // Only send cd when no foreground child process is running (`tcgetpgrp == childPID`).
        let idle = handleBox.isShellIdle()
        hasForegroundProcess = !idle
        guard idle else { return }

        let escaped = FileURI.fileURL(normalized).shellEscapedPath
        lastProgrammaticSyncPath = normalized.path
        lastProgrammaticSyncDate = Date()
        currentDirectory = normalized

        // Ctrl+U clears any partial stray input; leading space avoids polluting zsh history (`HIST_IGNORE_SPACE`).
        sendInput("\u{15} cd -- \(escaped)\r")
    }

    // MARK: - Rendering Helper

    public func renderedAttributedString(font: NSFont, isDark: Bool) -> NSAttributedString {
        buffer.attributedString(font: font, isDark: isDark)
    }

    // MARK: - Internal Handlers

    private func consumeOutputChunk(_ data: Data, isForegroundBusy: Bool) {
        hasForegroundProcess = isForegroundBusy
        buffer.feed(
            data,
            onOSC7Directory: { [weak self] path in
                self?.handleOSC7Directory(path)
            },
            onTitleChange: { [weak self] title in
                self?.terminalTitle = title
            }
        )
        outputVersion &+= 1
    }

    private func handleOSC7Directory(_ path: String) {
        let newURL = URL(fileURLWithPath: path).standardizedFileURL
        guard FileManager.default.fileExists(atPath: newURL.path) else { return }

        let previousPath = currentDirectory.standardizedFileURL.path
        currentDirectory = newURL
        hasForegroundProcess = !handleBox.isShellIdle()

        // Suppress feedback loop if this OSC 7 came from our own `syncDirectory(to:)` call.
        if let synced = lastProgrammaticSyncPath,
           synced == newURL.path,
           Date().timeIntervalSince(lastProgrammaticSyncDate) < 2.0 {
            lastProgrammaticSyncPath = nil
            return
        }

        if isReverseSyncEnabled && newURL.path != previousPath {
            onDirectoryChangedFromTerminal?(FileURI.fileURL(newURL))
        }
    }

    private func handlePTYClosed() {
        guard isRunning else { return }
        let code = handleBox.checkChildExited()
        exitCode = code
        handleBox.terminate()
        isRunning = false
        hasForegroundProcess = false
        appendSystemNotice("\r\n[进程已退出\(code.map { " (\($0))" } ?? "")]")
    }

    private func appendSystemNotice(_ message: String) {
        if let data = message.data(using: .utf8) {
            buffer.feed(data)
            outputVersion &+= 1
        }
    }

    /// The write queue reports overflow at most once per burst; show a gentle terminal notice
    /// instead of silently dropping paste content.
    private func handleWriteBufferOverflow() {
        guard isRunning else { return }
        appendSystemNotice("\r\n[输入过多，超出缓冲区的部分已被丢弃]\r\n")
    }

    private func refreshForegroundStateSoon() {
        let box = handleBox
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, self.isRunning else { return }
            self.hasForegroundProcess = !box.isShellIdle()
        }
    }

    /// Creates a lightweight temporary `ZDOTDIR` whose `.zshrc` loads the user's real `.zshrc`
    /// and installs a minimal `chpwd` OSC 7 directory sync hook without altering user dotfiles.
    private func createShellIntegrationZdotdir() -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folio-zdot-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let zshrc = #"""
            # Folio temporary ZDOTDIR wrapper — restores user's ZDOTDIR & sources ~/.zshrc
            if [[ -n "${FOLIO_ORIG_ZDOTDIR:-}" ]]; then
              export ZDOTDIR="$FOLIO_ORIG_ZDOTDIR"
            else
              unset ZDOTDIR
            fi
            unset FOLIO_ORIG_ZDOTDIR

            if [[ -f "${ZDOTDIR:-$HOME}/.zshrc" ]]; then
              source "${ZDOTDIR:-$HOME}/.zshrc"
            fi

            # Folio shell integration: omit space-prefixed sync commands from history & emit OSC 7 on chpwd
            setopt HIST_IGNORE_SPACE 2>/dev/null || true
            setopt NO_BEEP 2>/dev/null || true
            unsetopt PROMPT_SP 2>/dev/null || true

            __folio_osc7_notify() {
              printf '\033]7;file://%s%s\007' "${HOST:-localhost}" "$PWD"
            }
            autoload -Uz add-zsh-hook 2>/dev/null || true
            add-zsh-hook chpwd __folio_osc7_notify 2>/dev/null || true
            __folio_osc7_notify
            """#
            try zshrc.write(to: dir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
            return dir
        } catch {
            return nil
        }
    }
}

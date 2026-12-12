import Foundation
import os

// MARK: - Request / result types

public struct SpawnRequest: Sendable {
    /// Absolute path. Never resolved through PATH.
    public var executable: String
    public var arguments: [String]
    public var cwd: String
    /// The complete child environment. Nothing is inherited from the host process.
    public var environment: [String: String]
    /// Written to the child's stdin, which is then closed. `nil` closes stdin immediately.
    public var stdin: Data?
    /// Limit on the time the Mac is awake while it runs. When it elapses the whole process group is terminated.
    public var timeout: Duration
    /// Recorded in `ProcessLeases` while it runs, so a later launch can stop it if Platform dies first (agents and
    /// commands that run for a while; not quick git calls).
    public var leased: Bool

    public init(
        executable: String,
        arguments: [String] = [],
        cwd: String,
        environment: [String: String],
        stdin: Data? = nil,
        timeout: Duration,
        leased: Bool = false
    ) {
        self.executable = executable
        self.arguments = arguments
        self.cwd = cwd
        self.environment = environment
        self.stdin = stdin
        self.timeout = timeout
        self.leased = leased
    }
}

public struct ExitStatus: Sendable, Equatable {
    /// Set when the process called `exit`. `nil` when it died from a signal.
    public var exitCode: Int32?
    /// Set when the process was killed by a signal.
    public var signal: Int32?
    /// The host's timeout fired while the process was still running.
    public var timedOut: Bool
    /// `terminateGroup` was called while the process was still running.
    public var cancelled: Bool

    public init(exitCode: Int32?, signal: Int32?, timedOut: Bool = false, cancelled: Bool = false) {
        self.exitCode = exitCode
        self.signal = signal
        self.timedOut = timedOut
        self.cancelled = cancelled
    }

    /// SPEC §8: a command passes iff exit 0, no signal, no timeout, no cancel.
    public var isCleanSuccess: Bool {
        exitCode == 0 && signal == nil && !timedOut && !cancelled
    }

    /// Decodes a raw `waitpid` status word (the W* macros are not imported into Swift).
    init(rawWaitStatus raw: Int32, timedOut: Bool, cancelled: Bool) {
        let low = raw & 0x7f
        if low == 0 {
            self.init(exitCode: (raw >> 8) & 0xff, signal: nil, timedOut: timedOut, cancelled: cancelled)
        } else if low != 0x7f {
            self.init(exitCode: nil, signal: low, timedOut: timedOut, cancelled: cancelled)
        } else {
            // "Stopped" cannot be reported without WUNTRACED; treat as unknown.
            self.init(exitCode: nil, signal: nil, timedOut: timedOut, cancelled: cancelled)
        }
    }
}

public enum SubprocessError: Error, Sendable, Equatable {
    case executableNotAbsolute(String)
    case workingDirectoryMissing(String)
    case embeddedNUL
    case invalidEnvironmentKey(String)
    case pipeFailed(errno: Int32)
    case spawnSetupFailed(errno: Int32)
    case spawnFailed(executable: String, errno: Int32)
    case readFailed(errno: Int32)
}

public struct CollectedOutput: Sendable {
    public var stdout: [String]
    public var stderr: [String]
    public var status: ExitStatus
}

// MARK: - Subprocess

/// A child process that leads its own session and process group, so the host can
/// signal the child and everything it started in one call.
///
/// Guarantees:
/// - `pid` is also the process-group id and the session id. The child has no
///   controlling terminal, so nothing it runs can block on a `/dev/tty` prompt.
/// - Only fds 0/1/2 are inherited. Signal mask and dispositions are reset.
/// - Lines are split on `\n` only (a trailing `\r` is stripped). Invalid UTF-8 is
///   replaced, never thrown. A final unterminated line is still delivered.
/// - When the leader exits, any process still in its group is SIGKILLed before the
///   leader is reaped, so stdout/stderr always reach EOF and nothing outlives a run.
/// - Group signals are only sent while the leader is un-reaped, so a recycled pid
///   can never be signalled.
///
/// Known limitation (SPEC §5.3): a descendant that calls `setsid` leaves the group.
public final class Subprocess: Sendable {
    public let pid: pid_t
    public let stdoutLines: AsyncThrowingStream<String, Error>
    public let stderrLines: AsyncThrowingStream<String, Error>

    private struct State: Sendable {
        var status: ExitStatus?
        var timedOut = false
        var cancelled = false
        var waiters: [CheckedContinuation<ExitStatus, Never>] = []
        var timeoutTask: Task<Void, Never>?
    }

    private let state: OSAllocatedUnfairLock<State>

    private init(
        pid: pid_t,
        stdoutLines: AsyncThrowingStream<String, Error>,
        stderrLines: AsyncThrowingStream<String, Error>,
        state: OSAllocatedUnfairLock<State>
    ) {
        self.pid = pid
        self.stdoutLines = stdoutLines
        self.stderrLines = stderrLines
        self.state = state
    }

    // MARK: Spawn

    public static func spawn(_ r: SpawnRequest) throws -> Subprocess {
        guard r.executable.hasPrefix("/") else {
            throw SubprocessError.executableNotAbsolute(r.executable)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: r.cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SubprocessError.workingDirectoryMissing(r.cwd)
        }
        for key in r.environment.keys where key.isEmpty || key.contains("=") {
            throw SubprocessError.invalidEnvironmentKey(key)
        }
        let argvStrings = [r.executable] + r.arguments
        let envStrings = r.environment.keys.sorted().map { "\($0)=\(r.environment[$0] ?? "")" }
        for s in argvStrings + envStrings + [r.cwd] where s.utf8.contains(0) {
            throw SubprocessError.embeddedNUL
        }

        // Pipes. Every fd is closed on any failure path.
        var openFDs: [Int32] = []
        var spawned = false
        defer {
            if !spawned { for fd in openFDs { close(fd) } }
        }
        func makePipe() throws -> (read: Int32, write: Int32) {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else { throw SubprocessError.pipeFailed(errno: errno) }
            openFDs.append(contentsOf: ends)
            for fd in ends { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            return (ends[0], ends[1])
        }
        let stdinPipe = try makePipe()
        let stdoutPipe = try makePipe()
        let stderrPipe = try makePipe()

        func check(_ rc: Int32) throws {
            guard rc == 0 else { throw SubprocessError.spawnSetupFailed(errno: rc) }
        }

        var fileActions: posix_spawn_file_actions_t? = nil
        try check(posix_spawn_file_actions_init(&fileActions))
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        try check(posix_spawn_file_actions_adddup2(&fileActions, stdinPipe.read, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe.write, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&fileActions, stderrPipe.write, STDERR_FILENO))
        try check(posix_spawn_file_actions_addchdir_np(&fileActions, r.cwd))

        var attributes: posix_spawnattr_t? = nil
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var resetToDefault = sigset_t()
        sigfillset(&resetToDefault)
        sigdelset(&resetToDefault, SIGKILL)
        sigdelset(&resetToDefault, SIGSTOP)
        try check(posix_spawnattr_setsigmask(&attributes, &emptyMask))
        try check(posix_spawnattr_setsigdefault(&attributes, &resetToDefault))

        // SETSID: new session => new process group led by the child, no controlling tty.
        // CLOEXEC_DEFAULT: the child inherits nothing but the three dup2'd descriptors.
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        let argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, r.executable, &fileActions, &attributes, argv, envp)
        guard rc == 0 else {
            throw SubprocessError.spawnFailed(executable: r.executable, errno: rc)
        }
        spawned = true
        if r.leased { ProcessLeases.shared.add(pid) }
        close(stdinPipe.read)
        close(stdoutPipe.write)
        close(stderrPipe.write)

        let (stdoutStream, stdoutContinuation) = AsyncThrowingStream<String, Error>.makeStream()
        let (stderrStream, stderrContinuation) = AsyncThrowingStream<String, Error>.makeStream()
        let state = OSAllocatedUnfairLock(initialState: State())
        let process = Subprocess(pid: pid, stdoutLines: stdoutStream, stderrLines: stderrStream, state: state)

        startLineReader(fd: stdoutPipe.read, continuation: stdoutContinuation)
        startLineReader(fd: stderrPipe.read, continuation: stderrContinuation)
        startStdinWriter(fd: stdinPipe.write, data: r.stdin)
        startExitWaiter(pid: pid, state: state, leased: r.leased)
        process.armTimeout(r.timeout)
        return process
    }

    /// Spawns, collects both streams to EOF, and waits for exit. Cancelling the calling
    /// task terminates the process group.
    public static func run(_ r: SpawnRequest) async throws -> CollectedOutput {
        let process = try spawn(r)
        return try await withTaskCancellationHandler {
            async let out = collect(process.stdoutLines)
            async let err = collect(process.stderrLines)
            let status = await process.exitStatus()
            return CollectedOutput(stdout: try await out, stderr: try await err, status: status)
        } onCancel: {
            Task { await process.terminateGroup() }
        }
    }

    private static func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
        var lines: [String] = []
        for try await line in stream { lines.append(line) }
        return lines
    }

    // MARK: Exit

    /// Resolves once the leader has exited and been reaped. Does not wait for the output
    /// streams; callers that need a complete result must also drain both streams.
    public func exitStatus() async -> ExitStatus {
        await withCheckedContinuation { (continuation: CheckedContinuation<ExitStatus, Never>) in
            let finished = state.withLock { s -> ExitStatus? in
                if let status = s.status { return status }
                s.waiters.append(continuation)
                return nil
            }
            if let finished { continuation.resume(returning: finished) }
        }
    }

    /// SPEC §5.3 signature.
    public func waitForExit() async -> (exitCode: Int32?, signal: Int32?) {
        let status = await exitStatus()
        return (status.exitCode, status.signal)
    }

    public var hasExited: Bool {
        state.withLock { $0.status != nil }
    }

    // MARK: Termination

    /// SIGTERM to the whole group, then SIGKILL if the leader is still alive after `grace`.
    /// Returns after the leader has been reaped. Safe to call repeatedly and after exit.
    public func terminateGroup(grace: Duration = .seconds(5)) async {
        await terminate(grace: grace, becauseOfTimeout: false)
    }

    private func terminate(grace: Duration, becauseOfTimeout: Bool) async {
        let alreadyExited = state.withLock { s -> Bool in
            if s.status != nil { return true }
            if becauseOfTimeout { s.timedOut = true } else { s.cancelled = true }
            return false
        }
        if alreadyExited { return }

        signalGroup(SIGTERM)
        let deadline = ContinuousClock.now.advanced(by: grace)
        while ContinuousClock.now < deadline {
            if hasExited { return }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
        }
        signalGroup(SIGKILL)
        _ = await exitStatus()
    }

    /// Holds the same lock the reaper takes, so the group is only signalled while the
    /// leader's pid is still reserved (running or zombie). ESRCH is ignored.
    private func signalGroup(_ signal: Int32) {
        let pid = self.pid
        state.withLock { s in
            if s.status == nil { _ = kill(-pid, signal) }
        }
    }

    /// The limit counts time the Mac is awake (`SuspendingClock` stops while it sleeps): a lid closed for an hour
    /// doesn't make a command or an agent "time out" the moment the Mac wakes.
    private func armTimeout(_ timeout: Duration) {
        let task = Task.detached { [self] in
            do { try await Task.sleep(for: timeout, clock: .suspending) } catch { return }
            await self.terminate(grace: .seconds(5), becauseOfTimeout: true)
        }
        let alreadyExited = state.withLock { s -> Bool in
            if s.status != nil { return true }
            s.timeoutTask = task
            return false
        }
        if alreadyExited { task.cancel() }
    }

    // MARK: Background threads (blocking syscalls stay off the cooperative pool)

    private static func startExitWaiter(pid: pid_t, state: OSAllocatedUnfairLock<State>, leased: Bool) {
        Thread.detachNewThread {
            // Observe the exit without reaping, so the pid (== pgid) stays reserved.
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}

            let (status, waiters, timeoutTask) = state.withLock { s -> (ExitStatus, [CheckedContinuation<ExitStatus, Never>], Task<Void, Never>?) in
                // Sweep anything the leader left behind, then reap.
                _ = kill(-pid, SIGKILL)
                var raw: Int32 = 0
                var reaped: pid_t = -1
                repeat { reaped = waitpid(pid, &raw, 0) } while reaped == -1 && errno == EINTR
                let status = reaped == pid
                    ? ExitStatus(rawWaitStatus: raw, timedOut: s.timedOut, cancelled: s.cancelled)
                    : ExitStatus(exitCode: nil, signal: nil, timedOut: s.timedOut, cancelled: s.cancelled)
                s.status = status
                let waiters = s.waiters
                s.waiters = []
                let timeoutTask = s.timeoutTask
                s.timeoutTask = nil
                return (status, waiters, timeoutTask)
            }
            timeoutTask?.cancel()
            if leased { ProcessLeases.shared.remove(pid) }
            for waiter in waiters { waiter.resume(returning: status) }
        }
    }

    private static func startLineReader(fd: Int32, continuation: AsyncThrowingStream<String, Error>.Continuation) {
        Thread.detachNewThread {
            var pending: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            var consumerGone = false
            var failure: SubprocessError?

            func emit(_ bytes: ArraySlice<UInt8>) {
                if consumerGone { return }
                var line = bytes
                if line.last == 0x0D { line = line.dropLast() }
                if case .terminated = continuation.yield(String(decoding: line, as: UTF8.self)) {
                    consumerGone = true
                }
            }

            while true {
                let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    // Keep draining even if nobody is listening, so the child never blocks on a full pipe.
                    if consumerGone { continue }
                    var searchFrom = pending.count
                    pending.append(contentsOf: chunk[0..<count])
                    var lineStart = 0
                    while let newline = pending[searchFrom...].firstIndex(of: 0x0A) {
                        emit(pending[lineStart..<newline])
                        lineStart = newline + 1
                        searchFrom = lineStart
                    }
                    if lineStart > 0 { pending.removeFirst(lineStart) }
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    failure = .readFailed(errno: errno)
                    break
                }
            }
            if !pending.isEmpty { emit(pending[...]) }
            close(fd)
            if let failure {
                continuation.finish(throwing: failure)
            } else {
                continuation.finish()
            }
        }
    }

    private static func startStdinWriter(fd: Int32, data: Data?) {
        guard let data, !data.isEmpty else {
            close(fd)
            return
        }
        // A child that exits without reading must produce EPIPE here, not SIGPIPE in the host.
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread {
            data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let written = write(fd, base + offset, buffer.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written == -1 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
            close(fd)
        }
    }
}

import Foundation
import PlatformKit

/// Commands the host runs in a login shell for the user: dev servers, scripts, test runs. Each runs in its own
/// process group so Stop ends everything it started; output is kept in memory (the most recent lines) and
/// streamed to the UI in small batches.
actor TerminalManager {
    static let keptLines = 5_000
    static let lifetime: Duration = .seconds(7 * 24 * 3_600)

    private var order: [UUID] = []
    private var sessions: [UUID: TerminalSession] = [:]
    private var buffers: [UUID: [String]] = [:]
    private var processes: [UUID: Subprocess] = [:]
    private var stopping: Set<UUID> = []
    private var pending: [UUID: [String]] = [:]
    private var flushScheduled = false
    private let onEvent: @Sendable (EngineEvent) async -> Void

    init(onEvent: @escaping @Sendable (EngineEvent) async -> Void) {
        self.onEvent = onEvent
    }

    var list: [TerminalSession] { order.compactMap { sessions[$0] } }

    func session(_ id: UUID) -> TerminalSession? { sessions[id] }

    func output(_ id: UUID) -> [String] { buffers[id] ?? [] }

    /// The kept output with the number of its first line (counting every line the command printed), so the app can
    /// merge it with batches already on their way without showing lines twice.
    func numberedOutput(_ id: UUID) -> (lines: [String], firstLine: Int) {
        let lines = buffers[id] ?? []
        return (lines, (sessions[id]?.lineCount ?? lines.count) - lines.count)
    }

    func tail(_ id: UUID, lines: Int) -> [String] { Array((buffers[id] ?? []).suffix(lines)) }

    /// Starts `command` with `/bin/zsh -l -c` in `cwd`. The environment is the agents' allowlist plus PATH,
    /// with colour and auto-opened browsers turned off.
    @discardableResult
    func start(command: String, cwd: String, environment: [String: String], requestedBy: String? = nil,
               id: UUID = UUID()) throws -> TerminalSession {
        var env = environment
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        env["FORCE_COLOR"] = "0"
        env["BROWSER"] = "none"
        let process = try Subprocess.spawn(SpawnRequest(executable: "/bin/zsh", arguments: ["-l", "-c", command], cwd: cwd,
                                                        environment: env, timeout: Self.lifetime, leased: true))
        var session = TerminalSession(id: id, command: command, cwd: cwd, requestedBy: requestedBy)
        if sessions[id] != nil {
            session.startedAt = Date()
        } else {
            order.append(id)
        }
        sessions[id] = session
        buffers[id] = []
        pending[id] = nil
        processes[id] = process
        stopping.remove(id)
        Task { await onEvent(.terminalOutput(id: id, lines: [], firstLine: 0, replace: true)) }
        let stdout = process.stdoutLines, stderr = process.stderrLines
        Task { [weak self] in
            do { for try await line in stdout { await self?.append(id, line) } } catch {}
        }
        Task { [weak self] in
            do { for try await line in stderr { await self?.append(id, line) } } catch {}
        }
        Task { [weak self] in
            let status = await process.exitStatus()
            await self?.finished(id, process: process, status: status)
        }
        Task { await onEvent(.terminalsUpdated(list)) }
        return session
    }

    func stop(_ id: UUID) async {
        guard let process = processes[id], sessions[id]?.isRunning == true else { return }
        stopping.insert(id)
        await process.terminateGroup(grace: .seconds(3))
    }

    func restart(_ id: UUID, environment: [String: String]) async throws {
        guard let session = sessions[id] else { return }
        await stop(id)
        // The exit handler may still be on its way; wait briefly so the old run's status doesn't overwrite the new one.
        for _ in 0..<40 where sessions[id]?.isRunning == true { try? await Task.sleep(for: .milliseconds(50)) }
        try start(command: session.command, cwd: session.cwd, environment: environment, requestedBy: session.requestedBy, id: id)
    }

    func remove(_ id: UUID) async {
        await stop(id)
        order.removeAll { $0 == id }
        sessions[id] = nil
        buffers[id] = nil
        processes[id] = nil
        pending[id] = nil
        await onEvent(.terminalsUpdated(list))
    }

    func stopAll() async {
        for id in order where sessions[id]?.isRunning == true { await stop(id) }
    }

    func record(_ check: URLCheck, on id: UUID) async {
        guard sessions[id] != nil else { return }
        sessions[id]?.lastCheck = check
        await onEvent(.terminalsUpdated(list))
    }

    /// Waits until the command prints an address, exits, or `timeout` passes; whichever comes first.
    func settle(_ id: UUID, timeout: Duration) async -> TerminalSession? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard let session = sessions[id] else { return nil }
            if !session.isRunning || !session.urls.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        // Give a server a moment to finish starting after it prints its address.
        try? await Task.sleep(for: .milliseconds(400))
        return sessions[id]
    }

    // MARK: - Output

    private func append(_ id: UUID, _ raw: String) {
        guard sessions[id] != nil else { return }
        let line = TerminalText.clean(raw)
        var buffer = buffers[id] ?? []
        buffer.append(line)
        if buffer.count > Self.keptLines { buffer.removeFirst(buffer.count - Self.keptLines) }
        buffers[id] = buffer
        sessions[id]?.lineCount += 1
        if TerminalText.isErrorLine(line) { sessions[id]?.errorCount += 1 }
        for url in TerminalText.localURLs(in: line) where !(sessions[id]?.urls.contains(url) ?? true) {
            sessions[id]?.urls.append(url)
        }
        pending[id, default: []].append(line)
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            await self?.flush()
        }
    }

    private func flush() async {
        flushScheduled = false
        let batches = pending.map { id, lines in (id, lines, (sessions[id]?.lineCount ?? lines.count) - lines.count) }
        pending = [:]
        for (id, lines, first) in batches where !lines.isEmpty {
            await onEvent(.terminalOutput(id: id, lines: lines, firstLine: first, replace: false))
        }
        if !batches.isEmpty { await onEvent(.terminalsUpdated(list)) }
    }

    private func finished(_ id: UUID, process: Subprocess, status: ExitStatus) async {
        // A restart may already have replaced this process.
        guard processes[id] === process, var session = sessions[id] else { return }
        try? await Task.sleep(for: .milliseconds(150))   // let the readers drain the last lines
        await flush()
        session = sessions[id] ?? session
        session.finishedAt = Date()
        session.exitCode = status.exitCode
        if stopping.contains(id) {
            session.state = .stopped
        } else {
            session.state = status.exitCode == 0 ? .exited : .failed
        }
        sessions[id] = session
        stopping.remove(id)
        await onEvent(.terminalsUpdated(list))
    }
}

/// Fetches a local address the way a browser's first request would, to see whether a server answers.
enum URLChecker {
    static func check(_ urlString: String, timeout: TimeInterval = 6) async -> URLCheck {
        guard TerminalText.isLocal(urlString),
              let url = URL(string: urlString.replacingOccurrences(of: "://0.0.0.0", with: "://127.0.0.1")) else {
            return URLCheck(url: urlString, error: "Only local addresses (localhost) can be checked.")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let started = Date()
        do {
            let (data, response) = try await session.data(from: url)
            let ms = Int(Date().timeIntervalSince(started) * 1_000)
            let code = (response as? HTTPURLResponse)?.statusCode
            let body = String(decoding: data.prefix(256 * 1_024), as: UTF8.self)
            return URLCheck(url: urlString, statusCode: code, title: title(in: body), bytes: data.count, milliseconds: ms)
        } catch {
            let ms = Int(Date().timeIntervalSince(started) * 1_000)
            let message = (error as? URLError).map(describe) ?? error.localizedDescription
            return URLCheck(url: urlString, milliseconds: ms, error: message)
        }
    }

    static func title(in html: String) -> String? {
        guard let range = html.range(of: #"<title[^>]*>([^<]{0,200})</title>"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let tag = String(html[range])
        guard let open = tag.firstIndex(of: ">"), let close = tag.range(of: "</", options: .backwards) else { return nil }
        return String(tag[tag.index(after: open)..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func describe(_ error: URLError) -> String {
        switch error.code {
        case .cannotConnectToHost: "Nothing is listening there (connection refused)."
        case .timedOut: "No answer within the time limit."
        case .cannotFindHost: "That host name doesn't resolve."
        default: error.localizedDescription
        }
    }
}

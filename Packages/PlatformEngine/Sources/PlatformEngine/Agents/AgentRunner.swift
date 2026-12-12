import Foundation
import os
import PlatformKit

public struct AgentRunRequest: Sendable {
    public var runID: UUID
    public var adapter: any AgentAdapter
    public var executable: String
    public var role: AgentRole
    public var model: String?
    /// Thinking effort; nil = the CLI's default.
    public var effort: String?
    public var prompt: String
    /// JSON Schema the final response must match. `nil` for chat.
    public var schema: Data?
    public var cwd: String
    public var environment: [String: String]
    public var timeout: Duration
    public var runDirectory: URL
    public var cliVersion: String?
    public var capabilities: RunCapabilities
    /// The heartbeat timeout: when the CLI sends nothing for this long (awake time) while none of its tool calls is
    /// running, it is taken to have hung and is stopped (outcome `stalled`). Nil: only `timeout` applies.
    public var silenceLimit: Duration?

    public init(runID: UUID = UUID(), adapter: any AgentAdapter, executable: String, role: AgentRole, model: String?,
                effort: String? = nil, prompt: String, schema: Data?, cwd: String, environment: [String: String], timeout: Duration,
                runDirectory: URL, cliVersion: String? = nil, capabilities: RunCapabilities = RunCapabilities(),
                silenceLimit: Duration? = nil) {
        self.capabilities = capabilities
        self.silenceLimit = silenceLimit
        self.runID = runID
        self.adapter = adapter
        self.executable = executable
        self.role = role
        self.model = model
        self.effort = effort
        self.prompt = prompt
        self.schema = schema
        self.cwd = cwd
        self.environment = environment
        self.timeout = timeout
        self.runDirectory = runDirectory
        self.cliVersion = cliVersion
    }
}

/// Runs one headless agent process and persists everything about it under
/// `runs/<runID>/{request.json, stdout.jsonl, stderr.log, events.jsonl, final.txt, result.json}`.
/// Cancelling the calling task terminates the whole process group.
public enum AgentRunner {
    public static func run(
        _ request: AgentRunRequest,
        onEvent: @escaping @Sendable (AgentEvent) async -> Void
    ) async -> AgentResult {
        let startedAt = Date()
        let directory = request.runDirectory

        /// What starts, with its arguments; a CLI that can't read stdin gets the prompt as its last one.
        func launch(for invocation: AgentInvocation, prompt: String) -> (executable: String, arguments: [String]) {
            var arguments = request.adapter.arguments(for: invocation)
            if let prefix = request.adapter.promptArgumentPrefix { arguments.append(prefix + prompt) }
            return request.adapter.launch(executable: request.executable, arguments: arguments, invocation: invocation)
        }

        func failed(_ message: String) -> AgentResult {
            AgentResult(runID: request.runID, exitCode: nil, signal: nil, outcome: .error, startedAt: startedAt,
                        finishedAt: Date(), error: message, cliVersion: request.cliVersion)
        }

        // A CLI with no schema option gets the schema in the prompt.
        let prompt = Self.prompt(request.prompt, schema: request.adapter.takesSchema ? nil : request.schema)
        var schemaPath: String?
        let invocation: AgentInvocation
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let schema = request.schema {
                let url = directory.appendingPathComponent("schema.json")
                try schema.write(to: url, options: .atomic)
                schemaPath = url.path
            }
            invocation = AgentInvocation(
                role: request.role, model: request.model, effort: request.effort,
                schemaJSON: request.schema.map { String(decoding: $0, as: UTF8.self) },
                schemaPath: schemaPath, runDirectory: directory, capabilities: request.capabilities, workingDirectory: request.cwd
            )
            try request.adapter.prepare(invocation)
            // The environment is never written anywhere (SPEC §5.2).
            struct RequestRecord: Encodable {
                var runID: UUID, provider: String, role: String, executable: String, arguments: [String]
                var cwd: String, model: String?, effort: String?, cliVersion: String?, timeoutSeconds: Int64, startedAt: Date
            }
            let recorded = launch(for: invocation, prompt: "<prompt.txt>")
            try AtomicJSON.write(RequestRecord(
                runID: request.runID, provider: request.adapter.provider.rawValue, role: request.role.rawValue,
                executable: recorded.executable, arguments: recorded.arguments, cwd: request.cwd,
                model: request.model, effort: request.effort, cliVersion: request.cliVersion, timeoutSeconds: request.timeout.components.seconds,
                startedAt: startedAt
            ), to: directory.appendingPathComponent("request.json"))
            try Data(prompt.utf8).write(to: directory.appendingPathComponent("prompt.txt"), options: .atomic)
        } catch {
            return failed("Could not prepare the run directory: \(error.localizedDescription)")
        }

        let recorder: RunRecorder
        let process: Subprocess
        do {
            recorder = try RunRecorder(runID: request.runID, directory: directory, normalizer: request.adapter.makeNormalizer())
            let viaArgument = request.adapter.promptArgumentPrefix != nil
            let started = launch(for: invocation, prompt: prompt)
            process = try Subprocess.spawn(SpawnRequest(
                executable: started.executable, arguments: started.arguments, cwd: request.cwd,
                environment: request.environment, stdin: viaArgument ? nil : Data(prompt.utf8), timeout: request.timeout,
                leased: true
            ))
        } catch {
            return failed("Could not start \(request.adapter.provider.displayName): \(error)")
        }

        // The heartbeat: any output counts as a beat; silence only counts while none of the agent's tool calls (a build it
        // started, a helper agent) is in flight.
        let pulse = Pulse()
        let watchdog: Task<Void, Never>? = request.silenceLimit.map { limit in
            Task {
                let tick = min(Duration.seconds(30), limit / 4)
                while !Task.isCancelled {
                    do { try await Task.sleep(for: tick, clock: .suspending) } catch { return }
                    if pulse.silent(for: limit) {
                        Log.agents.notice("\(request.adapter.provider.rawValue, privacy: .public) run went silent for \(limit.components.seconds)s with no tool running; stopping it")
                        pulse.markStalled()
                        await process.terminateGroup()
                        return
                    }
                }
            }
        }
        // Unstructured tasks keep consuming buffered output when the caller is cancelled.
        // This task is always joined before reading the normalizer or returning the result.
        let drain = Task {
            await onEvent(recorder.record(.started(pid: process.pid)))
            async let stderrDone: Void = {
                do {
                    for try await line in process.stderrLines {
                        pulse.beat()
                        await onEvent(await recorder.stderr(line))
                    }
                } catch {}
            }()
            do {
                for try await line in process.stdoutLines {
                    pulse.beat()
                    for event in await recorder.stdout(line) {
                        pulse.observe(event.kind)
                        await onEvent(event)
                    }
                }
            } catch {}
            await stderrDone
            // Both streams have drained; only now is the exit status final for the caller.
            return await process.exitStatus()
        }
        let status = await withTaskCancellationHandler {
            await drain.value
        } onCancel: {
            Task { await process.terminateGroup() }
        }

        watchdog?.cancel()
        await onEvent(recorder.record(.finished(exitCode: status.exitCode)))
        let summary = await recorder.finish()
        let finalText = request.adapter.finalText(summary: summary, runDirectory: directory)
        let structured = summary.structuredOutputJSON ?? (request.schema == nil ? nil
            : request.adapter.takesSchema ? finalText : finalText.map { JSONText.lastObject(in: $0) ?? $0 })

        var outcome: AgentResult.Outcome = .success
        var errorMessage: String?
        if status.timedOut {
            outcome = .timeout
            errorMessage = "Timed out after \(request.timeout.components.seconds) seconds."
        } else if pulse.stalled {
            outcome = .stalled
            errorMessage = "Sent nothing for \(request.silenceLimit?.components.seconds ?? 0) seconds with no tool call running; stopped."
        } else if status.cancelled {
            outcome = .cancelled
            errorMessage = "Cancelled."
        } else if let failure = summary.failure {
            outcome = .error
            errorMessage = failure
        } else if !status.isCleanSuccess {
            outcome = .error
            let tail = await recorder.stderrTail
            errorMessage = "Exited with \(status.exitCode.map { "code \($0)" } ?? "signal \(status.signal ?? 0)")." + (tail.isEmpty ? "" : "\n\(tail)")
        } else if request.schema != nil, (structured ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Exit 0 without a final result is a protocol failure, not a success.
            outcome = .error
            errorMessage = "The CLI exited successfully but produced no final response."
        } else if request.schema == nil, (finalText ?? "").isEmpty {
            outcome = .error
            errorMessage = "The CLI exited successfully but produced no response."
        }

        var result = AgentResult(
            runID: request.runID, exitCode: status.exitCode, signal: status.signal, outcome: outcome, finalText: finalText,
            structuredOutputJSON: structured, sessionID: summary.sessionID, usage: summary.usage, startedAt: startedAt,
            finishedAt: Date(), error: errorMessage, cliVersion: request.cliVersion
        )
        result.quota = summary.quota
        if let finalText, !FileManager.default.fileExists(atPath: directory.appendingPathComponent("final.txt").path) {
            try? Data(finalText.utf8).write(to: directory.appendingPathComponent("final.txt"), options: .atomic)
        }
        try? AtomicJSON.write(result, to: directory.appendingPathComponent("result.json"))
        return result
    }

    /// Events of a finished or running run, read back from `events.jsonl`.
    /// The prompt, with the response's JSON schema spelled out for a CLI that has no schema option.
    static func prompt(_ prompt: String, schema: Data?) -> String {
        guard let schema else { return prompt }
        return prompt + """


            YOUR FINAL MESSAGE: only one JSON object, nothing before or after it (no Markdown fences), matching this JSON Schema:
            \(String(decoding: schema, as: UTF8.self))
            """
    }

    public static func loadEvents(runDirectory: URL, afterSequence: UInt64, limit: Int = 5_000) -> [AgentEvent] {
        guard let data = try? Data(contentsOf: runDirectory.appendingPathComponent("events.jsonl")) else { return [] }
        let decoder = AtomicJSON.decoder()
        var events: [AgentEvent] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let event = try? decoder.decode(AgentEvent.self, from: Data(line)), event.sequence > afterSequence {
                events.append(event)
            }
        }
        return Array(events.suffix(limit))
    }
}

/// Serialises sequence numbers, the normalizer and the log files for one run.
actor RunRecorder {
    private let runID: UUID
    private var normalizer: any AgentEventNormalizer
    private var sequence: UInt64 = 0
    private let stdoutLog: FileHandle
    private let stderrLog: FileHandle
    private let eventLog: FileHandle
    private let encoder = AtomicJSON.encoder(pretty: false)
    private var recentStderr: [String] = []

    init(runID: UUID, directory: URL, normalizer: any AgentEventNormalizer) throws {
        self.runID = runID
        self.normalizer = normalizer
        func open(_ name: String) throws -> FileHandle {
            let url = directory.appendingPathComponent(name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return try FileHandle(forWritingTo: url)
        }
        stdoutLog = try open("stdout.jsonl")
        stderrLog = try open("stderr.log")
        eventLog = try open("events.jsonl")
    }

    var stderrTail: String { recentStderr.suffix(15).joined(separator: "\n") }

    func record(_ kind: AgentEventKind) -> AgentEvent {
        sequence += 1
        let event = AgentEvent(runID: runID, sequence: sequence, kind: kind)
        if var data = try? encoder.encode(event) {
            data.append(UInt8(ascii: "\n"))
            try? eventLog.write(contentsOf: data)
        }
        return event
    }

    func stdout(_ line: String) -> [AgentEvent] {
        try? stdoutLog.write(contentsOf: Data((line + "\n").utf8))
        return normalizer.consume(line: line).map { record($0) }
    }

    func stderr(_ line: String) -> AgentEvent {
        try? stderrLog.write(contentsOf: Data((line + "\n").utf8))
        recentStderr.append(line)
        if recentStderr.count > 50 { recentStderr.removeFirst(recentStderr.count - 50) }
        return record(.stderr(text: line))
    }

    func finish() -> NormalizedSummary {
        try? stdoutLog.close()
        try? stderrLog.close()
        try? eventLog.close()
        return normalizer.summary
    }
}

/// A run's heartbeat: when the CLI last sent anything, and which of its tool calls are still running.
final class Pulse: Sendable {
    private struct State {
        var last = SuspendingClock.now
        var openTools: Set<String> = []
        var stalled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func beat() { state.withLock { $0.last = SuspendingClock.now } }

    func observe(_ kind: AgentEventKind) {
        state.withLock { state in
            switch kind {
            case .toolStart(let id, _, _): state.openTools.insert(id)
            case .toolEnd(let id, _): state.openTools.remove(id)
            default: break
            }
        }
    }

    /// Nothing for `limit` and no tool call running.
    func silent(for limit: Duration) -> Bool {
        state.withLock { $0.openTools.isEmpty && SuspendingClock.now - $0.last >= limit }
    }

    func markStalled() { state.withLock { $0.stalled = true } }
    var stalled: Bool { state.withLock { $0.stalled } }
}

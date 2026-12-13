import Foundation
import PlatformKit

/// `sandbox-exec -p <profile> kimi --agent-file <agent> --output-format stream-json --prompt=<prompt>`: Kimi Code in chats,
/// second reads and tasks.
///
/// Written against Tests/Fixtures/kimi-chat-readonly.jsonl, captured from Kimi Code 2.1.1. Confirmed there and in a
/// throwaway repository:
/// - `--prompt` mode approves every tool call by itself (it wrote a file and ran a shell command unasked), and it
///   can't be combined with `--plan`, `--yolo` or `--auto`; so the only safe way to run it headlessly is to take the
///   tools away. An agent file whose `tools:` allowlist is Read/Grep/Glob leaves the model nothing that writes or
///   runs: asked to create a file and run `ls`, it said it couldn't, read the README and answered;
/// - the prompt can't come from stdin (`-p -` is taken literally and `-p ""` is refused), so it goes in
///   `--prompt=…` (the `=` form, so a prompt that starts with "-" is never read as a flag);
/// - each stdout line is one JSON object: `role: assistant` with `content` and/or `tool_calls`, `role: tool` results,
///   and `role: meta` lines (`system.version`, `session.resume_hint`). No token usage is printed.
///
/// Kimi has no sandbox of its own, so Platform brings one: every run is inside `AgentSandbox` (writes only temporary
/// folders, its run folder and its own folder, not its settings or program; no credentials). As a worker
/// (`AgentAdapters.workerAdapter(for:)`) its agent file adds Write and Edit, never Bash, and the sandbox also lets it
/// write the task's worktree, never its `.git` link; Platform runs the checks. In every other role (chat, plan, review:
/// `AgentAdapters.leadAdapter(for:)`) its agent file is read-only and the sandbox lets it write nothing of the
/// repository. `AgentAdapters.adapter(for:)` never returns it: it gets no host scripts.
public struct KimiAdapter: AgentAdapter {
    let home: String
    public init(home: String = NSHomeDirectory()) { self.home = home }
    public var provider: AgentProvider { .kimi }
    /// `--agent-file` and `--output-format stream-json` with `--prompt` as seen in 2.1.1.
    public var minimumVersion: [Int]? { [2, 1, 0] }

    /// The agent file's name inside the run directory.
    static let agentFileName = "kimi-agent.md"

    /// Tools Kimi may use outside tasks: reading and searching only.
    public static let allowedTools = ["Read", "Grep", "Glob"]
    /// Named again as a denylist, which Kimi applies after the allowlist and checks before running a tool.
    public static let deniedTools = ["Write", "Edit", "Bash", "Agent", "AgentSwarm", "Skill", "FetchURL", "WebSearch",
                                     "CronCreate", "CronDelete", "TaskStop", "ExitPlanMode", "mcp__*"]
    /// A worker's tools: reading, searching and changing files, like a Claude Code worker. Never Bash: Platform runs the checks.
    public static let workerTools = ["Read", "Grep", "Glob", "Write", "Edit"]
    public static let workerDeniedTools = deniedTools.filter { !workerTools.contains($0) }

    /// Its own folder (login, sessions, logs), and what in it would run outside the sandbox next time if changed.
    var ownFolder: String { home + "/.kimi-code" }
    var lockedPaths: [String] { [ownFolder + "/config.toml", ownFolder + "/bin"] }

    public func arguments(for invocation: AgentInvocation) -> [String] {
        var arguments = [
            "--agent-file", invocation.runDirectory.appendingPathComponent(Self.agentFileName).path,
            "--output-format", "stream-json",
        ]
        if let model = invocation.model, !model.isEmpty { arguments += ["--model", model] }
        return arguments
    }

    public var promptArgumentPrefix: String? { "--prompt=" }

    public func prepare(_ invocation: AgentInvocation) throws {
        let file = invocation.role == .worker ? Self.workerAgentFile : Self.agentFile
        try Data(file.utf8).write(to: invocation.runDirectory.appendingPathComponent(Self.agentFileName), options: .atomic)
    }

    /// The schema goes in the prompt: Kimi has no schema option.
    public var takesSchema: Bool { false }

    public func launch(executable: String, arguments: [String], invocation: AgentInvocation) -> (executable: String, arguments: [String]) {
        AgentSandbox.launch(executable: executable, arguments: arguments, profile: sandboxProfile(invocation))
    }

    func sandboxProfile(_ invocation: AgentInvocation) -> String {
        AgentSandbox.profile(home: home, runDirectory: invocation.runDirectory.path, workingDirectory: invocation.workingDirectory,
                             writesWorkingDirectory: invocation.role == .worker, ownFolders: [ownFolder], lockedPaths: lockedPaths)
    }

    static func list(_ tools: [String]) -> String { tools.map { $0.contains("*") ? "\"\($0)\"" : $0 }.joined(separator: ", ") }

    /// A Kimi agent profile that can read, search and change files in the task's worktree, and run nothing.
    static var workerAgentFile: String {
        """
        ---
        name: platform-worker
        description: Does one task in Platform. Reads, searches and edits files in the current folder; never runs commands.
        tools: [\(list(workerTools))]
        disallowedTools: [\(list(workerDeniedTools))]
        subagents: []
        ---

        You are doing one task inside Platform, a Mac app that runs coding agents on a git repository. The current folder \
        is the task's own copy of the repository: read, search and edit files there, and only there. You cannot run \
        commands: Platform runs the repository's checks after you finish, and commits your changes itself. Follow the \
        instructions in the message. Your last message must be only the JSON report it asks for.
        """
    }

    /// A Kimi agent profile that can read and search, and nothing else.
    static var agentFile: String {
        """
        ---
        name: platform-chat
        description: Answers in a Platform chat. Reads and searches the repository; never changes files or runs commands.
        tools: [\(list(allowedTools))]
        disallowedTools: [\(list(deniedTools))]
        subagents: []
        ---

        You are answering in a chat inside Platform, a Mac app that runs coding agents on a git repository. You can read \
        and search files in the current folder. You cannot change files or run commands: Platform does every write \
        itself, after the user approves it. Follow the instructions in the message.
        """
    }

    public func makeNormalizer() -> any AgentEventNormalizer { KimiNormalizer() }

    /// Kimi Code has no non-interactive login check; a run that isn't signed in fails with its own message.
    public var loginCheckArguments: [String]? { nil }
    public func isLoggedIn(output: String, exitCode: Int32?) -> Bool { true }
    public var loginHint: String { "Run `kimi login` in a terminal." }

    /// Model aliases from `[models."…"]` in ~/.kimi-code/config.toml (with their `display_name`), and `default_model`.
    public func modelCatalog(home: String) -> (options: [ModelOption], defaultModel: String?) {
        let url = URL(fileURLWithPath: home).appendingPathComponent(".kimi-code/config.toml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ([], nil) }
        return Self.models(fromConfig: text)
    }

    static func models(fromConfig text: String) -> (options: [ModelOption], defaultModel: String?) {
        func value(_ line: Substring, key: String) -> String? {
            guard let eq = line.firstIndex(of: "="), line[..<eq].trimmingCharacters(in: .whitespaces) == key else { return nil }
            return line[line.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'")).nilIfEmpty
        }
        var options: [ModelOption] = []
        var defaultModel: String?
        var current: Int?
        var inTopLevel = true
        for raw in text.split(separator: "\n") {
            let line = Substring(raw.trimmingCharacters(in: .whitespaces))
            if line.hasPrefix("[") {
                inTopLevel = false
                current = nil
                // [models."kimi-code/k3"] or [models.k3], but not [models."x".something]
                guard line.hasPrefix("[models."), line.hasSuffix("]") else { continue }
                var name = String(line.dropFirst("[models.".count).dropLast())
                if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
                guard !name.isEmpty, !name.contains("\""), !name.contains("[") else { continue }
                options.append(ModelOption(id: name, name: name))
                current = options.count - 1
                continue
            }
            if inTopLevel, let model = value(line, key: "default_model") { defaultModel = model }
            if let i = current, let display = value(line, key: "display_name") { options[i].name = display }
        }
        return (options, defaultModel)
    }
}

struct KimiNormalizer: AgentEventNormalizer {
    private(set) var summary = NormalizedSummary()

    mutating func consume(line: String) -> [AgentEventKind] {
        guard let object = JSONText.object(line), let role = object["role"] as? String else { return [.raw(json: line)] }
        switch role {
        case "assistant":
            var events: [AgentEventKind] = []
            if let text = object["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                summary.finalText = text
                events.append(.message(text: text))
            }
            for call in object["tool_calls"] as? [[String: Any]] ?? [] {
                let function = call["function"] as? [String: Any] ?? [:]
                events.append(.toolStart(id: call["id"] as? String ?? "", name: function["name"] as? String ?? "tool",
                                         inputJSON: function["arguments"] as? String ?? "{}"))
            }
            return events.isEmpty ? [.raw(json: line)] : events
        case "tool":
            return [.toolEnd(id: object["tool_call_id"] as? String ?? "", outputJSON: JSONText.string(["output": object["content"] ?? ""]))]
        case "meta":
            if object["type"] as? String == "session.resume_hint" { summary.sessionID = object["session_id"] as? String }
            if object["type"] as? String == "error" {
                let message = object["message"] as? String ?? object["content"] as? String ?? line
                summary.failure = message
                return [.error(message: message)]
            }
            return [.raw(json: line)]
        default:
            return [.raw(json: line)]
        }
    }
}

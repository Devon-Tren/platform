import Foundation
import PlatformKit

/// `claude -p --output-format stream-json` (SPEC §5.1).
///
/// Written against Tests/Fixtures/claude-{planner,worker,auth-error}.jsonl, captured from
/// Claude Code 2.1.335. Confirmed there:
/// - every flag below is accepted and the prompt is read from stdin;
/// - with `--json-schema` the model answers through a `StructuredOutput` tool call, and the final
///   `result` event carries the validated object in `structured_output` (and as a string in `result`);
/// - a failed run can report `subtype: "success"` with `is_error: true`, so `is_error` decides failure;
/// - a worker with `acceptEdits` and Read/Glob/Grep/Edit/Write edits files in a linked worktree
///   with no permission denials, and never touches the root repository;
/// - usage and `total_cost_usd` sit on the `result` event.
/// `--safe-mode` disables CLAUDE.md, skills, plugins, hooks and MCP servers (per `claude --help`).
public struct ClaudeAdapter: AgentAdapter {
    public init() {}
    public var provider: AgentProvider { .claude }
    /// `--permission-prompts` needs 2.1.259.
    public var minimumVersion: [Int]? { [2, 1, 259] }

    public func arguments(for invocation: AgentInvocation) -> [String] {
        let worker = invocation.role == .worker
        let capabilities = invocation.capabilities
        var tools = worker ? ["Read", "Glob", "Grep", "Edit", "Write"] : ["Read", "Glob", "Grep"]
        var allowed: [String] = []
        // A worker may run exactly the host's own check and screenshot scripts, which live outside every folder it can
        // write, and the host's `run` and `browse` scripts with any arguments: they confine what happens themselves
        // (a sandbox that writes only the worktree and reaches only this Mac; a throwaway browser on the local app).
        // No other command and no other pattern. Everything else the host still does itself.
        let commands = worker ? capabilities.commands.filter(RunCapabilities.isExact) : []
        let scripts = worker ? capabilities.scriptsWithArguments.filter(RunCapabilities.isHostScript) : []
        if !commands.isEmpty || !scripts.isEmpty {
            tools.append("Bash")
            allowed += commands.map { "Bash(\($0))" }
            allowed += scripts.flatMap { ["Bash(\($0))", "Bash(\($0) *)"] }
        }
        // Helpers of its own, in parallel: same tools, same rules, same permission mode.
        if capabilities.helpers, RunCapabilities.mayUseHelpers(invocation.role) {
            tools.append("Task")
            allowed.append("Task")
        }
        if capabilities.webResearch, RunCapabilities.mayResearch(invocation.role) {
            tools += ["WebSearch", "WebFetch"]
            allowed += ["WebSearch", "WebFetch"]
        }
        var arguments = [
            "-p",
            "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--safe-mode",
            "--no-session-persistence",
            // None of the user's own settings files: their extra folders and allow rules would reach past the
            // worktree (`additionalDirectories` gave workers write access elsewhere; saved `Bash(…)` rules would run).
            "--setting-sources", "",
            // Planners, chats and reviewers only read.
            "--permission-mode", worker ? "acceptEdits" : "plan",
            "--permission-prompts", "none",
            "--tools", tools.joined(separator: ","),
        ]
        if !allowed.isEmpty { arguments += ["--allowedTools"] + allowed }
        for directory in capabilities.extraDirectories { arguments += ["--add-dir", directory] }
        arguments += ["--disallowedTools", "mcp__*", "--strict-mcp-config"]
        if let schema = invocation.schemaJSON { arguments += ["--json-schema", schema] }
        // With the settings files off, the user's default model and effort are passed on explicitly.
        let defaults = Self.userDefaults(home: NSHomeDirectory())
        if let model = invocation.model?.nilIfEmpty ?? defaults.model { arguments += ["--model", model] }
        if let effort = invocation.effort?.nilIfEmpty ?? defaults.effort { arguments += ["--effort", effort] }
        return arguments
    }

    /// `model` and `effortLevel` from ~/.claude/settings.json (plain names only).
    static func userDefaults(home: String) -> (model: String?, effort: String?) {
        let settings = URL(fileURLWithPath: home).appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: settings), let object = JSONText.object(String(decoding: data, as: UTF8.self)) else {
            return (nil, nil)
        }
        func plain(_ value: Any?) -> String? {
            guard let text = (value as? String)?.nilIfEmpty, text.allSatisfy({ $0.isLetter || $0.isNumber || "-._[]".contains($0) }) else { return nil }
            return text
        }
        return (plain(object["model"]), plain(object["effortLevel"]))
    }

    public func makeNormalizer() -> any AgentEventNormalizer { ClaudeNormalizer() }

    public var loginCheckArguments: [String]? { ["auth", "status"] }
    public func isLoggedIn(output: String, exitCode: Int32?) -> Bool {
        guard let start = output.firstIndex(of: "{"), let object = JSONText.object(String(output[start...])) else { return false }
        return object["loggedIn"] as? Bool == true
    }
    public var loginHint: String { "Run `claude auth login` in a terminal." }

    /// Claude Code takes these aliases for the newest model of each family (`claude --help`).
    public func modelCatalog(home: String) -> (options: [ModelOption], defaultModel: String?) {
        let options = [
            ModelOption(id: "fable", name: "Fable", detail: "Most capable"),
            ModelOption(id: "opus", name: "Opus", detail: "Deep reasoning"),
            ModelOption(id: "sonnet", name: "Sonnet", detail: "Fast and capable"),
            ModelOption(id: "haiku", name: "Haiku", detail: "Fastest"),
        ]
        let settings = URL(fileURLWithPath: home).appendingPathComponent(".claude/settings.json")
        let model = (try? Data(contentsOf: settings)).flatMap { JSONText.object(String(decoding: $0, as: UTF8.self)) }?["model"] as? String
        return (options, model?.nilIfEmpty)
    }

    /// `claude --effort <level>`; the default is `effortLevel` in ~/.claude/settings.json.
    public func effortCatalog(home: String) -> (levels: [String], defaultEffort: String?) {
        let settings = URL(fileURLWithPath: home).appendingPathComponent(".claude/settings.json")
        let level = (try? Data(contentsOf: settings)).flatMap { JSONText.object(String(decoding: $0, as: UTF8.self)) }?["effortLevel"] as? String
        return (["low", "medium", "high", "xhigh", "max"], level?.nilIfEmpty)
    }
}

struct ClaudeNormalizer: AgentEventNormalizer {
    private var final = NormalizedSummary()
    private var streamingMessageIDs: [String: String] = [:]
    private var messageUsage: [String: AgentUsage] = [:]

    private static var counters: [WritableKeyPath<AgentUsage, Int?>] {
        [\.inputTokens, \.outputTokens, \.cachedInputTokens, \.cacheCreationInputTokens, \.reasoningOutputTokens]
    }

    var summary: NormalizedSummary {
        guard final.usage == nil, !messageUsage.isEmpty else { return final }
        let snapshots = messageUsage.sorted { $0.key < $1.key }.map(\.value)
        var usage = AgentUsage(rawJSON: JSONText.string(snapshots.compactMap { JSONText.object($0.rawJSON) }), isPartial: true)
        for counter in Self.counters {
            for value in snapshots.compactMap({ $0[keyPath: counter] }) {
                let (sum, overflow) = (usage[keyPath: counter] ?? 0).addingReportingOverflow(value)
                usage[keyPath: counter] = overflow ? Int.max : sum
            }
        }
        var partial = final
        partial.usage = usage
        return partial
    }

    private static func parseUsage(_ usage: [String: Any], cost: Double? = nil) -> AgentUsage {
        AgentUsage(
            inputTokens: JSONText.int(usage["input_tokens"]),
            outputTokens: JSONText.int(usage["output_tokens"]),
            cachedInputTokens: JSONText.int(usage["cache_read_input_tokens"]),
            cacheCreationInputTokens: JSONText.int(usage["cache_creation_input_tokens"]),
            reasoningOutputTokens: JSONText.int((usage["output_tokens_details"] as? [String: Any])?["thinking_tokens"]),
            reportedCostUSD: cost,
            rawJSON: JSONText.string(usage)
        )
    }

    /// Claude Code's `rate_limit_event`: every subscription window it reports, and whether it refused the run.
    static func parseQuota(_ info: [String: Any], now: Date = Date()) -> ProviderQuota {
        func date(_ value: Any?) -> Date? { JSONText.int(value).map { Date(timeIntervalSince1970: TimeInterval($0)) } }
        var windows: [QuotaWindow] = []
        if let unified = info["unifiedWindows"] as? [String: Any] {
            for (name, value) in unified.sorted(by: { $0.key < $1.key }) {
                guard let window = value as? [String: Any], let utilization = window["utilization"] as? Double else { continue }
                windows.append(QuotaWindow(name: name, utilization: utilization, resetsAt: date(window["resetsAt"])))
            }
        } else if let utilization = info["utilization"] as? Double {
            windows.append(QuotaWindow(name: info["rateLimitType"] as? String ?? "limit", utilization: utilization,
                                       resetsAt: date(info["resetsAt"])))
        }
        let refused = (info["status"] as? String).map { $0 == "rejected" } ?? false
        return ProviderQuota(provider: .claude, windows: windows,
                             limitedUntil: refused ? (date(info["resetsAt"]) ?? now.addingTimeInterval(30 * 60)) : nil,
                             observedAt: now, source: "Claude Code")
    }

    /// Start, assistant blocks and deltas can repeat cumulative counters for the same model message.
    private mutating func recordUsage(_ payload: Any?, messageID: String) {
        guard let payload = payload as? [String: Any] else { return }
        let latest = Self.parseUsage(payload)
        var usage = messageUsage[messageID] ?? AgentUsage(rawJSON: latest.rawJSON)
        for counter in Self.counters {
            guard let value = latest[keyPath: counter], value >= 0 else { continue }
            usage[keyPath: counter] = max(usage[keyPath: counter] ?? 0, value)
        }
        usage.rawJSON = latest.rawJSON
        messageUsage[messageID] = usage
    }

    mutating func consume(line: String) -> [AgentEventKind] {
        guard let object = JSONText.object(line), let type = object["type"] as? String else { return [.raw(json: line)] }
        switch type {
        case "rate_limit_event":
            if let info = object["rate_limit_info"] as? [String: Any] { final.quota = Self.parseQuota(info) }
            return []

        case "system":
            if object["subtype"] as? String == "init" { final.sessionID = object["session_id"] as? String }
            // Progress pings with nothing to show. Any other subtype is kept as raw.
            return ["status", "thinking_tokens"].contains(object["subtype"] as? String ?? "") ? [] : [.raw(json: line)]

        case "assistant":
            guard let message = object["message"] as? [String: Any] else { return [.raw(json: line)] }
            if let id = message["id"] as? String { recordUsage(message["usage"], messageID: id) }
            guard let content = message["content"] as? [[String: Any]] else {
                return [.raw(json: line)]
            }
            var events: [AgentEventKind] = []
            for block in content {
                switch block["type"] as? String {
                case "text":
                    if let text = block["text"] as? String, !text.isEmpty {
                        final.finalText = text
                        events.append(.message(text: text))
                    }
                case "tool_use":
                    events.append(.toolStart(id: block["id"] as? String ?? "", name: block["name"] as? String ?? "tool",
                                             inputJSON: JSONText.string(block["input"] ?? [:] as [String: Any])))
                case "thinking", "redacted_thinking":
                    break
                default:
                    events.append(.raw(json: JSONText.string(block)))
                }
            }
            return events

        case "user":
            guard let message = object["message"] as? [String: Any], let content = message["content"] as? [[String: Any]] else {
                return []
            }
            return content.compactMap { block in
                guard block["type"] as? String == "tool_result" else { return nil }
                return .toolEnd(id: block["tool_use_id"] as? String ?? "", outputJSON: JSONText.string(block["content"] ?? ""))
            }

        case "stream_event":
            guard let event = object["event"] as? [String: Any] else { return [] }
            let parent = object["parent_tool_use_id"] as? String ?? ""
            switch event["type"] as? String {
            case "message_start":
                if let message = event["message"] as? [String: Any], let id = message["id"] as? String {
                    streamingMessageIDs[parent] = id
                    recordUsage(message["usage"], messageID: id)
                }
            case "message_delta":
                if let id = streamingMessageIDs[parent] { recordUsage(event["usage"], messageID: id) }
            case "message_stop":
                streamingMessageIDs.removeValue(forKey: parent)
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let text = delta["text"] as? String { return [.textDelta(text: text)] }
            default: break
            }
            return []

        case "result":
            var events: [AgentEventKind] = []
            if let usage = object["usage"] as? [String: Any] {
                let parsed = Self.parseUsage(usage, cost: JSONText.double(object["total_cost_usd"]))
                final.usage = parsed
                events.append(.usage(parsed))
            }
            let text = object["result"] as? String
            if let text { final.finalText = text }
            if let structured = object["structured_output"], !(structured is NSNull) {
                final.structuredOutputJSON = JSONText.string(structured)
            }
            if object["is_error"] as? Bool == true {
                let message = text ?? "Claude Code reported an error (\(object["subtype"] as? String ?? "unknown"))."
                final.failure = message
                events.append(.error(message: message))
            }
            return events

        default:
            return [.raw(json: line)]
        }
    }
}

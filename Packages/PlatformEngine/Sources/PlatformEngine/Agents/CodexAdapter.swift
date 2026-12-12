import Foundation
import PlatformKit

/// `codex exec --json` (SPEC §5.1). Written against Tests/Fixtures/codex-{planner,worker}.jsonl,
/// captured from codex-cli 0.173.0. Confirmed there: the prompt is read from stdin with a
/// trailing `-`, `exec` never waits for an approval, `--output-schema` accepts the plan and
/// report schemas, and `workspace-write` edits land in a linked worktree.
///
/// Every run leaves the user's own Codex setup out (`isolation`), as Claude Code runs do with `--setting-sources ""`:
/// `~/.codex/config.toml` would add MCP servers and plugins that run outside the sandbox (a Node REPL, a browser,
/// computer use), a `notify` program, and a trust list that lets a repository's own `.codex/config.toml` add more; its
/// `.rules` files let commands run outside the sandbox. The login in `~/.codex` is still used. Only the user's default
/// model, effort and service tier are carried over (`userDefaults`).
public struct CodexAdapter: AgentAdapter {
    /// Leaves out `~/.codex/config.toml` (and with it every project's trust, so no repository config either) and the
    /// user's and repository's execpolicy `.rules`. Pinned by `EngineComponentTests`.
    public static let isolation = ["--ignore-user-config", "--ignore-rules"]

    public init() {}
    public var provider: AgentProvider { .codex }
    /// The first version checked with `isolation` (`--ignore-user-config`, `--ignore-rules`).
    public var minimumVersion: [Int]? { [0, 173, 0] }

    public func arguments(for invocation: AgentInvocation) -> [String] {
        arguments(for: invocation, defaults: Self.userDefaults(home: NSHomeDirectory()))
    }

    func arguments(for invocation: AgentInvocation, defaults: Defaults) -> [String] {
        var arguments = ["exec", "--json", "--sandbox", invocation.role == .worker ? "workspace-write" : "read-only", "--ephemeral"]
        arguments += Self.isolation
        if let schemaPath = invocation.schemaPath { arguments += ["--output-schema", schemaPath] }
        arguments += ["-o", invocation.runDirectory.appendingPathComponent("final.txt").path]
        // With config.toml left out, the user's default model, effort and service tier are passed on explicitly.
        if let model = invocation.model?.nilIfEmpty ?? defaults.model { arguments += ["--model", model] }
        // Only plain levels reach the command line, so the value needs no escaping; anything else is left out.
        if let effort = invocation.effort?.nilIfEmpty ?? defaults.effort, effort.allSatisfy({ $0.isLetter }) {
            arguments += ["-c", "model_reasoning_effort=\"\(effort)\""]
        }
        if let tier = defaults.serviceTier { arguments += ["-c", "service_tier=\"\(tier)\""] }
        let capabilities = invocation.capabilities
        if capabilities.webResearch, RunCapabilities.mayResearch(invocation.role) { arguments += ["-c", "web_search=\"live\""] }
        // A worker's screenshots folder; reading needs nothing, Codex reads everywhere.
        if invocation.role == .worker { for directory in capabilities.extraDirectories { arguments += ["--add-dir", directory] } }
        for image in capabilities.images { arguments.append("--image=\(image)") }
        arguments.append("-")
        return arguments
    }

    public func makeNormalizer() -> any AgentEventNormalizer { CodexNormalizer() }

    /// `-o` writes the last agent message; prefer it over the stream when it exists.
    public func finalText(summary: NormalizedSummary, runDirectory: URL) -> String? {
        let file = runDirectory.appendingPathComponent("final.txt")
        if let text = try? String(contentsOf: file, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return summary.finalText
    }

    public var loginCheckArguments: [String]? { ["login", "status"] }
    public func isLoggedIn(output: String, exitCode: Int32?) -> Bool {
        exitCode == 0 && output.lowercased().contains("logged in") && !output.lowercased().contains("not logged in")
    }
    public var loginHint: String { "Run `codex login` in a terminal." }

    /// Codex keeps the models it offers in `~/.codex/models_cache.json`; hidden ones are left out.
    public func modelCatalog(home: String) -> (options: [ModelOption], defaultModel: String?) {
        let codex = URL(fileURLWithPath: home).appendingPathComponent(".codex", isDirectory: true)
        var options: [ModelOption] = []
        if let data = try? Data(contentsOf: codex.appendingPathComponent("models_cache.json")),
           let object = JSONText.object(String(decoding: data, as: UTF8.self)),
           let models = object["models"] as? [[String: Any]] {
            let listed = models.filter { ($0["visibility"] as? String ?? "list") == "list" }
                .sorted { (JSONText.int($0["priority"]) ?? .max) < (JSONText.int($1["priority"]) ?? .max) }
            options = listed.compactMap { m in
                guard let slug = m["slug"] as? String, !slug.isEmpty else { return nil }
                let levels = (m["supported_reasoning_levels"] as? [Any])?.compactMap { level -> String? in
                    (level as? [String: Any])?["effort"] as? String ?? level as? String
                }
                return ModelOption(id: slug, name: m["display_name"] as? String ?? slug,
                                   detail: (m["description"] as? String).map { String($0.prefix(60)) },
                                   efforts: levels.flatMap { $0.isEmpty ? nil : Effort.levels.filter($0.contains) })
            }
        }
        // The top-level `model = "…"` line of config.toml, before any [section].
        return (options, Self.topLevel("model", home: home))
    }

    /// `-c model_reasoning_effort=…`; the default is the top-level line of config.toml.
    public func effortCatalog(home: String) -> (levels: [String], defaultEffort: String?) {
        (["low", "medium", "high", "xhigh"], Self.topLevel("model_reasoning_effort", home: home))
    }

    /// What a run takes from the user's config.toml, now that the file itself is left out: plain values only.
    struct Defaults: Equatable {
        var model: String?
        var effort: String?
        var serviceTier: String?
        static let none = Defaults()
    }

    /// The top-level `model`, `model_reasoning_effort` and `service_tier` lines of `~/.codex/config.toml`.
    static func userDefaults(home: String) -> Defaults {
        func plain(_ key: String, _ allowed: String) -> String? {
            guard let value = topLevel(key, home: home), value.allSatisfy({ $0.isLetter || $0.isNumber || allowed.contains($0) }) else { return nil }
            return value
        }
        return Defaults(model: plain("model", "-._:/"), effort: plain("model_reasoning_effort", ""),
                            serviceTier: plain("service_tier", "-_"))
    }

    /// A `key = "value"` line of config.toml before any [section].
    static func topLevel(_ key: String, home: String) -> String? {
        let config = URL(fileURLWithPath: home).appendingPathComponent(".codex/config.toml")
        guard let text = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { break }
            guard let eq = trimmed.firstIndex(of: "="), trimmed[..<eq].trimmingCharacters(in: .whitespaces) == key else { continue }
            return trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'")).nilIfEmpty
        }
        return nil
    }
}

struct CodexNormalizer: AgentEventNormalizer {
    private(set) var summary = NormalizedSummary()

    private mutating func recordUsage(_ payload: Any?) -> [AgentEventKind] {
        guard let usage = payload as? [String: Any] else { return [] }
        let parsed = AgentUsage(
            inputTokens: JSONText.int(usage["input_tokens"]),
            outputTokens: JSONText.int(usage["output_tokens"]),
            cachedInputTokens: JSONText.int(usage["cached_input_tokens"]),
            cacheCreationInputTokens: JSONText.int(usage["cache_write_input_tokens"]),
            reasoningOutputTokens: JSONText.int(usage["reasoning_output_tokens"]),
            rawJSON: JSONText.string(usage)
        )
        summary.usage = parsed
        return [.usage(parsed)]
    }

    mutating func consume(line: String) -> [AgentEventKind] {
        guard let object = JSONText.object(line), let type = object["type"] as? String else { return [.raw(json: line)] }
        switch type {
        case "thread.started":
            summary.sessionID = object["thread_id"] as? String
            return [.raw(json: line)]

        case "turn.started":
            return []

        case "turn.completed":
            let events = recordUsage(object["usage"])
            return events.isEmpty ? [.raw(json: line)] : events

        // Not present in the captured fixtures (no failing run was available). The shapes
        // below follow the Codex docs; anything else still surfaces as an error with the raw line.
        case "turn.failed", "error":
            let message = ((object["error"] as? [String: Any])?["message"] as? String)
                ?? (object["message"] as? String)
                ?? line
            summary.failure = message
            return recordUsage(object["usage"]) + [.error(message: message)]

        case "item.started", "item.updated", "item.completed":
            guard let item = object["item"] as? [String: Any], let itemType = item["type"] as? String else {
                return [.raw(json: line)]
            }
            let id = item["id"] as? String ?? ""
            switch (itemType, type) {
            case ("agent_message", "item.completed"):
                let text = item["text"] as? String ?? ""
                summary.finalText = text
                return [.message(text: text)]
            case ("command_execution", "item.started"):
                return [.toolStart(id: id, name: "shell", inputJSON: JSONText.string(["command": item["command"] ?? ""]))]
            case ("command_execution", "item.completed"):
                return [.toolEnd(id: id, outputJSON: JSONText.string([
                    "exit_code": item["exit_code"] ?? NSNull(),
                    "output": item["aggregated_output"] ?? "",
                ]))]
            case ("file_change", "item.completed"):
                let paths = (item["changes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
                return [.fileChange(paths: paths)]
            case ("file_change", "item.started"), ("agent_message", _), ("command_execution", "item.updated"):
                return []
            default:
                return [.raw(json: line)]
            }

        default:
            return [.raw(json: line)]
        }
    }
}

import Foundation
import PlatformKit

/// What a normalizer has learned from a run's stdout so far.
public struct NormalizedSummary: Sendable, Equatable {
    public var finalText: String?
    /// Set only when the CLI reports structured output separately from its final text.
    public var structuredOutputJSON: String?
    public var sessionID: String?
    public var usage: AgentUsage?
    /// The CLI itself reported the run as failed, whatever the exit code says.
    public var failure: String?
    /// The subscription's usage windows, when the CLI reports them (Claude Code's rate_limit_event).
    public var quota: ProviderQuota?
    public init() {}
}

/// Turns one CLI's stdout lines into `AgentEventKind`s. Unknown lines become `.raw`:
/// never a crash, never dropped (SPEC §3.2).
public protocol AgentEventNormalizer: Sendable {
    mutating func consume(line: String) -> [AgentEventKind]
    var summary: NormalizedSummary { get }
}

/// What one run may do beyond its role's own tools. The engine decides; adapters translate it into flags.
public struct RunCapabilities: Sendable, Hashable {
    /// Exact command lines a worker may run: the host's own scripts (see `WorkerTools`). Never a pattern.
    public var commands: [String]
    /// Folders it may also read (a worker may write them too): where screenshots land.
    public var extraDirectories: [String]
    /// Pictures for it to look at: attached to the prompt by CLIs that take images, named in the prompt for the others.
    public var images: [String]
    /// Live web search (Claude Code also fetches pages). Chats and planning only.
    public var webResearch: Bool
    /// The host's own scripts that take arguments (`run` and `browse` in `WorkerTools`): a worker may run them with
    /// any arguments, because the scripts confine what happens themselves (a sandbox, a throwaway browser). Only
    /// scripts in Platform's worker-tools folder count (`isHostScript`).
    public var scriptsWithArguments: [String]
    /// Claude Code may start helpers of its own (its Task tool), with the same tools and rules as the run itself.
    public var helpers: Bool

    public init(commands: [String] = [], extraDirectories: [String] = [], images: [String] = [], webResearch: Bool = false,
                scriptsWithArguments: [String] = [], helpers: Bool = false) {
        self.commands = commands
        self.extraDirectories = extraDirectories
        self.images = images
        self.webResearch = webResearch
        self.scriptsWithArguments = scriptsWithArguments
        self.helpers = helpers
    }

    /// One of the host's scripts that take arguments, in a run's own worker-tools folder.
    static func isHostScript(_ path: String) -> Bool {
        isExact(path) && path.range(of: #"^/[^ ]*/Library/Caches/Platform/worker-tools/[0-9a-f]{8}/(run|browse)$"#,
                                    options: .regularExpression) != nil
    }

    /// Roles that may start helpers: the ones that do the work and plan it.
    static func mayUseHelpers(_ role: AgentRole) -> Bool { role == .worker || role == .planner }

    /// A command a worker may be allowed to run: an absolute path and plain words, nothing a permission rule would
    /// read as a pattern.
    static func isExact(_ command: String) -> Bool {
        command.hasPrefix("/") && !command.contains { "*()\n\r\"'`$;&|<>".contains($0) }
    }

    /// Roles that may search the web.
    static func mayResearch(_ role: AgentRole) -> Bool { role == .chat || role == .planner }
}

public struct AgentInvocation: Sendable {
    public var role: AgentRole
    public var model: String?
    /// Thinking effort, already checked against what the CLI accepts. Nil = the CLI's default.
    public var effort: String?
    /// JSON Schema for the final response. `nil` for chat.
    public var schemaJSON: String?
    /// The same schema written to a file, for CLIs that take a path.
    public var schemaPath: String?
    public var runDirectory: URL
    public var capabilities: RunCapabilities
    /// The folder the CLI runs in: the repository for a chat, the task's worktree for a worker.
    public var workingDirectory: String?

    public init(role: AgentRole, model: String?, effort: String? = nil, schemaJSON: String?, schemaPath: String?, runDirectory: URL,
                capabilities: RunCapabilities = RunCapabilities(), workingDirectory: String? = nil) {
        self.role = role
        self.model = model
        self.effort = effort
        self.schemaJSON = schemaJSON
        self.schemaPath = schemaPath
        self.runDirectory = runDirectory
        self.capabilities = capabilities
        self.workingDirectory = workingDirectory
    }
}

/// One coding-agent CLI: how to invoke it headlessly and how to read what it prints.
/// The prompt always goes to stdin.
public protocol AgentAdapter: Sendable {
    var provider: AgentProvider { get }
    /// Oldest CLI version this adapter's flags work with, e.g. [2, 1, 259].
    var minimumVersion: [Int]? { get }
    func arguments(for invocation: AgentInvocation) -> [String]
    func makeNormalizer() -> any AgentEventNormalizer
    /// The run's final text. Defaults to what the normalizer saw.
    func finalText(summary: NormalizedSummary, runDirectory: URL) -> String?
    /// Arguments that print whether the CLI is logged in, and how to read the answer.
    var loginCheckArguments: [String]? { get }
    func isLoggedIn(output: String, exitCode: Int32?) -> Bool
    var loginHint: String { get }
    /// Models to offer for `--model`, and the CLI's own default when it can be read.
    func modelCatalog(home: String) -> (options: [ModelOption], defaultModel: String?)
    /// Thinking-effort levels the CLI accepts (lowest first) and the user's default, when it has them.
    func effortCatalog(home: String) -> (levels: [String], defaultEffort: String?)
    /// For a CLI that can't read its prompt from stdin: the prompt goes last in the arguments, after this prefix.
    var promptArgumentPrefix: String? { get }
    /// False when the CLI has no option for the response's JSON schema (see the default).
    var takesSchema: Bool { get }
    /// Writes anything the CLI needs before it starts (Kimi's agent file) into the run directory.
    func prepare(_ invocation: AgentInvocation) throws
    /// What actually starts: the CLI itself, or a sandbox around it.
    func launch(executable: String, arguments: [String], invocation: AgentInvocation) -> (executable: String, arguments: [String])
}

extension AgentAdapter {
    public func finalText(summary: NormalizedSummary, runDirectory: URL) -> String? { summary.finalText }
    public func modelCatalog(home: String) -> (options: [ModelOption], defaultModel: String?) { ([], nil) }
    public func effortCatalog(home: String) -> (levels: [String], defaultEffort: String?) { ([], nil) }
    public var promptArgumentPrefix: String? { nil }
    /// Whether the CLI takes the response's JSON schema as an option. When it doesn't, the runner puts the schema in the
    /// prompt and reads the last JSON object of the answer.
    public var takesSchema: Bool { true }
    public func prepare(_ invocation: AgentInvocation) throws {}
    public func launch(executable: String, arguments: [String], invocation: AgentInvocation) -> (executable: String, arguments: [String]) {
        (executable, arguments)
    }
}

public enum AgentAdapters {
    /// The CLIs Platform has built-in adapters for that run in their own sandbox and get Platform's host scripts
    /// (`check`, `run`, `look`, `browse`): Claude Code and Codex. Never Kimi Code or an agent the user added, which run
    /// inside `AgentSandbox` instead (a sandbox can't start inside another, so they get no host scripts).
    public static func adapter(for provider: AgentProvider) -> (any AgentAdapter)? {
        switch provider {
        case .claude: ClaudeAdapter()
        case .codex: CodexAdapter()
        default: nil
        }
    }

    /// Every CLI Platform can run: the built-in adapters, Kimi Code, and agents the user added with a profile. The last
    /// two always run in `AgentSandbox`, which lets them write nothing of the repository except, as a worker, the task's
    /// worktree (never its `.git` link).
    /// `profiles`: the user's added agents by ID (`Engine.agentProfiles`); a built-in's ID is never taken from them.
    public static func chatAdapter(for provider: AgentProvider, profiles: [String: AgentProfile] = [:]) -> (any AgentAdapter)? {
        if let full = adapter(for: provider) { return full }
        switch provider {
        case .kimi: return KimiAdapter()
        default:
            guard !AgentCLIRegistry.builtIn.contains(where: { $0.id == provider.rawValue }) else { return nil }
            return profiles[provider.rawValue].map { ProfileAdapter(provider: provider, profile: $0) }
        }
    }

    /// CLIs that can be given tasks: every CLI Platform can run. Kimi Code and added agents write only the task's
    /// worktree, inside `AgentSandbox`.
    public static func workerAdapter(for provider: AgentProvider, profiles: [String: AgentProfile] = [:]) -> (any AgentAdapter)? {
        chatAdapter(for: provider, profiles: profiles)
    }

    /// CLIs that can plan, review and be consulted (the read-only roles): every CLI Platform can run. Kimi Code and added
    /// agents run inside `AgentSandbox`, which in these roles lets them write nothing of the repository: they read the
    /// code and answer, and the host turns the answer into a plan or a review.
    public static func leadAdapter(for provider: AgentProvider, profiles: [String: AgentProfile] = [:]) -> (any AgentAdapter)? {
        chatAdapter(for: provider, profiles: profiles)
    }

    /// The profiles of agents the user added (in Settings, or in a repository's own settings), by ID.
    public static func profiles(_ agents: [ProjectConfig.CustomAgent]) -> [String: AgentProfile] {
        var profiles: [String: AgentProfile] = [:]
        for agent in agents { if let profile = agent.profile { profiles[agent.id] = profile } }
        return profiles
    }
}

enum JSONText {
    static func object(_ line: String) -> [String: Any]? {
        guard line.first == "{" else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    static func string(_ value: Any) -> String {
        if let string = value as? String { return string }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }

    static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
    static func double(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
}

public enum VersionParser {
    /// First dotted number in the text: "2.1.335 (Claude Code)" -> [2, 1, 335].
    public static func parse(_ text: String) -> [Int]? {
        guard let match = text.firstMatch(of: /(\d+)\.(\d+)(?:\.(\d+))?/) else { return nil }
        return [Int(match.1) ?? 0, Int(match.2) ?? 0, Int(match.3 ?? "0") ?? 0]
    }

    public static func isAtLeast(_ version: [Int], _ minimum: [Int]) -> Bool {
        for index in 0..<max(version.count, minimum.count) {
            let a = index < version.count ? version[index] : 0
            let b = index < minimum.count ? minimum[index] : 0
            if a != b { return a > b }
        }
        return true
    }
}

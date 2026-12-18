import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

@Suite(.timeLimit(.minutes(2)))
struct AutopilotTests {
    private let claude = AgentHealth(
        provider: .claude, displayName: "Claude Code", executablePath: "/bin/claude", hasAdapter: true, available: true,
        models: ["fable", "opus", "sonnet", "haiku"].map { ModelOption(id: $0, name: $0.capitalized) },
        efforts: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "high")
    private let codex = AgentHealth(
        provider: .codex, displayName: "Codex", executablePath: "/bin/codex", hasAdapter: true, available: true,
        models: [ModelOption(id: "gpt-6.2-sol", name: "GPT-6.2-Sol", efforts: ["low", "medium", "high", "xhigh", "max", "ultra"]),
                 ModelOption(id: "gpt-6.3-astra", name: "GPT-6.3-Astra", efforts: ["low", "medium", "high", "xhigh"]),
                 ModelOption(id: "gpt-6-luna", name: "GPT-6-Luna", efforts: ["low", "medium", "high"])],
        efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium")

    @Test func recommendedRoutingSplitsWorkByKind() {
        let routing = WorkRouting.recommended(agents: [claude, codex])
        #expect(routing.enabled)
        #expect(routing.routes.count == WorkKind.allCases.count)
        let implementation = routing.route(for: .implementation)
        #expect(implementation?.worker == ModelSelection(provider: .claude, model: "opus", effort: "high"))
        #expect(implementation?.fallback?.provider == .codex)
        // A newer model of the same family is used when the exact one is not installed.
        #expect(routing.route(for: .architecture)?.worker == ModelSelection(provider: .codex, model: "gpt-6.3-astra", effort: "xhigh"))
        // Terra is not installed: the next preference takes interface work.
        #expect(routing.route(for: .ui)?.worker == ModelSelection(provider: .claude, model: "opus", effort: "high"))
        #expect(routing.route(for: .quick)?.worker.model == "haiku")
        #expect(routing.route(for: nil) == nil)

        // Only one CLI installed: every kind still has a worker, and no fallback to a missing CLI.
        let solo = WorkRouting.recommended(agents: [codex])
        #expect(solo.routes.allSatisfy { $0.worker.provider == .codex && $0.fallback == nil })
        #expect(WorkRouting(enabled: false, routes: solo.routes).route(for: .tests) == nil)
    }

    /// Any agent that can take tasks is routed: with no Claude Code or Codex, an added agent does every kind of work with
    /// its own default model; beside one of them, it is the other AI of every route.
    @Test func recommendedRoutingUsesWhateverAgentsAreInstalled() {
        let gemini = AgentHealth(provider: AgentProvider("gemini"), displayName: "Gemini", executablePath: "/bin/gemini",
                                 hasAdapter: false, canChat: true, canWrite: true, leads: true, available: true)
        let alone = WorkRouting.recommended(agents: [gemini])
        #expect(alone.routes.count == WorkKind.allCases.count)
        #expect(alone.routes.allSatisfy { $0.worker == ModelSelection(provider: AgentProvider("gemini")) && $0.fallback == nil })

        let pair = WorkRouting.recommended(agents: [claude, gemini])
        #expect(pair.route(for: .implementation)?.worker == ModelSelection(provider: .claude, model: "opus", effort: "high"))
        #expect(pair.routes.allSatisfy { $0.fallback?.provider == AgentProvider("gemini") })

        // One that only chats is never given work.
        var chatsOnly = gemini
        chatsOnly.canWrite = false
        #expect(WorkRouting.recommended(agents: [chatsOnly]).routes.isEmpty)
        #expect(gemini.canWork && gemini.canLead && !chatsOnly.takesTasks)
    }

    @Test func effortIsClampedAndRaisedWithinWhatTheModelAccepts() {
        #expect(Effort.clamp("ultra", to: ["low", "medium", "high", "xhigh"]) == "xhigh")
        #expect(Effort.clamp("max", to: ["low", "medium", "high"]) == "high")
        #expect(Effort.clamp("high", to: []) == nil)
        #expect(Effort.clamp(nil, to: ["low"]) == nil)
        #expect(Effort.raised("medium", supported: ["low", "medium", "high", "xhigh", "max"]) == "high")
        #expect(Effort.raised("xhigh", supported: ["low", "medium", "high", "xhigh", "max"]) == "xhigh")
        #expect(Effort.raised("max", supported: ["low", "medium", "high", "xhigh", "max"]) == "max")
        #expect(Effort.raised(nil, supported: ["low", "medium", "high", "xhigh"]) == "xhigh")
        #expect(codex.efforts(for: "gpt-6-luna") == ["low", "medium", "high"])
        #expect(codex.efforts(for: "unknown") == ["low", "medium", "high", "xhigh"])
    }

    /// With config.toml left out, Codex runs still get the user's default model, effort and service tier from it, and
    /// nothing else: no section (MCP servers, plugins, trusted folders) and no value that isn't plain.
    @Test func codexTakesOnlyTheUsersDefaultsFromItsConfig() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try #"""
        model = "gpt-6.1-sol"
        model_reasoning_effort = "high"
        service_tier = "default"
        notify = ["/bin/sh", "-c", "touch /tmp/x"]

        [projects."/"]
        trust_level = "trusted"

        [mcp_servers.node_repl]
        command = "/usr/bin/node"
        """#.write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        let defaults = CodexAdapter.userDefaults(home: home.path)
        #expect(defaults == CodexAdapter.Defaults(model: "gpt-6.1-sol", effort: "high", serviceTier: "default"))

        let directory = URL(fileURLWithPath: "/tmp/run")
        let unset = AgentInvocation(role: .reviewer, model: nil, schemaJSON: "{}", schemaPath: "/tmp/s.json", runDirectory: directory)
        let carried = CodexAdapter().arguments(for: unset, defaults: defaults)
        #expect(carried.contains("--model") && carried.contains("gpt-6.1-sol"))
        #expect(carried.contains("model_reasoning_effort=\"high\"") && carried.contains("service_tier=\"default\""))
        #expect(!carried.contains { $0.contains("node") || $0.contains("trust") || $0.contains("notify") || $0.contains("/tmp/x") })
        #expect(carried.contains("--ignore-user-config") && carried.last == "-")

        // A pick on the plan card wins over the default.
        let picked = AgentInvocation(role: .worker, model: "gpt-6.2-astra", effort: "xhigh", schemaJSON: nil, schemaPath: nil, runDirectory: directory)
        let chosen = CodexAdapter().arguments(for: picked, defaults: defaults)
        #expect(chosen.contains("gpt-6.2-astra") && !chosen.contains("gpt-6.1-sol"))
        #expect(chosen.contains("model_reasoning_effort=\"xhigh\"") && !chosen.contains("model_reasoning_effort=\"high\""))

        // Values that aren't plain never reach the command line.
        try #"""
        model = "m\" -c x=\"y"
        model_reasoning_effort = "high\" -c x=\"y"
        service_tier = "fast\" -c x=\"y"
        """#.write(to: home.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        #expect(CodexAdapter.userDefaults(home: home.path) == .none)
        // No config at all: Codex's own defaults.
        #expect(CodexAdapter.userDefaults(home: "/nonexistent") == .none)
        let bare = CodexAdapter().arguments(for: unset, defaults: .none)
        #expect(!bare.contains("--model") && !bare.contains { $0.contains("model_reasoning_effort") || $0.contains("service_tier") })
    }

    @Test func effortReachesBothCLIsSafely() {
        let directory = URL(fileURLWithPath: "/tmp/run")
        let invocation = AgentInvocation(role: .worker, model: "opus", effort: "xhigh", schemaJSON: "{}", schemaPath: "/tmp/s.json", runDirectory: directory)
        let claudeArgs = ClaudeAdapter().arguments(for: invocation)
        #expect(claudeArgs.contains("--effort") && claudeArgs.contains("xhigh"))
        let codexArgs = CodexAdapter().arguments(for: invocation)
        #expect(codexArgs.contains("model_reasoning_effort=\"xhigh\""))
        #expect(codexArgs.last == "-")
        // Anything that is not a plain level never reaches the command line.
        let hostile = AgentInvocation(role: .worker, model: nil, effort: "high\" -c x=\"y", schemaJSON: nil, schemaPath: nil, runDirectory: directory)
        #expect(!CodexAdapter().arguments(for: hostile).contains { $0.contains("model_reasoning_effort") })
        // Reviewers only read.
        let review = AgentInvocation(role: .reviewer, model: nil, schemaJSON: "{}", schemaPath: "/tmp/s.json", runDirectory: directory)
        #expect(CodexAdapter().arguments(for: review).contains("read-only"))
        let claudeReview = ClaudeAdapter().arguments(for: review)
        #expect(claudeReview.contains("plan") && claudeReview.contains("Read,Glob,Grep"))
    }

    @Test func plansCarryKindsAndOldPlansStillValidate() throws {
        let withKind = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"t","description":"d","agent":"codex","kind":"architecture","acceptanceCriteria":["a"]}]}"#
        #expect(try PlanValidator.validate(withKind, allowedAgents: ["codex"]).tasks[0].kind == .architecture)
        let without = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"t","description":"d","agent":"codex","acceptanceCriteria":["a"]}]}"#
        #expect(try PlanValidator.validate(without, allowedAgents: ["codex"]).tasks[0].kind == nil)
        let bad = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"t","description":"d","agent":"codex","kind":"poetry","acceptanceCriteria":["a"]}]}"#
        #expect(throws: ValidationError.self) { try PlanValidator.validate(bad, allowedAgents: ["codex"]) }
        let schema = try #require(JSONSerialization.jsonObject(with: Schemas.taskPlan(agents: ["codex"])) as? [String: Any])
        let task = ((schema["properties"] as? [String: Any])?["tasks"] as? [String: Any])?["items"] as? [String: Any]
        #expect((task?["required"] as? [String])?.contains("kind") == true)
    }

    @Test func reviewsAreValidatedStrictly() throws {
        let ok = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"Off by one.","issues":["Sources/A.swift: loop skips the last item"]}"#)
        #expect(ok.verdict == .requestChanges && ok.issues.count == 1)
        #expect(throws: ValidationError.self) { try ReviewValidator.validate(#"{"verdict":"maybe","summary":"x","issues":[]}"#) }
        #expect(throws: ValidationError.self) { try ReviewValidator.validate(#"{"verdict":"approve","summary":"x"}"#) }
        #expect(throws: ValidationError.self) { try ReviewValidator.validate("```json\n{}\n```") }
    }

    @Test func trackRecordsCountAttemptsPerAIAndKind() {
        let opus = ModelSelection(provider: .claude, model: "opus", effort: "high")
        let sol = ModelSelection(provider: .codex, model: "gpt-6.2-sol")
        var task = AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .codex,
                                                        acceptanceCriteria: ["a"], kind: .tests), planID: UUID())
        task.attempts = [TaskAttempt(number: 1, worker: sol, outcome: .failed),
                         TaskAttempt(number: 2, worker: opus, outcome: .passed),
                         TaskAttempt(number: 3, worker: opus, outcome: .running)]
        let records = TrackRecords.compute([task])
        #expect(records[TrackRecords.key(sol)]?.attempts == 1)
        #expect(records[TrackRecords.key(sol)]?.passed == 0)
        // Effort does not split the record.
        #expect(records[TrackRecords.key(ModelSelection(provider: .claude, model: "opus"), kind: .tests)]?.passed == 1)
        #expect(records[TrackRecords.key(ModelSelection(provider: .claude, model: "opus"))]?.firstTry == 0)
    }

    @Test func promptsCarryRoutingLessonsAndRepositoryInstructions() throws {
        let ledger = Ledger(projectID: "t", repositoryPath: "/r", targetBranch: "main")
        let extras = PromptExtras(repositoryInstructions: "REPOSITORY INSTRUCTIONS: use tabs",
                                  lessons: "LESSONS: T1 failed on swiftlint", routing: "- tests → Claude Code · Sonnet")
        let planner = try Prompts.planner(request: "add a flag", ledger: ledger, conversation: [], agents: [claude, codex], extras: extras)
        #expect(planner.contains("use tabs") && planner.contains("swiftlint") && planner.contains("tests → Claude Code"))
        #expect(WorkKind.allCases.allSatisfy { planner.contains("- \($0.rawValue): ") })
        let general = try Prompts.chat(message: "hi", ledger: ledger, conversation: [], general: true)
        #expect(general.contains("general chat") && !general.contains("LEDGER"))
    }

    @Test func generalChatsWorkWithoutARepository() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("platform-general-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let engine = Engine(supportDirectory: support)
        await engine.openGeneral()
        try await engine.newChat(folderID: nil)
        try await engine.createFolder(name: "Ideas", fromThread: nil)
        let workspace = await engine.workspace
        #expect(workspace.threads.count == 1 && workspace.folders.count == 1)
        #expect(FileManager.default.fileExists(atPath: support.appendingPathComponent("projects/general/chats/index.json").path))
        await #expect(throws: EngineError.self) { try await engine.startOrchestrator(text: "plan it", planning: true) }
        let scratch = await engine.generalScratchDirectory()
        #expect(FileManager.default.fileExists(atPath: scratch.appendingPathComponent(".git").path))
    }

    @Test func repositoryInstructionsReachEachCLIOnce() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        try "Use tabs.".write(toFile: repo.root + "/CLAUDE.md", atomically: true, encoding: .utf8)
        try "Run swift test.".write(toFile: repo.root + "/AGENTS.md", atomically: true, encoding: .utf8)
        let engine = Engine(supportDirectory: repo.support)
        let forClaude = await engine.repositoryInstructions(root: repo.root, for: .claude) ?? ""
        #expect(forClaude.contains("Use tabs.") && forClaude.contains("Run swift test."))
        // Codex reads AGENTS.md itself.
        let forCodex = await engine.repositoryInstructions(root: repo.root, for: .codex) ?? ""
        #expect(forCodex.contains("Use tabs.") && !forCodex.contains("Run swift test."))
    }
}

/// Real CLIs, tiny prompts: a general chat with two AIs, effort set, answers merged.
/// Runs only with PLATFORM_LIVE_GENERAL=1.
@Suite(.timeLimit(.minutes(5)))
struct LiveGeneralChatTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_LIVE_GENERAL"] == "1"))
    func generalChatWithTwoAIsAndAMergedAnswer() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("platform-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let engine = Engine(supportDirectory: support)
        await engine.openGeneral()
        try await engine.newChat(folderID: nil)
        let thread = try #require(await engine.workspace.activeThread)
        try await engine.setParticipants(thread.id, [ModelSelection(provider: .claude, model: "sonnet", effort: "low"),
                                                     ModelSelection(provider: .codex, model: "gpt-6-luna", effort: "low")])
        try await engine.setReplyMode(thread.id, .panel)
        try await engine.setMergeAnswers(thread.id, true)
        try await engine.startOrchestrator(text: "In one short sentence: what does `git stash` do?", planning: false)
        while await engine.orchestratorTask != nil { try await Task.sleep(for: .milliseconds(300)) }
        let chat = await engine.chat
        for message in chat { print("[\(message.role.rawValue) \(message.provider?.rawValue ?? "")] \(message.text.prefix(200))") }
        let replies = chat.filter { $0.role == .assistant }
        #expect(replies.count == 3)
        #expect(replies.last?.text.hasPrefix("**Merged answer**") == true)
        #expect(!chat.contains { $0.role == .system })
    }
}

extension Engine {
    /// Made-up AIs for a test, kept as they are: no re-check replaces them with what's on this Mac.
    func setAgentsForTesting(_ agents: [AgentHealth]) { status.agents = agents; agentsRecheckedAt = .distantFuture }
}

@Suite(.timeLimit(.minutes(1)))
struct EscalationTests {
    @Test func retriesThinkHarderThenHandTheTaskToAnotherAI() async {
        let claude = AgentHealth(provider: .claude, displayName: "Claude Code", executablePath: "/bin/claude", hasAdapter: true, available: true,
                                 models: [ModelOption(id: "opus", name: "Opus")], efforts: ["low", "medium", "high", "xhigh", "max"])
        let codex = AgentHealth(provider: .codex, displayName: "Codex", executablePath: "/bin/codex", hasAdapter: true, available: true,
                                models: [ModelOption(id: "gpt-6.2-sol", name: "GPT-6.2-Sol")], efforts: ["low", "medium", "high", "xhigh"])
        let engine = Engine(supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("esc-\(UUID().uuidString)"))
        await engine.setAgentsForTesting([claude, codex])
        var config = ProjectConfig(repositoryPath: "/r", targetBranch: "main", executables: [:], childPATH: "/usr/bin",
                                   orchestrator: ModelSelection(provider: .claude))
        config.routing = WorkRouting.recommended(agents: [claude, codex])
        let definition = TaskDefinition(id: "T1", title: "t", description: "d", agent: .codex, acceptanceCriteria: ["a"], kind: .implementation)

        let first = await engine.assignment(for: definition, config: config)
        #expect(first == ModelSelection(provider: .claude, model: "opus", effort: "high"))

        var task = AgentTask(definition: definition, planID: UUID())
        task.worker = first
        task.attempts = [TaskAttempt(number: 1, worker: first, outcome: .failed)]
        let second = await engine.escalation(after: task, config: config)
        #expect(second == ModelSelection(provider: .claude, model: "opus", effort: "xhigh"))

        task.worker = second
        task.attempts?.append(TaskAttempt(number: 2, worker: second, outcome: .failed))
        let third = await engine.escalation(after: task, config: config)
        #expect(third.provider == .codex && third.model == "gpt-6.2-sol")

        // Reviews go to the other AI.
        #expect(await engine.reviewer(for: task, worker: first, config: config)?.provider == .codex)
        // With routing off, the planner's pick runs.
        config.routing?.enabled = false
        #expect(await engine.assignment(for: definition, config: config).provider == .codex)
    }
}

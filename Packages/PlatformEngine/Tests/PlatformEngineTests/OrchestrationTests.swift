import Foundation
import Testing
@testable import PlatformEngine
import PlatformKit

@Suite struct OrchestrationTests {
    @Test func briefKeepsOnlyTeammatesAndOneAskEach() throws {
        let json = """
        {"consult": [{"agent": "codex", "ask": "Sketch the data model"}, {"agent": "codex", "ask": "again"},
                     {"agent": "kimi", "ask": "not in the team"}, {"agent": "claude", "ask": "  "}],
         "plan": true, "reason": "Asked Codex for the data model."}
        """
        let brief = try BriefValidator.validate(json, team: [.codex, .claude])
        #expect(brief.consult == [BriefValidator.Ask(agent: .codex, ask: "Sketch the data model")])
        #expect(brief.plan)
        #expect(brief.reason == "Asked Codex for the data model.")
        #expect(throws: (any Error).self) { try BriefValidator.validate("{\"consult\": [], \"reason\": \"x\"}", team: [.codex]) }
        #expect(throws: (any Error).self) { try BriefValidator.validate("not json", team: [.codex]) }
    }

    @Test func briefSchemaListsTheTeam() throws {
        let schema = try JSONSerialization.jsonObject(with: Schemas.brief(agents: ["codex"])) as? [String: Any]
        let props = try #require(schema?["properties"] as? [String: Any])
        #expect(Set(props.keys) == ["consult", "plan", "reason"])
    }

    @Test func promptsCarryTheTeamTheInputAndTheFormattingRules() throws {
        let ledger = Ledger(projectID: "general", repositoryPath: "", targetBranch: "")
        let roster = "- Codex · GPT-6.2-Sol (you, the orchestrator)\n- Claude Code · Opus (routed here for feature work)"
        let brief = try Prompts.brief(message: "How should we split the work?", ledger: ledger, conversation: [], lead: "Codex",
                                      roster: roster, canPlan: false, context: nil, extras: PromptExtras(), general: true)
        #expect(brief.contains(roster) && brief.contains("plan must be false") && brief.contains("JSON only"))

        let input = [Consultation(provider: .claude, ask: "Stress-test the split", reply: "Routing should use the track record.")]
        let answer = try Prompts.orchestratedAnswer(message: "How should we split the work?", ledger: ledger, conversation: [],
                                                    lead: "Codex", roster: roster, consultations: input, willPlan: false,
                                                    context: nil, extras: PromptExtras(), general: true)
        #expect(answer.contains("TEAM INPUT") && answer.contains("Routing should use the track record."))
        #expect(answer.contains("```mermaid") && answer.contains("```chart"))
        #expect(!answer.contains("FOLD") && answer.contains("one voice"))

        let consult = try Prompts.consult(message: "q", ledger: ledger, conversation: [], name: "Claude Code", lead: "Codex",
                                          ask: "Stress-test the split", context: nil, extras: PromptExtras(), general: true)
        #expect(consult.contains("ASK FROM CODEX: Stress-test the split") && consult.contains("Reply to Codex, not to the user"))
    }

    @Test func rosterNamesEachAIsStrengths() async {
        let claude = AgentHealth(provider: .claude, displayName: "Claude Code", executablePath: "/bin/claude", hasAdapter: true, available: true,
                                 models: [ModelOption(id: "opus", name: "Opus")], efforts: ["low", "medium", "high"])
        let codex = AgentHealth(provider: .codex, displayName: "Codex", executablePath: "/bin/codex", hasAdapter: true, available: true,
                                models: [ModelOption(id: "gpt-6.2-sol", name: "GPT-6.2-Sol")], efforts: ["low", "medium", "high"])
        let engine = Engine(supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("roster-\(UUID().uuidString)"))
        await engine.setAgentsForTesting([claude, codex])
        let roster = await engine.teamRoster(lead: ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "high"),
                                             team: [ModelSelection(provider: .claude, model: "opus", effort: "high")], ledger: nil)
        #expect(roster.contains("Codex · GPT-6.2-Sol · high effort (you, the orchestrator"))
        #expect(roster.contains("Claude Code · Opus · high effort (routed here for"))
    }

    @Test func threadsAreOrchestratedUnlessSetToPanel() {
        var thread = ChatThread()
        #expect(thread.effectiveReplyMode == .orchestrated)
        thread.replyMode = .panel
        #expect(thread.effectiveReplyMode == .panel)
    }
}

/// Real CLIs: the orchestrator decides whom to ask, the team answers out of sight, one reply comes back.
@Suite(.timeLimit(.minutes(15)))
struct LiveOrchestrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_LIVE_ORCHESTRATE"] == "1"))
    func orchestratorAnswersOnceWithItsTeamsInput() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("platform-orch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let engine = Engine(supportDirectory: support)
        await engine.openGeneral()
        try await engine.newChat(folderID: nil)
        let thread = try #require(await engine.workspace.activeThread)
        let lead = ProcessInfo.processInfo.environment["PLATFORM_LIVE_LEAD"] ?? "codex"
        let codex = ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "high")
        let claude = ModelSelection(provider: .claude, model: "opus", effort: "high")
        try await engine.setParticipants(thread.id, lead == "claude" ? [claude, codex] : [codex, claude])
        let question = ProcessInfo.processInfo.environment["PLATFORM_LIVE_QUESTION"]
            ?? "how would you spec out the division of labor for the software development"
        let started = Date()
        try await engine.startOrchestrator(text: question, planning: false)
        while await engine.orchestratorTask != nil { try await Task.sleep(for: .milliseconds(500)) }
        let chat = await engine.chat
        let replies = chat.filter { $0.role == .assistant }
        print("took \(Int(Date().timeIntervalSince(started)))s")
        for message in chat where message.role != .user {
            print("[\(message.role.rawValue) \(message.provider?.rawValue ?? "")] reason: \(message.orchestration ?? "-")")
            for c in message.consultations ?? [] { print("  consulted \(c.provider.rawValue): \(c.ask)\n  -> \(c.reply.prefix(400))") }
            print(message.text)
        }
        if let out = ProcessInfo.processInfo.environment["PLATFORM_LIVE_OUT"], let last = replies.last {
            let data = try JSONEncoder().encode(last)
            try data.write(to: URL(fileURLWithPath: out))
        }
        #expect(replies.count == 1)
        #expect(!chat.contains { $0.role == .system })
    }
}

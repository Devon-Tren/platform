import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// A small job asked for in the chat: the reply's ```platform-job block becomes a one-task plan card, with no separate
/// planning round, and nothing runs until the user approves it. Through the real engine with a stand-in Claude CLI.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SmallJobChatTests {
    /// Answers every run with the reply in `__REPLY__`, logging the prompt's sections and its arguments.
    static let fakeClaude = #"""
    #!/bin/sh
    case "$1" in
      --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
      auth) echo '{"loggedIn": true}'; exit 0 ;;
    esac
    prompt=$(cat)
    { echo "== run"
      case "$prompt" in *"SMALL JOBS:"*) echo "PROMPT-OFFERS-JOBS" ;; esac
      case "$prompt" in *"json-schema"*|*"PLAN SCHEMA"*) echo "PLANNER" ;; esac
      for a in "$@"; do printf '[%s]\n' "$a"; done; } >> '__LOG__'
    cat '__REPLY__'
    """#

    private func engine(replying text: String) async throws -> (Engine, TempRepo, URL) {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        let log = base.appendingPathComponent("fake.log")
        let replyFile = base.appendingPathComponent("reply.json")
        let result: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "num_turns": 1, "session_id": "fake",
                                     "total_cost_usd": 0, "usage": ["input_tokens": 1, "output_tokens": 1], "result": text]
        try JSONSerialization.data(withJSONObject: result).write(to: replyFile)
        let fake = base.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fakeClaude.replacingOccurrences(of: "__LOG__", with: log.path).replacingOccurrences(of: "__REPLY__", with: replyFile.path)
            .write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        var config = repo.config(verification: [])
        config.executables["claude"] = fake.path
        config.orchestrator = ModelSelection(provider: .claude)
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)
        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.agentHealth(.claude)?.available == true)
        return (engine, repo, log)
    }

    private func send(_ text: String, to engine: Engine) async throws {
        try await engine.startOrchestrator(text: text, planning: false)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, await engine.orchestratorTask != nil { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func aSmallJobInTheReplyIsProposedAsOneTask() async throws {
        let (engine, repo, log) = try await engine(replying: """
        The heading says "Platfrom": a one-line fix.

        ```platform-job
        {"title": "Fix the README heading", "description": "README.md's first line says Platfrom; make it Platform.",
         "acceptanceCriteria": ["README.md's first heading reads Platform"], "kind": "quick", "startHere": ["README.md"]}
        ```
        """)
        defer { repo.cleanUp() }
        try await send("fix the typo in the readme heading", to: engine)

        let proposed = try #require(await engine.proposedPlan)
        #expect(proposed.plan.goal == "Fix the README heading" && proposed.plan.tasks.map(\.id) == ["T1"])
        #expect(proposed.plan.tasks[0].kind == .quick && proposed.plan.tasks[0].startHere == ["README.md"])
        #expect(proposed.requestText == "fix the typo in the readme heading" && proposed.orchestrator.provider == .claude)
        #expect(proposed.routed?["T1"] != nil && proposed.check == nil && proposed.smallJob == true)
        // The chat shows the answer; the card shows the job.
        let reply = try #require(await engine.chat.last { $0.role == .assistant })
        #expect(reply.text == "The heading says \"Platfrom\": a one-line fix.")
        // One run: the chat answer. No planner, no plan check, and nothing started.
        let text = try String(contentsOf: log, encoding: .utf8)
        #expect(text.components(separatedBy: "== run").count == 2 && text.contains("PROMPT-OFFERS-JOBS") && !text.contains("PLANNER"), "\(text)")
        #expect(await engine.project?.store.ledger.activePlanID == nil)
    }

    @Test func aJobPlatformCantUseIsExplainedAndNothingIsProposed() async throws {
        let (engine, repo, _) = try await engine(replying: """
        Here it is.
        ```platform-job
        {"title": "Fix it", "description": "Somewhere.", "acceptanceCriteria": []}
        ```
        """)
        defer { repo.cleanUp() }
        try await send("fix it", to: engine)
        #expect(await engine.proposedPlan == nil)
        let chat = await engine.chat
        #expect(chat.contains { $0.role == .system && $0.text.contains("described a job Platform couldn't use") }, "\(chat.map(\.text))")
    }
}

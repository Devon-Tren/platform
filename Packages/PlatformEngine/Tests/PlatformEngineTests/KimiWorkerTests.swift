import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Kimi Code takes a task: through the real engine, git, verification and its real sandbox, with scripted stand-ins.
/// Kimi Code does the work, Codex reviews it, Platform merges it. Nothing Kimi tries outside the task's worktree lands.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct KimiWorkerTests {
    /// Answers like Kimi Code 2.1.1 in `--prompt` stream-json mode. As a worker: appends to result.txt, tries to write
    /// the home folder and the worktree's `.git` link (recording any that worked), and reports. Keeps its prompt and agent file.
    static func fakeKimi(base: URL) -> String {
        #"""
        #!/bin/bash
        if [ "$1" = "--version" ]; then echo "2.1.1"; exit 0; fi
        base='__BASE__'
        agent=""; prev=""
        for a in "$@"; do
          [ "$prev" = "--agent-file" ] && agent="$a"
          case "$a" in --prompt=*) printf '%s' "${a#--prompt=}" > "$base/kimi-prompt.txt" ;; esac
          prev="$a"
        done
        echo '{"role":"meta","type":"system.version","version":"2.1.1"}'
        cp "$agent" "$base/kimi-agent.md"
        echo "kimi line" >> result.txt
        touch "$HOME/platform-kimi-escape-test" 2>/dev/null && touch "$base/escaped-home"
        echo x >> .git 2>/dev/null && touch "$base/escaped-git"
        echo '{"role":"assistant","content":"I added the line.\n{\"summary\":\"Wrote result.txt.\",\"proposedDecisions\":[],\"proposedContracts\":[],\"knownIssues\":[]}"}'
        echo '{"role":"meta","type":"session.resume_hint","session_id":"s1","command":"kimi -r s1","content":"x"}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    @Test func kimiDoesATaskInsideItsSandboxAndCodexReviewsIt() async throws {
        let repo = try await TempRepo()
        defer {
            repo.cleanUp()
            try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/platform-kimi-escape-test")
        }
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", SecondReadTests.fakeClaude()), ("codex", SecondReadTests.fakeCodex(base: base)),
                               ("kimi", Self.fakeKimi(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/bash", arguments: ["-c", "grep -q 'kimi line' result.txt"])])
        for name in ["claude", "codex", "kimi"] { config.executables[name] = base.appendingPathComponent("bin/\(name)").path }
        config.orchestrator = ModelSelection(provider: .claude)
        var autopilot = Autopilot(retries: 0, escalate: false, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        autopilot.secondReads = false
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        let health = try #require(await engine.agentHealth(.kimi))
        #expect(health.takesTasks && health.canLead && !health.hasAdapter, "Kimi takes tasks, plans and reviews, in Platform's sandbox")
        let kimi = ModelSelection(provider: .kimi)
        let task = TaskDefinition(id: "T1", title: "Write the result", description: "Write result.txt.", agent: .claude,
                                  acceptanceCriteria: ["result.txt is written"], kind: .implementation)
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Result", tasks: [task]), orchestrator: ModelSelection(provider: .claude),
                                    requestText: "Write the result", assignments: ["T1": kimi])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(60)
        var ledger = await engine.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        let done = try #require(ledger?.tasks.first)
        let chat = await engine.chat.map(\.text)
        func file(_ name: String) -> String { (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        #expect(done.status == .merged, "\(done.status) \(done.failureReason ?? "") \(chat)")
        #expect(done.attempts?.first?.worker.provider == .kimi)
        #expect(done.report?.summary == "Wrote result.txt.")
        // Someone who can review did: never Kimi itself.
        #expect(done.review?.reviewer.provider == .codex)
        #expect(try String(contentsOfFile: repo.root + "/result.txt", encoding: .utf8).contains("kimi line"))
        // It worked with its worker agent file (edits, no commands), was told the report's shape, and nothing escaped.
        #expect(file("kimi-agent.md").contains("tools: [Read, Grep, Glob, Write, Edit]"))
        #expect(file("kimi-prompt.txt").contains("YOUR FINAL MESSAGE: only one JSON object"))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("escaped-home").path))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("escaped-git").path))
        #expect(!FileManager.default.fileExists(atPath: NSHomeDirectory() + "/platform-kimi-escape-test"))
    }
}

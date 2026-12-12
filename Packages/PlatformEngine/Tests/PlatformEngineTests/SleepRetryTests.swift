import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// A run the Mac's sleep cut off, through the real engine, git and verification with scripted stand-ins for both CLIs.
/// The engine is told the Mac slept during each step (`pretendSleep`), and Claude Code's first run fails the way a
/// dropped connection does. The run isn't the work's fault: the same AI runs it again, continuing the unfinished work,
/// and it doesn't use up a retry. Checks and review are unchanged.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SleepRetryTests {
    /// The worker appends "worker <n>" to result.txt, then fails the way a dropped connection does for every n up to
    /// the number in `<base>/fail-until`.
    static func fakeClaude(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
          auth) echo '{"loggedIn": true}'; exit 0 ;;
        esac
        prompt=$(cat)
        base='__BASE__'
        case " $* " in
          *" acceptEdits "*) ;;
          *) echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done"}'; exit 0 ;;
        esac
        n=$(( $(cat "$base/worker-count" 2>/dev/null || echo 0) + 1 )); echo $n > "$base/worker-count"
        printf '%s' "$prompt" > "$base/worker-prompt-$n.txt"
        echo "worker $n" >> result.txt
        if [ "$n" -le "$(cat "$base/fail-until")" ]; then
          echo '{"type":"result","subtype":"success","is_error":true,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"API Error: Connection error."}'
          exit 1
        fi
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote result.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    static func fakeCodex(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.173.0"; exit 0 ;;
          login) echo "Logged in using ChatGPT"; exit 0 ;;
        esac
        cat >/dev/null
        review='{"verdict":"approve","summary":"Looks right.","issues":[],"followUps":[]}'
        esc=$(printf '%s' "$review" | sed 's/"/\\"/g')
        printf '%s\n' '{"type":"thread.started","thread_id":"fake"}'
        printf '{"type":"item.completed","item":{"id":"i1","type":"agent_message","text":"%s"}}\n' "$esc"
        printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    struct Outcome {
        let task: AgentTask
        let chat: [String]
        let base: URL
        let repo: TempRepo
        let engine: Engine
        func file(_ name: String) -> String { (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    }

    /// Claude Code's runs up to `failUntil` are cut off.
    private func run(failUntil: Int) async throws -> Outcome {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", Self.fakeClaude(base: base)), ("codex", Self.fakeCodex(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        try "\(failUntil)".write(to: base.appendingPathComponent("fail-until"), atomically: true, encoding: .utf8)

        var config = repo.config(verification: [CommandSpec(id: "written", executable: "/bin/sh", arguments: ["-c", "test -s result.txt"])])
        config.executables["claude"] = base.appendingPathComponent("bin/claude").path
        config.executables["codex"] = base.appendingPathComponent("bin/codex").path
        config.orchestrator = ModelSelection(provider: .claude)
        // One retry, with escalation on: a run sleep cut off must neither use it up nor hand the task to another AI.
        var autopilot = Autopilot(retries: 1, escalate: true, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: true)
        autopilot.draftFixPlans = false
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        await engine.useTestTimings()
        try await engine.openRepository(path: repo.root)
        await engine.pretendTheMacSleeps(.seconds(600))
        let claude = ModelSelection(provider: .claude)
        let task = TaskDefinition(id: "T1", title: "Write the result", description: "Write result.txt.", agent: .claude,
                                  acceptanceCriteria: ["result.txt is written"])
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Result", tasks: [task]), orchestrator: claude, requestText: "Write the result",
                                    assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(60)
        var ledger = await engine.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            let idle = await engine.activeRuns.isEmpty
            if idle, ledger?.tasks.first?.status == .failed, await engine.chat.contains(where: { $0.text.contains("Keep the Mac awake") }) { break }
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        return Outcome(task: try #require(ledger?.tasks.first), chat: await engine.chat.map(\.text), base: base, repo: repo, engine: engine)
    }

    @Test func aRunSleepCutOffIsRunAgainByTheSameAIContinuingItsWorkWithoutUsingARetry() async throws {
        let outcome = try await run(failUntil: 1)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.chat)")
        let attempts = task.attempts ?? []
        // Same AI at the same effort, with escalation on: the work was never judged.
        #expect(attempts.count == 2 && attempts[0].worker == attempts[1].worker, "\(attempts)")
        #expect(attempts.first?.interruption == .sleep && attempts.first?.countsAgainstWorker == false)
        #expect(attempts.last?.outcome == .passed && attempts.last?.repair == true)
        #expect(Engine.uncountedAttempts(task) == 1)
        // The second run continued from what the first had written before it was cut off.
        #expect(try String(contentsOfFile: outcome.repo.root + "/result.txt", encoding: .utf8) == "worker 1\nworker 2\n")
        let prompt = outcome.file("worker-prompt-2.txt")
        #expect(prompt.contains("PREVIOUS ATTEMPT (CUT OFF)") && prompt.contains("unfinished changes are already in this worktree"))
        #expect(!prompt.contains("Connection error"), "the cut-off isn't presented as the work's failure")
        #expect(outcome.chat.contains { $0.contains("cut off when the Mac went to sleep (this doesn't count as a try)") }, "\(outcome.chat)")
        // Verification and review still ran on the finished work.
        #expect(task.verification?.passed == true && task.review?.verdict == .approve)
        // The Mac stays awake between steps rather than only while one runs.
        #expect(await outcome.engine.keepsMacAwake)
    }

    @Test func runsSleepKeepsCuttingOffWaitForYouWithTheirWorkKept() async throws {
        let outcome = try await run(failUntil: 99)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        let attempts = task.attempts ?? []
        #expect(task.status == .failed, "\(task.status) \(outcome.chat)")
        #expect(attempts.count == Engine.interruptionRetries + 1 && attempts.allSatisfy { $0.interruption == .sleep }, "\(attempts)")
        #expect(Set(attempts.map(\.worker)).count == 1)
        #expect(outcome.chat.contains { $0.contains("(\(Engine.interruptionRetries + 1) times in a row)") && $0.contains("Keep the Mac awake") },
                "\(outcome.chat)")
        // Its unfinished work is pinned for the retry you start, and nothing reached main.
        let kept = try #require(task.repairFrom)
        let shown = try await outcome.repo.git.run(["show", "\(kept):result.txt"], in: outcome.repo.root)
        #expect(shown.stdout.split(separator: "\n").count == Engine.interruptionRetries + 1)
        #expect(!FileManager.default.fileExists(atPath: outcome.repo.root + "/result.txt"))
        await outcome.engine.pretendTheMacSleeps(nil)
    }
}

extension Engine {
    func pretendTheMacSleeps(_ duration: Duration?) { pretendSleep = duration }
}

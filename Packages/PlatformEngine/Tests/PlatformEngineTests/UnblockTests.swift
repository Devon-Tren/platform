import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Orbit on Dec 4: one task running, the rest queued behind it because the plan chained them, and two lanes idle.
/// Through the real engine, git and verification, with scripted stand-ins for both CLIs: Claude (the lead) and Codex
/// each read the waiting tasks, and a task starts sooner only when both agree it doesn't need what it waited for.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct UnblockTests {
    /// Workers write the file named by `FAKE-WRITE:<path>` (slowly with `FAKE-SLOW`, so the other lane has time) and
    /// note whether they were told about work not merged yet. The dependency check answers from `claude-deps.json`.
    static func fakeClaude(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
          auth) echo '{"loggedIn": true}'; exit 0 ;;
        esac
        base='__BASE__'
        prompt=$(cat)
        case "$prompt" in
          *"You are checking the order of a plan"*)
            printf '%s' "$prompt" > "$base/claude-deps-prompt.txt"
            printf '%s' "$*" > "$base/claude-deps-args.txt"
            printf '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":%s}\n' "$(cat "$base/claude-deps.json")"
            exit 0 ;;
          *"You are a code reviewer"*)
            echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"verdict":"approve","summary":"Looks right.","issues":[],"followUps":[]}}'
            exit 0 ;;
        esac
        file=""
        case " $* " in *" acceptEdits "*) file=$(printf '%s' "$prompt" | sed -n 's/.*FAKE-WRITE:\([A-Za-z0-9._/-]*\).*/\1/p' | head -n 1) ;; esac
        if [ -n "$file" ]; then
          case "$prompt" in *"WORK NOT MERGED YET"*"planned to come after T1"*) touch "$base/told-$file" ;; esac
          echo "written for $file" > "$file"
          case "$prompt" in *FAKE-SLOW*) sleep 8 ;; *) sleep 1 ;; esac
        fi
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote the file the task asked for.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    static func fakeCodex(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.173.0"; exit 0 ;;
          login) echo "Logged in using ChatGPT"; exit 0 ;;
        esac
        base='__BASE__'
        prompt=$(cat)
        printf '%s' "$*" > "$base/codex-args.txt"
        if printf '%s' "$prompt" | grep -q "You are checking the order of a plan"; then
          answer=$(cat "$base/codex-deps.json")
        else
          answer='{"verdict":"approve","summary":"Looks right.","issues":[],"followUps":[]}'
        fi
        esc=$(printf '%s' "$answer" | sed 's/"/\\"/g')
        printf '%s\n' '{"type":"thread.started","thread_id":"fake"}'
        printf '{"type":"item.completed","item":{"id":"i1","type":"agent_message","text":"%s"}}\n' "$esc"
        printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    struct Outcome {
        let ledger: Ledger
        let chat: [String]
        let base: URL
        let repo: TempRepo
        func file(_ name: String) -> String? { try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8) }
        func task(_ id: String) throws -> AgentTask { try #require(ledger.tasks.first { $0.definition.id == id }) }
    }

    /// T1 runs slowly; T2 was planned after it. `claude`/`codex`: what each says T2 needs.
    /// Stacking stays off: it may start T2 on T1's passed work a moment before T1 merges, which says nothing about the
    /// dependency check (and would make "runs beside" pass, or "keeps waiting" fail, by a race).
    private func run(claude: [String], codex: [String], unblock: Bool = true) async throws -> Outcome {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", Self.fakeClaude(base: base)), ("codex", Self.fakeCodex(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        func answer(_ needs: [String]) -> String {
            #"{"tasks":[{"id":"T2","needs":[\#(needs.map { "\"\($0)\"" }.joined(separator: ","))],"why":"b.txt has nothing to do with a.txt."}]}"#
        }
        try answer(claude).write(to: base.appendingPathComponent("claude-deps.json"), atomically: true, encoding: .utf8)
        try answer(codex).write(to: base.appendingPathComponent("codex-deps.json"), atomically: true, encoding: .utf8)

        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/sh", arguments: ["-c", "true"])])
        config.executables["claude"] = base.appendingPathComponent("bin/claude").path
        config.executables["codex"] = base.appendingPathComponent("bin/codex").path
        config.orchestrator = ModelSelection(provider: .claude)
        var autopilot = Autopilot(retries: 0, escalate: false, crossReview: false, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        autopilot.lanes = 2
        autopilot.unblocks = unblock
        autopilot.stacks = false
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.agentHealth(.claude)?.available == true)
        #expect(await engine.agentHealth(.codex)?.available == true)
        let lead = ModelSelection(provider: .claude)
        let tasks = [
            TaskDefinition(id: "T1", title: "Write a.txt", description: "Create a.txt. FAKE-WRITE:a.txt FAKE-SLOW", agent: .claude,
                           acceptanceCriteria: ["a.txt exists"], kind: .implementation, dependsOn: [], changes: ["a.txt"]),
            TaskDefinition(id: "T2", title: "Write b.txt", description: "Create b.txt. FAKE-WRITE:b.txt", agent: .claude,
                           acceptanceCriteria: ["b.txt exists"], kind: .implementation, dependsOn: ["T1"], changes: ["b.txt"]),
        ]
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Two files", tasks: tasks), orchestrator: lead, requestText: "Write both files",
                                    assignments: ["T1": lead, "T2": lead])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(90)
        var ledger = await engine.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            try await Task.sleep(for: .milliseconds(150))
            ledger = await engine.project?.store.ledger
        }
        let final = try #require(ledger)
        #expect(final.activePlanID == nil, "the plan didn't finish: \(final.tasks.map { "\($0.definition.id)=\($0.status.rawValue)" })")
        return Outcome(ledger: final, chat: await engine.chat.map(\.text), base: base, repo: repo)
    }

    @Test func whenBothAgreeTheWaitingTaskRunsBesideTheOneItWaitedFor() async throws {
        let outcome = try await run(claude: [], codex: [])
        defer { outcome.repo.cleanUp() }
        let t1 = try outcome.task("T1"), t2 = try outcome.task("T2")
        #expect(t1.status == .merged && t2.status == .merged)
        // It started while T1 was still running, instead of after T1 merged.
        #expect(try #require(t2.startedAt) < (try #require(t1.finishedAt)), "T2 waited for T1")
        #expect(t2.definition.dependsOn == [] && t2.droppedDependencies == ["T1"] && t2.dependenciesChecked == true)
        // The approved plan itself is unchanged.
        #expect(outcome.ledger.plans.first?.plan.tasks.last?.dependsOn == ["T1"])
        // The chat says who agreed and why; the worker was told T1's work isn't in its worktree.
        let note = try #require(outcome.chat.first { $0.contains("no longer waits for T1") })
        #expect(note.contains("Claude") && note.contains("Codex") && note.contains("b.txt has nothing to do with a.txt"))
        #expect(FileManager.default.fileExists(atPath: outcome.base.appendingPathComponent("told-b.txt").path))
        // Both read the code without being able to change it.
        let claudeArgs = try #require(outcome.file("claude-deps-args.txt"))
        #expect(claudeArgs.contains("--permission-mode plan") && !claudeArgs.contains("acceptEdits"))
        #expect(outcome.file("codex-args.txt")?.contains("read-only") == true)
        #expect(outcome.file("claude-deps-prompt.txt")?.contains("T2 waits for T1") == true)
        // Each merged, one after the other, onto the branch.
        #expect(FileManager.default.fileExists(atPath: outcome.repo.root + "/a.txt"))
        #expect(FileManager.default.fileExists(atPath: outcome.repo.root + "/b.txt"))
    }

    @Test func whenCodexSaysItIsNeededTheTaskKeepsWaiting() async throws {
        let outcome = try await run(claude: [], codex: ["T1"])
        defer { outcome.repo.cleanUp() }
        let t1 = try outcome.task("T1"), t2 = try outcome.task("T2")
        #expect(t1.status == .merged && t2.status == .merged)
        #expect(try #require(t2.startedAt) >= (try #require(t1.mergedAt)))
        #expect(t2.definition.dependsOn == ["T1"] && t2.droppedDependencies == nil && t2.dependenciesChecked == true)
        let note = try #require(outcome.chat.first { $0.contains("disagreed") })
        #expect(note.contains("T2: Claude") && note.contains("says it doesn't need T1;") && note.contains("says it needs T1"), "\(note)")
        #expect(!outcome.chat.contains { $0.contains("no longer waits") })
    }

    /// What the plan's chat says for Orbit: what starts sooner, where they disagreed, and what keeps waiting.
    @Test func theNoteSaysWhatStartsWhereTheyDisagreedAndWhatWaits() {
        let plan = UUID()
        func task(_ id: String, _ status: TaskStatus = .queued, after: [String]) -> AgentTask {
            var task = AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["c"],
                                                            dependsOn: after), planID: plan)
            task.status = status
            return task
        }
        let tasks = [task("T7", .running, after: []), task("T9", after: ["T7"]), task("T12", after: ["T9"]),
                     task("T14", after: ["T12"]), task("T17", after: ["T9"])]
        let claude: Engine.Reading = (["T9": ["T7"], "T12": [], "T14": [], "T17": []],
                                      ["T12": "Replay calls the merged engines.", "T14": "catalog.py exists."])
        let codex: Engine.Reading = (["T9": ["T7"], "T12": [], "T14": ["T7"], "T17": ["T9"]],
                                     ["T14": "It changes speech.py, which T7 rewrites.", "T17": "It shows T9's loop."])
        let changes = DependencyCheck.relaxed(tasks, lead: claude.needs, partner: codex.needs)
        let text = Engine.unblockText(tasks, changes: changes, lead: ("Claude Opus 5.5", claude), partner: ("Codex GPT-5.5", codex))
        #expect(text.hasPrefix("Claude Opus 5.5 and Codex GPT-5.5 each read the code for the 4 waiting tasks."))
        #expect(text.contains("- T12 no longer waits for T7, T9, starts as soon as a lane is free: Replay calls the merged engines."))
        #expect(text.contains("- T14 no longer waits for T9, T12, waits only for T7: catalog.py exists."))
        #expect(text.contains("- T17: Claude Opus 5.5 says it doesn't need T7, T9; Codex GPT-5.5 says it needs T9: It shows T9's loop."))
        #expect(text.hasSuffix("The other one builds on work that isn't merged yet, so it keeps waiting."), "\(text)")
    }

    @Test func turnedOffNothingIsAsked() async throws {
        let outcome = try await run(claude: [], codex: [], unblock: false)
        defer { outcome.repo.cleanUp() }
        let t1 = try outcome.task("T1"), t2 = try outcome.task("T2")
        #expect(try #require(t2.startedAt) >= (try #require(t1.mergedAt)))
        #expect(outcome.file("claude-deps-prompt.txt") == nil && t2.dependenciesChecked == nil)
    }
}

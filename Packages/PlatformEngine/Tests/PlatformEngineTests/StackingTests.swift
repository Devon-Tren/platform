import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Orbit's plan is a chain: T9 needs T7, and everything after needs T9. Stacking lets the next task start on top of work
/// that passed every check while that work is still in review, so a chain doesn't run one task at a time. What started
/// on top never merges before the work below it, and is replayed and checked again when that work changed first.
/// Through the real engine, git and verification, with a scripted stand-in for the Claude CLI.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct StackingTests {
    /// Workers write `FAKE-WRITE:<path>` as "<path> v<n>" (n counts that file's writes) and note when they were told they
    /// start on another task's work. Reviews take a while for `FAKE-SLOW-REVIEW`, and the first review of a task marked
    /// `FAKE-REVIEW-ONCE` asks for changes.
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
          *"You are a code reviewer"*)
            verdict=approve; issues='[]'
            case "$prompt" in *FAKE-SLOW-REVIEW*) case "$prompt" in *"RE-REVIEW AFTER REPLAY"*) ;; *) sleep 6 ;; esac ;; esac
            case "$prompt" in *FAKE-REVIEW-ONCE*)
              if [ ! -e "$base/reviewed-once" ]; then touch "$base/reviewed-once"; verdict=request_changes; issues='["a.txt: write the second version"]'; fi ;;
            esac
            printf '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"verdict":"%s","summary":"Read it.","issues":%s,"followUps":[]}}\n' "$verdict" "$issues"
            exit 0 ;;
        esac
        file=""
        case " $* " in *" acceptEdits "*) file=$(printf '%s' "$prompt" | sed -n 's/.*FAKE-WRITE:\([A-Za-z0-9._/-]*\).*/\1/p' | head -n 1) ;; esac
        if [ -n "$file" ]; then
          case "$prompt" in *"your worktree starts on its work"*) touch "$base/told-stacked-$file" ;; esac
          [ -e a.txt ] && cp a.txt "$base/saw-a-$file-$$"
          n=$(( $(cat "$base/count-$file" 2>/dev/null || echo 0) + 1 )); echo $n > "$base/count-$file"
          echo "$file v$n" > "$file"
          sleep 1
        fi
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote the file the task asked for.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    struct Setup {
        let repo: TempRepo
        let engine: Engine
        let base: URL
        let initial: String
    }

    private func setUp(stacking: Bool = true) async throws -> Setup {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        let fake = base.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fakeClaude(base: base).write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/sh", arguments: ["-c", "true"])])
        config.executables["claude"] = fake.path
        config.orchestrator = ModelSelection(provider: .claude)
        config.autoStartNextTask = true
        var autopilot = Autopilot(retries: 1, escalate: false, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: true)
        autopilot.draftFixPlans = false
        autopilot.lanes = 2
        autopilot.unblocks = false
        autopilot.stacks = stacking
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.agentHealth(.claude)?.available == true)
        return Setup(repo: repo, engine: engine, base: base, initial: try await repo.git.head(repo.root))
    }

    /// T2 needs T1. `t1`: T1's markers.
    private func approve(_ engine: Engine, t1: String, mergeWhenReady: Bool) async throws {
        let claude = ModelSelection(provider: .claude)
        let tasks = [
            TaskDefinition(id: "T1", title: "Write a.txt", description: "Create a.txt. FAKE-WRITE:a.txt \(t1)", agent: .claude,
                           acceptanceCriteria: ["a.txt exists"], kind: .implementation, dependsOn: [], changes: ["a.txt"]),
            TaskDefinition(id: "T2", title: "Write b.txt", description: "Create b.txt next to a.txt. FAKE-WRITE:b.txt", agent: .claude,
                           acceptanceCriteria: ["b.txt exists"], kind: .implementation, dependsOn: ["T1"], changes: ["b.txt"]),
        ]
        let proposed = ProposedPlan(plan: TaskPlan(goal: "A chain", tasks: tasks), orchestrator: claude, requestText: "Write both",
                                    assignments: ["T1": claude, "T2": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: mergeWhenReady)
    }

    private func wait(_ engine: Engine, _ what: String, until done: @escaping (Ledger) -> Bool) async throws -> Ledger {
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            if let ledger = await engine.project?.store.ledger, done(ledger) { return ledger }
            try await Task.sleep(for: .milliseconds(150))
        }
        let ledger = await engine.project?.store.ledger
        Issue.record("Timed out waiting for \(what): \(ledger?.tasks.map { "\($0.definition.id)=\($0.status.rawValue) \($0.failureReason ?? "")" } ?? [])")
        throw CancellationError()
    }

    private func task(_ ledger: Ledger, _ id: String) throws -> AgentTask {
        try #require(ledger.tasks.first { $0.definition.id == id })
    }

    private func content(_ setup: Setup, _ file: String) -> String? {
        try? String(contentsOfFile: setup.repo.root + "/" + file, encoding: .utf8)
    }

    @Test func theNextTaskStartsOnPassedWorkAndMergesRightAfterIt() async throws {
        let setup = try await setUp()
        defer { setup.repo.cleanUp() }
        try await approve(setup.engine, t1: "FAKE-SLOW-REVIEW", mergeWhenReady: true)
        let done = try await wait(setup.engine, "the plan") { $0.activePlanID == nil }
        let t1 = try task(done, "T1"), t2 = try task(done, "T2")
        #expect(t1.status == .merged && t2.status == .merged)
        // T2 started while T1 was in review, on T1's checked work, and merged only after T1.
        #expect(try #require(t2.startedAt) < (try #require(t1.mergedAt)), "T2 waited for T1 to merge")
        // Merged after T1 (the ledger keeps whole seconds, so the order is read from the branch and the chat).
        #expect(try #require(t2.mergedAt) >= (try #require(t1.mergedAt)))
        let order = try await setup.repo.git.run(["log", "--format=%s", "-3"], in: setup.repo.root).stdout
        #expect(order.hasPrefix("platform: T2 - Write b.txt\nplatform: T1 - Write a.txt\n"), "\(order)")
        let t1Candidate = try #require(t1.candidateCommit)
        #expect(t2.baseCommit == t1Candidate)
        #expect(FileManager.default.fileExists(atPath: setup.base.appendingPathComponent("told-stacked-b.txt").path))
        let saw = try FileManager.default.contentsOfDirectory(atPath: setup.base.path).filter { $0.hasPrefix("saw-a-b.txt-") }
        #expect(saw.count == 1, "T2's worker should have found T1's a.txt in its worktree")
        #expect(content(setup, "a.txt") == "a.txt v1\n" && content(setup, "b.txt") == "b.txt v1\n")
        let chat = await setup.engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("T2 starts on top of T1's work, which passed every check and is being reviewed") }, "\(chat)")
        let merges = chat.filter { $0.contains(" merged: ") }.map { String($0.prefix(2)) }
        #expect(merges == ["T1", "T2"], "\(chat)")
    }

    @Test func whenTheWorkBelowChangesTheTaskOnTopIsReplayedOnItsFinalVersion() async throws {
        let setup = try await setUp()
        defer { setup.repo.cleanUp() }
        try await approve(setup.engine, t1: "FAKE-SLOW-REVIEW FAKE-REVIEW-ONCE", mergeWhenReady: true)
        let done = try await wait(setup.engine, "the plan") { $0.activePlanID == nil }
        let t1 = try task(done, "T1"), t2 = try task(done, "T2")
        let chat = await setup.engine.chat.map(\.text)
        #expect(t1.status == .merged && t2.status == .merged, "\(chat)")
        // T1 went back for a review round after T2 had started on its first version; what merged is T1's second version
        // with T2's own change replayed on it, verified and reviewed again.
        #expect((t1.attempts ?? []).map(\.outcome) == [.changesRequested, .passed])
        #expect(content(setup, "a.txt") == "a.txt v2\n" && content(setup, "b.txt") == "b.txt v1\n")
        let head = try await setup.repo.git.head(setup.repo.root)
        #expect(t2.candidateCommit == head && t2.baseCommit == t1.candidateCommit)
        #expect(t2.verification?.passed == true && t2.verification?.commit == head)
        #expect(chat.contains { $0.contains("T2 was checked before T1 merged, so it was replayed on top") }, "\(chat)")
    }

    /// The guard that matters most: merging a task stacked on unmerged work would carry that work onto the branch.
    @Test func aStackedTaskNeverMergesBeforeTheWorkBelowIt() async throws {
        let setup = try await setUp()
        defer { setup.repo.cleanUp() }
        // T1's review takes long enough for T2 to finish on top of it.
        try await approve(setup.engine, t1: "FAKE-SLOW-REVIEW FAKE-SLOW-REVIEW", mergeWhenReady: false)
        let ready = try await wait(setup.engine, "T2 ready on top of T1") { ledger in
            (try? self.task(ledger, "T2"))?.status == .readyToMerge
        }
        #expect(try task(ready, "T1").status != .merged)
        let t2 = try task(ready, "T2")
        #expect(t2.stackedOn == "T1")
        await #expect(throws: EngineError.self) { try await setup.engine.mergeTask(t2.id) }
        #expect(try await setup.repo.git.head(setup.repo.root) == setup.initial)   // nothing reached the branch
        // Once T1 has merged, T2 follows.
        let both = try await wait(setup.engine, "T1 ready") { (try? self.task($0, "T1"))?.status == .readyToMerge }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, await setup.engine.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        try await setup.engine.mergeTask(try task(both, "T1").id)
        try await setup.engine.mergeTask(t2.id)
        #expect(content(setup, "a.txt") == "a.txt v1\n" && content(setup, "b.txt") == "b.txt v1\n")
    }

    /// A commit you make on the branch while a stacked task waits to merge: the task is replayed on it, checked and
    /// reviewed again, and merges. (Before, only a task starting took your commit in; with nothing able to start, the
    /// plan stalled on "main moved since this task started".)
    @Test func yourCommitOnTheBranchIsTakenInWhenAStackedTaskMerges() async throws {
        let setup = try await setUp()
        defer { setup.repo.cleanUp() }
        try await approve(setup.engine, t1: "FAKE-SLOW-REVIEW FAKE-SLOW-REVIEW", mergeWhenReady: false)
        let ready = try await wait(setup.engine, "T1 and T2 ready") { ledger in
            (try? self.task(ledger, "T1"))?.status == .readyToMerge && (try? self.task(ledger, "T2"))?.status == .readyToMerge
        }
        let t2 = try task(ready, "T2")
        #expect(t2.stackedOn == "T1")
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, await setup.engine.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        try await setup.engine.mergeTask(try task(ready, "T1").id)

        // You commit on main while T2 waits.
        try setup.repo.write("notes.txt", "mine\n")
        try await setup.repo.git.check(["add", "notes.txt"], in: setup.repo.root)
        try await setup.repo.git.check(["-c", "commit.gpgsign=false", "commit", "-q", "--no-verify", "-m", "my notes"], in: setup.repo.root)
        let yours = try await setup.repo.git.head(setup.repo.root)

        try await setup.engine.mergeTask(t2.id)
        let merged = try task(try #require(await setup.engine.project?.store.ledger), "T2")
        #expect(merged.status == .merged)
        #expect(content(setup, "notes.txt") == "mine\n" && content(setup, "a.txt") == "a.txt v1\n" && content(setup, "b.txt") == "b.txt v1\n")
        // Replayed on your commit, checked there and reviewed again before it merged.
        let head = try await setup.repo.git.head(setup.repo.root)
        #expect(merged.baseCommit == yours && merged.candidateCommit == head)
        #expect(merged.verification?.passed == true && merged.verification?.commit == head)
        let chat = await setup.engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("T2 was checked before your commits on main merged, so it was replayed on top") }, "\(chat)")
    }

    @Test func turnedOffTheNextTaskWaitsForTheMerge() async throws {
        let setup = try await setUp(stacking: false)
        defer { setup.repo.cleanUp() }
        try await approve(setup.engine, t1: "FAKE-SLOW-REVIEW", mergeWhenReady: true)
        let done = try await wait(setup.engine, "the plan") { $0.activePlanID == nil }
        #expect(try #require(try task(done, "T2").startedAt) >= (try #require(try task(done, "T1").mergedAt)))
    }
}

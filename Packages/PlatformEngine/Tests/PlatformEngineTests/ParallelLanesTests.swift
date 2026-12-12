import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Parallel lanes through the real engine, git and verification, with a scripted stand-in for the Claude CLI
/// (no network, no quota): independent tasks run at the same time in their own worktrees, merges stay one at a
/// time, and a candidate checked before another task merged is replayed on top and verified again first.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct ParallelLanesTests {
    /// Answers `--version` and `auth status` like the real CLI; as a worker, writes the file named by
    /// `FAKE-WRITE:<path>` in its task, waits a moment (so lanes overlap) and reports through `structured_output`.
    /// As a reviewer it approves, except that a re-review after a replay of a task marked `FAKE-REJECT-REPLAY`
    /// asks for changes, one of a task marked `FAKE-BAD-REPLAY` answers with an invalid review, and while the epoch in
    /// `bin/replay-limit-until` is ahead, re-reviews are refused for the usage limit.
    static let fakeClaude = #"""
    #!/bin/sh
    case "$1" in
      --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
      auth) echo '{"loggedIn": true}'; exit 0 ;;
    esac
    prompt=$(cat)
    case "$prompt" in
      *"You are a code reviewer"*)
        verdict=approve; summary="Looks right."; issues='[]'
        case "$prompt" in
          *"RE-REVIEW AFTER REPLAY"*)
            until=$(cat "$(dirname "$0")/replay-limit-until" 2>/dev/null || echo 0)
            if [ "$(date +%s)" -lt "$until" ]; then
              echo '{"type":"system","subtype":"init"}'
              echo '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":'"$until"',"rateLimitType":"five_hour","overageStatus":"rejected","unifiedWindows":{"five_hour":{"utilization":1.01,"resetsAt":'"$until"',"status":"rejected"}}}}'
              echo '{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"result":"You'"'"'ve hit your 5-hour limit · resets 9:10pm (America/New_York) · out of usage credits"}'
              exit 1
            fi
            case "$prompt" in *FAKE-BAD-REPLAY*)
              echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"no verdict"}}'
              exit 0 ;;
            esac
            summary="Re-read after replay: fits with the merged work."
            case "$prompt" in
              *FAKE-REJECT-REPLAY*) verdict=request_changes; summary="Clashes with the work merged ahead."
                                    issues='["b.txt: clashes with what merged ahead; rename it."]' ;;
            esac ;;
        esac
        printf '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"verdict":"%s","summary":"%s","issues":%s,"followUps":[]}}\n' "$verdict" "$summary" "$issues"
        exit 0 ;;
    esac
    # Like the real CLI, only a worker run (acceptEdits) writes; read-only runs such as a failure's diagnosis, which
    # runs in the repository root and quotes the task, never do.
    file=""
    case " $* " in *" acceptEdits "*) file=$(printf '%s' "$prompt" | sed -n 's/.*FAKE-WRITE:\([A-Za-z0-9._/-]*\).*/\1/p' | head -n 1) ;; esac
    # A run that continues work which conflicts with what merged meanwhile: note what it was told and what it found.
    case "$prompt" in *"CONFLICTS WITH WORK MERGED MEANWHILE"*)
      touch "$(dirname "$0")/told-about-conflicts"
      [ -n "$file" ] && grep -q '^<<<<<<<' "$file" 2>/dev/null && touch "$(dirname "$0")/found-markers" ;;
    esac
    if [ -n "$file" ]; then
      mkdir -p "$(dirname "$file")"
      echo "written for $file by $$" > "$file"
      sleep 2
    fi
    echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote the file the task asked for.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
    """#

    struct Setup {
        let repo: TempRepo
        let engine: Engine
        let initial: String
    }

    private func setUp(verification: String, lanes: Int, crossReview: Bool = false, retries: Int = 0,
                       setup: [CommandSpec] = []) async throws -> Setup {
        let repo = try await TempRepo()
        let fake = repo.support.deletingLastPathComponent().appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fakeClaude.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/sh", arguments: ["-c", verification])])
        config.executables["claude"] = fake.path
        config.orchestrator = ModelSelection(provider: .claude)
        config.setupCommands = setup
        var autopilot = Autopilot(retries: retries, escalate: false, crossReview: crossReview, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        autopilot.lanes = lanes
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        let health = await engine.agentHealth(.claude)
        #expect(health?.available == true, "\(health?.problem ?? "no health")")
        return Setup(repo: repo, engine: engine, initial: try await repo.git.head(repo.root))
    }

    /// `pointer`: the file the planner points the task at, when it differs from the one it writes.
    private func approve(_ engine: Engine, files: [(id: String, file: String)], pointers: [String: String] = [:],
                         notes: [String: String] = [:], mergeWhenReady: Bool) async throws {
        let claude = ModelSelection(provider: .claude)
        let tasks = files.map {
            TaskDefinition(id: $0.id, title: "Write \($0.file)", description: "Create the file. FAKE-WRITE:\($0.file) \(notes[$0.id] ?? "")", agent: .claude,
                           acceptanceCriteria: ["\($0.file) exists"], dependsOn: [], startHere: [pointers[$0.id] ?? $0.file])
        }
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Independent files", tasks: tasks), orchestrator: claude,
                                    requestText: "Write the files", assignments: Dictionary(uniqueKeysWithValues: files.map { ($0.id, claude) }))
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: mergeWhenReady)
    }

    /// Polls the ledger until `done` holds (or fails the test after `seconds`).
    private func wait(_ engine: Engine, seconds: Double = 90, _ what: String, until done: @escaping (Ledger) -> Bool) async throws -> Ledger {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let ledger = await engine.project?.store.ledger, done(ledger) { return ledger }
            try await Task.sleep(for: .milliseconds(200))
        }
        let ledger = await engine.project?.store.ledger
        Issue.record("Timed out waiting for \(what): \(ledger?.tasks.map { "\($0.definition.id)=\($0.status.rawValue) \($0.failureReason ?? "")" } ?? [])")
        throw CancellationError()
    }

    /// A task shows as ready to merge a moment before its run is released, and merging refuses until then.
    private func settled(_ engine: Engine) async throws {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, await engine.isBusy { try await Task.sleep(for: .milliseconds(50)) }
    }

    private func task(_ ledger: Ledger, _ id: String) throws -> AgentTask {
        try #require(ledger.tasks.first { $0.definition.id == id })
    }

    @Test func independentTasksRunTogetherAndTheSecondIsReverifiedOnTopOfTheFirst() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], mergeWhenReady: false)

        let ready = try await wait(engine, "both candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        // They ran at the same time, each from the same commit in its own worktree.
        let s1 = try #require(t1.startedAt), f1 = try #require(t1.finishedAt), s2 = try #require(t2.startedAt), f2 = try #require(t2.finishedAt)
        #expect(s1 < f2 && s2 < f1, "the two tasks did not overlap")
        #expect(t1.baseCommit == setup.initial && t2.baseCommit == setup.initial)
        #expect(t1.worktreePath != t2.worktreePath)

        try await settled(engine)   // a candidate reads ready a moment before its run finishes its bookkeeping
        try await engine.mergeTask(t1.id)
        let afterFirst = await engine.project?.store.ledger
        let t1Candidate = try #require(t1.candidateCommit)
        #expect(try await setup.repo.git.head(setup.repo.root) == t1Candidate)
        #expect(afterFirst.map { try? task($0, "T2").baseCommit } == setup.initial)

        // T2 was checked before T1 merged: it is replayed on T1 and verified again, then fast-forwarded.
        try await engine.mergeTask(t2.id)
        let done = try await wait(engine, "T2 merged") { ledger in ledger.tasks.allSatisfy { $0.status == .merged } }
        let merged2 = try task(done, "T2")
        let head = try await setup.repo.git.head(setup.repo.root)
        #expect(merged2.baseCommit == t1Candidate)
        #expect(merged2.candidateCommit == head && merged2.candidateCommit != t2.candidateCommit)
        #expect(merged2.verification?.commit == head && merged2.verification?.passed == true)
        #expect(try await setup.repo.git.isAncestor(t1Candidate, of: head, in: setup.repo.root))
        #expect(FileManager.default.fileExists(atPath: setup.repo.root + "/a.txt"))
        #expect(FileManager.default.fileExists(atPath: setup.repo.root + "/b.txt"))
    }

    @Test func aCandidateThatBreaksOnTopOfTheOtherIsStoppedBeforeMerging() async throws {
        // Each file alone passes; both together fail. Only the re-check on the latest commit can see that.
        let setup = try await setUp(verification: "! (test -f a.txt && test -f b.txt)", lanes: 2)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], mergeWhenReady: false)
        let ready = try await wait(engine, "both candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        try await settled(engine)   // a candidate reads ready a moment before its run finishes its bookkeeping
        try await engine.mergeTask(t1.id)
        let t1Candidate = try #require(t1.candidateCommit)

        await #expect(throws: EngineError.self) { try await engine.mergeTask(t2.id) }
        let after = try #require(await engine.project?.store.ledger)
        let stopped = try task(after, "T2")
        #expect(stopped.status == .failed)
        #expect(stopped.failureReason?.contains("no longer passes") == true)
        #expect(stopped.verification?.passed == false)
        #expect(try await setup.repo.git.head(setup.repo.root) == t1Candidate)   // nothing broken reached main
        #expect(!FileManager.default.fileExists(atPath: setup.repo.root + "/b.txt"))
    }

    @Test func oneLaneKeepsTheSerialOrder() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 1)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], mergeWhenReady: true)
        let done = try await wait(engine, "both merged") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .merged }
        }
        let t1 = try task(done, "T1"), t2 = try task(done, "T2")
        // T2 started only after T1 merged, from T1's commit; nothing needed a replay.
        #expect(try #require(t2.startedAt) >= (try #require(t1.mergedAt)))
        #expect(t2.baseCommit == t1.candidateCommit)
    }

    @Test func approveOnceMergesBothLanesOneAtATime() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt"), ("T3", "c.txt")], mergeWhenReady: true)
        let done = try await wait(engine, "all merged") { ledger in
            ledger.tasks.count == 3 && ledger.tasks.allSatisfy { $0.status == .merged }
        }
        let head = try await setup.repo.git.head(setup.repo.root)
        // One straight line of fast-forwards: every merged candidate is in HEAD's history, the last one is HEAD.
        for task in done.tasks { #expect(try await setup.repo.git.isAncestor(try #require(task.candidateCommit), of: head, in: setup.repo.root)) }
        #expect(done.tasks.contains { $0.candidateCommit == head })
        #expect(done.tasks.allSatisfy { $0.verification?.commit == $0.candidateCommit && $0.verification?.passed == true })
        for file in ["a.txt", "b.txt", "c.txt"] { #expect(FileManager.default.fileExists(atPath: setup.repo.root + "/" + file)) }
        #expect(done.tasks.allSatisfy { $0.attempt == 1 })
    }

    @Test func aRealConflictRunsTheTaskAgainOnTopInsteadOfMerging() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        // The planner pointed them at different files, but both end up writing shared.txt.
        try await approve(engine, files: [("T1", "shared.txt"), ("T2", "shared.txt")], pointers: ["T1": "a.txt", "T2": "b.txt"],
                          mergeWhenReady: false)
        let ready = try await wait(engine, "both candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        try await settled(engine)   // a candidate reads ready a moment before its run finishes its bookkeeping
        try await engine.mergeTask(t1.id)
        let t1Candidate = try #require(t1.candidateCommit)
        try await engine.mergeTask(t2.id)   // conflicts: T2 is queued to run again on top of T1, keeping nothing broken
        #expect(try await setup.repo.git.head(setup.repo.root) == t1Candidate)
        let rerun = try await wait(engine, "T2 re-run on top of T1") { ledger in
            (try? self.task(ledger, "T2")).map { $0.status == .readyToMerge && $0.baseCommit == t1Candidate } ?? false
        }
        #expect(try task(rerun, "T2").attempt == 2)
        // It kept its work: the conflict was marked in its file, and its AI was told to resolve it rather than start over.
        let bin = setup.repo.support.deletingLastPathComponent().appendingPathComponent("bin")
        #expect(FileManager.default.fileExists(atPath: bin.appendingPathComponent("told-about-conflicts").path))
        #expect(FileManager.default.fileExists(atPath: bin.appendingPathComponent("found-markers").path))
        #expect(try task(rerun, "T2").attempts?.last?.repair == true)
        try await settled(engine)   // the re-run's last bookkeeping, after its status already says ready
        try await engine.mergeTask(t2.id)
        let head = try await setup.repo.git.head(setup.repo.root)
        #expect(try await setup.repo.git.isAncestor(t1Candidate, of: head, in: setup.repo.root) && head != t1Candidate)
    }

    /// Orbit's plan predates `changes`: every task was pointed at the same hub files, so none ever ran beside another.
    /// Files a task is pointed at are files to read; only what it changes can clash.
    @Test func tasksPointedAtTheSameFilesStillRunTogether() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], pointers: ["T1": "README.md", "T2": "README.md"],
                          mergeWhenReady: false)
        let ready = try await wait(engine, "both candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        let s1 = try #require(t1.startedAt), f1 = try #require(t1.finishedAt), s2 = try #require(t2.startedAt), f2 = try #require(t2.finishedAt)
        #expect(s1 < f2 && s2 < f1, "the two tasks did not overlap")
    }

    // MARK: - Breakdowns

    /// Orbit stalled overnight: a setup install timed out, which failed its task for good and stopped the plan until
    /// morning. A failed setup step is a breakdown, not the AI's failure: it runs again after a wait, without using a try,
    /// and when it keeps failing only the tasks that need it wait; the rest of the plan carries on.
    @Test func aBrokenSetupIsRetriedFreelyAndTheRestOfThePlanCarriesOn() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let counter = scratch.appendingPathComponent("runs").path
        // The first four setup runs fail (T1's first try and its three free retries), then setup works again.
        let flaky = CommandSpec(id: "install", executable: "/bin/sh", arguments: ["-c",
            "n=$(( $(cat '\(counter)' 2>/dev/null || echo 0) + 1 )); echo $n > '\(counter)'; [ $n -gt 4 ] || { echo 'registry timed out' >&2; exit 1; }"])
        let setup = try await setUp(verification: "test -f README.md", lanes: 1, retries: 1, setup: [flaky])
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        // No wait between tries, so T1 uses up its free retries before T2 starts (with a wait, T2 runs meanwhile).
        await engine.setInterruptionBackoff(.zero)
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], mergeWhenReady: true)
        let done = try await wait(engine, seconds: 60, "T2 merged while T1 waits") { ledger in
            ((try? self.task(ledger, "T2"))?.status == .merged) && ((try? self.task(ledger, "T1"))?.status == .failed)
        }
        let t1 = try task(done, "T1")
        let attempts = t1.attempts ?? []
        #expect(attempts.count == 4 && attempts.allSatisfy { $0.interruption == .setup && !$0.countsAgainstWorker }, "\(attempts)")
        #expect(t1.attempt - Engine.uncountedAttempts(t1) == 0, "a broken setup used up a try")
        #expect(t1.failureReason?.contains("registry timed out") == true || t1.failureReason?.contains("install") == true)
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("could not be set up") && $0.contains("doesn't count as a try") }, "\(chat)")
        #expect(chat.contains { $0.contains("T2 doesn't depend on T1") }, "\(chat)")
    }

    /// While an interrupted task waits out its backoff, other lanes don't wait for it.
    @Test func aTaskWaitingOutItsBackoffLeavesItsLaneToOthers() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let counter = scratch.appendingPathComponent("runs").path
        let flaky = CommandSpec(id: "install", executable: "/bin/sh", arguments: ["-c",
            "n=$(( $(cat '\(counter)' 2>/dev/null || echo 0) + 1 )); echo $n > '\(counter)'; [ $n -gt 1 ] || exit 1"])
        let setup = try await setUp(verification: "test -f README.md", lanes: 2, retries: 1, setup: [flaky])
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        await engine.setInterruptionBackoff(.milliseconds(400))   // a setup retry waits 8 × this
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt"), ("T3", "c.txt")], mergeWhenReady: true)
        let done = try await wait(engine, seconds: 60, "everything merged") { ledger in
            ledger.tasks.count == 3 && ledger.tasks.allSatisfy { $0.status == .merged }
        }
        let retried = try #require(done.tasks.first { ($0.attempts ?? []).first?.interruption == .setup })
        #expect(retried.retryAfter == nil)
        // The others finished while it waited.
        let waitedUntil = try #require(retried.attempts?.last?.startedAt)
        #expect(done.tasks.filter { $0.id != retried.id }.allSatisfy { ($0.finishedAt ?? .distantFuture) < waitedUntil },
                "\(done.tasks.map { "\($0.definition.id) \($0.startedAt!) \($0.finishedAt!)" }) retried at \(waitedUntil)")
    }

    // MARK: - Re-review after a replay

    @Test func aReplayedCandidateIsReviewedAgainWithWhatMergedAhead() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2, crossReview: true)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], mergeWhenReady: false)
        let ready = try await wait(engine, "both reviewed candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge && $0.review?.verdict == .approve }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        #expect(t2.review?.summary == "Looks right.")
        try await settled(engine)   // a candidate reads ready a moment before its run finishes its bookkeeping
        try await engine.mergeTask(t1.id)
        try await engine.mergeTask(t2.id)
        let done = try await wait(engine, "both merged") { ledger in ledger.tasks.allSatisfy { $0.status == .merged } }
        let merged = try task(done, "T2")
        #expect(merged.review?.summary == "Re-read after replay: fits with the merged work.")
        #expect(merged.baseCommit == t1.candidateCommit)
        #expect(merged.attempts?.last?.outcome == .passed)
    }

    /// Seen with the real CLIs: T2 finished a moment after T1 merged, yet it had been checked on the commit before T1.
    /// What merged ahead is read from Git, not from the clock, so the message and the re-review still name T1.
    @Test func whatMergedAheadIsNamedEvenWhenItMergedBeforeTheCandidateFinished() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2, crossReview: true)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], mergeWhenReady: false)
        let ready = try await wait(engine, "both reviewed candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge && $0.review != nil }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        try await settled(engine)   // a candidate reads ready a moment before its run finishes its bookkeeping
        try await engine.mergeTask(t1.id)
        let project = try #require(await engine.project)
        _ = try await project.store.update { ledger in
            try ledger.updateTask(t2.id) { $0.finishedAt = Date().addingTimeInterval(60) }
        }
        try await engine.mergeTask(t2.id)
        let done = try await wait(engine, "both merged") { ledger in ledger.tasks.allSatisfy { $0.status == .merged } }
        #expect(try task(done, "T2").baseCommit == t1.candidateCommit)
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("T2 was checked before T1 merged") }, "\(chat)")
        #expect(chat.contains { $0.contains("T2 re-reviewed on top of T1") }, "\(chat)")
        let runs = try FileManager.default.contentsOfDirectory(at: project.paths.root.appendingPathComponent("runs"), includingPropertiesForKeys: nil)
        let prompts = runs.compactMap { try? String(contentsOf: $0.appendingPathComponent("prompt.txt"), encoding: .utf8) }
        let reReview = try #require(prompts.first { $0.contains("RE-REVIEW AFTER REPLAY") })
        #expect(reReview.contains("T1 Write a.txt"))
    }

    @Test func aReReviewThatAsksForChangesSendsTheTaskBackForAnotherAttempt() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2, crossReview: true, retries: 1)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], notes: ["T2": "FAKE-REJECT-REPLAY"], mergeWhenReady: false)
        let ready = try await wait(engine, "both candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        try await settled(engine)   // a candidate reads ready a moment before its run finishes its bookkeeping
        try await engine.mergeTask(t1.id)
        let t1Candidate = try #require(t1.candidateCommit)
        try await engine.mergeTask(t2.id)   // re-review asks for changes: retried, not merged
        #expect(try await setup.repo.git.head(setup.repo.root) == t1Candidate)
        let again = try await wait(engine, "T2's second attempt") { ledger in
            (try? self.task(ledger, "T2")).map { $0.attempt == 2 && $0.status == .readyToMerge } ?? false
        }
        let second = try task(again, "T2")
        #expect(second.baseCommit == t1Candidate)
        #expect(second.attempts?.first?.outcome == .changesRequested)
        try await settled(engine)
        try await engine.mergeTask(t2.id)
        #expect(try await setup.repo.git.head(setup.repo.root) == second.candidateCommit)
    }

    @Test func withNoRetriesLeftAReReviewsConcernsWaitForYou() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2, crossReview: true, retries: 0)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], notes: ["T2": "FAKE-REJECT-REPLAY"], mergeWhenReady: false)
        let ready = try await wait(engine, "both candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        try await settled(engine)   // a candidate reads ready a moment before its run finishes its bookkeeping
        try await engine.mergeTask(t1.id)
        let t1Candidate = try #require(t1.candidateCommit)
        await #expect(throws: EngineError.self) { try await engine.mergeTask(t2.id) }
        let waiting = try task(try #require(await engine.project?.store.ledger), "T2")
        #expect(waiting.status == .readyToMerge && waiting.review?.verdict == .requestChanges)
        #expect(waiting.baseCommit == t1Candidate)
        #expect(try await setup.repo.git.head(setup.repo.root) == t1Candidate)
        // You read the concerns and merge it anyway.
        try await engine.mergeTask(t2.id)
        #expect(try await setup.repo.git.head(setup.repo.root) == waiting.candidateCommit)
    }

    /// The re-review of a replayed change can't run because its AI is at its usage limit. It used to merge on the review
    /// of the version before the replay. Now it waits, and when the limit lifts it is verified and reviewed again by
    /// itself (the agent isn't run again), then merges.
    @Test func aReplayedChangeWhoseReReviewHitsALimitIsReviewedAgainWhenTheLimitLifts() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2, crossReview: true)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], mergeWhenReady: false)
        let ready = try await wait(engine, "both reviewed candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge && $0.review?.verdict == .approve }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        try await settled(engine)
        try await engine.mergeTask(t1.id)
        let t1Candidate = try #require(t1.candidateCommit)
        // Claude Code reaches its limit just as T2's re-review starts, for a few seconds.
        let bin = setup.repo.support.deletingLastPathComponent().appendingPathComponent("bin")
        try "\(Int(Date().timeIntervalSince1970) + 5)".write(to: bin.appendingPathComponent("replay-limit-until"), atomically: true, encoding: .utf8)
        await #expect(throws: EngineError.self) { try await engine.mergeTask(t2.id) }
        #expect(try await setup.repo.git.head(setup.repo.root) == t1Candidate, "it didn't merge on the old review")
        let held = try task(try #require(await engine.project?.store.ledger), "T2")
        #expect(held.status == .queued && held.resumeChecks == true && held.review == nil && held.retryAfter != nil, "\(held.status)")
        // Its attempt is open again, so what the coming review says counts (a request for changes is a review round).
        #expect(held.attempts?.last?.outcome == .running)
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("It doesn't merge on the review of the version before the replay: it is verified and reviewed again at") }, "\(chat)")

        // The limit lifts: its checks run again by themselves, on the replayed candidate, and a fresh review approves it.
        let again = try await wait(engine, seconds: 60, "T2 checked again") { ledger in
            (try? self.task(ledger, "T2")).map { $0.status == .readyToMerge && $0.review?.verdict == .approve } ?? false
        }
        // The attempt's outcome is written after its review: read it once the engine has settled.
        try await settled(engine)
        let rechecked = try task(try #require(await engine.project?.store.ledger), "T2")
        #expect(rechecked.status == .readyToMerge && rechecked.review?.verdict == .approve, "\(rechecked.status)")
        #expect(rechecked.attempt == t2.attempt, "the agent wasn't run again")
        #expect(rechecked.attempts?.last?.outcome == .passed)
        #expect(rechecked.reviewIssuesNumbered != nil, "the task keeps its issue count across the replay")
        #expect(rechecked.baseCommit == t1Candidate && rechecked.candidateCommit == held.candidateCommit)
        try await engine.mergeTask(t2.id)
        #expect(try await setup.repo.git.head(setup.repo.root) == rechecked.candidateCommit)
    }

    /// A re-review that can't run for any other reason (here, an invalid answer) never merges the change on the old
    /// review, nor by itself: it waits for you, and merging it from its task page takes it as it is.
    @Test func aReplayedChangeNoAICouldReviewAgainWaitsForYou() async throws {
        let setup = try await setUp(verification: "test -f README.md", lanes: 2, crossReview: true)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")], notes: ["T2": "FAKE-BAD-REPLAY"], mergeWhenReady: false)
        let ready = try await wait(engine, "both reviewed candidates") { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge && $0.review?.verdict == .approve }
        }
        let t1 = try task(ready, "T1"), t2 = try task(ready, "T2")
        try await settled(engine)
        try await engine.mergeTask(t1.id)
        let t1Candidate = try #require(t1.candidateCommit)
        await #expect(throws: EngineError.self) { try await engine.mergeTask(t2.id) }
        #expect(try await setup.repo.git.head(setup.repo.root) == t1Candidate, "it didn't merge on the old review")
        let held = try task(try #require(await engine.project?.store.ledger), "T2")
        #expect(held.status == .readyToMerge && held.review == nil && held.baseCommit == t1Candidate, "\(held.status)")
        #expect(held.candidateCommit != t2.candidateCommit, "it holds the replayed candidate")
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("It doesn't merge on the review of the version before the replay, nor by itself unreviewed") }, "\(chat)")
        // You merge it.
        try await engine.mergeTask(t2.id)
        #expect(try await setup.repo.git.head(setup.repo.root) == held.candidateCommit)
    }
}

extension Engine {
    func setInterruptionBackoff(_ backoff: Duration) { interruptionBackoff = backoff }
}

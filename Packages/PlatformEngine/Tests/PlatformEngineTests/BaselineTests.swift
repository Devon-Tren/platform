import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// A check that already fails on the target before any change (a broken test on main, a missing tool, a wrong command)
/// stops the task once, with what to do, instead of spending every retry and the AI's record on it.
/// Through the real engine, git and verification with a scripted stand-in for the Claude CLI.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct BaselineTests {
    /// Answers `--version` and `auth status` like the real CLI. As a worker it writes the file named by
    /// `FAKE-WRITE:<path>` in its task, waits a moment (so lanes overlap) and reports through `structured_output`;
    /// in any other role it writes nothing.
    static let fakeClaude = #"""
    #!/bin/sh
    case "$1" in
      --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
      auth) echo '{"loggedIn": true}'; exit 0 ;;
    esac
    prompt=$(cat)
    case "$prompt" in
      *"You are an implementation agent"*)
        file=$(printf '%s' "$prompt" | sed -n 's/.*FAKE-WRITE:\([A-Za-z0-9._/-]*\).*/\1/p' | head -n 1)
        if [ -n "$file" ]; then
          mkdir -p "$(dirname "$file")"
          echo "written for $file by $$" > "$file"
          sleep 1
        fi ;;
    esac
    echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote the file the task asked for.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
    """#

    struct Setup {
        let repo: TempRepo
        let engine: Engine
        let paths: ProjectPaths
    }

    private func setUp(verification: String, lanes: Int = 1, retries: Int) async throws -> Setup {
        let repo = try await TempRepo()
        let fake = repo.support.deletingLastPathComponent().appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fakeClaude.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/sh", arguments: ["-c", verification])])
        config.executables["claude"] = fake.path
        config.orchestrator = ModelSelection(provider: .claude)
        var autopilot = Autopilot(retries: retries, escalate: false, crossReview: false, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        autopilot.lanes = lanes
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.agentHealth(.claude)?.available == true)
        return Setup(repo: repo, engine: engine, paths: paths)
    }

    private func approve(_ engine: Engine, files: [(id: String, file: String)]) async throws {
        let claude = ModelSelection(provider: .claude)
        let tasks = files.map {
            TaskDefinition(id: $0.id, title: "Write \($0.file)", description: "Create the file. FAKE-WRITE:\($0.file)", agent: .claude,
                           acceptanceCriteria: ["\($0.file) exists"], dependsOn: [], startHere: [$0.file])
        }
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Independent files", tasks: tasks), orchestrator: claude,
                                    requestText: "Write the files", assignments: Dictionary(uniqueKeysWithValues: files.map { ($0.id, claude) }))
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)
    }

    private func wait(_ engine: Engine, seconds: Double = 60, _ what: String, until done: @escaping (Ledger) -> Bool) async throws -> Ledger {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let ledger = await engine.project?.store.ledger, done(ledger) { return ledger }
            try await Task.sleep(for: .milliseconds(100))
        }
        let ledger = await engine.project?.store.ledger
        Issue.record("Timed out waiting for \(what): \(ledger?.tasks.map { "\($0.definition.id)=\($0.status.rawValue)#\($0.attempt) \($0.failureReason ?? "")" } ?? [])")
        throw CancellationError()
    }

    private func task(_ ledger: Ledger, _ id: String) throws -> AgentTask {
        try #require(ledger.tasks.first { $0.definition.id == id })
    }

    /// Stopped on a broken check, with its attempt closed.
    private func stopped(_ ledger: Ledger, _ id: String) -> Bool {
        guard let task = try? task(ledger, id) else { return false }
        return task.status == .failed && task.attempts?.last?.baselineFailed == true
    }

    /// The baseline runs' log folders (one per run).
    private func baselineRuns(_ paths: ProjectPaths) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: paths.root.appendingPathComponent("baseline").path)) ?? []
    }

    @Test func aCheckThatFailsOnTheTargetStopsTheTaskOnceAndHoldsThePlan() async throws {
        let setup = try await setUp(verification: "test -f MISSING.txt", retries: 2)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")])
        _ = try await wait(engine, "T1 to stop") { self.stopped($0, "T1") }
        try await Task.sleep(for: .seconds(1.5))   // nothing else starts meanwhile

        let ledger = try #require(await engine.project?.store.ledger)
        let t1 = try task(ledger, "T1"), t2 = try task(ledger, "T2")
        #expect(t1.attempt == 1, "a broken check was retried")
        #expect(t1.failureReason?.contains("fails on main") == true, "\(t1.failureReason ?? "")")
        #expect(t2.status == .queued && t2.attempt == 0, "T2 started although the check fails on main")
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("T1 stopped: \"check\" fails on main without T1's change too") }, "\(chat)")
        #expect(chat.contains { $0.contains("Checking whether it also fails on main") })
        #expect(!chat.contains { $0.contains("Retrying automatically") })
        // The AI's record doesn't count it, and the check left nothing behind.
        #expect(TrackRecords.compute(ledger.tasks).isEmpty)
        #expect(ReportCard.compute(plans: ledger.plans, tasks: ledger.tasks).overall.failedChecks == 0)
        #expect(baselineRuns(setup.paths).count == 1)
        let worktrees = try await setup.repo.git.check(["worktree", "list"], in: setup.repo.root)
        #expect(!worktrees.contains("baseline-"))
        #expect(!((try? FileManager.default.contentsOfDirectory(atPath: setup.paths.worktrees.path)) ?? []).contains { $0.hasPrefix("baseline-") })
    }

    @Test func aChangeThatBreaksAHealthyCheckIsRetriedAsUsual() async throws {
        let setup = try await setUp(verification: "test ! -f a.txt", retries: 1)   // passes on main, fails with the change
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt")])
        let ledger = try await wait(engine, "T1 out of retries") { ledger in
            (try? self.task(ledger, "T1")).map { $0.attempt == 2 && $0.status == .failed && $0.attempts?.last?.outcome == .failed } ?? false
        }
        let t1 = try task(ledger, "T1")
        #expect(t1.attempts?.allSatisfy { $0.baselineFailed != true } == true)
        #expect(t1.failureReason?.hasPrefix("Verification failed") == true, "\(t1.failureReason ?? "")")
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("Retrying automatically") })
        #expect(!chat.contains { $0.contains("T1 stopped") })
        // Checked once on main; the second attempt started from the same commit and reused the answer.
        #expect(baselineRuns(setup.paths).count == 1)
        #expect(chat.filter { $0.contains("Checking whether it also fails") }.count == 1)
        #expect(TrackRecords.compute(ledger.tasks)[TrackRecords.key(ModelSelection(provider: .claude))]?.attempts == 2)
    }

    /// Orbit's T19: a timing test failed with the change, and once on main too, so main looked broken and the task
    /// stopped. Each failure is run again now: the check fails twice with the change, then once on main and passes when
    /// run again there. Main isn't broken; the task is retried as usual, told the check is flaky, and passes.
    @Test func aCheckThatFailsOnlySometimesOnTheTargetDoesntStopTheTask() async throws {
        let runs = FileManager.default.temporaryDirectory.appendingPathComponent("flaky-runs-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: runs) }
        // Runs 1-3 fail (the change twice, main once), every run after passes.
        let setup = try await setUp(verification: "echo run >> '\(runs)'; [ $(wc -l < '\(runs)') -gt 3 ] || { echo 'assert (26, 1) == (22, 1)'; exit 1; }",
                                    retries: 1)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt")])
        let ledger = try await wait(engine, "T1 to merge") { (try? self.task($0, "T1"))?.status == .merged }
        let t1 = try task(ledger, "T1")
        #expect(t1.attempts?.map(\.outcome) == [.failed, .passed], "\(t1.attempts ?? [])")
        #expect(t1.attempts?.allSatisfy { $0.baselineFailed != true } == true)
        #expect(t1.attempts?.first?.note?.contains("\"check\" also failed once on main") == true, "\(t1.attempts?.first?.note ?? "")")
        #expect(try String(contentsOfFile: runs, encoding: .utf8).split(separator: "\n").count == 5)
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("T1: \"check\" also failed once on main without T1's change, then passed when run again there")
                                && $0.contains("a flaky check. The retry is told so.") }, "\(chat)")
        #expect(!chat.contains { $0.contains("T1 stopped") })
        #expect(baselineRuns(setup.paths).count == 1)
    }

    @Test func fixingTheTargetAndRetryingCarriesThePlanOn() async throws {
        let setup = try await setUp(verification: "test -f MISSING.txt", retries: 0)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt")])
        let stoppedLedger = try await wait(engine, "T1 to stop") { self.stopped($0, "T1") }

        // You fix main, then retry: T1 builds on the fix and passes, and T2 is no longer held.
        try setup.repo.write("MISSING.txt", "here now\n")
        try await setup.repo.git.check(["add", "MISSING.txt"], in: setup.repo.root)
        try await setup.repo.git.check(["commit", "-q", "-m", "fix the check"], in: setup.repo.root)
        try await engine.retryTask(try task(stoppedLedger, "T1").id)
        let done = try await wait(engine, "the plan to complete") { $0.activePlanID == nil && $0.plans.last?.status == .completed }

        let t1 = try task(done, "T1")
        #expect(done.tasks.allSatisfy { $0.status == .merged })
        #expect(t1.attempts?.map(\.outcome) == [.failed, .passed])
        #expect(t1.attempts?.first?.baselineFailed == true)
        // The stop wasn't the AI's: it counts as a first-try pass with no failed check.
        let card = ReportCard.compute(plans: done.plans, tasks: done.tasks).overall
        #expect(card.firstTry == 2 && card.failedChecks == 0)
    }

    @Test func retryingWithoutAFixRunsTheTaskWithoutStoppingOnTheCheckAgain() async throws {
        let setup = try await setUp(verification: "test -f MISSING.txt", retries: 0)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt")])
        let first = try await wait(engine, "T1 to stop") { self.stopped($0, "T1") }

        // Maybe T1 is meant to make the check pass: retrying runs it, and its failure is an ordinary one.
        try await engine.retryTask(try task(first, "T1").id)
        let ledger = try await wait(engine, "the second attempt") { ledger in
            (try? self.task(ledger, "T1")).map { $0.attempt == 2 && $0.status == .failed && $0.attempts?.last?.outcome == .failed } ?? false
        }
        let t1 = try task(ledger, "T1")
        #expect(t1.attempts?.map { $0.baselineFailed == true } == [true, false])
        #expect(t1.failureReason?.hasPrefix("Verification failed") == true, "\(t1.failureReason ?? "")")
        #expect(await engine.chat.filter { $0.text.contains("T1 stopped") }.count == 1)
        #expect(baselineRuns(setup.paths).count == 1)
    }

    @Test func lanesThatFailTheSameWayShareOneCheckAndNothingNewStarts() async throws {
        let setup = try await setUp(verification: "test -f MISSING.txt", lanes: 2, retries: 2)
        defer { setup.repo.cleanUp() }
        let engine = setup.engine
        try await approve(engine, files: [("T1", "a.txt"), ("T2", "b.txt"), ("T3", "c.txt")])
        _ = try await wait(engine, "T1 and T2 to stop") { self.stopped($0, "T1") && self.stopped($0, "T2") }
        try await Task.sleep(for: .seconds(1.5))

        let ledger = try #require(await engine.project?.store.ledger)
        #expect(try task(ledger, "T1").attempt == 1 && task(ledger, "T2").attempt == 1)
        let t3 = try task(ledger, "T3")
        #expect(t3.status == .queued && t3.attempt == 0, "T3 started although the check fails on main")
        #expect(baselineRuns(setup.paths).count == 1, "\(baselineRuns(setup.paths))")
    }
}

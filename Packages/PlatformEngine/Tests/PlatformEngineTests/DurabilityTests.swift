import Darwin
import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Work that survives Platform stopping (Engine+Durability): a quit mid-task resumes at the next launch, the agent's
/// progress is saved as it works, a CLI that goes silent is stopped, and what a crashed Platform left running is stopped
/// before anything resumes. Real engine, git and verification, scripted stand-ins for both CLIs.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct DurabilityTests {
    /// The worker appends "worker <n>" to result.txt and touches `<base>/working-<n>`. Runs up to the number in
    /// `<base>/hang-until` then go silent (as a hung CLI, or one Platform is about to stop, would); later runs finish.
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
        echo '{"type":"system","subtype":"init","session_id":"fake"}'
        touch "$base/working-$n"
        if [ "$n" -le "$(cat "$base/hang-until" 2>/dev/null || echo 0)" ]; then
          sleep 60
          exit 1
        fi
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote result.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    struct Setup {
        let repo: TempRepo
        let base: URL
        func file(_ name: String) -> String { (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path) }
    }

    /// A repository with both stand-in CLIs and a one-task plan's configuration. The first `hangUntil` worker runs go
    /// silent; `verification` (`__BASE__` is the folder of the stand-ins) defaults to checking result.txt was written.
    private func setUp(hangUntil: Int, verification: String = "test -s result.txt", escalate: Bool = true,
                       agentTimeout: Int? = nil) async throws -> Setup {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", Self.fakeClaude(base: base)), ("codex", SleepRetryTests.fakeCodex(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        try "\(hangUntil)".write(to: base.appendingPathComponent("hang-until"), atomically: true, encoding: .utf8)
        var config = repo.config(verification: [CommandSpec(id: "written", executable: "/bin/sh",
                                                            arguments: ["-c", verification.replacingOccurrences(of: "__BASE__", with: base.path)])])
        config.executables["claude"] = base.appendingPathComponent("bin/claude").path
        config.executables["codex"] = base.appendingPathComponent("bin/codex").path
        config.orchestrator = ModelSelection(provider: .claude)
        if let agentTimeout { config.agentTimeoutSeconds = agentTimeout }
        var autopilot = Autopilot(retries: 1, escalate: escalate, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: true)
        autopilot.draftFixPlans = false
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)
        return Setup(repo: repo, base: base)
    }

    private func openEngine(_ setup: Setup) async throws -> Engine {
        let engine = Engine(supportDirectory: setup.repo.support)
        await engine.useTestTimings()
        try await engine.openRepository(path: setup.repo.root)
        return engine
    }

    private func approve(_ engine: Engine) async throws {
        let claude = ModelSelection(provider: .claude)
        let task = TaskDefinition(id: "T1", title: "Write the result", description: "Write result.txt.", agent: .claude,
                                  acceptanceCriteria: ["result.txt is written"])
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Result", tasks: [task]), orchestrator: claude, requestText: "Write the result",
                                    assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)
    }

    private func waitFor(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out waiting for \(what)")
    }

    /// Waits for the plan to finish, or for the task to stop and wait for the user (who is told to retry it).
    private func settle(_ engine: Engine) async throws -> AgentTask {
        try await waitFor("the plan to settle") {
            let ledger = await engine.project?.store.ledger
            if ledger?.activePlanID == nil { return true }
            guard await engine.activeRuns.isEmpty, ledger?.tasks.first?.status == .failed else { return false }
            return await engine.chat.contains { $0.text.contains("task page") }
        }
        return try #require(await engine.project?.store.ledger.tasks.first)
    }

    // MARK: - Quitting and relaunching

    @Test func aTaskRunningWhenPlatformQuitsResumesAtTheNextLaunchContinuingItsWorkWithoutUsingATry() async throws {
        let setup = try await setUp(hangUntil: 1)
        defer { setup.repo.cleanUp() }
        let first = try await openEngine(setup)
        try await approve(first)
        try await waitFor("the first run to start working") { setup.exists("working-1") }
        await first.prepareToQuit(grace: .seconds(10))
        #expect(await first.activeRuns.isEmpty)
        // Quitting fails nothing: the ledger still says it runs, for the next launch to pick up.
        let quit = try #require(await first.project?.store.ledger.tasks.first)
        #expect(quit.status == .running && quit.failureReason == nil, "\(quit.status) \(quit.failureReason ?? "")")

        let second = try await openEngine(setup)
        let task = try await settle(second)
        let chat = await second.chat.map(\.text)
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(chat)")
        let attempts = task.attempts ?? []
        #expect(attempts.count == 2 && attempts[0].worker == attempts[1].worker, "\(attempts)")
        #expect(attempts.first?.interruption == .restart && attempts.first?.countsAgainstWorker == false)
        #expect(attempts.last?.repair == true && Engine.uncountedAttempts(task) == 1)
        // The second run continued from what the first had written, and knew why it was cut off.
        #expect(try String(contentsOfFile: setup.repo.root + "/result.txt", encoding: .utf8) == "worker 1\nworker 2\n")
        let prompt = setup.file("worker-prompt-2.txt")
        #expect(prompt.contains("PREVIOUS ATTEMPT (CUT OFF)") && prompt.contains("the app running it was restarted"))
        #expect(chat.contains { $0.contains("Recovered after restart") && $0.contains("continuing its unfinished work") }, "\(chat)")
        #expect(task.verification?.passed == true && task.review?.verdict == .approve)
        #expect(task.checkpoint == nil)
    }

    /// A restart stopped T2 on T1's candidate while T1 waited to answer its review, and the next launch
    /// had nothing running to resume. T2 was already on its way, so that launch still starts it; a task that never ran,
    /// one waiting out a backoff, or one in a plan that is no longer active doesn't make a launch start anything.
    @Test func aTaskARestartStoppedStartsAtALaterLaunchEvenWithNothingRunning() throws {
        var ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        let plan = ApprovedPlan(id: UUID(), plan: TaskPlan(goal: "Voice", tasks: []), approvedAt: Date(), initialCommit: "a",
                                expectedTargetHead: "a", targetBranch: "main", configHash: "h", ledgerRevision: 0, workerModels: [:], status: .active)
        ledger.plans = [plan]
        ledger.activePlanID = plan.id
        let definition = TaskDefinition(id: "T2", title: "Protocol", description: "d", agent: .claude, acceptanceCriteria: ["c"])
        var stopped = AgentTask(definition: definition, planID: plan.id, status: .queued)
        var attempt = TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), outcome: .failed, note: "Interrupted")
        attempt.interruption = .restart
        stopped.attempts = [attempt]
        ledger.tasks = [AgentTask(definition: definition, planID: plan.id, status: .queued)]
        #expect(!Engine.stoppedByRestart(ledger))
        ledger.tasks = [stopped]
        #expect(Engine.stoppedByRestart(ledger))
        var waiting = stopped
        waiting.retryAfter = Date().addingTimeInterval(600)
        ledger.tasks = [waiting]
        #expect(!Engine.stoppedByRestart(ledger))
        #expect(Engine.stoppedByRestart(ledger, now: Date().addingTimeInterval(601)))
        ledger.tasks = [stopped]
        ledger.activePlanID = nil
        #expect(!Engine.stoppedByRestart(ledger))
    }

    @Test func aCandidateBeingCheckedWhenPlatformQuitsIsCheckedAgainWithoutRerunningTheAgent() async throws {
        let marker = "verified-once"
        // The first verification hangs until Platform quits; the next one passes.
        let setup = try await setUp(hangUntil: 0, verification:
            "if [ -f '__BASE__/\(marker)' ]; then test -s result.txt; else touch '__BASE__/\(marker)'; sleep 60; fi")
        defer { setup.repo.cleanUp() }

        let first = try await openEngine(setup)
        try await approve(first)
        try await waitFor("verification to start") { setup.exists(marker) }
        await first.prepareToQuit(grace: .seconds(10))
        let quit = try #require(await first.project?.store.ledger.tasks.first)
        #expect(quit.status == .verifying, "\(quit.status) \(quit.failureReason ?? "")")
        let candidate = try #require(quit.candidateCommit)

        let second = try await openEngine(setup)
        let task = try await settle(second)
        let chat = await second.chat.map(\.text)
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(chat)")
        // The same attempt finished on the same candidate: the agent ran once.
        #expect(setup.file("worker-count").trimmingCharacters(in: .whitespacesAndNewlines) == "1")
        #expect(task.attempts?.count == 1 && task.attempts?.first?.outcome == .passed, "\(task.attempts ?? [])")
        #expect(task.candidateCommit == candidate && task.verification?.commit == candidate && task.resumeChecks == nil)
        #expect(task.review?.verdict == .approve)
        #expect(chat.contains { $0.contains("was being checked: its checks and review run again on the same work") }, "\(chat)")
    }

    @Test func aTaskInterruptedOverAndOverWaitsForYouWithItsWorkKept() async throws {
        let setup = try await setUp(hangUntil: 1)
        defer { setup.repo.cleanUp() }
        let first = try await openEngine(setup)
        try await approve(first)
        try await waitFor("the first run to start working") { setup.exists("working-1") }
        await first.prepareToQuit(grace: .seconds(10))
        // Three restarts in a row already happened before this one.
        let earlier = (1...Engine.interruptionRetries).map { number -> TaskAttempt in
            var attempt = TaskAttempt(number: number, worker: ModelSelection(provider: .claude))
            attempt.interruption = .restart
            attempt.outcome = .failed
            return attempt
        }
        let id = try #require(await first.project?.store.ledger.tasks.first?.id)
        _ = try await first.updateLedger { ledger in
            try ledger.updateTask(id) { task in task.attempts = earlier + (task.attempts ?? []) }
        }

        let second = try await openEngine(setup)
        let task = try await settle(second)
        let chat = await second.chat.map(\.text)
        #expect(task.status == .failed, "\(task.status) \(chat)")
        #expect(Engine.interruptionsInARow(task) == Engine.interruptionRetries + 1)
        #expect(chat.contains { $0.contains("interrupted \(Engine.interruptionRetries + 1) times in a row and waits for you") }, "\(chat)")
        // Nothing ran again, and its unfinished work is pinned for the retry you start.
        #expect(setup.file("worker-count").trimmingCharacters(in: .whitespacesAndNewlines) == "1")
        let kept = try #require(task.repairFrom)
        let shown = try await setup.repo.git.run(["show", "\(kept):result.txt"], in: setup.repo.root)
        #expect(shown.stdout == "worker 1", "\(shown)")
    }

    // MARK: - Heartbeats

    @Test func aCLIThatGoesSilentIsStoppedAndRunAgainByTheSameAIWithoutUsingATry() async throws {
        let setup = try await setUp(hangUntil: 1)
        defer { setup.repo.cleanUp() }
        let engine = try await openEngine(setup)
        await engine.setStallLimit(.seconds(1))
        try await approve(engine)
        let task = try await settle(engine)
        let chat = await engine.chat.map(\.text)
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(chat)")
        let attempts = task.attempts ?? []
        #expect(attempts.count == 2 && attempts[0].worker == attempts[1].worker, "\(attempts)")
        #expect(attempts.first?.interruption == .stall && Engine.uncountedAttempts(task) == 1)
        #expect(try String(contentsOfFile: setup.repo.root + "/result.txt", encoding: .utf8) == "worker 1\nworker 2\n")
        #expect(setup.file("worker-prompt-2.txt").contains("its connection stalled"))
        #expect(chat.contains { $0.contains("was stopped after its AI went silent (this doesn't count as a try)") }, "\(chat)")
    }

    @Test func aRunThatRunsOutOfTimeKeepsItsWorkForTheNextAttemptWhichCountsAsATry() async throws {
        let setup = try await setUp(hangUntil: 1, escalate: false, agentTimeout: 2)
        defer { setup.repo.cleanUp() }
        let engine = try await openEngine(setup)
        try await approve(engine)
        let task = try await settle(engine)
        let chat = await engine.chat.map(\.text)
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(chat)")
        let attempts = task.attempts ?? []
        #expect(attempts.count == 2, "\(attempts)")
        // The time limit is the run's own: it counts, unlike an interruption.
        #expect(attempts.first?.outOfTime == true && attempts.first?.interruption == nil && attempts.first?.countsAgainstWorker == true)
        #expect(Engine.uncountedAttempts(task) == 0)
        // But nothing it did was thrown away: the next attempt finished it.
        #expect(attempts.last?.repair == true)
        #expect(try String(contentsOfFile: setup.repo.root + "/result.txt", encoding: .utf8) == "worker 1\nworker 2\n")
        let prompt = setup.file("worker-prompt-2.txt")
        #expect(prompt.contains("PREVIOUS ATTEMPT (OUT OF TIME)") && prompt.contains("do not start over"))
        #expect(chat.contains { $0.contains("timed out after 2 seconds; its unfinished work is kept") && $0.contains("continuing its unfinished work") },
                "\(chat)")
    }

    @Test func aWorkersProgressIsSavedAsItWorks() async throws {
        let setup = try await setUp(hangUntil: 1)
        defer { setup.repo.cleanUp() }
        let engine = try await openEngine(setup)
        await engine.setProgressInterval(.milliseconds(200))
        try await approve(engine)
        try await waitFor("the first run to start working") { setup.exists("working-1") }
        try await waitFor("progress to be saved") { await engine.project?.store.ledger.tasks.first?.checkpoint != nil }
        let task = try #require(await engine.project?.store.ledger.tasks.first)
        let checkpoint = try #require(task.checkpoint)
        let shown = try await setup.repo.git.run(["show", "\(checkpoint):result.txt"], in: setup.repo.root)
        #expect(shown.stdout == "worker 1", "\(shown)")
        let ref = try await setup.repo.git.run(["rev-parse", Engine.checkpointRef(task.id)], in: setup.repo.root)
        #expect(ref.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == checkpoint)
        // The agent's own worktree is untouched: nothing staged, HEAD where it started.
        let worktree = try #require(task.worktreePath)
        let state = try await setup.repo.git.inspect(worktree)
        #expect(state.head == task.baseCommit)
        let staged = try await setup.repo.git.run(["diff", "--cached", "--name-only"], in: worktree)
        #expect(staged.stdout.isEmpty)
        await engine.prepareToQuit(grace: .seconds(10))
    }

    // MARK: - Pieces

    @Test func savingProgressLeavesTheWorktreeAlone() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let (_, base, _, worktree) = try await repo.candidate()
        // `candidate()` committed a change; start from its parent with fresh edits.
        try await repo.git.check(["reset", "-q", "--hard", base], in: worktree)
        let ref = "refs/platform/checkpoint/test"
        #expect(try await repo.git.saveProgress(worktree: worktree, base: base, ref: ref, repository: repo.root, message: "progress") == nil,
                "nothing changed, nothing saved")

        try repo.write("README.md", "changed\n", in: worktree)
        try repo.write("notes/new.txt", "new\n", in: worktree)
        try repo.write("ignored/build.log", "noise\n", in: worktree)
        try await repo.git.check(["add", "README.md"], in: worktree)   // the agent staged one file itself
        let statusBefore = try await repo.git.check(["status", "--porcelain"], in: worktree)
        let saved = try #require(try await repo.git.saveProgress(worktree: worktree, base: base, ref: ref, repository: repo.root, message: "progress"))

        #expect(try await repo.git.check(["status", "--porcelain"], in: worktree) == statusBefore)
        #expect(try await repo.git.head(worktree) == base)
        #expect(try await repo.git.check(["rev-parse", "\(saved)^"], in: repo.root).trimmingCharacters(in: .whitespacesAndNewlines) == base)
        let files = try await repo.git.check(["show", "--name-only", "--format=", saved], in: repo.root)
        #expect(files.split(separator: "\n").sorted() == ["README.md", "notes/new.txt"])
        // The same work saves to the same commit.
        #expect(try await repo.git.saveProgress(worktree: worktree, base: base, ref: ref, repository: repo.root, message: "progress") == saved)
    }

    @Test func whatAnExitedPlatformLeftRunningIsStopped() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("platform-leases-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func sleeper() throws -> Subprocess {
            try Subprocess.spawn(SpawnRequest(executable: "/bin/sleep", arguments: ["60"], cwd: "/", environment: [:], timeout: .seconds(60)))
        }
        let left = try sleeper()
        let ours = try sleeper()
        let recycled = try sleeper()
        defer { Task { await ours.terminateGroup(); await recycled.terminateGroup() } }
        let leftIdentity = try #require(ProcessLeases.identity(of: left.pid))
        let oursIdentity = try #require(ProcessLeases.identity(of: ours.pid))
        var stale = try #require(ProcessLeases.identity(of: recycled.pid))
        stale.started -= 1_000_000   // the same pid, but not the process that was leased
        let me = try #require(ProcessLeases.identity(of: getpid()))
        var gone = me
        gone.started -= 1_000_000    // a Platform that has exited
        let write = { (name: String, record: ProcessLeases.Record) in
            try JSONEncoder().encode(record).write(to: folder.appendingPathComponent(name))
        }
        try write("exited.json", ProcessLeases.Record(owner: gone, processes: [leftIdentity, stale]))
        try write("running.json", ProcessLeases.Record(owner: me, processes: [oursIdentity]))

        #expect(await ProcessLeases.reap(folder: folder, grace: .seconds(2)) == 1)
        _ = await left.exitStatus()
        #expect(kill(left.pid, 0) != 0, "the exited Platform's leftover is stopped")
        #expect(kill(ours.pid, 0) == 0, "a running Platform's processes are left alone")
        #expect(kill(recycled.pid, 0) == 0, "a pid that names another process now is never signalled")
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("exited.json").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("running.json").path))
    }

    @Test func aRunThatGoesSilentWithAToolRunningIsNotStopped() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("platform-stall-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // One fake CLI for both runs, its behaviour picked by MODE: macOS can take seconds to start a freshly written
        // executable the first time, longer than the 1 second of silence allowed here. The silent run goes first and
        // stalls either way; the run with a tool open then starts the already-checked file at once.
        let result = #"echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"s","result":"done"}'"#
        let script = base.appendingPathComponent("cli")
        try """
        #!/bin/sh
        cat >/dev/null
        if [ "$MODE" = silent ]; then
          echo '{"type":"system","subtype":"init","session_id":"s"}'
          sleep 20
        else
          echo '{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}'
          sleep 3
          echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}'
        fi
        \(result)

        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        func run(_ mode: String) async -> AgentResult {
            await AgentRunner.run(AgentRunRequest(
                adapter: ClaudeAdapter(), executable: script.path, role: .chat, model: nil, prompt: "hi", schema: nil, cwd: base.path,
                environment: ["PATH": "/usr/bin:/bin", "MODE": mode], timeout: .seconds(30),
                runDirectory: base.appendingPathComponent(UUID().uuidString), silenceLimit: .seconds(1)
            )) { _ in }
        }
        let silent = await run("silent")
        #expect(silent.outcome == .stalled, "\(silent.outcome) \(silent.error ?? "")")
        let toolRunning = await run("tool")
        #expect(toolRunning.outcome == .success, "\(toolRunning.outcome) \(toolRunning.error ?? "")")
    }
}

extension Engine {
    /// No waiting between interrupted runs.
    func useTestTimings() { interruptionBackoff = .zero }
    func setStallLimit(_ limit: Duration) { stallLimit = limit }
    func setProgressInterval(_ interval: Duration) { progressInterval = interval }
}

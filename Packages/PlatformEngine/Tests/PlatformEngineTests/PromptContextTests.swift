import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// The project context a prompt carries is shaped to fit the budget (`PromptContext`), so a repository's growing history
/// never stops its tasks. Orbit's T3 never ran: its context had grown to 413,731 characters, over the 400,000 budget,
/// and each of its three attempts failed in seconds, used up a try and was diagnosed for nothing.
struct PromptContextTests {
    /// A ledger the size of Orbit's when T3 stopped: 36 merged tasks over three plans, with long summaries and known
    /// issues, 55 decisions and 47 contracts. The active plan's T1, T2 and T4 merged; T3 (needing T1 and T2) and T5 wait.
    static func longHistory(earlierPlans: Int = 3, tasksPerPlan: Int = 11, decisions: Int = 55, contracts: Int = 47,
                            summary: Int = 2_700) -> Ledger {
        var ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        ledger.goals = (1...12).map { "Goal \($0): " + String(repeating: "keep the app fast and the data on the device ", count: 5) }
        ledger.constraints = ["Never send recordings off the device."]
        ledger.decisions = (1...decisions).map {
            Decision(id: String(format: "D%03d", $0), title: "Decision \($0)", rationale: "DECISION-\($0) " + String(repeating: "r", count: 520))
        }
        ledger.contracts = (1...contracts).map {
            InterfaceContract(id: String(format: "C%03d", $0), name: "Contract \($0)", location: "lib/contract_\($0).dart",
                              specification: "CONTRACT-\($0) " + String(repeating: "s", count: 840) + " END-\($0)")
        }
        func plan(_ goal: String, _ tasks: [TaskDefinition], status: ApprovedPlan.Status) -> ApprovedPlan {
            ApprovedPlan(id: UUID(), plan: TaskPlan(goal: goal, tasks: tasks), approvedAt: Date(), initialCommit: "a",
                         expectedTargetHead: "a", targetBranch: "main", configHash: "h", ledgerRevision: 0, workerModels: [:],
                         status: status)
        }
        func merged(_ definition: TaskDefinition, planID: UUID, tag: String) -> AgentTask {
            var task = AgentTask(definition: definition, planID: planID, status: .merged)
            task.report = TaskReport(summary: "SUMMARY-\(tag) " + String(repeating: "x", count: summary),
                                     knownIssues: ["ISSUE-\(tag) " + String(repeating: "i", count: 1_200)])
            task.changedFiles = (1...10).map { "lib/src/\(tag.lowercased())/file_\($0).dart" }
            return task
        }
        func definition(_ id: String, title: String, dependsOn: [String] = []) -> TaskDefinition {
            TaskDefinition(id: id, title: title, description: "d", agent: .claude, acceptanceCriteria: ["c"], dependsOn: dependsOn)
        }
        for p in 0..<earlierPlans {
            let definitions = (1...tasksPerPlan).map { definition("T\($0)", title: "Title P\(p) T\($0)") }
            let approved = plan("Earlier plan \(p)", definitions, status: .completed)
            ledger.plans.append(approved)
            ledger.tasks += definitions.map { merged($0, planID: approved.id, tag: "P\(p)-\($0.id)") }
        }
        let current = [definition("T1", title: "Core service"), definition("T2", title: "Device link"),
                       definition("T3", title: "Controller wiring", dependsOn: ["T1", "T2"]), definition("T4", title: "Offline mode"),
                       definition("T5", title: "Docs", dependsOn: ["T3", "T4"])]
        let active = plan("Finish the core work", current, status: .active)
        ledger.plans.append(active)
        ledger.activePlanID = active.id
        for definition in current {
            if ["T1", "T2", "T4"].contains(definition.id) {
                ledger.tasks.append(merged(definition, planID: active.id, tag: "NOW-\(definition.id)"))
            } else {
                ledger.tasks.append(AgentTask(definition: definition, planID: active.id))
            }
        }
        return ledger
    }

    static func task(_ ledger: Ledger, _ id: String) throws -> AgentTask {
        try #require(ledger.tasks.first { $0.planID == ledger.activePlanID && $0.definition.id == id })
    }

    @Test func aLongHistoryFitsWithWhatTheTaskBuildsOnInFull() throws {
        let ledger = Self.longHistory()
        #expect(ledger.tasks.filter { $0.status == .merged }.count == 36)
        let t3 = try Self.task(ledger, "T3")
        let context = try PromptContext.render(ledger, for: t3, budget: Prompts.contextBudgetCharacters)

        // Well inside the budget, and far smaller than the complete record.
        #expect(context.count < 150_000, "\(context.count)")
        #expect(context.count < ProjectMarkdown.render(ledger).count)
        // Always whole: goals, constraints, every decision and contract.
        #expect(context.contains("Never send recordings off the device."))
        for n in 1...55 { #expect(context.contains("DECISION-\(n) ")) }
        for n in 1...47 { #expect(context.contains("END-\(n)")) }
        // In full: what T3 builds on, the plan's other merged work and the newest earlier work.
        for tag in ["NOW-T1", "NOW-T2", "NOW-T4", "P2-T11"] {
            #expect(context.contains("SUMMARY-\(tag) "), "\(tag)")
            #expect(context.contains("ISSUE-\(tag) "), "\(tag)")
        }
        #expect(context.contains("lib/src/now-t1/file_10.dart"))
        // Older work is one line each, under its plan, and the AI is told it was shortened.
        #expect(!context.contains("SUMMARY-P0-T1 "))
        #expect(context.contains("- T1: merged — Title P0 T1 (10 files)"))
        #expect(context.contains("### Plan: Earlier plan 0"))
        #expect(context.contains("Some merged work is shortened to fit: 11 tasks are given in full, 25 are one line each."))
        // The plan's own tasks show where they stand, the waiting ones by title only.
        #expect(context.contains("## This Plan") && context.contains("- T3: queued — Controller wiring"))
        // One copy: no second, machine-readable ledger.
        #expect(!context.contains("\"mergedTasks\"") && !context.contains("MACHINE-READABLE"))
    }

    @Test func overTheBudgetTheOldestWorkIsShortenedFirst() throws {
        let ledger = Self.longHistory(earlierPlans: 40, tasksPerPlan: 10, decisions: 3, contracts: 3)
        let t3 = try Self.task(ledger, "T3")
        let budget = 30_000
        let context = try PromptContext.render(ledger, for: t3, budget: budget)

        #expect(context.count <= budget, "\(context.count)")
        // What T3 builds on stays in full to the end; the rest gives way, the oldest first.
        #expect(context.contains("SUMMARY-NOW-T1 ") && context.contains("SUMMARY-NOW-T2 "))
        #expect(!context.contains("SUMMARY-NOW-T4 ") && !context.contains("SUMMARY-P39-T10 "))
        #expect(context.contains("Title P39 T10"))
        #expect(!context.contains("Title P0 T1 "))
        #expect(context.contains("older merged tasks not listed"))
        #expect(context.contains("are only counted"))
        for n in 1...3 { #expect(context.contains("END-\(n)")) }
    }

    @Test func onlyWhatIsAlwaysWholeCanBeOverAndTheErrorSaysWhatToShorten() throws {
        var ledger = Self.longHistory(decisions: 2, contracts: 2)
        ledger.goals = [String(repeating: "g", count: Prompts.contextBudgetCharacters)]
        let error = try #require(throws: PromptError.self) {
            try PromptContext.render(ledger, for: Self.task(ledger, "T3"), budget: Prompts.contextBudgetCharacters)
        }
        #expect(error.message.contains("over the prompt budget of \(Prompts.contextBudgetCharacters)"), "\(error.message)")
        #expect(error.message.contains("Shorten the goals and constraints in Settings › Repository"))
        #expect(!error.message.contains("Trim"))
    }

    @Test func aChatsFilesShareTheBudgetWithTheContext() throws {
        let ledger = Self.longHistory()
        let files = String(repeating: "f", count: 250_000)
        let (context, extra) = try Prompts.projectContext(ledger, chatContext: files)
        #expect(context.count + extra.count <= Prompts.contextBudgetCharacters + 1)
        #expect(context.contains("END-47") && context.contains("SUMMARY-NOW-T4 "))

        // Files that leave no room for the decisions and contracts are what to remove.
        let error = try #require(throws: PromptError.self) {
            try Prompts.projectContext(ledger, chatContext: String(repeating: "f", count: 350_000))
        }
        #expect(error.message.contains("Remove some context files"), "\(error.message)")
    }

    /// Orbit's T3 as it was left: three attempts that each stopped on the old budget error before any AI ran.
    static func stoppedOnTheOldBudget() -> AgentTask {
        var task = AgentTask(definition: TaskDefinition(id: "T3", title: "Controller wiring", description: "d", agent: .claude,
                                                        acceptanceCriteria: ["c"]), planID: UUID(), status: .failed)
        let workers = [ModelSelection(provider: .claude, model: "opus"), ModelSelection(provider: .codex, model: "gpt-6.2-sol"),
                       ModelSelection(provider: .codex, model: "gpt-6.2-sol")]
        task.attempts = workers.enumerated().map { index, worker in
            TaskAttempt(number: index + 1, worker: worker, finishedAt: Date(), outcome: .failed,
                        note: "The project context (413731 characters) is over the prompt budget of 400000. Trim goals, decisions or contracts in the ledger.")
        }
        task.attempt = 3
        task.failureReason = task.attempts?.last?.note
        return task
    }

    @Test func attemptsWhosePromptCouldntBeBuiltUseNoTryAndSayNothingAboutTheAI() async throws {
        let task = Self.stoppedOnTheOldBudget()
        #expect(task.attempts?.allSatisfy { $0.promptNotBuilt && !$0.countsAgainstWorker } == true)
        #expect(Engine.uncountedAttempts(task) == 3)
        #expect(Engine.failureToDiagnose(task) == nil)
        #expect(Engine.lastRun(task) == nil)
        #expect(TrackRecords.compute([task]).isEmpty)
        #expect(await Engine(supportDirectory: FileManager.default.temporaryDirectory).retryContext(for: task) == nil)

        // Flagged as it happens from now on, whatever the note says.
        var flagged = TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), outcome: .failed, note: "anything")
        flagged.promptFailed = true
        #expect(flagged.promptNotBuilt && !flagged.countsAgainstWorker)
        // Another failure isn't mistaken for one.
        let failed = TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), outcome: .failed, note: "Verification failed: test")
        #expect(!failed.promptNotBuilt && failed.countsAgainstWorker)
    }
}

/// Through the real engine: a task whose prompt can't be built stops before anything starts, uses no try and isn't
/// diagnosed; once the context fits again, a retry runs it as its first attempt.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PromptBudgetEngineTests {
    static let fakeClaude = #"""
    #!/bin/sh
    case "$1" in
      --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
      auth) echo '{"loggedIn": true}'; exit 0 ;;
    esac
    prompt=$(cat)
    case "$prompt" in
      *"You are an implementation agent"*) echo "written" > a.txt ;;
    esac
    echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote a.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
    """#

    @Test func aTaskWhosePromptCantBeBuiltStopsWithoutUsingATry() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let fake = repo.support.deletingLastPathComponent().appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fakeClaude.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/sh", arguments: ["-c", "test -f a.txt"])])
        config.executables["claude"] = fake.path
        config.orchestrator = ModelSelection(provider: .claude)
        var autopilot = Autopilot(retries: 2, escalate: true, crossReview: false, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)
        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)

        // Goals no prompt can carry.
        try await engine.updateLedger { $0.goals = [String(repeating: "g", count: Prompts.contextBudgetCharacters + 1)] }
        let claude = ModelSelection(provider: .claude)
        let definition = TaskDefinition(id: "T1", title: "Write a.txt", description: "Create it.", agent: .claude,
                                        acceptanceCriteria: ["a.txt exists"], dependsOn: [])
        let proposed = ProposedPlan(plan: TaskPlan(goal: "One file", tasks: [definition]), orchestrator: claude,
                                    requestText: "Write a.txt", assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let stopped = try await wait(engine, "T1 to stop") { $0.tasks.first?.status == .failed }
        let t1 = try #require(stopped.tasks.first)
        #expect(t1.attempt == 0 && (t1.attempts ?? []).isEmpty, "\(t1.attempts ?? [])")
        #expect(t1.worker == nil || t1.worker?.provider == .claude)
        #expect(t1.failureReason?.contains("Shorten the goals and constraints in Settings › Repository") == true, "\(t1.failureReason ?? "")")
        try await Task.sleep(for: .seconds(1))   // no retry, no diagnosis meanwhile
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("T1 couldn't start:") && $0.contains("No AI ran and no try was used.") }, "\(chat)")
        #expect(!chat.contains { $0.contains("Retrying automatically") || $0.contains("needs you.**") })
        #expect(await engine.project?.store.ledger.tasks.first?.status == .failed)

        // Shortened, and retried: it runs as its first attempt and merges.
        try await engine.updateLedger { $0.goals = ["Keep it small."] }
        try await engine.retryTask(t1.id)
        let done = try await wait(engine, "T1 to merge") { $0.tasks.first?.status == .merged }
        let merged = try #require(done.tasks.first)
        #expect(merged.attempt == 1 && merged.attempts?.map(\.outcome) == [.passed], "\(merged.attempts ?? [])")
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
}

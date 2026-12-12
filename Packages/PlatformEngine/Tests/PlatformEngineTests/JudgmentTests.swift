import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// The checks around the work: plans read by a second AI, routing that follows the record, finished work
/// compared with the request, and attempts that changed nothing sent back instead of stopping the plan.
@Suite(.timeLimit(.minutes(1)))
struct JudgmentTests {
    private let sonnet = ModelSelection(provider: .claude, model: "sonnet", effort: "medium")
    private let sol = ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "medium")

    private func task(_ kind: WorkKind, _ attempts: [(Int, ModelSelection, TaskAttempt.Outcome)]) -> AgentTask {
        var task = AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude,
                                                        acceptanceCriteria: ["a"], kind: kind), planID: UUID())
        task.attempts = attempts.map { TaskAttempt(number: $0.0, worker: $0.1, outcome: $0.2) }
        return task
    }

    private func choose(_ tasks: [AgentTask], fallbackUsable: Bool = true) -> LearnedRouting.Choice {
        LearnedRouting.choose(route: WorkRoute(kind: .tests, worker: sonnet, fallback: sol), kind: .tests, tasks: tasks,
                              isUsable: { $0 == .claude || fallbackUsable }, describe: { $0.provider.displayName })
    }

    // MARK: Learned routing

    @Test func theRouteStandsUntilThereIsEnoughEvidence() {
        let failedTwice = [task(.tests, [(1, sonnet, .failed), (2, sol, .passed)]),
                           task(.tests, [(1, sonnet, .failed), (2, sol, .passed)])]
        #expect(choose(failedTwice) == LearnedRouting.Choice(selection: sonnet))
        // Other kinds of work don't count against this one.
        let otherKind = (0..<4).map { _ in task(.docs, [(1, sonnet, .failed), (2, sol, .passed)]) }
        #expect(choose(failedTwice + otherKind).reason == nil)
    }

    @Test func aRouteThatKeepsFailingHandsTheWorkToTheAIThatPasses() {
        let history = [task(.tests, [(1, sonnet, .failed), (2, sol, .passed)]),
                       task(.tests, [(1, sonnet, .changesRequested), (2, sol, .passed)]),
                       task(.tests, [(1, sonnet, .failed), (2, sol, .passed)]),
                       task(.tests, [(1, sonnet, .passed)])]
        let choice = choose(history)
        #expect(choice.selection == sol)
        #expect(choice.reason?.contains("passed 1 of its last 4 tests tasks") == true)
        #expect(choice.reason?.contains("3 of 3") == true)
        // Not when the fallback can't run now.
        #expect(choose(history, fallbackUsable: false).selection == sonnet)
    }

    @Test func workThatKeepsNeedingAHarderRetryStartsThere() {
        let high = ModelSelection(provider: .claude, model: "sonnet", effort: "high")
        let history = [task(.tests, [(1, sonnet, .failed), (2, high, .passed)]),
                       task(.tests, [(1, sonnet, .failed), (2, high, .passed)]),
                       task(.tests, [(1, sonnet, .passed)])]
        let choice = choose(history)
        #expect(choice.selection == high)
        #expect(choice.reason?.hasPrefix("Starts at high effort") == true)
    }

    @Test func onlyRecentTasksCount() {
        let old = (0..<6).map { _ in task(.tests, [(1, sonnet, .failed), (2, sol, .passed)]) }
        let recent = (0..<LearnedRouting.window).map { _ in task(.tests, [(1, sonnet, .passed)]) }
        #expect(choose(old + recent).selection == sonnet)
        #expect(choose(recent + old).selection == sol)
    }

    @Test func theEngineRoutesFromTheLedgerAndExplainsWhy() async throws {
        let claude = AgentHealth(provider: .claude, displayName: "Claude Code", executablePath: "/bin/claude", hasAdapter: true, available: true,
                                 models: ["opus", "sonnet"].map { ModelOption(id: $0, name: $0.capitalized) }, efforts: ["low", "medium", "high", "xhigh"])
        let codex = AgentHealth(provider: .codex, displayName: "Codex", executablePath: "/bin/codex", hasAdapter: true, available: true,
                                models: [ModelOption(id: "gpt-6.2-sol", name: "GPT-6.2-Sol")], efforts: ["low", "medium", "high", "xhigh"])
        let engine = Engine(supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("judge-\(UUID().uuidString)"))
        await engine.setAgentsForTesting([claude, codex])
        var config = ProjectConfig(repositoryPath: "/r", targetBranch: "main", executables: [:], childPATH: "/usr/bin",
                                   orchestrator: ModelSelection(provider: .codex))
        config.routing = WorkRouting.recommended(agents: [claude, codex])
        let route = try #require(config.routing?.route(for: .tests))
        let history = (0..<3).map { _ in task(.tests, [(1, route.worker, .failed), (2, route.fallback!, .passed)]) }
        let plan = TaskPlan(goal: "g", tasks: [
            TaskDefinition(id: "T1", title: "Tests", description: "d", agent: .claude, acceptanceCriteria: ["a"], kind: .tests),
            TaskDefinition(id: "T2", title: "Docs", description: "d", agent: .claude, acceptanceCriteria: ["a"], kind: .docs),
        ])
        let routing = await engine.routePlan(plan, config: config, history: history)
        #expect(routing.routed["T1"]?.provider == .codex)
        #expect(routing.notes["T1"]?.contains("Claude Code · Sonnet passed 0 of its last 3") == true)
        #expect(routing.routed["T2"]?.provider == .claude && routing.notes["T2"] == nil)
        // Learning off: the route as configured.
        config.autopilot = Autopilot(learnRouting: false)
        #expect(await engine.routePlan(plan, config: config, history: history).routed["T1"]?.provider == .claude)
        // The plan's checker is another AI than its author, preferring the chat's own.
        #expect(await engine.checker(avoiding: .codex, preferring: [ModelSelection(provider: .claude, model: "opus")])
            == ModelSelection(provider: .claude, model: "opus", effort: "high"))
        #expect(await engine.checker(avoiding: .claude, preferring: [])?.provider == .codex)
    }

    // MARK: Prompts

    @Test func thePlanCheckLooksForWhatMakesPlansFail() {
        let plan = TaskPlan(goal: "Ship it", tasks: [
            TaskDefinition(id: "T1", title: "Decide the format", description: "d", agent: .codex, acceptanceCriteria: ["a"], kind: .architecture),
        ])
        let prompt = Prompts.planCheck(request: "add a summary line", plan: plan, planner: "Codex", conversation: [],
                                       routing: "- T1 (architecture) → Codex · Astra")
        #expect(prompt.contains("USER REQUEST:\nadd a summary line"))
        #expect(prompt.contains("would leave nothing in the repository"))
        #expect(prompt.contains("part of the user's request that no task covers"))
        #expect(prompt.contains("Decide the format") && prompt.contains("T1 (architecture) → Codex · Astra"))
        let revision = Prompts.planRevision(draft: plan, issues: ["T1: write the decision to docs/format.md"], reviewer: "Claude Code · Opus")
        #expect(revision.contains("YOUR FIRST DRAFT") && revision.contains("- T1: write the decision to docs/format.md"))
    }

    @Test func theResultCheckComparesTheWholeChangeWithTheRequest() {
        let plan = TaskPlan(goal: "g", tasks: [TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude, acceptanceCriteria: ["a"])])
        let prompt = Prompts.resultCheck(request: "Add AGENTS.md with the CLI flag rules", plan: plan, targetBranch: "main",
                                         diffStat: " AGENTS.md | 84 +", diff: String(repeating: "x", count: 200_000))
        #expect(prompt.contains("merged into main"))
        #expect(prompt.contains("USER REQUEST:\nAdd AGENTS.md with the CLI flag rules"))
        #expect(prompt.contains("diff truncated") && prompt.count < 170_000)
        let followUp = Prompts.followUpRequest(original: "Add AGENTS.md", gaps: ["AGENTS.md: the CLI flag rules are missing"])
        #expect(followUp.contains("- AGENTS.md: the CLI flag rules are missing") && followUp.hasSuffix("Add AGENTS.md"))
    }

    @Test func aDiagnosisNamesTheFailureAndAsksForOneNextStep() {
        let task = AgentTask(definition: TaskDefinition(id: "T3", title: "Persist usage", description: "d", agent: .claude,
                                                        acceptanceCriteria: ["a"]), planID: UUID())
        let prompt = Prompts.diagnosis(task: task, attempts: ["attempt 1 by Claude Code · Opus: failed (app-build exited 65)"],
                                       failure: "Verification command \"app-build\" failed", worktree: "/tmp/wt")
        #expect(prompt.contains("Task T3 failed and is out of automatic retries"))
        #expect(prompt.contains("- attempt 1 by Claude Code · Opus: failed (app-build exited 65)"))
        #expect(prompt.contains("worktree at /tmp/wt") && prompt.contains("must not modify anything"))
        #expect(prompt.contains("**What happened**") && prompt.contains("**Next step**"))
    }

    // MARK: Messages

    @Test func theProposalSaysWhatTheCheckChangedAndWhatRoutingLearned() {
        let plan = TaskPlan(goal: "Ship it", tasks: [TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude, acceptanceCriteria: ["a"])])
        let opus = ModelSelection(provider: .claude, model: "opus")
        let name: (ModelSelection) -> String = { $0.provider.displayName }
        let clean = Engine.proposalText(plan: plan, check: PlanCheck(reviewer: opus, passed: true, summary: "Sound.", issues: []),
                                        notes: [:], describe: name)
        #expect(clean == "Proposed a plan with 1 task: Ship it\n\nChecked by Claude Code: no problems found.")
        let fixed = Engine.proposalText(plan: plan, check: PlanCheck(reviewer: opus, passed: false, summary: "s",
                                                                    issues: ["T2 changes nothing", "missing: tests"], revised: true),
                                        notes: ["T1": "Sonnet kept failing tests here."], describe: name)
        #expect(fixed.contains("found 2 problems. This version fixes them:\n- T2 changes nothing\n- missing: tests"))
        #expect(fixed.hasSuffix("Routed by this repository's record:\n- T1: Sonnet kept failing tests here."))
        let open = Engine.proposalText(plan: plan, check: PlanCheck(reviewer: opus, passed: false, summary: "s", issues: ["x"], revised: false),
                                       notes: [:], describe: name)
        #expect(open.contains("raised this point and the revision didn't come through"))
        #expect(Engine.proposalText(plan: plan, check: nil, notes: [:], describe: name) == "Proposed a plan with 1 task: Ship it")
    }

    @Test func theResultMessageListsTheGaps() {
        let codex = ModelSelection(provider: .codex)
        let name: (ModelSelection) -> String = { $0.provider.displayName }
        #expect(Engine.resultText(PlanCheck(reviewer: codex, passed: true, summary: "All there.", issues: []), describe: name)
            == "Checked against your request by Codex: everything you asked for is in. All there.")
        let gaps = Engine.resultText(PlanCheck(reviewer: codex, passed: false, summary: "s", issues: ["AGENTS.md lacks the CLI flag rules"]),
                                     describe: name)
        #expect(gaps == "Codex checked the merged work against your request and found 1 gap:\n- AGENTS.md lacks the CLI flag rules")
    }

    // MARK: Attempts that left nothing to merge

    @Test func anAttemptThatChangedNothingIsRetriedWithThatFeedback() {
        let none = Engine.candidateFeedback(GitError("The agent finished without changing any files."))
        #expect(none?.contains("Every task must leave its result in the repository") == true)
        let whitespace = Engine.candidateFeedback(GitError("git diff --check found problems:\nA.swift:3: trailing whitespace."))
        #expect(whitespace?.contains("trailing whitespace") == true)
        // Anything else is the host's problem, not the agent's: no retry.
        #expect(Engine.candidateFeedback(GitError("fatal: index.lock exists")) == nil)
    }

    // MARK: Old data

    /// Which failed attempt a retry has read first: the latest one that says something about the work, once.
    @Test func aRetryReadsTheLastFailureThatSaysSomethingAboutTheWork() {
        let claude = ModelSelection(provider: .claude)
        func attempt(_ number: Int, _ outcome: TaskAttempt.Outcome, _ change: (inout TaskAttempt) -> Void = { _ in }) -> TaskAttempt {
            var made = TaskAttempt(number: number, worker: claude, outcome: outcome)
            change(&made)
            return made
        }
        var task = AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude, acceptanceCriteria: ["c"]),
                             planID: UUID())
        #expect(Engine.failureToDiagnose(task) == nil)                                  // a first attempt
        task.attempts = [attempt(1, .failed)]
        #expect(Engine.failureToDiagnose(task)?.number == 1)
        // A refused run or an interruption after it is passed over: the failure before it is still the one to read.
        task.attempts = [attempt(1, .failed), attempt(2, .failed) { $0.quotaLimited = true },
                         attempt(3, .failed) { $0.interruption = .setup }]
        #expect(Engine.failureToDiagnose(task)?.number == 1)
        // Read once.
        task.diagnosis = RetryDiagnosis(attempt: 1, by: ModelSelection(provider: .codex), cause: .work, summary: "s", rootCause: "r",
                                        fix: [], evidence: "")
        #expect(Engine.failureToDiagnose(task) == nil)
        task.attempts?.append(attempt(4, .failed))
        #expect(Engine.failureToDiagnose(task)?.number == 4)
        // Not after a review round (the review says what to change), a failure the base has too, a run out of time
        // (the next one continues it), or a cancelled run.
        task.attempts = [attempt(1, .changesRequested)]
        #expect(Engine.failureToDiagnose(task) == nil)
        task.attempts = [attempt(1, .failed) { $0.baselineFailed = true }]
        #expect(Engine.failureToDiagnose(task) == nil)
        task.attempts = [attempt(1, .failed) { $0.outOfTime = true }]
        #expect(Engine.failureToDiagnose(task) == nil)
        task.attempts = [attempt(1, .cancelled)]
        #expect(Engine.failureToDiagnose(task) == nil)
    }

    @Test func theRetryIsToldTheDiagnosisAndToConfirmItFirst() {
        let diagnosis = RetryDiagnosis(attempt: 1, by: ModelSelection(provider: .codex), cause: .work,
                                       summary: "The parser drops the last line.", rootCause: "parse.py:40 slices [:-1].",
                                       fix: ["Keep the last line", "Add a test with no trailing newline"], evidence: "test_parse.py:12")
        let block = Prompts.diagnosisBlock(diagnosis, by: "Codex")
        #expect(block.hasPrefix("DIAGNOSIS BEFORE THIS ATTEMPT:") && block.contains("Cause: the change."))
        #expect(block.contains("Root cause: parse.py:40 slices [:-1].") && block.contains("- Add a test with no trailing newline"))
        #expect(block.contains("Evidence: test_parse.py:12") && block.contains("confirm the root cause"))
        #expect(block.contains("Never delete, skip or weaken a test"))
        let task = AgentTask(definition: TaskDefinition(id: "T3", title: "t", description: "d", agent: .claude, acceptanceCriteria: ["c"]),
                             planID: UUID())
        let prompt = Prompts.retryDiagnosis(task: task, attempts: ["attempt 1 by Claude Code: failed"], failure: "pytest exited 1",
                                            retriedBy: "Claude Code", diffStat: " a.py | 2 +-", diff: String(repeating: "+x\n", count: 20_000))
        #expect(prompt.contains("find the root cause") && prompt.contains("must not modify anything"))
        #expect(prompt.contains("pytest exited 1") && prompt.contains("a.py | 2 +-") && prompt.contains("[diff cut off at 40,000 characters]"))
        #expect(prompt.contains("Never suggest deleting, skipping or weakening a test"))
    }

    @Test func newSwitchesDefaultOnAndOldConfigsAndPlansStillLoad() throws {
        let autopilot = Autopilot()
        #expect(autopilot.plansChecked && autopilot.resultsChecked && autopilot.routingLearns)
        // Unset switches are not written, so an existing config's hash (and its approved plans) are unchanged.
        let encoded = String(decoding: try JSONEncoder().encode(autopilot), as: UTF8.self)
        #expect(!encoded.contains("checkPlans") && !encoded.contains("learnRouting"))
        let old = try JSONDecoder().decode(Autopilot.self, from: Data(#"{"retries":2,"escalate":true,"crossReview":true,"learn":true}"#.utf8))
        #expect(old.plansChecked && old.routingLearns)

        let approved = ApprovedPlan(id: UUID(), plan: TaskPlan(goal: "g", tasks: []), approvedAt: Date(), initialCommit: "a",
                                    expectedTargetHead: "a", targetBranch: "main", configHash: "h", ledgerRevision: 1,
                                    workerModels: [:], status: .active)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(approved)) as! [String: Any]
        json.removeValue(forKey: "requestText")
        let reloaded = try JSONDecoder().decode(ApprovedPlan.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(reloaded.requestText == nil && reloaded.resultCheck == nil)
    }
}

@Suite struct ScoreboardTests {
    @Test func eachKindListsItsAIsBestFirst() {
        let sonnet = ModelSelection(provider: .claude, model: "sonnet", effort: "low")
        let sol = ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "high")
        func task(_ kind: WorkKind?, _ attempts: [TaskAttempt]) -> AgentTask {
            var task = AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude,
                                                            acceptanceCriteria: ["a"], kind: kind), planID: UUID())
            task.attempts = attempts
            return task
        }
        let rows = TrackRecords.byKind([
            task(.tests, [TaskAttempt(number: 1, worker: sonnet, outcome: .failed), TaskAttempt(number: 2, worker: sol, outcome: .passed)]),
            task(.tests, [TaskAttempt(number: 1, worker: sonnet, outcome: .passed)]),
            task(.docs, [TaskAttempt(number: 1, worker: sonnet, outcome: .running)]),
            task(nil, [TaskAttempt(number: 1, worker: sol, outcome: .passed)]),
        ])
        #expect(rows.map(\.kind) == [.tests])   // running attempts and unlabeled tasks don't count
        #expect(rows[0].entries.map(\.selection.provider) == [.codex, .claude])
        #expect(rows[0].entries[1].record.attempts == 2 && rows[0].entries[1].record.passed == 1)
        // Effort is not part of the entry: one line per model.
        #expect(rows[0].entries[0].selection == ModelSelection(provider: .codex, model: "gpt-6.2-sol"))
    }
}

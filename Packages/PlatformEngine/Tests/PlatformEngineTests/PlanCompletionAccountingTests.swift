import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Pins the plan completion summary (elapsed time and per-AI task tokens) and the recovery of usage
/// from ledgers written before per-run usage records existed.
@Suite(.timeLimit(.minutes(1)))
struct PlanCompletionAccountingTests {
    private let planID = UUID()
    private let approvedAt = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Fixtures

    private func plan(approvedAt: Date?) -> ApprovedPlan {
        ApprovedPlan(id: planID, plan: TaskPlan(goal: "Goal", tasks: []), approvedAt: approvedAt, initialCommit: "base",
                     expectedTargetHead: "base", targetBranch: "main", configHash: "hash", ledgerRevision: 1,
                     workerModels: [:], status: .active)
    }

    private func makeTask(_ id: String, agent: AgentProvider = .claude, status: TaskStatus = .merged,
                          mergedAfter seconds: TimeInterval? = nil, planID: UUID? = nil) -> AgentTask {
        let definition = TaskDefinition(id: id, title: "Task \(id)", description: "d", agent: agent, acceptanceCriteria: ["a"])
        var task = AgentTask(definition: definition, planID: planID ?? self.planID, status: status)
        task.mergedAt = seconds.map { approvedAt.addingTimeInterval($0) }
        return task
    }

    private func claudeUsage(input: Int?, cacheRead: Int?, cacheCreation: Int?, output: Int?,
                             partial: Bool? = nil) -> AgentUsage {
        AgentUsage(inputTokens: input, outputTokens: output, cachedInputTokens: cacheRead,
                   cacheCreationInputTokens: cacheCreation, rawJSON: "{}", isPartial: partial)
    }

    private func codexUsage(input: Int?, cached: Int? = nil, output: Int?, reasoning: Int? = nil,
                            partial: Bool? = nil) -> AgentUsage {
        AgentUsage(inputTokens: input, outputTokens: output, cachedInputTokens: cached,
                   reasoningOutputTokens: reasoning, rawJSON: "{}", isPartial: partial)
    }

    /// The Claude worker fixture: 8 + 20,702 + 8,068 + 1,329 = 30,107.
    private var claudeFixture: AgentUsage { claudeUsage(input: 8, cacheRead: 20_702, cacheCreation: 8_068, output: 1_329) }
    /// The Codex worker fixture: 142,944 (cached input included) + 1,017 = 143,961.
    private var codexFixture: AgentUsage { codexUsage(input: 142_944, cached: 141_000, output: 1_017, reasoning: 640) }

    private func result(_ runID: UUID, _ usage: AgentUsage?) -> AgentResult {
        AgentResult(runID: runID, exitCode: 0, signal: nil, outcome: .success, usage: usage,
                    startedAt: approvedAt, finishedAt: approvedAt)
    }

    private func run(_ id: UUID, attempt: Int? = 1, _ role: AgentRole, _ provider: AgentProvider,
                     _ usage: AgentUsage?) -> TaskRunUsage {
        TaskRunUsage(runID: id, attempt: attempt, role: role, provider: provider, usage: usage)
    }

    private func run(_ role: AgentRole, _ provider: AgentProvider, _ usage: AgentUsage?) -> TaskRunUsage {
        run(UUID(), role, provider, usage)
    }

    private func task(_ id: String, mergedAfter seconds: TimeInterval? = 60, runs: [TaskRunUsage],
                      gaps: Bool = false) -> AgentTask {
        var task = makeTask(id, mergedAfter: seconds)
        task.usageHistory = TaskUsageHistory(runs: runs, hasLegacyGaps: gaps)
        return task
    }

    private func tokenLine(_ tasks: [AgentTask]) -> String {
        let text = PlanCompletionSummary.text(plan: plan(approvedAt: approvedAt), tasks: tasks)
        return String(text.split(separator: "\n", omittingEmptySubsequences: true).last ?? "")
    }

    private func headline(_ tasks: [AgentTask], approvedAt: Date?) -> String {
        let text = PlanCompletionSummary.text(plan: plan(approvedAt: approvedAt), tasks: tasks)
        return String(text.split(separator: "\n", omittingEmptySubsequences: true).first ?? "")
    }

    // Run folders for legacy recovery.

    private struct RequestFixture: Encodable {
        var runID: UUID
        var provider: String
        var role: String
    }

    private func withPaths(_ body: (ProjectPaths) throws -> Void) throws {
        let support = FileManager.default.temporaryDirectory
            .appendingPathComponent("platform-accounting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        try body(ProjectPaths(supportDirectory: support, projectID: "accounting"))
    }

    private func saveRequest(_ id: UUID, _ role: AgentRole, _ provider: AgentProvider, paths: ProjectPaths) throws {
        try AtomicJSON.write(RequestFixture(runID: id, provider: provider.rawValue, role: role.rawValue),
                             to: paths.runDirectory(id).appendingPathComponent("request.json"))
    }

    private func saveResult(_ id: UUID, _ usage: AgentUsage?, paths: ProjectPaths) throws {
        try AtomicJSON.write(result(id, usage), to: paths.runDirectory(id).appendingPathComponent("result.json"))
    }

    /// A pre-usage-history task that Claude Code failed review on and Codex then finished.
    private func legacyEscalatedTask(runIDs: [UUID], latestWorker: UUID, latestUsage: AgentUsage?) -> AgentTask {
        var task = makeTask("T1", agent: .claude, mergedAfter: 3_600)
        task.usageHistory = nil
        task.attempt = 2
        task.attempts = [
            TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), startedAt: approvedAt, outcome: .changesRequested),
            TaskAttempt(number: 2, worker: ModelSelection(provider: .codex), startedAt: approvedAt, outcome: .passed),
        ]
        task.worker = ModelSelection(provider: .codex)
        task.review = TaskReview(reviewer: ModelSelection(provider: .claude), verdict: .approve, summary: "Looks good.",
                                 issues: [], reviewedAt: approvedAt)
        task.runIDs = runIDs
        task.runID = latestWorker
        task.agentResult = result(latestWorker, latestUsage)
        return task
    }

    // MARK: - Pinned summaries

    @Test func singleTaskSummaryIsPinned() {
        let only = task("T1", mergedAfter: 724, runs: [run(.worker, .claude, claudeFixture)])
        let text = PlanCompletionSummary.text(plan: plan(approvedAt: approvedAt), tasks: [only])
        #expect(text == "1 task merged into main in 12m 4s.\n\nTask tokens · Claude Code 30.1K (28.8K input, 1.3K output)")
    }

    @Test func multiTaskSummaryIsPinnedAndUsesTheLatestMergeOfThisPlan() {
        let first = task("T1", mergedAfter: 300, runs: [run(.worker, .claude, claudeFixture)])
        let second = task("T2", mergedAfter: 724, runs: [run(.worker, .codex, codexFixture)])
        // Another plan's task merged later and used tokens; neither may leak into this summary.
        var foreign = makeTask("T9", mergedAfter: 9_999, planID: UUID())
        foreign.usageHistory = TaskUsageHistory(runs: [run(.worker, .codex, codexUsage(input: 5_000_000, output: 5_000_000))])
        // A task of this plan that has not merged is not part of the merged count or the totals.
        var pending = makeTask("T3", status: .readyToMerge, mergedAfter: nil)
        pending.usageHistory = TaskUsageHistory(runs: [run(.worker, .claude, claudeFixture)])

        let text = PlanCompletionSummary.text(plan: plan(approvedAt: approvedAt), tasks: [foreign, first, pending, second])
        #expect(text == "All 2 tasks merged into main in 12m 4s.\n\n"
            + "Task tokens · Claude Code 30.1K (28.8K input, 1.3K output) · Codex 144K (142.9K input, 1K output)")
    }

    // MARK: - Elapsed time

    @Test func elapsedTimeIsTruncatedAndFormattedByMagnitude() {
        func line(_ seconds: TimeInterval) -> String { headline([makeTask("T1", mergedAfter: seconds)], approvedAt: approvedAt) }
        #expect(line(0) == "1 task merged into main in 0s.")
        #expect(line(59.9) == "1 task merged into main in 59s.")
        #expect(line(60) == "1 task merged into main in 1m 0s.")
        #expect(line(3_599) == "1 task merged into main in 59m 59s.")
        #expect(line(3_600) == "1 task merged into main in 1h 0m.")
        #expect(line(11_159) == "1 task merged into main in 3h 5m.")
    }

    @Test func missingOrInvalidTimingIsUnavailableButTokensStillReport() {
        let unavailable = "1 task merged into main. Elapsed time unavailable."
        let measured = task("T1", mergedAfter: 120, runs: [run(.worker, .codex, codexUsage(input: 10, output: 5))])

        let noApproval = PlanCompletionSummary.text(plan: plan(approvedAt: nil), tasks: [measured])
        #expect(noApproval == unavailable + "\n\nTask tokens · Codex 15 (10 input, 5 output)")

        #expect(headline([makeTask("T1", mergedAfter: -1)], approvedAt: approvedAt) == unavailable)
        #expect(headline([makeTask("T1", mergedAfter: nil)], approvedAt: approvedAt) == unavailable)
        // One merge date missing makes the end of the plan unknown even when another task has one.
        #expect(headline([makeTask("T1", mergedAfter: 60), makeTask("T2", mergedAfter: nil)], approvedAt: approvedAt)
            == "All 2 tasks merged into main. Elapsed time unavailable.")
    }

    // MARK: - Attribution and cache accounting

    @Test func escalatedRunsKeepTheirProviderAndReviewersAreCounted() {
        var escalated = makeTask("T1", agent: .claude, mergedAfter: 3_600)
        let w1 = UUID(), r1 = UUID(), w2 = UUID(), r2 = UUID()
        escalated.attempt = 1
        escalated.registerRun(w1, role: .worker, provider: .claude)
        escalated.recordRunUsage(result(w1, claudeUsage(input: 100, cacheRead: 0, cacheCreation: 0, output: 50)))
        escalated.registerRun(r1, role: .reviewer, provider: .codex)
        escalated.recordRunUsage(result(r1, codexUsage(input: 1_000, output: 200)))
        // Escalation hands attempt 2 to Codex, and Claude Code reviews it.
        escalated.attempt = 2
        escalated.registerRun(w2, role: .worker, provider: .codex)
        escalated.recordRunUsage(result(w2, codexUsage(input: 2_000, output: 300)))
        escalated.registerRun(r2, role: .reviewer, provider: .claude)
        escalated.recordRunUsage(result(r2, claudeUsage(input: 10, cacheRead: 20, cacheCreation: 30, output: 40)))

        #expect(escalated.usageHistory?.runs.map(\.runID) == [w1, r1, w2, r2])
        #expect(escalated.usageHistory?.runs.map(\.attempt) == [1, 1, 2, 2])
        #expect(escalated.usageHistory?.runs.map(\.provider) == [.claude, .codex, .codex, .claude])
        #expect(escalated.usageHistory?.runs.map(\.role) == [.worker, .reviewer, .worker, .reviewer])

        let text = PlanCompletionSummary.text(plan: plan(approvedAt: approvedAt), tasks: [escalated])
        #expect(text == "1 task merged into main in 1h 0m.\n\n"
            + "Task tokens · Claude Code 250 (160 input, 90 output) · Codex 3.5K (3K input, 500 output)")
    }

    @Test func runRecordsAreRegisteredOnceAndUpdatedByRunID() {
        var task = makeTask("T1")
        task.attempt = 3
        let id = UUID()
        task.registerRun(id, role: .worker, provider: .codex)
        task.registerRun(id, role: .worker, provider: .codex)
        #expect(task.usageHistory?.runs == [TaskRunUsage(runID: id, attempt: 3, role: .worker, provider: .codex)])

        // A result without counters leaves the run unavailable; another run's result never lands here.
        task.recordRunUsage(result(id, nil))
        task.recordRunUsage(result(UUID(), codexUsage(input: 1, output: 1)))
        #expect(task.usageHistory?.runs.first?.usage == nil)
        #expect(task.usageHistory?.runs.count == 1)

        let usage = codexUsage(input: 7, output: 3)
        task.recordRunUsage(result(id, usage))
        #expect(task.usageHistory?.runs.first?.usage == usage)
    }

    @Test func cacheCountersAreAddedForClaudeOnly() {
        let runs = [
            run(.worker, .claude, claudeUsage(input: 1, cacheRead: 10, cacheCreation: 100, output: 1_000)),
            // Codex input already includes its cached input; reasoning is part of output.
            run(.reviewer, .codex, codexUsage(input: 1_000, cached: 900, output: 100, reasoning: 80)),
        ]
        #expect(tokenLine([task("T1", runs: runs)])
            == "Task tokens · Claude Code 1.1K (111 input, 1K output) · Codex 1.1K (1K input, 100 output)")
    }

    // MARK: - Deduplication

    @Test func aRunListedTwiceIsCountedOncePreferringItsFinalCounters() {
        let id = UUID()
        let partial = run(id, .worker, .codex, codexUsage(input: 100, output: 10, partial: true))
        let final = run(id, .worker, .codex, codexUsage(input: 120, output: 20))
        let expected = "Task tokens · Codex 140 (120 input, 20 output)"
        #expect(tokenLine([task("T1", runs: [partial, final])]) == expected)
        #expect(tokenLine([task("T1", runs: [final, partial])]) == expected)
        // The same run seen through two task records still counts once.
        #expect(tokenLine([task("T1", runs: [final]), task("T2", runs: [final])])
            == "Task tokens · Codex 140 (120 input, 20 output)")
    }

    // MARK: - Missing and partial usage

    @Test func measuredZeroIsNotUnavailable() {
        #expect(tokenLine([task("T1", runs: [run(.worker, .codex, codexUsage(input: 0, output: 0))])])
            == "Task tokens · Codex 0 (0 input, 0 output)")
    }

    @Test func missingCountersMarkTheProviderAndTheLinePartial() {
        // Claude Code without its cache counters can only report part of its input.
        #expect(tokenLine([task("T1", runs: [run(.worker, .claude, claudeUsage(input: 100, cacheRead: nil, cacheCreation: nil, output: 50))])])
            == "Task tokens (partial) · Claude Code 150 partial (100 input, 50 output)")
        #expect(tokenLine([task("T1", runs: [run(.worker, .codex, codexUsage(input: 500, output: nil))])])
            == "Task tokens (partial) · Codex 500 partial (500 input, output unavailable)")
        // Snapshot-only usage from an interrupted run.
        #expect(tokenLine([task("T1", runs: [run(.worker, .codex, codexUsage(input: 100, output: 10, partial: true))])])
            == "Task tokens (partial) · Codex 110 partial (100 input, 10 output)")
        // A known run with no counters keeps its provider visible.
        #expect(tokenLine([task("T1", runs: [run(.worker, .claude, claudeFixture), run(.reviewer, .codex, nil)])])
            == "Task tokens (partial) · Claude Code 30.1K (28.8K input, 1.3K output) · Codex unavailable")
    }

    @Test func unavailableUsageNamesTheProvidersThatRan() {
        #expect(tokenLine([task("T1", runs: [run(.reviewer, .codex, nil), run(.worker, .claude, nil)])])
            == "Task tokens unavailable · Claude Code · Codex")
        #expect(tokenLine([task("T1", runs: [])]) == "Task tokens unavailable")
    }

    @Test func legacyGapsMarkTheLinePartial() {
        let measured = run(.worker, .codex, codexUsage(input: 2_000, output: 300))
        #expect(tokenLine([task("T1", runs: [measured], gaps: true)]) == "Task tokens (partial) · Codex 2.3K (2K input, 300 output)")

        // A task whose history was never recovered but did run is a gap, too.
        var unrecovered = makeTask("T2", mergedAfter: 60)
        unrecovered.usageHistory = nil
        unrecovered.attempt = 1
        #expect(tokenLine([task("T1", runs: [measured]), unrecovered]) == "Task tokens (partial) · Codex 2.3K (2K input, 300 output)")
        #expect(tokenLine([unrecovered]) == "Task tokens unavailable")
    }

    // MARK: - Ordering and scope

    @Test func providersAreSortedByIDAndOnlyTaskRunsCount() {
        let runs = [
            run(.worker, .kimi, codexUsage(input: 1, output: 1)),
            run(.reviewer, .codex, codexUsage(input: 2, output: 2)),
            run(.worker, AgentProvider("aider"), codexUsage(input: 3, output: 3)),
            run(.reviewer, .claude, claudeUsage(input: 4, cacheRead: 0, cacheCreation: 0, output: 4)),
            // Chats and planning are outside task accounting.
            run(.chat, .codex, codexUsage(input: 9_999, output: 9_999)),
            run(.planner, AgentProvider("zed"), codexUsage(input: 9_999, output: 9_999)),
        ]
        let expected = "Task tokens · aider 6 (3 input, 3 output) · Claude Code 8 (4 input, 4 output)"
            + " · Codex 4 (2 input, 2 output) · Kimi Code 2 (1 input, 1 output)"
        #expect(tokenLine([task("T1", runs: runs)]) == expected)
        #expect(tokenLine([task("T1", runs: Array(runs.reversed()))]) == expected)
    }

    @Test func compactCountsUseDecimalSuffixesAfterSumming() {
        #expect(PlanCompletionSummary.compact(0) == "0")
        #expect(PlanCompletionSummary.compact(999) == "999")
        #expect(PlanCompletionSummary.compact(1_000) == "1K")
        #expect(PlanCompletionSummary.compact(1_049) == "1K")
        #expect(PlanCompletionSummary.compact(1_050) == "1.1K")
        #expect(PlanCompletionSummary.compact(1_250) == "1.3K")
        #expect(PlanCompletionSummary.compact(999_949) == "999.9K")
        #expect(PlanCompletionSummary.compact(999_950) == "1M")
        #expect(PlanCompletionSummary.compact(12_345_678) == "12.3M")
        #expect(PlanCompletionSummary.compact(1_234_567_890) == "1.2B")
        // 450 + 450 + 450 rounds once, after summing: 1.35K -> 1.4K, not 0.5K + 0.5K + 0.5K.
        let runs = (0..<3).map { _ in run(.worker, .codex, codexUsage(input: 450, output: 0)) }
        #expect(tokenLine([task("T1", runs: runs)]) == "Task tokens · Codex 1.4K (1.4K input, 0 output)")
    }

    // MARK: - Older ledger records

    @Test func olderLedgerRecordsDecodeWithoutUsageHistory() throws {
        var task = makeTask("T1")
        task.attempt = 1
        let data = try AtomicJSON.encoder().encode(task)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["usageHistory"] != nil)
        object.removeValue(forKey: "usageHistory")
        let legacy = try AtomicJSON.decoder().decode(AgentTask.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.usageHistory == nil)
        #expect(legacy.attempt == 1)
        // A new task starts with an empty history and no gaps.
        #expect(AgentTask(definition: task.definition, planID: planID).usageHistory == TaskUsageHistory())
    }

    @Test func legacyEscalationIsRecoveredFromRunFoldersAndTheSurvivingResult() throws {
        try withPaths { paths in
            let w1 = UUID(), r1 = UUID(), w2 = UUID(), r2 = UUID()
            try saveRequest(w1, .worker, .claude, paths: paths)
            try saveResult(w1, claudeUsage(input: 100, cacheRead: 0, cacheCreation: 0, output: 50), paths: paths)
            try saveRequest(r1, .reviewer, .codex, paths: paths)
            try saveResult(r1, codexUsage(input: 1_000, output: 200), paths: paths)
            try saveRequest(r2, .reviewer, .claude, paths: paths)
            try saveResult(r2, claudeUsage(input: 10, cacheRead: 20, cacheCreation: 30, output: 40), paths: paths)
            // w2 has no run folder: only the ledger's surviving worker result and its attempt record remain.
            // It is the latest result and also listed in runIDs, so it must appear exactly once.
            var legacy = legacyEscalatedTask(runIDs: [w1, r1, w2, r2], latestWorker: w2,
                                             latestUsage: codexUsage(input: 2_000, output: 300))

            let history = TaskUsageAccounting.history(for: legacy, paths: paths)
            #expect(history.runs.map(\.runID) == [w1, r1, w2, r2])
            #expect(history.runs.map(\.role) == [.worker, .reviewer, .worker, .reviewer])
            // The definition named Claude Code, but attempt 2 was escalated to Codex.
            #expect(history.runs.map(\.provider) == [.claude, .codex, .codex, .claude])
            #expect(history.runs.map(\.attempt) == [nil, nil, 2, nil])
            #expect(history.runs.allSatisfy { $0.usage != nil })
            #expect(history.hasLegacyGaps == false)

            legacy.usageHistory = history
            let text = PlanCompletionSummary.text(plan: plan(approvedAt: approvedAt), tasks: [legacy])
            #expect(text == "1 task merged into main in 1h 0m.\n\n"
                + "Task tokens · Claude Code 250 (160 input, 90 output) · Codex 3.5K (3K input, 500 output)")
        }
    }

    @Test func legacyEscalationMissingAnEarlierReviewIsPartial() throws {
        try withPaths { paths in
            let w1 = UUID(), w2 = UUID(), r2 = UUID()
            try saveRequest(w1, .worker, .claude, paths: paths)
            try saveResult(w1, claudeUsage(input: 100, cacheRead: 0, cacheCreation: 0, output: 50), paths: paths)
            try saveRequest(r2, .reviewer, .claude, paths: paths)
            try saveResult(r2, claudeUsage(input: 10, cacheRead: 20, cacheCreation: 30, output: 40), paths: paths)
            // Both workers and the final review survive, but attempt 1 was sent back by a review
            // whose run ID was never recorded.
            var legacy = legacyEscalatedTask(runIDs: [w1, w2, r2], latestWorker: w2,
                                             latestUsage: codexUsage(input: 2_000, output: 300))

            let history = TaskUsageAccounting.history(for: legacy, paths: paths)
            #expect(history.runs.map(\.runID) == [w1, w2, r2])
            #expect(history.hasLegacyGaps)

            legacy.usageHistory = history
            #expect(tokenLine([legacy])
                == "Task tokens (partial) · Claude Code 250 (160 input, 90 output) · Codex 2.3K (2K input, 300 output)")
        }
    }

    @Test func legacyRunsWithoutEvidenceAreGaps() throws {
        try withPaths { paths in
            let w1 = UUID(), r1 = UUID(), w2 = UUID(), r2 = UUID()
            try saveRequest(w1, .worker, .claude, paths: paths)
            try saveResult(w1, claudeUsage(input: 100, cacheRead: 0, cacheCreation: 0, output: 50), paths: paths)
            try saveRequest(r2, .reviewer, .claude, paths: paths)

            // A listed review run whose folder is gone cannot be attributed.
            let unattributed = legacyEscalatedTask(runIDs: [w1, r1, w2, r2], latestWorker: w2,
                                                   latestUsage: codexUsage(input: 2_000, output: 300))
            let history = TaskUsageAccounting.history(for: unattributed, paths: paths)
            #expect(history.runs.map(\.runID) == [w1, w2, r2])
            #expect(history.hasLegacyGaps)
            // r2 is known but has no counters: its provider stays visible without a count.
            #expect(history.runs.last?.usage == nil)

            // An earlier attempt with no surviving worker run.
            let missingWorker = legacyEscalatedTask(runIDs: [w2, r2], latestWorker: w2,
                                                    latestUsage: codexUsage(input: 2_000, output: 300))
            #expect(TaskUsageAccounting.history(for: missingWorker, paths: paths).hasLegacyGaps)

            // A final review whose run was never recorded (attempt 1 failed, so it needed no review).
            var missingFinalReview = legacyEscalatedTask(runIDs: [w1, w2], latestWorker: w2,
                                                         latestUsage: codexUsage(input: 2_000, output: 300))
            missingFinalReview.attempts?[0].outcome = .failed
            #expect(TaskUsageAccounting.history(for: missingFinalReview, paths: paths).hasLegacyGaps)
        }
    }

    @Test func legacyFailedAttemptWithoutReviewNeedsNoReviewRun() throws {
        try withPaths { paths in
            let w1 = UUID(), w2 = UUID(), r2 = UUID()
            try saveRequest(w1, .worker, .claude, paths: paths)
            try saveResult(w1, claudeUsage(input: 100, cacheRead: 0, cacheCreation: 0, output: 50), paths: paths)
            try saveRequest(r2, .reviewer, .claude, paths: paths)
            try saveResult(r2, claudeUsage(input: 10, cacheRead: 20, cacheCreation: 30, output: 40), paths: paths)
            // Attempt 1 failed verification, so no reviewer ever ran for it.
            var legacy = legacyEscalatedTask(runIDs: [w1, w2, r2], latestWorker: w2,
                                             latestUsage: codexUsage(input: 2_000, output: 300))
            legacy.attempts?[0].outcome = .failed

            let history = TaskUsageAccounting.history(for: legacy, paths: paths)
            #expect(history.hasLegacyGaps == false)
            legacy.usageHistory = history
            #expect(tokenLine([legacy])
                == "Task tokens · Claude Code 250 (160 input, 90 output) · Codex 2.3K (2K input, 300 output)")
        }
    }

    @Test func preRoutingLegacyWorkerIsTheDefinitionAgent() throws {
        try withPaths { paths in
            let w1 = UUID()
            var legacy = makeTask("T1", agent: .codex, mergedAfter: 60)
            legacy.usageHistory = nil
            legacy.attempt = 1
            legacy.runIDs = [w1]
            legacy.runID = w1
            legacy.agentResult = result(w1, codexUsage(input: 2_000, output: 300))

            let history = TaskUsageAccounting.history(for: legacy, paths: paths)
            #expect(history.runs == [run(w1, attempt: 1, .worker, .codex, codexUsage(input: 2_000, output: 300))])
            #expect(history.hasLegacyGaps == false)
        }
    }

    @Test func seededHistoryFillsMissingUsageFromSavedResults() throws {
        try withPaths { paths in
            let saved = UUID(), lost = UUID()
            try saveResult(saved, codexUsage(input: 40, output: 2), paths: paths)
            var task = makeTask("T1")
            task.usageHistory = TaskUsageHistory(runs: [run(saved, .worker, .codex, nil), run(lost, .reviewer, .claude, nil)],
                                                 hasLegacyGaps: true)

            let history = TaskUsageAccounting.history(for: task, paths: paths)
            #expect(history.runs.map(\.runID) == [saved, lost])
            #expect(history.runs[0].usage == codexUsage(input: 40, output: 2))
            #expect(history.runs[1].usage == nil)
            #expect(history.hasLegacyGaps)
        }
    }
}

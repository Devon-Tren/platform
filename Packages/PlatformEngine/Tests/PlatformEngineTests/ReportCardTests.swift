import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

@Suite struct ReportCardTests {
    let claude = ModelSelection(provider: .claude, model: "opus", effort: "high")
    let codex = ModelSelection(provider: .codex, model: "gpt", effort: "high")
    let start = Date(timeIntervalSince1970: 1_796_000_000)

    func plan(_ goal: String, at offset: TimeInterval, planCheck: PlanCheck? = nil, resultCheck: PlanCheck? = nil) -> ApprovedPlan {
        var plan = ApprovedPlan(id: UUID(), plan: TaskPlan(goal: goal, tasks: []), approvedAt: start.addingTimeInterval(offset),
                                initialCommit: "a", expectedTargetHead: "a", targetBranch: "main", configHash: "h",
                                ledgerRevision: 0, workerModels: [:], status: .completed)
        plan.planCheck = planCheck
        plan.resultCheck = resultCheck
        return plan
    }

    func task(_ id: String, in plan: ApprovedPlan, status: TaskStatus, outcomes: [TaskAttempt.Outcome], repairLast: Bool = false,
              quotaFirst: Bool = false, minutes: Double = 10, tokens: Int? = nil) -> AgentTask {
        var task = AgentTask(definition: TaskDefinition(id: id, title: id, description: id, agent: .claude, acceptanceCriteria: ["c"], kind: .implementation),
                             planID: plan.id)
        task.status = status
        task.startedAt = start
        if status == .merged { task.mergedAt = start.addingTimeInterval(minutes * 60) }
        var attempts: [TaskAttempt] = []
        if quotaFirst {
            var limited = TaskAttempt(number: 1, worker: claude, startedAt: start, outcome: .failed)
            limited.quotaLimited = true
            attempts.append(limited)
        }
        for (index, outcome) in outcomes.enumerated() {
            attempts.append(TaskAttempt(number: index + 1, worker: index == 0 ? claude : codex, startedAt: start, outcome: outcome,
                                        repair: repairLast && index == outcomes.count - 1 && index > 0 ? true : nil))
        }
        task.attempts = attempts
        if let tokens {
            task.usageHistory = TaskUsageHistory(runs: [TaskRunUsage(runID: UUID(), attempt: 1, role: .worker, provider: .claude,
                                                                     usage: AgentUsage(inputTokens: tokens / 2, outputTokens: tokens / 2,
                                                                                       cachedInputTokens: 9_999_999, rawJSON: "{}"))])
        }
        return task
    }

    @Test func theCardCountsWhatTheChecksCaughtAndWhatRecovered() {
        let corrected = PlanCheck(reviewer: codex, passed: false, summary: "s", issues: ["missing tests"], revised: true)
        let gaps = PlanCheck(reviewer: codex, passed: false, summary: "s", issues: ["no docs", "no flag"])
        let first = plan("Add login", at: 0, planCheck: corrected)
        let second = plan("Add checkout", at: 3_600, resultCheck: gaps)
        let tasks = [
            task("T1", in: first, status: .merged, outcomes: [.passed], minutes: 6, tokens: 100_000),
            task("T2", in: first, status: .merged, outcomes: [.failed, .passed], repairLast: true, minutes: 20, tokens: 300_000),
            task("T1", in: second, status: .merged, outcomes: [.changesRequested, .passed], minutes: 12),
            task("T2", in: second, status: .merged, outcomes: [.passed], quotaFirst: true, minutes: 8),
            task("T3", in: second, status: .failed, outcomes: [.failed, .failed, .failed]),
        ]
        let card = ReportCard.compute(plans: [first, second], tasks: tasks)
        let o = card.overall
        #expect(o.plans == 2)
        #expect(o.tasksMerged == 4)
        #expect(o.firstTry == 2)               // the quota-limited try doesn't count against T2
        #expect(o.attempts == 6)
        #expect(o.failedChecks == 4)           // T2's first try and T3's three
        #expect(o.reviewRejections == 1)
        #expect(o.stopped == 5)
        #expect(o.recovered == 2)
        #expect(o.repaired == 1)
        #expect(o.plansCorrected == 1)
        #expect(o.resultGaps == 2)
        #expect(o.stuck == 1)
        #expect(o.medianMinutes == 10)
        #expect(o.medianTokens == 200_000)     // cache reads left out
        #expect(card.plans.map(\.goal) == ["Add checkout", "Add login"])
        #expect(card.byModel.first?.selection.provider == .claude)

        let markdown = card.markdown { $0.provider.displayName }
        #expect(markdown.contains("**50% first try.**"))
        #expect(markdown.contains("| Stopped before merge | 5 (4 failed checks, 1 review asking for changes) |"))
        #expect(markdown.contains("```chart"))
        #expect(markdown.contains("| Add login | 2/2 | 1/2 | 3 | 1 | 13m |"))
    }

    @Test func aPlansLineSaysItInOneBreath() {
        let only = plan("Add login", at: 0)
        let card = ReportCard.compute(plans: [only], tasks: [
            task("T1", in: only, status: .merged, outcomes: [.passed], tokens: 120_000),
            task("T2", in: only, status: .merged, outcomes: [.failed, .passed], repairLast: true, tokens: 80_000),
        ])
        #expect(ReportCard.planLine(card.overall)
                == "**Report card:** first try 1/2 · 3 attempts · 1 problem stopped before merge · 1 repaired in place · 100k tokens per task")
        #expect(ReportCard.compute(plans: [], tasks: []).markdown { _ in "" }.contains("Nothing has run"))
    }
}

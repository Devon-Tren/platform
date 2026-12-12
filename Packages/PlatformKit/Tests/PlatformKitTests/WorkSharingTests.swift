import Foundation
import Testing
@testable import PlatformKit

/// One repository ran 53 tasks on Claude Code and 7 on Codex: most work is "feature work", routed to Claude, so Codex sat idle
/// while Claude took one task after another. Sharing gives the route's other AI part of the plan.
@Suite struct WorkSharingTests {
    private func task(_ id: String, _ status: TaskStatus = .queued, firstTriedBy: AgentProvider? = nil, plan: UUID) -> AgentTask {
        var task = AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["c"],
                                                        kind: .implementation), planID: plan)
        task.status = status
        if let firstTriedBy {
            task.worker = ModelSelection(provider: firstTriedBy)
            task.attempts = [TaskAttempt(number: 1, worker: ModelSelection(provider: firstTriedBy), outcome: status == .running ? .running : .passed)]
        }
        return task
    }

    @Test func aBusyAIHandsTheNextTaskToAFreeOne() throws {
        let plan = UUID()
        let next = task("T3", plan: plan)
        let tasks = [task("T1", .merged, firstTriedBy: .codex, plan: plan), task("T2", .running, firstTriedBy: .claude, plan: plan), next]
        let reason = try #require(WorkSharing.reason(for: next, worker: .claude, other: .codex, tasks: tasks))
        #expect(reason.contains("already working on T2"), "\(reason)")
        // Both busy and neither far ahead: it stays.
        let bothBusy = [task("T1", .running, firstTriedBy: .codex, plan: plan), task("T2", .running, firstTriedBy: .claude, plan: plan), next]
        #expect(WorkSharing.reason(for: next, worker: .claude, other: .codex, tasks: bothBusy) == nil)
        // Nobody busy, nobody ahead: the route decides.
        #expect(WorkSharing.reason(for: next, worker: .claude, other: .codex, tasks: [task("T1", .merged, firstTriedBy: .codex, plan: plan), next]) == nil)
    }

    /// Tasks of one plan start side by side: the one decided a moment ago counts before the ledger shows it running.
    @Test func aTaskStartingBesideItCounts() throws {
        let plan = UUID()
        let t2 = task("T2", plan: plan), t3 = task("T3", plan: plan)
        #expect(WorkSharing.reason(for: t2, worker: .claude, other: .codex, tasks: [t2, t3]) == nil)
        let reason = try #require(WorkSharing.reason(for: t3, worker: .claude, other: .codex, tasks: [t2, t3], starting: [t2.id: .claude]))
        #expect(reason.contains("already working on T2"), "\(reason)")
        // Its own entry never counts against it.
        #expect(WorkSharing.reason(for: t3, worker: .claude, other: .codex, tasks: [t2, t3], starting: [t3.id: .claude]) == nil)
    }

    /// One task after another (a chain): the routed AI may get two ahead in the plan, then the other takes one.
    @Test func aChainAlternatesOnceTheRoutedAIIsTwoAhead() throws {
        let plan = UUID()
        let next = task("T4", plan: plan)
        let oneAhead = [task("T1", .merged, firstTriedBy: .claude, plan: plan), next]
        #expect(WorkSharing.reason(for: next, worker: .claude, other: .codex, tasks: oneAhead) == nil)
        let twoAhead = [task("T1", .merged, firstTriedBy: .claude, plan: plan), task("T2", .merged, firstTriedBy: .claude, plan: plan), next]
        let reason = try #require(WorkSharing.reason(for: next, worker: .claude, other: .codex, tasks: twoAhead))
        #expect(reason.contains("started 2 of this plan's tasks and Codex 0"), "\(reason)")
        // Only this plan counts.
        let elsewhere = [task("T1", .merged, firstTriedBy: .claude, plan: UUID()), task("T2", .merged, firstTriedBy: .claude, plan: UUID()), next]
        #expect(WorkSharing.reason(for: next, worker: .claude, other: .codex, tasks: elsewhere) == nil)
        // A run that never started (its prompt couldn't be built) isn't a task started.
        var notBuilt = task("T2", .queued, plan: plan)
        var attempt = TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), outcome: .failed)
        attempt.promptFailed = true
        notBuilt.attempts = [attempt]
        #expect(WorkSharing.reason(for: next, worker: .claude, other: .codex, tasks: [task("T1", .merged, firstTriedBy: .claude, plan: plan), notBuilt, next]) == nil)
    }

    /// Claude Code and Codex both working: a free AI that takes tasks (Kimi Code, an agent you added) takes the next one.
    @Test func whenBothAIsOfARouteAreWorkingAFreeHelperTakesIt() throws {
        let plan = UUID()
        let next = task("T4", plan: plan)
        let both = [task("T2", .running, firstTriedBy: .claude, plan: plan), task("T3", .running, firstTriedBy: .codex, plan: plan), next]
        let reason = try #require(WorkSharing.helperReason(for: next, route: [.claude, .codex], helper: .kimi, tasks: both))
        #expect(reason == "Claude Code (T2) and Codex (T3) are already working and Kimi Code is free, so it takes this one.", "\(reason)")
        // One of them free: the route keeps it.
        #expect(WorkSharing.helperReason(for: next, route: [.claude, .codex], helper: .kimi, tasks: [both[0], next]) == nil)
        // The helper busy too: it waits for whoever the route picks.
        let all = both + [task("T5", .running, firstTriedBy: .kimi, plan: plan)]
        #expect(WorkSharing.helperReason(for: next, route: [.claude, .codex], helper: .kimi, tasks: all) == nil)
        // Never one of the route's own AIs.
        #expect(WorkSharing.helperReason(for: next, route: [.claude, .codex], helper: .codex, tasks: both) == nil)
    }

    @Test func theOtherAIRunsAtNoLowerEffort() {
        let routed = ModelSelection(provider: .claude, model: "sonnet", effort: "high")
        let other = ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "medium")
        #expect(WorkSharing.selection(other, notBelow: routed) == ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "high"))
        let harder = ModelSelection(provider: .codex, model: "gpt-6.2-astra", effort: "xhigh")
        #expect(WorkSharing.selection(harder, notBelow: routed) == harder)
    }

    @Test func sharingIsOnUnlessTurnedOff() throws {
        var autopilot = Autopilot()
        #expect(autopilot.sharesWork)
        autopilot.sharesWork = false
        let decoded = try JSONDecoder().decode(Autopilot.self, from: JSONEncoder().encode(autopilot))
        #expect(!decoded.sharesWork)
        let old = try JSONDecoder().decode(Autopilot.self, from: Data(#"{"retries":2,"escalate":true,"crossReview":true,"learn":true}"#.utf8))
        #expect(old.sharesWork)
    }
}

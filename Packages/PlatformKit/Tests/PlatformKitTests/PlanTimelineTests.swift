import Foundation
import Testing
@testable import PlatformKit

@Suite struct PlanTimelineTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    func phase(_ phase: PhaseTiming.Phase, _ from: TimeInterval, _ to: TimeInterval) -> PhaseTiming {
        PhaseTiming(phase: phase, startedAt: at(from), finishedAt: at(to))
    }

    func plan(_ tasks: [TaskDefinition]) -> ApprovedPlan {
        ApprovedPlan(id: UUID(), plan: TaskPlan(goal: "g", tasks: tasks), approvedAt: at(0), initialCommit: "a", expectedTargetHead: "a",
                     targetBranch: "main", configHash: "h", ledgerRevision: 0, workerModels: [:], status: .active)
    }

    func task(_ id: String, plan: ApprovedPlan, dependsOn: [String] = [], status: TaskStatus = .merged, mergedAt: TimeInterval? = nil,
              attempts: [TaskAttempt]) -> AgentTask {
        var task = AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["c"],
                                                        dependsOn: dependsOn), planID: plan.id)
        task.status = status
        task.attempts = attempts
        task.attempt = attempts.count
        task.mergedAt = mergedAt.map(at)
        return task
    }

    func attempt(_ number: Int, _ phases: [PhaseTiming], outcome: TaskAttempt.Outcome = .passed,
                 interruption: TaskAttempt.Interruption? = nil) -> TaskAttempt {
        var attempt = TaskAttempt(number: number, worker: ModelSelection(provider: .claude), startedAt: phases.first?.startedAt ?? Date(),
                                  finishedAt: phases.last?.finishedAt, outcome: outcome)
        attempt.phases = phases
        attempt.interruption = interruption
        return attempt
    }

    @Test func whereThePlansTimeWent() {
        let definitions = [TaskDefinition(id: "T1", title: "T1", description: "d", agent: .claude, acceptanceCriteria: ["c"], dependsOn: []),
                           TaskDefinition(id: "T2", title: "T2", description: "d", agent: .claude, acceptanceCriteria: ["c"], dependsOn: []),
                           TaskDefinition(id: "T3", title: "T3", description: "d", agent: .claude, acceptanceCriteria: ["c"], dependsOn: ["T1"])]
        let p = plan(definitions)
        // T1 and T2 run side by side; T2 is sent back once by review; T3 waits for T1's merge, then 60 s more for a lane.
        let t1 = task("T1", plan: p, mergedAt: 330, attempts: [
            attempt(1, [phase(.setup, 0, 10), phase(.agent, 10, 300), phase(.checks, 300, 310), phase(.review, 310, 320), phase(.merge, 325, 330)])])
        let t2 = task("T2", plan: p, mergedAt: 900, attempts: [
            attempt(1, [phase(.agent, 0, 200), phase(.checks, 200, 210), phase(.review, 210, 240)], outcome: .changesRequested),
            attempt(2, [phase(.agent, 240, 400), phase(.checks, 400, 410), phase(.review, 410, 430), phase(.merge, 890, 900)])])
        let t3 = task("T3", plan: p, dependsOn: ["T1"], mergedAt: 600, attempts: [
            attempt(1, [phase(.agent, 390, 500), phase(.checks, 500, 510), phase(.review, 510, 520), phase(.merge, 520, 600)])])
        let timeline = PlanTimeline(plan: p, tasks: [t1, t2, t3], now: at(5_000))

        #expect(timeline.wall == 900)
        #expect(timeline.working == 610, "0–600, then T2's merge at 890–900")
        #expect(timeline.idle == 290, "T2 waited for you to merge it")
        #expect(abs((timeline.totals[.agent] ?? 0) - 760) < 0.001, "\(timeline.totals)")
        #expect(timeline.reviewRounds == 1 && timeline.attempts == 4)
        let rows = Dictionary(uniqueKeysWithValues: timeline.rows.map { ($0.task, $0) })
        #expect(rows["T3"]?.waitedToStart == 60, "ready when T1 merged at 330, started at 390")
        #expect(rows["T1"]?.waitedToStart == 0)
        #expect(rows["T2"]?.waitedToMerge == 460, "its last review ended at 430, the merge started at 890")
        #expect(rows["T1"]?.waitedToMerge == 5)
        #expect(timeline.parallelism > 1)
        #expect(timeline.segments.count == 5 + 3 + 4 + 4)
    }

    @Test func idleTimeAndOlderAttemptsWithoutSteps() {
        let p = plan([TaskDefinition(id: "T1", title: "T1", description: "d", agent: .claude, acceptanceCriteria: ["c"], dependsOn: [])])
        var old = TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), startedAt: at(0), finishedAt: at(100), outcome: .failed)
        old.interruption = .sleep
        let t1 = task("T1", plan: p, mergedAt: 1_100, attempts: [old, attempt(2, [phase(.agent, 1_000, 1_080), phase(.merge, 1_090, 1_100)])])
        let timeline = PlanTimeline(plan: p, tasks: [t1], now: at(5_000))
        #expect(timeline.wall == 1_100)
        #expect(timeline.working == 190)
        #expect(timeline.idle == 910, "nothing ran between the cut-off attempt and the next")
        #expect(timeline.unitemized == 100 && timeline.interruptions == 1)
        #expect(timeline.segments.first?.kind == .attempt && timeline.segments.first?.interruption == .sleep)
    }

    @Test func aRunningStepShowsUpToNow() {
        let p = plan([TaskDefinition(id: "T1", title: "T1", description: "d", agent: .claude, acceptanceCriteria: ["c"], dependsOn: [])])
        var running = attempt(1, [phase(.setup, 0, 10)], outcome: .running)
        running.finishedAt = nil
        let t1 = task("T1", plan: p, status: .running, attempts: [running])
        let timeline = PlanTimeline(plan: p, tasks: [t1], now: at(70))
        let live = timeline.segments.last
        #expect(live?.live == true && live?.kind == .phase(.agent) && live?.duration == 60)
        #expect(timeline.end == at(70) && timeline.working == 70)

        // An attempt that has recorded no step yet is still the current one, not an older unitemized attempt.
        var fresh = attempt(2, [], outcome: .running)
        fresh.finishedAt = nil
        fresh.startedAt = at(100)
        let t1b = task("T1", plan: p, status: .running, attempts: [fresh])
        let now = PlanTimeline(plan: p, tasks: [t1b], now: at(130))
        #expect(now.segments.count == 1 && now.segments[0].kind == .phase(.agent) && now.segments[0].live)
        #expect(now.unitemized == 0 && now.totals[.agent] == 30)
    }

    @Test func unionMergesOverlaps() {
        #expect(PlanTimeline.union([(at(0), at(10)), (at(5), at(20)), (at(30), at(40))]) == 30)
        #expect(PlanTimeline.union([]) == 0)
    }

    @Test func longIdleStretchesShrinkOnTheAxis() {
        // 10 minutes of work, a 14-hour night, 5 more minutes of work.
        let night: TimeInterval = 14 * 3_600
        let axis = PlanTimeline.Axis(start: at(0), end: at(600 + night + 300),
                                     busy: [(at(0), at(600)), (at(600 + night), at(600 + night + 300))])
        #expect(axis.gaps.count == 1)
        let gap = axis.gaps[0]
        #expect(gap.start == at(600) && gap.end == at(600 + night))
        #expect(gap.from == 600)
        #expect(gap.to - gap.from == 60) // 5% of 15 minutes is under the one-minute floor
        #expect(axis.length == 900 + 60)
        #expect(axis.position(at(300)) == 300)
        #expect(axis.position(at(600 + night + 100)) == 760)
        // Positions and times convert back and forth, inside the gap too.
        for seconds in [0, 450, 600 + night / 2, 600 + night + 299] as [TimeInterval] {
            #expect(abs(axis.date(at: axis.position(at(seconds))).timeIntervalSince(at(seconds))) < 0.001)
        }
        #expect(axis.stretches.count == 2)
        let ticks = axis.ticks(count: 6, timeZone: TimeZone(identifier: "UTC")!)
        #expect(!ticks.isEmpty)
        #expect(zip(ticks, ticks.dropFirst()).allSatisfy { axis.position($0) < axis.position($1) })
        // Both stretches are labelled.
        #expect(ticks.contains { $0 <= at(600) } && ticks.contains { $0 >= at(600 + night) })
    }

    @Test func shortPausesStayAtFullScale() {
        let axis = PlanTimeline.Axis(start: at(0), end: at(3_000), busy: [(at(0), at(1_000)), (at(1_600), at(3_000))])
        #expect(axis.gaps.isEmpty)
        #expect(axis.length == 3_000)
        #expect(axis.position(at(1_200)) == 1_200)
    }
}

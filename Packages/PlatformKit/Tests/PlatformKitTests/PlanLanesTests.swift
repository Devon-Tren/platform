import Foundation
import Testing
@testable import PlatformKit

@Suite struct PlanLanesTests {
    private func task(_ id: String, _ status: TaskStatus = .queued, dependsOn: [String]? = [], files: [String]? = nil,
                      changed: [String] = [], plan: UUID) -> AgentTask {
        var task = AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["c"],
                                                        dependsOn: dependsOn, changes: files), planID: plan)
        task.status = status
        task.changedFiles = changed
        return task
    }

    @Test func oneLaneIsTheSerialRule() {
        let plan = UUID()
        let idle = [task("T1", files: ["a.swift"], plan: plan), task("T2", files: ["b.swift"], plan: plan)]
        #expect(PlanLanes.startable(idle, lanes: 1, running: 0).map(\.definition.id) == ["T1"])
        // A candidate waiting to merge holds the line.
        let waiting = [task("T1", .readyToMerge, files: ["a.swift"], plan: plan), task("T2", files: ["b.swift"], plan: plan)]
        #expect(PlanLanes.startable(waiting, lanes: 1, running: 0).isEmpty)
        #expect(PlanLanes.startable(idle, lanes: 1, running: 1).isEmpty)
    }

    @Test func independentTasksWithSeparateFilesRunTogether() {
        let plan = UUID()
        let tasks = [task("T1", files: ["src/api/client.ts"], plan: plan),
                     task("T2", files: ["src/ui/Button.tsx"], plan: plan),
                     task("T3", files: ["docs/guide.md"], plan: plan)]
        #expect(PlanLanes.startable(tasks, lanes: 2, running: 0).map(\.definition.id) == ["T1", "T2"])
        #expect(PlanLanes.startable(tasks, lanes: 3, running: 0).map(\.definition.id) == ["T1", "T2", "T3"])
        #expect(PlanLanes.startable(tasks, lanes: 3, running: 3).isEmpty)
    }

    /// After a restart, Orbit's T8 (its candidate waiting to be checked again) lost its lane to T5, a fresh task earlier
    /// in the plan that changes the same files: T8's finished work then had to wait for T5 and be replayed onto it.
    @Test func workAlreadyUnderwayGoesBeforeNewWork() {
        let plan = UUID()
        var fresh = task("T5", files: ["pyproject.toml", "backend/server.py"], plan: plan)
        var interrupted = task("T7", files: ["pyproject.toml", "backend/speech.py"], plan: plan)
        interrupted.attempt = 1
        var checking = task("T8", files: ["pyproject.toml", "backend/tts.py"], plan: plan)
        checking.attempt = 1
        checking.resumeChecks = true
        let other = task("T9", files: ["docs/guide.md"], plan: plan)
        let tasks = [fresh, interrupted, checking, other]
        #expect(PlanLanes.startable(tasks, lanes: 1, running: 0).map(\.definition.id) == ["T8"])
        #expect(PlanLanes.startable(tasks, lanes: 2, running: 0).map(\.definition.id) == ["T8", "T9"])
        // Then work to continue from (here a review round), before a run that was cut off with nothing kept.
        checking.resumeChecks = nil
        checking.repairFrom = "e51c4ac5"
        #expect(PlanLanes.startable([fresh, interrupted, checking, other], lanes: 1, running: 0).map(\.definition.id) == ["T8"])
        checking.status = .merged
        #expect(PlanLanes.startable([fresh, interrupted, checking, other], lanes: 1, running: 0).map(\.definition.id) == ["T7"])
        interrupted.status = .merged
        fresh.status = .queued
        #expect(PlanLanes.startable([fresh, interrupted, checking, other], lanes: 1, running: 0).map(\.definition.id) == ["T5"])
    }

    @Test func dependenciesAndOverlapsWait() {
        let plan = UUID()
        let tasks = [task("T1", .running, files: ["src/api"], plan: plan),
                     task("T2", files: ["src/api/client.ts"], plan: plan),                 // inside T1's folder
                     task("T3", dependsOn: ["T1"], files: ["src/other.ts"], plan: plan),   // needs T1 merged
                     task("T4", dependsOn: nil, files: ["src/more.ts"], plan: plan),       // older plan: every earlier task
                     task("T5", files: ["src/api/"], plan: plan),                          // the same folder
                     task("T6", files: ["./src/apis.ts"], plan: plan)]                     // a sibling, not inside
        #expect(PlanLanes.startable(tasks, lanes: 3, running: 1).map(\.definition.id) == ["T6"])
    }

    @Test func aCandidatesChangedFilesCountAndUnknownFootprintsDontHoldAnythingUp() {
        let plan = UUID()
        let ready = task("T1", .readyToMerge, files: ["a.swift"], changed: ["a.swift", "Package.swift"], plan: plan)
        let next = task("T2", files: ["Package.swift"], plan: plan)
        #expect(PlanLanes.startable([ready, next], lanes: 2, running: 0).isEmpty)
        // Nobody knows what T1 will change: T2 runs beside it, and a clash is found (and resolved) when one replays.
        let unknown = task("T1", .running, files: nil, plan: plan)
        #expect(PlanLanes.startable([unknown, task("T2", files: ["b.swift"], plan: plan)], lanes: 2, running: 1).map(\.definition.id) == ["T2"])
        #expect(PlanLanes.startable([unknown, task("T2", files: nil, plan: plan)], lanes: 2, running: 1).map(\.definition.id) == ["T2"])
        // Once it has a candidate, what it changed counts.
        var checked = unknown
        checked.status = .verifying
        checked.changedFiles = ["b.swift"]
        #expect(PlanLanes.startable([checked, task("T2", files: ["b.swift"], plan: plan)], lanes: 2, running: 1).isEmpty)
        #expect(PlanLanes.startable([task("T1", files: nil, plan: plan)], lanes: 3, running: 0).count == 1)
    }

    @Test func tasksAlreadyHandedToALaneAreNotStartedTwice() {
        let plan = UUID()
        let t1 = task("T1", files: ["a.swift"], plan: plan)
        let t2 = task("T2", files: ["a.swift"], plan: plan)
        let t3 = task("T3", files: ["c.swift"], plan: plan)
        #expect(PlanLanes.startable([t1, t2, t3], lanes: 3, running: 1, starting: [t1.id]).map(\.definition.id) == ["T3"])
    }

    @Test func onlyTheFilesTasksChangeDecideWhetherTheyRunTogether() {
        let plan = UUID()
        func planned(_ id: String, _ status: TaskStatus = .queued, read: [String], change: [String]?) -> AgentTask {
            var task = AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["c"],
                                                            dependsOn: [], startHere: read, changes: change), planID: plan)
            task.status = status
            return task
        }
        // Both read the shared hub files but change different ones: they run side by side.
        let hub = ["src/App.tsx", "src/types.ts"]
        let together = [planned("T1", .running, read: hub, change: ["src/camera/Capture.ts"]),
                        planned("T2", read: hub, change: ["src/audio/Mic.ts", "src/audio"])]
        #expect(PlanLanes.startable(together, lanes: 2, running: 1).map(\.definition.id) == ["T2"])
        // Both change the same file: one at a time.
        let clash = [planned("T1", .running, read: [], change: ["src/types.ts"]),
                     planned("T2", read: [], change: ["./src/types.ts"])]
        #expect(PlanLanes.startable(clash, lanes: 2, running: 1).isEmpty)
        // Orbit: a plan from an older version, without changes, where every task was pointed at the same hub files
        // (the protocol, the device interface, pyproject.toml) and so none ever ran beside another. Reading isn't changing.
        let older = [planned("T1", .running, read: hub, change: nil), planned("T2", read: hub, change: nil)]
        #expect(PlanLanes.startable(older, lanes: 2, running: 1).map(\.definition.id) == ["T2"])
        // What a candidate actually changed counts too.
        var ready = planned("T1", .readyToMerge, read: [], change: ["src/a.ts"])
        ready.changedFiles = ["src/a.ts", "src/types.ts"]
        #expect(PlanLanes.startable([ready, planned("T2", read: [], change: ["src/types.ts"])], lanes: 2, running: 0).isEmpty)
    }

    @Test func plansSayWhatEachTaskChanges() throws {
        let many = (1...25).map { "\"src/f\($0).ts\"" }.joined(separator: ",")
        let json = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"t","description":"d","agent":"claude","kind":"tests","dependsOn":[],"startHere":["src/a.ts"],"changes":["src/b.ts","/etc/hosts","../x","~/y",""],"acceptanceCriteria":["c"]},{"id":"T2","title":"t","description":"d","agent":"claude","kind":"tests","dependsOn":[],"startHere":[],"changes":[\#(many)],"acceptanceCriteria":["c"]},{"id":"T3","title":"t","description":"d","agent":"claude","kind":"tests","dependsOn":[],"startHere":[],"changes":[],"acceptanceCriteria":["c"]}]}"#
        let plan = try PlanValidator.validate(json, allowedAgents: ["claude"])
        #expect(plan.tasks[0].changes == ["src/b.ts"])
        #expect(plan.tasks[1].changes?.count == PlanValidator.maxChanges)
        #expect(plan.tasks[2].changes == nil)
        let schema = String(data: Schemas.taskPlan(agents: ["claude"]), encoding: .utf8) ?? ""
        #expect(schema.contains("\"changes\""))
        // Older plans still validate.
        let older = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"t","description":"d","agent":"claude","acceptanceCriteria":["c"]}]}"#
        #expect(try PlanValidator.validate(older, allowedAgents: ["claude"]).tasks[0].changes == nil)
    }

    @Test func independentTasksRunSideBySideUnlessTheUserChoseOneAtATime() {
        var autopilot = Autopilot()
        #expect(autopilot.lanes == PlanLanes.standard)
        #expect(PlanLanes.standard > 1)
        autopilot.lanes = 9
        #expect(autopilot.parallelTasks == PlanLanes.maximum)
        autopilot.lanes = 1
        #expect(autopilot.parallelTasks == 1)
        #expect(autopilot.lanes == 1)
        autopilot.lanes = PlanLanes.standard
        #expect(autopilot.parallelTasks == nil)
        autopilot.parallelTasks = 0
        #expect(autopilot.lanes == 1)
        #expect(autopilot.pairs)
    }
}

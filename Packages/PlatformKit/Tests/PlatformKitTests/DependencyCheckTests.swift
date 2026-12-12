import Foundation
import Testing
@testable import PlatformKit

/// Waiting work the plan chained for no reason: two AIs say what each waiting task really needs, and a task stops
/// waiting for another only when both agree it doesn't need it.
@Suite struct DependencyCheckTests {
    let plan = UUID()

    func task(_ id: String, _ status: TaskStatus = .queued, after: [String]?) -> AgentTask {
        var task = AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["c"],
                                                        dependsOn: after), planID: plan)
        task.status = status
        return task
    }

    /// Orbit on Dec 4: T7 running, everything else chained behind it through T9.
    var orbit: [AgentTask] {
        [task("T4", .merged, after: []), task("T5", .merged, after: []), task("T7", .running, after: []),
         task("T9", after: ["T5", "T7"]), task("T10", after: ["T4", "T9"]), task("T12", after: ["T9"]),
         task("T13", after: ["T12"]), task("T14", after: ["T13"]), task("T17", after: ["T10"])]
    }

    @Test func aTaskWaitsForEveryUnfinishedTaskOnItsChain() {
        let tasks = orbit
        func unmet(_ id: String) -> [String] { DependencyCheck.unmet(tasks.first { $0.definition.id == id }!, in: tasks) }
        #expect(unmet("T9") == ["T7"])
        #expect(unmet("T10") == ["T7", "T9"])   // T4 is merged
        #expect(unmet("T14") == ["T7", "T9", "T12", "T13"])
        #expect(DependencyCheck.waiting(tasks).map(\.definition.id) == ["T9", "T10", "T12", "T13", "T14", "T17"])
        // A plan from an older version waits for every earlier task; a dependency the plan doesn't have never finishes.
        let older = [task("T1", .running, after: nil), task("T2", after: nil), task("T3", after: ["T9"])]
        #expect(DependencyCheck.unmet(older[1], in: older) == ["T1"])
        #expect(DependencyCheck.unmet(older[2], in: older) == ["T9"])
    }

    @Test func aDependencyGoesOnlyWhenBothSayItIsntNeeded() throws {
        let tasks = orbit
        let claude = try DependencyCheck.parse(#"""
        {"tasks":[{"id":"T12","needs":[],"why":"Replay can call the engines that are merged."},
                  {"id":"T14","needs":[],"why":"catalog.py and residency.py exist."},
                  {"id":"T17","needs":[],"why":"Builds on the Device interface and the T4 preview."},
                  {"id":"T13","needs":["T12"],"why":"Targets T12's schemas."},
                  {"id":"T9","needs":["T7"],"why":"Uses T7's speech providers."},
                  {"id":"T10","needs":["T9"],"why":"Shows T9's loop."}]}
        """#, tasks: tasks)
        let codex = try DependencyCheck.parse(#"""
        {"tasks":[{"id":"T12","needs":[" "],"why":"Replay doesn't need the orchestrator."},
                  {"id":"T14","needs":["T7"],"why":"Changes speech.py, which T7 rewrites."},
                  {"id":"T17","needs":["T1","T42","T5"],"why":"Only merged work."},
                  {"id":"T13","needs":["T12"],"why":"Targets T12's schemas."},
                  {"id":"T9","needs":["T7"],"why":"Uses T7."},
                  {"id":"T9","needs":[],"why":"A second answer for the same task is ignored."}]}
        """#, tasks: tasks)
        // Only what a task waits for counts: merged or unknown IDs are dropped from an answer.
        #expect(codex.needs["T17"] == [])
        #expect(codex.needs["T9"] == ["T7"])
        #expect(claude.why["T12"] == "Replay can call the engines that are merged.")

        let changes = DependencyCheck.relaxed(tasks, lead: claude.needs, partner: codex.needs)
        // Both agree: T12 and T17 start without waiting.
        #expect(changes["T12"] == DependencyCheck.Change(dependsOn: [], dropped: ["T7", "T9"]))
        #expect(changes["T17"] == DependencyCheck.Change(dependsOn: [], dropped: ["T7", "T9", "T10"]))
        // Codex says T14 needs T7: it waits for T7 itself, but no longer for T9, T12 and T13.
        #expect(changes["T14"] == DependencyCheck.Change(dependsOn: ["T7"], dropped: ["T9", "T12", "T13"]))
        // Codex didn't answer for T10, so it keeps everything; T9 and T13 need what they wait for.
        #expect(changes["T10"] == nil && changes["T9"] == nil && changes["T13"] == nil)
        // A merged dependency stays when the rest goes; needing a task means waiting for what it waits for too.
        #expect(DependencyCheck.relaxed(tasks, lead: ["T10": []], partner: ["T10": []])["T10"]
                == DependencyCheck.Change(dependsOn: ["T4"], dropped: ["T7", "T9"]))
        #expect(DependencyCheck.relaxed(tasks, lead: ["T10": []], partner: ["T10": ["T9"]]).isEmpty)

        // Strict answers.
        #expect(throws: ValidationError.self) { try DependencyCheck.parse(#"{"tasks":[],"order":[]}"#, tasks: tasks) }
        #expect(throws: ValidationError.self) { try DependencyCheck.parse(#"{"tasks":{}}"#, tasks: tasks) }
        let schema = String(decoding: Schemas.dependencyCheck(ids: ["T12", "T17"]), as: UTF8.self)
        #expect(schema.contains("\"needs\"") && schema.contains("\"why\"") && schema.contains("\"T17\""))
        #expect(String(decoding: Schemas.verdict(), as: UTF8.self).contains("\"followUps\""))
    }

    /// Codex's catch: T2 stops waiting for T1, but T3 (planned after T2) needs T1 too. It must still wait for T1
    /// when T2 merges first, whether or not both answered for it.
    @Test func aTaskBehindOneThatStopsWaitingStillWaitsForWhatItNeeds() {
        let tasks = [task("T1", .running, after: []), task("T2", after: ["T1"]), task("T3", after: ["T2"]), task("T4", after: ["T3"])]
        let answered = DependencyCheck.relaxed(tasks, lead: ["T2": [], "T3": ["T1", "T2"], "T4": ["T3"]],
                                               partner: ["T2": [], "T3": ["T2", "T1"], "T4": ["T3"]])
        #expect(answered["T2"] == DependencyCheck.Change(dependsOn: [], dropped: ["T1"]))
        #expect(answered["T3"] == DependencyCheck.Change(dependsOn: ["T1", "T2"], dropped: []))
        // T4 needs only T3, which still waits for T1 and T2: nothing changes for it.
        #expect(answered["T4"] == nil)
        // Not answered for T3 or T4: they keep everything they waited for, T1 included, now named directly.
        let unanswered = DependencyCheck.relaxed(tasks, lead: ["T2": []], partner: ["T2": []])
        #expect(unanswered["T2"] == DependencyCheck.Change(dependsOn: [], dropped: ["T1"]))
        #expect(unanswered["T3"] == DependencyCheck.Change(dependsOn: ["T1", "T2"], dropped: []))
        #expect(unanswered["T4"] == nil)   // through T3 it still waits for T1 and T2
        // Whatever changed, no waiting task can start before something it needs has merged.
        for changes in [answered, unanswered] {
            var after = tasks
            for index in after.indices { if let change = changes[after[index].definition.id] { after[index].definition.dependsOn = change.dependsOn } }
            after[1].status = .merged   // T2 merges while T1 still runs
            #expect(!PlanProgress.prerequisitesMerged(after[2], in: after), "T3 started without T1")
            #expect(DependencyCheck.unmet(after[3], in: after) == ["T1", "T3"])
        }
    }

    /// Orbit's chain: T9 waits only for T7. Once T7's candidate passes every check, T9 can start on top of it.
    @Test func aTaskStartsOnTopOfItsOnlyUnfinishedDependencyOnceThatPassed() {
        func passed(_ task: AgentTask, _ status: TaskStatus, commit: String = "c7", checked: String? = "c7") -> AgentTask {
            var task = task
            task.status = status
            task.candidateCommit = commit
            task.verification = checked.map {
                VerificationResult(taskID: task.id, commit: $0, configHash: "h", passed: true, commands: [],
                                   mapd: MapdResult(status: .disabled), startedAt: Date(), finishedAt: Date())
            }
            return task
        }
        let t5 = task("T5", .merged, after: []), t9 = task("T9", after: ["T5", "T7"]), t10 = task("T10", after: ["T9"])
        let inReview = passed(task("T7", after: []), .verifying)
        #expect(PlanLanes.stackBase(t9, in: [t5, inReview, t9])?.definition.id == "T7")
        #expect(PlanLanes.startable([t5, inReview, t9], lanes: 3, running: 1, stacking: true).map(\.definition.id) == ["T9"])
        #expect(PlanLanes.startable([t5, inReview, t9], lanes: 3, running: 1).isEmpty)   // turned off
        #expect(PlanLanes.startable([t5, inReview, t9], lanes: 1, running: 0, stacking: true).isEmpty)   // one at a time
        // Its footprint overlapping the task below doesn't matter: it builds on that work, not beside it.
        var overlapping = t9
        overlapping.definition.changes = ["backend/engines/speech.py"]
        var below = inReview
        below.definition.changes = ["backend/engines/speech.py"]
        #expect(PlanLanes.startable([t5, below, overlapping], lanes: 3, running: 1, stacking: true).count == 1)
        // Codex's catch: the task below goes back for a review round while the one on top waits to merge after it, both
        // changing the same file. The one below must still start, or neither ever moves.
        var backForChanges = below
        backForChanges.status = .queued
        var onTop = passed(overlapping, .readyToMerge, commit: "c9", checked: "c9")
        onTop.stackedOn = "T7"
        #expect(PlanLanes.startable([t5, backForChanges, onTop], lanes: 3, running: 0, stacking: true).map(\.definition.id) == ["T7"])
        // A restart stopped T9 partway on T7's candidate while T7 waits to answer its review: T9 carries on there. A
        // task that never started on it waits, and so does one whose work sits on another commit.
        let waitingSeven = passed(task("T7", after: []), .queued)
        var stopped = t9
        stopped.stackedOn = "T7"
        stopped.baseCommit = "c7"
        #expect(PlanLanes.stackBase(stopped, in: [t5, waitingSeven, stopped])?.definition.id == "T7")
        #expect(PlanLanes.startable([t5, waitingSeven, stopped], lanes: 3, running: 0, stacking: true).map(\.definition.id) == ["T7", "T9"])
        #expect(PlanLanes.stackBase(t9, in: [t5, waitingSeven, t9]) == nil)
        var elsewhere = stopped
        elsewhere.baseCommit = "c6"
        #expect(PlanLanes.stackBase(elsewhere, in: [t5, waitingSeven, elsewhere]) == nil)
        var fixing = waitingSeven
        fixing.status = .running
        fixing.candidateCommit = nil
        #expect(PlanLanes.stackBase(stopped, in: [t5, fixing, stopped]) == nil)
        // Not yet: still running, checks not passed, or checked a different commit than its candidate.
        #expect(PlanLanes.stackBase(t9, in: [t5, task("T7", .running, after: []), t9]) == nil)
        #expect(PlanLanes.stackBase(t9, in: [t5, passed(task("T7", after: []), .verifying, checked: nil), t9]) == nil)
        #expect(PlanLanes.stackBase(t9, in: [t5, passed(task("T7", after: []), .verifying, checked: "old"), t9]) == nil)
        // Never on two unfinished tasks, nor on a task that is itself stacked.
        #expect(PlanLanes.stackBase(t10, in: [t5, inReview, t9, t10]) == nil)
        var stackedNine = passed(t9, .verifying, commit: "c9", checked: "c9")
        stackedNine.stackedOn = "T7"
        #expect(PlanLanes.stackBase(t10, in: [t5, inReview, stackedNine, t10]) == nil)
        #expect(PlanLanes.stackBase(t10, in: [t5, task("T7", .merged, after: []), passed(t9, .readyToMerge, commit: "c9", checked: "c9"), t10])?
            .definition.id == "T9")
        var defaults = Autopilot()
        #expect(defaults.stacks && defaults.mergesOnPass)
        defaults.stacks = false
        defaults.mergesOnPass = false
        let decoded = try? JSONDecoder().decode(Autopilot.self, from: JSONEncoder().encode(defaults))
        #expect(decoded?.stacks == false && decoded?.mergesOnPass == false)
    }

    @Test func whatTheCheckChangedIsKeptWithTheTask() throws {
        var task = task("T17", after: [])
        task.droppedDependencies = ["T7", "T10"]
        task.dependenciesChecked = true
        let decoded = try JSONDecoder().decode(AgentTask.self, from: JSONEncoder().encode(task))
        #expect(decoded.droppedDependencies == ["T7", "T10"] && decoded.dependenciesChecked == true)
        var autopilot = Autopilot()
        #expect(autopilot.unblocks)
        autopilot.unblocks = false
        #expect(try JSONDecoder().decode(Autopilot.self, from: JSONEncoder().encode(autopilot)).unblocks == false)
    }
}

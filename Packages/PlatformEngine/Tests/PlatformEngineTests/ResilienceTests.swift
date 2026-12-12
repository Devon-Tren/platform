import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// A stuck task holds up only what depends on it, your own commits and edits don't break a plan, a failed
/// attempt is repaired rather than redone, and only blocking review issues send work back.
@Suite(.timeLimit(.minutes(2)))
struct ResilienceTests {
    private func task(_ id: String, _ status: TaskStatus, dependsOn: [String]? = nil) -> AgentTask {
        AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["a"],
                                             dependsOn: dependsOn), planID: UUID(), status: status)
    }

    // MARK: Stuck tasks

    @Test func aStuckTaskHoldsUpOnlyItsDependents() {
        let tasks = [task("T1", .merged), task("T2", .failed), task("T3", .queued, dependsOn: ["T2"]), task("T4", .queued, dependsOn: ["T1"])]
        #expect(!PlanProgress.prerequisitesMerged(tasks[2], in: tasks))
        #expect(PlanProgress.prerequisitesMerged(tasks[3], in: tasks))
        #expect(!PlanProgress.isStalled(tasks))            // T4 can still run
        var done = tasks
        done[3].status = .merged
        #expect(PlanProgress.isStalled(done))               // only T3 is left, waiting on T2
        #expect(Engine.stallMessage(done) == "T2 needs you; the plan has merged 2 of 4 tasks. T3 waits on it. Retry from the task page, ask in the chat, or start other work: a new plan can be approved while this one waits.")
        // Plans from before dependencies: every earlier task is a prerequisite, as before.
        let old = [task("T1", .failed), task("T2", .queued)]
        #expect(!PlanProgress.prerequisitesMerged(old[1], in: old) && PlanProgress.isStalled(old))
        // Something running or waiting to merge is not a stall.
        #expect(!PlanProgress.isStalled([task("T1", .failed), task("T2", .running, dependsOn: [])]))
        #expect(!PlanProgress.isStalled([task("T1", .merged), task("T2", .queued)]))
    }

    @Test func plansDeclareWhatEachTaskNeeds() throws {
        let schema = String(decoding: Schemas.taskPlan(agents: ["claude"]), as: UTF8.self)
        #expect(schema.contains("\"dependsOn\""))
        func plan(_ deps: String) -> String {
            #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"a","description":"d","agent":"claude","kind":"docs","dependsOn":[],"acceptanceCriteria":["x"]},{"id":"T2","title":"b","description":"d","agent":"claude","kind":"tests","dependsOn":"#
                + deps + #","acceptanceCriteria":["y"]}]}"#
        }
        let parsed = try PlanValidator.validate(plan(#"["T1","T1"]"#), allowedAgents: ["claude"])
        #expect(parsed.tasks[0].dependsOn == [] && parsed.tasks[1].dependsOn == ["T1"])
        #expect(throws: ValidationError.self) { try PlanValidator.validate(plan(#"["T2"]"#), allowedAgents: ["claude"]) }
        #expect(throws: ValidationError.self) { try PlanValidator.validate(plan(#"["T7"]"#), allowedAgents: ["claude"]) }
        // Older plans without the field still validate, with nil meaning "every earlier task".
        let legacy = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"a","description":"d","agent":"claude","acceptanceCriteria":["x"]}]}"#
        #expect(try PlanValidator.validate(legacy, allowedAgents: ["claude"]).tasks[0].dependsOn == nil)
        let ledger = Ledger(projectID: "t", repositoryPath: "/r", targetBranch: "main")
        #expect(try Prompts.planner(request: "x", ledger: ledger, conversation: [], agents: []).contains("only the tasks that depend on it wait"))
    }

    // MARK: Reviews

    @Test func onlyBlockingIssuesSendWorkBack() throws {
        let review = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":["Usage.swift: in and out are summed"],"followUps":["Recover usage after a crash"]}"#)
        #expect(review.verdict == .requestChanges && review.followUps == ["Recover usage after a crash"])
        // Hardening alone is not a reason to send work back.
        let hardeningOnly = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":[],"followUps":["Recover usage after a crash"]}"#)
        #expect(hardeningOnly.verdict == .approve)
        // The older three-key form still validates.
        #expect(try ReviewValidator.validate(#"{"verdict":"approve","summary":"s","issues":[]}"#).followUps.isEmpty)
        #expect(String(decoding: Schemas.review(), as: UTF8.self).contains("followUps"))
        let task = AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude, acceptanceCriteria: ["a"]), planID: UUID())
        let prompt = Prompts.reviewer(task: task, worker: "Claude Code", report: nil, diffStat: "", diff: "")
        #expect(prompt.contains("Only these send the task back") && prompt.contains("never block it"))
    }

    // MARK: Repairs

    @Test func aRetryRepairsTheFailedWorkOnceThenStartsClean() {
        var failed = AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude, acceptanceCriteria: ["a"]), planID: UUID())
        failed.candidateCommit = "abc"
        failed.attempts = [TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), outcome: .failed)]   // failed verification
        #expect(Engine.repairCandidate(failed, repairs: true) == "abc")
        #expect(Engine.repairCandidate(failed, repairs: false) == nil)
        failed.attempts?[0].repair = true                       // a repair that failed again: start clean
        #expect(Engine.repairCandidate(failed, repairs: true) == nil)
        failed.attempts?[0].repair = nil
        failed.candidateCommit = nil                             // never got as far as a candidate
        #expect(Engine.repairCandidate(failed, repairs: true) == nil)

        // A review round always builds on the work the reviewer read: with repairs off, and round after round.
        var reviewed = failed
        reviewed.candidateCommit = "def"
        reviewed.attempts = [TaskAttempt(number: 1, worker: ModelSelection(provider: .claude), outcome: .changesRequested)]
        #expect(Engine.repairCandidate(reviewed, repairs: false) == "def")
        reviewed.attempts?[0].repair = true
        #expect(Engine.repairCandidate(reviewed, repairs: true) == "def")

        let ledger = Ledger(projectID: "t", repositoryPath: "/r", targetBranch: "main")
        let repair = try! Prompts.worker(task: failed, ledger: ledger, worktree: "/w", baseCommit: "b", retryContext: "Review: in/out summed",
                                         continuing: true)
        #expect(repair.contains("already in this worktree, uncommitted") && repair.contains("do not start over"))
        let fresh = try! Prompts.worker(task: failed, ledger: ledger, worktree: "/w", baseCommit: "b", retryContext: "x")
        #expect(fresh.contains("its changes were discarded"))
    }

    @Test func gitPutsTheFailedWorkBackAndReplaysOnNewCommits() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let git = repo.git
        let base = try await git.head(repo.root)

        // A failed attempt's candidate: one commit on a task branch.
        let first = repo.support.appendingPathComponent("wt1").path
        try await git.addWorktree(repository: repo.root, branch: "platform/task-a", path: first, base: base)
        try repo.write("Sources/A.swift", "let a = 1\n", in: first)
        let candidate = try await git.commitCandidate(worktree: first, message: "attempt 1")
        try await git.pin("refs/platform/repair/a", to: candidate, in: repo.root)
        try await git.removeWorktree(repository: repo.root, path: first)
        try await git.deleteBranch(repository: repo.root, branch: "platform/task-a", force: true)

        // The repair attempt starts with that work in place, uncommitted.
        let second = repo.support.appendingPathComponent("wt2").path
        try await git.addWorktree(repository: repo.root, branch: "platform/task-a", path: second, base: base)
        #expect(try await git.applyUncommitted(candidate, worktree: second))
        let state = try await git.inspect(second)
        #expect(state.head == base && !state.isClean)
        #expect(try String(contentsOfFile: second + "/Sources/A.swift", encoding: .utf8) == "let a = 1\n")
        try await git.pin("refs/platform/repair/a", to: nil, in: repo.root)

        // You commit on main meanwhile; the task's commit is replayed on top of yours.
        try repo.write("NOTES.md", "mine\n")
        try await git.check(["add", "-A"], in: repo.root)
        try await git.check(["commit", "-q", "-m", "my own work"], in: repo.root)
        let yours = try await git.head(repo.root)
        #expect(try await git.isAncestor(base, of: yours, in: repo.root))
        let attempt = try await git.commitCandidate(worktree: second, message: "attempt 2")
        let replayed = try #require(try await git.rebaseCandidate(worktree: second, onto: yours))
        #expect(replayed != attempt)
        #expect(try await git.check(["rev-parse", "\(replayed)^"], in: second).trimmingCharacters(in: .whitespacesAndNewlines) == yours)
        try await git.mergeFastForwardOnly(repository: repo.root, candidate: replayed)
        #expect(try await git.head(repo.root) == replayed)

        // Work that no longer applies leaves the fresh worktree clean, so the attempt starts over.
        let third = repo.support.appendingPathComponent("wt3").path
        try repo.write("Sources/A.swift", "let a = 2\n")
        try await git.check(["add", "-A"], in: repo.root)
        try await git.check(["commit", "-q", "-m", "conflicting"], in: repo.root)
        try repo.write("Sources/A.swift", "let a = 3\n", in: second)
        let conflicting = try await git.commitCandidate(worktree: second, message: "attempt 3")
        try await git.addWorktree(repository: repo.root, branch: "platform/task-b", path: third, base: try await git.head(repo.root))
        #expect(try await !git.applyUncommitted(conflicting, worktree: third))
        #expect(try await git.inspect(third).isClean)
    }

    @Test func yourUncommittedEditsDontBlockPlans() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        try repo.write("README.md", "edited but not committed\n")
        let state = try await repo.git.inspect(repo.root)
        #expect(!state.problems(targetBranch: "main").isEmpty)
        #expect(state.problems(targetBranch: "main", allowUncommitted: true).isEmpty)
        // Being on another branch still matters.
        #expect(!state.problems(targetBranch: "release", allowUncommitted: true).isEmpty)
    }
}

@Suite struct ReviewerPlanContextTests {
    @Test func reviewersSeeLaterTasksSoTheyDontBlockOnPlannedWork() {
        let t1 = TaskDefinition(id: "T1", title: "Store usage", description: "d", agent: .codex, acceptanceCriteria: ["usage saved"])
        let t2 = TaskDefinition(id: "T2", title: "Test accounting", description: "d", agent: .claude, acceptanceCriteria: ["formatter tested"])
        let plan = ApprovedPlan(id: UUID(), plan: TaskPlan(goal: "g", tasks: [t1, t2]), approvedAt: Date(), initialCommit: "a",
                                expectedTargetHead: "a", targetBranch: "main", configHash: "h", ledgerRevision: 0, workerModels: [:], status: .active)
        var ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        ledger.plans = [plan]
        let first = AgentTask(definition: t1, planID: plan.id)
        let last = AgentTask(definition: t2, planID: plan.id)
        #expect(Engine.laterTasks(after: first, in: ledger).map(\.id) == ["T2"])
        #expect(Engine.laterTasks(after: last, in: ledger).isEmpty)

        let prompt = Prompts.reviewer(task: first, worker: "Codex", report: nil, diffStat: "", diff: "",
                                      laterTasks: Engine.laterTasks(after: first, in: ledger))
        #expect(prompt.contains("LATER TASKS IN THIS PLAN"))
        #expect(prompt.contains("- T2 Test accounting: formatter tested"))
        #expect(!Prompts.reviewer(task: last, worker: "Codex", report: nil, diffStat: "", diff: "").contains("LATER TASKS"))
    }
}

@Suite struct RecoveryPlanTests {
    @Test func theDiagnosisEndsWithWhatToDoNext() {
        let text = "**What happened**: the build failed.\n**Why**: a missing module.\n**Next step**: split the task.\nNEXT: replan"
        let parsed = DiagnosisNext.parse(text)
        #expect(parsed.next == .replan)
        #expect(!parsed.text.contains("NEXT:"))
        #expect(parsed.text.hasSuffix("split the task."))
        #expect(DiagnosisNext.parse("x\nNEXT: `retry-with`").next == .retryWith)
        #expect(DiagnosisNext.parse("x\nNext: setup (the test command)").next == .setup)
        #expect(DiagnosisNext.parse("no verdict here").next == nil)
        #expect(DiagnosisNext.parse("x\nNEXT: something else").next == nil)
    }

    @Test func theRecoveryRequestCarriesTheFailureAndTheRest() {
        let plan = UUID()
        func task(_ id: String, _ status: TaskStatus) -> AgentTask {
            var task = AgentTask(definition: TaskDefinition(id: id, title: "title \(id)", description: "do \(id)", agent: .claude,
                                                            acceptanceCriteria: ["\(id) works"]), planID: plan)
            task.status = status
            return task
        }
        let request = Prompts.fixRequest(original: "Add checkout", goal: "Checkout", failed: task("T2", .failed),
                                         failure: "verification failed: tests", diagnosis: "**Why**: the API is missing",
                                         merged: [task("T1", .merged)], unfinished: [task("T3", .queued)])
        #expect(request.contains("T2, \"title T2\", failed"))
        #expect(request.contains("- T2 works"))
        #expect(request.contains("verification failed: tests"))
        #expect(request.contains("the API is missing"))
        #expect(request.contains("ALREADY MERGED (do not redo):\n- T1 title T1"))
        #expect(request.contains("- T3 title T3: do T3"))
        #expect(request.hasSuffix("Add checkout"))
        #expect(Autopilot().fixesFailures)
    }
}

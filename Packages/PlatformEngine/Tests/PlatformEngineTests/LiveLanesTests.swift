import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Two lanes with the real CLIs: Claude Code and Codex each take one independent task at the same time, each is
/// reviewed by the other, and the host merges them one at a time, replaying, re-verifying and re-reviewing a
/// candidate that was checked before the other merged. Then the merged work is checked against the request.
/// Costs real subscription usage, so it only runs when asked, against a disposable Node repository with an
/// `npm test` script that runs `node --test`, a lint script and a committed package-lock.json:
///   PLATFORM_E2E_LANES_REPO=/path/to/disposable/repo swift test --package-path Packages/PlatformEngine --filter LiveLanes
/// The two tests add different files, so they can run one after the other on the same repository.
@Suite(.serialized, .timeLimit(.minutes(40)))
struct LiveLanesTests {
    static let repository = ProcessInfo.processInfo.environment["PLATFORM_E2E_LANES_REPO"]

    struct Module {
        let file: String
        let test: String
        let description: String
        var files: [String] { [file, test] }
    }

    struct Run {
        let repository: String
        let engine: Engine
        let git: GitManager
        let initial: String
        let retries: Int
    }

    private func start(_ repository: String) async throws -> Run {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("platform-lanes-\(UUID().uuidString)")
        print("LANES support directory: \(support.path)")
        let git = GitManager(git: "/usr/bin/git", childPATH: "/usr/bin:/bin")
        let engine = Engine(supportDirectory: support)
        await engine.start()
        try await engine.openRepository(path: repository)
        var config = try #require(await engine.project?.config)
        print("LANES commands: \(config.setupCommands.map(\.displayString)) / \(config.verificationCommands.map(\.displayString))")
        #expect(!config.verificationCommands.isEmpty)
        var autopilot = config.effectiveAutopilot
        autopilot.lanes = 2
        config.autopilot = autopilot
        try await engine.applyConfig(config)
        for provider in [AgentProvider.claude, .codex] {
            let health = await engine.agentHealth(provider)
            #expect(health?.available == true, "\(provider): \(health?.problem ?? "not found")")
        }
        return Run(repository: repository, engine: engine, git: git, initial: try await git.head(repository), retries: autopilot.retries)
    }

    /// T1 goes to Claude Code and T2 to Codex; neither depends on the other and their files don't overlap.
    private func approve(_ run: Run, request: String, claude: Module, codex: Module, mergeWhenReady: Bool) async throws {
        func task(_ id: String, _ title: String, _ module: Module, _ agent: AgentProvider) -> TaskDefinition {
            TaskDefinition(id: id, title: title, description: module.description + " Touch no other files.", agent: agent,
                           acceptanceCriteria: ["The exported functions behave as described", "npm test and npm run lint pass"],
                           dependsOn: [], startHere: module.files)
        }
        let tasks = [task("T1", "Add \(claude.file)", claude, .claude), task("T2", "Add \(codex.file)", codex, .codex)]
        let proposed = ProposedPlan(plan: TaskPlan(goal: request, tasks: tasks), orchestrator: ModelSelection(provider: .claude),
                                    requestText: request,
                                    assignments: ["T1": ModelSelection(provider: .claude), "T2": ModelSelection(provider: .codex)])
        await run.engine.setProposedPlanForTesting(proposed)
        try await run.engine.approvePlan(proposed.id, mergeWhenReady: mergeWhenReady)
    }

    /// Prints each change of the tasks' states and returns the ledger once `done` holds; stops early when a task
    /// is out of retries.
    private func watch(_ run: Run, minutes: Double, _ what: String, sawBothRunning: inout Bool,
                       until done: (Ledger) -> Bool) async throws -> Ledger {
        let deadline = Date().addingTimeInterval(minutes * 60)
        var last = ""
        while Date() < deadline {
            let ledger = try #require(await run.engine.project?.store.ledger)
            let line = ledger.tasks.map { "\($0.definition.id)=\($0.status.rawValue)#\($0.attempt)" }.joined(separator: " ")
            if line != last { print("LANES \(Date()) \(line)"); last = line }
            if ledger.tasks.filter(\.status.isActive).count == 2 { sawBothRunning = true }
            if done(ledger) { return ledger }
            if let stuck = ledger.tasks.first(where: { $0.status == .failed && $0.attempt > run.retries }) {
                Issue.record("\(stuck.definition.id) ran out of retries: \(stuck.failureReason ?? "?")")
                return ledger
            }
            try await Task.sleep(for: .seconds(2))
        }
        Issue.record("Timed out waiting for \(what)")
        return try #require(await run.engine.project?.store.ledger)
    }

    /// The check of the merged work against the request runs after the last merge; waits for its verdict.
    private func resultCheck(_ run: Run, planID: UUID) async throws -> PlanCheck? {
        let deadline = Date().addingTimeInterval(15 * 60)
        while Date() < deadline {
            if let check = await run.engine.project?.store.ledger.plans.first(where: { $0.id == planID })?.resultCheck { return check }
            if await run.engine.chat.contains(where: { $0.text.hasPrefix("The check against your request didn't finish") }) { return nil }
            try await Task.sleep(for: .seconds(2))
        }
        return nil
    }

    private func report(_ run: Run, _ ledger: Ledger) async {
        for task in ledger.tasks {
            let trail = (task.attempts ?? []).map { "\($0.number):\($0.worker.provider)/\($0.worker.model ?? "default")=\($0.outcome.rawValue)" }
            print("LANES \(task.definition.id) status=\(task.status.rawValue) base=\(task.baseCommit?.prefix(8) ?? "-") "
                  + "started=\(task.startedAt.map { "\($0)" } ?? "-") finished=\(task.finishedAt.map { "\($0)" } ?? "-") attempts=\(trail) "
                  + "files=\(task.changedFiles) review=\(task.review.map { "\($0.reviewer.provider) \($0.verdict.rawValue): \($0.summary)" } ?? "none")")
        }
        if let check = ledger.plans.last?.resultCheck {
            print("LANES result check by \(check.reviewer.provider): passed=\(check.passed) \(check.summary) \(check.issues)")
        }
        for message in await run.engine.chat { print("LANES chat[\(message.role.rawValue)]: \(message.text.prefix(500))") }
    }

    /// Both tasks merged, each by its own agent, every file on main, the repository clean.
    private func expectMerged(_ run: Run, _ ledger: Ledger, modules: [Module]) async throws {
        #expect(ledger.plans.last?.status == .completed)
        #expect(ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .merged })
        let byID = Dictionary(uniqueKeysWithValues: ledger.tasks.map { ($0.definition.id, $0) })
        #expect(byID["T1"]?.worker?.provider == .claude && byID["T2"]?.worker?.provider == .codex)
        // Each was reviewed by the other AI.
        #expect(byID["T1"]?.review?.reviewer.provider == .codex && byID["T2"]?.review?.reviewer.provider == .claude)
        let root = try await run.git.inspect(run.repository)
        #expect(root.isClean)
        let merged = ledger.tasks.sorted { ($0.mergedAt ?? .distantFuture) < ($1.mergedAt ?? .distantFuture) }
        #expect(root.head == merged.last?.candidateCommit)
        for file in modules.flatMap(\.files) {
            #expect(FileManager.default.fileExists(atPath: run.repository + "/" + file), "\(file) is missing on main")
        }
    }

    /// Approve once: each task merges as soon as it passes; whichever finishes second is replayed on the first.
    @Test(.enabled(if: repository != nil))
    func claudeAndCodexRunSideBySideAndBothMerge() async throws {
        let run = try await start(try #require(Self.repository))
        let temperature = Module(file: "src/temperature.js", test: "test/temperature.test.js",
                                 description: "Create src/temperature.js exporting celsiusToFahrenheit(c) and fahrenheitToCelsius(f) (numbers in, numbers out). "
                                    + "Add test/temperature.test.js using node:test and node:assert/strict covering freezing, boiling and -40.")
        let words = Module(file: "src/words.js", test: "test/words.test.js",
                           description: "Create src/words.js exporting countWords(text) (0 for blank text; words split on whitespace) and titleCase(text) "
                              + "(first letter of each word upper case, the rest lower case). Add test/words.test.js using node:test and node:assert/strict.")
        try await approve(run, request: "Add two small, independent modules with tests: temperature conversions and word helpers.",
                          claude: temperature, codex: words, mergeWhenReady: true)

        var bothRunning = false
        let ledger = try await watch(run, minutes: 30, "the plan to complete", sawBothRunning: &bothRunning) {
            $0.activePlanID == nil && $0.plans.last?.status == .completed
        }
        let check = try await resultCheck(run, planID: try #require(ledger.plans.last?.id))
        let final = try #require(await run.engine.project?.store.ledger)
        await report(run, final)

        #expect(bothRunning, "the two tasks were never in flight at the same time")
        try await expectMerged(run, final, modules: [temperature, words])
        let merged = final.tasks.sorted { ($0.mergedAt ?? .distantFuture) < ($1.mergedAt ?? .distantFuture) }
        if merged.count == 2 {
            #expect(merged[0].baseCommit == run.initial)
            #expect(merged[1].baseCommit == merged[0].candidateCommit, "the second merge was not replayed on the first")
        }
        #expect(check != nil, "the check against the request did not report")
    }

    /// Both candidates are ready from the same commit before either merges, so the second merge is replayed on the
    /// first by the host, verified again and reviewed again by a real AI with what merged ahead of it.
    @Test(.enabled(if: repository != nil))
    func aCandidateReadyBeforeTheOtherMergedIsReplayedReverifiedAndReReviewed() async throws {
        let run = try await start(try #require(Self.repository))
        let money = Module(file: "src/money.js", test: "test/money.test.js",
                           description: "Create src/money.js exporting formatCents(cents) that returns a dollar string like \"$12.34\" "
                              + "(\"-$0.05\" for -5, \"$0.00\" for 0). Add test/money.test.js using node:test and node:assert/strict.")
        let dates = Module(file: "src/dates.js", test: "test/dates.test.js",
                           description: "Create src/dates.js exporting isLeapYear(year) following the Gregorian rules. "
                              + "Add test/dates.test.js using node:test and node:assert/strict covering 1900, 2000, 2024 and 2023.")
        try await approve(run, request: "Add two small, independent helpers with tests: money formatting and leap years.",
                          claude: money, codex: dates, mergeWhenReady: false)

        var bothRunning = false
        let ready = try await watch(run, minutes: 30, "both candidates", sawBothRunning: &bothRunning) { ledger in
            ledger.tasks.count == 2 && ledger.tasks.allSatisfy { $0.status == .readyToMerge }
        }
        #expect(bothRunning, "the two tasks were never in flight at the same time")
        let t1 = try #require(ready.tasks.first { $0.definition.id == "T1" })
        let t2 = try #require(ready.tasks.first { $0.definition.id == "T2" })
        #expect(t1.baseCommit == run.initial && t2.baseCommit == run.initial)
        let firstReview = t2.review?.summary

        try await run.engine.mergeTask(t1.id)
        try await run.engine.mergeTask(t2.id)
        let ledger = try await watch(run, minutes: 2, "the plan to complete", sawBothRunning: &bothRunning) {
            $0.activePlanID == nil && $0.plans.last?.status == .completed
        }
        let check = try await resultCheck(run, planID: try #require(ledger.plans.last?.id))
        let final = try #require(await run.engine.project?.store.ledger)
        await report(run, final)

        try await expectMerged(run, final, modules: [money, dates])
        let merged = try #require(final.tasks.first { $0.definition.id == "T2" })
        #expect(merged.baseCommit == t1.candidateCommit, "T2 was not replayed on T1")
        #expect(merged.candidateCommit != t2.candidateCommit)
        #expect(merged.review?.summary != firstReview, "T2's review was not redone after the replay")
        let chat = await run.engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("re-reviewed on top of") }, "no re-review message")
        #expect(check != nil, "the check against the request did not report")
    }
}

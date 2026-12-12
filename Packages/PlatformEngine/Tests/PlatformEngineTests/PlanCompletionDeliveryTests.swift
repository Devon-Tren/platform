import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

extension TempRepo {
    /// An engine with this repository open. The config is saved first, so opening doesn't probe the login shell.
    func openEngine(_ config: ProjectConfig? = nil) async throws -> Engine {
        let config = config ?? self.config(verification: [CommandSpec(id: "check", executable: "/usr/bin/true")])
        let paths = ProjectPaths(supportDirectory: support, projectID: ProjectPaths.projectID(forRepositoryRoot: root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)
        let engine = Engine(supportDirectory: support)
        try await engine.openRepository(path: root)
        return engine
    }
}

/// A plan's summary still lands somewhere you'll see it when the chat it came from was deleted while it ran.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct PlanCompletionDeliveryTests {
    private func finishedPlan(threadID: UUID?, in engine: Engine) async throws -> (plan: ApprovedPlan, tasks: [AgentTask], project: Project) {
        let project = try #require(await engine.project)
        var plan = ApprovedPlan(id: UUID(), plan: TaskPlan(goal: "Ship it", tasks: []), approvedAt: Date().addingTimeInterval(-120),
                                initialCommit: "base", expectedTargetHead: "base", targetBranch: "main", configHash: "hash",
                                ledgerRevision: 0, workerModels: [:], status: .active)
        plan.threadID = threadID
        var task = AgentTask(definition: TaskDefinition(id: "T1", title: "Do it", description: "d", agent: .claude, acceptanceCriteria: ["a"]),
                             planID: plan.id, status: .merged)
        task.attempt = 1
        task.attempts = [TaskAttempt(number: 1, worker: ModelSelection(provider: .claude))]
        task.mergedAt = Date()
        let saved = plan, merged = task
        _ = try await project.store.update { ledger in
            ledger.plans.append(saved)
            ledger.tasks.append(merged)
            ledger.activePlanID = saved.id
        }
        return (plan, [task], project)
    }

    private func savedMessages(_ threadID: UUID, _ project: Project) throws -> [ChatMessage] {
        try AtomicJSON.read([ChatMessage].self, from: project.paths.chatMessages(threadID)) ?? []
    }

    @Test func theSummaryGoesToTheChatInFrontWhenThePlansChatWasDeleted() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let engine = try await repo.openEngine()
        try await engine.newChat(folderID: nil)
        let planChat = try #require(await engine.workspace.activeThreadID)
        await engine.appendMessage(ChatMessage(role: .user, text: "Plan it"), to: planChat)
        try await engine.newChat(folderID: nil)
        let other = try #require(await engine.workspace.activeThreadID)
        #expect(other != planChat)

        let (plan, tasks, project) = try await finishedPlan(threadID: planChat, in: engine)
        try await engine.deleteChat(planChat)
        await engine.completePlan(plan, tasks: tasks, in: project)

        let ledger = await project.store.ledger
        let completed = try #require(ledger.plans.first { $0.id == plan.id })
        #expect(completed.status == .completed && ledger.activePlanID == nil)
        #expect(completed.threadID == other && completed.pendingCompletion == nil)
        let summary = try #require(await engine.chat.first { $0.id == plan.id })
        #expect(summary.role == .system && summary.text.contains("Report card"))
        #expect(try savedMessages(other, project).contains { $0.id == plan.id })
        #expect(!FileManager.default.fileExists(atPath: project.paths.chatMessages(planChat).path))
    }

    @Test func withEveryChatDeletedANewChatIsMadeAndSaved() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let engine = try await repo.openEngine()
        for thread in await engine.workspace.threads { try await engine.deleteChat(thread.id) }
        #expect(await engine.workspace.threads.isEmpty)

        let (plan, tasks, project) = try await finishedPlan(threadID: UUID(), in: engine)
        await engine.completePlan(plan, tasks: tasks, in: project)

        let threads = await engine.workspace.threads
        let made = try #require(threads.first)
        #expect(threads.count == 1)
        #expect(try AtomicJSON.read(ChatWorkspace.self, from: project.paths.chatIndex)?.thread(made.id) != nil)
        #expect(try savedMessages(made.id, project).contains { $0.id == plan.id })
        #expect(await project.store.ledger.plans.first { $0.id == plan.id }?.threadID == made.id)
    }

    @Test func aSummaryInterruptedBeforeItsChatWriteIsDeliveredOnReopenToTheChatInFront() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let engine = try await repo.openEngine()
        try await engine.newChat(folderID: nil)
        let front = try #require(await engine.workspace.activeThreadID)
        let project = try #require(await engine.project)
        let planID = UUID()
        let deleted = UUID()
        _ = try await project.store.update { ledger in
            var plan = ApprovedPlan(id: planID, plan: TaskPlan(goal: "Ship it", tasks: []), approvedAt: Date(), initialCommit: "base",
                                    expectedTargetHead: "base", targetBranch: "main", configHash: "hash", ledgerRevision: 0,
                                    workerModels: [:], status: .completed)
            plan.threadID = deleted
            plan.pendingCompletion = "Plan complete: all 1 tasks merged into main."
            ledger.plans.append(plan)
        }
        await engine.recoverPlanCompletion(in: project)

        #expect(await engine.chat.contains { $0.id == planID && $0.text.hasPrefix("Plan complete") })
        #expect(try savedMessages(front, project).contains { $0.id == planID })
        let plan = try #require(await project.store.ledger.plans.first { $0.id == planID })
        #expect(plan.pendingCompletion == nil && plan.threadID == front)
        // Delivering again (another reopen) doesn't post it twice.
        await engine.recoverPlanCompletion(in: project)
        #expect(await engine.chat.filter { $0.id == planID }.count == 1)
    }

    @Test func tasksFromBeforeUsageRecordsGetTheirTokensFromTheirRunFoldersOnOpen() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let engine = try await repo.openEngine()
        let project = try #require(await engine.project)
        let worker = UUID(), reviewer = UUID()
        func save(_ id: UUID, _ role: AgentRole, _ provider: AgentProvider, _ usage: AgentUsage) throws {
            let directory = project.paths.runDirectory(id)
            try AtomicJSON.write(["runID": id.uuidString, "role": role.rawValue, "provider": provider.rawValue],
                                 to: directory.appendingPathComponent("request.json"))
            try AtomicJSON.write(AgentResult(runID: id, exitCode: 0, signal: nil, outcome: .success, usage: usage,
                                             startedAt: Date(), finishedAt: Date()), to: directory.appendingPathComponent("result.json"))
        }
        try save(worker, .worker, .claude, AgentUsage(inputTokens: 1_000, outputTokens: 500, cachedInputTokens: 9_000,
                                                       cacheCreationInputTokens: 2_000, rawJSON: "{}"))
        try save(reviewer, .reviewer, .codex, AgentUsage(inputTokens: 4_000, outputTokens: 300, rawJSON: "{}"))
        var legacy = AgentTask(definition: TaskDefinition(id: "T1", title: "Old", description: "d", agent: .claude, acceptanceCriteria: ["a"]),
                               planID: UUID(), status: .merged)
        legacy.usageHistory = nil
        legacy.attempt = 1
        legacy.runID = worker
        legacy.runIDs = [worker, reviewer]
        let old = legacy
        _ = try await project.store.update { $0.tasks.append(old) }
        #expect(ReportCard.tokens(old) == nil)

        // Reopening the repository fills it in once.
        try await engine.openRepository(path: repo.root)
        let reopened = try #require(await engine.project)
        let filled = try #require(await reopened.store.ledger.task(old.id))
        #expect(filled.usageHistory?.runs.map(\.role) == [.worker, .reviewer])
        #expect(ReportCard.tokens(filled) == 1_000 + 2_000 + 500 + 4_000 + 300)
        let revision = await reopened.store.ledger.revision
        try await engine.openRepository(path: repo.root)
        #expect(await engine.project?.store.ledger.revision == revision)   // nothing left to fill: no write
    }
}

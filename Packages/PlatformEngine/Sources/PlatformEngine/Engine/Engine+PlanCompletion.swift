import Foundation
import PlatformKit

extension Engine {
    func completePlan(_ plan: ApprovedPlan, tasks: [AgentTask], in project: Project) async {
        guard self.project?.store === project.store, completionsInProgress.insert(plan.id).inserted else { return }
        defer { completionsInProgress.remove(plan.id) }

        let accounted = tasks.map { task in
            var task = task
            task.usageHistory = TaskUsageAccounting.history(for: task, paths: project.paths)
            return task
        }
        let card = ReportCard.compute(plans: [plan], tasks: accounted.filter { $0.planID == plan.id })
        let text = PlanCompletionSummary.text(plan: plan, tasks: accounted) + "\n\n" + ReportCard.planLine(card.overall)

        do {
            let threadID = try completionThread(preferring: plan.threadID ?? planThreadID, in: project)
            let completed = try await project.store.update { ledger in
                guard ledger.activePlanID == plan.id else { throw EngineError("The active plan changed before completion was saved.") }
                for task in accounted where ledger.task(task.id)?.usageHistory != task.usageHistory {
                    try ledger.updateTask(task.id) { $0.usageHistory = task.usageHistory }
                }
                try ledger.updatePlan(plan.id) {
                    $0.status = .completed
                    $0.threadID = threadID
                    $0.pendingCompletion = text
                }
                ledger.activePlanID = nil
            }
            guard self.project?.store === project.store, let savedPlan = completed.plans.first(where: { $0.id == plan.id }) else { return }
            _ = await deliverCompletion(savedPlan, in: project)
            await applyPendingFrontEndSetup()
            let latest = await project.store.ledger
            guard self.project?.store === project.store else { return }
            emit(.ledgerUpdated(revision: latest.revision, ledger: latest))
            attention("Plan complete", plan.plan.goal)
            await refreshRepositoryStatus()
        } catch {
            guard self.project?.store === project.store else { return }
            emit(.error(message: "Could not save plan completion: \(error)"))
        }
    }

    /// Tasks finished before per-run usage was recorded get their history from their run folders, once, so the
    /// report card and plan summaries count their tokens. Nothing that is running is touched.
    func backfillUsageHistory(in project: Project) async {
        let ledger = await project.store.ledger
        let missing = ledger.tasks.filter { $0.usageHistory == nil && [.merged, .failed].contains($0.status) && activeRuns[$0.id] == nil }
        guard !missing.isEmpty, self.project?.store === project.store else { return }
        let filled = missing.map { ($0.id, TaskUsageAccounting.history(for: $0, paths: project.paths)) }
        _ = try? await updateLedger { ledger in
            for (id, history) in filled where ledger.task(id)?.usageHistory == nil {
                try ledger.updateTask(id) { $0.usageHistory = history }
            }
        }
    }

    /// Finish an interrupted final merge or replay a notice whose chat write was interrupted.
    /// A repository reopening never starts queued work here.
    func recoverPlanCompletion(in project: Project) async {
        let ledger = await project.store.ledger
        guard self.project?.store === project.store else { return }
        for plan in ledger.plans where plan.pendingCompletion != nil {
            guard self.project?.store === project.store else { return }
            guard completionsInProgress.insert(plan.id).inserted else { continue }
            defer { completionsInProgress.remove(plan.id) }
            if let delivered = await deliverCompletion(plan, in: project), self.project?.store === project.store {
                emit(.ledgerUpdated(revision: delivered.revision, ledger: delivered))
            }
        }
        guard let plan = ledger.activePlan else { return }
        let tasks = ledger.tasks(inPlan: plan.id)
        if !tasks.isEmpty, tasks.allSatisfy({ $0.status == .merged }) {
            await completePlan(plan, tasks: tasks, in: project)
        }
    }

    /// The plan's own chat when it still exists, else the active chat (created and saved if needed).
    private func completionThread(preferring preferred: UUID?, in project: Project) throws -> UUID {
        if let preferred, workspace.thread(preferred) != nil { return preferred }
        let fallback = try ensureActiveThread()
        let saved = try AtomicJSON.read(ChatWorkspace.self, from: project.paths.chatIndex)
        if saved?.thread(fallback.id) == nil { try AtomicJSON.write(workspace, to: project.paths.chatIndex) }
        return fallback.id
    }

    private func deliverCompletion(_ plan: ApprovedPlan, in project: Project) async -> Ledger? {
        guard self.project?.store === project.store, let text = plan.pendingCompletion else { return nil }
        do {
            // The plan's chat may have been deleted while it ran: the summary then goes to the chat in front.
            let threadID = try completionThread(preferring: plan.threadID, in: project)
            let message = ChatMessage(id: plan.id, role: .system, text: text)
            try persistCompletionMessage(message, threadID: threadID, paths: project.paths)
            return try await project.store.update { ledger in
                try ledger.updatePlan(plan.id) {
                    $0.pendingCompletion = nil
                    $0.threadID = threadID
                }
            }
        } catch {
            if self.project?.store === project.store {
                emit(.error(message: "Could not finish delivering the plan summary: \(error)"))
            }
            return nil
        }
    }
}

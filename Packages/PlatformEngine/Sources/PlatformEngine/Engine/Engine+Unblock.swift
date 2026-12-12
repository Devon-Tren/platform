import Foundation
import PlatformKit

/// Unblocking waiting work (`Autopilot.unblock`): when a lane would sit idle because every queued task waits on
/// unfinished work, the lead and a second AI of another kind each read the code, read-only, and say what each waiting
/// task really needs. A task stops waiting for another only when neither says it needs it; it never waits for more
/// than before, and the tasks themselves don't change. What starts early is verified, reviewed and replayed on the
/// latest commit like any task before it merges.
extension Engine {
    /// Starts the check when a lane is free and some waiting task hasn't been asked about yet. True while one runs.
    @discardableResult
    func unblockIfIdle(_ tasks: [AgentTask], plan: ApprovedPlan, project: Project) -> Bool {
        if unblocking != nil { return true }
        guard lanes > 1, activeRuns.count < lanes, project.config.effectiveAutopilot.unblocks,
              (unblockFailures[plan.id] ?? 0) < 2 else { return false }
        let fresh = DependencyCheck.waiting(tasks).filter { $0.dependenciesChecked != true }
        guard !fresh.isEmpty else { return false }
        unblocking = Task {
            await self.unblockWaiting(plan.id)
            await self.unblockFinished(cancelled: Task.isCancelled)
        }
        return true
    }

    /// A check stopped with its plan schedules nothing: the plan is being aborted or Platform is quitting.
    private func unblockFinished(cancelled: Bool) async {
        unblocking = nil
        guard !cancelled else { return }
        await scheduleNext(userInitiated: false)
    }

    /// Who reads the waiting tasks: the lead (the orchestrator), and a teammate of another kind. Nil without two.
    func unblockPair(plan: ApprovedPlan, config: ProjectConfig) -> (lead: ModelSelection, partner: ModelSelection)? {
        let leads = [config.orchestrator, plan.orchestrator].compactMap { $0 }.filter { isUsable($0.provider) }
        guard var lead = leads.first else { return nil }
        if lead.effort == nil { lead.effort = "high" }
        let team = planThreadID.flatMap { workspace.thread($0)?.participants } ?? []
        guard let partner = checker(avoiding: lead.provider, preferring: team), partner.provider != lead.provider else { return nil }
        return (resolved(lead), partner)
    }

    func unblockWaiting(_ planID: UUID) async {
        guard let project else { return }
        let ledger = await project.store.ledger
        guard let plan = ledger.activePlan, plan.id == planID else { return }
        let tasks = ledger.tasks(inPlan: planID)
        let asked = DependencyCheck.waiting(tasks).filter { $0.dependenciesChecked != true }
        guard !asked.isEmpty else { return }
        guard let pair = unblockPair(plan: plan, config: project.config),
              let lead = speaker(for: pair.lead), let partner = speaker(for: pair.partner) else {
            // One AI alone doesn't change the plan's order.
            if await !markChecked(asked.map(\.id)) { unblockFailures[planID, default: 0] += 1 }
            return
        }
        let root = project.repositoryRoot
        let ids = DependencyCheck.waiting(tasks).map(\.definition.id)
        Log.scheduler.notice("dependency check: \(ids.joined(separator: ", "), privacy: .public) by \(pair.lead.provider.rawValue, privacy: .public) and \(pair.partner.provider.rawValue, privacy: .public)")
        async let first = readNeeds(by: lead, plan: plan, tasks: tasks, ids: ids, root: root, project: project)
        async let second = readNeeds(by: partner, plan: plan, tasks: tasks, ids: ids, root: root, project: project)
        let (a, b) = await (first, second)
        guard !Task.isCancelled else { return }
        guard let a, let b else {
            unblockFailures[planID, default: 0] += 1
            let who = [a == nil ? describe(pair.lead) : nil, b == nil ? describe(pair.partner) : nil].compactMap { $0 }
            Log.scheduler.notice("dependency check didn't finish (\(who.joined(separator: ", "), privacy: .public))")
            return
        }
        // What merged or changed while they read: only what still holds is applied.
        let now = await project.store.ledger.tasks(inPlan: planID)
        let changes = DependencyCheck.relaxed(now, lead: a.needs, partner: b.needs)
        let checked = Set(asked.map(\.id))
        do {
            try await updateLedger { ledger in
                guard ledger.activePlanID == planID else { throw CancellationError() }
                for task in now where checked.contains(task.id) || changes[task.definition.id] != nil {
                    try ledger.updateTask(task.id) { task in
                        task.dependenciesChecked = true
                        guard task.status == .queued, let change = changes[task.definition.id] else { return }
                        task.definition.dependsOn = change.dependsOn
                        if !change.dropped.isEmpty { task.droppedDependencies = (task.droppedDependencies ?? []) + change.dropped }
                    }
                }
            }
        } catch {
            // Not saved (the plan stopped, or the disk): asked again at most once more, never in a loop.
            unblockFailures[planID, default: 0] += 1
            return
        }
        postSystemMessage(Self.unblockText(now, changes: changes, lead: (describe(pair.lead), a), partner: (describe(pair.partner), b)))
    }

    private func markChecked(_ taskIDs: [UUID]) async -> Bool {
        (try? await updateLedger { ledger in
            for id in taskIDs { try ledger.updateTask(id) { $0.dependenciesChecked = true } }
        }) != nil
    }

    private func readNeeds(by reader: ChatSpeaker, plan: ApprovedPlan, tasks: [AgentTask], ids: [String], root: String,
                           project: Project) async -> (needs: [String: Set<String>], why: [String: String])? {
        let extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: root, for: reader.selection.provider))
        let runID = UUID()
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: reader.adapter, executable: reader.executable, role: .reviewer,
            model: reader.selection.model, effort: reader.selection.effort,
            prompt: Prompts.dependencyCheck(plan: plan.plan, tasks: tasks, root: root, extras: extras),
            schema: Schemas.dependencyCheck(ids: ids), cwd: root, environment: childEnvironment(),
            // Reading every waiting task takes longer than drafting a reply; lanes are idle meanwhile, nothing waits on it.
            timeout: .seconds(project.config.plannerTimeoutSeconds * 2), runDirectory: project.paths.runDirectory(runID),
            cliVersion: reader.version, capabilities: RunCapabilities()
        )) { event in
            await self.emit(.agentEvent(taskID: nil, event))
        }
        guard result.outcome == .success else { return nil }
        return try? DependencyCheck.parse(result.structuredOutputJSON ?? result.finalText ?? "", tasks: tasks)
    }

    typealias Reading = (needs: [String: Set<String>], why: [String: String])

    /// What the plan's chat is told: what starts sooner and why, and where the two disagreed.
    static func unblockText(_ tasks: [AgentTask], changes: [String: DependencyCheck.Change],
                            lead: (name: String, reading: Reading), partner: (name: String, reading: Reading)) -> String {
        let waiting = DependencyCheck.waiting(tasks)
        let header = "\(lead.name) and \(partner.name) each read the code for the \(waiting.count) waiting task\(waiting.count == 1 ? "" : "s")"
        let order = tasks.map(\.definition.id)
        var lines: [String] = []
        for id in order {
            guard let change = changes[id], !change.dropped.isEmpty else { continue }
            let still = change.dependsOn.filter { dep in tasks.first { $0.definition.id == dep }?.status != .merged }
            let why = lead.reading.why[id] ?? partner.reading.why[id]
            let waitsNow = still.isEmpty ? "starts as soon as a lane is free" : "waits only for \(still.joined(separator: ", "))"
            lines.append("- \(id) no longer waits for \(change.dropped.joined(separator: ", ")), \(waitsNow)" + (why.map { ": \($0)" } ?? "."))
        }
        // Where one said a task could start and the other kept it waiting.
        var split: [String] = []
        for task in waiting where changes[task.definition.id]?.dropped.isEmpty != false {
            let id = task.definition.id
            let unmet = Set(DependencyCheck.unmet(task, in: tasks))
            guard let a = lead.reading.needs[id], let b = partner.reading.needs[id] else { continue }
            let leadDrops = unmet.subtracting(a), partnerDrops = unmet.subtracting(b)
            guard !leadDrops.isEmpty || !partnerDrops.isEmpty else { continue }   // both kept it waiting
            let (sooner, drops, keeper, needs, reason) = leadDrops.count >= partnerDrops.count
                ? (lead.name, leadDrops, partner.name, b, partner.reading.why[id])
                : (partner.name, partnerDrops, lead.name, a, lead.reading.why[id])
            let order = tasks.map(\.definition.id)
            func list(_ ids: Set<String>) -> String { order.filter(ids.contains).joined(separator: ", ") }
            split.append("- \(id): \(sooner) says it doesn't need \(list(drops)); \(keeper) says it needs \(list(needs))" + (reason.map { ": \($0)" } ?? "."))
        }
        var text = header + "."
        if !lines.isEmpty {
            text += " Both agree \(lines.count == 1 ? "this one doesn't" : "these don't") need what \(lines.count == 1 ? "it was" : "they were") waiting for:\n"
                + lines.joined(separator: "\n")
                + "\nEach is still verified, reviewed, and replayed on the latest commit before it merges."
        }
        if !split.isEmpty {
            text += "\n\nThey disagreed on \(split.count == 1 ? "one" : "these"), so \(split.count == 1 ? "it keeps" : "they keep") waiting:\n"
                + split.prefix(5).joined(separator: "\n")
        }
        let rest = waiting.count - lines.count - split.count
        if rest > 0 {
            text += (lines.isEmpty && split.isEmpty ? " " : "\n\n")
                + (lines.isEmpty && split.isEmpty ? (rest == 1 ? "It builds" : "Each builds") : "The other \(rest == 1 ? "one builds" : "\(rest) build")")
                + " on work that isn't merged yet, so \(rest == 1 ? "it keeps" : "they keep") waiting."
        }
        return text
    }
}

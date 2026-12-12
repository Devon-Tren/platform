import Foundation
import PlatformKit

/// Everything drafting one plan needs, captured before the runs start.
struct PlanDraft: Sendable {
    let text: String
    let planner: ChatSpeaker
    /// The chat's other AIs: preferred as the plan's checker.
    let team: [ModelSelection]
    let history: [ChatMessage]
    let ledger: Ledger
    let available: [AgentHealth]
    let context: String?
    let extras: PromptExtras
    let root: String
    let timeout: Int
    let threadID: UUID
    let environment: [String: String]
    let paths: ProjectPaths
}

/// The judgment a careful lead adds around the work: a second AI checks each plan before the user sees it
/// (and the planner fixes what it finds), routing follows each AI's record in this repository, and a
/// finished plan is checked against the user's own words, with a follow-up plan drafted for anything missed.
/// All of it is read-only; nothing here runs or merges work without the user's approval.
extension Engine {
    // MARK: - Who checks

    func speaker(for selection: ModelSelection) -> ChatSpeaker? {
        guard let adapter = AgentAdapters.adapter(for: selection.provider),
              let health = agentHealth(selection.provider), health.available, let executable = health.executablePath else { return nil }
        return ChatSpeaker(selection: resolved(selection), adapter: adapter, executable: executable, version: health.version)
    }

    /// A different AI from the author when there is one: the chat's own AIs first, then the orchestrator,
    /// then the architecture route, then anything installed.
    func checker(avoiding author: AgentProvider?, preferring team: [ModelSelection]) -> ModelSelection? {
        let config = project?.config
        let architecture = config?.routing?.route(for: .architecture)
        var candidates = team
        candidates += [config?.orchestrator, architecture?.worker, architecture?.fallback].compactMap { $0 }
        candidates += status.agents.filter { $0.available && $0.hasAdapter }.map { ModelSelection(provider: $0.provider) }
        candidates = candidates.filter { isUsable($0.provider) }
        guard var pick = candidates.first(where: { $0.provider != author }) ?? candidates.first else { return nil }
        if pick.effort == nil { pick.effort = "high" }
        return resolved(pick)
    }

    // MARK: - Routing that learns

    /// Who runs a task: its route, adjusted by this repository's record when learning is on; the route's
    /// fallback when its AI can't run; else the planner's pick. When it is decided again as the task starts
    /// (`startingWorker`), usage and the record are as they are then.
    func routedAssignment(for definition: TaskDefinition, config: ProjectConfig, history: [AgentTask]) -> LearnedRouting.Choice {
        let choice = learnedAssignment(for: definition, config: config, history: history)
        guard config.effectiveAutopilot.balancesQuota else { return choice }
        return roomierWorker(than: choice.selection, route: config.routing?.route(for: definition.kind), config: config,
                             history: history) ?? choice
    }

    /// Another AI for work `current` shouldn't start: `current` is at its usage limit, or (unless `onlyAtLimit`) its fullest
    /// window would likely pass `QuotaPolicy.divertAt` before a task here is done (`QuotaPolicy.startReason`). The route's
    /// other AI first, then any other that can work, at the route's effort or the current one: nothing is lowered. Nil
    /// when it stays, including when the others are just as tight.
    func roomierWorker(than current: ModelSelection, route: WorkRoute?, config: ProjectConfig, history: [AgentTask],
                       onlyAtLimit: Bool = false, now: Date = Date()) -> LearnedRouting.Choice? {
        var others = [route?.fallback, route?.worker].compactMap { $0 }
        others += status.agents.filter { $0.available && $0.hasAdapter }
            .map { ModelSelection(provider: $0.provider, model: config.workerModels[$0.provider.rawValue], effort: current.effort ?? "high") }
        let typical = typicalUse(current.provider, history: history)
        var seen = Set<AgentProvider>()
        for other in others where other.provider != current.provider && seen.insert(other.provider).inserted && takesTasks(other.provider) {
            let pick = resolved(other)
            if let reason = QuotaPolicy.startReason(quota(current.provider, now: now), typical: typical, to: quota(other.provider, now: now),
                                                    otherTypical: typicalUse(other.provider, history: history), otherName: describe(pick),
                                                    onlyAtLimit: onlyAtLimit, now: now) {
                return LearnedRouting.Choice(selection: pick, reason: reason)
            }
        }
        return nil
    }

    /// What a task here typically takes of `provider`'s usage windows, from its newest measured attempts.
    func typicalUse(_ provider: AgentProvider, history: [AgentTask]) -> [String: Double] {
        let measured = history.flatMap { $0.attempts ?? [] }
            .filter { $0.worker.provider == provider && $0.quotaUsed != nil }
            .sorted { $0.startedAt > $1.startedAt }
        return QuotaPolicy.typicalUse(measured.compactMap(\.quotaUsed))
    }

    /// Who runs this attempt, decided as it starts rather than when the plan was approved: usage and this repository's
    /// record change while a plan runs. A first attempt you didn't assign is routed again; then any attempt moves off an
    /// AI at its usage limit, or (with Autopilot's quota balancing) one that would likely run out before the task is
    /// done, to an AI with room. The AI that wrote a change keeps answering its review and continuing a run that was
    /// interrupted, and an AI you picked on the plan card moves only when it is at its limit. Nil when `planned` stays.
    func startingWorker(for task: AgentTask, planned: ModelSelection, config: ProjectConfig, history: [AgentTask],
                        now: Date = Date()) -> LearnedRouting.Choice? {
        guard !Self.staysWithAuthor(task) else { return nil }
        let picked = task.workerPicked == true
        var choice = LearnedRouting.Choice(selection: planned)
        if !picked, (task.attempts ?? []).allSatisfy(\.promptNotBuilt) {   // no AI has run it yet
            let routed = learnedAssignment(for: task.definition, config: config, history: history)
            if !Self.sameWorker(routed.selection, planned) { choice = routed }
            if config.effectiveAutopilot.sharesWork,
               let shared = sharedWorker(for: task, chosen: choice.selection, config: config, history: history, now: now) {
                choice = shared
            }
        }
        let balancing = config.effectiveAutopilot.balancesQuota && !picked
        if let roomier = roomierWorker(than: choice.selection, route: config.routing?.route(for: task.definition.kind), config: config,
                                       history: history, onlyAtLimit: !balancing, now: now) {
            choice = roomier
        }
        return Self.sameWorker(choice.selection, planned) ? nil : choice
    }

    /// Another AI, when the work should be shared (`WorkSharing`): the route's second AI when the routed one is busy and
    /// the second free, or ahead by `WorkSharing.lead` of this plan's tasks; else, when both are working, a free AI that
    /// takes tasks (Kimi Code, an agent you added). Only from the route's own worker (a record that already moved the
    /// work stays), only to an AI that is usable with room for the task, and never at a lower effort.
    func sharedWorker(for task: AgentTask, chosen: ModelSelection, config: ProjectConfig, history: [AgentTask],
                      now: Date = Date()) -> LearnedRouting.Choice? {
        guard let route = config.routing?.route(for: task.definition.kind), chosen.provider == route.worker.provider else { return nil }
        if let other = route.fallback, other.provider != chosen.provider, takesTasks(other.provider), hasRoom(other, besides: chosen, config: config, history: history, now: now),
           let reason = WorkSharing.reason(for: task, worker: chosen.provider, other: other.provider, tasks: history, starting: startingOn) {
            return LearnedRouting.Choice(selection: resolved(WorkSharing.selection(other, notBelow: chosen)), reason: reason)
        }
        let routeAIs = [route.worker.provider] + [route.fallback?.provider].compactMap { $0 }.filter { takesTasks($0) }
        for helper in status.agents where helper.takesTasks && !routeAIs.contains(helper.provider) && takesTasks(helper.provider) {
            let pick = ModelSelection(provider: helper.provider, model: config.workerModels[helper.provider.rawValue], effort: chosen.effort)
            guard hasRoom(pick, besides: chosen, config: config, history: history, now: now),
                  let reason = WorkSharing.helperReason(for: task, route: routeAIs, helper: helper.provider, tasks: history,
                                                        starting: startingOn) else { continue }
            return LearnedRouting.Choice(selection: resolved(pick), reason: reason)
        }
        return nil
    }

    /// Whether `other` has room for a task here: quota balancing wouldn't move it straight back to `current`.
    private func hasRoom(_ other: ModelSelection, besides current: ModelSelection, config: ProjectConfig, history: [AgentTask], now: Date) -> Bool {
        QuotaPolicy.startReason(quota(other.provider, now: now), typical: typicalUse(other.provider, history: history),
                                to: quota(current.provider, now: now), otherTypical: typicalUse(current.provider, history: history),
                                otherName: describe(current), onlyAtLimit: !config.effectiveAutopilot.balancesQuota, now: now) == nil
    }

    /// Attempts that stay with the AI that made the work: answering its review (a review round, or a fix that failed its
    /// checks being repaired) and continuing a run that something outside the work stopped, even after a run that
    /// continued it was refused for a usage limit (`lastRun`).
    static func staysWithAuthor(_ task: AgentTask) -> Bool {
        task.review?.verdict == .requestChanges || task.answering != nil || lastRun(task)?.interruption != nil
    }

    static func sameWorker(_ a: ModelSelection, _ b: ModelSelection) -> Bool {
        a.provider == b.provider && a.model == b.model
    }

    private func learnedAssignment(for definition: TaskDefinition, config: ProjectConfig, history: [AgentTask]) -> LearnedRouting.Choice {
        if let route = config.routing?.route(for: definition.kind) {
            if takesTasks(route.worker.provider) {
                guard config.effectiveAutopilot.routingLearns, let kind = definition.kind else {
                    return LearnedRouting.Choice(selection: resolved(route.worker))
                }
                let usable = Set(status.agents.filter(\.takesTasks).map(\.provider))
                let names = Dictionary(uniqueKeysWithValues: ([route.worker] + [route.fallback].compactMap { $0 })
                    .map { (TrackRecords.key($0), describe(ModelSelection(provider: $0.provider, model: $0.model))) })
                let choice = LearnedRouting.choose(route: route, kind: kind, tasks: history, isUsable: { usable.contains($0) },
                                                   describe: { names[TrackRecords.key($0)] ?? $0.provider.displayName })
                return LearnedRouting.Choice(selection: resolved(choice.selection), reason: choice.reason)
            }
            if let fallback = route.fallback, takesTasks(fallback.provider) {
                return LearnedRouting.Choice(selection: resolved(fallback))
            }
        }
        return LearnedRouting.Choice(selection: ModelSelection(provider: definition.agent, model: config.workerModels[definition.agent.rawValue]))
    }

    func routePlan(_ plan: TaskPlan, config: ProjectConfig, history: [AgentTask]) -> (routed: [String: ModelSelection], notes: [String: String]) {
        var routed: [String: ModelSelection] = [:]
        var notes: [String: String] = [:]
        for definition in plan.tasks {
            let choice = routedAssignment(for: definition, config: config, history: history)
            routed[definition.id] = choice.selection
            if let reason = choice.reason { notes[definition.id] = reason }
        }
        return (routed, notes)
    }

    // MARK: - Drafting a plan: draft, check, revise

    func draftPlan(_ draft: PlanDraft) async {
        let threadID = draft.threadID
        let basePrompt: String
        do {
            basePrompt = try Prompts.planner(request: draft.text, ledger: draft.ledger, conversation: draft.history,
                                             agents: draft.available, context: draft.context, extras: draft.extras)
        } catch {
            postSystemMessage("\(error)", threadID: threadID)
            return
        }
        await setReplying(draft.planner.selection.provider)
        guard var plan = await runPlanner(draft, prompt: basePrompt) else { return }

        var check: PlanCheck?
        if project?.config.effectiveAutopilot.plansChecked == true, !Task.isCancelled,
           let selection = checker(avoiding: draft.planner.selection.provider, preferring: draft.team),
           let reviewer = speaker(for: selection) {
            await setReplying(reviewer.selection.provider, note: "Checking the plan")
            check = await checkPlan(plan, draft: draft, reviewer: reviewer)
            if let found = check, !found.passed, !found.issues.isEmpty, !Task.isCancelled {
                await setReplying(draft.planner.selection.provider, note: "Fixing what the check found")
                let prompt = basePrompt + Prompts.planRevision(draft: plan, issues: found.issues, reviewer: describe(found.reviewer))
                if let revised = await runPlanner(draft, prompt: prompt, quiet: true) {
                    plan = revised
                    check?.revised = true
                } else {
                    check?.revised = false
                }
            }
        }
        guard !Task.isCancelled else {
            postSystemMessage("Stopped.", threadID: threadID)
            return
        }
        proposePlan(plan, draft: draft, check: check)
    }

    /// One planner run. Nil when it failed or its plan was rejected; unless `quiet`, the chat says why.
    private func runPlanner(_ draft: PlanDraft, prompt: String, quiet: Bool = false) async -> TaskPlan? {
        let planner = draft.planner
        let name = planner.selection.provider.displayName
        let runID = UUID()
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: planner.adapter, executable: planner.executable, role: .planner,
            model: planner.selection.model, effort: planner.selection.effort, prompt: prompt,
            schema: Schemas.taskPlan(agents: draft.available.map(\.provider.rawValue)),
            cwd: draft.root, environment: draft.environment, timeout: .seconds(draft.timeout),
            runDirectory: draft.paths.runDirectory(runID), cliVersion: planner.version
        )) { event in
            await self.forwardOrchestratorEvent(event, planning: true)
        }
        guard result.outcome == .success else {
            guard !quiet || result.outcome == .cancelled else { return nil }
            switch result.outcome {
            case .cancelled: postSystemMessage("Stopped.", threadID: draft.threadID)
            case .timeout: postSystemMessage("\(name) timed out. \(result.error ?? "")", threadID: draft.threadID)
            default: postSystemMessage("\(name) failed: \(result.error ?? "unknown error")", threadID: draft.threadID)
            }
            return nil
        }
        do {
            return try PlanValidator.validate(result.structuredOutputJSON ?? "", allowedAgents: Set(draft.available.map(\.provider.rawValue)))
        } catch {
            if !quiet {
                postSystemMessage("\(name) returned a plan that was rejected:\n\(error)\nNothing was run. Ask again, or rephrase the request.",
                                  threadID: draft.threadID)
            }
            return nil
        }
    }

    /// A second AI reads the draft. Nil when it couldn't finish; the plan is then shown unchecked.
    private func checkPlan(_ plan: TaskPlan, draft: PlanDraft, reviewer: ChatSpeaker) async -> PlanCheck? {
        let lineup: String? = project.map { project in
            let routing = routePlan(plan, config: project.config, history: draft.ledger.tasks)
            return plan.tasks.map { task in
                "- \(task.id) (\(task.kind?.rawValue ?? "no kind")) → \(routing.routed[task.id].map(describe) ?? task.agent.displayName)"
            }.joined(separator: "\n")
        }
        let extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: draft.root, for: reviewer.selection.provider))
        let prompt = Prompts.planCheck(request: draft.text, plan: plan, planner: describe(draft.planner.selection),
                                       conversation: draft.history, routing: lineup, extras: extras)
        let runID = UUID()
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: reviewer.adapter, executable: reviewer.executable, role: .reviewer,
            model: reviewer.selection.model, effort: reviewer.selection.effort, prompt: prompt, schema: Schemas.verdict(),
            cwd: draft.root, environment: draft.environment, timeout: .seconds(draft.timeout),
            runDirectory: draft.paths.runDirectory(runID), cliVersion: reviewer.version
        )) { event in
            await self.emit(.agentEvent(taskID: nil, event))
        }
        guard result.outcome == .success,
              let parsed = try? ReviewValidator.validate(result.structuredOutputJSON ?? result.finalText ?? "") else { return nil }
        return PlanCheck(reviewer: reviewer.selection, passed: parsed.verdict == .approve,
                         summary: parsed.summary, issues: parsed.verdict == .approve ? [] : parsed.issues)
    }

    private func proposePlan(_ plan: TaskPlan, draft: PlanDraft, check: PlanCheck?) {
        let routing = project.map { routePlan(plan, config: $0.config, history: draft.ledger.tasks) }
        let proposed = ProposedPlan(plan: plan, orchestrator: draft.planner.selection, requestText: draft.text, threadID: draft.threadID,
                                    routed: routing?.routed, routingNotes: routing?.notes.isEmpty == false ? routing?.notes : nil,
                                    check: check)
        setProposedPlan(proposed, threadID: draft.threadID)
        emit(.planProposed(proposed))
        let reply = ChatMessage(role: .assistant, text: Self.proposalText(plan: plan, check: check, notes: routing?.notes ?? [:], describe: describe),
                                provider: draft.planner.selection.provider)
        appendChat(reply, threadID: draft.threadID)
        attention("Plan ready for review", plan.goal)
    }

    /// A small job from a chat reply (`SmallJob`): a one-task plan, checked like any plan and routed by this repository's
    /// record, shown for approval without a separate planning round. Nothing runs until the user approves it.
    func proposeJob(_ json: String, from selection: ModelSelection, request: String, threadID: UUID) async {
        guard let project else { return }
        let ledger = await project.store.ledger
        if let active = ledger.activePlan, !PlanProgress.isStalled(ledger.tasks(inPlan: active.id)) { return }
        // The task's AI before routing: the one that described it if it can work, else the first that can.
        let workers = status.agents.filter(\.canWork).map(\.provider)
        guard let agent = workers.contains(selection.provider) ? selection.provider : workers.first else { return }
        let plan: TaskPlan
        do {
            plan = try SmallJob.plan(json, agent: agent)
        } catch {
            postSystemMessage("\(selection.provider.displayName) described a job Platform couldn't use:\n\(error)\nAsk again, or ask for a plan.",
                              threadID: threadID)
            return
        }
        let routing = routePlan(plan, config: project.config, history: ledger.tasks)
        let author = AgentAdapters.adapter(for: selection.provider) != nil ? selection : ModelSelection(provider: agent)
        var proposed = ProposedPlan(plan: plan, orchestrator: author, requestText: request, threadID: threadID,
                                    routed: routing.routed, routingNotes: routing.notes.isEmpty ? nil : routing.notes)
        proposed.smallJob = true
        setProposedPlan(proposed, threadID: threadID)
        emit(.planProposed(proposed))
        attention("Small job ready for review", plan.goal)
    }

    /// The planner's message under the plan card: what was proposed, what the check changed, what routing learned.
    static func proposalText(plan: TaskPlan, check: PlanCheck?, notes: [String: String], describe: (ModelSelection) -> String) -> String {
        var text = "Proposed a plan with \(plan.tasks.count) task\(plan.tasks.count == 1 ? "" : "s"): \(plan.goal)"
        func bullets(_ issues: [String]) -> String {
            issues.prefix(5).map { "- " + ($0.count > 300 ? String($0.prefix(300)) + "…" : $0) }.joined(separator: "\n")
        }
        if let check {
            let who = describe(check.reviewer)
            if check.passed {
                text += "\n\nChecked by \(who): no problems found."
            } else if check.revised == true {
                text += "\n\n\(who) checked the first draft and found \(check.issues.count) problem\(check.issues.count == 1 ? "" : "s"). This version fixes \(check.issues.count == 1 ? "it" : "them"):\n" + bullets(check.issues)
            } else if !check.issues.isEmpty {
                text += "\n\n\(who) raised \(check.issues.count == 1 ? "this point" : "these points") and the revision didn't come through, so read them before approving:\n" + bullets(check.issues)
            }
        }
        let learned = plan.tasks.compactMap { task in notes[task.id].map { "- \(task.id): \($0)" } }
        if !learned.isEmpty {
            text += "\n\nRouted by this repository's record:\n" + learned.joined(separator: "\n")
        }
        return text
    }

    // MARK: - The finished work against the request

    /// Runs as the orchestrator's work, so the chat shows it and nothing else starts meanwhile.
    func startResultCheck(_ planID: UUID) {
        guard project?.config.effectiveAutopilot.resultsChecked == true, orchestratorTask == nil else { return }
        let threadID = planThreadID
        orchestratorTask = Task {
            let gaps = await self.checkResult(planID)
            await self.orchestratorFinished()
            guard let gaps, !gaps.isEmpty, !Task.isCancelled else { return }
            await self.draftFollowUp(planID: planID, gaps: gaps, threadID: threadID)
        }
    }

    /// The gaps found, or nil when the check could not run.
    func checkResult(_ planID: UUID) async -> [String]? {
        guard let project else { return nil }
        let ledger = await project.store.ledger
        guard let plan = ledger.plans.first(where: { $0.id == planID }), let request = plan.requestText, !request.isEmpty else { return nil }
        let team = planThreadID.flatMap { workspace.thread($0)?.participants } ?? []
        guard let selection = checker(avoiding: plan.orchestrator?.provider, preferring: team), let reviewer = speaker(for: selection) else {
            return nil
        }
        let root = project.repositoryRoot
        guard let head = (try? await project.git.inspect(root))?.head, head != plan.initialCommit,
              let diff = try? await project.git.diff(repository: root, taskID: planID, base: plan.initialCommit, candidate: head) else {
            return nil
        }
        status.replyingThreadID = planThreadID
        let concerns = Self.openConcerns(ledger.tasks(inPlan: planID))
        await setReplying(selection.provider, note: concerns.isEmpty ? "Checking the result against your request"
                          : "Checking the result against your request and \(concerns.count) open review concern\(concerns.count == 1 ? "" : "s")")
        let extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: root, for: selection.provider))
        let runID = UUID()
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: reviewer.adapter, executable: reviewer.executable, role: .reviewer,
            model: reviewer.selection.model, effort: reviewer.selection.effort,
            prompt: Prompts.resultCheck(request: request, plan: plan.plan, targetBranch: plan.targetBranch,
                                        diffStat: diff.stat, diff: diff.unified, openConcerns: concerns, extras: extras),
            schema: Schemas.verdict(), cwd: root, environment: childEnvironment(),
            timeout: .seconds(project.config.plannerTimeoutSeconds * 2), runDirectory: project.paths.runDirectory(runID),
            cliVersion: reviewer.version
        )) { event in
            await self.emit(.agentEvent(taskID: nil, event))
        }
        guard result.outcome == .success,
              let parsed = try? ReviewValidator.validate(result.structuredOutputJSON ?? result.finalText ?? "") else {
            if result.outcome != .cancelled {
                postSystemMessage("The check against your request didn't finish (\(result.error ?? result.outcome.rawValue)). The plan's own checks all passed.")
            }
            return nil
        }
        let gaps = parsed.verdict == .approve ? [] : parsed.issues
        let check = PlanCheck(reviewer: reviewer.selection, passed: gaps.isEmpty, summary: parsed.summary, issues: gaps)
        _ = try? await updateLedger { ledger in try ledger.updatePlan(planID) { $0.resultCheck = check } }
        postSystemMessage(Self.resultText(check, describe: describe))
        if !gaps.isEmpty { attention("Something you asked for is missing", gaps[0]) }
        return gaps
    }

    /// Blocking review issues still open on the plan's merged tasks: their review rounds ran out and they merged as they
    /// were (`Autopilot.mergeOnPass`), or they merged unreviewed while answering a review. "T4 I2: …", oldest task first.
    static func openConcerns(_ tasks: [AgentTask]) -> [String] {
        let list = tasks.filter { $0.status == .merged }.flatMap { task -> [String] in
            let open: [ReviewIssue]
            if let review = task.review {
                open = review.verdict == .requestChanges ? review.tracked : []
            } else {
                open = task.answering?.tracked ?? []
            }
            return open.map { issue in
                let text = issue.text.count > 700 ? String(issue.text.prefix(700)) + "…" : issue.text
                return "\(task.definition.id) \(issue.id): \(text)"
            }
        }
        return Array(list.prefix(40))
    }

    static func resultText(_ check: PlanCheck, describe: (ModelSelection) -> String) -> String {
        let who = describe(check.reviewer)
        guard !check.passed else { return "Checked against your request by \(who): everything you asked for is in. \(check.summary)" }
        let list = check.issues.prefix(8).map { "- " + ($0.count > 400 ? String($0.prefix(400)) + "…" : $0) }.joined(separator: "\n")
        return "\(who) checked the merged work against your request and found \(check.issues.count) gap\(check.issues.count == 1 ? "" : "s"):\n\(list)"
    }

    /// Drafts a plan for what the result check found missing. It waits for the user's approval like any plan.
    func draftFollowUp(planID: UUID, gaps: [String], threadID: UUID?) async {
        guard let project, let plan = await project.store.ledger.plans.first(where: { $0.id == planID }),
              let request = plan.requestText else { return }
        guard let threadID, workspace.activeThreadID == threadID else {
            postSystemMessage("Open this chat and ask for a plan for the gaps when you're ready.", threadID: threadID)
            return
        }
        postSystemMessage("Drafting a plan for the gaps. Nothing runs until you approve it.", threadID: threadID)
        do {
            try await startOrchestrator(text: Prompts.followUpRequest(original: request, gaps: gaps), planning: true, quiet: true)
        } catch {
            postSystemMessage("Couldn't draft the follow-up plan: \(error)", threadID: threadID)
        }
    }

    // MARK: - Reading a failure before the user has to

    /// Read-only, in the background: the plan's lead (else another AI) explains a failure that stopped the plan.
    func startDiagnosis(_ taskID: UUID) {
        Task { await self.diagnose(taskID) }
    }

    func diagnose(_ taskID: UUID) async {
        guard let project, let task = await project.store.ledger.task(taskID), task.status == .failed else { return }
        let ledger = await project.store.ledger
        let plan = ledger.plans.first { $0.id == task.planID }
        let team = planThreadID.flatMap { workspace.thread($0)?.participants } ?? []
        let lead = plan?.orchestrator.flatMap { isUsable($0.provider) ? resolved($0) : nil }
        guard let selection = lead ?? checker(avoiding: nil, preferring: team), let reader = speaker(for: selection) else { return }
        let failure = retryContext(for: task) ?? task.failureReason ?? "unknown"
        let attempts = (task.attempts ?? []).map { attempt in
            "attempt \(attempt.number) by \(describe(attempt.worker)): \(attempt.outcome.rawValue)\(attempt.note.map { " (\($0))" } ?? "")"
        }
        let worktree = task.worktreePath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        let extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: project.repositoryRoot, for: selection.provider))
        let runID = UUID()
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: reader.adapter, executable: reader.executable, role: .reviewer,
            model: reader.selection.model, effort: reader.selection.effort,
            prompt: Prompts.diagnosis(task: task, attempts: attempts, failure: failure, worktree: worktree, extras: extras),
            schema: nil, cwd: project.repositoryRoot, environment: childEnvironment(),
            timeout: .seconds(project.config.plannerTimeoutSeconds), runDirectory: project.paths.runDirectory(runID),
            cliVersion: reader.version
        )) { event in
            await self.emit(.agentEvent(taskID: taskID, event))
        }
        // Stay quiet if the user already acted on the task (retried, discarded, aborted) meanwhile.
        guard result.outcome == .success, let raw = result.finalText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              await project.store.ledger.task(taskID)?.status == .failed else { return }
        let (next, text) = DiagnosisNext.parse(raw)
        let replan = next == .replan && project.config.effectiveAutopilot.fixesFailures && plan != nil
        let heading = replan ? "**\(task.definition.id) needs a different approach.**" : "**\(task.definition.id) needs you.**"
        appendChat(ChatMessage(role: .assistant, text: "\(heading) \(describe(reader.selection))'s read of the failure:\n\n" + text,
                               provider: reader.selection.provider), threadID: planThreadID)
        guard replan, let plan else { return }
        pendingFixPlans[plan.id] = (taskID, text)
        await draftFixPlanIfStalled(plan.id)
    }

    /// Once a stuck plan has nothing else to run: the lead drafts the way forward (the failed part done another way,
    /// the unfinished tasks carried over). Like any plan it waits for approval; approving it sets the stuck plan
    /// aside and keeps what it merged.
    func draftFixPlanIfStalled(_ planID: UUID) async {
        guard let project, let pending = pendingFixPlans[planID] else { return }
        let ledger = await project.store.ledger
        guard let plan = ledger.activePlan, plan.id == planID else {
            pendingFixPlans[planID] = nil
            return
        }
        let tasks = ledger.tasks(inPlan: planID)
        guard let failed = tasks.first(where: { $0.id == pending.taskID }), failed.status == .failed else {
            pendingFixPlans[planID] = nil   // retried or discarded meanwhile
            return
        }
        // Wait while other tasks can still run, or the chat is busy, or a plan is already waiting for review.
        guard PlanProgress.isStalled(tasks), orchestratorTask == nil, proposedPlan == nil else { return }
        pendingFixPlans[planID] = nil
        let threadID = plan.threadID ?? planThreadID
        guard let threadID, workspace.activeThreadID == threadID else {
            postSystemMessage("\(failed.definition.id) needs a different approach. Open this chat and ask for a plan to recover it when you're ready.",
                              threadID: threadID)
            return
        }
        postSystemMessage("Drafting a plan that gets \(failed.definition.id) done another way and carries over the rest. Nothing runs until you approve it; approving it sets the stuck plan aside and keeps everything it merged.",
                          threadID: threadID)
        let request = Prompts.fixRequest(
            original: plan.requestText, goal: plan.plan.goal, failed: failed,
            failure: retryContext(for: failed) ?? failed.failureReason ?? "unknown", diagnosis: pending.diagnosis,
            merged: tasks.filter { $0.status == .merged },
            unfinished: tasks.filter { $0.status == .queued || ($0.status == .failed && $0.id != failed.id) })
        do { try await startOrchestrator(text: request, planning: true, quiet: true) } catch {
            postSystemMessage("Couldn't draft the recovery plan: \(error)", threadID: threadID)
        }
    }
}

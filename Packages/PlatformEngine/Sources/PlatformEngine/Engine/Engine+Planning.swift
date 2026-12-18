import Foundation
import PlatformKit

extension Engine {
    // MARK: - Chat and planning

    /// `quiet`: the orchestrator decided to plan after answering, so the request is already in the chat.
    /// `leadOnly`: only the chat's first AI answers (handing back the results of commands it asked for).
    func startOrchestrator(text rawText: String, planning: Bool, quiet: Bool = false, leadOnly: Bool = false) async throws {
        // With no repository open this is a general chat: no ledger, no plans, an empty scratch folder.
        let project = self.project
        let general = project == nil
        if general, planning { throw EngineError("Open a repository to plan work. General chats can only talk.") }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw EngineError("Type a message first.") }
        guard orchestratorTask == nil else { throw EngineError("The orchestrator is still working on the previous message.") }

        let thread = try ensureActiveThread()
        let defaultSpeaker = project?.config.orchestrator ?? generalDefaultParticipant()
        var participants = thread.participants.isEmpty ? [defaultSpeaker] : thread.participants
        // A plan has one author: the chat's first AI that can write plans.
        if planning {
            participants = [participants.first { agentHealth($0.provider)?.canLead == true } ?? participants[0]]
        } else if leadOnly {
            participants = Array(participants.prefix(1))
        }

        var speakers: [ChatSpeaker] = []
        var unusable: [String] = []
        await recheckIfUnusable(participants.map(\.provider))
        for selection in participants {
            // Planning needs an AI that can lead; answering only needs one that can chat.
            guard let adapter = planning ? AgentAdapters.leadAdapter(for: selection.provider, profiles: agentProfiles) : AgentAdapters.chatAdapter(for: selection.provider, profiles: agentProfiles) else {
                unusable.append("\(selection.provider.displayName) (\(planning ? "Platform can't run it" : "no adapter"))")
                continue
            }
            guard let health = agentHealth(selection.provider), health.available, let executable = health.executablePath else {
                unusable.append("\(selection.provider.displayName) (\(agentHealth(selection.provider)?.problem ?? "not found"))")
                continue
            }
            speakers.append(ChatSpeaker(selection: resolved(selection), adapter: adapter, executable: executable, version: health.version))
        }
        guard !speakers.isEmpty else {
            throw EngineError("No AI in this chat can answer: \(unusable.joined(separator: ", ")). Pick another in the composer.")
        }
        let ledger = await project?.store.ledger ?? Ledger(projectID: "general", repositoryPath: "", targetBranch: "")
        // A plan that is stuck waiting on you doesn't block new work; one that is still running does.
        if planning, let active = ledger.activePlan, !PlanProgress.isStalled(ledger.tasks(inPlan: active.id)) {
            throw EngineError("A plan is already running. Wait for it, or abort it, before generating another.")
        }

        let history = chat
        // Agents a plan may give tasks to: every one that can take a task now.
        let available = status.agents.filter(\.takesTasks)
        let context = chatContext(for: thread)
        let names = speakers.map(\.selection.provider.displayName)
        let root: String
        if let project { root = project.repositoryRoot } else { root = await generalScratchDirectory().path }
        var extrasByProvider: [AgentProvider: PromptExtras] = [:]
        let terminal = planning ? nil : await terminalPromptBlock()
        // A small job can become a one-task plan when a plan could start now.
        let canPlan = !general && (ledger.activePlan.map { PlanProgress.isStalled(ledger.tasks(inPlan: $0.id)) } ?? true)
        let offersJobs = !planning && canPlan && status.agents.contains(where: \.takesTasks)
        for speaker in speakers where !general {
            var extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: root, for: speaker.selection.provider))
            if let config = project?.config {
                extras.lessons = lessonsBlock(ledger, config: config)
                extras.terminal = terminal
                if offersJobs { extras.jobs = Prompts.smallJobs }
                if !planning, config.verificationCommands.isEmpty { extras.gettingStarted = PromptExtras.noChecksYet }
                if planning {
                    extras.routing = routingBlock(config)
                    extras.trackRecord = trackRecordBlock(ledger)
                }
            }
            extrasByProvider[speaker.selection.provider] = extras
        }
        // Fail before anything is posted when the context is over budget.
        do {
            let extras = extrasByProvider[speakers[0].selection.provider] ?? PromptExtras()
            _ = planning
                ? try Prompts.planner(request: text, ledger: ledger, conversation: history, agents: available, context: context, extras: extras)
                : try Prompts.chat(message: text, ledger: ledger, conversation: history, speaker: names[0], others: [], roundReplies: [],
                                   context: context, extras: extras, general: general)
        } catch {
            throw EngineError("\(error)")
        }

        let threadID = thread.id
        if !quiet {
            appendChat(ChatMessage(role: .user, text: planning ? "Plan: \(text)" : text), threadID: threadID)
            commandRounds[threadID] = 0
        }
        if !unusable.isEmpty {
            postSystemMessage("Skipped: \(unusable.joined(separator: ", ")).", threadID: threadID)
        }
        if planning, proposedPlan != nil {
            setProposedPlan(nil)
            emit(.planProposed(nil))
        }

        orchestratorIsPlanning = planning
        status.replyingThreadID = threadID
        let timeout = project?.config.plannerTimeoutSeconds ?? 600
        let merge = thread.mergeAnswers == true
        let paths = chatPaths
        let environment = childEnvironment()
        // Several AIs, orchestrated: the first decides whom to ask, gathers their input and answers once.
        if !planning, speakers.count > 1, thread.effectiveReplyMode == .orchestrated {
            let run = OrchestratedChat(
                text: text, lead: speakers[0], team: Array(speakers.dropFirst()), history: history, ledger: ledger,
                context: context, extras: extrasByProvider, general: general, root: root, timeout: timeout,
                threadID: threadID, environment: environment, paths: paths,
                canPlan: canPlan,
                roster: teamRoster(lead: speakers[0].selection, team: speakers.dropFirst().map(\.selection), ledger: general ? nil : ledger)
            )
            orchestratorTask = Task {
                let wantsPlan = await self.runOrchestrated(run)
                await self.orchestratorFinished()
                if wantsPlan, !Task.isCancelled {
                    do { try await self.startOrchestrator(text: text, planning: true, quiet: true) }
                    catch { self.postSystemMessage("Couldn't draft the plan: \(error)", threadID: threadID) }
                }
            }
            await updatePowerAndActivity()
            return
        }
        // A plan: drafted by the chat's first AI, checked by another, revised, then shown for approval.
        if planning {
            let lead = speakers[0]
            let draft = PlanDraft(
                text: text, planner: lead, team: thread.participants.filter { $0.provider != lead.selection.provider },
                history: history, ledger: ledger, available: available, context: context,
                extras: extrasByProvider[lead.selection.provider] ?? PromptExtras(), root: root, timeout: timeout,
                threadID: threadID, environment: environment, paths: paths
            )
            orchestratorTask = Task {
                await self.draftPlan(draft)
                await self.orchestratorFinished()
            }
            await updatePowerAndActivity()
            return
        }
        orchestratorTask = Task {
            var replies: [ChatMessage] = []
            var job: (json: String, selection: ModelSelection)?
            for (position, speaker) in speakers.enumerated() {
                if Task.isCancelled { break }
                let prompt: String
                let extras = extrasByProvider[speaker.selection.provider] ?? PromptExtras()
                do {
                    prompt = try Prompts.chat(message: text, ledger: ledger, conversation: history,
                                              speaker: names[position], others: names.enumerated().filter { $0.offset != position }.map(\.element),
                                              roundReplies: replies, context: context, extras: extras, general: general)
                } catch {
                    self.postSystemMessage("\(error)", threadID: threadID)
                    break
                }
                let runID = UUID()
                let request = AgentRunRequest(
                    runID: runID, adapter: speaker.adapter, executable: speaker.executable, role: .chat,
                    model: speaker.selection.model, effort: speaker.selection.effort, prompt: prompt, schema: nil,
                    cwd: root, environment: environment,
                    timeout: .seconds(timeout),
                    runDirectory: paths.runDirectory(runID), cliVersion: speaker.version
                )
                await self.setReplying(speaker.selection.provider)
                let result = await runAgent(request) { event in
                    await self.forwardOrchestratorEvent(event, planning: false)
                }
                if let (reply, asked) = self.handleChatResult(result, selection: speaker.selection, threadID: threadID) {
                    replies.append(reply)
                    if job == nil, let asked { job = (asked, speaker.selection) }
                }
                if result.outcome == .cancelled { break }
            }
            if !Task.isCancelled { self.handleCommandAsks(in: replies, threadID: threadID) }
            if !Task.isCancelled, offersJobs, let job { await self.proposeJob(job.json, from: job.selection, request: text, threadID: threadID) }
            // The merger: the orchestrator folds every answer into one recommendation.
            if merge, replies.count > 1, !Task.isCancelled, let lead = speakers.first {
                let runID = UUID()
                await self.setReplying(lead.selection.provider)
                let result = await runAgent(AgentRunRequest(
                    runID: runID, adapter: lead.adapter, executable: lead.executable, role: .chat,
                    model: lead.selection.model, effort: lead.selection.effort,
                    prompt: Prompts.merge(message: text, replies: replies, speaker: names[0]), schema: nil,
                    cwd: root, environment: environment, timeout: .seconds(timeout),
                    runDirectory: paths.runDirectory(runID), cliVersion: lead.version
                )) { event in
                    await self.forwardOrchestratorEvent(event, planning: false)
                }
                if result.outcome == .success, let merged = result.finalText, !merged.isEmpty {
                    self.appendChat(ChatMessage(role: .assistant, text: "**Merged answer**\n\n" + merged, provider: lead.selection.provider),
                                          threadID: threadID)
                }
            }
            await self.orchestratorFinished()
        }
        await updatePowerAndActivity()
    }

    func setReplying(_ provider: AgentProvider, note: String? = nil) async {
        status.replyingProvider = provider
        status.replyingNote = note
        await updatePowerAndActivity()
    }

    func forwardOrchestratorEvent(_ event: AgentEvent, planning: Bool) {
        emit(.agentEvent(taskID: nil, event))
        // Planner output is JSON for the host, not prose for the user.
        guard !planning else { return }
        switch event.kind {
        case .textDelta(let text): emit(.chatDelta(runID: event.runID, text: text))
        default: break
        }
    }

    func orchestratorFinished() async {
        orchestratorTask = nil
        status.replyingThreadID = nil
        status.replyingProvider = nil
        status.replyingNote = nil
        await updatePowerAndActivity()
    }

    /// Posts a chat reply, or why there is none. Returns the assistant's reply, if there was one, and the small job it
    /// proposed (its block is taken out of the text: the plan card shows it).
    private func handleChatResult(_ result: AgentResult, selection: ModelSelection, threadID: UUID) -> (ChatMessage, job: String?)? {
        let name = selection.provider.displayName
        guard result.outcome == .success else {
            switch result.outcome {
            case .cancelled: postSystemMessage("Stopped.", threadID: threadID)
            case .timeout: postSystemMessage("\(name) timed out. \(result.error ?? "")", threadID: threadID)
            default: postSystemMessage("\(name) failed: \(result.error ?? "unknown error")", threadID: threadID)
            }
            return nil
        }
        let (text, job) = SmallJob.extract(result.finalText ?? "")
        let reply = ChatMessage(role: .assistant, text: text, provider: selection.provider)
        appendChat(reply, threadID: threadID)
        return (reply, job)
    }

    // MARK: - Approval

    func rejectPlan(_ planID: UUID) throws {
        guard proposedPlan?.id == planID else { throw EngineError("That plan is no longer the proposed plan.") }
        let threadID = proposedPlanThreadID
        setProposedPlan(nil)
        emit(.planProposed(nil))
        postSystemMessage("Plan rejected.", threadID: threadID)
    }

    /// The user picks who runs one task of the proposed plan, on its card, before approving.
    func setPlanWorker(_ planID: UUID, taskID: String, worker: ModelSelection?) async throws {
        if let worker { await recheckIfUnusable([worker.provider], usable: \.takesTasks) }
        guard var proposed = proposedPlan, proposed.id == planID else { throw EngineError("That plan is no longer the proposed plan.") }
        guard proposed.plan.tasks.contains(where: { $0.id == taskID }) else { throw EngineError("The plan has no task \(taskID).") }
        if let worker {
            guard AgentAdapters.workerAdapter(for: worker.provider, profiles: agentProfiles) != nil, agentHealth(worker.provider)?.takesTasks == true else {
                throw EngineError("\(worker.provider.displayName) is not usable: \(agentHealth(worker.provider)?.problem ?? "not found").")
            }
        }
        var assignments = proposed.assignments ?? [:]
        assignments[taskID] = worker
        proposed.assignments = assignments.isEmpty ? nil : assignments
        setProposedPlan(proposed, threadID: proposedPlanThreadID)
        emit(.planProposed(proposed))
    }

    /// SPEC §4 rules 3–6. Approval binds the plan to HEAD, the worker models and the config hash.
    /// With `mergeWhenReady` the user approves once: every task that passes is merged and the next one starts.
    func approvePlan(_ planID: UUID, mergeWhenReady: Bool = false) async throws {
        let project = try requireProject()
        guard let proposed = proposedPlan, proposed.id == planID else { throw EngineError("That plan is no longer the proposed plan.") }
        let ledger = await project.store.ledger
        // A stalled plan is set aside by approving a new one; a running one has to finish or be aborted first.
        let setAside = ledger.activePlan
        if let setAside, !PlanProgress.isStalled(ledger.tasks(inPlan: setAside.id)) {
            throw EngineError("Another plan is still running. Wait for it, or abort it, first.")
        }
        guard journalProblem == nil else { throw EngineError(journalProblem ?? "") }
        guard !project.config.verificationCommands.isEmpty else {
            throw EngineError("Configure at least one verification command first (Settings → Commands).")
        }
        let assignments = proposed.plan.tasks.map { definition in
            proposed.assignments?[definition.id].map(resolved)
                ?? proposed.routed?[definition.id].map(resolved)
                ?? assignment(for: definition, config: project.config)
        }
        await recheckIfUnusable(Array(Set(assignments.map(\.provider))), usable: \.takesTasks)
        for provider in Set(assignments.map(\.provider)).sorted() {
            guard agentHealth(provider)?.takesTasks == true, AgentAdapters.workerAdapter(for: provider, profiles: agentProfiles) != nil else {
                throw EngineError("\(provider.displayName) is not usable: \(agentHealth(provider)?.problem ?? "not found").")
            }
        }
        let state: RepositoryState
        do { state = try await project.git.inspect(project.repositoryRoot) } catch { throw EngineError("\(error)") }
        let problems = state.problems(targetBranch: project.config.targetBranch, allowUncommitted: true)
        guard problems.isEmpty, let head = state.head else {
            throw EngineError("The repository is not ready: \(problems.joined(separator: " "))")
        }

        guard self.project?.store === project.store else { throw EngineError("The open repository changed before approval.") }
        let threadID = try proposed.threadID ?? proposedPlanThreadID ?? ensureActiveThread().id
        var draft = ApprovedPlan(
            id: proposed.id, plan: proposed.plan, approvedAt: AtomicJSON.ledgerTimestamp(), initialCommit: head, expectedTargetHead: head,
            targetBranch: project.config.targetBranch, configHash: ConfigHash.compute(project.config),
            ledgerRevision: ledger.revision, workerModels: project.config.workerModels, status: .active,
            mergeWhenReady: mergeWhenReady, threadID: threadID, requestText: proposed.requestText,
            orchestrator: proposed.orchestrator
        )
        draft.planCheck = proposed.check
        draft.picksRecorded = true
        let approved = draft
        let tasks = zip(proposed.plan.tasks, assignments).map { definition, worker in
            var task = AgentTask(definition: definition, planID: approved.id, model: worker.model)
            task.worker = worker
            if proposed.assignments?[definition.id] != nil { task.workerPicked = true }
            return task
        }
        try await updateLedger { ledger in
            if let setAside {
                for index in ledger.tasks.indices where ledger.tasks[index].planID == setAside.id && ledger.tasks[index].status == .queued {
                    ledger.tasks[index].status = .failed
                    ledger.tasks[index].failureReason = "Set aside: a newer plan was approved while this one waited."
                    ledger.tasks[index].finishedAt = Date()
                }
                try ledger.updatePlan(setAside.id) { $0.status = .aborted }
            }
            ledger.plans.append(approved)
            ledger.tasks.append(contentsOf: tasks)
            ledger.activePlanID = approved.id
            if !ledger.goals.contains(approved.plan.goal) { ledger.goals.append(approved.plan.goal) }
        }
        if let setAside {
            let unfinished = ledger.tasks(inPlan: setAside.id).filter { $0.status != .merged }.map(\.definition.id)
            postSystemMessage("Set aside the paused plan \"\(setAside.plan.goal)\": \(unfinished.joined(separator: ", ")) unfinished. Its merged work stays; failed tasks keep their worktrees until you discard them.")
        }
        planThreadID = approved.threadID
        setProposedPlan(nil)
        emit(.planProposed(nil))
        let lineup = tasks.map { "\($0.definition.id) → \(describe($0.assignee))" }.joined(separator: "\n")
        var flow = mergeWhenReady
            ? "They run one after another; each one that passes the checks and its review is merged, then the next starts."
            : "They run one after another; each waits for you to merge it before the next starts."
        if lanes > 1 {
            flow = "Up to \(lanes) run at once when they don't depend on each other and change different files, each in its own worktree; "
                + (mergeWhenReady ? "each one that passes the checks and its review is merged, one at a time, re-verified on the latest commit first."
                   : "each waits for you to merge it, and merges one at a time, re-verified on the latest commit first.")
        }
        postSystemMessage("Plan approved. \(tasks.count) task\(tasks.count == 1 ? "" : "s") queued. \(flow)\n\(lineup)")
        await scheduleNext(userInitiated: true)
    }

    func abortPlan(_ planID: UUID) async throws {
        let project = try requireProject()
        guard await project.store.ledger.activePlanID == planID else { throw EngineError("That plan is not active.") }
        guard !merging else { throw EngineError("A merge is in progress.") }
        if let check = unblocking {
            check.cancel()
            await check.value
        }
        // A scheduling pass already underway can still start a task while these stop: stop those too.
        while !activeRuns.isEmpty {
            let runs = Array(activeRuns.values)
            for run in runs { run.cancel() }
            for run in runs { await run.value }
        }
        try await updateLedger { ledger in
            guard ledger.activePlanID == planID else { throw EngineError("That plan is not active.") }
            for index in ledger.tasks.indices where ledger.tasks[index].planID == planID {
                if [.queued, .readyToMerge, .running, .verifying].contains(ledger.tasks[index].status) {
                    ledger.tasks[index].status = .failed
                    ledger.tasks[index].failureReason = "Plan aborted."
                    ledger.tasks[index].finishedAt = Date()
                }
            }
            try ledger.updatePlan(planID) { $0.status = .aborted }
            ledger.activePlanID = nil
        }
        postSystemMessage("Plan aborted. Merged work stays merged; unmerged worktrees are kept until you discard them.")
        await updatePowerAndActivity()
        await refreshRepositoryStatus()
    }
}

extension Engine {
    /// Sets the plan waiting for approval and keeps it in the project's folder, so it survives quitting, updating
    /// or switching repositories until it is approved, rejected or replaced.
    func setProposedPlan(_ plan: ProposedPlan?, threadID: UUID? = nil) {
        proposedPlan = plan
        proposedPlanThreadID = plan == nil ? nil : threadID ?? plan?.threadID
        guard let url = project?.paths.proposedPlan else { return }
        if let plan {
            try? AtomicJSON.write(plan, to: url)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The saved plan of a repository being opened, unless it was approved meanwhile or can't be read.
    func restoreProposedPlan(paths: ProjectPaths, ledger: Ledger) {
        guard let data = try? Data(contentsOf: paths.proposedPlan) else { return }
        guard let plan = try? AtomicJSON.decoder().decode(ProposedPlan.self, from: data),
              !ledger.plans.contains(where: { $0.id == plan.id }) else {
            try? FileManager.default.removeItem(at: paths.proposedPlan)
            return
        }
        proposedPlan = plan
        proposedPlanThreadID = plan.threadID
    }
}

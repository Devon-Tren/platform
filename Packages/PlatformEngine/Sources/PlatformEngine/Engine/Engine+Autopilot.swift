import Foundation
import PlatformKit

/// The engine's own judgment between the user's approvals: which AI gets which kind of work, what
/// happens when an attempt fails, a second AI's review of every verified change, and what the
/// repository has taught it so far. None of it can merge: the user still decides that.
extension Engine {
    // MARK: - Selections

    /// Can plan, review and be consulted now: every CLI Platform can run (Kimi Code and agents you added run in
    /// `AgentSandbox`, which in those roles lets them write nothing of the repository).
    func isUsable(_ provider: AgentProvider) -> Bool {
        AgentAdapters.leadAdapter(for: provider, profiles: agentProfiles) != nil && agentHealth(provider)?.canLead == true
            && !isQuotaBlocked(provider)
    }

    /// Can be given a task now: every CLI Platform can run (Kimi Code and agents you added run sandboxed to the task's
    /// worktree, `AgentSandbox`).
    func takesTasks(_ provider: AgentProvider) -> Bool {
        AgentAdapters.workerAdapter(for: provider, profiles: agentProfiles) != nil && agentHealth(provider)?.takesTasks == true
            && !isQuotaBlocked(provider)
    }

    /// The selection with its effort checked against what that CLI and model accept.
    func resolved(_ selection: ModelSelection) -> ModelSelection {
        var result = selection
        result.effort = Effort.clamp(selection.effort, to: agentHealth(selection.provider)?.efforts(for: selection.model) ?? [])
        return result
    }

    /// "Claude Code · Opus · high effort".
    func describe(_ selection: ModelSelection) -> String {
        var parts = [selection.provider.displayName]
        if let model = selection.model {
            parts.append(agentHealth(selection.provider)?.models.first { $0.id == model }?.name ?? model)
        }
        if let effort = selection.effort { parts.append("\(Effort.label(effort).lowercased()) effort") }
        return parts.joined(separator: " · ")
    }

    /// Fills in the recommended routing the first time a repository is opened with agents to route to.
    func ensureRouting() async {
        guard var config = project?.config, config.routing == nil else { return }
        let recommended = WorkRouting.recommended(agents: status.agents)
        guard !recommended.routes.isEmpty else { return }
        config.routing = recommended
        try? await applyConfig(config)
    }

    /// Who runs a task, from its route alone (no track record): see `routedAssignment`.
    func assignment(for definition: TaskDefinition, config: ProjectConfig) -> ModelSelection {
        routedAssignment(for: definition, config: config, history: []).selection
    }

    /// Attempts that don't use up a retry: stopped by a usage limit or by a check that fails on the base too, and review
    /// rounds (a review asking for changes is part of the work, not a failure).
    static func uncountedAttempts(_ task: AgentTask) -> Int {
        (task.attempts ?? []).filter { !$0.countsAgainstWorker || $0.outcome == .changesRequested }.count
    }

    /// Review rounds: when the reviewer asks for changes, the AI that wrote the change fixes what it found, on its own work,
    /// and the reviewer reads it again. At most this many per task; after that, or with automatic retries off, it's yours.
    static let reviewRounds = 2

    /// The last attempt that ran: a run refused for a usage limit never did (its work, review and instructions are handed
    /// on to the run that replaces it), nor did one whose prompt couldn't be built.
    static func lastRun(_ task: AgentTask) -> TaskAttempt? {
        task.attempts?.last { !$0.stoppedByUsageLimit && !$0.promptNotBuilt }
    }

    static func reviewRoundsUsed(_ task: AgentTask) -> Int {
        (task.attempts ?? []).filter { $0.outcome == .changesRequested }.count
    }

    /// Whether a review asking for changes on the attempt under way (not yet recorded as such) goes back to its author.
    static func anotherReviewRound(_ task: AgentTask, policy: Autopilot) -> Bool {
        policy.retries > 0 && reviewRoundsUsed(task) < reviewRounds
    }

    /// The next attempt's AI: first the same one thinking harder, then a different one. After a usage limit,
    /// the same AI at the same effort on another provider: the work was never judged, so nothing is raised. When every
    /// AI is at its limit, the one back first (`autoRetry` waits for it).
    func escalation(after task: AgentTask, config: ProjectConfig) -> ModelSelection {
        let current = task.assignee
        let health = agentHealth(current.provider)
        if task.attempts?.last?.stoppedByUsageLimit == true {
            let route = config.routing?.route(for: task.definition.kind)
            let others = [route?.fallback, route?.worker].compactMap { $0 }
                + status.agents.filter(\.takesTasks).map { ModelSelection(provider: $0.provider, model: config.workerModels[$0.provider.rawValue], effort: current.effort ?? "high") }
            if let other = others.first(where: { $0.provider != current.provider && takesTasks($0.provider) && limitEnds($0.provider) == nil }) {
                return resolved(other)
            }
            if let back = everyAILimited(), back.provider != current.provider,
               let other = others.first(where: { $0.provider == back.provider && takesTasks($0.provider) }) {
                return resolved(other)
            }
            return current
        }
        let raised = Effort.raised(current.effort ?? health?.defaultEffort, supported: health?.efforts(for: current.model) ?? [])
        let triesWithCurrent = (task.attempts ?? []).filter { $0.worker.provider == current.provider && !$0.stoppedByUsageLimit }.count
        let roomy = pressure(current.provider) < QuotaPolicy.divertAt || !config.effectiveAutopilot.balancesQuota
        if triesWithCurrent < 2, roomy, let raised, raised != current.effort {
            var next = current
            next.effort = raised
            return next
        }
        let route = config.routing?.route(for: task.definition.kind)
        var candidates = [route?.fallback, route?.worker].compactMap { $0 }
        candidates += status.agents.filter(\.takesTasks)
            .map { ModelSelection(provider: $0.provider, model: config.workerModels[$0.provider.rawValue], effort: "high") }
        if let other = candidates.first(where: { $0.provider != current.provider && takesTasks($0.provider) }) {
            return resolved(other)
        }
        if let raised {
            var next = current
            next.effort = raised
            return next
        }
        return current
    }

    /// The reviewer: preferably a different AI from the one that wrote the change.
    func reviewer(for task: AgentTask, worker: ModelSelection, config: ProjectConfig) -> ModelSelection? {
        let route = config.routing?.route(for: task.definition.kind)
        var candidates = [route?.fallback, route?.worker, config.orchestrator].compactMap { $0 }
        candidates += status.agents.filter(\.canLead).map { ModelSelection(provider: $0.provider) }
        candidates = candidates.filter { isUsable($0.provider) }
        guard var pick = candidates.first(where: { $0.provider != worker.provider }) ?? candidates.first else { return nil }
        if pick.effort == nil { pick.effort = "high" }
        return resolved(pick)
    }

    // MARK: - Prompt context

    /// The repository's own instructions for AI agents. Claude Code runs in safe mode, which skips
    /// CLAUDE.md, so it is passed here; Codex reads AGENTS.md itself and gets only CLAUDE.md.
    func repositoryInstructions(root: String, for provider: AgentProvider?) -> String? {
        let names = provider == .codex ? ["CLAUDE.md"] : ["CLAUDE.md", "AGENTS.md"]
        var sections: [String] = []
        var seen = Set<String>()
        for name in names {
            let path = (root as NSString).appendingPathComponent(name)
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            let body = trimmed.count > 40_000 ? String(trimmed.prefix(40_000)) + "\n… (truncated)" : trimmed
            sections.append("=== \(name) ===\n\(body)")
        }
        guard !sections.isEmpty else { return nil }
        return "REPOSITORY INSTRUCTIONS (written by the repository's owner for AI agents; follow them where they do not conflict with the operating rules):\n"
            + sections.joined(separator: "\n\n")
    }

    func lessonsBlock(_ ledger: Ledger, config: ProjectConfig) -> String? {
        guard config.effectiveAutopilot.learn, let lessons = ledger.lessons, !lessons.isEmpty else { return nil }
        return "LESSONS FROM EARLIER TASKS IN THIS REPOSITORY (recorded by the host; avoid repeating these mistakes):\n"
            + lessons.suffix(15).map { "- \($0.text)" }.joined(separator: "\n")
    }

    func trackRecordBlock(_ ledger: Ledger) -> String? {
        let records = TrackRecords.compute(ledger.tasks)
        var lines: [String] = []
        var seen = Set<String>()
        for task in ledger.tasks {
            for attempt in task.attempts ?? [] {
                let selection = ModelSelection(provider: attempt.worker.provider, model: attempt.worker.model)
                let key = TrackRecords.key(selection)
                guard seen.insert(key).inserted, let record = records[key], record.attempts > 0 else { continue }
                lines.append("- \(describe(selection)): \(record.passed) of \(record.attempts) attempts passed, \(record.firstTry) on the first try")
            }
        }
        return lines.isEmpty ? nil : "TRACK RECORD OF EACH AI IN THIS REPOSITORY:\n" + lines.joined(separator: "\n")
    }

    func routingBlock(_ config: ProjectConfig) -> String? {
        guard let routing = config.routing, routing.enabled, !routing.routes.isEmpty else { return nil }
        return routing.routes.map { route in
            let usable = takesTasks(route.worker.provider) ? "" : " (unavailable now)"
            return "- \(route.kind.rawValue) → \(describe(route.worker))\(usable)"
        }.joined(separator: "\n")
    }

    // MARK: - Attempts

    /// Closes the latest attempt record with what happened.
    func finishAttempt(_ taskID: UUID, outcome: TaskAttempt.Outcome, note: String?, quotaLimited: Bool = false,
                       baselineFailed: Bool = false, interruption: TaskAttempt.Interruption? = nil, outOfTime: Bool = false,
                       promptFailed: Bool = false) async {
        _ = try? await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                guard var attempts = task.attempts, !attempts.isEmpty, attempts[attempts.count - 1].outcome == .running else { return }
                attempts[attempts.count - 1].outcome = outcome
                if quotaLimited { attempts[attempts.count - 1].quotaLimited = true }
                if baselineFailed { attempts[attempts.count - 1].baselineFailed = true }
                if let interruption { attempts[attempts.count - 1].interruption = interruption }
                if outOfTime { attempts[attempts.count - 1].outOfTime = true }
                if promptFailed { attempts[attempts.count - 1].promptFailed = true }
                attempts[attempts.count - 1].finishedAt = Date()
                attempts[attempts.count - 1].note = note.map { String($0.split(separator: "\n").first ?? "").prefix(240) }.map(String.init)
                task.attempts = attempts
            }
        }
    }

    /// After a failed attempt that another attempt could fix: discard it, pick the next AI, queue it again.
    /// Returns whether a retry was scheduled.
    func autoRetry(_ taskID: UUID) async -> Bool {
        guard let project, activeRuns[taskID] == nil, lanes > 1 || activeRuns.isEmpty, !merging, !shuttingDown else { return false }
        let config = project.config
        let policy = config.effectiveAutopilot
        let ledger = await project.store.ledger
        guard policy.retries > 0, let task = ledger.task(taskID), task.status == .failed,
              ledger.activePlanID == task.planID else { return false }
        // An attempt a usage limit stopped is not the model's failure and doesn't use up a retry; nor is a review round,
        // nor an interrupted run (run again by the same AI, continuing its unfinished work).
        let limited = Self.uncountedAttempts(task)
        // A run refused for a usage limit never happened as far as tries go: it never ends them (not even for a task you
        // retried after they ran out, which is owed that run), and what comes next follows the run before it, so a
        // review round refused halfway stays with its author.
        let refused = task.attempts?.last?.stoppedByUsageLimit == true
        let lastRun = Self.lastRun(task)
        let reviewRound = lastRun?.outcome == .changesRequested
        let interruption = refused ? nil : task.attempts?.last?.interruption
        if refused {
            // Nothing to check: the refusal used no try.
        } else if interruption != nil {
            guard Self.interruptionsInARow(task) <= Self.interruptionRetries else { return false }
        } else if reviewRound {
            guard Self.reviewRoundsUsed(task) <= Self.reviewRounds else { return false }
        } else {
            guard task.attempt - limited <= policy.retries else {
                await recordLesson(for: task, finalFailure: true)
                return false
            }
        }
        // A review round stays with the AI that wrote the change: it fixes what the reviewer found in its own work.
        let staysWithAuthor = reviewRound || interruption != nil || (refused && lastRun?.interruption != nil)
        let next = staysWithAuthor ? task.assignee : policy.escalate ? escalation(after: task, config: config) : task.assignee
        // The AI taking it is at its usage limit: it waits until that AI is back, instead of being refused again at once,
        // when every AI is out (a refused run doesn't use up a try, so nothing else would stop it going back and forth)
        // or when the work stays with its author (a review round, an interrupted run), or after a refusal (the AI chosen
        // next has room, or the task waits for it rather than for you).
        let quotaWait: Date? = everyAILimited() != nil || staysWithAuthor || refused ? limitEnds(next.provider) : nil
        guard quotaWait != nil || takesTasks(next.provider) else { return false }
        let repairFrom = await keepForRepair(task)
        do {
            if let worktree = task.worktreePath { try await project.git.removeWorktree(repository: project.repositoryRoot, path: worktree) }
            if let branch = task.branch { try await project.git.deleteBranch(repository: project.repositoryRoot, branch: branch, force: true) }
        } catch {
            postSystemMessage("\(task.definition.id) could not be retried automatically: the old worktree could not be removed (\(error)).")
            return false
        }
        // After sleep or a stall the network may need a moment: back off exponentially, as Temporal does between
        // attempts (initial interval × 2^(n − 1)). A failed install waits longer: a registry or network that dropped it
        // usually needs minutes, not seconds. A restart needs no wait.
        let delay: Duration = {
            guard let interruption, interruption != .restart, interruption != .conflict else { return .zero }
            let unit = interruption == .setup ? interruptionBackoff * 8 : interruptionBackoff
            return unit * (1 << (Self.interruptionsInARow(task) - 1))
        }()
        let retryAfter = [delay > .zero ? Date().addingTimeInterval(Self.seconds(delay)) : nil, quotaWait].compactMap { $0 }.max()
        let waitNote = quotaWait.map {
            (everyAILimited() != nil ? " Every AI is at its usage limit, so it waits" : " \(next.provider.displayName) is at its usage limit, so it waits")
                + " until \(next.provider.displayName) is back at \(Self.clock($0))."
        } ?? ""
        _ = try? await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.usageHistory = TaskUsageAccounting.history(for: task, paths: project.paths)
                task.status = .queued
                task.worktreePath = nil
                task.branch = nil
                task.worker = next
                task.model = next.model
                task.repairFrom = repairFrom
                task.retryAfter = retryAfter
            }
        }
        if refused {
            let who = next == task.assignee ? "\(describe(next)) runs it again" : "\(describe(next)) takes it"
            postSystemMessage("\(task.definition.id) stopped: \(task.assignee.provider.displayName) reached its usage limit "
                              + "(this doesn't count as a try). " + who
                              + (repairFrom != nil ? ", continuing its unfinished work." : ".") + waitNote)
            await scheduleNext(userInitiated: quotaWait == nil)
            return true
        }
        if reviewRound, let review = task.review {
            let issues = review.issues.count
            let ids = review.tracked.map(\.id)
            postSystemMessage("\(task.definition.id): \(describe(review.reviewer)) asked for changes"
                              + (issues > 0 ? " (\(issues) issue\(issues == 1 ? "" : "s"): \(ids.prefix(12).joined(separator: ", ")))" : "")
                              + ". \(describe(next)) fixes \(issues == 1 ? "it" : "them") in its own work, then \(review.reviewer.provider.displayName) "
                              + "reads it again (review round \(Self.reviewRoundsUsed(task)) of \(Self.reviewRounds))." + waitNote)
            await scheduleNext(userInitiated: true)
            return true
        }
        if let interruption {
            postSystemMessage("\(task.definition.id) \(Self.interruptedPhrase(interruption)) (this doesn't count as a try). "
                              + (delay > .zero ? "In \(SleepMeter.describe(delay)), " : "") + "\(describe(next)) runs it again"
                              + (repairFrom != nil ? ", continuing its unfinished work." : ".")
                              + (delay > .zero && lanes > 1 ? " The rest of the plan carries on meanwhile." : "") + waitNote)
            // Other lanes don't wait for it; `wakeAfterBackoff` starts it when its wait is over (after a relaunch too).
            await scheduleNext(userInitiated: delay == .zero)
            return true
        }
        let why = task.review?.verdict == .requestChanges
            ? "\(describe(task.review!.reviewer)) asked for changes"
            : "failed (\(String((task.failureReason ?? "unknown").split(separator: "\n").first ?? "").prefix(160)))"
        var change = next == task.assignee ? "again with the failure as feedback"
            : next.provider == task.assignee.provider ? "thinking harder: \(describe(next))" : "handing it to \(describe(next))"
        change += repairFrom == nil ? ", starting from a clean worktree"
            : task.attempts?.last?.outOfTime == true ? ", continuing its unfinished work"
            : task.answering != nil ? ", fixing what broke in the previous attempt's work and finishing what the review asked for"
            : ", fixing what broke in the previous attempt's work"
        postSystemMessage("\(task.definition.id) \(why). Retrying automatically, attempt \(task.attempt + 1 - limited) of \(policy.retries + 1), \(change)."
                          + waitNote)
        await scheduleNext(userInitiated: true)
        return true
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    /// Interrupted tasks wait out their backoff (`AgentTask.retryAfter`) as queued tasks no lane may take; this wakes the
    /// scheduler when the soonest wait is over. Kept in the ledger, so a relaunch keeps the wait and wakes it too.
    func wakeAfterBackoff(_ tasks: [AgentTask]) {
        let now = Date()
        guard let soonest = tasks.filter({ $0.status == .queued }).compactMap(\.retryAfter).filter({ $0 > now }).min() else { return }
        wakeScheduler(at: soonest)
    }

    /// Runs the scheduler at `time`. An earlier wake already set wins; the scheduler sets the later one when it runs.
    func wakeScheduler(at time: Date) {
        let now = Date()
        if let pending = backoffWake, pending <= time, pending > now { return }
        backoffWake = time
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, time.timeIntervalSinceNow) + 0.25), clock: .continuous)
            await self?.backoffOver(time)
        }
    }

    private func backoffOver(_ time: Date) async {
        if backoffWake == time { backoffWake = nil }
        await scheduleNext(userInitiated: true)
    }

    /// A failed attempt that got as far as a candidate (verification failed, or the review found blocking issues)
    /// is repaired rather than redone, unless it was itself a repair: then the next attempt starts clean.
    /// Pins the candidate so it survives the branch being deleted; nil when the next attempt starts over.
    func keepForRepair(_ task: AgentTask) async -> String? {
        // An interrupted run, or one that ran out of time: the unfinished work `keepUnfinishedWork` saved (or, when setup
        // was cut off, the work that run was to continue) is already kept.
        if let last = task.attempts?.last, last.interruption != nil || last.outOfTime == true || last.stoppedByUsageLimit {
            return task.repairFrom
        }
        guard let project, let candidate = Self.repairCandidate(task, repairs: project.config.effectiveAutopilot.repairs) else { return nil }
        do {
            try await project.git.pin(Self.repairRef(task.id), to: candidate, in: project.repositoryRoot)
            return candidate
        } catch {
            return nil
        }
    }

    static func repairCandidate(_ task: AgentTask, repairs: Bool) -> String? {
        guard let candidate = task.candidateCommit else { return nil }
        // A review round always builds on the work the reviewer read, however many rounds it takes.
        if task.attempts?.last?.outcome == .changesRequested { return candidate }
        guard repairs else { return nil }
        // A fix for a review that failed its checks is repaired too, though it was itself a repair: starting over would
        // throw away the reviewed work and the fixes, and the review's issues with them (`AgentTask.answering`).
        guard task.attempts?.last?.repair != true || task.answering != nil else { return nil }
        return candidate
    }

    static func repairRef(_ taskID: UUID) -> String { "refs/platform/repair/\(taskID.uuidString.lowercased())" }

    // MARK: - Cross-review

    /// What a review came to: the review, or why there is none (`limited`: its AI reached its usage limit).
    struct ReviewOutcome: Sendable {
        var review: TaskReview?
        var note: String?
        var limited: AgentProvider?
        /// The reviewer ran but its review was cut short (a time limit, a dropped connection) or unreadable: worth
        /// running once more before the change goes without one.
        var cutShort: Bool

        init(review: TaskReview? = nil, note: String? = nil, limited: AgentProvider? = nil, cutShort: Bool = false) {
            self.review = review
            self.note = note
            self.limited = limited
            self.cutShort = cutShort
        }
    }

    /// How many times a review moves to another AI, or waits for a limit to lift, before the change goes without one.
    static let reviewHandovers = 3
    /// The longest a first review waits for a usage limit to lift.
    static let longestReviewWait: TimeInterval = 12 * 3_600

    /// A review whose AI reached its usage limit goes to another AI with room (the writer's own provider when no other
    /// has any). When every AI is at its limit, a first review (`waits`) waits for the first one back rather than let the
    /// change go unreviewed; a re-review on top of newer work, which holds the merge line, doesn't. A review cut short
    /// (`ReviewOutcome.cutShort`: a time limit, a dropped connection, an answer that wasn't valid) runs once more.
    func reviewHandingOver(task: AgentTask, worker: ModelSelection, config: ProjectConfig, label: String, waits: Bool,
                           _ review: () async throws -> ReviewOutcome) async throws -> ReviewOutcome {
        var outcome = try await review()
        var triedAgain = false
        for _ in 0..<Self.reviewHandovers {
            if outcome.cutShort, !triedAgain {
                triedAgain = true
                postSystemMessage("\(label): \(outcome.note ?? "The review could not finish.") It is reviewed once more.")
                outcome = try await review()
                continue
            }
            guard let limited = outcome.limited else { break }
            let now = Date()
            if let next = reviewer(for: task, worker: worker, config: config), limitEnds(next.provider, now: now) == nil {
                postSystemMessage("\(label): \(limited.displayName) reached its usage limit during the review, so \(describe(next)) reviews it instead.")
            } else if waits, let back = everyAILimited(now: now), back.until.timeIntervalSince(now) <= Self.longestReviewWait {
                postSystemMessage("\(label) passed every check, but every AI is at its usage limit, so its review waits until "
                                  + "\(back.provider.displayName) is back at \(Self.clock(back.until, now: now)). It doesn't merge unreviewed.")
                try await Task.sleep(for: .seconds(back.until.timeIntervalSince(now) + 2), clock: .continuous)
            } else {
                break
            }
            outcome = try await review()
        }
        return outcome
    }

    /// A second AI reads the verified change. No review when none could run; the note says why. `numberingAfter`: the
    /// review this one replaces when the task no longer holds it (a re-review after a replay): new issue IDs follow its.
    func crossReview(task: AgentTask, worker: ModelSelection, base: String, candidate: String,
                     worktree: String, project: Project, mergedAhead: Prompts.MergedAhead? = nil,
                     screenshots: [String] = [], followingUp previous: Prompts.PreviousReview? = nil,
                     numberingAfter: TaskReview? = nil, secondRead: SecondRead? = nil) async throws -> ReviewOutcome {
        let reviewedID = task.id
        reviewing.insert(reviewedID)
        defer { reviewing.remove(reviewedID) }
        await updatePowerAndActivity()
        guard let reviewer = reviewer(for: task, worker: worker, config: project.config),
              let adapter = AgentAdapters.leadAdapter(for: reviewer.provider, profiles: agentProfiles),
              let health = agentHealth(reviewer.provider), let executable = health.executablePath else {
            return ReviewOutcome(note: "No AI was available to review the change.")
        }
        let diff: TaskDiff
        do { diff = try await project.git.diff(repository: project.repositoryRoot, taskID: task.id, base: base, candidate: candidate) } catch {
            return ReviewOutcome(note: "The diff could not be read for review: \(error)")
        }
        var extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: project.repositoryRoot, for: reviewer.provider))
        // Codex takes pictures with the prompt; Claude Code opens them with Read, from a folder it may read.
        let attaches = reviewer.provider == .codex
        extras.screenshots = PromptExtras.screenshotBlock(screenshots, attached: attaches)
        extras.flakyChecks = PromptExtras.flakyChecksBlock(task.verification?.commands ?? [])
        // A read-only teammate's read of this change, as leads to check (`Autopilot.secondRead`).
        extras.secondRead = secondRead.map { PromptExtras.secondReadBlock($0, reader: describe($0.by)) }
        let seeing = screenshots.isEmpty ? RunCapabilities() : RunCapabilities(
            extraDirectories: attaches ? [] : Array(Set(screenshots.map { ($0 as NSString).deletingLastPathComponent })).sorted(),
            images: attaches ? screenshots : [])
        let prompt = Prompts.reviewer(task: task, worker: describe(worker), report: task.report, diffStat: diff.stat,
                                      diff: diff.unified, laterTasks: Self.laterTasks(after: task, in: await project.store.ledger),
                                      mergedAhead: mergedAhead, previous: previous,
                                      ownNotes: task.teamNotes?.by.provider == reviewer.provider, extras: extras)
        let runID = UUID()
        try Task.checkCancellation()
        try await updateLedger { ledger in
            try ledger.updateTask(task.id) { task in
                task.runIDs.append(runID)
                task.registerRun(runID, role: .reviewer, provider: adapter.provider)
            }
        }
        let taskID = task.id
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: adapter, executable: executable, role: .reviewer, model: reviewer.model,
            effort: reviewer.effort, prompt: prompt, schema: Schemas.review(), cwd: worktree, environment: childEnvironment(),
            timeout: .seconds(project.config.plannerTimeoutSeconds * 2), runDirectory: project.paths.runDirectory(runID),
            cliVersion: health.version, capabilities: seeing
        )) { event in
            await self.emit(.agentEvent(taskID: taskID, event))
        }
        try await updateLedger { ledger in try ledger.updateTask(taskID) { $0.recordRunUsage(result) } }
        guard result.outcome == .success else {
            if result.outcome == .cancelled { return ReviewOutcome() }
            let limited = hitQuotaLimit(result)
            return ReviewOutcome(note: "\(describe(reviewer)) could not finish the review: \(result.error ?? result.outcome.rawValue).",
                                 limited: limited ? reviewer.provider : nil, cutShort: !limited)
        }
        do {
            var parsed = try ReviewValidator.validate(result.structuredOutputJSON ?? result.finalText ?? "")
            var moved = 0
            if previous != nil {
                // A follow-up review converges: only what the fix left or broke (or an unmet criterion) holds it back.
                let converged = parsed.converging()
                parsed = converged.review
                moved = converged.moved
            }
            // Issues keep their IDs across rounds; new ones are numbered after every ID the task's reviews used.
            let used = await project.store.ledger.task(task.id)?.reviewIssuesNumbered ?? 0
            var review = parsed.recorded(by: reviewer, following: previous?.review,
                                         numberedAfter: numberingAfter ?? task.review ?? task.answering, atLeast: used)
            review.candidate = candidate
            review.base = base
            let numbered = review.numberedTo ?? used
            _ = try? await updateLedger { ledger in
                try ledger.updateTask(task.id) { $0.reviewIssuesNumbered = max($0.reviewIssuesNumbered ?? 0, numbered) }
            }
            if let earlier = previous?.review {
                postSystemMessage(Self.rulingsText(task.definition.id, review: review, earlier: earlier, moved: moved, describe: describe))
            }
            return ReviewOutcome(review: review)
        } catch {
            return ReviewOutcome(note: "\(describe(reviewer))'s review was not valid JSON, so it was ignored.", cutShort: true)
        }
    }

    /// What a follow-up review made of the fix, issue by issue: what it confirmed fixed, withdrew or found still open,
    /// what the fix broke, and what it noted for later instead of starting another round.
    static func rulingsText(_ label: String, review: TaskReview, earlier: TaskReview, moved: Int,
                            describe: (ModelSelection) -> String) -> String {
        let rulings = review.rulings ?? []
        func ids(_ status: IssueRuling.Status) -> [String] { rulings.filter { $0.status == status }.map(\.issue) }
        let ruled = Set(rulings.map(\.issue))
        let unruled = earlier.tracked.map(\.id).filter { !ruled.contains($0) }
        let earlierIDs = Set(earlier.tracked.map(\.id))
        let raised = review.tracked.map(\.id).filter { !earlierIDs.contains($0) }
        var parts: [String] = []
        if !ids(.fixed).isEmpty { parts.append("\(ids(.fixed).joined(separator: ", ")) fixed") }
        if !unruled.isEmpty { parts.append("\(unruled.joined(separator: ", ")) not mentioned, so taken as fixed") }
        if !ids(.withdrawn).isEmpty { parts.append("\(ids(.withdrawn).joined(separator: ", ")) withdrawn (the fixer showed \(ids(.withdrawn).count == 1 ? "it isn't a problem" : "they aren't problems"))") }
        if !ids(.notFixed).isEmpty { parts.append("\(ids(.notFixed).joined(separator: ", ")) still open") }
        if !raised.isEmpty { parts.append("\(raised.joined(separator: ", ")) raised now (from the fix, or an unmet criterion)") }
        var text = "\(label): \(describe(review.reviewer)) checked the fix issue by issue: "
            + (parts.isEmpty ? "nothing left open." : parts.joined(separator: "; ") + ".")
        if moved > 0 {
            text += " It also found \(moved) new concern\(moved == 1 ? "" : "s") in code it had already read; "
                + "\(moved == 1 ? "it is" : "they are") noted for later instead of starting another round."
        }
        return text
    }

    // MARK: - Pairing

    /// Whether the AI that will review this task briefs the worker first: before its first real attempt (only runs
    /// that were cut off before any work came before), for work that isn't a quick edit or prose, when a different AI
    /// will review it.
    func pairsUp(_ task: AgentTask, worker: ModelSelection, config: ProjectConfig) -> ModelSelection? {
        let policy = config.effectiveAutopilot
        guard policy.crossReview, policy.pairs, task.teamNotes == nil, task.repairFrom == nil,
              (task.attempts ?? []).allSatisfy({ $0.interruption != nil }),
              ![.docs, .quick].contains(task.definition.kind), let reviewer = reviewer(for: task, worker: worker, config: config),
              reviewer.provider != worker.provider, isUsable(reviewer.provider) else { return nil }
        return reviewer
    }

    /// The reviewer reads the code for the task, read-only, and briefs the worker. Nil when it couldn't (the worker then
    /// starts on its own; nothing waits for the user).
    func teamNotes(for task: AgentTask, by teammate: ModelSelection, worker: ModelSelection, worktree: String,
                   project: Project) async -> TeamNotes? {
        guard let adapter = AgentAdapters.leadAdapter(for: teammate.provider, profiles: agentProfiles), let health = agentHealth(teammate.provider),
              health.available, let executable = health.executablePath else { return nil }
        let extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: worktree, for: teammate.provider))
        let prompt = Prompts.teamNotes(task: task, worker: describe(worker), worktree: worktree, extras: extras)
        let runID = UUID()
        let taskID = task.id
        do {
            try await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.runIDs.append(runID)
                    task.registerRun(runID, role: .reviewer, provider: adapter.provider)
                }
            }
        } catch {
            return nil
        }
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: adapter, executable: executable, role: .reviewer, model: teammate.model,
            effort: teammate.effort, prompt: prompt, schema: Schemas.teamNotes(), cwd: worktree, environment: childEnvironment(),
            timeout: .seconds(project.config.plannerTimeoutSeconds), runDirectory: project.paths.runDirectory(runID),
            cliVersion: health.version, capabilities: RunCapabilities()
        )) { event in
            await self.emit(.agentEvent(taskID: taskID, event))
        }
        _ = try? await updateLedger { ledger in try ledger.updateTask(taskID) { $0.recordRunUsage(result) } }
        guard result.outcome == .success else { return nil }
        return try? TeamNotes.validate(result.structuredOutputJSON ?? result.finalText ?? "", by: teammate)
    }

    // MARK: - Diagnosis before a retry

    /// The failed attempt a retry starts from, when it says something about the work and hasn't been read yet: attempts a
    /// usage limit or an interruption stopped are passed over. Nil after a review round (the review is its diagnosis), a
    /// check that fails on the base too, a run out of time (the next one continues it), a cancelled run, or a first attempt.
    static func failureToDiagnose(_ task: AgentTask) -> TaskAttempt? {
        for attempt in (task.attempts ?? []).reversed() {
            if attempt.stoppedByUsageLimit || attempt.interruption != nil || attempt.promptNotBuilt { continue }
            guard attempt.outcome == .failed, attempt.baselineFailed != true, attempt.outOfTime != true else { return nil }
            return task.diagnosis?.attempt == attempt.number ? nil : attempt
        }
        return nil
    }

    /// Who reads a failure before the retry: the AI that would review the task (another AI than the one retrying when
    /// one can work), read-only. Nil when the setting is off or there is nothing to read.
    func diagnostician(for task: AgentTask, worker: ModelSelection, config: ProjectConfig) -> ModelSelection? {
        guard config.effectiveAutopilot.diagnosesRetries, Self.failureToDiagnose(task) != nil,
              let reader = reviewer(for: task, worker: worker, config: config), isUsable(reader.provider) else { return nil }
        return reader
    }

    /// The longest a retry waits for its diagnosis; past it, the retry starts with the failure alone.
    static let diagnosisTimeoutSeconds = 600

    /// Another AI reads why `failed` failed, in the retry's worktree, read-only. Nil when it couldn't (the retry then starts
    /// with the failure alone; nothing waits for the user).
    /// `holdsTheWork`: the worktree holds the failed attempt's work (a repair), not only the commit the retry starts from.
    func diagnoseFailure(_ task: AgentTask, attempt failed: TaskAttempt, by reader: ModelSelection, retriedBy worker: ModelSelection,
                         failure: String, worktree: String, holdsTheWork: Bool, project: Project) async -> RetryDiagnosis? {
        guard let adapter = AgentAdapters.leadAdapter(for: reader.provider, profiles: agentProfiles), let health = agentHealth(reader.provider),
              health.available, let executable = health.executablePath else { return nil }
        // What the failed attempt changed, when its commit is still there.
        var change: TaskDiff?
        if let base = task.baseCommit, let candidate = task.candidateCommit {
            change = try? await project.git.diff(repository: project.repositoryRoot, taskID: task.id, base: base, candidate: candidate)
        }
        let attempts = (task.attempts ?? []).map { attempt in
            "attempt \(attempt.number) by \(describe(attempt.worker)): \(attempt.outcome.rawValue)\(attempt.note.map { " (\($0))" } ?? "")"
        }
        let extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: worktree, for: reader.provider))
        let prompt = Prompts.retryDiagnosis(task: task, attempts: attempts, failure: failure, retriedBy: describe(worker),
                                            diffStat: change?.stat, diff: change?.unified, holdsTheWork: holdsTheWork,
                                            failedCommit: task.candidateCommit, extras: extras)
        let runID = UUID()
        let taskID = task.id
        do {
            try await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.runIDs.append(runID)
                    task.registerRun(runID, role: .reviewer, provider: adapter.provider)
                }
            }
        } catch {
            return nil
        }
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: adapter, executable: executable, role: .reviewer, model: reader.model,
            effort: reader.effort, prompt: prompt, schema: Schemas.retryDiagnosis(), cwd: worktree, environment: childEnvironment(),
            timeout: .seconds(min(project.config.plannerTimeoutSeconds, Self.diagnosisTimeoutSeconds)),
            runDirectory: project.paths.runDirectory(runID), cliVersion: health.version, capabilities: RunCapabilities()
        )) { event in
            await self.emit(.agentEvent(taskID: taskID, event))
        }
        _ = try? await updateLedger { ledger in try ledger.updateTask(taskID) { $0.recordRunUsage(result) } }
        guard result.outcome == .success else { return nil }
        return try? RetryDiagnosis.validate(result.structuredOutputJSON ?? result.finalText ?? "", attempt: failed.number, by: reader)
    }

    /// The tasks of the same plan that run after this one, so a reviewer doesn't send a task back for work
    /// that a later task is planned to do (tests, docs). First the unmerged ones it started without (`DependencyCheck`).
    static func laterTasks(after task: AgentTask, in ledger: Ledger) -> [TaskDefinition] {
        guard let plan = ledger.plans.first(where: { $0.id == task.planID }),
              let index = plan.plan.tasks.firstIndex(where: { $0.id == task.definition.id }) else { return [] }
        let tasks = ledger.tasks(inPlan: task.planID)
        let skipped = (task.droppedDependencies ?? []).compactMap { id in
            tasks.first { $0.definition.id == id && $0.status != .merged }?.definition
        }
        return skipped + plan.plan.tasks[(index + 1)...].filter { later in !skipped.contains { $0.id == later.id } }
    }

    // MARK: - Lessons

    /// Writes down what a task that needed more than one attempt (or never passed) teaches.
    func recordLesson(for task: AgentTask, finalFailure: Bool) async {
        guard project?.config.effectiveAutopilot.learn == true else { return }
        // A run the Mac's sleep cut off teaches nothing about the work.
        let attempts = (task.attempts ?? []).filter { $0.outcome != .running && $0.outcome != .cancelled && $0.interruption == nil }
        guard finalFailure || attempts.count > 1 else { return }
        let kind = task.definition.kind.map { " (\($0.title))" } ?? ""
        var parts: [String] = []
        for attempt in attempts {
            let who = describe(attempt.worker)
            switch attempt.outcome {
            case .passed: parts.append("attempt \(attempt.number) by \(who) passed")
            case .changesRequested: parts.append("attempt \(attempt.number) by \(who) passed verification but review asked for changes: \(attempt.note ?? "")")
            default: parts.append("attempt \(attempt.number) by \(who) failed: \(attempt.note ?? "unknown")")
            }
        }
        if finalFailure { parts.append("the task still failed after every automatic retry") }
        let text = "\(task.definition.id) \"\(task.definition.title)\"\(kind): " + parts.joined(separator: "; ") + "."
        let lesson = Lesson(text: String(text.prefix(900)), kind: task.definition.kind, sourceTaskID: task.definition.id)
        _ = try? await updateLedger { ledger in
            var lessons = ledger.lessons ?? []
            lessons.append(lesson)
            if lessons.count > 40 { lessons.removeFirst(lessons.count - 40) }
            ledger.lessons = lessons
        }
    }

    func clearLessons() async throws {
        try await updateLedger { $0.lessons = [] }
    }
}

import Foundation
import PlatformKit

struct TaskFailure: Error, CustomStringConvertible {
    var message: String
    /// Another attempt (maybe by another AI) could fix it: the agent failed, not the repository or setup.
    var retryable: Bool
    /// The AI's subscription limit stopped it; the retry goes to another AI and isn't counted.
    var quotaLimited: Bool
    /// Something outside the work cut it off (sleep, a stalled CLI); the same AI runs it again, continuing its
    /// unfinished work, and it isn't counted.
    var interruption: TaskAttempt.Interruption?
    /// The agent reached its time limit and its unfinished work was kept for the next attempt (which is counted).
    var outOfTime: Bool
    init(_ message: String, retryable: Bool = false, quotaLimited: Bool = false, interruption: TaskAttempt.Interruption? = nil,
         outOfTime: Bool = false) {
        self.message = message
        self.retryable = retryable
        self.quotaLimited = quotaLimited
        self.interruption = interruption
        self.outOfTime = outOfTime
    }
    var description: String { message }
}

/// How an attempt that ran to the end turned out.
enum AttemptEnd {
    case ready, verificationFailed, changesRequested
    /// The check fails on the commit the task started from too: not the attempt's doing, so it isn't retried.
    case baselineFailed
}

/// A task handed to a lane that can't start after all (stacking: its base went back for changes meanwhile).
struct NotStartable: Error {}

extension Engine {
    // MARK: - Scheduling (serial by default: task N+1 starts only after task N is merged)

    func scheduleNext(userInitiated: Bool, from originatingProject: Project? = nil) async {
        guard let project, activeRuns.count < lanes, !merging, !shuttingDown else { return }
        if let originatingProject, project.store !== originatingProject.store { return }
        let ledger = await project.store.ledger
        guard self.project?.store === project.store, activeRuns.count < lanes, !merging, let plan = ledger.activePlan else { return }
        let tasks = ledger.tasks(inPlan: plan.id)

        if !tasks.isEmpty, tasks.allSatisfy({ $0.status == .merged }) {
            await completePlan(plan, tasks: tasks, in: project)
            startResultCheck(plan.id)
            return
        }
        await mergeWaitingWork(tasks, plan: plan)
        // A check fails on the target before any change: new tasks would fail the same way.
        if await heldByBaseline(plan, project: project) { return }
        guard activeRuns.count < lanes, !merging else { return }   // re-check after the await
        // An interrupted task waiting out its backoff: its own timer schedules it, and the plan isn't stalled meanwhile.
        let backingOff = tasks.contains { $0.status == .queued && ($0.retryAfter ?? .distantPast) > Date() }
        if backingOff { wakeAfterBackoff(tasks) }
        // Every AI is at its usage limit: new work would be refused at once, so it waits for the first one back.
        if let back = everyAILimited() {
            wakeScheduler(at: back.until)
            let waiting = tasks.filter { $0.status == .queued && ($0.retryAfter ?? .distantPast) < back.until }.map(\.id)
            // Kept in the ledger, so a relaunch before the reset still wakes the plan then (`openRepository`).
            if !waiting.isEmpty {
                _ = try? await updateLedger { ledger in
                    for id in waiting { try ledger.updateTask(id) { $0.retryAfter = max($0.retryAfter ?? back.until, back.until) } }
                }
            }
            if !waiting.isEmpty, quotaHoldNoted != back.until {
                quotaHoldNoted = back.until
                postSystemMessage("Every AI is at its usage limit, so nothing new starts until \(back.provider.displayName) is back at "
                                  + "\(Self.clock(back.until)). The plan carries on then by itself.")
            }
            return
        }
        if lanes > 1 {
            await scheduleLanes(tasks, plan: plan, userInitiated: userInitiated, backingOff: backingOff, project: project)
            return
        }
        // One task at a time, and a candidate waiting to be merged holds the line (later work builds on it).
        guard !tasks.contains(where: { [.running, .verifying, .readyToMerge].contains($0.status) }) else { return }
        // A stuck task holds up only the tasks that depend on it.
        let stuck = tasks.filter { $0.status == .failed }
        guard let next = tasks.first(where: { $0.status == .queued && Self.prerequisitesMerged($0, in: tasks)
            && ($0.retryAfter ?? .distantPast) <= Date() }) else {
            if backingOff { return }
            if let message = Self.stallMessage(tasks) { postSystemMessage(message) }
            await draftFixPlanIfStalled(plan.id)
            return
        }
        // A plan approved to merge as it goes runs straight through.
        guard userInitiated || project.config.autoStartNextTask || plan.mergeWhenReady == true else {
            postSystemMessage("\(next.definition.id) is queued. Start it from its task page when you are ready.")
            return
        }
        guard activeRuns.isEmpty else { return }   // re-check after the awaits above
        if !stuck.isEmpty {
            let ids = stuck.map(\.definition.id).joined(separator: ", ")
            postSystemMessage("\(next.definition.id) doesn't depend on \(ids), so it runs while \(stuck.count == 1 ? "that waits" : "those wait") for you.")
        }
        let taskID = next.id
        Log.scheduler.notice("start \(next.definition.id, privacy: .public) (attempt \(next.attempt + 1))")
        activeRuns[taskID] = Task { await self.runTask(taskID) }
        await updatePowerAndActivity()
    }

    /// Parallel lanes: start every queued task that is free to run now (see `PlanLanes`).
    private func scheduleLanes(_ tasks: [AgentTask], plan: ApprovedPlan, userInitiated: Bool, backingOff: Bool, project: Project) async {
        let starting = Set(activeRuns.keys)
        let starts = PlanLanes.startable(tasks, lanes: lanes, running: activeRuns.count, starting: starting,
                                         stacking: project.config.effectiveAutopilot.stacks)
        let inFlight = tasks.contains { [.running, .verifying, .readyToMerge].contains($0.status) || starting.contains($0.id) }
        let runsItself = userInitiated || project.config.autoStartNextTask || plan.mergeWhenReady == true
        guard let first = starts.first else {
            // Nothing can start: before calling it stalled, two AIs check whether the waiting work really has to wait.
            if runsItself, unblockIfIdle(tasks, plan: plan, project: project), !inFlight { return }
            if !inFlight, !backingOff {
                if let message = Self.stallMessage(tasks) { postSystemMessage(message) }
                await draftFixPlanIfStalled(plan.id)
            }
            return
        }
        guard runsItself else {
            if !inFlight { postSystemMessage("\(first.definition.id) is queued. Start it from its task page when you are ready.") }
            return
        }
        let busy = tasks.filter { [.running, .verifying, .readyToMerge].contains($0.status) || starting.contains($0.id) }.map(\.definition.id)
        var started: [String] = []
        var stacked: [(task: String, on: String)] = []
        for next in starts where activeRuns.count < lanes && activeRuns[next.id] == nil {
            let taskID = next.id
            activeRuns[taskID] = Task { await self.runTask(taskID) }
            if !Self.prerequisitesMerged(next, in: tasks), let below = PlanLanes.stackBase(next, in: tasks) {
                stacked.append((next.definition.id, below.definition.id))
            } else {
                started.append(next.definition.id)
            }
        }
        for (task, on) in stacked {
            let status = tasks.first { $0.definition.id == on }?.status
            postSystemMessage(status == .queued
                ? "\(task) carries on on top of \(on)'s work, which passed every check, while \(on) waits to answer its review. "
                  + "\(task) merges only after \(on) does, replayed on \(on)'s fix and checked again."
                : "\(task) starts on top of \(on)'s work, which passed every check and is \(status == .readyToMerge ? "waiting to merge" : "being reviewed"), "
                  + "instead of waiting for it to merge. \(task) merges only after \(on) does, replayed and checked again if \(on) changes first.")
        }
        unblockIfIdle(tasks, plan: plan, project: project)   // a lane still free: can waiting work start sooner?
        if !started.isEmpty {
            Log.scheduler.notice("start \(started.joined(separator: ", "), privacy: .public) alongside [\(busy.joined(separator: ", "), privacy: .public)], \(self.lanes) lanes")
        }
        if !started.isEmpty, busy.count + started.count > 1 {
            let why = "they don't depend on each other. Each has its own worktree and its own AI; merges stay one at a time, each re-verified on the latest commit."
            postSystemMessage(busy.isEmpty ? "\(started.joined(separator: ", ")) run at the same time: \(why)"
                              : "\(started.joined(separator: ", ")) \(started.count == 1 ? "starts" : "start") alongside \(busy.joined(separator: ", ")): \(why)")
        }
        await updatePowerAndActivity()
    }

    static func prerequisitesMerged(_ task: AgentTask, in tasks: [AgentTask]) -> Bool {
        PlanProgress.prerequisitesMerged(task, in: tasks)
    }

    /// When nothing can run because of stuck tasks: what is stuck and what waits on it.
    static func stallMessage(_ tasks: [AgentTask]) -> String? {
        let stuck = tasks.filter { $0.status == .failed }
        guard !stuck.isEmpty, !tasks.contains(where: { [.running, .verifying, .readyToMerge].contains($0.status) }) else { return nil }
        let waiting = tasks.filter { $0.status == .queued }
        let stuckIDs = stuck.map(\.definition.id).joined(separator: ", ")
        let merged = tasks.filter { $0.status == .merged }.count
        var text = "\(stuckIDs) need\(stuck.count == 1 ? "s" : "") you; the plan has merged \(merged) of \(tasks.count) task\(tasks.count == 1 ? "" : "s")."
        if !waiting.isEmpty { text += " \(waiting.map(\.definition.id).joined(separator: ", ")) wait\(waiting.count == 1 ? "s" : "") on it." }
        text += " Retry from the task page, ask in the chat, or start other work: a new plan can be approved while this one waits."
        return text
    }

    private func runTask(_ taskID: UUID) async {
        var retryable = false
        var mergeNow = false
        var cancelled = false
        var ready = false
        var baselineStopped = false
        var promptStopped = false
        do {
            let end = try await performTask(taskID)
            switch end {
            case .ready:
                ready = true
                await finishAttempt(taskID, outcome: .passed, note: nil)
                if let project, let task = await project.store.ledger.task(taskID) {
                    await recordLesson(for: task, finalFailure: false)
                    mergeNow = await mergesWhenReady(task)
                }
            case .verificationFailed:
                let reason = await project?.store.ledger.task(taskID)?.failureReason
                await finishAttempt(taskID, outcome: .failed, note: reason)
                retryable = true
            case .changesRequested:
                let review = await project?.store.ledger.task(taskID)?.review
                await finishAttempt(taskID, outcome: .changesRequested, note: review.map { $0.issues.first ?? $0.summary })
                retryable = true
            case .baselineFailed:
                let reason = await project?.store.ledger.task(taskID)?.failureReason
                await finishAttempt(taskID, outcome: .failed, note: reason, baselineFailed: true)
                baselineStopped = true
            }
        } catch is NotStartable {
            // What it was to start on changed before it began (its base went back for changes): it waits, untouched.
            activeRuns[taskID] = nil
            await updatePowerAndActivity()
            return
        } catch {
            cancelled = Task.isCancelled
            if let failure = error as? TaskFailure, let interruption = failure.interruption {
                Log.durability.notice("task interrupted (\(interruption.rawValue, privacy: .public)): \(failure.message, privacy: .private)")
            }
            if cancelled, shuttingDown {
                // Platform is quitting: the task stays as the ledger has it, and the next launch resumes it (`recover`).
                activeRuns[taskID] = nil
                return
            }
            let reason = cancelled ? "Cancelled by user." : "\(error)"
            // The prompt couldn't be built: Platform's problem, not the task's. No AI ran, so it uses no try, isn't
            // diagnosed and isn't handed to another AI; another attempt would only fail the same way.
            promptStopped = !cancelled && error is PromptError
            await failTask(taskID, reason: reason)
            await finishAttempt(taskID, outcome: cancelled ? .cancelled : .failed, note: reason,
                                quotaLimited: (error as? TaskFailure)?.quotaLimited == true,
                                interruption: cancelled ? nil : (error as? TaskFailure)?.interruption,
                                outOfTime: !cancelled && (error as? TaskFailure)?.outOfTime == true,
                                promptFailed: promptStopped)
            retryable = !cancelled && (error as? TaskFailure)?.retryable == true
        }
        activeRuns[taskID] = nil
        await updatePowerAndActivity()
        await refreshRepositoryStatus()
        await waitForMerge()   // parallel lanes: another task may be merging
        let retried = retryable ? await autoRetry(taskID) : false
        if mergeNow {
            await autoMerge(taskID)
        } else if ready, lanes > 1 {
            await scheduleNext(userInitiated: false)   // its lane is free while it waits for you
        }
        if promptStopped, let task = await project?.store.ledger.task(taskID) {
            postSystemMessage("\(task.definition.id) couldn't start: \(task.failureReason ?? "its prompt couldn't be built.") "
                              + "No AI ran and no try was used. Retry it from its task page once that's fixed.")
            return
        }
        // Out of retries (or not retryable): the lead reads the failure before the user has to.
        // The check is broken, not the work: the message already says what to do, so nothing to diagnose.
        if !retried, !cancelled, !baselineStopped, let project, let task = await project.store.ledger.task(taskID), task.status == .failed {
            if let interruption = task.attempts?.last?.interruption {
                // Nothing to diagnose: the work was never judged.
                let times = Self.interruptionsInARow(task)
                let again = times > 1 ? " (\(times) times in a row)" : ""
                let advice = switch interruption {
                case .sleep: "Keep the Mac awake (lid open, or plugged in) and retry it from its task page"
                case .restart: "Retry it from its task page when Platform is running steadily"
                case .stall: "Check your network and the AI's status, then retry it from its task page"
                case .setup: "Check its setup log and the setup commands (Settings → Commands), then retry it from its task page"
                case .conflict: "Retry it from its task page; it keeps its work and resolves the conflicts"
                }
                postSystemMessage("\(task.definition.id) \(Self.interruptedPhrase(interruption))\(again). \(advice): its unfinished work is kept "
                                  + "and the retry continues from it.")
                attention("\(task.definition.id) \(times > 1 ? "keeps getting" : "was") interrupted", task.definition.title)
                // Only the tasks that need this one wait; the rest of the plan carries on.
                await scheduleNext(userInitiated: false)
                return
            }
            if task.attempts?.last?.stoppedByUsageLimit == true {
                // Nothing to diagnose, and no AI with quota left to do it.
                let limits = status.agents.filter { $0.available && $0.hasAdapter }
                    .compactMap { agent in quota(agent.provider).map { "\(agent.provider.displayName): \($0.summary())" } }
                postSystemMessage("\(task.definition.id) is waiting for quota: every AI that could take it is at its usage limit"
                                  + (limits.isEmpty ? "." : " (\(limits.joined(separator: "; "))).")
                                  + " Retry it from its task page once a limit resets; nothing was lost.")
                attention("\(task.definition.id) is waiting for quota", task.definition.title)
                return
            }
            startDiagnosis(taskID)
            // The task's own fault, out of retries: carry on with the work that doesn't depend on it.
            if retryable { await scheduleNext(userInitiated: false) }
        }
    }

    /// The task's plan was approved to merge as it goes, and nothing about this candidate needs the user:
    /// it passed verification and its reviewer did not ask for changes.
    /// Whether a plan that merges as it goes merges this task now: it passed, everything it depends on has merged (a
    /// task stacked on another's candidate waits for that one), and its review approved, or its review rounds are used
    /// up and the user lets work that passes every check merge (`Autopilot.mergeOnPass`).
    func mergesWhenReady(_ task: AgentTask) async -> Bool {
        guard let project, task.status == .readyToMerge, task.verification?.passed == true else { return false }
        let ledger = await project.store.ledger
        guard let plan = ledger.activePlan, plan.id == task.planID, plan.mergeWhenReady == true,
              Self.prerequisitesMerged(task, in: ledger.tasks(inPlan: plan.id)) else { return false }
        let policy = project.config.effectiveAutopilot
        // A change no AI could review waits for you, even when everything else about it passed.
        guard let review = task.review else { return !policy.crossReview }
        return review.verdict != .requestChanges || policy.mergesOnPass
    }

    /// Approve-once plans: merge what passed; `mergeTask` then starts the next task.
    func autoMerge(_ taskID: UUID) async {
        guard autoMerging.insert(taskID).inserted else { return }
        await mergeClaimed(taskID)
    }

    private func mergeClaimed(_ taskID: UUID) async {
        defer { autoMerging.remove(taskID) }
        guard let project, let task = await project.store.ledger.task(taskID), task.status == .readyToMerge else { return }
        await waitForMerge()
        do {
            try await mergeTask(taskID, automatic: true)
        } catch {
            autoMergeGaveUp.insert(taskID)
            postSystemMessage("\(task.definition.id) passed, but merging it automatically failed: \(error)\nIt is waiting on its task page.")
            attention("\(task.definition.id) needs you", "It passed, but the automatic merge failed.")
        }
    }

    /// Work that passed and is waiting: a task stacked on another, once that one has merged; one held by concerns from
    /// before Merge when checks pass was on, or from before a relaunch. Claimed once (`autoMerging`), and one whose
    /// automatic merge failed is left for the user.
    func mergeWaitingWork(_ tasks: [AgentTask], plan: ApprovedPlan) async {
        guard plan.mergeWhenReady == true else { return }
        for task in tasks where task.status == .readyToMerge && activeRuns[task.id] == nil
            && !autoMergeGaveUp.contains(task.id) && !autoMerging.contains(task.id) {
            guard await mergesWhenReady(task), autoMerging.insert(task.id).inserted else { continue }
            let taskID = task.id
            Task { await self.mergeClaimed(taskID) }
        }
    }

    func failTask(_ taskID: UUID, reason: String) async {
        let ledger = try? await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.status = .failed
                task.failureReason = reason
                task.finishedAt = Date()
            }
        }
        if let task = ledger?.task(taskID) {
            attention("\(task.definition.id) failed", String(reason.prefix(200)))
        }
    }

    private func checkCancelled() throws {
        if Task.isCancelled { throw TaskFailure("Cancelled by user.") }
    }

    /// What the next attempt should know about the last one. After a run that was cut off (by sleep, a restart, a stall
    /// or its time limit), what that run was told, since it continues that run's work: see `Prompts.worker(interrupted:)`.
    func retryContext(for task: AgentTask) -> String? {
        guard task.attempt > 0 else { return nil }
        // No AI has run it yet (every attempt stopped before its prompt could be built): there is nothing to tell.
        if let attempts = task.attempts, !attempts.isEmpty, attempts.allSatisfy(\.promptNotBuilt) { return nil }
        if let last = task.attempts?.last, last.interruption != nil || last.outOfTime == true || last.stoppedByUsageLimit || last.promptNotBuilt {
            guard let project, let run = task.runID else { return nil }
            let saved = project.paths.runDirectory(run).appendingPathComponent(Self.retryContextFile)
            return (try? String(contentsOf: saved, encoding: .utf8))?.nilIfEmpty
        }
        var lines: [String] = []
        if let reason = task.failureReason { lines.append("Failure: \(reason)") }
        if let verification = task.verification {
            if let failure = verification.failure { lines.append("Verification: \(failure)") }
            for command in verification.commands where !command.passed {
                lines.append("Verification command \"\(command.commandID)\" failed (exit \(command.exitCode.map(String.init) ?? "none")\(command.timedOut ? ", timed out" : "")). End of its output:")
                if let log = try? String(contentsOfFile: command.logPath, encoding: .utf8) {
                    lines.append(log.split(separator: "\n", omittingEmptySubsequences: false).suffix(60).joined(separator: "\n"))
                }
            }
        }
        if let issues = task.report?.knownIssues, !issues.isEmpty {
            lines.append("The previous attempt reported these known issues: \(issues.joined(separator: "; "))")
        }
        // The review being answered: the one that just asked for changes, or the one a fix that failed its checks was
        // answering (the fix is repaired, and the review's issues still need fixing).
        let asked = task.review.flatMap { $0.verdict == .requestChanges ? $0 : nil }
        if let review = asked ?? task.answering {
            lines.append(asked != nil
                ? "The previous attempt passed verification, but a reviewer (\(describe(review.reviewer))) asked for changes: \(review.summary)"
                : "The previous attempt was fixing what a reviewer (\(describe(review.reviewer))) asked for, and failed the checks above. "
                    + "Fix that failure first, then make sure every review issue below is fixed: \(review.summary)")
            for issue in review.tracked { lines.append("- \(issue.id): \(issue.text)") }
            lines.append(Self.reviewFixInstructions)
        }
        // The review's issues come last, so they are what a long failure log gives way to.
        return lines.isEmpty ? nil : String(lines.joined(separator: "\n").suffix(12_000))
    }

    /// How a fix for a review works: test first, only what is listed, and a checklist the follow-up review checks.
    static let reviewFixInstructions = """
    Fix these test first. For each issue with a reproduction, where the repository has tests: write a test that \
    reproduces it and fails on the code as it is now, run it and see it fail, then fix the code until it passes. Keep \
    those tests; the reviewer looks for them next. Fix only what is listed, and don't rewrite code the review didn't \
    mention: the next review checks these issues and anything your fix breaks.
    In your final report, give "resolutions": one entry for each issue ID above, with "status" and "evidence": \
    "fixed" (the test that failed before and passes now, and the file:line you changed), "disputed" (concretely why it is \
    not a problem, e.g. the code path or test that shows it; the reviewer decides), or "not_fixed" (why not). The \
    reviewer checks each entry against the code, so claim only what the code shows.
    """

    /// Where a worker run keeps what it was told about the attempt before it, for a run that replaces it after an
    /// interruption.
    static let retryContextFile = "retry-context.txt"

    /// Consecutive interrupted attempts, most recent first.
    static func interruptionsInARow(_ task: AgentTask) -> Int {
        (task.attempts ?? []).reversed().prefix { $0.interruption != nil }.count
    }

    /// Interrupted runs that are run again in a row before the task waits for you (Temporal retries forever by default;
    /// a Mac that keeps sleeping or a CLI that keeps hanging needs a person).
    static let interruptionRetries = 3

    static func interruptedPhrase(_ interruption: TaskAttempt.Interruption) -> String {
        switch interruption {
        case .sleep: "was cut off when the Mac went to sleep"
        case .restart: "was interrupted when Platform restarted"
        case .stall: "was stopped after its AI went silent"
        case .setup: "could not be set up (a setup command failed before its AI started)"
        case .conflict: "conflicts with work that merged while it ran"
        }
    }

    /// Something outside the work cut this run off: keep what it had changed so far as the next attempt's starting
    /// point, then describe it as a free retry.
    private func interrupted(_ taskID: UUID, by interruption: TaskAttempt.Interruption, _ what: String, worktree: String?,
                             base: String, label: String, project: Project) async -> TaskFailure {
        if let worktree { await keepUnfinishedWork(taskID, worktree: worktree, base: base, label: label, project: project) }
        return TaskFailure(what, retryable: true, interruption: interruption)
    }

    /// Saves the worktree's files as they are now (a host commit on top of `base` that is never merged, kept under the
    /// repair ref) and makes it the next attempt's starting point. Leaves `repairFrom` alone when nothing changed.
    @discardableResult
    func keepUnfinishedWork(_ taskID: UUID, worktree: String, base: String, label: String, project: Project) async -> String? {
        guard let saved = try? await project.git.saveProgress(worktree: worktree, base: base, ref: Self.repairRef(taskID),
                                                              repository: project.repositoryRoot,
                                                              message: "platform: \(label) unfinished work") else { return nil }
        _ = try? await updateLedger { ledger in try ledger.updateTask(taskID) { $0.repairFrom = saved } }
        return saved
    }

    /// What the next attempt is told when the host could not commit this one's work; nil when the agent isn't to blame.
    static func candidateFeedback(_ error: GitError) -> String? {
        if error.message.contains("without changing any files") {
            return "The attempt finished without changing any files, so there was nothing to verify or merge. Every task must "
                + "leave its result in the repository: code, tests, or a document recording the decision (for example under docs/)."
        }
        if error.message.contains("--check found problems") {
            return "The host could not commit the attempt: \(error.message)\nRemove trailing whitespace and conflict markers from the changed files."
        }
        return nil
    }

    // MARK: - One task, start to candidate to verification

    private func performTask(_ taskID: UUID) async throws -> AttemptEnd {
        let project = try requireProject()
        let git = project.git
        let config = project.config
        let root = project.repositoryRoot
        var ledger = await project.store.ledger
        guard let original = ledger.task(taskID), let plan = ledger.activePlan, original.planID == plan.id else {
            throw TaskFailure("The task's plan is no longer active.")
        }
        let label = original.definition.id

        // queued -> running requires an untouched target (SPEC §5.4).
        guard ConfigHash.compute(config) == plan.configHash else {
            throw TaskFailure("The configuration changed after the plan was approved. Abort the plan and approve a new one.")
        }
        // Your uncommitted edits in the repository don't matter here: the task works in its own worktree from HEAD.
        let rootState = try await git.inspect(root)
        let problems = rootState.problems(targetBranch: plan.targetBranch, allowUncommitted: true)
        guard problems.isEmpty else { throw TaskFailure("The repository is not ready: \(problems.joined(separator: " "))") }
        guard let rootHead = rootState.head else { throw TaskFailure("The repository has no commits.") }
        if rootHead != plan.expectedTargetHead {
            // Commits you made on top of the plan's merged work are fine: the task builds on them.
            guard try await git.isAncestor(plan.expectedTargetHead, of: rootHead, in: root) else {
                throw TaskFailure("\(plan.targetBranch) no longer contains the plan's merged work (expected \(plan.expectedTargetHead.prefix(8)) in its history, found \(rootHead.prefix(8))). Restore it or abort the plan.")
            }
            try await updateLedger { ledger in try ledger.updatePlan(plan.id) { $0.expectedTargetHead = rootHead } }
            if !merging { postSystemMessage("\(label) builds on your latest commit on \(plan.targetBranch) (\(rootHead.prefix(8))).") }
        }
        let planned = resolved(original.worker ?? ModelSelection(provider: original.definition.agent,
                                                                   model: plan.workerModels[original.definition.agent.rawValue]))
        // Platform stopped while this task's candidate was being checked: check the same candidate again.
        if original.resumeChecks == true {
            return try await resumeChecks(taskID, original: original, worker: planned, plan: plan, project: project)
        }
        // Stacking (`PlanLanes.stackBase`): its one unfinished dependency passed every check, so it starts on that
        // candidate instead of waiting for the review and the merge. Anything else waits.
        let planTasks = ledger.tasks(inPlan: plan.id)
        var below: AgentTask?
        if !Self.prerequisitesMerged(original, in: planTasks) {
            guard lanes > 1, config.effectiveAutopilot.stacks, let stackBase = PlanLanes.stackBase(original, in: planTasks) else {
                throw NotStartable()
            }
            below = stackBase
        }
        // The prompt's project context must fit before anything starts (`PromptContext` shapes it to): when it can't, the
        // task stops here with no attempt made, so no AI runs, no try is used and nothing about the task changes.
        _ = try Prompts.contextBlock(ledger, for: original)
        let base = below?.candidateCommit ?? rootHead
        let stackedOn = below?.definition.id
        // Who runs it is decided now, with usage as it is now: not refused, or cut off partway, by an AI that has run out.
        var deciding = original
        if plan.picksRecorded != true { deciding.workerPicked = true }   // approved before picks were recorded: maybe yours
        let moved = startingWorker(for: deciding, planned: planned, config: config, history: ledger.tasks)
        let worker = moved?.selection ?? planned
        startingOn[taskID] = worker.provider   // until the ledger shows it running: tasks starting beside it see who has it
        defer { startingOn[taskID] = nil }
        if let moved {
            Log.scheduler.notice("\(label, privacy: .public) starts on \(worker.provider.rawValue, privacy: .public) instead of \(planned.provider.rawValue, privacy: .public)")
            postSystemMessage("\(label) starts on \(describe(worker)) instead of \(describe(planned)): "
                              + (moved.reason ?? "that is who its route picks now, with this repository's record as it stands."))
        }
        await recheckIfUnusable([worker.provider], usable: \.takesTasks)
        guard let adapter = AgentAdapters.workerAdapter(for: worker.provider, profiles: agentProfiles),
              let health = agentHealth(worker.provider), health.takesTasks, let executable = health.executablePath else {
            throw TaskFailure("\(worker.provider.displayName) is not usable: \(agentHealth(worker.provider)?.problem ?? "no adapter").")
        }

        let retry = retryContext(for: original)
        let runID = UUID()
        let branch = "platform/task-\(taskID.uuidString.lowercased())"
        let worktree = project.paths.worktree(taskID).path
        let runDirectory = project.paths.runDirectory(runID)
        guard !FileManager.default.fileExists(atPath: worktree) else {
            throw TaskFailure("A worktree from an earlier attempt is still on disk. Discard it, then retry.")
        }

        // Persist branch, path and base in the ledger first, then create the worktree (SPEC §6).
        ledger = try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.usageHistory = TaskUsageAccounting.history(for: task, paths: project.paths)
                task.status = .running
                task.attempt += 1
                task.worker = worker
                task.model = worker.model
                task.attempts = (task.attempts ?? []) + [TaskAttempt(number: task.attempt, worker: worker)]
                task.retryAfter = nil
                // A review that asked for changes is what this attempt answers, until a review of its work rules on it.
                if let open = task.review, open.verdict == .requestChanges { task.answering = open }
                task.review = nil
                task.worktreePath = worktree
                task.branch = branch
                task.baseCommit = base
                task.stackedOn = stackedOn
                task.candidateCommit = nil
                task.runID = runID
                task.runIDs.append(runID)
                task.startedAt = Date()
                task.finishedAt = nil
                task.agentResult = nil
                task.report = nil
                task.verification = nil
                task.failureReason = nil
                task.changedFiles = []
                task.checkpoint = nil
            }
        }
        startingOn[taskID] = nil   // the ledger shows it running now
        try? await git.pin(Self.checkpointRef(taskID), to: nil, in: root)
        await updatePowerAndActivity()
        if let retry {   // a run the Mac's sleep cuts off hands this on to the one that replaces it
            try? FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
            try? retry.write(to: runDirectory.appendingPathComponent(Self.retryContextFile), atomically: true, encoding: .utf8)
        }
        try await git.deleteBranch(repository: root, branch: branch, force: true)   // left over from a discarded attempt
        try await git.addWorktree(repository: root, branch: branch, path: worktree, base: base)

        // Pairing: the AI that will review this task reads the code and briefs the worker, while setup runs.
        let briefing: Task<TeamNotes?, Never>? = pairsUp(original, worker: worker, config: config).map { teammate in
            let task = original
            return Task { await self.teamNotes(for: task, by: teammate, worker: worker, worktree: worktree, project: project) }
        }
        defer { briefing?.cancel() }

        // Setup (e.g. `npm ci`). The worktree must still be clean afterwards.
        let environment = VerificationEngine(git: git, config: config).environment
        let sandbox = checkSandbox
        let setupSleep = SleepMeter(pretending: pretendSleep)
        if !config.setupCommands.isEmpty {
            try await timedThrowing(taskID, .setup, label: label) {
                for (index, command) in config.setupCommands.enumerated() {
                    try checkCancelled()
                    let result = await CommandRunner.run(command, cwd: worktree, environment: environment,
                                                         logURL: runDirectory.appendingPathComponent("setup-\(index + 1)-\(VerificationEngine.safe(command.id)).log"),
                                                         sandbox: sandbox.use(command.effectiveSandbox(setup: true)))
                    guard result.passed else {
                        try checkCancelled()
                        if setupSleep.slept {   // e.g. a download the network dropped while the Mac slept; nothing to keep yet
                            throw await interrupted(taskID, by: .sleep, "Setup command \"\(command.id)\" failed after the Mac slept for "
                                                    + "\(SleepMeter.describe(setupSleep.asleep)).", worktree: nil, base: base, label: label, project: project)
                        }
                        // Usually a download or an install the network or a registry dropped: the AI never ran, so it isn't
                        // its failure. Run again after a wait (`autoRetry`); after a few in a row it waits for you, and the
                        // plan's other work carries on meanwhile.
                        throw await interrupted(taskID, by: .setup, "Setup command \"\(command.id)\" failed before the agent started "
                                                + "(\(result.error ?? "exit \(result.exitCode.map(String.init) ?? "none")")). Log: \(result.logPath)",
                                                worktree: nil, base: base, label: label, project: project)
                    }
                }
            }
        }
        let afterSetup = try await git.inspect(worktree)
        guard afterSetup.isClean, afterSetup.head == base else {
            throw TaskFailure("Setup commands changed tracked or non-ignored files: \(afterSetup.dirtyEntries.prefix(5).joined(separator: ", "))")
        }
        try checkCancelled()

        // A repair continues from the failed attempt's work instead of starting over. Where work merged since conflicts
        // with it, the conflicts stay marked in its files for the agent to resolve, rather than throwing the work away.
        var continuing = false
        var conflicts: [String] = []
        if let previous = original.repairFrom {
            if let applied = try? await git.applyKeepingConflicts(previous, worktree: worktree) {
                continuing = true
                conflicts = applied
            }
            try? await git.pin(Self.repairRef(taskID), to: nil, in: root)
            let repaired = continuing
            ledger = try await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.repairFrom = nil
                    if repaired, var attempts = task.attempts, !attempts.isEmpty {
                        attempts[attempts.count - 1].repair = true
                        task.attempts = attempts
                    }
                }
            }
        }
        // Starting over from a clean worktree: the review's issues were about work that is gone. This attempt is still
        // told them (`retryContext`), but the next review is a first review, not a follow-up.
        if !continuing, ledger.task(taskID)?.answering != nil {
            ledger = try await updateLedger { ledger in try ledger.updateTask(taskID) { $0.answering = nil } }
        }

        // Before a retry: another AI reads why the last attempt failed, and the retry starts from its diagnosis. Only now,
        // once the failed work is back in the worktree (a repair) or certainly isn't (starting over): it never reads a
        // worktree that changes under it.
        let diagnosing: Task<RetryDiagnosis?, Never>? = Self.failureToDiagnose(original).flatMap { failed in
            diagnostician(for: original, worker: worker, config: config).map { reader in
                let task = original
                let failure = retry ?? original.failureReason ?? "unknown"
                let holdsTheWork = continuing
                return Task { await self.diagnoseFailure(task, attempt: failed, by: reader, retriedBy: worker, failure: failure,
                                                         worktree: worktree, holdsTheWork: holdsTheWork, project: project) }
            }
        }
        defer { diagnosing?.cancel() }

        if let briefing {
            let notes = await withTaskCancellationHandler { await briefing.value } onCancel: { briefing.cancel() }
            try checkCancelled()
            if let notes {
                ledger = try await updateLedger { ledger in try ledger.updateTask(taskID) { $0.teamNotes = notes } }
                var what: [String] = []
                if !notes.risks.isEmpty { what.append("\(notes.risks.count) risk\(notes.risks.count == 1 ? "" : "s") to handle") }
                if !notes.tests.isEmpty { what.append("\(notes.tests.count) test\(notes.tests.count == 1 ? "" : "s") to write") }
                postSystemMessage("\(label): \(describe(notes.by)) read the code first and briefed \(describe(worker))"
                                  + (what.isEmpty ? "." : ": " + what.joined(separator: ", ") + ".") + " It reviews the change against that brief.")
            }
        }

        var told = retry
        if let diagnosing {
            let found = await withTaskCancellationHandler { await diagnosing.value } onCancel: { diagnosing.cancel() }
            try checkCancelled()
            if let found {
                ledger = try await updateLedger { ledger in try ledger.updateTask(taskID) { $0.diagnosis = found } }
                told = [retry, Prompts.diagnosisBlock(found, by: describe(found.by))].compactMap { $0 }.joined(separator: "\n\n")
                // A run that is cut off hands this on to the one that replaces it, diagnosis included.
                try? told?.write(to: runDirectory.appendingPathComponent(Self.retryContextFile), atomically: true, encoding: .utf8)
                postSystemMessage("\(label): before the retry, \(describe(found.by)) read why attempt \(found.attempt) failed "
                                  + "(cause: \(found.cause.label)). \(found.summary) \(describe(worker)) starts from that.")
            }
        }

        // The agent.
        guard let task = ledger.task(taskID) else { throw TaskFailure("The task disappeared.") }
        var extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: worktree, for: worker.provider),
                                  lessons: lessonsBlock(ledger, config: config))
        extras.teamNotes = task.teamNotes.map { PromptExtras.teamNotesBlock($0, reviewer: describe($0.by)) }
        extras.alongside = PromptExtras.alongsideBlock(task: task, in: ledger.tasks(inPlan: task.planID))
        // The checks verification will run, and the screenshot command, as scripts the worker can run itself.
        let capabilities = agentSettings.effectiveCapabilities
        var checks = capabilities.runChecks ? config.verificationCommands : []
        if capabilities.runChecks, config.mapd.enabled, var gate = config.mapd.command {
            gate.id = "mapd"
            checks.append(gate)
        }
        // Codex's sandbox can't start a dev server or a browser, so only Claude Code workers look for themselves;
        // the host still takes pictures for the reviewer whoever did the work.
        let looks = capabilities.takeScreenshots && worker.provider == .claude
        // Claude Code workers run their own commands through `run`'s sandbox; Codex already does in its own. With a web
        // front end (Platform's web helper takes its pictures) they also use the app through `browse`.
        if capabilities.useTheApp, worker.provider == .claude, config.screenshotCommand != nil {
            Screenshots.installWebHelper(supportDirectory: supportDirectory)   // the current driver beside the helper
        }
        let browses = capabilities.useTheApp && worker.provider == .claude && Screenshots.isWebHelper(config.screenshotCommand)
        // Kimi Code and agents you added run no commands (their sandbox couldn't start another): Platform runs the checks.
        let runsCommands = AgentAdapters.adapter(for: worker.provider) != nil
        let tools = !runsCommands ? nil : try? WorkerTools.make(runID: runID, worktree: worktree, checks: checks,
                                          screenshot: looks ? config.screenshotCommand : nil,
                                          screens: runDirectory.appendingPathComponent("screens", isDirectory: true),
                                          path: config.childPATH,
                                          runCommands: capabilities.runCommands && worker.provider == .claude,
                                          browse: browses ? config.screenshotCommand : nil, sandbox: checkSandbox)
        defer { tools?.remove() }
        // An Xcode project: how files join its targets and what its checks run.
        extras.workerTools = [tools?.promptBlock, XcodeProject.find(root: URL(fileURLWithPath: worktree)).map { $0.workerNotes + "\n" }]
            .compactMap { $0 }.joined(separator: "\n").nilIfEmpty
        let prompt = try Prompts.worker(task: task, ledger: ledger, worktree: worktree, baseCommit: base, retryContext: told,
                                        continuing: continuing, conflicts: conflicts, interrupted: original.attempts?.last?.interruption,
                                        outOfTime: original.attempts?.last?.outOfTime == true ? config.agentTimeoutSeconds : nil,
                                        extras: extras)
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { $0.registerRun(runID, role: .worker, provider: adapter.provider) }
        }
        let agentSleep = SleepMeter(pretending: pretendSleep)
        // Usage before and after the run: what a task here takes of this AI's windows (`QuotaPolicy.typicalUse`).
        let usageBefore = quota(worker.provider)
        let runStarted = Date()
        // The heartbeat: progress saved as the agent works, and a CLI that goes silent stopped (`silenceLimit`).
        let heartbeat = startHeartbeat(taskID, worktree: worktree, base: base, label: label, project: project)
        let result = await timed(taskID, .agent, label: label) {
            await runAgent(AgentRunRequest(
                runID: runID, adapter: adapter, executable: executable, role: .worker, model: worker.model, effort: worker.effort, prompt: prompt,
                schema: Schemas.taskReport(), cwd: worktree, environment: childEnvironment(),
                timeout: .seconds(config.agentTimeoutSeconds), runDirectory: runDirectory, cliVersion: health.version,
                capabilities: tools?.capabilities ?? RunCapabilities(), silenceLimit: stallLimit
            )) { event in
                await self.emit(.agentEvent(taskID: taskID, event))
            }
        }
        Log.agents.notice("\(label, privacy: .public) \(worker.provider.rawValue, privacy: .public) worker run ended: \(result.outcome.rawValue, privacy: .public)")
        heartbeat.cancel()
        await heartbeat.value
        // Only the run's own report counts: a reading from elsewhere (another run, Codex's session files) may not cover it.
        let usedOfQuota = hitQuotaLimit(result) ? nil : result.quota?.used(since: usageBefore, after: runStarted)
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.agentResult = result
                task.recordRunUsage(result)
                if let usedOfQuota, var attempts = task.attempts, !attempts.isEmpty {
                    attempts[attempts.count - 1].quotaUsed = usedOfQuota
                    task.attempts = attempts
                }
            }
        }
        try checkCancelled()
        switch result.outcome {
        case .success: break
        case .cancelled: throw TaskFailure("Cancelled by user.")
        // Its time limit counts only time the Mac was awake, so a timeout is the run's own and counts as a try. What it
        // had done so far is kept, though: the next attempt finishes that work instead of starting over.
        case .timeout:
            let kept = await keepUnfinishedWork(taskID, worktree: worktree, base: base, label: label, project: project)
            throw TaskFailure("The agent timed out after \(config.agentTimeoutSeconds) seconds"
                              + (kept != nil ? "; its unfinished work is kept for the next attempt." : "."),
                              retryable: true, outOfTime: kept != nil)
        case .stalled:
            throw await interrupted(taskID, by: .stall, "The agent's CLI sent nothing for \(SleepMeter.describe(stallLimit)) with nothing of its "
                                    + "own running, so it was stopped.", worktree: worktree, base: base, label: label, project: project)
        case .error:
            if hitQuotaLimit(result) {
                // A refused run never happened: the work it continued, the review it was answering and what it was told
                // stay for the run that replaces it (`keepForRepair`, `retryContext`, the follow-up review).
                let kept = await keepUnfinishedWork(taskID, worktree: worktree, base: base, label: label, project: project)
                let continued = kept ?? original.repairFrom
                if kept == nil, let continued { try? await git.pin(Self.repairRef(taskID), to: continued, in: root) }
                _ = try? await updateLedger { ledger in
                    try ledger.updateTask(taskID) { task in
                        task.repairFrom = continued
                        task.review = original.review
                        // The reviewed candidate goes back with the base it was made on (work may have merged since).
                        if let reviewed = original.candidateCommit {
                            task.candidateCommit = reviewed
                            task.baseCommit = original.baseCommit
                        }
                    }
                }
                throw TaskFailure("\(adapter.provider.displayName) reached its usage limit: \(result.error ?? "")", retryable: true,
                                  quotaLimited: true)
            }
            if agentSleep.slept {   // the connection dropped while the Mac slept
                throw await interrupted(taskID, by: .sleep, "The agent failed (\(String((result.error ?? "unknown error").prefix(160)))) "
                                        + "after the Mac slept for \(SleepMeter.describe(agentSleep.asleep)).",
                                        worktree: worktree, base: base, label: label, project: project)
            }
            throw TaskFailure("The agent failed: \(result.error ?? "unknown error")", retryable: true)
        }

        // Candidate: validate the report, confirm nothing outside the worktree moved, host commits.
        let report: TaskReport
        do { report = try ReportValidator.validate(result.structuredOutputJSON ?? "") } catch {
            throw TaskFailure("The agent's final report was rejected:\n\(error)", retryable: true)
        }
        let worktreeState = try await git.inspect(worktree)
        guard worktreeState.branch == branch, worktreeState.head == base else {
            throw TaskFailure("The agent moved the worktree's branch or HEAD. The host is the only one that commits.")
        }
        // You may have committed on the target branch meanwhile; anything else (another branch, rewritten history,
        // a rebase in progress) stops the task.
        let rootAfter = try await git.inspect(root)
        guard rootAfter.problems(targetBranch: plan.targetBranch, allowUncommitted: true).isEmpty, let headAfter = rootAfter.head,
              try await git.isAncestor(rootHead, of: headAfter, in: root) else {
            throw TaskFailure("The root repository changed while the agent was running. Inspect it before retrying.")
        }
        var committed: String
        do {
            committed = try await git.commitCandidate(worktree: worktree, message: "platform: \(label) - \(task.definition.title)")
        } catch let error as GitError {
            // The agent's own doing (nothing changed, whitespace errors, conflict markers): another attempt can fix it.
            guard let feedback = Self.candidateFeedback(error) else { throw error }
            throw TaskFailure(feedback, retryable: true)
        }
        var taskBase = base
        var stillStacked = stackedOn
        // Started on another task's candidate: once that task has merged, it moves onto what merged; until then it stays
        // on the candidate (and merges only after that task, replayed on top).
        let replay: Bool
        if let stackedOn {
            let now = await project.store.ledger.tasks(inPlan: plan.id)
            replay = now.first { $0.id == taskID }.map { Self.prerequisitesMerged($0, in: now) } ?? false
            if replay { stillStacked = nil }
            Log.scheduler.notice("\(label, privacy: .public) on \(stackedOn, privacy: .public)'s candidate: \(replay ? "it merged, replaying" : "still unmerged", privacy: .public)")
        } else {
            replay = headAfter != base
        }
        if replay {
            // Replay the task's commit on top of your new commits, then verify that.
            guard let replayed = try await git.rebaseCandidate(worktree: worktree, onto: headAfter, from: base) else {
                // Not the agent's doing: it runs again on top, its changes kept and the conflicts marked for it to resolve.
                throw await interrupted(taskID, by: .conflict, "\(plan.targetBranch) gained commits while the agent worked, and the task's "
                                        + "changes conflict with them.", worktree: worktree, base: base, label: label, project: project)
            }
            committed = replayed
            taskBase = headAfter
            try await updateLedger { ledger in try ledger.updatePlan(plan.id) { $0.expectedTargetHead = headAfter } }
            postSystemMessage(lanes > 1
                              ? "\(label) was replayed on top of the latest \(plan.targetBranch) (\(headAfter.prefix(8)), with the work merged while it ran) before verification."
                              : "\(label) was replayed on top of your new commits on \(plan.targetBranch) before verification.")
        }
        let candidate = committed
        let changed = try await git.changedFiles(repository: root, base: taskBase, candidate: candidate).map(\.path)
        let newBase = taskBase
        let stackedNow = stillStacked
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.status = .verifying
                task.report = report
                task.baseCommit = newBase
                task.stackedOn = stackedNow
                task.candidateCommit = candidate
                task.changedFiles = changed
                task.checkpoint = nil   // the candidate holds the work now
            }
        }
        try? await git.pin(Self.checkpointRef(taskID), to: nil, in: root)
        await updatePowerAndActivity()
        try checkCancelled()

        return try await checkCandidate(taskID, original: original, task: task, worker: worker, worktree: worktree, candidate: candidate,
                                        base: taskBase, changed: changed, runDirectory: runDirectory, plan: plan, project: project)
    }

    /// Verification, screenshots and the cross-review of a committed candidate, then what happens next. Also where a
    /// task resumes when Platform stopped while its candidate was being checked (`resumeChecks`): like an activity
    /// Temporal retries, it runs again from the start of the step, and like a completed one, the agent's work isn't redone.
    func checkCandidate(_ taskID: UUID, original: AgentTask, task: AgentTask, worker: ModelSelection, worktree: String,
                                candidate: String, base taskBase: String, changed: [String], runDirectory: URL, plan: ApprovedPlan,
                                project: Project) async throws -> AttemptEnd {
        let git = project.git
        let config = project.config
        let label = original.definition.id
        let capabilities = agentSettings.effectiveCapabilities
        // An AI that can only chat reads the change while the checks run; the reviewer weighs what it found
        // (`Autopilot.secondRead`). Stopped when the checks fail or this step ends without a review.
        let reading = startSecondRead(task, worker: worker, base: taskBase, candidate: candidate, worktree: worktree, project: project)
        defer { reading?.cancel() }
        // Verification: only configured commands decide.
        let verification = await timed(taskID, .checks, label: label) {
            await VerificationEngine(git: git, config: config, sandbox: checkSandbox).verify(
                taskID: taskID, worktree: worktree, candidateCommit: candidate, approvedConfigHash: plan.configHash,
                logDirectory: runDirectory
            ) { progress in
                await self.emit(.verificationProgress(taskID: taskID, progress))
            }
        }
        Log.tasks.notice("\(label, privacy: .public) verification \(verification.passed ? "passed" : "failed", privacy: .public)")
        if !verification.passed || !config.effectiveAutopilot.crossReview { reading?.cancel() }
        try checkCancelled()
        let flaky = verification.commands.filter { $0.passed && $0.failedFirstLog != nil }.map { "\"\($0.commandID)\"" }
        if !flaky.isEmpty {
            postSystemMessage("\(label): \(flaky.joined(separator: ", ")) failed once, then passed when run again on the same commit: "
                              + "a flaky check, so it counts as passing and isn't held against \(describe(worker))."
                              + (config.effectiveAutopilot.crossReview ? " The reviewer reads the failed run and judges whether the change could cause it." : ""))
        }

        // A check that fails on the commit the task started from isn't this attempt's doing: find out before blaming it.
        var baseline: (result: BaselineResult, command: String)?
        // A check that fails on the base only some of the time: the retry (and whoever reads the failure first) is told.
        var intermittent: String?
        if let failedID = Self.baselineCandidate(verification), !Self.baselineAcknowledged(original) {
            if baselineChecks[Self.baselineKey(commandID: failedID, base: taskBase, project: project)] == nil {
                postSystemMessage("\(label) failed \"\(failedID)\". Checking whether it also fails on \(plan.targetBranch) without \(label)'s change…")
            }
            if let result = await checkBaseline(commandID: failedID, base: taskBase, project: project) {
                if result.failsOnBase {
                    baseline = (result, failedID)
                } else if result.intermittent {
                    intermittent = "\"\(failedID)\" also failed once on \(plan.targetBranch) (\(taskBase.prefix(8))) without this change, then "
                        + "passed when run again there: it fails only some of the time, a flaky check. Find what makes it "
                        + "intermittent (timing, ordering, shared state) and make it deterministic without weakening what it checks."
                    postSystemMessage("\(label): \"\(failedID)\" also failed once on \(plan.targetBranch) without \(label)'s change, then "
                                      + "passed when run again there. It fails only some of the time, so \(plan.targetBranch) isn't broken: "
                                      + "a flaky check. The retry is told so.")
                }
            }
            try checkCancelled()
        }
        let flakyOnBase = intermittent
        let baselineReason = baseline.map {
            Self.baselineReason(result: $0.result, failedCommand: $0.command, base: taskBase, target: plan.targetBranch)
        }

        // What the change looks like, for interface work in a repository that can take screenshots.
        var screenshots: [String] = []
        if verification.passed, capabilities.takeScreenshots, let command = config.screenshotCommand,
           Self.touchesInterface(task.definition, changed: changed) {
            let shot = await timed(taskID, .screenshots, label: label) {
                await takeScreenshots(command, worktree: worktree,
                                      into: runDirectory.appendingPathComponent("host-screens", isDirectory: true),
                                      logURL: runDirectory.appendingPathComponent("screenshots.log"))
            }
            screenshots = shot.pictures
            if let problem = shot.problem { postSystemMessage("\(label): no screenshots for review, \(problem).") }
            try checkCancelled()
        }
        let pictures = screenshots

        // A second AI reviews what passed. It can send the task back, never merge it.
        var review: TaskReview?
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.verification = verification
                task.screenshots = pictures.isEmpty ? nil : pictures
            }
        }
        // Passed every check: work that builds on it can start on top now, while it is reviewed (`PlanLanes.stackBase`).
        if verification.passed, lanes > 1, config.effectiveAutopilot.stacks { await scheduleNext(userInitiated: false) }
        if verification.passed, config.effectiveAutopilot.crossReview, let reviewed = await project.store.ledger.task(taskID) {
            // A review round: the reviewer rules on each issue it asked to have fixed, first (`AgentTask.answering`, kept
            // through a fix that failed its checks).
            var previous = reviewed.answering.map {
                Prompts.PreviousReview(review: $0, round: max(1, Self.reviewRoundsUsed(original)), of: Self.reviewRounds)
            }
            // What the fix changed since the version the last review read, when both sit on the same commit. (A review
            // from before it recorded its candidate read the previous attempt's.)
            let readCommit = reviewed.answering?.candidate
                ?? (Self.lastRun(original)?.outcome == .changesRequested ? original.candidateCommit : nil)
            let readBase = reviewed.answering?.candidate != nil ? reviewed.answering?.base : original.baseCommit
            if previous != nil, let readCommit, readCommit != candidate, readBase == taskBase,
               let fix = try? await git.diff(repository: project.repositoryRoot, taskID: taskID, base: readCommit, candidate: candidate) {
                previous?.fixStat = fix.stat
                previous?.fixDiff = fix.unified
            }
            let following = previous
            // The teammate's read, when it was started beside the checks: waited for at most its own time limit, and
            // stopped with the task.
            let read: SecondRead? = if let reading {
                await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
            } else {
                nil
            }
            try checkCancelled()
            let outcome = try await timedThrowing(taskID, .review, label: label) {
                try await reviewHandingOver(task: reviewed, worker: worker, config: config, label: label, waits: true) {
                    try await crossReview(task: reviewed, worker: worker, base: taskBase, candidate: candidate,
                                          worktree: worktree, project: project, screenshots: pictures, followingUp: following,
                                          secondRead: read)
                }
            }
            Log.tasks.notice("\(label, privacy: .public) review: \(outcome.review?.verdict.rawValue ?? "none", privacy: .public)")
            await updatePowerAndActivity()
            try checkCancelled()
            review = outcome.review
            // A plan that merges as it goes never merges a change no AI could review (`mergesWhenReady`): it waits for you.
            if let note = outcome.note {
                postSystemMessage("\(label): \(note) " + (plan.mergeWhenReady == true
                    ? "It doesn't merge by itself unreviewed: merge it from its task page, or review it again there."
                    : "It is offered for merge unreviewed."))
            }
        }
        let unreviewed = verification.passed && config.effectiveAutopilot.crossReview && review == nil
        let finalReview = review
        let policy = config.effectiveAutopilot
        // A review that asks for changes goes back to the AI that wrote the change, for another round with the reviewer.
        let current = await project.store.ledger.task(taskID)
        let roundLeft = current.map { Self.anotherReviewRound($0, policy: policy) } ?? false
        let attemptsLeft = current.map { $0.attempt - Self.uncountedAttempts($0) <= policy.retries } ?? false
        let sendBack = review?.verdict == .requestChanges && roundLeft
        let sendBackReason = "Review by \(review.map { describe($0.reviewer) } ?? "a second AI") asked for changes: \(review?.summary ?? "")"
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.verification = verification
                task.review = finalReview
                // The review ruled on what this attempt answered; a fix that failed its checks still answers it.
                if finalReview != nil { task.answering = nil }
                task.finishedAt = Date()
                if verification.passed, sendBack {
                    task.status = .failed
                    task.failureReason = sendBackReason
                } else if verification.passed {
                    task.status = .readyToMerge
                } else if let baselineReason {
                    task.status = .failed
                    task.failureReason = baselineReason
                } else {
                    task.status = .failed
                    let failed = verification.commands.first { !$0.passed }
                    task.failureReason = [verification.failure
                        ?? failed.map { "Verification failed at \"\($0.commandID)\"\($0.timedOut ? " (timed out)" : "")." }
                        ?? (verification.mapd.status == .failed ? "Map'd failed: \(verification.mapd.error ?? "non-zero exit")" : "Verification failed."),
                        flakyOnBase].compactMap { $0 }.joined(separator: " ")
                }
            }
        }
        if verification.passed, sendBack { return .changesRequested }
        if verification.passed {
            // The user lets work that passes every check merge once the review rounds are used up: no waiting for them.
            let mergesAnyway = plan.mergeWhenReady == true && policy.mergesOnPass
            if let review, review.verdict == .requestChanges {
                if mergesAnyway {
                    postSystemMessage(Self.mergingWithConcerns(label, on: nil, review: review, checkedAtEnd: policy.resultsChecked,
                                                               describe: describe))
                } else {
                    let after = policy.retries > 0 ? "after \(Self.reviewRounds) review rounds" : "and automatic retries are off"
                    postSystemMessage("\(label) passed verification, but \(describe(review.reviewer)) still has concerns \(after). Read the review on its task page before merging.")
                }
            }
            if plan.mergeWhenReady != true || (review?.verdict == .requestChanges && !mergesAnyway) || unreviewed {
                attention("\(label) is ready to merge", task.definition.title)
            }
            return .ready
        }
        if let baseline {
            baselineHold = BaselineHold(planID: plan.id, head: taskBase, configHash: ConfigHash.compute(config))
            postSystemMessage(Self.baselineMessage(label: label, result: baseline.result, failedCommand: baseline.command, base: taskBase,
                                                   target: plan.targetBranch, worker: describe(worker)))
            attention("\(label) stopped: a check fails on \(plan.targetBranch) too", task.definition.title)
            return .baselineFailed
        }
        if policy.retries == 0 || !attemptsLeft { attention("\(label) failed verification", task.definition.title) }
        return .verificationFailed
    }

    // MARK: - User actions on tasks

    func cancelTask(_ taskID: UUID) async throws {
        let project = try requireProject()
        if let work = activeRuns[taskID] {
            work.cancel()
            return
        }
        guard let task = await project.store.ledger.task(taskID) else { throw EngineError("Unknown task.") }
        guard task.status == .readyToMerge, !merging else { throw EngineError("\(task.definition.id) is not running.") }
        // Rejecting a candidate the user reviewed and does not want.
        await failTask(taskID, reason: "Rejected by user.")
    }

    /// You committed on the target branch while a finished task was being checked: run it again on top of your
    /// commits, keeping its work (a repair with nothing to fix unless your commits changed something it relies on).
    func replayOnNewTarget(_ taskID: UUID, because reason: String? = nil) async -> Bool {
        guard let project, let task = await project.store.ledger.task(taskID), let candidate = task.candidateCommit else { return false }
        do {
            try await project.git.pin(Self.repairRef(taskID), to: candidate, in: project.repositoryRoot)
            try await removeTaskWorktree(task, project: project)
        } catch {
            return false
        }
        _ = try? await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.status = .queued
                task.worktreePath = nil
                task.branch = nil
                task.repairFrom = candidate
            }
        }
        postSystemMessage("\(task.definition.id): " + (reason ?? "\(project.config.targetBranch) gained your commits while it was being checked")
                          + ", so it runs again on top of them, keeping its work (its AI resolves any conflicts), and is checked again.")
        await scheduleNext(userInitiated: true)
        return true
    }

    private func removeTaskWorktree(_ task: AgentTask, project: Project) async throws {
        do {
            if let worktree = task.worktreePath { try await project.git.removeWorktree(repository: project.repositoryRoot, path: worktree) }
            if let branch = task.branch { try await project.git.deleteBranch(repository: project.repositoryRoot, branch: branch, force: task.status != .merged) }
        } catch {
            throw EngineError("Could not remove the worktree: \(error)")
        }
    }

    func discardWorktree(_ taskID: UUID) async throws {
        let project = try requireProject()
        guard let task = await project.store.ledger.task(taskID) else { throw EngineError("Unknown task.") }
        guard activeRuns[taskID] == nil, !merging else { throw EngineError("\(task.definition.id) is still in use.") }
        guard task.status == .failed || task.status == .merged else {
            throw EngineError("Only failed tasks (or merged tasks with leftover files) can be discarded.")
        }
        try await removeTaskWorktree(task, project: project)
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.worktreePath = nil
                task.branch = nil
                task.cleanupError = nil
            }
        }
    }

    /// Commits you made on the target on top of the plan's merged work become what the plan builds on
    /// (`expectedTargetHead`): a task that starts builds on them, and one waiting to merge is replayed on them
    /// (`restackIfNeeded`), checked and reviewed again. Returns the new head when there was something to take in; a
    /// target that no longer contains the plan's work is left for the merge to refuse.
    @discardableResult
    func adoptOwnCommits(_ plan: ApprovedPlan, project: Project) async throws -> String? {
        let root = project.repositoryRoot
        guard let head = try? await project.git.head(root), head != plan.expectedTargetHead,
              try await project.git.isAncestor(plan.expectedTargetHead, of: head, in: root) else { return nil }
        try await updateLedger { ledger in try ledger.updatePlan(plan.id) { $0.expectedTargetHead = head } }
        return head
    }

    /// Failed -> queued with the failure carried into the next prompt. Also starts a queued
    /// task by hand when automatic start is off.
    func retryTask(_ taskID: UUID) async throws {
        let project = try requireProject()
        let ledger = await project.store.ledger
        guard let task = ledger.task(taskID) else { throw EngineError("Unknown task.") }
        guard ledger.activePlanID == task.planID else { throw EngineError("\(task.definition.id) belongs to a plan that is no longer active.") }
        guard activeRuns[taskID] == nil, !merging, lanes > 1 || activeRuns.isEmpty else { throw EngineError("Another task is running.") }
        // You retried: a usage limit you may have lifted since is tried again rather than waited out.
        forgetUsageLimits()
        if task.status == .queued {
            if task.retryAfter != nil {
                try await updateLedger { ledger in try ledger.updateTask(taskID) { $0.retryAfter = nil } }
            }
            await scheduleNext(userInitiated: true)
            return
        }
        if task.status == .readyToMerge, task.review == nil, task.verification?.passed == true,
           project.config.effectiveAutopilot.crossReview {
            try await reviewAgain(task)
            return
        }
        guard task.status == .failed else { throw EngineError("\(task.definition.id) is \(task.status.label.lowercased()); only failed tasks can be retried.") }
        // You retried: whatever made a check fail on the target may be fixed now, so it is checked afresh.
        baselineHold = nil
        baselineChecks = [:]
        let repairFrom = await keepForRepair(task)
        try await removeTaskWorktree(task, project: project)
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.status = .queued
                task.worktreePath = nil
                task.branch = nil
                task.repairFrom = repairFrom
            }
        }
        await scheduleNext(userInitiated: true)
    }

    /// A change that passed its checks but that no AI could review (`mergesWhenReady` holds it): its checks and review
    /// run again on the same commit in its worktree, the agent not run again (`resumeChecks`). The attempt is reopened,
    /// so what the review says counts like any review of it (one asking for changes is a review round), and no try is used.
    func reviewAgain(_ task: AgentTask) async throws {
        // Back to being checked (a crash here resumes the checks like any), then queued for them.
        try await updateLedger { ledger in try ledger.updateTask(task.id) { $0.status = .verifying } }
        try await updateLedger { ledger in
            try ledger.updateTask(task.id) { task in
                task.status = .queued
                task.resumeChecks = true
                task.retryAfter = nil
                task.verification = nil
                task.screenshots = nil
                if var attempts = task.attempts, let last = attempts.indices.last, attempts[last].outcome != .running {
                    attempts[last].outcome = .running
                    attempts[last].note = nil
                    attempts[last].finishedAt = nil
                    task.attempts = attempts
                }
            }
        }
        postSystemMessage("\(task.definition.id) is checked and reviewed again on the same work; the AI that wrote it isn't run again.")
        await scheduleNext(userInitiated: true)
    }

    // MARK: - Merge

    /// `automatic`: the plan was approved to merge as it goes, so say what landed in its chat.
    func mergeTask(_ taskID: UUID, automatic: Bool = false) async throws {
        let project = try requireProject()
        guard !merging, activeRuns[taskID] == nil, lanes > 1 || automatic || activeRuns.isEmpty else {
            throw EngineError("Wait for the current work to finish.")
        }
        guard journalProblem == nil else { throw EngineError(journalProblem ?? "") }
        merging = true   // taken before the first await, so two merges never interleave
        await updatePowerAndActivity()
        func release() async {
            merging = false
            await updatePowerAndActivity()
        }
        var ledger = await project.store.ledger
        guard let original = ledger.task(taskID) else {
            await release()
            throw EngineError("Unknown task.")
        }
        guard let activePlan = ledger.activePlan, activePlan.id == original.planID else {
            await release()
            throw EngineError("\(original.definition.id)'s plan is not active.")
        }
        // Never ahead of what it builds on: a task stacked on another's candidate would carry that unmerged work along.
        let planTasks = ledger.tasks(inPlan: activePlan.id)
        guard Self.prerequisitesMerged(original, in: planTasks) else {
            await release()
            let waits = DependencyCheck.unmet(original, in: planTasks).joined(separator: ", ")
            throw EngineError("\(original.definition.id) builds on \(waits), which \(waits.contains(",") ? "haven't" : "hasn't") merged yet. It merges right after.")
        }

        // Commits you made on the target since this task was checked: taken in, so it is replayed on them below like on
        // the plan's merged work. Otherwise a task stacked on work that has since merged could never merge on top of
        // them, and nothing else could take them in while it waits.
        var plan = activePlan
        do {
            if try await adoptOwnCommits(activePlan, project: project) != nil, let current = await project.store.ledger.activePlan {
                plan = current
            }
        } catch {
            await release()
            throw EngineError("\(error)")
        }

        // Parallel lanes: another task merged after this one was checked. Replay it on top and verify it again first.
        switch await restackIfNeeded(original, plan: plan, project: project, automatic: automatic) {
        case .unchanged, .restacked:
            break
        case .conflicted:
            await release()
            if await replayOnNewTarget(taskID, because: "its changes conflict with work merged on \(activePlan.targetBranch) after it was checked") {
                return
            }
            await refreshRepositoryStatus()
            throw EngineError("\(original.definition.id)'s changes conflict with work merged after it was checked. Retry it from its task page.")
        case .failed(let reason):
            await release()
            await refreshRepositoryStatus()
            if await autoRetry(taskID) { return }
            startDiagnosis(taskID)
            await scheduleNext(userInitiated: false)
            if automatic { return }
            throw EngineError(reason)
        case .concerns(let message), .held(let message):
            await release()
            await refreshRepositoryStatus()
            await scheduleNext(userInitiated: false)
            if automatic { return }
            throw EngineError(message)
        case .error(let message):
            await release()
            await refreshRepositoryStatus()
            throw EngineError(message)
        }

        ledger = await project.store.ledger
        guard let task = ledger.task(taskID), let current = ledger.activePlan, current.id == task.planID else {
            await release()
            throw EngineError("\(original.definition.id)'s plan is not active.")
        }
        plan = current
        guard let candidate = task.candidateCommit else {
            await release()
            throw EngineError("\(task.definition.id) has no candidate.")
        }
        let manager = MergeManager(git: project.git, paths: project.paths)
        let mergeClock = PhaseClock.start(.merge, label: task.definition.id)
        do {
            try await manager.merge(task: task, plan: plan, repository: project.repositoryRoot,
                                    currentConfigHash: ConfigHash.compute(project.config))
        } catch {
            Log.merge.error("\(task.definition.id, privacy: .public) merge failed: \(String(describing: error), privacy: .private)")
            await recordPhase(taskID, mergeClock.end())
            merging = false
            await updatePowerAndActivity()
            if let mergeError = error as? MergeError, mergeError.invalidatesCandidate {
                await failTask(taskID, reason: mergeError.message)
                if mergeError.targetAdvanced, await replayOnNewTarget(taskID) { return }
            }
            await refreshRepositoryStatus()
            throw EngineError("\(error)")
        }

        do {
            try await recordMerge(task: task, planID: plan.id, candidate: candidate)
        } catch {
            // HEAD already moved. The journal stays, and the next launch finishes the ledger write.
            merging = false
            journalProblem = "A merge reached git but not the ledger. Relaunch Platform to reconcile it."
            await updatePowerAndActivity()
            await refreshRepositoryStatus()
            throw EngineError("The merge succeeded in git, but the ledger could not be written: \(error)")
        }
        manager.clearJournal()

        if let cleanupError = await manager.cleanUp(task: task, repository: project.repositoryRoot) {
            _ = try? await updateLedger { ledger in try ledger.updateTask(taskID) { $0.cleanupError = cleanupError } }
        } else {
            _ = try? await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.worktreePath = nil
                    task.branch = nil
                }
            }
        }
        await recordPhase(taskID, mergeClock.end())
        Log.merge.notice("\(task.definition.id, privacy: .public) merged\(automatic ? " automatically" : "", privacy: .public)")
        merging = false
        await updatePowerAndActivity()
        guard self.project?.store === project.store else { return }
        await refreshRepositoryStatus()
        guard self.project?.store === project.store else { return }
        var news: [String] = []
        if automatic {
            let files = task.changedFiles.count
            var detail = ["\(describe(task.assignee))", "\(files) file\(files == 1 ? "" : "s")"]
            if let review = task.review, review.verdict == .approve { detail.append("approved by \(review.reviewer.provider.displayName)") }
            let attempts = task.attempt > 1 ? ", attempt \(task.attempt)" : ""
            news.append("\(task.definition.id) merged: \(task.definition.title) (\(detail.joined(separator: ", "))\(attempts)).")
        }
        if let review = task.review, let followUps = review.followUps, !followUps.isEmpty {
            news.append("\(describe(review.reviewer)) noted for later (not blocking):\n"
                        + followUps.prefix(6).map { "- " + ($0.count > 300 ? String($0.prefix(300)) + "…" : $0) }.joined(separator: "\n"))
        }
        if !news.isEmpty { postSystemMessage(news.joined(separator: "\n")) }
        await scheduleNext(userInitiated: false, from: project)
    }

    enum Restack: Equatable {
        case unchanged, restacked, conflicted
        /// The re-check failed and the task was marked failed (a retry may fix it).
        case failed(String)
        /// It passed, but the re-review still has concerns after the review rounds: it waits for you.
        case concerns(String)
        /// It passed, but no AI could read it again: it doesn't merge on the review of the version before the replay. It
        /// is checked again when an AI is back from its usage limit, or waits for you.
        case held(String)
        case error(String)
    }

    /// Parallel lanes: the plan merged other work after this candidate was checked. The host replays the candidate on
    /// the new HEAD in the task's own worktree and runs the verification commands again; then a second AI reads it again
    /// with what merged ahead, for how the two fit together. Commits you made on the target are taken in first
    /// (`adoptOwnCommits`), so they are replayed on the same way.
    private func restackIfNeeded(_ task: AgentTask, plan: ApprovedPlan, project: Project, automatic: Bool) async -> Restack {
        let git = project.git
        let root = project.repositoryRoot
        // A stacked task's base is the candidate it started on, which isn't on the branch when that task changed before
        // merging: only its own commits are replayed.
        guard task.status == .readyToMerge, let base = task.baseCommit, let worktree = task.worktreePath,
              let head = try? await git.head(root), head != base, head == plan.expectedTargetHead else { return .unchanged }
        if task.stackedOn == nil {
            guard (try? await git.isAncestor(base, of: head, in: root)) == true else { return .unchanged }
        }
        let label = task.definition.id
        let taskID = task.id
        restacking = taskID
        defer { restacking = nil }
        await updatePowerAndActivity()

        let replayed: String?
        do { replayed = try await git.rebaseCandidate(worktree: worktree, onto: head, from: base) } catch {
            return .error("\(label) could not be replayed on the latest \(plan.targetBranch): \(error)")
        }
        guard let replayed else {
            await failTask(taskID, reason: "\(label)'s changes conflict with work merged on \(plan.targetBranch) after it was checked.")
            return .conflicted
        }
        let changed = (try? await git.changedFiles(repository: root, base: head, candidate: replayed).map(\.path)) ?? task.changedFiles
        let reviews = project.config.effectiveAutopilot.crossReview && task.review != nil
        let ledger: Ledger
        do {
            // The review read the version before the replay: it goes now, durably, so nothing (a restart included) can
            // merge the replayed change on it. The task stays "verifying" until it is reviewed again, so a restart
            // checks it again (`resumeInterrupted`).
            ledger = try await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.status = .verifying
                    task.baseCommit = head
                    task.stackedOn = nil
                    task.candidateCommit = replayed
                    task.changedFiles = changed
                    task.verification = nil
                    task.review = nil
                }
            }
        } catch {
            return .error("\(error)")
        }
        // What merged ahead: the plan's merged tasks whose commits the old base doesn't contain. (Not by time: a task
        // can finish just after another merged and still have been checked on the commit before it.)
        var since: [String] = []
        for merged in ledger.tasks(inPlan: plan.id) where merged.status == .merged && merged.id != taskID {
            guard let commit = merged.candidateCommit else { continue }
            if (try? await git.isAncestor(commit, of: base, in: root)) == false { since.append(merged.definition.id) }
        }
        let what = since.isEmpty ? "your commits on \(plan.targetBranch)" : since.joined(separator: ", ")
        postSystemMessage("\(label) was checked before \(what) merged, so it was replayed on top and is being verified"
                          + (reviews ? " and reviewed again." : " again."))
        await updatePowerAndActivity()

        let directory = project.paths.runDirectory(task.runID ?? UUID()).appendingPathComponent("recheck-\(head.prefix(8))", isDirectory: true)
        let verification = await timed(taskID, .checks, label: label) {
            await VerificationEngine(git: git, config: project.config, sandbox: checkSandbox).verify(
                taskID: taskID, worktree: worktree, candidateCommit: replayed, approvedConfigHash: plan.configHash, logDirectory: directory
            ) { progress in
                await self.emit(.verificationProgress(taskID: taskID, progress))
            }
        }
        let failed = verification.commands.first { !$0.passed }
        let reason = "Verified again on top of \(what) (\(plan.targetBranch) at \(head.prefix(8))), \(label) no longer passes"
            + (failed.map { " \"\($0.commandID)\"\($0.timedOut ? " (timed out)" : "")" } ?? "")
            + (verification.failure.map { ": \($0)" } ?? ".")
        do {
            try await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.verification = verification
                    if verification.passed {
                        if !reviews { task.status = .readyToMerge }
                    } else {
                        task.status = .failed
                        task.failureReason = reason
                        task.finishedAt = Date()
                        Self.markLastAttempt(&task, .failed, note: reason)
                    }
                }
            }
        } catch {
            return .error("\(error)")
        }
        guard verification.passed else {
            postSystemMessage(reason)
            attention("\(label) failed verification", reason)
            return .failed(reason)
        }
        guard reviews else { return .restacked }

        // A second AI reads it again, with what merged ahead of it.
        let policy = project.config.effectiveAutopilot
        guard let current = await project.store.ledger.task(taskID) else { return .error("\(label) disappeared.") }
        let aheadTasks = ledger.tasks(inPlan: plan.id).filter { since.contains($0.definition.id) }.map { ahead in
            "\(ahead.definition.id) \(ahead.definition.title)"
                + (ahead.changedFiles.isEmpty ? "" : " (\(ahead.changedFiles.prefix(8).joined(separator: ", ")))")
        }
        let aheadDiff = try? await git.diff(repository: root, taskID: taskID, base: base, candidate: head)
        let mergedAhead = Prompts.MergedAhead(tasks: aheadTasks.isEmpty ? ["newer commits on \(plan.targetBranch)"] : aheadTasks,
                                              stat: aheadDiff?.stat ?? "", diff: aheadDiff?.unified ?? "")
        let worker = current.worker ?? ModelSelection(provider: current.definition.agent)
        let outcome: ReviewOutcome
        do {
            outcome = try await timedThrowing(taskID, .review, label: label) {
                try await reviewHandingOver(task: current, worker: worker, config: project.config, label: label, waits: false) {
                    try await crossReview(task: current, worker: worker, base: head, candidate: replayed, worktree: worktree,
                                          project: project, mergedAhead: mergedAhead, numberingAfter: task.review)
                }
            }
        } catch {
            // Unreviewed, it waits for you (`mergesWhenReady`).
            _ = try? await updateLedger { ledger in try ledger.updateTask(taskID) { $0.status = .readyToMerge } }
            return .error("\(label)'s re-review stopped: \(error)")
        }
        guard let review = outcome.review else {
            return await holdUnreviewed(current, worker: worker, outcome: outcome, label: label, project: project)
        }
        let blocked = review.verdict == .requestChanges
        let attemptsLeft = Self.anotherReviewRound(current, policy: policy)
        let asked = "Re-reviewed on top of \(what), \(describe(review.reviewer)) asked for changes: \(review.summary)"
        do {
            try await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.review = review
                    task.status = .readyToMerge
                    guard blocked else { return }
                    Self.markLastAttempt(&task, .changesRequested, note: review.issues.first ?? review.summary)
                    if attemptsLeft {
                        task.status = .failed
                        task.failureReason = asked
                        task.finishedAt = Date()
                    }
                }
            }
        } catch {
            return .error("\(error)")
        }
        guard blocked else {
            postSystemMessage("\(label) re-reviewed on top of \(what) by \(describe(review.reviewer)): approved.")
            return .restacked
        }
        if attemptsLeft {
            postSystemMessage(asked)
            return .failed(asked)
        }
        if automatic, policy.mergesOnPass, plan.mergeWhenReady == true {
            postSystemMessage(Self.mergingWithConcerns(label, on: "on top of \(what)", review: review, checkedAtEnd: policy.resultsChecked,
                                                       describe: describe))
            return .restacked
        }
        let concern = "\(label) passes verification on top of \(what), but \(describe(review.reviewer)) has concerns "
            + (policy.retries > 0 ? "after \(Self.reviewRounds) review rounds" : "and automatic retries are off")
            + ": \(review.summary) Read the review on its task page; merging it again takes it as it is."
        postSystemMessage(concern)
        attention("\(label) needs you", "Concerns after replaying it on top of \(what).")
        return .concerns(concern)
    }

    /// The re-review of a replayed change couldn't run. The review it had read the version before the replay (cleared
    /// when the replay began), so the change never merges on it: with no review it doesn't merge by itself
    /// (`mergesWhenReady`). When the reviewers are out of usage (one refused, or every AI was already at its limit), its
    /// checks run again by themselves when the first is back (`resumeChecks`, in its worktree, the agent not run again;
    /// the attempt is reopened, so what that review says counts like any review of it); anything else waits for you.
    private func holdUnreviewed(_ task: AgentTask, worker: ModelSelection, outcome: ReviewOutcome, label: String,
                                project: Project) async -> Restack {
        let now = Date()
        let back: Date? = (outcome.limited ?? everyAILimited(now: now)?.provider).map { limited in
            [reviewer(for: task, worker: worker, config: project.config).flatMap { limitEnds($0.provider, now: now) },
             everyAILimited(now: now)?.until, limitEnds(limited, now: now)].compactMap { $0 }.min()
                ?? now.addingTimeInterval(Self.recheckWait)
        }
        do {
            try await updateLedger { ledger in
                try ledger.updateTask(task.id) { task in
                    task.review = nil
                    guard let back else {
                        task.status = .readyToMerge
                        return
                    }
                    task.status = .queued
                    task.resumeChecks = true
                    task.retryAfter = back
                    if var attempts = task.attempts, !attempts.isEmpty {
                        attempts[attempts.count - 1].outcome = .running
                        attempts[attempts.count - 1].note = nil
                        attempts[attempts.count - 1].finishedAt = nil
                        task.attempts = attempts
                    }
                }
            }
        } catch {
            return .error("\(error)")
        }
        let why = "\(label): \(outcome.note ?? "The re-review after the replay could not run.") It doesn't merge on the review "
            + "of the version before the replay"
        guard let back else {
            let message = why + ", nor by itself unreviewed: merge it from its task page, or review it again there."
            postSystemMessage(message)
            attention("\(label) needs you", "No AI could review it again after the replay.")
            return .held(message)
        }
        let message = why + ": it is verified and reviewed again at \(Self.clock(back, now: now)), when an AI is back from its usage limit."
        postSystemMessage(message)
        wakeScheduler(at: back)
        return .held(message)
    }

    /// How long a replayed change waits to be checked again when its reviewers' limits don't say when they lift.
    static let recheckWait: TimeInterval = 15 * 60

    /// A change that passes every check merging with the reviewer's last concerns: what the chat says.
    /// `checkedAtEnd`: the check of the finished plan reads its open concerns again (`Engine.openConcerns`).
    static func mergingWithConcerns(_ label: String, on: String?, review: TaskReview, checkedAtEnd: Bool,
                                    describe: (ModelSelection) -> String) -> String {
        let list = review.issues.prefix(6).map { "- " + ($0.count > 300 ? String($0.prefix(300)) + "…" : $0) }.joined(separator: "\n")
        return "\(label) passes every check\(on.map { " " + $0 } ?? ""). \(describe(review.reviewer)) still has concerns after its review rounds, "
            + "so it merges as it is (Settings → \"Merge when checks pass\") and "
            + (checkedAtEnd ? "the check at the end of the plan reads them again (any still real go into a follow-up plan for you to approve)"
                : "they're noted for later")
            + (list.isEmpty ? ": \(review.summary)" : ":\n" + list)
    }

    /// The re-check after a replay can still stop an attempt that had passed: the record says so.
    static func markLastAttempt(_ task: inout AgentTask, _ outcome: TaskAttempt.Outcome, note: String) {
        guard var attempts = task.attempts, !attempts.isEmpty else { return }
        attempts[attempts.count - 1].outcome = outcome
        attempts[attempts.count - 1].note = String(note.split(separator: "\n").first ?? "").prefix(240).description
        task.attempts = attempts
    }

    /// The ledger half of a merge: status, promotion (exactly once) and the new expected HEAD.
    func recordMerge(task: AgentTask, planID: UUID, candidate: String) async throws {
        let project = try requireProject()
        var preview = await project.store.ledger
        let conflicts = task.report.map { preview.promote($0, sourceTaskID: task.definition.id) } ?? []
        let taskID = task.id
        try await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                task.status = .merged
                task.mergedAt = AtomicJSON.ledgerTimestamp()
                task.failureReason = nil
            }
            try ledger.updatePlan(planID) { $0.expectedTargetHead = candidate }
            if let report = task.report { _ = ledger.promote(report, sourceTaskID: task.definition.id) }
        }
        if !conflicts.isEmpty {
            let list = conflicts.map { "\($0.kind) \($0.existingID) (\"\($0.title)\")" }.joined(separator: ", ")
            postSystemMessage("\(task.definition.id) proposed changing existing entries: \(list). They were not applied. Edit the project context by hand if you agree with the change.")
        }
        await adoptScreenshotCommand(addedBy: task)
    }

    /// A merged task that gave the repository a way to take screenshots (the hook `ScreenshotHook.planRequest` asks
    /// for, a screenshots script, a web front end at the top or in a subfolder, a static site): Platform uses it from
    /// now on, unless a screenshot command is already set. Only what the task brought in, so one you had and removed
    /// from the settings stays removed.
    func adoptScreenshotCommand(addedBy task: AgentTask) async {
        guard let project, project.config.screenshotCommand == nil, let base = task.baseCommit else { return }
        let root = URL(fileURLWithPath: project.repositoryRoot)
        let helper = Screenshots.installWebHelper(supportDirectory: supportDirectory)
        guard let found = Screenshots.find(root: root, executables: project.config.executables, helper: helper,
                                           xcodeHelper: XcodeHelper.install(supportDirectory: supportDirectory)) else { return }
        let before = try? await project.git.check(["show", "\(base):\(found.source)"], in: project.repositoryRoot)
        guard !found.alreadyThere(before: before) else { return }

        var config = project.config
        config.screenshotCommand = found.command
        config.screenshotCommandSeen = true
        let id = task.definition.id
        let what = switch found.kind {
        case .hook: "\(id) added \(found.source), so Platform takes screenshots with it from now on: workers look at their changes and reviewers of interface work see them"
        case .script: "\(id) added a screenshots script to package.json, so Platform takes screenshots with it from now on: workers look at their changes and reviewers of interface work see them"
        case .web: "\(id) made \(found.folder ?? "the repository") a web front end, so Platform takes screenshots of it from now on: it starts the dev server and uses a browser already on this Mac"
        case .site: "\(id) added \(found.source), so Platform takes screenshots of it from now on with a browser already on this Mac"
        case .xcode: "\(id) added an iOS app, so Platform takes screenshots of it from now on: it builds the app and opens it on a simulator of its own"
        }
        // A front end in a subfolder needs its dependencies in every task's worktree, which a setup command installs.
        // Setup is part of what a plan was approved with, so during a plan it is added once the plan finishes.
        var setupNote = ""
        if found.kind == .web, let folder = found.folder {
            let install = CommandDetector.frontEndInstall(root: root, folder: folder, executables: config.executables, setup: config.setupCommands)
            if !install.isEmpty {
                if await project.store.ledger.activePlan == nil {
                    config.setupCommands += install
                    setupNote = " Setup now installs its dependencies (\(install.map(\.displayString).joined(separator: ", ")))."
                } else {
                    config.pendingFrontEndSetup = folder
                    setupNote = " A setup command that installs its dependencies is added when this plan finishes."
                }
            }
        }
        do {
            try await applyConfig(config)
            postSystemMessage(what + " (Settings → Commands)." + setupNote)
        } catch {
            postSystemMessage("\(id) added \(found.source), but it couldn't be saved as the screenshot command: \(error)")
        }
    }

    /// The setup command for a subfolder front end adopted during a plan, once no plan is active.
    func applyPendingFrontEndSetup() async {
        guard let project, let folder = project.config.pendingFrontEndSetup,
              await project.store.ledger.activePlan == nil else { return }
        var config = project.config
        config.pendingFrontEndSetup = nil
        let install = CommandDetector.frontEndInstall(root: URL(fileURLWithPath: project.repositoryRoot), folder: folder,
                                                      executables: config.executables, setup: config.setupCommands)
        config.setupCommands += install
        do {
            try await applyConfig(config)
            if !install.isEmpty {
                postSystemMessage("Setup now installs \(folder)'s dependencies (\(install.map(\.displayString).joined(separator: ", "))), so screenshots of it work in every task's worktree (Settings → Commands).")
            }
        } catch {
            postSystemMessage("Couldn't add a setup command for \(folder)'s dependencies: \(error)")
        }
    }

    // MARK: - Crash recovery (SPEC §5.5)

    /// Returns whether an interrupted task was queued to resume.
    @discardableResult
    func recover() async -> Bool {
        guard let project else { return false }
        let manager = MergeManager(git: project.git, paths: project.paths)
        var notes: [String] = []

        // 1. Reconcile an interrupted merge first.
        if let journal = manager.pendingJournal() {
            let ledger = await project.store.ledger
            switch await manager.resolve(journal, repository: project.repositoryRoot) {
            case .merged:
                if let task = ledger.task(journal.taskID), task.status == .readyToMerge {
                    do {
                        try await recordMerge(task: task, planID: task.planID, candidate: journal.candidateCommit)
                        manager.clearJournal()
                        if await manager.cleanUp(task: task, repository: project.repositoryRoot) == nil {
                            _ = try? await updateLedger { ledger in
                                try ledger.updateTask(task.id) { task in
                                    task.worktreePath = nil
                                    task.branch = nil
                                }
                            }
                        }
                        notes.append("Finished recording \(task.definition.id)'s merge, which was interrupted.")
                    } catch {
                        journalProblem = "An interrupted merge could not be recorded: \(error)"
                    }
                } else {
                    manager.clearJournal()   // the ledger already has it
                }
            case .neverHappened:
                manager.clearJournal()
                notes.append("An interrupted merge never reached git; nothing was changed.")
            case .manual(let reason):
                journalProblem = "An interrupted merge needs you: \(reason) Resolve it by hand, then delete \(project.paths.pendingMerge.path)."
            }
        }

        // 2. Nothing of the last Platform's is running any more (`ProcessLeases` stopped what it left behind), so each
        // task it was running resumes from the last step the ledger recorded (Engine+Durability).
        let (resumeNotes, resumed) = await resumeInterrupted(project: project)
        notes += resumeNotes

        // 3. Re-check candidates that were waiting for review.
        for task in await project.store.ledger.tasks where task.status == .readyToMerge {
            var problem: String?
            if let candidate = task.candidateCommit, let worktree = task.worktreePath, let verification = task.verification {
                if verification.commit != candidate || !verification.passed {
                    problem = "its verification record does not match the candidate"
                } else if let state = try? await project.git.inspect(worktree) {
                    if state.head != candidate || !state.isClean { problem = "its worktree no longer matches the verified candidate" }
                } else {
                    problem = "its worktree is missing"
                }
            } else {
                problem = "its candidate record is incomplete"
            }
            if let problem {
                await failTask(task.id, reason: "No longer mergeable after relaunch: \(problem).")
                notes.append("\(task.definition.id) was waiting to merge, but \(problem).")
            }
        }
        if !notes.isEmpty { postSystemMessage("Recovered after restart:\n" + notes.map { "• \($0)" }.joined(separator: "\n")) }
        return resumed
    }
}

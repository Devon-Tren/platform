import Foundation
import PlatformKit

/// Work that survives Platform stopping, modelled on how Temporal keeps workflows running through worker crashes:
///
/// - **History.** The ledger records every step before and after it runs; the merge journal makes merges exactly-once.
/// - **Replay, not redo.** After a restart each interrupted task resumes from the last step the ledger recorded. A
///   committed candidate is never rewritten: its checks and review run again (like an activity retried from the start
///   of the step), while the agent's work stands (like a completed activity whose result comes from history).
/// - **Heartbeats.** While a worker runs, the host saves its progress every `progressInterval` (Temporal's heartbeat
///   details) and stops a CLI that goes silent for `stallLimit` with nothing running (the heartbeat timeout).
/// - **Retries.** An interrupted run is run again by the same AI, continuing its unfinished work. Unlike Temporal, which
///   counts a worker crash as an attempt, it doesn't use up one of the task's tries (those measure the AI), but
///   `interruptionRetries` in a row bring in the user, and sleeps and stalls back off exponentially first.
/// - **No zombies.** Temporal lets a timed-out activity run on until its next heartbeat fails. A leftover agent here
///   would share the worktree, so `ProcessLeases` stops whatever the last Platform left running before anything resumes.
extension Engine {
    static func checkpointRef(_ taskID: UUID) -> String { "refs/platform/checkpoint/\(taskID.uuidString.lowercased())" }

    // MARK: - Heartbeat

    /// Saves a running worker's progress every `progressInterval` of awake time, so an interrupted run continues from
    /// its latest work even when its worktree is gone. Nothing is saved while nothing changed.
    func startHeartbeat(_ taskID: UUID, worktree: String, base: String, label: String, project: Project) -> Task<Void, Never> {
        let interval = progressInterval
        return Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval, clock: .suspending) } catch { return }
                await self?.saveCheckpoint(taskID, worktree: worktree, base: base, label: label, project: project)
            }
        }
    }

    func saveCheckpoint(_ taskID: UUID, worktree: String, base: String, label: String, project: Project) async {
        guard self.project?.store === project.store,
              let saved = try? await project.git.saveProgress(worktree: worktree, base: base, ref: Self.checkpointRef(taskID),
                                                              repository: project.repositoryRoot, message: "platform: \(label) progress"),
              await project.store.ledger.task(taskID)?.checkpoint != saved else { return }
        _ = try? await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                if task.status == .running { task.checkpoint = saved }
            }
        }
    }

    // MARK: - Quitting

    /// Platform is quitting: stop what runs so the next launch can resume it, without failing anything. A merge in
    /// progress finishes first (it is short and journaled). Returns once every run has stopped, or after `grace`.
    public func prepareToQuit(grace: Duration = .seconds(20)) async {
        Log.durability.notice("quitting: stopping \(self.activeRuns.count) running task(s) for the next launch to resume")
        shuttingDown = true
        let deadline = ContinuousClock.now + grace
        while merging, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
        unblocking?.cancel()
        for run in activeRuns.values { run.cancel() }
        while !activeRuns.isEmpty, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
    }

    // MARK: - Resuming after a restart

    /// Interrupted tasks after a relaunch (`recover`): each resumes from the last step the ledger recorded. Returns
    /// what happened, for the recovery note, and whether anything is ready to run.
    func resumeInterrupted(project: Project) async -> (notes: [String], resumed: Bool) {
        var notes: [String] = []
        var resumed = false
        let ledger = await project.store.ledger
        for task in ledger.tasks where task.status.isActive {
            let label = task.definition.id
            let worktree = task.worktreePath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            if let worktree { await clearStaleIndexLock(worktree, git: project.git) }
            var state: RepositoryState?
            if let worktree { state = try? await project.git.inspect(worktree) }
            let active = ledger.activePlanID == task.planID

            // Its candidate was being checked: check the same candidate again; the agent's work stands.
            if active, task.status == .verifying, let candidate = task.candidateCommit, let state, state.head == candidate, state.isClean {
                do {
                    try await updateLedger { ledger in
                        try ledger.updateTask(task.id) { task in
                            task.status = .queued
                            task.resumeChecks = true
                            task.verification = nil
                            task.review = nil
                            task.screenshots = nil
                            // A replayed candidate was being checked again after its attempt had finished: the attempt
                            // is reopened, so what the checks find counts (a review asking for changes is a review round).
                            if var attempts = task.attempts, let last = attempts.indices.last, attempts[last].outcome != .running {
                                attempts[last].outcome = .running
                                attempts[last].note = nil
                                attempts[last].finishedAt = nil
                                task.attempts = attempts
                            }
                        }
                    }
                } catch {
                    await failTask(task.id, reason: "Interrupted: Platform stopped while this task was being checked, and it could not be resumed: \(error)")
                    notes.append("\(label) was being checked and could not be resumed (\(error)); retry it from its task page.")
                    continue
                }
                notes.append("\(label) was being checked: its checks and review run again on the same work.")
                resumed = true
                continue
            }

            // Work in progress: keep what its worktree holds (or, with the worktree gone, the progress last saved).
            var kept: String?
            if let worktree, let state, let head = state.head, let base = task.baseCommit {
                let parent = head == base ? base
                    : (try? await project.git.check(["rev-parse", "\(head)^"], in: worktree))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parent { kept = await keepUnfinishedWork(task.id, worktree: worktree, base: parent, label: label, project: project) }
            }
            if kept == nil, let checkpoint = task.checkpoint,
               (try? await project.git.pin(Self.repairRef(task.id), to: checkpoint, in: project.repositoryRoot)) != nil {
                kept = checkpoint
                _ = try? await updateLedger { ledger in try ledger.updateTask(task.id) { $0.repairFrom = checkpoint } }
            }
            let reason = "Interrupted: Platform stopped while this task was running."
            await finishAttempt(task.id, outcome: .failed, note: reason, interruption: .restart)
            try? await project.git.pin(Self.checkpointRef(task.id), to: nil, in: project.repositoryRoot)

            guard let current = await project.store.ledger.task(task.id), active,
                  Self.interruptionsInARow(current) <= Self.interruptionRetries else {
                // A crash loop, or a plan that is no longer active: the user decides. The work stays kept.
                await failTask(task.id, reason: reason + (kept != nil ? " Its unfinished work was kept." : ""))
                let times = (await project.store.ledger.task(task.id)).map(Self.interruptionsInARow) ?? 1
                notes.append("\(label) was interrupted" + (times > 1 ? " \(times) times in a row" : "")
                             + " and waits for you: retry it from its task page" + (kept != nil ? " to continue its unfinished work." : "."))
                continue
            }
            do {
                if let path = current.worktreePath, FileManager.default.fileExists(atPath: path) {
                    try await project.git.removeWorktree(repository: project.repositoryRoot, path: path)
                }
                if let branch = current.branch { try await project.git.deleteBranch(repository: project.repositoryRoot, branch: branch, force: true) }
            } catch {
                notes.append("\(label) was interrupted and its old worktree could not be removed (\(error)); retry it from its task page.")
                continue
            }
            do {
                try await updateLedger { ledger in
                    try ledger.updateTask(task.id) { task in
                        task.usageHistory = TaskUsageAccounting.history(for: task, paths: project.paths)
                        task.status = .queued
                        task.worktreePath = nil
                        task.branch = nil
                        task.failureReason = nil
                        task.finishedAt = Date()
                    }
                }
            } catch {
                await failTask(task.id, reason: reason + " It could not be resumed: \(error)")
                notes.append("\(label) was interrupted and could not be resumed (\(error)); retry it from its task page.")
                continue
            }
            notes.append("\(label) was running: \(describe(current.assignee)) runs it again"
                         + (kept != nil || current.repairFrom != nil ? ", continuing its unfinished work" : "")
                         + " (this doesn't count as a try).")
            resumed = true
        }
        if !notes.isEmpty { Log.durability.notice("resume: \(notes.count) interrupted task(s)") }
        for note in notes { Log.durability.info("resume: \(note, privacy: .private)") }
        return (notes, resumed)
    }

    /// Whether the active plan has a task a restart stopped that hasn't run again (it waited for the work below it, or
    /// out a backoff that is over): it was already on its way, so a launch starts it without waiting to be asked.
    static func stoppedByRestart(_ ledger: Ledger, now: Date = Date()) -> Bool {
        guard let plan = ledger.activePlan else { return false }
        return ledger.tasks(inPlan: plan.id).contains {
            $0.status == .queued && $0.attempts?.last?.interruption == .restart && ($0.retryAfter ?? .distantPast) <= now
        }
    }

    /// Picks a candidate's checks up again after Platform stopped during them. The attempt goes on: no new attempt, no
    /// try used, and the agent isn't run again.
    func resumeChecks(_ taskID: UUID, original: AgentTask, worker: ModelSelection, plan: ApprovedPlan, project: Project) async throws -> AttemptEnd {
        let label = original.definition.id
        guard let candidate = original.candidateCommit, let worktree = original.worktreePath, let base = original.baseCommit,
              let run = original.runID, let state = try? await project.git.inspect(worktree), state.head == candidate, state.isClean else {
            // Its worktree changed since: a new run continues from the candidate's work instead.
            let candidate = original.candidateCommit
            if let candidate { try? await project.git.pin(Self.repairRef(taskID), to: candidate, in: project.repositoryRoot) }
            _ = try? await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.resumeChecks = nil
                    if let candidate { task.repairFrom = candidate }
                }
            }
            throw TaskFailure("\(label)'s work changed on disk while Platform was stopped, so it runs again from that work.",
                              retryable: true, interruption: .restart)
        }
        // Queued → running → verifying, the way the candidate got here the first time.
        for status in [TaskStatus.running, .verifying] {
            try await updateLedger { ledger in
                try ledger.updateTask(taskID) { task in
                    task.status = status
                    task.resumeChecks = nil
                    task.finishedAt = nil
                    task.failureReason = nil
                }
            }
        }
        await updatePowerAndActivity()
        return try await checkCandidate(taskID, original: original, task: original, worker: worker, worktree: worktree, candidate: candidate,
                                        base: base, changed: original.changedFiles, runDirectory: project.paths.runDirectory(run),
                                        plan: plan, project: project)
    }

    /// A git command killed mid-way (Platform crashed or quit during it) leaves the worktree's index lock behind, and every
    /// later git command there fails. Nothing of Platform's runs in it at launch, so a lock left there is stale.
    func clearStaleIndexLock(_ worktree: String, git: GitManager) async {
        guard let lock = try? await git.check(["rev-parse", "--path-format=absolute", "--git-path", "index.lock"], in: worktree)
            .trimmingCharacters(in: .whitespacesAndNewlines), FileManager.default.fileExists(atPath: lock) else { return }
        try? FileManager.default.removeItem(atPath: lock)
    }
}

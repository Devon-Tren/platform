import Foundation
import PlatformKit

/// A second read of each change by Kimi Code (`Autopilot.secondRead`), when another AI reviews it.
///
/// Kimi Code runs inside Platform's sandbox, not one of its own (`AgentAdapters.adapter(for:)` never returns it). While a
/// change's checks run, it reads the change through its chat adapter (the read-only agent file: Read, Grep, Glob) and
/// notes what the reviewer should look at.
/// The reviewer gets those notes as leads to check against the code; they never decide a review, and the review waits
/// for them no longer than the read's time limit. A read that fails, times out or can't be parsed is left out.
extension Engine {
    /// AIs that may read along: only ones without a built-in adapter of their own.
    static let secondReaders: [AgentProvider] = [.kimi]

    /// Who reads the change while its checks run: an AI that can only chat, found on this Mac and not at a usage limit.
    /// Nil when the setting or cross-review is off, or none is ready.
    func secondReader(config: ProjectConfig) -> ModelSelection? {
        let policy = config.effectiveAutopilot
        guard policy.crossReview, policy.secondReads else { return nil }
        for provider in Self.secondReaders
        where AgentAdapters.adapter(for: provider) == nil
            && AgentAdapters.chatAdapter(for: provider, profiles: agentProfiles) != nil
            && agentHealth(provider)?.available == true && !isQuotaBlocked(provider) {
            // The CLI's own default model (Kimi Code's `default_model`).
            return ModelSelection(provider: provider)
        }
        return nil
    }

    /// How long after its time limit a read that is still going is stopped, whatever it is doing.
    static let secondReadGrace: Duration = .seconds(15)

    /// Starts the read beside the checks. Nil when nobody reads along. Cancelling the task stops the run. The read's
    /// time limit (the planner timeout) covers all of it, from preparing the diff to the answer; past that (and
    /// `secondReadGrace`) it is stopped and left out, so nothing waits for it longer.
    func startSecondRead(_ task: AgentTask, worker: ModelSelection, base: String, candidate: String, worktree: String,
                         project: Project) -> Task<SecondRead?, Never>? {
        // Not when the reader is the change's own reviewer: it reads the change in full anyway.
        guard let reader = secondReader(config: project.config),
              reviewer(for: task, worker: worker, config: project.config)?.provider != reader.provider else { return nil }
        let deadline = ContinuousClock.now + .seconds(max(1, project.config.plannerTimeoutSeconds))
        return Task {
            await withTaskGroup(of: SecondRead?.self) { group in
                group.addTask {
                    await self.secondRead(task, by: reader, worker: worker, base: base, candidate: candidate,
                                          worktree: worktree, project: project, deadline: deadline)
                }
                group.addTask {
                    try? await Task.sleep(until: deadline + Self.secondReadGrace, clock: .continuous)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
        }
    }

    /// `reader` reads the change from `base` to `candidate` in `worktree`, read-only, by `deadline`. Nil when it couldn't.
    func secondRead(_ task: AgentTask, by reader: ModelSelection, worker: ModelSelection, base: String, candidate: String,
                    worktree: String, project: Project, deadline: ContinuousClock.Instant) async -> SecondRead? {
        // Only ever through the chat adapter, and only for an AI that has no other.
        guard AgentAdapters.adapter(for: reader.provider) == nil,
              let adapter = AgentAdapters.chatAdapter(for: reader.provider, profiles: agentProfiles),
              let health = agentHealth(reader.provider), health.available, let executable = health.executablePath else { return nil }
        let label = task.definition.id
        let who = describe(reader)
        guard let diff = try? await project.git.diff(repository: project.repositoryRoot, taskID: task.id, base: base, candidate: candidate),
              !diff.unified.isEmpty else { return nil }
        let extras = PromptExtras(repositoryInstructions: repositoryInstructions(root: worktree, for: reader.provider))
        let prompt = Prompts.secondRead(task: task, worker: describe(worker), diffStat: diff.stat, diff: diff.unified, extras: extras)
        // What is left of the time limit once the diff is ready.
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero, !Task.isCancelled else { return nil }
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
            effort: nil, prompt: prompt, schema: nil, cwd: worktree, environment: childEnvironment(),
            timeout: max(left, .seconds(1)), runDirectory: project.paths.runDirectory(runID),
            cliVersion: health.version, capabilities: RunCapabilities()
        )) { event in
            await self.emit(.agentEvent(taskID: taskID, event))
        }
        _ = try? await updateLedger { ledger in try ledger.updateTask(taskID) { $0.recordRunUsage(result) } }
        if result.outcome == .cancelled || Task.isCancelled { return nil }
        guard result.outcome == .success else {
            postSystemMessage("\(label): \(who) couldn't read the change while its checks ran "
                              + "(\(result.error ?? result.outcome.rawValue)); the review goes ahead without it.")
            return nil
        }
        guard let read = try? SecondRead.validate(result.structuredOutputJSON ?? result.finalText ?? "", by: reader) else {
            postSystemMessage("\(label): \(who)'s read of the change wasn't valid JSON, so the review goes ahead without it.")
            return nil
        }
        let count = read.concerns.count
        postSystemMessage("\(label): \(who) read the change while its checks ran"
                          + (count == 0 ? " and raised no concerns." : " and raised \(count) concern\(count == 1 ? "" : "s"), ")
                          + (count == 0 ? "" : "which the reviewer checks against the code before raising any as its own."))
        return read
    }
}

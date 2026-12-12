import Foundation
import PlatformKit

/// What a failed command does on the commit the task started from.
struct BaselineResult: Sendable, Equatable {
    /// It fails there too (or a setup step before it does): the branch or the command is broken, not the task's work.
    var failsOnBase: Bool
    /// The command that decided it: the one that failed for the task, or a setup step that failed before it.
    var commandID: String
    /// The end of that command's output on the base.
    var tail: [String]
    /// It failed on the base, then passed when run again there: it fails only some of the time (a flaky check), so the
    /// base isn't broken and the task's failure says nothing certain either.
    var intermittent = false
}

/// A check failed on the target before any task changed it: nothing new in `planID` starts while HEAD and the
/// configuration are what they were.
struct BaselineHold: Sendable, Equatable {
    var planID: UUID
    var head: String
    var configHash: String
}

/// A check that fails on the commit a task started from fails for reasons the task didn't cause: a broken test on the
/// branch, a missing tool, a wrong command. Another attempt can't fix that, so before blaming the attempt the host runs
/// the failed command on the base (once more if it fails, like verification, so a flaky check can't pass for a broken
/// branch), and stops there instead of spending every retry (and the AI's record) on it.
extension Engine {
    /// The configured command worth trying on the base: the first setup or verification command that ran and failed.
    /// Not when the gate failed for another reason (the worktree moved, the configuration changed, Map'd) or was cancelled.
    static func baselineCandidate(_ verification: VerificationResult) -> String? {
        guard !verification.passed, let failed = verification.commands.first(where: { !$0.passed }) else { return nil }
        if failed.error == "Cancelled." { return nil }
        if let failure = verification.failure, !failure.hasPrefix("Setup command") { return nil }
        return failed.commandID
    }

    /// A user who retries a task after it stopped on a broken check knows; it isn't stopped for that again.
    static func baselineAcknowledged(_ task: AgentTask) -> Bool {
        task.attempts?.contains { $0.baselineFailed == true } == true
    }

    /// Runs the setup commands and `commandID` on `base`, once per base, configuration and command: parallel lanes
    /// that fail the same way share the answer. Nil when it could not tell (cancelled, or the worktree couldn't be made).
    func checkBaseline(commandID: String, base: String, project: Project) async -> BaselineResult? {
        let key = Self.baselineKey(commandID: commandID, base: base, project: project)
        if let running = baselineChecks[key] { return await running.value }
        let sandbox = checkSandbox
        let check = Task { await Self.runBaseline(commandID: commandID, base: base, project: project, sandbox: sandbox) }
        baselineChecks[key] = check
        let result = await withTaskCancellationHandler { await check.value } onCancel: { check.cancel() }
        if result == nil, baselineChecks[key] == check { baselineChecks[key] = nil }
        return result
    }

    static func baselineKey(commandID: String, base: String, project: Project) -> String {
        "\(base)|\(ConfigHash.compute(project.config))|\(commandID)"
    }

    /// In a throwaway detached worktree at `base` (no branch is touched), with the same environment and sandbox as
    /// verification.
    static func runBaseline(commandID: String, base: String, project: Project, sandbox: CheckSandbox) async -> BaselineResult? {
        let config = project.config
        let setupID = commandID.hasPrefix("setup:") ? String(commandID.dropFirst("setup:".count)) : nil
        let command = setupID == nil ? config.verificationCommands.first { $0.id == commandID } : nil
        guard setupID.map({ id in config.setupCommands.contains { $0.id == id } }) ?? (command != nil) else { return nil }

        let git = project.git
        let root = project.repositoryRoot
        let name = "\(base.prefix(12))-\(UUID().uuidString.prefix(8).lowercased())"
        let worktree = project.paths.worktrees.appendingPathComponent("baseline-\(name)", isDirectory: true).path
        let logs = project.paths.root.appendingPathComponent("baseline/\(name)", isDirectory: true)
        do { try await git.addDetachedWorktree(repository: root, path: worktree, commit: base) } catch { return nil }
        let result = await run(setup: config.setupCommands, stoppingAfter: setupID, command: command, in: worktree,
                               environment: VerificationEngine(git: git, config: config).environment, sandbox: sandbox, logs: logs, git: git)
        try? await git.removeWorktree(repository: root, path: worktree)
        return result
    }

    private static func run(setup: [CommandSpec], stoppingAfter setupID: String?, command: CommandSpec?, in worktree: String,
                            environment: [String: String], sandbox: CheckSandbox, logs: URL, git: GitManager) async -> BaselineResult? {
        func tail(_ result: CommandResult) -> [String] {
            let log = (try? String(contentsOfFile: result.logPath, encoding: .utf8)) ?? result.error ?? ""
            return Array(log.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).suffix(20))
        }
        for (index, spec) in setup.enumerated() {
            let result = await CommandRunner.run(spec, cwd: worktree, environment: environment,
                                                 logURL: logs.appendingPathComponent("setup-\(index + 1)-\(VerificationEngine.safe(spec.id)).log"),
                                                 sandbox: sandbox.use(spec.effectiveSandbox(setup: true)))
            if result.error == "Cancelled." || Task.isCancelled { return nil }
            if !result.passed { return BaselineResult(failsOnBase: true, commandID: "setup:\(spec.id)", tail: tail(result)) }
            if spec.id == setupID { return BaselineResult(failsOnBase: false, commandID: "setup:\(spec.id)", tail: tail(result)) }
        }
        guard let command else { return nil }
        let started = Date()
        let confined = sandbox.use(command.effectiveSandbox(setup: false))
        let result = await CommandRunner.run(command, cwd: worktree, environment: environment,
                                             logURL: logs.appendingPathComponent("verify-\(VerificationEngine.safe(command.id)).log"), sandbox: confined)
        if result.error == "Cancelled." || Task.isCancelled { return nil }
        // A failure here is run once more, like verification: one that passes then is flaky, not a broken branch. Not
        // when the failed run wrote into the worktree: a second run would pass on what it wrote. Ignored files it created
        // are taken away first, as in verification.
        if VerificationEngine.worthRunningAgain(result), (try? await git.inspect(worktree))?.isClean == true {
            VerificationEngine.removeCreated(in: worktree, since: started)
            let again = await CommandRunner.run(command, cwd: worktree, environment: environment,
                                                logURL: logs.appendingPathComponent("verify-\(VerificationEngine.safe(command.id))-again.log"), sandbox: confined)
            if again.error == "Cancelled." || Task.isCancelled { return nil }
            if again.passed { return BaselineResult(failsOnBase: false, commandID: command.id, tail: tail(result), intermittent: true) }
        }
        return BaselineResult(failsOnBase: !result.passed, commandID: command.id, tail: tail(result))
    }

    /// Whether `baselineHold` still stops new work in `plan`; a hold that no longer matches is dropped.
    func heldByBaseline(_ plan: ApprovedPlan, project: Project) async -> Bool {
        guard let hold = baselineHold else { return false }
        let head = try? await project.git.head(project.repositoryRoot)
        if hold.planID == plan.id, head == hold.head, hold.configHash == ConfigHash.compute(project.config) { return true }
        baselineHold = nil
        return false
    }

    /// What the chat says when a task stops on a check that fails on the target too.
    static func baselineMessage(label: String, result: BaselineResult, failedCommand: String, base: String, target: String,
                                worker: String) -> String {
        let what = result.commandID == failedCommand
            ? "\"\(failedCommand)\" fails on \(target) without \(label)'s change too"
            : "\"\(failedCommand)\" can't pass: the setup step \"\(result.commandID.replacingOccurrences(of: "setup:", with: ""))\" already fails on \(target)"
        var text = """
        **\(label) stopped: \(what)** (checked on \(base.prefix(8))). That isn't \(worker)'s mistake, so it wasn't retried, \
        and nothing new in the plan starts until it's sorted:
        - If \(target) itself is broken, fix it there and commit, then retry \(label).
        - If the command is wrong, abort the plan and fix it in Settings → Commands (commands are locked while a plan runs).
        - If \(label) is meant to make it pass, retry \(label) now: it won't be stopped for this again.
        """
        let tail = result.tail.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { text += "\n```text\n\(tail)\n```" }
        return text
    }

    static func baselineReason(result: BaselineResult, failedCommand: String, base: String, target: String) -> String {
        "\"\(result.commandID)\" fails on \(target) (\(base.prefix(8))) before any change too, so \"\(failedCommand)\" can't pass "
            + "whatever the task does. Fix \(target) or the command, then retry; or retry now if this task is meant to make it pass."
    }
}

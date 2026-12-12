import Foundation
import PlatformKit

/// Runs one configured command and writes its combined output to a log file.
public enum CommandRunner {
    /// SPEC §8: passes iff exit 0, no signal, no timeout, no cancel, no spawn error.
    /// `sandbox`: how a repository's command is confined (`CheckSandbox`), with `cwd` its worktree; nil only for a
    /// command that isn't the repository's.
    public static func run(_ spec: CommandSpec, cwd: String, environment: [String: String], logURL: URL,
                           sandbox: CheckSandbox.Use?) async -> CommandResult {
        let started = ContinuousClock.now
        func elapsed() -> TimeInterval {
            let duration = ContinuousClock.now - started
            return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var log = "$ \(spec.executable) \(spec.arguments.joined(separator: " "))\n# cwd: \(cwd)\n"
        var launch = (executable: spec.executable, arguments: spec.arguments)
        var environment = environment
        if let sandbox {
            switch sandbox.mode {
            case .off:
                log += "# sandbox: off (it runs as you)\n"
            case .local, .internet:
                launch = sandbox.sandbox.launch(spec, worktree: cwd, internet: sandbox.mode == .internet, writable: sandbox.writable)
                environment["PLATFORM_OUTER_SANDBOX"] = "1"
                log += "# sandbox: writes only the worktree, temporary folders and caches; reads no credentials; reaches "
                    + (sandbox.mode == .internet ? "the internet" : "only this Mac") + "\n"
            }
        }
        log += "\n"

        guard spec.executable.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: spec.executable) else {
            let message = "\(spec.executable) is not an executable file. Re-resolve executables in Settings."
            try? Data((log + message + "\n").utf8).write(to: logURL)
            return CommandResult(commandID: spec.id, exitCode: nil, signal: nil, duration: elapsed(), passed: false,
                                 timedOut: false, logPath: logURL.path, error: message)
        }

        do {
            let output = try await Subprocess.run(SpawnRequest(
                executable: launch.executable, arguments: launch.arguments, cwd: cwd, environment: environment,
                timeout: .seconds(max(1, spec.timeoutSeconds)), leased: true
            ))
            if !output.stdout.isEmpty { log += output.stdout.joined(separator: "\n") + "\n" }
            if !output.stderr.isEmpty { log += "\n--- stderr ---\n" + output.stderr.joined(separator: "\n") + "\n" }
            var error: String?
            if output.status.timedOut { error = "Timed out after \(spec.timeoutSeconds) seconds." }
            if output.status.cancelled { error = "Cancelled." }
            log += "\n# exit: \(output.status.exitCode.map(String.init) ?? "signal \(output.status.signal ?? 0)")\(error.map { " (\($0))" } ?? "")\n"
            try? Data(log.utf8).write(to: logURL)
            return CommandResult(commandID: spec.id, exitCode: output.status.exitCode, signal: output.status.signal,
                                 duration: elapsed(), passed: output.status.isCleanSuccess, timedOut: output.status.timedOut,
                                 logPath: logURL.path, error: error)
        } catch {
            let message = "Could not start: \(error)"
            try? Data((log + message + "\n").utf8).write(to: logURL)
            return CommandResult(commandID: spec.id, exitCode: nil, signal: nil, duration: elapsed(), passed: false,
                                 timedOut: false, logPath: logURL.path, error: message)
        }
    }
}

public struct VerificationRequest: Sendable {
    public var taskID: UUID
    public var worktree: String
    public var candidateCommit: String
    public var environment: [String: String]
    public var logDirectory: URL
    public var sandbox: CheckSandbox
}

/// The optional external gate (SPEC §8). The real Map'd contract is not known yet.
public protocol ExternalVerifier: Sendable {
    func verify(_ request: VerificationRequest) async -> MapdResult
}

public struct DisabledMapdVerifier: ExternalVerifier {
    public init() {}
    public func verify(_ request: VerificationRequest) async -> MapdResult { MapdResult(status: .disabled) }
}

/// Runs the configured Map'd command in the worktree. Exit 0 passes; anything else fails.
/// When the command prints JSON, it is kept as the report.
public struct CommandMapdVerifier: ExternalVerifier {
    public var command: CommandSpec?
    public init(command: CommandSpec?) { self.command = command }

    public func verify(_ request: VerificationRequest) async -> MapdResult {
        guard let command else {
            return MapdResult(status: .failed, error: "Map'd is enabled but no command is configured.")
        }
        let log = request.logDirectory.appendingPathComponent("verify-mapd.log")
        let result = await CommandRunner.run(command, cwd: request.worktree, environment: request.environment, logURL: log,
                                             sandbox: request.sandbox.use(command.effectiveSandbox(setup: false)))
        var report: String?
        // The log starts with a header that echoes the command line; the report is in the body.
        if let whole = try? String(contentsOf: log, encoding: .utf8),
           let body = whole.range(of: "\n\n").map({ String(whole[$0.upperBound...]) }),
           let text = Optional(body.components(separatedBy: "\n--- stderr ---").first?.components(separatedBy: "\n# exit:").first ?? body),
           let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end {
            let candidate = String(text[start...end])
            if (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) != nil { report = candidate }
        }
        return MapdResult(status: result.passed ? .passed : .failed, exitCode: result.exitCode, reportJSON: report, error: result.error)
    }
}

/// The deterministic gate (SPEC §8). Only configured commands decide pass or fail.
public struct VerificationEngine: Sendable {
    public var git: GitManager
    public var config: ProjectConfig
    public var environment: [String: String]
    /// Every command runs in it (`CheckSandbox`).
    public var sandbox: CheckSandbox

    public init(git: GitManager, config: ProjectConfig, sandbox: CheckSandbox = CheckSandbox()) {
        self.git = git
        self.config = config
        self.sandbox = sandbox
        environment = ShellEnvironment.childEnvironment(path: config.childPATH)
        environment["CI"] = "1"
    }

    /// `nil` when the worktree is exactly the candidate and clean (tracked + non-ignored).
    func candidateProblem(worktree: String, candidate: String) async -> String? {
        do {
            let state = try await git.inspect(worktree)
            if state.head != candidate { return "The worktree HEAD moved off the candidate commit." }
            if !state.isClean {
                return "Files changed in the worktree during verification: \(state.dirtyEntries.prefix(5).joined(separator: ", "))"
            }
            return nil
        } catch {
            return "Could not inspect the worktree: \(error)"
        }
    }

    public func verify(
        taskID: UUID,
        worktree: String,
        candidateCommit: String,
        approvedConfigHash: String,
        logDirectory: URL,
        onProgress: @escaping @Sendable (CommandResult) async -> Void
    ) async -> VerificationResult {
        let startedAt = Date()
        let configHash = ConfigHash.compute(config)
        var results: [CommandResult] = []
        var mapd = MapdResult(status: .disabled)

        func finish(_ failure: String?) -> VerificationResult {
            let commandsPassed = !results.isEmpty && results.allSatisfy(\.passed)
            let passed = failure == nil && commandsPassed && mapd.status != .failed
            return VerificationResult(taskID: taskID, commit: candidateCommit, configHash: configHash, passed: passed,
                                      commands: results, mapd: mapd, startedAt: startedAt, finishedAt: Date(), failure: failure)
        }

        guard !config.verificationCommands.isEmpty else { return finish("No verification command is configured.") }
        guard configHash == approvedConfigHash else {
            return finish("The configuration changed after the plan was approved.")
        }
        if let problem = await candidateProblem(worktree: worktree, candidate: candidateCommit) { return finish(problem) }

        for (index, command) in config.setupCommands.enumerated() {
            if Task.isCancelled { return finish("Cancelled.") }
            let result = await CommandRunner.run(command, cwd: worktree, environment: environment,
                                                 logURL: logDirectory.appendingPathComponent("verify-setup-\(index + 1)-\(Self.safe(command.id)).log"),
                                                 sandbox: sandbox.use(command.effectiveSandbox(setup: true)))
            guard result.passed else {
                var failed = result
                failed.commandID = "setup:\(command.id)"
                results.append(failed)
                await onProgress(failed)
                return finish("Setup command \"\(command.id)\" failed.")
            }
        }
        if let problem = await candidateProblem(worktree: worktree, candidate: candidateCommit) { return finish(problem) }

        for (index, command) in config.verificationCommands.enumerated() {
            if Task.isCancelled { return finish("Cancelled.") }
            let started = Date()
            let confined = sandbox.use(command.effectiveSandbox(setup: false))
            var result = await CommandRunner.run(command, cwd: worktree, environment: environment,
                                                 logURL: logDirectory.appendingPathComponent("verify-\(index + 1)-\(Self.safe(command.id)).log"),
                                                 sandbox: confined)
            // A failure is run once more on the same commit before it counts: a check that passes then is flaky (a timing
            // test on a busy Mac), not the work's failure. It still has to pass, and the reviewer sees the failed run. Not
            // when the failed run changed the worktree (a snapshot test recording its reference): a second run would pass
            // on what the first one wrote. Nor on ignored files it created (a test database): those are taken away first, so
            // the second run starts where the first one did.
            if Self.worthRunningAgain(result), !Task.isCancelled,
               await candidateProblem(worktree: worktree, candidate: candidateCommit) == nil {
                await onProgress(result)
                Self.removeCreated(in: worktree, since: started)
                var again = await CommandRunner.run(command, cwd: worktree, environment: environment,
                                                    logURL: logDirectory.appendingPathComponent("verify-\(index + 1)-\(Self.safe(command.id))-again.log"),
                                                    sandbox: confined)
                if again.passed {
                    again.failedFirstLog = result.logPath
                    result = again
                }
            }
            results.append(result)
            await onProgress(result)
            guard result.passed else { return finish(nil) }      // stop on the first failure
            if let problem = await candidateProblem(worktree: worktree, candidate: candidateCommit) { return finish(problem) }
        }

        if config.mapd.enabled {
            // Enabled but unusable is a failure; the disabled stub is never substituted silently.
            mapd = await CommandMapdVerifier(command: config.mapd.command).verify(VerificationRequest(
                taskID: taskID, worktree: worktree, candidateCommit: candidateCommit, environment: environment, logDirectory: logDirectory,
                sandbox: sandbox
            ))
            if let problem = await candidateProblem(worktree: worktree, candidate: candidateCommit) { return finish(problem) }
        } else {
            mapd = await DisabledMapdVerifier().verify(VerificationRequest(
                taskID: taskID, worktree: worktree, candidateCommit: candidateCommit, environment: environment, logDirectory: logDirectory,
                sandbox: sandbox
            ))
        }
        return finish(nil)
    }

    /// A failed check that one more run could tell apart from a real failure: it ran and exited non-zero. Not one that
    /// timed out (another run would take as long again) or was cancelled.
    static func worthRunningAgain(_ result: CommandResult) -> Bool {
        !result.passed && !result.timedOut && result.error != "Cancelled." && result.exitCode != nil
    }

    /// Before a failed check runs again: take away every file and folder created in `worktree` since `start` (the check
    /// began), so the second run starts where the first one did and can't pass on what the first one left (a database or
    /// a cache it created before failing). Called only on a worktree with no tracked or untracked change, so all of these
    /// are ignored files. What existed before the check stays, and nothing outside the worktree or in `.git` is touched.
    static func removeCreated(in worktree: String, since start: Date) {
        let root = URL(fileURLWithPath: worktree, isDirectory: true).standardizedFileURL
        let keys: [URLResourceKey] = [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [],
                                                        errorHandler: { _, _ in true }) else { return }
        var created: [URL] = []
        for case let url as URL in walk {
            if walk.level == 1, url.lastPathComponent == ".git" {
                walk.skipDescendants()
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), let born = values.creationDate, born >= start
            else { continue }
            created.append(url)
            if values.isDirectory == true, values.isSymbolicLink != true { walk.skipDescendants() }  // goes as a whole
        }
        for url in created where url.standardizedFileURL.path.hasPrefix(root.path + "/") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func safe(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }.prefix(40))
    }
}

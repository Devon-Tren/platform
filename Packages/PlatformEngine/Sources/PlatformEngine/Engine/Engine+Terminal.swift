import Foundation
import PlatformKit

/// The terminal: commands the host runs for the user in the repository, dev servers it can check, and
/// commands an AI asks to run from the chat (which wait for the user's yes unless already allowed).
extension Engine {
    var terminals: TerminalManager {
        if let terminalManager { return terminalManager }
        let manager = TerminalManager { [weak self] event in await self?.emit(event) }
        terminalManager = manager
        return manager
    }

    /// Where a command runs: the repository (default), one of its task worktrees, or the general chat folder.
    func terminalDirectory(_ requested: String?) throws -> String {
        let base = project?.repositoryRoot ?? chatPaths.root.path
        guard let requested, !requested.isEmpty else { return base }
        let resolved = URL(fileURLWithPath: requested, relativeTo: URL(fileURLWithPath: base, isDirectory: true))
            .standardizedFileURL.resolvingSymlinksInPath().path
        var allowed = [URL(fileURLWithPath: base).resolvingSymlinksInPath().path]
        if let project { allowed.append(project.paths.root.appendingPathComponent("worktrees").resolvingSymlinksInPath().path) }
        guard allowed.contains(where: { resolved == $0 || resolved.hasPrefix($0 + "/") }) else {
            throw EngineError("Commands run inside the repository or one of its task worktrees.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw EngineError("\(requested) is not a folder.")
        }
        return resolved
    }

    @discardableResult
    func runTerminal(command: String, cwd: String?, requestedBy: String? = nil) async throws -> TerminalSession {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EngineError("Type a command to run.") }
        let directory = try terminalDirectory(cwd)
        do {
            return try await terminals.start(command: trimmed, cwd: directory, environment: childEnvironment(), requestedBy: requestedBy)
        } catch {
            throw EngineError("Could not start the command: \(error)")
        }
    }

    func restartTerminal(_ id: UUID) async throws {
        do { try await terminals.restart(id, environment: childEnvironment()) } catch {
            throw EngineError("Could not restart the command: \(error)")
        }
    }

    func sendTerminalOutput(_ id: UUID) async {
        let output = await terminals.numberedOutput(id)
        emit(.terminalOutput(id: id, lines: output.lines, firstLine: output.firstLine, replace: true))
    }

    @discardableResult
    func checkURL(_ url: String, terminalID: UUID?) async -> URLCheck {
        let check = await URLChecker.check(url)
        if let terminalID { await terminals.record(check, on: terminalID) }
        return check
    }

    public func stopAllTerminals() async {
        await terminalManager?.stopAll()
    }

    /// The repository's own commands plus the dev servers and scripts found in it.
    func refreshRunSuggestions() {
        guard let project else {
            status.runSuggestions = nil
            return
        }
        var suggestions = TerminalText.suggestions(root: project.repositoryRoot)
        for spec in project.config.verificationCommands + project.config.setupCommands {
            let text = Self.shellText(spec)
            if !suggestions.contains(text) { suggestions.append(text) }
        }
        status.runSuggestions = suggestions
    }

    /// A configured command as one shell line: "swift test --package-path Packages/PlatformKit".
    static func shellText(_ spec: CommandSpec) -> String {
        let name = (spec.executable as NSString).lastPathComponent
        if ["sh", "bash", "zsh"].contains(name), ["-c", "-lc"].contains(spec.arguments.first ?? ""), spec.arguments.count >= 2 {
            return spec.arguments[1]
        }
        return ([name] + spec.arguments.map(quoted)).joined(separator: " ")
    }

    static func quoted(_ argument: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./=:@%+,"))
        if !argument.isEmpty, argument.unicodeScalars.allSatisfy({ safe.contains($0) }) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Commands an AI may run without asking: the repository's own and the ones the user allowed.
    func isPreapproved(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let config = project?.config else { return false }
        if (config.allowedCommands ?? []).contains(trimmed) { return true }
        return (config.verificationCommands + config.setupCommands).map(Self.shellText).contains(trimmed)
    }

    /// Stops everything the terminal runs and forgets pending asks: the repository is closing or changing.
    func resetTerminals() async {
        for run in commandRuns.values { run.cancel() }
        commandRuns = [:]
        commandRounds = [:]
        await stopAllTerminals()
        if let terminalManager { for session in await terminalManager.list { await terminalManager.remove(session.id) } }
        commandRequests = []
        status.commandRequests = nil
        status.runSuggestions = nil
    }

    // MARK: - Commands the AIs ask for

    static let maxCommandRounds = 4
    /// How long a command may run before its result is reported anyway (it keeps running).
    static let commandSettleTime: Duration = .seconds(15 * 60)

    private func publishCommandRequests() {
        status.commandRequests = commandRequests.isEmpty ? nil : commandRequests
        emit(.statusUpdated(status))
    }

    /// The ```platform-run blocks in an AI's reply: the ones already allowed run now, the rest wait for the user.
    /// When they finish, the AI that asked gets the results and continues its answer.
    func handleCommandAsks(in replies: [ChatMessage], threadID: UUID) {
        guard project != nil else { return }
        var asks: [(CommandAsk, String)] = []
        for reply in replies where reply.role == .assistant {
            let name = reply.provider?.displayName ?? "The AI"
            for ask in CommandAsk.parse(reply.text) where !asks.contains(where: { $0.0.command == ask.command }) {
                asks.append((ask, name))
            }
        }
        guard !asks.isEmpty else { return }
        let round = (commandRounds[threadID] ?? 0) + 1
        guard round <= Self.maxCommandRounds else {
            postSystemMessage("Platform stopped running commands for this message after \(Self.maxCommandRounds) rounds. Send a message to carry on.",
                              threadID: threadID)
            return
        }
        commandRounds[threadID] = round
        var now: [String] = []
        var asker = asks[0].1
        for (ask, name) in asks.prefix(CommandAsk.maxPerReply) {
            if isPreapproved(ask.command) {
                now.append(ask.command)
                asker = name
            } else {
                commandRequests.append(CommandRequest(command: ask.command, reason: ask.reason, requestedBy: name, threadID: threadID))
            }
        }
        publishCommandRequests()
        if !now.isEmpty { runForChat(now, requestedBy: asker, threadID: threadID) }
    }

    func answerCommandRequest(_ id: UUID, approve: Bool, alwaysAllow: Bool) async throws {
        guard let index = commandRequests.firstIndex(where: { $0.id == id }) else { return }
        let request = commandRequests.remove(at: index)
        publishCommandRequests()
        guard approve else {
            postSystemMessage("You didn't run `\(request.command)`.", threadID: request.threadID)
            return
        }
        if alwaysAllow, var config = project?.config {
            var allowed = config.allowedCommands ?? []
            if !allowed.contains(request.command) { allowed.append(request.command) }
            config.allowedCommands = allowed
            try await applyConfig(config)
        }
        runForChat([request.command], requestedBy: request.requestedBy, threadID: request.threadID)
    }

    /// Runs the commands one after another in the terminal, waits for each to finish (or for a server to print its
    /// address, which is then fetched), posts what happened and hands the results back to the chat's AI.
    private func runForChat(_ commands: [String], requestedBy: String, threadID: UUID?) {
        let runID = UUID()
        commandRuns[runID] = Task {
            var reports: [String] = []
            var notes: [String] = []
            for command in commands {
                if Task.isCancelled { break }
                let session: TerminalSession
                do {
                    session = try await self.runTerminal(command: command, cwd: nil, requestedBy: requestedBy)
                } catch {
                    notes.append("**Ran** `\(command)` — did not start: \(error)")
                    reports.append("$ \(command)\nDid not start: \(error)")
                    continue
                }
                var settled = await self.terminals.settle(session.id, timeout: Self.commandSettleTime) ?? session
                if let url = settled.urls.first {
                    await self.checkURL(url, terminalID: session.id)
                    settled = await self.terminals.session(session.id) ?? settled
                }
                let tail = await self.terminals.tail(session.id, lines: 80)
                notes.append(Self.resultNote(settled, tail: tail))
                reports.append(Self.resultReport(settled, tail: tail))
            }
            await self.finishChatRun(runID, notes: notes, reports: reports, threadID: threadID)
        }
    }

    private func finishChatRun(_ runID: UUID, notes: [String], reports: [String], threadID: UUID?) async {
        commandRuns[runID] = nil
        guard !notes.isEmpty, !Task.isCancelled else { return }
        postSystemMessage(notes.joined(separator: "\n\n"), threadID: threadID)
        // Hand the results back once the chat is free, in the chat that asked.
        for _ in 0..<1_200 where orchestratorTask != nil {
            try? await Task.sleep(for: .milliseconds(500))
            if Task.isCancelled { return }
        }
        guard orchestratorTask == nil, let threadID, workspace.activeThreadID == threadID else { return }
        let text = """
        [Platform] The commands you asked for ran. Results (exit status, what the address answered, the last lines of output):

        \(reports.joined(separator: "\n\n"))

        Continue your answer to my last message using these results. Ask for another command only if it is needed and \
        different from these; a server that is still running keeps running.
        """
        do { try await startOrchestrator(text: text, planning: false, quiet: true, leadOnly: true) } catch {
            postSystemMessage("Couldn't hand the results back: \(error)", threadID: threadID)
        }
    }

    /// What the user sees in the chat: the state and the last few lines.
    static func resultNote(_ session: TerminalSession, tail: [String]) -> String {
        let shown = tail.suffix(session.isRunning || session.state == .exited ? 6 : 14).joined(separator: "\n")
        var text = "**Ran** \(session.summary())"
        if !shown.isEmpty { text += "\n```text\n\(shown)\n```" }
        return text
    }

    /// What the AI gets back: everything it needs to judge the run.
    static func resultReport(_ session: TerminalSession, tail: [String]) -> String {
        var text = "$ \(session.command)\nState: \(session.summary())"
        if let check = session.lastCheck { text += "\nFetched \(check.url): \(check.summary)" }
        text += "\nLast lines:\n" + (tail.isEmpty ? "(no output)" : tail.joined(separator: "\n"))
        return text
    }

    /// For chat prompts: how to ask for a command, what may run without asking, and what is running now.
    func terminalPromptBlock() async -> String? {
        guard let project else { return nil }
        let allowed = (project.config.verificationCommands + project.config.setupCommands).map(Self.shellText)
            + (project.config.allowedCommands ?? [])
        var text = """
        RUNNING COMMANDS:
        You can't run commands yourself here, but Platform can run them for you in the user's terminal (a login shell in
        the repository root, outside any sandbox). To ask, put one sentence saying why, then a block, at the end of your
        reply (at most \(CommandAsk.maxPerReply) blocks; they run in order):
        ```\(CommandAsk.fence)
        npm test
        ```
        Commands the user allowed run at once; others wait for their yes. When a command finishes, or a dev server prints
        its local address (Platform then fetches it), you get the exit status, what the address answered and the last lines
        of output, and you continue the answer. Ask when running something settles the question better than reading
        code: tests, a build, starting the app to check it works. Never ask for commands that change files outside the
        repository, install software globally, push, deploy, or delete data.
        """
        if !allowed.isEmpty { text += "\nAllowed without asking: " + allowed.prefix(12).map { "`\($0)`" }.joined(separator: ", ") }
        let sessions = await terminalManager?.list ?? []
        if !sessions.isEmpty {
            text += "\nTERMINAL NOW:\n" + sessions.suffix(8).map { "- " + $0.summary() }.joined(separator: "\n")
        }
        return text + "\n"
    }
}

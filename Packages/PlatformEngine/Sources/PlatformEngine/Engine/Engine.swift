import AppKit
import Foundation
import PlatformKit

public struct EngineError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

struct Project: Sendable {
    let repositoryRoot: String
    let projectID: String
    let paths: ProjectPaths
    let store: LedgerStore
    var config: ProjectConfig
    var git: GitManager
}

/// The only state writer (SPEC §2). UIs send `EngineCommand`s and render `EngineEvent`s;
/// nothing else reaches the ledger, git or a process.
public actor Engine {
    let supportDirectory: URL

    // Event bus
    private var sequence: UInt64 = 0
    private var ring: [EventEnvelope] = []
    private var clients: [UUID: AsyncStream<EventEnvelope>.Continuation] = [:]
    static let ringCapacity = 5_000

    // State
    var project: Project?
    /// Messages of the active chat.
    var chat: [ChatMessage] = []
    var workspace = ChatWorkspace()
    /// The chat the proposed plan came from, and the chat of the active plan: plan news goes there.
    var proposedPlanThreadID: UUID?
    var planThreadID: UUID?
    var proposedPlan: ProposedPlan?
    var status = EngineStatus()
    var appState = AppState()
    var orchestratorTask: Task<Void, Never>?
    var orchestratorIsPlanning = false
    /// The tasks running now, each in its own worktree: one at a time unless parallel lanes are on.
    var activeRuns: [UUID: Task<Void, Never>] = [:]
    /// The AI each starting task was just given, until the ledger shows it running: tasks of one plan start side by
    /// side, and sharing the work (`WorkSharing`) has to see the ones decided a moment ago.
    var startingOn: [UUID: AgentProvider] = [:]
    /// Taken before a merge's first await and released after it, so two merges never interleave.
    var merging = false
    var completionsInProgress: Set<UUID> = []
    /// Tasks whose candidate a second AI is reviewing.
    var reviewing: Set<UUID> = []
    /// A candidate being replayed on the latest HEAD and verified again before it merges (parallel lanes).
    var restacking: UUID?
    /// Checks of a failed command on the commit a task started from, by "base|config hash|command" (see Engine+Baseline).
    var baselineChecks: [String: Task<BaselineResult?, Never>] = [:]
    /// Set when a check fails on the target before any task changes it: nothing new starts until that changes.
    var baselineHold: BaselineHold?
    /// Tests only: the sleep every task's `SleepMeter` reports, as if the Mac had slept during each step.
    var pretendSleep: Duration?
    /// Platform is quitting: runs it stops are left for the next launch to resume, and nothing new starts.
    var shuttingDown = false
    /// The first wait before running a task again after a sleep or a stall; it doubles each time in a row.
    var interruptionBackoff: Duration = .seconds(15)
    /// When the scheduler next wakes for a task waiting out its backoff (`wakeAfterBackoff`) or a usage limit to lift.
    var backoffWake: Date?
    /// The reset the chat was last told new work waits for, while every AI is at its usage limit (said once per reset).
    var quotaHoldNoted: Date?
    /// Two AIs reading what the waiting tasks really need (`unblockIfIdle`), and how many such reads didn't finish, by plan.
    var unblocking: Task<Void, Never>?
    var unblockFailures: [UUID: Int] = [:]
    /// Tasks an automatic merge has claimed, and those whose automatic merge failed (left for the user, not retried).
    var autoMerging: Set<UUID> = []
    var autoMergeGaveUp: Set<UUID> = []
    /// How long a worker's CLI may stay silent, with nothing of its own running, before it is stopped as stalled (the
    /// heartbeat timeout). Counts only time the Mac is awake.
    var stallLimit: Duration = .seconds(600)
    /// How often the host saves a running worker's progress (the heartbeat's details).
    var progressInterval: Duration = .seconds(120)
    var journalProblem: String?
    /// Each AI's subscription usage as last reported (see Engine+Quota).
    var quotas: [AgentProvider: ProviderQuota] = [:]
    var codexQuotaCache: (readAt: Date, quota: ProviderQuota?)?
    var terminalManager: TerminalManager?
    /// Commands an AI asked to run from the chat, waiting for the user.
    var commandRequests: [CommandRequest] = []
    /// Rounds of AI-requested commands since the user's last message, per chat (capped so a chat can't loop).
    var commandRounds: [UUID: Int] = [:]
    var commandRuns: [UUID: Task<Void, Never>] = [:]
    /// Failed tasks whose diagnosis asked for a different approach, by plan: a recovery plan is drafted once the
    /// plan has nothing else it can run.
    var pendingFixPlans: [UUID: (taskID: UUID, diagnosis: String)] = [:]
    /// PATH and tool locations from the login shell, for general chats when no repository is open.
    var generalPATH: String?
    var generalExecutables: [String: String] = [:]
    /// The user's GitHub, through the GitHub CLI; looked at when the import sheet asks.
    var gitHub = GitHubAccount()
    var gitHubSignIn: Subprocess?
    /// The user's agents for every repository (see Engine+Agents).
    var agentSettings: AgentSettings
    /// Where the user's own agent commands were found, when a repository's saved tools don't list them.
    var agentExecutables: [String: String] = [:]
    /// Commands already looked for through the login shell since `agentExecutables` was last cleared (found or not).
    var lookedFor: Set<String> = []
    /// When `recheckIfUnusable` last looked at the agents again.
    var agentsRecheckedAt: Date?
    private var powerToken: (any NSObjectProtocol)?
    /// Lets the Mac sleep again once nothing has run for `powerLinger`; nil while something runs.
    private var powerRelease: Task<Void, Never>?
    /// How long the Mac stays awake after the last step ends. Steps follow each other within seconds (a review, the
    /// next attempt's setup, a merge, the next task), and macOS sleeps within seconds of a gap when the display is off
    /// and its idle timer has run out, which stalled agents for minutes and let time limits run out in the night.
    static let powerLinger: Duration = .seconds(180)
    private var started = false

    public init(supportDirectory: URL? = nil) {
        let directory = supportDirectory ?? ProjectPaths.defaultSupportDirectory
        self.supportDirectory = directory
        agentSettings = ((try? AtomicJSON.read(AgentSettings.self, from: directory.appendingPathComponent(Self.agentSettingsFile))) ?? nil)
            ?? AgentSettings()
    }

    /// Loads per-Mac state and reopens the last repository. Safe to call more than once.
    public func start() async {
        guard !started else { return }
        started = true
        // What an earlier Platform left running when it crashed or was killed stops before any of its work resumes.
        await ProcessLeases.shared.start(in: supportDirectory.appendingPathComponent("processes", isDirectory: true))
        appState = ((try? AtomicJSON.read(AppState.self, from: appStateURL)) ?? nil) ?? AppState()
        loadQuotas()
        status.recentRepositories = appState.recentRepositories
        if let last = appState.lastRepository, FileManager.default.fileExists(atPath: last) {
            do { try await openRepository(path: last) } catch { emit(.error(message: "Could not reopen \(last): \(error)")) }
        }
        if project == nil { await openGeneral() }
    }

    /// No repository: chats still work, in the general workspace, with every installed AI.
    func openGeneral() async {
        if generalPATH == nil {
            let resolution = try? await ShellEnvironment.resolve(tools: toolNames(customAgents: []))
            generalPATH = resolution.map { $0.path.isEmpty ? ShellEnvironment.systemPATH : $0.path } ?? ShellEnvironment.systemPATH
            generalExecutables = resolution?.executables ?? [:]
        }
        status.agents = await AgentHealthChecker.check(settings: agentSettings, customAgents: [], executables: await executablesForAgents(generalExecutables),
                                                       childPATH: generalPATH ?? ShellEnvironment.systemPATH)
        status.quotas = currentQuotas()
        status.foundAgents = foundAgents()
        try? FileManager.default.createDirectory(at: chatPaths.root, withIntermediateDirectories: true)
        loadWorkspace(paths: chatPaths, defaultParticipant: generalDefaultParticipant())
        await refreshRepositoryStatus(emitting: false)
        emit(.snapshot(await snapshot()))
    }

    private var appStateURL: URL { supportDirectory.appendingPathComponent("state.json") }

    // MARK: - Event bus

    func emit(_ event: EngineEvent) {
        sequence += 1
        let envelope = EventEnvelope(sequence: sequence, event: event)
        ring.append(envelope)
        if ring.count > Self.ringCapacity { ring.removeFirst(ring.count - Self.ringCapacity) }
        for continuation in clients.values { continuation.yield(envelope) }
    }

    func snapshot() async -> EngineSnapshot {
        EngineSnapshot(ledger: await project?.store.ledger, config: project?.config, chat: chat,
                       proposedPlan: proposedPlan, status: status, workspace: workspace,
                       terminals: await terminalManager?.list ?? [], otherWorkspaces: otherWorkspaces(), agentSettings: agentSettings)
    }

    func removeClient(_ id: UUID) {
        clients[id] = nil
    }

    // MARK: - Commands

    /// Entry point for every client. Long work is started here and reports through events.
    public func handle(_ envelope: CommandEnvelope, clientID: UUID, continuation: AsyncStream<EventEnvelope>.Continuation) async {
        if case .subscribe(let afterSequence) = envelope.command {
            clients[clientID] = continuation
            // Replay from the ring when the gap is covered; otherwise a fresh snapshot.
            if afterSequence > 0, afterSequence <= sequence, let oldest = ring.first, oldest.sequence <= afterSequence + 1 {
                for event in ring where event.sequence > afterSequence { continuation.yield(event) }
            } else {
                await refreshRepositoryStatus(emitting: false)
                continuation.yield(EventEnvelope(sequence: sequence, event: .snapshot(await snapshot())))
            }
            return
        }
        do {
            try await route(envelope.command)
            emit(.commandAccepted(commandID: envelope.id))
        } catch {
            emit(.commandRejected(commandID: envelope.id, reason: "\(error)"))
        }
    }

    private func route(_ command: EngineCommand) async throws {
        switch command {
        case .subscribe: break
        case .sendMessage(let text): try await startOrchestrator(text: text, planning: false)
        case .generatePlan(let text): try await startOrchestrator(text: text, planning: true)
        case .cancelPlanning: orchestratorTask?.cancel()
        case .clearChat: try clearActiveChat()
        case .newChat(let folderID): try newChat(folderID: folderID)
        case .selectChat(let threadID): try selectChat(threadID)
        case .renameChat(let threadID, let title): try renameChat(threadID, title: title)
        case .deleteChat(let threadID): try deleteChat(threadID)
        case .moveChat(let threadID, let folderID): try moveChat(threadID, to: folderID)
        case .setParticipants(let threadID, let participants): try setParticipants(threadID, participants)
        case .setMergeAnswers(let threadID, let enabled): try setMergeAnswers(threadID, enabled)
        case .setReplyMode(let threadID, let mode): try setReplyMode(threadID, mode)
        case .createFolder(let name, let fromThread): try createFolder(name: name, fromThread: fromThread)
        case .updateFolder(let folder): try updateFolder(folder)
        case .deleteFolder(let folderID): try deleteFolder(folderID)
        case .addContextFiles(let paths, let target): try addContextFiles(paths, to: target)
        case .removeContextFile(let fileID, let target): try removeContextFile(fileID, from: target)
        case .refreshGit: try await refreshGit()
        case .runGit(let action): try await runGit(action)
        case .approvePlan(let planID, let mergeWhenReady): try await approvePlan(planID, mergeWhenReady: mergeWhenReady ?? false)
        case .setPlanWorker(let planID, let taskID, let worker): try await setPlanWorker(planID, taskID: taskID, worker: worker)
        case .rejectPlan(let planID): try rejectPlan(planID)
        case .abortPlan(let planID): try await abortPlan(planID)
        case .cancelTask(let taskID): try await cancelTask(taskID)
        case .retryTask(let taskID): try await retryTask(taskID)
        case .requestDiff(let taskID): try await sendDiff(taskID)
        case .requestLogs(let runID, let afterSequence): try sendLogs(runID: runID, afterSequence: afterSequence)
        case .mergeTask(let taskID): try await mergeTask(taskID)
        case .discardWorktree(let taskID): try await discardWorktree(taskID)
        case .openRepository(let path): try await openRepository(path: path)
        case .switchWorkspace(let path, let threadID): try await switchWorkspace(to: path, threadID: threadID)
        case .closeRepository: try await closeRepository()
        case .scanImports: await scanImports()
        case .importProject(let request): try await importProject(request)
        case .resyncImport(let folderID): try await resyncImport(folderID)
        case .scanChatExport(let path): try await scanChatExport(path)
        case .importChatExport(let request): try await importChatExport(request)
        case .loadGitHub: loadGitHub()
        case .connectGitHub: try connectGitHub()
        case .cancelGitHubSignIn: await cancelGitHubSignIn()
        case .cloneGitHubRepository(let request): try cloneGitHubRepository(request)
        case .saveConfig(let config): try await saveConfig(config)
        case .resolveExecutables: try await resolveExecutables()
        case .saveAgentSettings(let settings): try await saveAgentSettings(settings)
        case .detectCommands: try await detectCommands()
        case .startSwiftUIApp(let macOS, let iOS): try await startSwiftUIApp(macOS: macOS, iOS: iOS)
        case .openInEditor(let taskID, let relativePath, let line): try await openInEditor(taskID: taskID, relativePath: relativePath, line: line)
        case .revealWorktree(let taskID): try await revealWorktree(taskID)
        case .clearLessons: try await clearLessons()
        case .runTerminal(let command, let cwd): try await runTerminal(command: command, cwd: cwd)
        case .stopTerminal(let id): await terminals.stop(id)
        case .restartTerminal(let id): try await restartTerminal(id)
        case .removeTerminal(let id): await terminals.remove(id)
        case .requestTerminalOutput(let id): await sendTerminalOutput(id)
        case .checkURL(let url, let terminalID): await checkURL(url, terminalID: terminalID)
        case .requestArtifacts: emit(.artifacts(collectArtifacts()))
        case .listFiles: try await listFiles()
        case .searchFiles(let query): try await searchFiles(query)
        case .answerCommandRequest(let requestID, let approve, let always):
            try await answerCommandRequest(requestID, approve: approve, alwaysAllow: always)
        case .setGoalsAndConstraints(let goals, let constraints):
            try await updateLedger { ledger in
                ledger.goals = goals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                ledger.constraints = constraints.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
        }
    }

    // MARK: - Shared helpers

    /// How many tasks may run at once (Autopilot setting; 1 unless parallel lanes are on).
    var lanes: Int { project?.config.effectiveAutopilot.lanes ?? 1 }

    /// Parallel lanes: wait for another task's merge to finish before acting on this one.
    func waitForMerge() async {
        while merging { try? await Task.sleep(for: .milliseconds(200)) }
    }

    func requireProject() throws -> Project {
        guard let project else { throw EngineError("Open a repository first.") }
        return project
    }

    var isBusy: Bool { !activeRuns.isEmpty || orchestratorTask != nil || merging || !completionsInProgress.isEmpty }

    @discardableResult
    func updateLedger(_ body: @Sendable (inout Ledger) throws -> Void) async throws -> Ledger {
        let project = try requireProject()
        let ledger = try await project.store.update(body)
        emit(.ledgerUpdated(revision: ledger.revision, ledger: ledger))
        return ledger
    }

    /// Plan and task news goes to the chat the plan came from, else the active chat.
    func postSystemMessage(_ text: String, threadID: UUID? = nil) {
        appendChat(ChatMessage(role: .system, text: text), threadID: threadID ?? planThreadID)
    }

    func appendChat(_ message: ChatMessage, threadID: UUID? = nil) {
        let target = threadID.flatMap { id in workspace.thread(id)?.id } ?? (try? ensureActiveThread())?.id
        guard let target else { return }
        appendMessage(message, to: target)
    }

    func attention(_ title: String, _ body: String) {
        if project?.config.notificationsEnabled ?? true { emit(.attention(title: title, body: body)) }
    }

    /// The linger after the last step ran out with nothing started since: the Mac may sleep again.
    private func releasePowerIfIdle() {
        powerRelease = nil
        guard activeRuns.isEmpty, orchestratorTask == nil, !merging, restacking == nil, let token = powerToken else { return }
        ProcessInfo.processInfo.endActivity(token)
        powerToken = nil
    }

    /// Whether Platform is holding the Mac awake (tests).
    var keepsMacAwake: Bool { powerToken != nil }

    /// Keeps the Mac awake while an agent, verification or merge runs, and for a few minutes after, so the gaps between
    /// steps never let it sleep (SPEC §5.6).
    func updatePowerAndActivity() async {
        let active = !activeRuns.isEmpty || orchestratorTask != nil || merging || restacking != nil
        if active {
            powerRelease?.cancel()
            powerRelease = nil
            if powerToken == nil {
                powerToken = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                                   reason: "Platform is running an agent task")
            }
        } else if powerToken != nil, powerRelease == nil {
            powerRelease = Task { [weak self] in
                do { try await Task.sleep(for: Self.powerLinger) } catch { return }
                await self?.releasePowerIfIdle()
            }
        }

        var activity: String?
        let ledger = await project?.store.ledger
        let running = (ledger?.tasks ?? []).filter { activeRuns[$0.id] != nil }
        func verb(_ task: AgentTask) -> String {
            reviewing.contains(task.id) ? "Reviewing" : task.status == .verifying ? "Verifying" : "Running"
        }
        if running.count == 1, let task = running.first {
            activity = "\(verb(task)) \(task.definition.id): \(task.definition.title)"
        } else if !running.isEmpty {
            activity = running.map { "\(verb($0)) \($0.definition.id)" }.joined(separator: " · ")
        } else if let restacking, let task = ledger?.task(restacking) {
            activity = "Re-checking \(task.definition.id) on the latest commit…"
        } else if orchestratorTask != nil {
            let who = status.replyingProvider.map { " (\($0.displayName))" } ?? ""
            activity = (orchestratorIsPlanning ? "Planning…" : "Replying…") + who
        } else if merging {
            activity = "Merging…"
        }
        status.activity = activity
        status.plannerRunning = orchestratorTask != nil && orchestratorIsPlanning
        status.chatRunning = orchestratorTask != nil && !orchestratorIsPlanning
        status.merging = merging
        emit(.statusUpdated(status))
    }

    func refreshRepositoryStatus(emitting: Bool = true) async {
        if let project {
            status.repositoryPath = project.repositoryRoot
            do {
                let state = try await project.git.inspect(project.repositoryRoot)
                status.currentBranch = state.branch
                status.currentHead = state.head
                // Uncommitted edits of yours block nothing: tasks work in worktrees and git guards merges.
                var problems = state.problems(targetBranch: project.config.targetBranch, allowUncommitted: true)
                if let journalProblem { problems.insert(journalProblem, at: 0) }
                if project.config.verificationCommands.isEmpty {
                    problems.append(RepositoryProblem.noChecks)
                }
                status.repositoryProblems = problems
            } catch {
                status.repositoryProblems = ["\(error)"]
            }
        } else {
            status.repositoryPath = nil
            status.currentBranch = nil
            status.currentHead = nil
            status.repositoryProblems = []
        }
        status.recentRepositories = appState.recentRepositories
        if emitting { emit(.statusUpdated(status)) }
    }

    func agentHealth(_ provider: AgentProvider) -> AgentHealth? {
        status.agents.first { $0.provider == provider }
    }

    func childEnvironment() -> [String: String] {
        ShellEnvironment.childEnvironment(path: project?.config.childPATH ?? generalPATH ?? ShellEnvironment.systemPATH)
    }

    // MARK: - Repository and configuration

    func toolNames(customAgents: [ProjectConfig.CustomAgent]) -> [String] {
        let custom = (agentSettings.agents + customAgents).map { $0.command.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("/") }
        return Array(Set(["git"] + CommandDetector.candidateTools + AgentCLIRegistry.builtIn.map(\.command) + custom)).sorted()
    }

    func openRepository(path: String) async throws {
        guard !isBusy else { throw EngineError("Wait for the current work to finish before switching repositories.") }
        let bootstrap = GitManager(git: "/usr/bin/git", childPATH: ShellEnvironment.systemPATH)
        let state: RepositoryState
        do { state = try await bootstrap.inspect(path) } catch { throw EngineError("\(error)") }

        let projectID = ProjectPaths.projectID(forRepositoryRoot: state.root)
        let paths = ProjectPaths(supportDirectory: supportDirectory, projectID: projectID)
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)

        var config: ProjectConfig
        var isNew = false
        var redetected = false
        // Platform's own screenshot helper for web projects, refreshed for this version of Platform.
        let webHelper = Screenshots.installWebHelper(supportDirectory: supportDirectory)
        // And its Xcode helper, which builds, tests and takes pictures of macOS and iOS apps.
        let xcodeHelper = XcodeHelper.install(supportDirectory: supportDirectory)
        if let existing = try? AtomicJSON.read(ProjectConfig.self, from: paths.config) {
            config = existing
            config.repositoryPath = state.root
            // Saved before Platform knew how to check this kind of repository: look again.
            if config.verificationCommands.isEmpty, config.setupCommands.isEmpty {
                let detected = CommandDetector.detect(repositoryRoot: state.root, executables: config.executables, xcodeHelper: xcodeHelper)
                if !detected.verification.isEmpty {
                    config.setupCommands = detected.setup
                    config.verificationCommands = detected.verification
                    redetected = true
                }
            }
            // Until the project has had a screenshot command, look each time it opens (a front end may have
            // appeared since); once it has, one you remove stays removed.
            if config.screenshotCommand != nil {
                if config.screenshotCommandSeen != true { config.screenshotCommandSeen = true; redetected = true }
            } else if config.screenshotCommandSeen != true,
                      let found = Screenshots.find(root: URL(fileURLWithPath: state.root), executables: config.executables, helper: webHelper,
                                                   xcodeHelper: xcodeHelper) {
                config.screenshotCommand = found.command
                config.screenshotCommandSeen = true
                // A front end in a subfolder also needs its dependencies installed (below, once no plan is active).
                if found.kind == .web, let folder = found.folder { config.pendingFrontEndSetup = folder }
                redetected = true
            }
        } else {
            isNew = true
            let resolution = try await ShellEnvironment.resolve(tools: toolNames(customAgents: []))
            config = ProjectConfig(repositoryPath: state.root, targetBranch: state.branch ?? "main",
                                   executables: resolution.executables,
                                   childPATH: resolution.path.isEmpty ? ShellEnvironment.systemPATH : resolution.path,
                                   orchestrator: ModelSelection(provider: .claude))
            let detected = CommandDetector.detect(repositoryRoot: state.root, executables: resolution.executables, xcodeHelper: xcodeHelper)
            config.setupCommands = detected.setup
            config.verificationCommands = detected.verification
            config.screenshotCommand = Screenshots.detect(root: URL(fileURLWithPath: state.root), executables: resolution.executables,
                                                          helper: webHelper, xcodeHelper: xcodeHelper)
            config.screenshotCommandSeen = config.screenshotCommand != nil ? true : nil
        }

        guard !isBusy else { throw EngineError("Wait for the current work to finish before switching repositories.") }
        if project?.repositoryRoot != state.root {
            await resetTerminals()
            pendingFixPlans = [:]
        }
        let store = try LedgerStore(paths: paths, projectID: projectID, repositoryPath: state.root, targetBranch: config.targetBranch)
        let git = GitManager(git: config.executables["git"] ?? "/usr/bin/git", childPATH: config.childPATH)
        let openedProject = Project(repositoryRoot: state.root, projectID: projectID, paths: paths, store: store, config: config, git: git)
        project = openedProject
        loadWorkspace(paths: paths, defaultParticipant: config.orchestrator)
        proposedPlan = nil
        proposedPlanThreadID = nil
        planThreadID = nil
        journalProblem = nil

        status.agents = await AgentHealthChecker.check(settings: agentSettings, customAgents: config.customAgents,
                                                       executables: await executablesForAgents(config.executables), childPATH: config.childPATH)
        status.quotas = currentQuotas()
        status.foundAgents = foundAgents()
        if isNew {
            // Start with an orchestrator that can actually run.
            if agentHealth(config.orchestrator.provider)?.canLead != true,
               let usable = status.agents.first(where: \.canWork) ?? status.agents.first(where: \.canLead) {
                project?.config.orchestrator = ModelSelection(provider: usable.provider)
            }
            if let project { try AtomicJSON.write(project.config, to: paths.config) }
        } else if redetected, let project {
            try AtomicJSON.write(project.config, to: paths.config)
        }

        await ensureRouting()
        refreshRunSuggestions()

        appState.lastRepository = state.root
        appState.recentRepositories = ([state.root] + appState.recentRepositories.filter { $0 != state.root }).prefix(8).map { $0 }
        try? AtomicJSON.write(appState, to: appStateURL)

        let ledger = await store.ledger
        guard project?.store === store else { return }
        planThreadID = ledger.activePlan?.threadID
        restoreProposedPlan(paths: paths, ledger: ledger)
        let resume = await recover()
        await applyPendingFrontEndSetup()
        await backfillUsageHistory(in: openedProject)
        await recoverPlanCompletion(in: openedProject)
        guard project?.store === store else { return }
        await refreshRepositoryStatus(emitting: false)
        emit(.snapshot(await snapshot()))
        await updatePowerAndActivity()
        // The tasks Platform was running when it stopped carry on: they were started, so they need no new start. So do
        // tasks an earlier restart stopped that haven't started again yet (they waited for the work below them).
        let afterRestart = Self.stoppedByRestart(await store.ledger)
        if resume || afterRestart {
            await scheduleNext(userInitiated: true)
        } else {
            // Work that passed and waits to merge (stacked on a task that has merged since, or held by concerns before
            // Merge when checks pass): merged now, and the plan carries on from there.
            let now = await store.ledger
            if let plan = now.activePlan {
                let tasks = now.tasks(inPlan: plan.id)
                await mergeWaitingWork(tasks, plan: plan)
                // A task waiting out a backoff or a usage limit was already on its way: it starts when its wait is over,
                // or now if that passed while Platform was closed.
                if let soonest = tasks.filter({ $0.status == .queued }).compactMap(\.retryAfter).min() {
                    wakeScheduler(at: max(soonest, Date()))
                }
            }
        }
    }

    func closeRepository() async throws {
        guard !isBusy else { throw EngineError("Wait for the current work to finish before closing the repository.") }
        await resetTerminals()
        pendingFixPlans = [:]
        project = nil
        chat = []
        workspace = ChatWorkspace()
        proposedPlan = nil
        proposedPlanThreadID = nil
        planThreadID = nil
        journalProblem = nil
        appState.lastRepository = nil
        try? AtomicJSON.write(appState, to: appStateURL)
        await openGeneral()
    }

    /// An approval is bound to the configuration hash, so anything that changes what the host
    /// runs is refused while a plan is active.
    private func ensureConfigChangeAllowed(_ new: ProjectConfig) async throws {
        let project = try requireProject()
        guard await project.store.ledger.activePlan != nil else { return }
        if ConfigHash.compute(new) != ConfigHash.compute(project.config) {
            throw EngineError("Commands, executables and the target branch are locked while a plan is active. Abort the plan to change them.")
        }
    }

    func applyConfig(_ config: ProjectConfig) async throws {
        guard var project else { throw EngineError("Open a repository first.") }
        try AtomicJSON.write(config, to: project.paths.config)
        let branchChanged = config.targetBranch != project.config.targetBranch
        project.config = config
        project.git = GitManager(git: config.executables["git"] ?? "/usr/bin/git", childPATH: config.childPATH)
        self.project = project
        if branchChanged { try await updateLedger { $0.targetBranch = config.targetBranch } }
        emit(.configUpdated(config))
        refreshRunSuggestions()
        await refreshRepositoryStatus()
    }

    private func saveConfig(_ incoming: ProjectConfig) async throws {
        let project = try requireProject()
        var config = incoming
        config.repositoryPath = project.repositoryRoot
        config.targetBranch = config.targetBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !config.targetBranch.isEmpty else { throw EngineError("The target branch cannot be empty.") }
        guard config.agentTimeoutSeconds > 0, config.plannerTimeoutSeconds > 0 else { throw EngineError("Timeouts must be positive.") }
        for command in config.setupCommands + config.verificationCommands + [config.mapd.command].compactMap({ $0 }) {
            guard !command.id.trimmingCharacters(in: .whitespaces).isEmpty else { throw EngineError("Every command needs an ID.") }
            guard command.executable.hasPrefix("/") else {
                throw EngineError("Command \"\(command.id)\": the executable must be an absolute path (found \"\(command.executable)\").")
            }
            guard command.timeoutSeconds > 0 else { throw EngineError("Command \"\(command.id)\": the timeout must be positive.") }
        }
        let ids = (config.setupCommands + config.verificationCommands).map(\.id)
        guard Set(ids).count == ids.count else { throw EngineError("Command IDs must be unique.") }
        do {
            _ = try AgentCLIRegistry.merged(custom: config.customAgents.map { AgentCLI(id: $0.id, displayName: $0.displayName, command: $0.command) })
        } catch {
            throw EngineError("Custom agents: \(error)")
        }
        try await ensureConfigChangeAllowed(config)
        // A screenshot command you set or keep marks the project, so removing it later sticks.
        if config.screenshotCommand != nil { config.screenshotCommandSeen = true }

        let agentsChanged = config.customAgents != project.config.customAgents
        try await applyConfig(config)
        if agentsChanged { try await resolveExecutables() }
    }

    private func resolveExecutables() async throws {
        guard let project else {
            // General chats: look through the login shell again, then check every agent.
            let resolution = try await ShellEnvironment.resolve(tools: toolNames(customAgents: []))
            generalPATH = resolution.path.isEmpty ? ShellEnvironment.systemPATH : resolution.path
            generalExecutables = resolution.executables
            agentExecutables = [:]
        lookedFor = []
            lookedFor = []
            await recheckAgents()
            emit(.statusUpdated(status))
            return
        }
        var config = project.config
        let resolution = try await ShellEnvironment.resolve(tools: toolNames(customAgents: config.customAgents))
        // Keep entries the user added by hand; refresh everything the shell can see.
        config.executables.merge(resolution.executables) { _, new in new }
        if !resolution.path.isEmpty { config.childPATH = resolution.path }
        try await ensureConfigChangeAllowed(config)
        try await applyConfig(config)
        agentExecutables = [:]
        lookedFor = []
        status.agents = await AgentHealthChecker.check(settings: agentSettings, customAgents: config.customAgents,
                                                       executables: await executablesForAgents(config.executables), childPATH: config.childPATH)
        status.quotas = currentQuotas()
        status.foundAgents = foundAgents()
        emit(.statusUpdated(status))
    }

    func detectCommands() async throws {
        let project = try requireProject()
        var config = project.config
        let xcodeHelper = XcodeHelper.install(supportDirectory: supportDirectory)
        let detected = CommandDetector.detect(repositoryRoot: project.repositoryRoot, executables: config.executables, xcodeHelper: xcodeHelper)
        // A screenshot command found now is kept even when there are no checks; one already set is never cleared.
        let screens = Screenshots.detect(root: URL(fileURLWithPath: project.repositoryRoot), executables: config.executables,
                                         helper: Screenshots.installWebHelper(supportDirectory: supportDirectory), xcodeHelper: xcodeHelper)
        if let screens {
            config.screenshotCommand = screens
            config.screenshotCommandSeen = true
        }
        guard !detected.setup.isEmpty || !detected.verification.isEmpty else {
            if screens != nil { try await applyConfig(config) }
            let missing = detected.missingTools.isEmpty ? "" : " Missing from your shell: \(detected.missingTools.joined(separator: ", "))."
            throw EngineError("No checks found (looked for package.json, Package.swift, Xcode projects, Cargo.toml, go.mod, Python projects and a Makefile). Add a build, test or lint command in Settings → Commands.\(missing)")
        }
        config.setupCommands = detected.setup
        config.verificationCommands = detected.verification
        config.pendingFrontEndSetup = nil
        try await ensureConfigChangeAllowed(config)
        try await applyConfig(config)
    }

    // MARK: - Diff, logs, editor

    private func sendDiff(_ taskID: UUID) async throws {
        let project = try requireProject()
        guard let task = await project.store.ledger.task(taskID) else { throw EngineError("Unknown task.") }
        guard let base = task.baseCommit, let candidate = task.candidateCommit else {
            throw EngineError("\(task.definition.id) has no candidate commit to diff yet.")
        }
        do {
            emit(.diff(try await project.git.diff(repository: project.repositoryRoot, taskID: taskID, base: base, candidate: candidate)))
        } catch {
            throw EngineError("\(error)")
        }
    }

    private func sendLogs(runID: UUID, afterSequence: UInt64) throws {
        let project = try requireProject()
        emit(.logs(runID: runID, AgentRunner.loadEvents(runDirectory: project.paths.runDirectory(runID), afterSequence: afterSequence)))
    }

    private func openInEditor(taskID: UUID, relativePath: String, line: Int?) async throws {
        let project = try requireProject()
        guard let task = await project.store.ledger.task(taskID) else { throw EngineError("Unknown task.") }
        // A merged task's file lives in the repository; anything else lives in its worktree.
        let base = task.status == .merged ? project.repositoryRoot : (task.worktreePath ?? project.repositoryRoot)
        let file = URL(fileURLWithPath: base).appendingPathComponent(relativePath).standardizedFileURL
        guard file.path.hasPrefix(URL(fileURLWithPath: base).standardizedFileURL.path + "/") else {
            throw EngineError("That path is outside the task's files.")
        }
        guard FileManager.default.fileExists(atPath: file.path) else { throw EngineError("\(relativePath) no longer exists there.") }
        let encoded = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
        let editorURL = URL(string: "vscode://file\(encoded)\(line.map { ":\($0)" } ?? "")")
        let opened = await MainActor.run {
            if let editorURL, NSWorkspace.shared.urlForApplication(toOpen: editorURL) != nil { return NSWorkspace.shared.open(editorURL) }
            return NSWorkspace.shared.open(file)
        }
        guard opened else { throw EngineError("Could not open \(relativePath).") }
    }

    private func revealWorktree(_ taskID: UUID) async throws {
        let project = try requireProject()
        guard let task = await project.store.ledger.task(taskID) else { throw EngineError("Unknown task.") }
        guard let worktree = task.worktreePath, FileManager.default.fileExists(atPath: worktree) else {
            throw EngineError("\(task.definition.id) has no worktree on disk.")
        }
        await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree)]) }
    }
}

/// In-process client: the same envelopes the iOS remote will send over a socket (SPEC §3.4).
public final class LocalEngineClient: EngineClient, Sendable {
    public let events: AsyncStream<EventEnvelope>
    private let commands: AsyncStream<CommandEnvelope>.Continuation
    private let pump: Task<Void, Never>

    public init(engine: Engine) {
        let clientID = UUID()
        let (events, eventContinuation) = AsyncStream<EventEnvelope>.makeStream(bufferingPolicy: .unbounded)
        let (commandStream, commands) = AsyncStream<CommandEnvelope>.makeStream()
        self.events = events
        self.commands = commands
        // One consumer keeps this client's commands in the order they were sent.
        pump = Task {
            for await envelope in commandStream {
                await engine.handle(envelope, clientID: clientID, continuation: eventContinuation)
            }
            await engine.removeClient(clientID)
            eventContinuation.finish()
        }
    }

    deinit {
        commands.finish()
    }

    public func send(_ command: EngineCommand) async throws -> UUID {
        let envelope = CommandEnvelope(command: command)
        commands.yield(envelope)
        return envelope.id
    }

    /// Sends a command under the ID its sender gave it (the iPhone remote matches answers by it).
    public func send(_ envelope: CommandEnvelope) {
        commands.yield(envelope)
    }
}

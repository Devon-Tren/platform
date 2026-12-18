import Foundation

/// The one boundary between any UI and the engine (SPEC §3.4). The Mac UI sends these
/// in-process; the iOS remote sends the same values over a socket.
public enum EngineCommand: Codable, Sendable {
    // Remote-allowed
    case subscribe(afterSequence: UInt64)
    case sendMessage(text: String)
    case generatePlan(text: String)
    /// `mergeWhenReady`: approve once and let the engine merge each task that passes, then start the next.
    case approvePlan(planID: UUID, mergeWhenReady: Bool? = nil)
    /// Overrides who runs one task of the proposed plan (nil goes back to the route's choice).
    case setPlanWorker(planID: UUID, taskID: String, worker: ModelSelection?)
    case rejectPlan(planID: UUID)
    case abortPlan(planID: UUID)
    case cancelTask(taskID: UUID)
    case retryTask(taskID: UUID)
    case requestDiff(taskID: UUID)
    case requestLogs(runID: UUID, afterSequence: UInt64)
    case mergeTask(taskID: UUID)
    case discardWorktree(taskID: UUID)
    case cancelPlanning
    case clearChat
    // Chats and projects. Messages and plans go to the active chat.
    case newChat(folderID: UUID?)
    case selectChat(threadID: UUID)
    case renameChat(threadID: UUID, title: String)
    case deleteChat(threadID: UUID)
    case moveChat(threadID: UUID, folderID: UUID?)
    case setParticipants(threadID: UUID, participants: [ModelSelection])
    case setMergeAnswers(threadID: UUID, enabled: Bool)
    case setReplyMode(threadID: UUID, mode: ChatReplyMode)
    // Mac-local only. A remote server must reject these before routing.
    /// Makes a project; with `fromThread`, that chat moves into it and its AIs become the default.
    case createFolder(name: String, fromThread: UUID?)
    case updateFolder(ChatFolder)
    case deleteFolder(folderID: UUID)
    case addContextFiles(paths: [String], target: ContextTarget)
    case removeContextFile(fileID: UUID, target: ContextTarget)
    case refreshGit
    case runGit(GitAction)
    case openRepository(path: String)
    case closeRepository
    /// Opens another workspace (a repository, or general chats when nil) and, when given, one of its chats.
    case switchWorkspace(repositoryPath: String?, threadID: UUID?)
    /// Lists folders Claude Code and Codex have worked in (answered with `.importableProjects`).
    case scanImports
    /// Makes Platform's own project from one: opens its repository (or uses general chats), copies in
    /// Claude Code memory, recent Claude Code and Codex sessions and an overview, and sets its AIs.
    case importProject(ImportRequest)
    case resyncImport(folderID: UUID)
    /// Reads a Claude app or ChatGPT data export (a .zip or the folder it unzips to); answered with `.chatExportScanned`.
    case scanChatExport(path: String)
    /// Makes a project (or adds to one) from a project and chats in such an export.
    case importChatExport(ChatExportImportRequest)
    /// Asks the GitHub CLI who is signed in and lists their repositories (answered with `.gitHubUpdated`).
    case loadGitHub
    /// Signs in to GitHub with the GitHub CLI in the browser; `.gitHubUpdated` carries the one-time code to enter.
    case connectGitHub
    case cancelGitHubSignIn
    /// Clones a repository and opens it as Platform's repository (answered with `.gitHubCloned`).
    case cloneGitHubRepository(GitHubCloneRequest)
    case saveConfig(ProjectConfig)
    /// Saves the user's agents (for every repository): changes to the built-in ones and agents they added. Each one is
    /// looked for and checked again.
    case saveAgentSettings(AgentSettings)
    case resolveExecutables
    case detectCommands
    /// In a repository with no checks yet: writes a new SwiftUI app (an Xcode project with a test target) for macOS,
    /// iOS or both, commits it and finds its checks.
    case startSwiftUIApp(macOS: Bool, iOS: Bool)
    case openInEditor(taskID: UUID, relativePath: String, line: Int?)
    case revealWorktree(taskID: UUID)
    case setGoalsAndConstraints(goals: [String], constraints: [String])
    /// Forget what earlier tasks taught the engine in this repository.
    case clearLessons
    /// Runs a command in a login shell in the repository (or `cwd`, which must be inside it or a task's worktree).
    case runTerminal(command: String, cwd: String?)
    case stopTerminal(id: UUID)
    case restartTerminal(id: UUID)
    case removeTerminal(id: UUID)
    /// Replies with `terminalOutput(replace: true)`: everything still kept for that command.
    case requestTerminalOutput(id: UUID)
    /// Fetches a local address (localhost only) and records what came back on the command that printed it.
    case checkURL(url: String, terminalID: UUID?)
    /// Runs or dismisses a command an AI asked to run from the chat. `alwaysAllow` also lets the AIs run that exact
    /// command in this repository from now on without asking.
    case answerCommandRequest(requestID: UUID, approve: Bool, alwaysAllow: Bool)
    /// Replies with `artifacts`: the pages, SVGs, diagrams and charts the AIs made in this workspace's chats.
    case requestArtifacts
    /// Replies with `files`: the repository's files git doesn't ignore, for the explorer. Mac only.
    case listFiles
    /// Replies with `fileSearch`: the lines of the repository's files that match (Find in Files). Mac only.
    case searchFiles(FileSearchQuery)

    public var isRemoteAllowed: Bool {
        switch self {
        case .subscribe, .sendMessage, .generatePlan, .approvePlan, .setPlanWorker, .rejectPlan, .abortPlan, .cancelTask,
             .retryTask, .requestDiff, .requestLogs, .mergeTask, .discardWorktree, .cancelPlanning, .clearChat,
             .newChat, .selectChat, .renameChat, .deleteChat, .moveChat, .setParticipants, .setMergeAnswers, .setReplyMode:
            true
        case .openRepository, .closeRepository, .switchWorkspace, .saveConfig, .saveAgentSettings, .resolveExecutables, .detectCommands,
             .startSwiftUIApp,
             .openInEditor, .revealWorktree, .setGoalsAndConstraints, .clearLessons, .createFolder, .updateFolder, .deleteFolder,
             .addContextFiles, .removeContextFile, .refreshGit, .runGit, .scanImports, .importProject, .resyncImport,
             .scanChatExport, .importChatExport, .loadGitHub, .connectGitHub, .cancelGitHubSignIn, .cloneGitHubRepository,
             .runTerminal, .stopTerminal, .restartTerminal, .removeTerminal, .requestTerminalOutput, .checkURL,
             .answerCommandRequest, .requestArtifacts, .listFiles, .searchFiles:
            false
        }
    }

    /// What the `platform` command line on this Mac may send (`ControlSocket`, `ControlServer`): what a paired phone
    /// may, and opening a repository. Never push, git, terminals, settings or imports: those stay in the Mac's window.
    public var isCommandLineAllowed: Bool {
        if isRemoteAllowed { return true }
        if case .openRepository = self { return true }
        return false
    }
}

/// Everything a client needs to draw the app from nothing.
public struct EngineSnapshot: Codable, Sendable {
    public var ledger: Ledger?
    public var config: ProjectConfig?
    /// Messages of the active chat.
    public var chat: [ChatMessage]
    public var proposedPlan: ProposedPlan?
    public var status: EngineStatus
    public var workspace: ChatWorkspace?
    public var terminals: [TerminalSession]?
    /// Every other repository's (and general chats') projects and chats, newest first.
    public var otherWorkspaces: [WorkspaceSummary]?
    /// The user's agents, shared by every repository.
    public var agentSettings: AgentSettings?

    public init(ledger: Ledger? = nil, config: ProjectConfig? = nil, chat: [ChatMessage] = [],
                proposedPlan: ProposedPlan? = nil, status: EngineStatus = EngineStatus(), workspace: ChatWorkspace? = nil,
                terminals: [TerminalSession]? = nil, otherWorkspaces: [WorkspaceSummary]? = nil, agentSettings: AgentSettings? = nil) {
        self.terminals = terminals
        self.otherWorkspaces = otherWorkspaces
        self.agentSettings = agentSettings
        self.ledger = ledger
        self.config = config
        self.chat = chat
        self.proposedPlan = proposedPlan
        self.status = status
        self.workspace = workspace
    }
}

/// Live engine state that is not part of the ledger.
public struct EngineStatus: Codable, Sendable, Hashable {
    public var repositoryPath: String?
    public var currentBranch: String?
    public var currentHead: String?
    /// Reasons the repository cannot take a plan right now (dirty tree, wrong branch, …).
    public var repositoryProblems: [String]
    public var agents: [AgentHealth]
    /// "Planning…", "Running T1…" — one line for the menu bar and status strip.
    public var activity: String?
    public var plannerRunning: Bool
    public var chatRunning: Bool
    public var merging: Bool
    public var recentRepositories: [String]
    /// The chat an AI is answering in right now.
    public var replyingThreadID: UUID?
    /// The AI answering right now, when a chat has several.
    public var replyingProvider: AgentProvider?
    /// What the orchestrator is doing right now: "Deciding who to ask", "Asking Claude Code: …".
    public var replyingNote: String?
    /// A fetch, pull or push in progress.
    public var gitAction: GitAction?
    /// Each installed AI's subscription usage, as its CLI last reported it.
    public var quotas: [ProviderQuota]?
    /// Commands worth offering in the terminal for this repository (dev servers, run scripts).
    public var runSuggestions: [String]?
    /// Commands an AI asked to run from the chat, waiting for the user's yes.
    public var commandRequests: [CommandRequest]?
    /// Agent CLIs Platform knows how to run that are on this Mac but not added yet, offered with one click.
    public var foundAgents: [KnownAgent]?

    public init(repositoryPath: String? = nil, currentBranch: String? = nil, currentHead: String? = nil,
                repositoryProblems: [String] = [], agents: [AgentHealth] = [], activity: String? = nil,
                plannerRunning: Bool = false, chatRunning: Bool = false, merging: Bool = false,
                recentRepositories: [String] = [], replyingThreadID: UUID? = nil, replyingProvider: AgentProvider? = nil,
                gitAction: GitAction? = nil) {
        self.repositoryPath = repositoryPath
        self.currentBranch = currentBranch
        self.currentHead = currentHead
        self.repositoryProblems = repositoryProblems
        self.agents = agents
        self.activity = activity
        self.plannerRunning = plannerRunning
        self.chatRunning = chatRunning
        self.merging = merging
        self.recentRepositories = recentRepositories
        self.replyingThreadID = replyingThreadID
        self.replyingProvider = replyingProvider
        self.gitAction = gitAction
    }
}

public enum EngineEvent: Codable, Sendable {
    case snapshot(EngineSnapshot)
    case commandAccepted(commandID: UUID)
    case commandRejected(commandID: UUID, reason: String)
    case chatMessage(ChatMessage)
    case chatCleared
    /// The active chat changed; these are its messages.
    case chatReplaced(threadID: UUID, messages: [ChatMessage])
    case workspaceUpdated(ChatWorkspace)
    case gitOverview(GitOverview?)
    case gitActionFinished(action: GitAction, succeeded: Bool, message: String)
    case chatDelta(runID: UUID, text: String)
    case planProposed(ProposedPlan?)
    case ledgerUpdated(revision: Int, ledger: Ledger)
    case configUpdated(ProjectConfig)
    case statusUpdated(EngineStatus)
    case agentEvent(taskID: UUID?, AgentEvent)
    case verificationProgress(taskID: UUID, CommandResult)
    case diff(TaskDiff)
    case logs(runID: UUID, [AgentEvent])
    /// Something the user should be told even when the window is closed.
    case attention(title: String, body: String)
    case importableProjects([ImportableProject])
    /// What a Claude app or ChatGPT export holds.
    case chatExportScanned(ChatExport)
    case gitHubUpdated(GitHubAccount)
    /// A clone finished and is now the open repository.
    case gitHubCloned(path: String)
    /// An import finished; the UI opens this project.
    case projectImported(folderID: UUID)
    case error(message: String)
    case terminalsUpdated([TerminalSession])
    /// Newest first.
    case artifacts([Artifact])
    /// New output lines of one command; `replace` sends everything kept so far instead.
    case terminalOutput(id: UUID, lines: [String], firstLine: Int, replace: Bool)
    /// The repository's files, answering `listFiles`.
    case files(RepositoryFiles)
    /// The lines that match, answering `searchFiles`.
    case fileSearch(FileSearchResults)
}

/// The files of the open repository that git doesn't ignore (tracked, and untracked but not ignored), relative to its
/// root and sorted. Only the Mac's explorer asks for them; a phone never gets them.
public struct RepositoryFiles: Codable, Sendable, Hashable {
    public var repositoryPath: String
    public var paths: [String]
    /// More files than `RepositoryFiles.limit`: only the first ones are listed.
    public var truncated: Bool

    public static let limit = 25_000

    public init(repositoryPath: String, paths: [String], truncated: Bool) {
        self.repositoryPath = repositoryPath
        self.paths = paths
        self.truncated = truncated
    }
}

/// Find in Files: what to look for in the open repository's files (those git doesn't ignore, text only).
public struct FileSearchQuery: Codable, Sendable, Hashable {
    public var text: String
    public var matchCase: Bool
    public var wholeWord: Bool
    /// `text` is an extended regular expression rather than literal text.
    public var regex: Bool

    public init(text: String, matchCase: Bool = false, wholeWord: Bool = false, regex: Bool = false) {
        self.text = text
        self.matchCase = matchCase
        self.wholeWord = wholeWord
        self.regex = regex
    }
}

/// The lines that matched a `FileSearchQuery`, in file order. Only the Mac's search view asks; a phone never gets them.
public struct FileSearchResults: Codable, Sendable, Hashable {
    public struct Hit: Codable, Sendable, Hashable {
        public var path: String
        /// Counted from 1.
        public var line: Int
        /// The line, cut to about `FileSearchResults.lineLength` characters around the match.
        public var text: String

        public init(path: String, line: Int, text: String) {
            self.path = path
            self.line = line
            self.text = text
        }
    }

    public var repositoryPath: String
    public var query: FileSearchQuery
    public var hits: [Hit]
    /// More matches than `limit` (or than `perFile` in a file): only the first ones are listed.
    public var truncated: Bool
    /// Why the search couldn't run, such as a regular expression git can't read.
    public var problem: String?

    public static let limit = 2_000
    public static let perFile = 50
    public static let lineLength = 240

    public init(repositoryPath: String, query: FileSearchQuery, hits: [Hit], truncated: Bool, problem: String? = nil) {
        self.repositoryPath = repositoryPath
        self.query = query
        self.hits = hits
        self.truncated = truncated
        self.problem = problem
    }
}

public struct CommandEnvelope: Codable, Sendable {
    public var id: UUID
    public var command: EngineCommand
    public init(id: UUID = UUID(), command: EngineCommand) {
        self.id = id
        self.command = command
    }
}

public struct EventEnvelope: Codable, Sendable {
    public var sequence: UInt64
    public var timestamp: Date
    public var event: EngineEvent
    public init(sequence: UInt64, timestamp: Date = Date(), event: EngineEvent) {
        self.sequence = sequence
        self.timestamp = timestamp
        self.event = event
    }
}

public protocol EngineClient: AnyObject, Sendable {
    /// Returns the command ID immediately. The outcome arrives as events.
    func send(_ command: EngineCommand) async throws -> UUID
    var events: AsyncStream<EventEnvelope> { get }
}

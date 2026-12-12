import Foundation

// MARK: - Models offered by an agent CLI

/// One choice for an agent's `--model` flag.
public struct ModelOption: Codable, Sendable, Hashable, Identifiable {
    /// The value passed to the CLI, e.g. "opus" or "gpt-6.1-sol".
    public var id: String
    public var name: String
    public var detail: String?
    /// Effort levels this model accepts, when the CLI says; nil = the CLI's list.
    public var efforts: [String]?
    public init(id: String, name: String, detail: String? = nil, efforts: [String]? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
        self.efforts = efforts
    }
}

// MARK: - Chats and projects

/// A file the user added as context. Platform keeps its own copy, so the original can move or change.
public struct ContextFile: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    /// The copy Platform reads from.
    public var path: String
    public var bytes: Int
    /// Text files are put into the prompt; other files are only named.
    public var isText: Bool
    public var addedAt: Date

    public init(id: UUID = UUID(), name: String, path: String, bytes: Int, isText: Bool, addedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.path = path
        self.bytes = bytes
        self.isText = isText
        self.addedAt = addedAt
    }
}

/// A "project" in the UI: a folder of chats that share instructions, context files and AIs.
public struct ChatFolder: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    /// Sent to every AI in every chat of this project.
    public var instructions: String
    public var files: [ContextFile]
    /// The AIs new chats in this project start with.
    public var participants: [ModelSelection]
    /// The folder on disk (holds the copied files).
    public var directory: String
    public var createdAt: Date
    /// Set when the project was imported from Claude Code or Codex; re-syncing refreshes its context.
    public var importedFrom: ImportOrigin?

    public init(id: UUID = UUID(), name: String, instructions: String = "", files: [ContextFile] = [],
                participants: [ModelSelection] = [], directory: String, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.instructions = instructions
        self.files = files
        self.participants = participants
        self.directory = directory
        self.createdAt = createdAt
    }
}

public struct ChatThread: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var title: String
    public var folderID: UUID?
    /// The AIs that answer, in order. The first one also writes plans.
    public var participants: [ModelSelection]
    /// Files attached to this chat only.
    public var attachments: [ContextFile]
    public var messageCount: Int
    public var createdAt: Date
    public var updatedAt: Date
    /// Each AI answers in panel mode: the orchestrator then merges their answers into one recommendation.
    public var mergeAnswers: Bool?
    /// How a chat with several AIs answers. Nil means `.orchestrated`.
    public var replyMode: ChatReplyMode?

    public var effectiveReplyMode: ChatReplyMode { replyMode ?? .orchestrated }

    public init(id: UUID = UUID(), title: String = "New chat", folderID: UUID? = nil, participants: [ModelSelection] = [],
                attachments: [ContextFile] = [], messageCount: Int = 0, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.folderID = folderID
        self.participants = participants
        self.attachments = attachments
        self.messageCount = messageCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// How a chat with several AIs answers.
public enum ChatReplyMode: String, Codable, Sendable, CaseIterable {
    /// The orchestrator decides whom to ask, gathers their input out of sight, and writes the one answer.
    case orchestrated
    /// Every AI answers in turn, each seeing the earlier answers.
    case panel
}

/// Every chat and project of the open repository.
public struct ChatWorkspace: Codable, Sendable, Hashable {
    public var folders: [ChatFolder]
    /// Most recently updated first.
    public var threads: [ChatThread]
    public var activeThreadID: UUID?

    public init(folders: [ChatFolder] = [], threads: [ChatThread] = [], activeThreadID: UUID? = nil) {
        self.folders = folders
        self.threads = threads
        self.activeThreadID = activeThreadID
    }

    public var activeThread: ChatThread? { threads.first { $0.id == activeThreadID } }
    public func folder(_ id: UUID?) -> ChatFolder? { id.flatMap { id in folders.first { $0.id == id } } }
    public func thread(_ id: UUID) -> ChatThread? { threads.first { $0.id == id } }
}

/// The chats and projects of a place that isn't open right now: another repository Platform has opened, or general
/// chats. The side bar lists them with the open one's, so nothing disappears when you switch; opening one switches
/// to its repository.
public struct WorkspaceSummary: Codable, Sendable, Hashable, Identifiable {
    /// nil: general chats (no repository).
    public var repositoryPath: String?
    public var folders: [ChatFolder]
    /// Chats with at least one message, most recently updated first.
    public var threads: [ChatThread]

    public init(repositoryPath: String?, folders: [ChatFolder], threads: [ChatThread]) {
        self.repositoryPath = repositoryPath
        self.folders = folders
        self.threads = threads
    }

    public var id: String { repositoryPath ?? "general" }
    /// The repository's folder name, or "General".
    public var name: String {
        guard let repositoryPath else { return "General" }
        return URL(fileURLWithPath: repositoryPath).lastPathComponent
    }
    /// When anything in it last changed.
    public var updatedAt: Date {
        max(threads.map(\.updatedAt).max() ?? .distantPast, folders.map(\.createdAt).max() ?? .distantPast)
    }
}

/// Where context files go: a project (every chat in it) or one chat.
public enum ContextTarget: Codable, Sendable, Hashable {
    case folder(UUID)
    case thread(UUID)
}

// MARK: - Git

public enum GitAction: String, Codable, Sendable, CaseIterable {
    case fetch, pull, push
    public var label: String {
        switch self {
        case .fetch: "Fetch"
        case .pull: "Pull"
        case .push: "Push"
        }
    }
    public var progressLabel: String {
        switch self {
        case .fetch: "Fetching…"
        case .pull: "Pulling…"
        case .push: "Pushing…"
        }
    }
}

/// What the Source Control panel shows for the open repository.
public struct GitOverview: Codable, Sendable, Hashable {
    public struct Commit: Codable, Sendable, Hashable, Identifiable {
        public var sha: String
        public var subject: String
        public var author: String
        public var date: Date
        /// On this branch but not on its upstream yet.
        public var unpushed: Bool
        public var id: String { sha }
        public init(sha: String, subject: String, author: String, date: Date, unpushed: Bool) {
            self.sha = sha
            self.subject = subject
            self.author = author
            self.date = date
            self.unpushed = unpushed
        }
    }

    public struct Change: Codable, Sendable, Hashable, Identifiable {
        /// "M", "A", "D", "R", "U" or "?" for untracked.
        public var code: String
        public var path: String
        public var staged: Bool
        public var id: String { code + ":" + path }
        public init(code: String, path: String, staged: Bool) {
            self.code = code
            self.path = path
            self.staged = staged
        }
    }

    public struct Remote: Codable, Sendable, Hashable, Identifiable {
        public var name: String
        /// With any user name or token removed.
        public var url: String
        public var id: String { name }
        public init(name: String, url: String) {
            self.name = name
            self.url = url
        }
    }

    public var branch: String?
    public var head: String?
    /// "origin/main", or nil when the branch has no upstream.
    public var upstream: String?
    public var ahead: Int
    public var behind: Int
    public var remotes: [Remote]
    public var changes: [Change]
    public var commits: [Commit]
    public var lastFetch: Date?
    public var refreshedAt: Date

    public init(branch: String? = nil, head: String? = nil, upstream: String? = nil, ahead: Int = 0, behind: Int = 0,
                remotes: [Remote] = [], changes: [Change] = [], commits: [Commit] = [], lastFetch: Date? = nil,
                refreshedAt: Date = Date()) {
        self.branch = branch
        self.head = head
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.remotes = remotes
        self.changes = changes
        self.commits = commits
        self.lastFetch = lastFetch
        self.refreshedAt = refreshedAt
    }
}

// MARK: - Importing from Claude Code and Codex

/// A folder Claude Code or Codex has worked in, found in their local histories.
public struct ImportableProject: Codable, Sendable, Hashable, Identifiable {
    public struct Session: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var source: AgentProvider
        public var title: String
        public var updatedAt: Date
        /// The transcript on disk.
        public var file: String
        public init(id: String, source: AgentProvider, title: String, updatedAt: Date, file: String) {
            self.id = id
            self.source = source
            self.title = title
            self.updatedAt = updatedAt
            self.file = file
        }
    }

    public var path: String
    public var name: String
    /// Inside a git repository: Platform can plan and run work there, not only chat.
    public var isGitRepository: Bool
    public var sources: [AgentProvider]
    /// Newest first.
    public var sessions: [Session]
    /// Claude Code memory files for this folder.
    public var memoryFiles: [String]
    /// CLAUDE.md / AGENTS.md at the folder's root.
    public var instructionFiles: [String]
    public var lastActive: Date
    /// The apps' own projects for this folder, by name (the Codex app's projects).
    public var appProjects: [AppProject]?
    /// Other checkouts of the same repository (worktrees) whose sessions are counted here.
    public var checkouts: [String]?
    public var id: String { path }

    /// A project as one of the apps names it.
    public struct AppProject: Codable, Sendable, Hashable {
        public var source: AgentProvider
        public var name: String
        public init(source: AgentProvider, name: String) {
            self.source = source
            self.name = name
        }
    }

    public init(path: String, name: String, isGitRepository: Bool, sources: [AgentProvider], sessions: [Session] = [],
                memoryFiles: [String] = [], instructionFiles: [String] = [], lastActive: Date,
                appProjects: [AppProject]? = nil, checkouts: [String]? = nil) {
        self.path = path
        self.name = name
        self.isGitRepository = isGitRepository
        self.sources = sources
        self.sessions = sessions
        self.memoryFiles = memoryFiles
        self.instructionFiles = instructionFiles
        self.lastActive = lastActive
        self.appProjects = appProjects
        self.checkouts = checkouts
    }

    /// How likely `other` is the same work under another folder (for suggesting what to merge): 3 for the same
    /// name, 2 when one name is a whole word of the other ("voice" in "realtime-voice-chat") or sits inside it,
    /// 1 for a shared word of four letters or more. App project names count as names.
    public func kinship(with other: ImportableProject) -> Int {
        guard other.path != path else { return 0 }
        func names(_ project: ImportableProject) -> [String] {
            ([project.name] + (project.appProjects ?? []).map(\.name)).map { $0.lowercased() }
        }
        func words(_ name: String) -> [String] {
            name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        let mine = names(self), theirs = names(other)
        if mine.contains(where: { theirs.contains($0) }) { return 3 }
        for a in mine {
            for b in theirs {
                if (a.count >= 3 && words(b).contains(a)) || (b.count >= 3 && words(a).contains(b)) { return 2 }
                if a.count >= 5 && b.count >= 5 && (a.contains(b) || b.contains(a)) { return 2 }
            }
        }
        let shared = Set(mine.flatMap(words).filter { $0.count >= 4 }).intersection(theirs.flatMap(words).filter { $0.count >= 4 })
        return shared.isEmpty ? 0 : 1
    }
}

/// What to bring over, and which AIs work on the imported project.
public struct ImportRequest: Codable, Sendable, Hashable {
    public var path: String
    /// The first is the orchestrator; the others give second opinions.
    public var participants: [ModelSelection]
    public var includeMemory: Bool
    public var includeSessions: Bool
    /// Most recent sessions per tool.
    public var sessionLimit: Int
    /// Other folders whose history is merged into the same project (another app's project for the same work).
    /// `path` stays the one Platform opens.
    public var additionalPaths: [String]?
    /// Add to this existing project instead: it keeps its instructions, files, chats and AIs, stays in the
    /// repository that is open, and gains the history as context (merged with what it imported before).
    public var intoFolderID: UUID?

    public init(path: String, participants: [ModelSelection], includeMemory: Bool = true, includeSessions: Bool = true, sessionLimit: Int = 6,
                additionalPaths: [String]? = nil, intoFolderID: UUID? = nil) {
        self.path = path
        self.participants = participants
        self.includeMemory = includeMemory
        self.includeSessions = includeSessions
        self.sessionLimit = sessionLimit
        self.additionalPaths = additionalPaths
        self.intoFolderID = intoFolderID
    }

    /// Every folder, the main one first, without repeats.
    public var allPaths: [String] {
        var seen = Set<String>()
        return ([path] + (additionalPaths ?? [])).filter { seen.insert($0).inserted }
    }
}

public struct ImportOrigin: Codable, Sendable, Hashable {
    public var path: String
    /// Folders merged in besides `path`.
    public var additionalPaths: [String]?
    public var sources: [AgentProvider]
    public var sessionCount: Int
    public var memoryCount: Int
    public var importedAt: Date
    public var includeMemory: Bool
    public var includeSessions: Bool
    public var sessionLimit: Int

    public init(path: String, sources: [AgentProvider], sessionCount: Int, memoryCount: Int, importedAt: Date = Date(),
                includeMemory: Bool, includeSessions: Bool, sessionLimit: Int) {
        self.path = path
        self.sources = sources
        self.sessionCount = sessionCount
        self.memoryCount = memoryCount
        self.importedAt = importedAt
        self.includeMemory = includeMemory
        self.includeSessions = includeSessions
        self.sessionLimit = sessionLimit
    }

    public var allPaths: [String] { [path] + (additionalPaths ?? []) }
}

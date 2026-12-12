import Foundation

/// A data export downloaded from the Claude app (Settings → Privacy → Export data) or from ChatGPT, which Codex
/// shares (Settings → Data controls → Export data): its projects and chats, so a project that only ever lived in
/// one of those apps can become a Platform project with that history as context.
public struct ChatExport: Codable, Sendable, Equatable {
    public enum App: String, Codable, Sendable, CaseIterable {
        case claude
        case chatgpt

        public var displayName: String { self == .claude ? "Claude app" : "ChatGPT" }
        /// Who answered in its chats.
        public var assistantName: String { self == .claude ? "Claude" : "ChatGPT" }
        public var exportSteps: String {
            self == .claude ? "Claude app → Settings → Privacy → Export data" : "ChatGPT → Settings → Data controls → Export data"
        }
    }

    public struct Project: Codable, Sendable, Equatable, Hashable, Identifiable {
        public var id: String
        /// Empty when the export doesn't name it (ChatGPT's doesn't).
        public var name: String
        public var summary: String?
        public var hasInstructions: Bool
        /// The project's knowledge files, by name.
        public var documents: [String]
        public var updatedAt: Date?

        public init(id: String, name: String, summary: String? = nil, hasInstructions: Bool = false, documents: [String] = [],
                    updatedAt: Date? = nil) {
            self.id = id
            self.name = name
            self.summary = summary
            self.hasInstructions = hasInstructions
            self.documents = documents
            self.updatedAt = updatedAt
        }
    }

    public struct Chat: Codable, Sendable, Equatable, Hashable, Identifiable {
        public var id: String
        public var title: String
        /// The project the export puts it in, when it says (Claude's export doesn't).
        public var projectID: String?
        public var messageCount: Int
        public var updatedAt: Date?
        /// The start of the first thing you asked.
        public var preview: String

        public init(id: String, title: String, projectID: String? = nil, messageCount: Int, updatedAt: Date? = nil, preview: String = "") {
            self.id = id
            self.title = title
            self.projectID = projectID
            self.messageCount = messageCount
            self.updatedAt = updatedAt
            self.preview = preview
        }
    }

    /// The .zip or folder that was opened.
    public var path: String
    public var app: App
    public var projects: [Project]
    /// Newest first.
    public var chats: [Chat]

    public init(path: String, app: App, projects: [Project], chats: [Chat]) {
        self.path = path
        self.app = app
        self.projects = projects
        self.chats = chats
    }

    /// The chats the export puts in this project.
    public func chats(in project: Project) -> [Chat] { chats.filter { $0.projectID == project.id } }

    /// The chats that most likely belong to a project: the ones the export puts in it, or, when it links none (the
    /// Claude app's export doesn't link chats to projects), those whose title or opening words share a distinctive
    /// word of the project's name.
    public func likelyChats(for project: Project) -> [Chat] {
        let linked = chats(in: project)
        if !linked.isEmpty { return linked }
        let words = Self.distinctiveWords(project.name)
        guard !words.isEmpty else { return [] }
        return chats.filter { chat in
            chat.projectID == nil && !Self.distinctiveWords(chat.title + " " + chat.preview).isDisjoint(with: words)
        }
    }

    static let commonWords: Set<String> = ["project", "projects", "with", "from", "that", "this", "these", "about", "into", "your",
                                           "notes", "plan", "plans", "chat", "chats", "help", "what", "have", "will", "make",
                                           "need", "want", "some", "more", "work", "working", "new", "the", "and", "for"]

    /// Lower-cased words of four letters or more that say something about the subject.
    static func distinctiveWords(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count >= 4 && !commonWords.contains($0) })
    }
}

/// Make a Platform project (or add to one) from a project and chats in a Claude app or ChatGPT export.
public struct ChatExportImportRequest: Codable, Sendable, Equatable {
    public var path: String
    /// The export's project whose instructions and knowledge files come along; nil for chats only.
    public var projectID: String?
    public var chatIDs: [String]
    /// The new project's name.
    public var name: String
    public var participants: [ModelSelection]
    /// Add to this existing project instead of making one; its instructions, files, chats and AIs stay.
    public var intoFolderID: UUID?

    public init(path: String, projectID: String?, chatIDs: [String], name: String, participants: [ModelSelection],
                intoFolderID: UUID? = nil) {
        self.path = path
        self.projectID = projectID
        self.chatIDs = chatIDs
        self.name = name
        self.participants = participants
        self.intoFolderID = intoFolderID
    }
}

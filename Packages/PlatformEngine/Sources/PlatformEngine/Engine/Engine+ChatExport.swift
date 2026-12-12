import Foundation
import PlatformKit

/// Importing a project that only lives in the Claude app or ChatGPT/Codex, from the data export the app lets you
/// download: the project's instructions and knowledge files and the chats you pick become a Platform project's
/// context, in the open workspace (no repository is opened or closed).
extension Engine {
    func scanChatExport(_ path: String) async throws {
        let loaded = try await Task.detached { try ChatExportReader.load(path) }.value
        emit(.chatExportScanned(loaded.export))
    }

    func importChatExport(_ request: ChatExportImportRequest) async throws {
        guard !isBusy else { throw EngineError("Wait for the current work to finish before importing.") }
        if request.intoFolderID != nil, workspace.folder(request.intoFolderID) == nil {
            throw EngineError("That project is no longer here. Pick another one, or import as a new project.")
        }
        let path = request.path
        let loaded = try await Task.detached { try ChatExportReader.load(path) }.value
        let project = request.projectID.flatMap { id in loaded.projects.first { $0.project.id == id } }
        let wanted = Set(request.chatIDs)
        let chats = loaded.conversations.filter { wanted.contains($0.chat.id) }
        guard project != nil || !chats.isEmpty else { throw EngineError("Pick a project or at least one chat to import.") }
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
            ?? project?.project.name.nilIfBlank ?? "\(loaded.export.app.displayName) chats"
        let documents = ChatExportDocuments.documents(app: loaded.export.app, label: name, exportPath: path, project: project, chats: chats,
                                                      addingToExisting: request.intoFolderID != nil)
        let folderID = try upsertExportFolder(name: name, app: loaded.export.app, project: project, documents: documents, request: request)
        emit(.projectImported(folderID: folderID))
    }

    /// A new project named `name`, or (into an existing one, or importing the same export project again) the same
    /// project with this export's files replaced. Its other files, instructions, chats and AIs stay.
    private func upsertExportFolder(name: String, app: ChatExport.App, project: ChatExportReader.ProjectData?,
                                    documents: [(name: String, text: String)], request: ChatExportImportRequest) throws -> UUID {
        let prefix = ChatExportDocuments.prefix(app: app, label: name)
        var seen = Set<AgentProvider>()
        var participants = request.participants.filter { AgentAdapters.chatAdapter(for: $0.provider, profiles: agentProfiles) != nil && seen.insert($0.provider).inserted }
        if participants.isEmpty { participants = [defaultParticipant] }

        let index: Int
        if let target = request.intoFolderID, let existing = workspace.folders.firstIndex(where: { $0.id == target }) {
            index = existing
            if workspace.folders[index].participants.isEmpty { workspace.folders[index].participants = participants }
        } else if let existing = workspace.folders.firstIndex(where: { folder in folder.files.contains { $0.name.hasPrefix(prefix) } }) {
            index = existing   // imported from this export project before
            workspace.folders[index].participants = participants
        } else {
            try createFolder(name: name, fromThread: nil)
            index = workspace.folders.count - 1
            let note = "This project continues work started in the \(app.displayName). Its chats\(project?.documents.isEmpty == false ? " and files" : "") are attached as context files: build on that history instead of starting over, and say when something in it looks out of date."
            workspace.folders[index].instructions = [project?.instructions, note].compactMap { $0 }.joined(separator: "\n\n")
            workspace.folders[index].participants = participants
        }
        let folderID = workspace.folders[index].id
        let filesDirectory = URL(fileURLWithPath: workspace.folders[index].directory).appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        for old in workspace.folders[index].files where old.name.hasPrefix(prefix) && old.path.hasPrefix(chatPaths.chats.path) {
            try? FileManager.default.removeItem(atPath: old.path)
        }
        workspace.folders[index].files.removeAll { $0.name.hasPrefix(prefix) }
        for document in documents {
            let id = UUID()
            let url = filesDirectory.appendingPathComponent("\(id.uuidString.prefix(8))-\(document.name.replacingOccurrences(of: "/", with: "-"))")
            try document.text.write(to: url, atomically: true, encoding: .utf8)
            workspace.folders[index].files.append(ContextFile(id: id, name: document.name, path: url.path,
                                                              bytes: document.text.utf8.count, isText: true))
        }
        writeFolderReadme(workspace.folders[index])
        if !workspace.threads.contains(where: { $0.folderID == folderID }) { try newChat(folderID: folderID) }
        let projectAIs = workspace.folders[index].participants
        for t in workspace.threads.indices where workspace.threads[t].folderID == folderID && workspace.threads[t].messageCount == 0 {
            workspace.threads[t].participants = projectAIs
        }
        publishWorkspace()
        return folderID
    }
}

/// The context files made from an export: an overview, the project's knowledge files, and the chats.
enum ChatExportDocuments {
    /// Every file from one export project starts with this, so importing it again replaces just those.
    static func prefix(app: ChatExport.App, label: String) -> String { "\(app.displayName) · \(label) · " }

    static let maxAsksPerChat = 8
    static let askLimit = 600
    static let answerLimit = 2_500

    static func documents(app: ChatExport.App, label: String, exportPath: String, project: ChatExportReader.ProjectData?,
                          chats: [ChatExportReader.Conversation], addingToExisting: Bool) -> [(name: String, text: String)] {
        let prefix = prefix(app: app, label: label)
        let day = { (date: Date?) in date.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "undated" }
        var overview = "# \(label)\n\nFrom a \(app.displayName) data export (\((exportPath as NSString).lastPathComponent)), imported \(day(Date())).\n"
        if let summary = project?.project.summary { overview += "\n\(summary)\n" }
        if let instructions = project?.instructions {
            overview += addingToExisting
                ? "\n## The project's instructions in the \(app.displayName)\n\n\(instructions)\n"
                : "\n## Instructions\n\nThe project's instructions in the \(app.displayName) are this project's instructions now.\n"
        }
        if let project, !project.documents.isEmpty {
            overview += "\n## Knowledge files\n\n" + project.documents.map { "- \($0.name)" }.joined(separator: "\n") + "\n"
        }
        if !chats.isEmpty {
            overview += "\n## Chats (\(chats.count), newest first, in “\(prefix)Chats.md”)\n\n"
                + chats.map { "- \($0.chat.title) · \(day($0.chat.updatedAt)) · \($0.chat.messageCount) messages" }.joined(separator: "\n") + "\n"
        }
        var documents: [(name: String, text: String)] = [(prefix + "Overview.md", overview)]
        for document in project?.documents ?? [] { documents.append((prefix + document.name, document.text)) }
        if !chats.isEmpty { documents.append((prefix + "Chats.md", chatsText(app: app, label: label, chats: chats, day: day))) }
        return documents
    }

    /// Each chat, newest first: what you asked (the first and last few asks when there were many) and the last answer.
    static func chatsText(app: ChatExport.App, label: String, chats: [ChatExportReader.Conversation], day: (Date?) -> String) -> String {
        var text = "# Chats from the \(app.displayName) · \(label)\n\nWhat you asked in each chat and \(app.assistantName)'s last answer, newest first. This is history: build on it, and say when something in it looks out of date.\n"
        for conversation in chats.sorted(by: { ($0.chat.updatedAt ?? .distantPast) > ($1.chat.updatedAt ?? .distantPast) }) {
            text += "\n## \(conversation.chat.title) · \(day(conversation.chat.updatedAt)) (\(conversation.chat.messageCount) messages)\n\n"
            let asks = conversation.messages.filter(\.fromUser)
            let shown: [ChatExportReader.Message?] = asks.count <= maxAsksPerChat ? asks
                : Array(asks.prefix(3)) + [nil] + Array(asks.suffix(maxAsksPerChat - 3))
            for ask in shown {
                guard let ask else {
                    text += "*… \(asks.count - maxAsksPerChat) more asks …*\n\n"
                    continue
                }
                text += "**You:** \(clip(ask.text, askLimit))\n\n"
            }
            if let answer = conversation.messages.last(where: { !$0.fromUser }) {
                text += "**\(app.assistantName):** \(clip(answer.text, answerLimit))\n"
            }
        }
        return text
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + " …"
    }
}

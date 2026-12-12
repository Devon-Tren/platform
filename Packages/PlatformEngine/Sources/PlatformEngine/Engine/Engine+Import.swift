import Foundation
import PlatformKit

/// Importing a folder Claude Code or Codex worked in: Platform's own project with that history as context.
extension Engine {
    static let importedPrefix = "Imported · "

    private var importExclusions: [String] { [supportDirectory.path] }

    func scanImports() async {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let excluded = importExclusions
        let found = await Task.detached { ProjectImporter.discover(home: home, excluding: excluded) }.value
        emit(.importableProjects(found))
    }

    /// Opens the folder's repository (or uses general chats when it has none), then creates or refreshes
    /// a project there with the imported context and the chosen AIs. With `additionalPaths`, other folders'
    /// history (another app's project for the same work) is merged into the same project. With `intoFolderID`,
    /// the history is added to that existing project instead, without switching repositories.
    func importProject(_ request: ImportRequest) async throws {
        guard !isBusy else { throw EngineError("Wait for the current work to finish before importing.") }
        var paths = request.allPaths.map(ProjectImporter.normalized)
        let target = request.intoFolderID.flatMap { workspace.folder($0) }
        if request.intoFolderID != nil {
            guard let target else { throw EngineError("That project is no longer here. Pick another one, or import as a new project.") }
            // Adding to a project keeps what it imported before.
            for path in (target.importedFrom?.allPaths ?? []).reversed() where !paths.contains(path) { paths.insert(path, at: 0) }
        }
        for path in paths {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw EngineError("\(path) is not a folder on this Mac.")
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let excluded = importExclusions
        let found = await Task.detached { ProjectImporter.discover(home: home, excluding: excluded, allowTemporary: true) }.value
        var sources: [ImportableProject] = []
        for path in paths {
            // A worktree folder's history is listed under its repository.
            let source = found.first { $0.path == path || ($0.checkouts ?? []).contains(path) } ?? ImportableProject(
                path: path, name: (path as NSString).lastPathComponent, isGitRepository: ProjectImporter.gitRoot(path) != nil,
                sources: [], instructionFiles: ["CLAUDE.md", "AGENTS.md"].filter { FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent($0)) },
                lastActive: Date())
            if !sources.contains(where: { $0.path == source.path }) { sources.append(source) }
        }
        guard let main = sources.first else { throw EngineError("Pick a folder to import.") }

        if target == nil {
            if let root = ProjectImporter.gitRoot(main.path) {
                let open = project.map { URL(fileURLWithPath: $0.repositoryRoot).resolvingSymlinksInPath().path }
                if open != URL(fileURLWithPath: root).resolvingSymlinksInPath().path { try await openRepository(path: main.path) }
            } else if project != nil {
                try await closeRepository()
            }
        }

        let chosen = sources
        let documents = await Task.detached { ProjectImporter.documents(for: chosen, request: request) }.value
        let folderID = try upsertImportedFolder(sources, request: request, documents: documents, into: target?.id)
        emit(.projectImported(folderID: folderID))
    }

    func resyncImport(_ folderID: UUID) async throws {
        guard let folder = workspace.folder(folderID), let origin = folder.importedFrom else {
            throw EngineError("That project was not imported from Claude Code or Codex.")
        }
        try await importProject(ImportRequest(path: origin.path, participants: folder.participants, includeMemory: origin.includeMemory,
                                              includeSessions: origin.includeSessions, sessionLimit: origin.sessionLimit,
                                              additionalPaths: origin.additionalPaths, intoFolderID: folderID))
    }

    func upsertImportedFolder(_ source: ImportableProject, request: ImportRequest, documents: [(name: String, text: String)]) throws -> UUID {
        try upsertImportedFolder([source], request: request, documents: documents, into: nil)
    }

    /// One project per imported folder (or merged set of folders): importing again refreshes its context files
    /// and AIs. Into an existing project, only its imported files change; its own instructions, files and AIs stay.
    func upsertImportedFolder(_ sources: [ImportableProject], request: ImportRequest, documents: [(name: String, text: String)],
                              into folderID: UUID?) throws -> UUID {
        guard let main = sources.first else { throw EngineError("Pick a folder to import.") }
        var seen = Set<AgentProvider>()
        var participants = request.participants.filter { AgentAdapters.chatAdapter(for: $0.provider, profiles: agentProfiles) != nil && seen.insert($0.provider).inserted }
        if participants.isEmpty { participants = [defaultParticipant] }
        let from = { (sources: [ImportableProject]) -> String in
            let names = Set(sources.flatMap(\.sources)).sorted().map(\.displayName)
            return names.isEmpty ? "another tool" : names.joined(separator: " and ")
        }

        let index: Int
        if let folderID, let existing = workspace.folders.firstIndex(where: { $0.id == folderID }) {
            index = existing
            if workspace.folders[index].participants.isEmpty { workspace.folders[index].participants = participants }
        } else {
            if let existing = workspace.folders.firstIndex(where: { $0.importedFrom?.allPaths.contains(main.path) == true }) {
                index = existing
            } else {
                try createFolder(name: main.name, fromThread: nil)
                index = workspace.folders.count - 1
                workspace.folders[index].instructions = "This project continues work started in \(from(sources)). What they remembered and the recent sessions are attached as context files: build on that history instead of starting over, and say when something in it looks out of date."
            }
            workspace.folders[index].participants = participants
        }
        let folderID = workspace.folders[index].id
        let filesDirectory = URL(fileURLWithPath: workspace.folders[index].directory).appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        for old in workspace.folders[index].files where old.name.hasPrefix(Self.importedPrefix) && old.path.hasPrefix(chatPaths.chats.path) {
            try? FileManager.default.removeItem(atPath: old.path)
        }
        workspace.folders[index].files.removeAll { $0.name.hasPrefix(Self.importedPrefix) }
        for document in documents {
            let id = UUID()
            let url = filesDirectory.appendingPathComponent("\(id.uuidString.prefix(8))-\(document.name.replacingOccurrences(of: "/", with: "-"))")
            try document.text.write(to: url, atomically: true, encoding: .utf8)
            workspace.folders[index].files.append(ContextFile(id: id, name: document.name, path: url.path,
                                                              bytes: document.text.utf8.count, isText: true))
        }
        let others = sources.dropFirst().map(\.path)
        workspace.folders[index].importedFrom = ImportOrigin(
            path: main.path, sources: Set(sources.flatMap(\.sources)).sorted(),
            sessionCount: sources.reduce(0) { $0 + $1.sessions.count }, memoryCount: sources.reduce(0) { $0 + $1.memoryFiles.count },
            includeMemory: request.includeMemory, includeSessions: request.includeSessions, sessionLimit: request.sessionLimit)
        workspace.folders[index].importedFrom?.additionalPaths = others.isEmpty ? nil : Array(others)
        writeFolderReadme(workspace.folders[index])
        let projectAIs = workspace.folders[index].participants
        // A chat to start in, with the project's AIs.
        if !workspace.threads.contains(where: { $0.folderID == folderID }) {
            try newChat(folderID: folderID)
        }
        for t in workspace.threads.indices where workspace.threads[t].folderID == folderID && workspace.threads[t].messageCount == 0 {
            workspace.threads[t].participants = projectAIs
        }
        publishWorkspace()
        return folderID
    }
}

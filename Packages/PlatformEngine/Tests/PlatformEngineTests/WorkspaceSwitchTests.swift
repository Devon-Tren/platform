import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

extension Engine {
    /// A chat that has been talked in, as if the AIs had answered, so the test needs no CLI.
    func addTalkedChat(title: String, folderID: UUID?) throws -> UUID {
        let thread = ChatThread(title: title, folderID: folderID, participants: [defaultParticipant], messageCount: 2)
        workspace.threads.insert(thread, at: 0)
        try AtomicJSON.write([ChatMessage(role: .user, text: "Q: \(title)"), ChatMessage(role: .assistant, text: "A: \(title)")],
                             to: chatPaths.chatMessages(thread.id))
        publishWorkspace()
        return thread.id
    }
}

/// Each repository and general chats keep their own chats and projects; switching between them must never make the
/// others' history disappear from view or from disk.
@Suite(.timeLimit(.minutes(2)))
struct WorkspaceSwitchTests {
    @Test func everyWorkspacesChatsAndProjectsStayListedAndOpenWithOneClick() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        var config = repo.config(verification: [])
        config.orchestrator = ModelSelection(provider: .claude)
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        await engine.openGeneral()
        try await engine.createFolder(name: "Orbit glasses", fromThread: nil)
        let orbitID = try #require(await engine.workspace.folders.first?.id)
        let generalChat = try await engine.addTalkedChat(title: "Lens supplier", folderID: orbitID)
        _ = try await engine.newChat(folderID: nil)   // an empty chat is not listed elsewhere

        try await engine.openRepository(path: repo.root)
        try await engine.createFolder(name: "CLI polish", fromThread: nil)
        let repoChat = try await engine.addTalkedChat(title: "Add --loud", folderID: nil)

        // While the repository is open, general chats' project and chat are still listed.
        var others = await engine.snapshot().otherWorkspaces ?? []
        let general = try #require(others.first { $0.repositoryPath == nil })
        #expect(general.name == "General")
        #expect(general.folders.map(\.name) == ["Orbit glasses"])
        #expect(general.threads.map(\.id) == [generalChat])

        // Back to general chats with one of its chats open; the repository's are listed now.
        try await engine.switchWorkspace(to: nil, threadID: generalChat)
        #expect(await engine.project == nil)
        #expect(await engine.workspace.activeThreadID == generalChat)
        #expect(await engine.chat.map(\.text) == ["Q: Lens supplier", "A: Lens supplier"])
        others = await engine.snapshot().otherWorkspaces ?? []
        // (Saved as git gives it: /private/var/… for the temporary /var/….)
        func canonical(_ path: String?) -> String? { path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }
        let inRepo = try #require(others.first { canonical($0.repositoryPath) == canonical(repo.root) })
        #expect(inRepo.folders.map(\.name) == ["CLI polish"] && inRepo.threads.map(\.id) == [repoChat])

        // And into the repository again, straight to its chat: its history is all there.
        try await engine.switchWorkspace(to: repo.root, threadID: repoChat)
        let opened = await engine.project?.repositoryRoot
        #expect(opened.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == URL(fileURLWithPath: repo.root).resolvingSymlinksInPath().path)
        #expect(await engine.workspace.activeThreadID == repoChat)
        #expect(await engine.chat.map(\.text) == ["Q: Add --loud", "A: Add --loud"])
        #expect(await engine.workspace.folders.map(\.name) == ["CLI polish"])
    }
}

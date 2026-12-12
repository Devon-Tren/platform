import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Fetch, pull and push against a local bare repository standing in for a remote.
@Suite(.timeLimit(.minutes(2)))
struct GitRemoteTests {
    @Test func overviewPushFetchAndPull() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let base = repo.support.deletingLastPathComponent()
        let bare = base.appendingPathComponent("remote.git").path
        try await repo.git.check(["init", "--bare", "-q", "-b", "main", bare], in: base.path)
        try await repo.git.check(["remote", "add", "origin", bare], in: repo.root)

        var overview = try await repo.git.overview(repo.root)
        #expect(overview.branch == "main")
        #expect(overview.upstream == nil)
        #expect(overview.remotes.map(\.name) == ["origin"])
        #expect(overview.commits.map(\.subject) == ["initial"])

        // First push sets the upstream.
        let first = try await repo.git.perform(.push, in: repo.root)
        #expect(first.contains("set it as the upstream"))
        overview = try await repo.git.overview(repo.root)
        #expect(overview.upstream == "origin/main")
        #expect(overview.ahead == 0 && overview.behind == 0)

        // A local commit is ahead and marked unpushed; an untracked file shows as a change.
        try repo.write("a.txt", "a\n")
        try await repo.git.check(["add", "a.txt"], in: repo.root)
        try await repo.git.check(["commit", "-q", "-m", "add a"], in: repo.root)
        try repo.write("notes.md", "draft\n")
        overview = try await repo.git.overview(repo.root)
        #expect(overview.ahead == 1)
        #expect(overview.commits.first?.subject == "add a")
        #expect(overview.commits.first?.unpushed == true)
        #expect(overview.commits.last?.unpushed == false)
        #expect(overview.changes.contains(GitOverview.Change(code: "?", path: "notes.md", staged: false)))
        _ = try await repo.git.perform(.push, in: repo.root)
        #expect(try await repo.git.overview(repo.root).ahead == 0)

        // Someone else pushes; fetch sees it, pull fast-forwards to it.
        let other = base.appendingPathComponent("other").path
        try await repo.git.check(["clone", "-q", bare, other], in: base.path)
        try await repo.git.check(["config", "user.name", "Other"], in: other)
        try await repo.git.check(["config", "user.email", "other@example.invalid"], in: other)
        try repo.write("b.txt", "b\n", in: other)
        try await repo.git.check(["add", "b.txt"], in: other)
        try await repo.git.check(["commit", "-q", "-m", "add b"], in: other)
        try await repo.git.check(["push", "-q"], in: other)

        _ = try await repo.git.perform(.fetch, in: repo.root)
        overview = try await repo.git.overview(repo.root)
        #expect(overview.behind == 1)
        #expect(overview.lastFetch != nil)
        _ = try await repo.git.perform(.pull, in: repo.root)
        #expect(try await repo.git.overview(repo.root).behind == 0)
        #expect(FileManager.default.fileExists(atPath: repo.root + "/b.txt"))
    }

    @Test func pushWithoutRemoteExplainsWhatToDo() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        await #expect(throws: GitError.self) { try await repo.git.perform(.push, in: repo.root) }
    }

    @Test func redactsCredentialsInURLs() {
        #expect(GitManager.redact("https://me:token@github.com/a/b.git") == "https://github.com/a/b.git")
        #expect(GitManager.redact("fatal: unable to access 'https://x@host/r/'") == "fatal: unable to access 'https://host/r/'")
        #expect(GitManager.redact("git@github.com:a/b.git") == "git@github.com:a/b.git")
    }
}

/// Chats, projects and context files through the engine, without running any agent.
@Suite(.timeLimit(.minutes(2)))
struct ChatWorkspaceTests {
    /// Opens the repository with a saved config, so no shell or agent CLI is probed beyond `--version`.
    private func openEngine(_ repo: TempRepo, oldConversation: [ChatMessage] = []) async throws -> Engine {
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        if (try? AtomicJSON.read(ProjectConfig.self, from: paths.config)) == nil {
            try AtomicJSON.write(repo.config(verification: [CommandSpec(id: "true", executable: "/usr/bin/true")]), to: paths.config)
        }
        if !oldConversation.isEmpty { try AtomicJSON.write(oldConversation, to: paths.conversation) }
        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        return engine
    }

    @Test func chatsProjectsAndContextFiles() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let old = [ChatMessage(role: .user, text: "How is the parser structured?"),
                   ChatMessage(role: .assistant, text: "It has three stages.", provider: .codex)]
        let engine = try await openEngine(repo, oldConversation: old)

        // The single conversation of older versions becomes the first chat.
        var workspace = await engine.workspace
        #expect(workspace.threads.count == 1)
        let migrated = try #require(workspace.activeThread)
        #expect(migrated.title == "How is the parser structured?")
        #expect(await engine.chat.count == 2)

        // A new chat starts empty; asking again reuses the empty one.
        try await engine.newChat(folderID: nil)
        try await engine.newChat(folderID: nil)
        workspace = await engine.workspace
        #expect(workspace.threads.count == 2)
        #expect(await engine.chat.isEmpty)
        let fresh = try #require(workspace.activeThreadID)

        // Messages for a chat in the background do not show up in the open one.
        await engine.appendChat(ChatMessage(role: .system, text: "background"), threadID: migrated.id)
        #expect(await engine.chat.isEmpty)
        #expect(await engine.workspace.thread(migrated.id)?.messageCount == 3)
        #expect(await engine.readMessages(migrated.id).last?.text == "background")

        // A project made from a chat takes the chat and its AIs.
        try await engine.setParticipants(migrated.id, [ModelSelection(provider: .claude, model: "opus"), ModelSelection(provider: .codex)])
        try await engine.createFolder(name: "Parser", fromThread: migrated.id)
        workspace = await engine.workspace
        let folder = try #require(workspace.folders.first)
        #expect(folder.name == "Parser")
        #expect(workspace.thread(migrated.id)?.folderID == folder.id)
        #expect(folder.participants.map(\.provider) == [.claude, .codex])
        #expect(FileManager.default.fileExists(atPath: folder.directory + "/instructions.md"))

        // Text files go into the prompt; binary files are only named.
        let notes = repo.support.deletingLastPathComponent().appendingPathComponent("grammar.txt")
        try Data("expr := term ('+' term)*\n".utf8).write(to: notes)
        let blob = repo.support.deletingLastPathComponent().appendingPathComponent("logo.bin")
        try Data([0x89, 0x50, 0x00, 0x01]).write(to: blob)
        try await engine.addContextFiles([notes.path, blob.path], to: .folder(folder.id))
        var updated = try #require(await engine.workspace.folders.first)
        updated.instructions = "Answer in one paragraph."
        try await engine.updateFolder(updated)
        let files = try #require(await engine.workspace.folders.first?.files)
        #expect(files.map(\.isText) == [true, false])
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) && $0.path.hasPrefix(folder.directory) })
        let thread = try #require(await engine.workspace.thread(migrated.id))
        let context = try #require(await engine.chatContext(for: thread))
        #expect(context.contains("PROJECT: Parser"))
        #expect(context.contains("Answer in one paragraph."))
        #expect(context.contains("expr := term"))
        #expect(context.contains("logo.bin (binary file, not included)"))
        let prompt = try Prompts.chat(message: "next?", ledger: Ledger(projectID: "t", repositoryPath: repo.root, targetBranch: "main"),
                                      conversation: [], speaker: "Codex", others: ["Claude Code"], context: context)
        #expect(prompt.contains("This is a group chat. You are Codex."))
        #expect(prompt.contains("expr := term"))

        // Removing a file deletes Platform's copy; deleting the project keeps its chats.
        try await engine.removeContextFile(files[1].id, from: .folder(folder.id))
        #expect(!FileManager.default.fileExists(atPath: files[1].path))
        try await engine.deleteFolder(folder.id)
        #expect(await engine.workspace.thread(migrated.id)?.folderID == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.directory))

        // Everything survives a relaunch.
        try await engine.renameChat(migrated.id, title: "Parser notes")
        let relaunched = try await openEngine(repo)
        let restored = await relaunched.workspace
        #expect(restored.threads.count == 2)
        #expect(restored.activeThreadID == fresh)
        #expect(restored.thread(migrated.id)?.title == "Parser notes")
        #expect(restored.thread(migrated.id)?.participants.first?.model == "opus")

        // Deleting the open chat opens the next one.
        try await relaunched.deleteChat(fresh)
        #expect(await relaunched.workspace.activeThreadID == migrated.id)
        #expect(await relaunched.chat.count == 3)
    }

    @Test func codexModelCatalogReadsTheLocalCache() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("platform-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let codex = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        try Data(#"{"models":[{"slug":"b-model","display_name":"B","visibility":"list","priority":2},{"slug":"hidden","visibility":"hide","priority":0},{"slug":"a-model","display_name":"A","visibility":"list","priority":1}]}"#.utf8)
            .write(to: codex.appendingPathComponent("models_cache.json"))
        try Data("# comment\nmodel = \"a-model\"\n[profiles.x]\nmodel = \"other\"\n".utf8).write(to: codex.appendingPathComponent("config.toml"))
        let catalog = CodexAdapter().modelCatalog(home: home.path)
        #expect(catalog.options.map(\.id) == ["a-model", "b-model"])
        #expect(catalog.defaultModel == "a-model")
        #expect(ClaudeAdapter().modelCatalog(home: home.path).options.map(\.id) == ["fable", "opus", "sonnet", "haiku"])
    }
}

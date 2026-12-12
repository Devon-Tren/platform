import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

@Suite(.timeLimit(.minutes(2)))
struct ImportTests {
    /// A fake home with one folder both tools worked in.
    private func makeHome() throws -> (base: URL, home: String, project: String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
        let home = base.appendingPathComponent("home").path
        let project = base.appendingPathComponent("work/app").path
        let fm = FileManager.default
        try fm.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
        try "# App\nA demo.".write(toFile: project + "/README.md", atomically: true, encoding: .utf8)
        try "Use tabs.".write(toFile: project + "/CLAUDE.md", atomically: true, encoding: .utf8)
        try fm.createDirectory(atPath: project + "/Sources", withIntermediateDirectories: true)

        let claudeDir = home + "/.claude/projects/" + ProjectImporter.encodeClaude(project)
        try fm.createDirectory(atPath: claudeDir + "/memory", withIntermediateDirectories: true)
        try "- [Style](style.md) — tabs".write(toFile: claudeDir + "/memory/MEMORY.md", atomically: true, encoding: .utf8)
        try "Always use tabs.".write(toFile: claudeDir + "/memory/style.md", atomically: true, encoding: .utf8)
        let claudeLines: [[String: Any]] = [
            ["type": "user", "cwd": project, "message": ["role": "user", "content": "<command-name>/init</command-name>"]],
            ["type": "user", "cwd": project, "message": ["role": "user", "content": "Add a login screen"]],
            ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "content": "ok"]]]],
            ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "Login screen added."]]]],
            ["type": "custom-title", "customTitle": "Login work"],
        ]
        try lines(claudeLines).write(toFile: claudeDir + "/s1.jsonl", atomically: true, encoding: .utf8)
        try JSONSerialization.data(withJSONObject: ["projects": [project: [:], "/nonexistent/folder": [:]]])
            .write(to: URL(fileURLWithPath: home + "/.claude.json"))

        let codexDir = home + "/.codex/sessions/2026/11/30"
        try fm.createDirectory(atPath: codexDir, withIntermediateDirectories: true)
        let codexLines: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": "c1", "cwd": project]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<environment_context>x</environment_context>"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": "Design the data model"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "Proposed three tables."]]]],
        ]
        try lines(codexLines).write(toFile: codexDir + "/rollout-2026-11-30T10-00-00-c1.jsonl", atomically: true, encoding: .utf8)
        try #"{"id":"c1","thread_name":"Data model","updated_at":"2026-11-30T10:00:00Z"}"#
            .write(toFile: home + "/.codex/session_index.jsonl", atomically: true, encoding: .utf8)
        return (base, home, project)
    }

    private func lines(_ objects: [[String: Any]]) throws -> String {
        try objects.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
    }

    @Test func discoversFoldersFromBothToolsAndBuildsContext() throws {
        let fake = try makeHome()
        defer { try? FileManager.default.removeItem(at: fake.base) }
        let found = ProjectImporter.discover(home: fake.home, allowTemporary: true)
        #expect(found.count == 1)   // the missing folder is skipped
        let project = try #require(found.first)
        #expect(project.path == fake.project && project.name == "app" && project.isGitRepository)
        #expect(project.sources == [.claude, .codex])
        #expect(Set(project.sessions.map(\.title)) == ["Login work", "Data model"])
        #expect(project.memoryFiles.first?.hasSuffix("MEMORY.md") == true && project.memoryFiles.count == 2)
        #expect(project.instructionFiles == ["CLAUDE.md"])

        let documents = ProjectImporter.documents(for: project, request: ImportRequest(path: project.path, participants: []))
        let byName = Dictionary(uniqueKeysWithValues: documents.map { ($0.name, $0.text) })
        #expect(byName["Imported · Overview.md"]?.contains("Sources/") == true)
        #expect(byName["Imported · Claude Code memory.md"]?.contains("Always use tabs.") == true)
        let claude = try #require(byName["Imported · Claude Code sessions.md"])
        #expect(claude.contains("Add a login screen") && claude.contains("Login screen added.") && !claude.contains("/init") && !claude.contains("tool_result"))
        let codex = try #require(byName["Imported · Codex sessions.md"])
        #expect(codex.contains("Design the data model") && codex.contains("Proposed three tables.") && !codex.contains("environment_context"))
        // A repository's CLAUDE.md reaches agents directly, so it is not copied.
        #expect(byName["Imported · CLAUDE.md"] == nil)

        let lean = ProjectImporter.documents(for: project, request: ImportRequest(path: project.path, participants: [], includeMemory: false, includeSessions: false))
        #expect(lean.map(\.name) == ["Imported · Overview.md"])
    }

    @Test func importingAPlainFolderMakesAGeneralProjectAndReimportRefreshesIt() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("import-plain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = base.appendingPathComponent("notes").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try "Agents: be brief.".write(toFile: folder + "/AGENTS.md", atomically: true, encoding: .utf8)
        let engine = Engine(supportDirectory: base.appendingPathComponent("support"))
        await engine.openGeneral()
        let pair = [ModelSelection(provider: .claude, model: "opus", effort: "high"), ModelSelection(provider: .codex)]
        try await engine.importProject(ImportRequest(path: folder, participants: pair))
        var workspace = await engine.workspace
        let imported = try #require(workspace.folders.first)
        #expect(imported.name == "notes" && imported.importedFrom?.path == folder)
        #expect(imported.participants == pair)
        #expect(imported.files.map(\.name).sorted() == ["Imported · AGENTS.md", "Imported · Overview.md"])
        #expect(workspace.threads.contains { $0.folderID == imported.id && $0.participants == pair })

        try await engine.resyncImport(imported.id)
        workspace = await engine.workspace
        #expect(workspace.folders.count == 1)
        #expect(workspace.folders[0].files.count == 2)
        #expect(workspace.threads.filter { $0.folderID == imported.id }.count == 1)
    }

    // MARK: - Merging projects from both apps

    private func session(_ home: String, codex cwd: String, id: String, prompt: String, reply: String, day: String = "30") throws {
        let dir = home + "/.codex/sessions/2026/11/\(day)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": id, "cwd": cwd]],
            ["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": prompt]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": reply]]]],
        ]
        try lines(rows).write(toFile: dir + "/rollout-2026-11-\(day)T10-00-00-\(id).jsonl", atomically: true, encoding: .utf8)
    }

    private func session(_ home: String, claude cwd: String, name: String, prompt: String) throws {
        let dir = home + "/.claude/projects/" + ProjectImporter.encodeClaude(cwd)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let rows: [[String: Any]] = [
            ["type": "user", "cwd": cwd, "message": ["role": "user", "content": prompt]],
            ["type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": "Done: \(prompt)"]]]],
        ]
        try lines(rows).write(toFile: dir + "/\(name).jsonl", atomically: true, encoding: .utf8)
    }

    @Test func theCodexAppsProjectsAreNamedAndWorktreeSessionsCountUnderTheirRepository() throws {
        let fake = try makeHome()
        defer { try? FileManager.default.removeItem(at: fake.base) }
        let fm = FileManager.default
        // A linked worktree on disk: its .git file points into the main checkout.
        let linked = fake.base.appendingPathComponent("work/app-feature").path
        try fm.createDirectory(atPath: linked, withIntermediateDirectories: true)
        try "gitdir: \(fake.project)/.git/worktrees/app-feature\n".write(toFile: linked + "/.git", atomically: true, encoding: .utf8)
        try session(fake.home, codex: linked, id: "w1", prompt: "Fix the build on the branch", reply: "Fixed.")
        // Worktrees that are gone: the Codex app's (by repository name) and Claude Code's (inside the repository).
        try session(fake.home, codex: fake.home + "/.codex/worktrees/9f3a/app", id: "w2", prompt: "Try the cache idea", reply: "Tried.")
        try session(fake.home, claude: fake.project + "/.claude/worktrees/brave-fox", name: "w3", prompt: "Sketch the settings page")
        // The Codex app's named projects, one with a folder no session ran in yet.
        let voice = fake.base.appendingPathComponent("work/voice").path
        try fm.createDirectory(atPath: voice, withIntermediateDirectories: true)
        let state: [String: Any] = ["local-projects": [
            "p1": ["id": "p1", "name": "App work", "rootPaths": [fake.project]],
            "p2": ["id": "p2", "name": "Voice chat", "rootPaths": [voice]],
        ]]
        try JSONSerialization.data(withJSONObject: state).write(to: URL(fileURLWithPath: fake.home + "/.codex/.codex-global-state.json"))

        let found = ProjectImporter.discover(home: fake.home, allowTemporary: true)
        #expect(Set(found.map(\.name)) == ["app", "voice"])   // no separate entries for the worktrees
        let app = try #require(found.first { $0.path == fake.project })
        #expect(app.appProjects == [ImportableProject.AppProject(source: .codex, name: "App work")])
        #expect(Set(app.sessions.map(\.id)) == ["s1", "c1", "w1", "w2", "w3"])
        #expect(Set(app.checkouts ?? []) == [linked, fake.home + "/.codex/worktrees/9f3a/app", fake.project + "/.claude/worktrees/brave-fox"])
        let named = try #require(found.first { $0.path == voice })
        #expect(named.sources == [.codex] && named.sessions.isEmpty && named.appProjects?.first?.name == "Voice chat")

        let overview = ProjectImporter.overview(app)
        #expect(overview.contains("Codex project: App work") && overview.contains(linked))
    }

    @Test func twoAppsProjectsInDifferentFoldersBecomeOneSetOfContext() throws {
        let fake = try makeHome()
        defer { try? FileManager.default.removeItem(at: fake.base) }
        let other = fake.base.appendingPathComponent("elsewhere/app-codex").path
        try FileManager.default.createDirectory(atPath: other + "/.git", withIntermediateDirectories: true)
        try "Codex rules.".write(toFile: other + "/AGENTS.md", atomically: true, encoding: .utf8)
        try session(fake.home, codex: other, id: "o1", prompt: "Port the parser", reply: "Parser ported.", day: "29")
        let found = ProjectImporter.discover(home: fake.home, allowTemporary: true)
        let app = try #require(found.first { $0.path == fake.project })
        let codexSide = try #require(found.first { $0.path == other })
        #expect(app.kinship(with: codexSide) == 2)   // "app" sits inside "app-codex"

        let documents = ProjectImporter.documents(for: [app, codexSide], request: ImportRequest(path: app.path, participants: [], additionalPaths: [other]))
        let byName = Dictionary(uniqueKeysWithValues: documents.map { ($0.name, $0.text) })
        let overview = try #require(byName["Imported · Overview.md"])
        #expect(overview.contains("merging 2 folders") && overview.contains(fake.project) && overview.contains(other))
        #expect(overview.contains("the repository Platform works in"))
        let codex = try #require(byName["Imported · Codex sessions.md"])
        #expect(codex.contains("Design the data model") && codex.contains("· in app"))
        #expect(codex.contains("Port the parser") && codex.contains("· in app-codex"))
        // The other folder is another repository: its AGENTS.md doesn't reach the AIs by itself, so it is copied.
        #expect(byName["Imported · app-codex · AGENTS.md"] == "Codex rules.")
        #expect(byName["Imported · CLAUDE.md"] == nil && byName["Imported · app · CLAUDE.md"] == nil)
    }

    @Test func mergingFoldersMakesOneProjectAndReSyncKeepsThemAll() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("import-merge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let claudeSide = base.appendingPathComponent("voice").path, codexSide = base.appendingPathComponent("realtime-voice-chat").path
        for (folder, file) in [(claudeSide, "CLAUDE.md"), (codexSide, "AGENTS.md")] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try "Rules for \(file).".write(toFile: folder + "/" + file, atomically: true, encoding: .utf8)
        }
        let engine = Engine(supportDirectory: base.appendingPathComponent("support"))
        await engine.openGeneral()
        try await engine.importProject(ImportRequest(path: claudeSide, participants: [ModelSelection(provider: .claude)], additionalPaths: [codexSide]))
        var workspace = await engine.workspace
        #expect(workspace.folders.count == 1)
        let merged = try #require(workspace.folders.first)
        #expect(merged.name == "voice" && merged.importedFrom?.allPaths == [claudeSide, codexSide])
        #expect(Set(merged.files.map(\.name)) == ["Imported · Overview.md", "Imported · voice · CLAUDE.md", "Imported · realtime-voice-chat · AGENTS.md"])

        try await engine.resyncImport(merged.id)
        workspace = await engine.workspace
        #expect(workspace.folders.count == 1)
        #expect(workspace.folders[0].importedFrom?.allPaths == [claudeSide, codexSide])
        #expect(workspace.folders[0].files.count == 3)
        // Importing the main folder on its own again updates the same project, now with just that folder.
        try await engine.importProject(ImportRequest(path: claudeSide, participants: [ModelSelection(provider: .claude)]))
        workspace = await engine.workspace
        #expect(workspace.folders.count == 1 && workspace.folders[0].importedFrom?.allPaths == [claudeSide])
    }

    @Test func historyAddedToAnExistingProjectKeepsItsOwnSetup() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("import-into-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fromClaude = base.appendingPathComponent("app").path, fromCodex = base.appendingPathComponent("app-codex").path
        for folder in [fromClaude, fromCodex] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try "Notes for \((folder as NSString).lastPathComponent).".write(toFile: folder + "/AGENTS.md", atomically: true, encoding: .utf8)
        }
        let mine = base.appendingPathComponent("spec.md").path
        try "My spec.".write(toFile: mine, atomically: true, encoding: .utf8)
        let engine = Engine(supportDirectory: base.appendingPathComponent("support"))
        await engine.openGeneral()
        try await engine.createFolder(name: "My app", fromThread: nil)
        var folder = try #require(await engine.workspace.folders.first)
        folder.instructions = "My rules."
        folder.participants = [ModelSelection(provider: .codex, effort: "high")]
        try await engine.updateFolder(folder)
        try await engine.addContextFiles([mine], to: .folder(folder.id))

        try await engine.importProject(ImportRequest(path: fromClaude, participants: [ModelSelection(provider: .claude)], intoFolderID: folder.id))
        var after = try #require(await engine.workspace.folders.first)
        #expect(await engine.workspace.folders.count == 1)
        #expect(after.instructions == "My rules." && after.participants == [ModelSelection(provider: .codex, effort: "high")])
        #expect(after.files.contains { $0.name == "spec.md" })
        #expect(after.importedFrom?.allPaths == [fromClaude])
        #expect(after.files.contains { $0.name == "Imported · AGENTS.md" })

        // Adding the other app's project merges with what it already imported.
        try await engine.importProject(ImportRequest(path: fromCodex, participants: [], intoFolderID: folder.id))
        after = try #require(await engine.workspace.folders.first)
        #expect(after.importedFrom?.allPaths == [fromClaude, fromCodex])
        #expect(Set(after.files.map(\.name)) == ["spec.md", "Imported · Overview.md", "Imported · app · AGENTS.md", "Imported · app-codex · AGENTS.md"])
        #expect(after.instructions == "My rules.")

        await #expect(throws: (any Error).self) {
            try await engine.importProject(ImportRequest(path: fromCodex, participants: [], intoFolderID: UUID()))
        }
    }

    @Test func oldImportRequestsAndOriginsStillDecode() throws {
        let request = #"{"path":"/a","participants":[],"includeMemory":true,"includeSessions":true,"sessionLimit":6}"#
        let decoded = try JSONDecoder().decode(ImportRequest.self, from: Data(request.utf8))
        #expect(decoded.allPaths == ["/a"] && decoded.intoFolderID == nil)
        let origin = ImportOrigin(path: "/a", sources: [.claude], sessionCount: 1, memoryCount: 0, includeMemory: true, includeSessions: true, sessionLimit: 6)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(origin)) as! [String: Any]
        json.removeValue(forKey: "additionalPaths")
        let old = try JSONDecoder().decode(ImportOrigin.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.allPaths == ["/a"])
    }
}

/// Reads this Mac's real histories. Runs only with PLATFORM_LIVE_IMPORT=1.
@Suite struct LiveImportScan {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_LIVE_IMPORT"] == "1"))
    func listRealProjects() {
        let clock = ContinuousClock()
        var found: [ImportableProject] = []
        let elapsed = clock.measure { found = ProjectImporter.discover(home: NSHomeDirectory()) }
        print("SCAN \(found.count) projects in \(elapsed)")
        for p in found {
            print("SCAN \(p.name) git=\(p.isGitRepository) \(p.sources.map(\.rawValue)) sessions=\(p.sessions.count) memory=\(p.memoryFiles.count)"
                  + " apps=\((p.appProjects ?? []).map(\.name)) checkouts=\(p.checkouts?.count ?? 0)")
        }
        if let first = found.first(where: { !$0.sessions.isEmpty }) {
            var docs: [(name: String, text: String)] = []
            let t = clock.measure { docs = ProjectImporter.documents(for: first, request: ImportRequest(path: first.path, participants: [])) }
            print("DOCS \(first.name) in \(t): " + docs.map { "\($0.name)=\($0.text.count)" }.joined(separator: ", "))
        }
    }
}

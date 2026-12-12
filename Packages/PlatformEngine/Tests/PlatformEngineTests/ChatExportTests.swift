import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Projects that only lived in the Claude app or ChatGPT/Codex, brought in from the data export the app sends.
@Suite(.timeLimit(.minutes(2)))
struct ChatExportTests {
    private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

    /// A folder with these files, zipped as the app would send it (`zip` keeps the folder inside the archive).
    private func zip(_ files: [String: Data], in base: URL, named name: String) throws -> String {
        let folder = base.appendingPathComponent(name.replacingOccurrences(of: ".zip", with: ""))
        for (path, data) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let archive = base.appendingPathComponent(name).path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-qr", archive, folder.lastPathComponent]
        process.currentDirectoryURL = base
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return archive
    }

    /// The Claude app's export: projects.json (with instructions and a knowledge file) and conversations.json, which
    /// doesn't say which project a chat was in. One chat keeps its words in `text`, another in content blocks.
    private func claudeExport(in base: URL) throws -> String {
        let projects: [[String: Any]] = [[
            "uuid": "p-orbit", "name": "Orbit glasses", "description": "Smart glasses with a heads-up display.",
            "prompt_template": "Keep the bill of materials under $120.", "created_at": "2026-11-01T10:00:00.000000+00:00",
            "updated_at": "2026-12-01T09:00:00.123456Z",
            "docs": [["uuid": "d1", "filename": "spec.md", "content": "# Orbit spec\nOLED microdisplay, 8h battery."],
                     ["uuid": "d2", "filename": "empty.md", "content": "  "]],
        ], [
            "uuid": "p-other", "name": "Final exam", "created_at": "2026-10-01T10:00:00Z", "docs": [],
        ]]
        let conversations: [[String: Any]] = [
            ["uuid": "c-lens", "name": "Orbit lens supplier", "created_at": "2026-11-20T10:00:00Z", "updated_at": "2026-11-20T11:00:00Z",
             "account": ["uuid": "acct"],
             "chat_messages": [
                ["uuid": "m1", "sender": "human", "text": "Which lens supplier fits the Orbit budget?", "created_at": "2026-11-20T10:00:00Z", "content": []],
                ["uuid": "m2", "sender": "assistant", "text": "Go with the polycarbonate lenses from the second quote.", "created_at": "2026-11-20T10:01:00Z"],
             ]],
            ["uuid": "c-battery", "name": "", "created_at": "2026-11-25T10:00:00Z", "updated_at": "2026-11-25T12:00:00Z",
             "chat_messages": [
                ["uuid": "m3", "sender": "human", "text": "", "content": [["type": "text", "text": "How long will the orbit battery last?"]],
                 "attachments": [["file_name": "battery.csv", "extracted_content": "mAh,500"]], "files": []],
                ["uuid": "m4", "sender": "assistant", "content": [["type": "thinking", "thinking": "hmm"], ["type": "text", "text": "About 8 hours."],
                                                                  ["type": "tool_use", "name": "x", "input": [:]]]],
             ]],
            ["uuid": "c-grocery", "name": "Grocery list", "updated_at": "2026-11-28T10:00:00Z",
             "chat_messages": [["sender": "human", "text": "Eggs, milk"], ["sender": "assistant", "text": "Added."]]],
            ["uuid": "c-empty", "name": "Nothing said", "chat_messages": []],
            ["not": "a chat"],
        ]
        return try zip(["conversations.json": json(conversations), "projects.json": json(projects), "users.json": json([["uuid": "u"]])],
                       in: base, named: "data-2026-12-03-claude.zip")
    }

    @Test func aClaudeAppProjectAndItsLikelyChatsBecomeAPlatformProject() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("export-claude-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let archive = try claudeExport(in: base)

        let loaded = try ChatExportReader.load(archive)
        let export = loaded.export
        #expect(export.app == .claude)
        #expect(export.projects.map(\.name) == ["Orbit glasses", "Final exam"])
        let orbit = try #require(export.projects.first)
        #expect(orbit.hasInstructions && orbit.documents == ["spec.md"] && orbit.summary == "Smart glasses with a heads-up display.")
        // Newest first; the chat with no words and the unreadable entry are skipped; an untitled chat is named by its first ask.
        #expect(export.chats.map(\.id) == ["c-grocery", "c-battery", "c-lens"])
        let battery = try #require(loaded.conversations.first { $0.chat.id == "c-battery" })
        #expect(battery.chat.title == "How long will the orbit battery last?")
        #expect(battery.messages.map(\.text) == ["How long will the orbit battery last?\n[Attached: battery.csv]", "About 8 hours."])
        #expect(battery.messages.map(\.fromUser) == [true, false])
        // The export doesn't link chats to projects; the ones that mention the project are suggested.
        #expect(export.chats.allSatisfy { $0.projectID == nil })
        #expect(Set(export.likelyChats(for: orbit).map(\.id)) == ["c-lens", "c-battery"])
        #expect(!FileManager.default.fileExists(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("platform-export-").path))

        let engine = Engine(supportDirectory: base.appendingPathComponent("support"))
        await engine.openGeneral()
        let request = ChatExportImportRequest(path: archive, projectID: "p-orbit", chatIDs: ["c-lens", "c-battery"], name: "Orbit glasses",
                                              participants: [ModelSelection(provider: .claude), ModelSelection(provider: .codex)])
        try await engine.importChatExport(request)
        let folder = try #require(await engine.workspace.folders.first)
        #expect(folder.name == "Orbit glasses")
        #expect(folder.instructions.hasPrefix("Keep the bill of materials under $120.\n\nThis project continues work started in the Claude app."))
        #expect(folder.participants.map(\.provider) == [.claude, .codex])
        #expect(folder.files.map(\.name) == ["Claude app · Orbit glasses · Overview.md", "Claude app · Orbit glasses · spec.md",
                                             "Claude app · Orbit glasses · Chats.md"])
        let text = { (name: String) throws -> String in
            try String(contentsOfFile: try #require(folder.files.first { $0.name.hasSuffix(name) }).path, encoding: .utf8)
        }
        #expect(try text("spec.md") == "# Orbit spec\nOLED microdisplay, 8h battery.")
        let chats = try text("Chats.md")
        #expect(chats.contains("**You:** Which lens supplier fits the Orbit budget?"))
        #expect(chats.contains("**Claude:** Go with the polycarbonate lenses"))
        #expect(chats.range(of: "How long will the orbit")!.lowerBound < chats.range(of: "Orbit lens supplier")!.lowerBound)  // newest first
        #expect(!chats.contains("Eggs"))
        let overview = try text("Overview.md")
        #expect(overview.contains("Smart glasses") && overview.contains("- spec.md") && overview.contains("Orbit lens supplier"))
        #expect(!overview.contains("$120"))   // the instructions are the project's own now, not repeated as a file
        #expect(await engine.workspace.threads.contains { $0.folderID == folder.id })

        // Importing it again updates the same project: its files are replaced, nothing doubles, your own files stay.
        let mine = base.appendingPathComponent("notes.md")
        try "Mine.".write(to: mine, atomically: true, encoding: .utf8)
        try await engine.addContextFiles([mine.path], to: .folder(folder.id))
        try await engine.importChatExport(ChatExportImportRequest(path: archive, projectID: "p-orbit", chatIDs: ["c-lens"], name: "Orbit glasses",
                                                                  participants: [ModelSelection(provider: .claude)]))
        let again = try #require(await engine.workspace.folders.first)
        #expect(await engine.workspace.folders.count == 1)
        #expect(again.files.filter { $0.name.hasPrefix("Claude app · Orbit glasses · ") }.count == 3)
        #expect(again.files.contains { $0.name == "notes.md" })
        #expect(try !String(contentsOfFile: try #require(again.files.first { $0.name.hasSuffix("Chats.md") }).path, encoding: .utf8).contains("battery"))
    }

    /// ChatGPT's export (which Codex shares): chats split across numbered files, each a tree of messages. Only the
    /// branch shown in the app counts, hidden messages and tool calls are skipped, and a project's chats carry its id.
    private func chatGPTExport(in base: URL) throws -> String {
        func node(_ id: String, parent: String?, children: [String], role: String?, parts: [Any]? = nil, type: String = "text",
                  time: Double = 1_764_000_000, hidden: Bool = false, recipient: String = "all") -> [String: Any] {
            var node: [String: Any] = ["id": id, "children": children]
            node["parent"] = parent ?? NSNull()
            if let role {
                var metadata: [String: Any] = [:]
                if hidden { metadata["is_visually_hidden_from_conversation"] = true }
                node["message"] = ["id": id, "author": ["role": role], "create_time": time, "recipient": recipient, "metadata": metadata,
                                   "content": ["content_type": type, "parts": parts ?? []]]
            } else {
                node["message"] = NSNull()
            }
            return node
        }
        let project: [String: Any] = [
            "title": "Orbit hinge design", "create_time": 1_764_000_000.0, "update_time": 1_764_500_000.0, "conversation_id": "g1",
            "id": "g1", "gizmo_id": "g-p-abc123", "gizmo_type": "snorlax", "current_node": "a2",
            "mapping": [
                "root": node("root", parent: nil, children: ["sys"], role: nil),
                "sys": node("sys", parent: "root", children: ["u1"], role: "system", parts: [""], hidden: true),
                "u1": node("u1", parent: "sys", children: ["a1"], role: "user", parts: ["Design a hinge for the glasses."]),
                "a1": node("a1", parent: "u1", children: ["u2old", "u2"], role: "assistant", parts: ["A spring hinge."]),
                "u2old": node("u2old", parent: "a1", children: [], role: "user", parts: ["Never mind."]),
                "u2": node("u2", parent: "a1", children: ["tool"], role: "user",
                           parts: [["content_type": "image_asset_pointer", "asset_pointer": "file-1"], "Make it fold flat."], type: "multimodal_text"),
                "tool": node("tool", parent: "u2", children: ["a2"], role: "assistant", parts: ["print(1)"], type: "code", recipient: "python"),
                "a2": node("a2", parent: "tool", children: [], role: "assistant", parts: ["Use a 180° barrel hinge."]),
            ],
        ]
        let loose: [String: Any] = [
            "title": "Weekend plans", "create_time": 1_763_000_000.0, "update_time": 1_763_000_100.0, "id": "g2",
            "mapping": ["r": node("r", parent: nil, children: ["x"], role: nil),
                        "x": node("x", parent: "r", children: ["y"], role: "user", parts: ["Hike or museum?"]),
                        "y": node("y", parent: "x", children: [], role: "assistant", parts: ["Hike."])],
        ]
        return try zip(["conversations-000.json": json([project]), "conversations-001.json": json([loose]),
                        "export_manifest.json": json(["export_files": []]), "user-1/abc/mnt/data/notes.txt": Data("x".utf8)],
                       in: base, named: "chatgpt-export.zip")
    }

    @Test func aChatGPTProjectsChatsFollowTheBranchShownAndCanJoinAnExistingProject() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("export-chatgpt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let archive = try chatGPTExport(in: base)

        let loaded = try ChatExportReader.load(archive)
        #expect(loaded.export.app == .chatgpt)
        #expect(loaded.export.chats.map(\.id) == ["g1", "g2"])
        let hinge = try #require(loaded.conversations.first)
        #expect(hinge.messages.map(\.text) == ["Design a hinge for the glasses.", "A spring hinge.", "Make it fold flat.", "Use a 180° barrel hinge."])
        #expect(hinge.chat.projectID == "g-p-abc123")
        // ChatGPT doesn't name its projects in the export: the project is listed by its chats, without a name.
        let project = try #require(loaded.export.projects.first)
        #expect(loaded.export.projects.count == 1 && project.id == "g-p-abc123" && project.name.isEmpty)
        #expect(loaded.export.likelyChats(for: project).map(\.id) == ["g1"])

        let engine = Engine(supportDirectory: base.appendingPathComponent("support"))
        await engine.openGeneral()
        try await engine.createFolder(name: "Orbit glasses", fromThread: nil)
        var folder = try #require(await engine.workspace.folders.first)
        folder.instructions = "My rules."
        folder.participants = [ModelSelection(provider: .codex, effort: "high")]
        try await engine.updateFolder(folder)
        try await engine.importChatExport(ChatExportImportRequest(path: archive, projectID: project.id, chatIDs: ["g1"], name: "Hinge work",
                                                                  participants: [ModelSelection(provider: .claude)], intoFolderID: folder.id))
        let after = try #require(await engine.workspace.folders.first)
        #expect(await engine.workspace.folders.count == 1)
        #expect(after.instructions == "My rules." && after.participants == [ModelSelection(provider: .codex, effort: "high")])
        #expect(after.files.map(\.name) == ["ChatGPT · Hinge work · Overview.md", "ChatGPT · Hinge work · Chats.md"])
        let chats = try String(contentsOfFile: after.files[1].path, encoding: .utf8)
        #expect(chats.contains("**You:** Make it fold flat.") && chats.contains("**ChatGPT:** Use a 180° barrel hinge."))
        #expect(!chats.contains("Never mind") && !chats.contains("print(1)"))

        await #expect(throws: (any Error).self) {
            try await engine.importChatExport(ChatExportImportRequest(path: archive, projectID: nil, chatIDs: [], name: "x", participants: []))
        }
    }

    @Test func somethingThatIsNotAnExportSaysWhatToChoose() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("export-not-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let other = try zip(["photos/a.jpg": Data("jpg".utf8)], in: base, named: "photos.zip")
        #expect(throws: EngineError.self) { try ChatExportReader.load(other) }
        let text = base.appendingPathComponent("notes.txt")
        try "hi".write(to: text, atomically: true, encoding: .utf8)
        #expect(throws: EngineError.self) { try ChatExportReader.load(text.path) }
        #expect(throws: EngineError.self) { try ChatExportReader.load(base.appendingPathComponent("gone.zip").path) }
        // The unzipped folder works as well as the .zip.
        let folder = base.appendingPathComponent("unzipped")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try json([["uuid": "c", "name": "Hello", "chat_messages": [["sender": "human", "text": "Hi"]]]])
            .write(to: folder.appendingPathComponent("inner/conversations.json"))
        #expect(try ChatExportReader.load(folder.path).export.chats.map(\.title) == ["Hello"])
    }
}

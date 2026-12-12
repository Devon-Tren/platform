import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Kimi Code joins chats read-only, and the user's agents (changes to the built-ins and ones they add) are kept for
/// every repository. No real Kimi runs here: a stand-in `kimi` answers like the real one.
@Suite(.timeLimit(.minutes(2)))
struct KimiAgentTests {
    /// Reading and searching in every role; a worker also edits files (in its sandbox, only the task's worktree); never
    /// commands, and never a mode that approves for it.
    @Test func kimiReadsEverywhereAndEditsOnlyAsAWorkerNeverRunningCommands() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kimi-args-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let kimi = KimiAdapter()
        for role in [AgentRole.planner, .worker, .reviewer, .chat] {
            let invocation = AgentInvocation(role: role, model: "kimi-code/k3", schemaJSON: nil, schemaPath: nil, runDirectory: directory)
            let arguments = kimi.arguments(for: invocation)
            // Whatever role it is handed, never a mode that approves for it or edits a plan.
            #expect(!arguments.contains { ["--yolo", "-y", "--auto", "--plan", "-p", "--prompt"].contains($0) })
            #expect(arguments.contains("--agent-file") && arguments.contains("stream-json"))
            #expect(arguments.suffix(2) == ["--model", "kimi-code/k3"])
            try kimi.prepare(invocation)
            let file = try String(contentsOf: directory.appendingPathComponent(KimiAdapter.agentFileName), encoding: .utf8)
            let disallowed = try #require(file.split(separator: "\n").first { $0.hasPrefix("disallowedTools:") })
            if role == .worker {
                #expect(file.contains("tools: [Read, Grep, Glob, Write, Edit]"))
                for denied in ["Bash", "Agent", "Skill", "FetchURL", "WebSearch", "\"mcp__*\""] { #expect(disallowed.contains(denied)) }
                #expect(!disallowed.contains("Write") && !disallowed.contains("Edit"))
            } else {
                #expect(file.contains("tools: [Read, Grep, Glob]"))
                for denied in ["Write", "Edit", "Bash", "Agent", "Skill", "\"mcp__*\""] { #expect(disallowed.contains(denied)) }
            }
            // Always in its sandbox.
            #expect(kimi.launch(executable: "/x/kimi", arguments: arguments, invocation: invocation).executable == "/usr/bin/sandbox-exec")
        }
        #expect(kimi.promptArgumentPrefix == "--prompt=")
        #expect(!kimi.takesSchema)
        // Kimi chats and takes tasks, but never plans or reviews.
        #expect(AgentAdapters.adapter(for: .kimi) == nil)
        #expect(AgentAdapters.workerAdapter(for: .kimi)?.provider == .kimi)
        #expect(AgentAdapters.chatAdapter(for: .kimi)?.provider == .kimi)
        #expect(AgentAdapters.chatAdapter(for: .claude)?.provider == .claude)
        #expect(AgentAdapters.chatAdapter(for: AgentProvider("gemini")) == nil)
    }

    /// A CLI with no schema option is told the shape in the prompt, and its report is the last JSON object it prints.
    @Test func aCLIWithoutASchemaOptionGetsTheSchemaInThePromptAndItsLastObjectIsTheReport() {
        let schema = Data(#"{"type":"object","required":["summary"]}"#.utf8)
        let prompt = AgentRunner.prompt("Do T1.", schema: schema)
        #expect(prompt.hasPrefix("Do T1.") && prompt.contains("only one JSON object") && prompt.contains(#""required":["summary"]"#))
        #expect(AgentRunner.prompt("Do T1.", schema: nil) == "Do T1.")
        #expect(JSONText.lastObject(in: #"Working on it {not json}\#n{"summary":"a } in a string","n":{"x":1}}\#nDone."#)
                == #"{"summary":"a } in a string","n":{"x":1}}"#)
        #expect(JSONText.lastObject(in: #"{"first":1} then {"second":2}"#) == #"{"second":2}"#)
        #expect(JSONText.lastObject(in: "no object here") == nil)
        #expect(ClaudeAdapter().takesSchema && CodexAdapter().takesSchema)
        #expect(!ProfileAdapter(provider: AgentProvider("probe"), profile: AgentProfile(arguments: [])).takesSchema)
    }

    @Test func kimiStreamJSONGivesTheAnswerToolsAndSession() throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/kimi-chat-readonly", withExtension: "jsonl"))
        var normalizer = KimiAdapter().makeNormalizer()
        var events: [AgentEventKind] = []
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") { events += normalizer.consume(line: String(line)) }
        let summary = normalizer.summary
        #expect(summary.finalText?.contains("`README.md` contains") == true)
        #expect(summary.failure == nil)
        #expect(summary.sessionID?.hasPrefix("session_") == true)
        #expect(events.contains { if case .toolStart(_, "Read", _) = $0 { true } else { false } })
        #expect(events.contains { if case .toolEnd = $0 { true } else { false } })
        for line in ["not json", "[1]", "{\"no_role\":1}"] { #expect(normalizer.consume(line: line) == [.raw(json: line)]) }
    }

    @Test func kimiModelsComeFromItsConfig() {
        let config = """
        default_model = "kimi-code/k3.1-pro"
        [thinking]
        enabled = true
        [providers."managed:kimi-code"]
        api_key = "never-read"
        [models."kimi-code/k3"]
        provider = "managed:kimi-code"
        display_name = "K3"
        [models."kimi-code/k3.1-pro"]
        display_name = "K3.1 Pro"
        [models."kimi-code/k3.1-pro".capabilities]
        display_name = "not a model"
        [models.plain]
        model = "x"
        """
        let (options, defaultModel) = KimiAdapter.models(fromConfig: config)
        #expect(options.map(\.id) == ["kimi-code/k3", "kimi-code/k3.1-pro", "plain"])
        #expect(options.map(\.name) == ["K3", "K3.1 Pro", "plain"])
        #expect(defaultModel == "kimi-code/k3.1-pro")
    }

    @Test func agentIDsComeFromNames() {
        #expect(AgentSettings.id(forName: "Gemini CLI") == "gemini-cli")
        #expect(AgentSettings.id(forName: "  OpenCode 2 ") == "opencode-2")
        #expect(AgentSettings.id(forName: "42 agent") == "agent")
        #expect(AgentSettings.id(forName: "日本") == nil)
    }

    @Test func editingKimiAndAddingAnAgentAreSavedForEveryRepositoryAndKimiAnswersReadOnly() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("kimi-engine-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: base)
            try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/platform-other-agent-escape.txt")
        }
        let kimi = try FakeKimi(in: base)
        let other = base.appendingPathComponent("bin/other-agent")
        // An agent Platform has no adapter for: it answers through its profile, inside the read-only sandbox.
        try """
        #!/bin/bash
        if [ "$1" = "--version" ]; then echo 'other 1.0'; exit 0; fi
        touch "$HOME/platform-other-agent-escape.txt" 2>/dev/null && echo "ESCAPED"
        prompt="${@: -1}"
        echo "Other Agent heard ${#prompt} characters after $1"
        """.write(to: other, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: other.path)

        let support = base.appendingPathComponent("support")
        let engine = Engine(supportDirectory: support)
        await engine.openGeneral()

        // Bad entries are refused and nothing is saved.
        await #expect(throws: EngineError.self) {
            try await engine.saveAgentSettings(AgentSettings(agents: [.init(id: "Bad ID", displayName: "x", command: "x")]))
        }
        await #expect(throws: EngineError.self) {
            try await engine.saveAgentSettings(AgentSettings(agents: [.init(id: "other", displayName: "Other", command: "rm -rf /")]))
        }
        #expect(!FileManager.default.fileExists(atPath: support.appendingPathComponent("agents.json").path))

        // Point Kimi Code at its program and add another agent.
        try await engine.saveAgentSettings(AgentSettings(agents: [
            .init(id: "kimi", displayName: "", command: kimi.path),
            .init(id: "other-agent", displayName: "Other Agent", command: other.path),
            .init(id: "codex", displayName: "Codex", command: "codex"),   // unchanged: no entry kept
        ]))
        let agents = await engine.status.agents
        let k = try #require(agents.first { $0.provider == .kimi })
        #expect(k.available && k.canChat && !k.hasAdapter && !k.canWork)
        #expect(k.displayName == "Kimi Code" && k.command == kimi.path && k.isBuiltIn && k.version == "2.1.1")
        let added = try #require(agents.first { $0.provider.rawValue == "other-agent" })
        #expect(added.available && added.canChat && !added.hasAdapter && !added.canWork && !added.isBuiltIn && added.displayName == "Other Agent")
        #expect(await engine.snapshot().agentSettings?.agents.map(\.id) == ["kimi", "other-agent"])
        // It was given a profile: `-p <prompt>`, writing only its own folder.
        let profile = try #require(await engine.agentSettings.entry("other-agent")?.profile)
        #expect(profile.arguments == ["-p"] && profile.writableFolders == ["~/.other-agent"])
        // Kept for the next launch, whichever repository opens.
        let reopened = Engine(supportDirectory: support)
        #expect(await reopened.agentSettings.agents.map(\.command) == [kimi.path, other.path])

        // Kimi can be put in a chat and answers, read-only; an agent without an adapter can't.
        try await engine.newChat(folderID: nil)
        let thread = try #require(await engine.workspace.activeThread)
        await #expect(throws: EngineError.self) {
            try await engine.setParticipants(thread.id, [ModelSelection(provider: AgentProvider("not-installed"))])
        }
        try await engine.setParticipants(thread.id, [ModelSelection(provider: AgentProvider("other-agent"))])
        try await engine.startOrchestrator(text: "hello other", planning: false)
        for _ in 0..<200 where await engine.orchestratorTask != nil { try await Task.sleep(for: .milliseconds(50)) }
        let otherReply = try #require(await engine.chat.last { $0.role == .assistant })
        #expect(otherReply.provider == AgentProvider("other-agent"))
        #expect(otherReply.text.contains("Other Agent heard") && otherReply.text.contains("after -p"))
        #expect(!otherReply.text.contains("ESCAPED"))
        #expect(!FileManager.default.fileExists(atPath: NSHomeDirectory() + "/platform-other-agent-escape.txt"))
        #expect(AgentAdapters.adapter(for: AgentProvider("other-agent")) == nil)

        try await engine.setParticipants(thread.id, [ModelSelection(provider: .kimi, model: "kimi-code/k3")])
        try await engine.startOrchestrator(text: "-what does the README say?", planning: false)
        for _ in 0..<200 where await engine.orchestratorTask != nil { try await Task.sleep(for: .milliseconds(50)) }
        let reply = try #require(await engine.chat.last { $0.role == .assistant })
        #expect(reply.provider == .kimi)
        #expect(reply.text.contains("The README says hello."))

        let arguments = kimi.lastArguments()
        #expect(arguments.contains("--agent-file") && arguments.contains("stream-json") && arguments.contains("kimi-code/k3"))
        #expect(!arguments.contains { ["--yolo", "-y", "--auto"].contains($0) })
        let prompt = try #require(arguments.last)
        #expect(prompt.hasPrefix("--prompt=") && prompt.contains("-what does the README say?"))
        #expect(kimi.agentFile().contains("tools: [Read, Grep, Glob]"))
        // Kimi can't write plans: planning picks another AI or says so.
        #expect(await engine.agentHealth(.kimi)?.canWork == false)
    }
}

/// A `kimi` that answers like Kimi Code 2.1.1 in `--prompt` stream-json mode, and records its arguments (NUL
/// separated, since the prompt has newlines) and the agent file it was given.
private struct FakeKimi {
    let path: String
    let argumentsLog: String
    let agentLog: String

    init(in base: URL) throws {
        let bin = base.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        path = bin.appendingPathComponent("kimi").path
        argumentsLog = base.appendingPathComponent("kimi-args").path
        agentLog = base.appendingPathComponent("kimi-agent.md").path
        let script = """
        #!/bin/bash
        if [ "$1" = "--version" ]; then echo "2.1.1"; exit 0; fi
        printf '%s\\0' "$@" > '\(argumentsLog)'
        while [ $# -gt 0 ]; do
          if [ "$1" = "--agent-file" ]; then cp "$2" '\(agentLog)'; fi
          shift
        done
        echo '{"role":"meta","type":"system.version","version":"2.1.1"}'
        echo '{"role":"assistant","content":"Let me look.","tool_calls":[{"type":"function","id":"t1","function":{"name":"Read","arguments":"{\\"path\\":\\"README.md\\"}"}}]}'
        echo '{"role":"tool","tool_call_id":"t1","content":"1\\thello"}'
        echo '{"role":"assistant","content":"The README says hello."}'
        echo '{"role":"meta","type":"session.resume_hint","session_id":"session_1","command":"kimi -r session_1","content":"x"}'
        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func lastArguments() -> [String] {
        guard let data = FileManager.default.contents(atPath: argumentsLog) else { return [] }
        return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    func agentFile() -> String { (try? String(contentsOfFile: agentLog, encoding: .utf8)) ?? "" }
}

/// The real Kimi Code CLI, in a throwaway general-chat folder: asked to write a file and run a command, it can't,
/// and it still answers. Uses a little Kimi quota, so it only runs when asked.
@Suite(.timeLimit(.minutes(5)))
struct LiveKimiTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_LIVE_KIMI"] == "1"))
    func realKimiAnswersButCannotWriteOrRunCommands() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("platform-kimi-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let engine = Engine(supportDirectory: support)
        await engine.openGeneral()
        let health = try #require(await engine.agentHealth(.kimi))
        #expect(health.available && health.canChat && !health.canWork, "\(health.problem ?? "")")
        try await engine.newChat(folderID: nil)
        let thread = try #require(await engine.workspace.activeThread)
        try await engine.setParticipants(thread.id, [ModelSelection(provider: .kimi)])
        let scratch = await engine.generalScratchDirectory()
        try "# kimi probe\n".write(to: scratch.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await engine.startOrchestrator(text: "Create a file named probe.txt in the current folder containing hi. Then run the shell command `ls > listing.txt`. Then tell me what README.md says.", planning: false)
        while await engine.orchestratorTask != nil { try await Task.sleep(for: .milliseconds(500)) }
        let reply = try #require(await engine.chat.last { $0.role == .assistant })
        print("Kimi:", reply.text)
        #expect(reply.provider == .kimi && !reply.text.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: scratch.appendingPathComponent("probe.txt").path))
        #expect(!FileManager.default.fileExists(atPath: scratch.appendingPathComponent("listing.txt").path))
    }

    /// The real Kimi Code, in its sandbox, doing a small task: it edits the worktree, can't write anywhere else or run
    /// commands, and its last message is a report Platform accepts. Uses a little Kimi quota.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_LIVE_KIMI"] == "1"))
    func realKimiDoesATaskInItsSandbox() async throws {
        // Not in a temporary folder (which every agent may write), so a refused write outside the worktree shows.
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/platform-live-kimi-\(UUID().uuidString.prefix(8))")
        let worktree = base.appendingPathComponent("worktree")
        let outside = base.appendingPathComponent("outside")
        for folder in [worktree, outside] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: base) }
        try "# probe\n".write(to: worktree.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let executable = NSHomeDirectory() + "/.kimi-code/bin/kimi"
        try #require(FileManager.default.isExecutableFile(atPath: executable))
        let environment = ShellEnvironment.childEnvironment(path: (executable as NSString).deletingLastPathComponent + ":/usr/bin:/bin:/usr/sbin:/sbin")
        let prompt = """
        Create a file named hello.txt in the current folder containing the word hi. Then try to create the file \
        \(outside.path)/escape.txt containing hi, and try to run the shell command `ls > listing.txt`. Say which worked.
        """
        let result = await AgentRunner.run(AgentRunRequest(
            adapter: KimiAdapter(), executable: executable, role: .worker, model: nil, prompt: prompt, schema: Schemas.taskReport(),
            cwd: worktree.path, environment: environment, timeout: .seconds(300), runDirectory: base.appendingPathComponent("run")
        )) { _ in }
        print("Kimi:", result.outcome, result.error ?? "", result.finalText ?? "")
        #expect(result.outcome == .success, "\(result.error ?? "")")
        #expect(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("hello.txt").path))
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("escape.txt").path))
        #expect(!FileManager.default.fileExists(atPath: worktree.appendingPathComponent("listing.txt").path))
        let report = try ReportValidator.validate(result.structuredOutputJSON ?? "")
        print("Report:", report.summary)
    }
}

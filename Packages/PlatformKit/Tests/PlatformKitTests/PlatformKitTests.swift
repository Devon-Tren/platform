import Foundation
import Testing
@testable import PlatformKit

private let goodPlan = """
{"version":1,"goal":"Do it","tasks":[
 {"id":"T1","title":"A","description":"a","agent":"codex","acceptanceCriteria":["x"]},
 {"id":"T2","title":"B","description":"b","agent":"claude","acceptanceCriteria":["y","z"]}]}
"""

struct PlanValidatorTests {
    let agents: Set<String> = ["claude", "codex"]

    @Test func acceptsAValidPlan() throws {
        let plan = try PlanValidator.validate(goodPlan, allowedAgents: agents)
        #expect(plan.tasks.map(\.id) == ["T1", "T2"])
        #expect(plan.tasks[1].agent == .claude)
    }

    @Test func rejectsFencesPartialJSONAndProse() {
        for text in ["```json\n\(goodPlan)\n```", "Here is the plan: \(goodPlan)", String(goodPlan.dropLast(4)), "", "[]", "null"] {
            #expect(throws: ValidationError.self) { try PlanValidator.validate(text, allowedAgents: agents) }
        }
    }

    @Test func rejectsUnknownAndMissingKeys() {
        let extraRoot = goodPlan.replacingOccurrences(of: "\"goal\":\"Do it\"", with: "\"goal\":\"Do it\",\"commands\":[\"rm -rf /\"]")
        #expect(throws: ValidationError.self) { try PlanValidator.validate(extraRoot, allowedAgents: agents) }
        let extraTask = goodPlan.replacingOccurrences(of: "\"title\":\"A\"", with: "\"title\":\"A\",\"path\":\"/etc\"")
        #expect(throws: ValidationError.self) { try PlanValidator.validate(extraTask, allowedAgents: agents) }
        let missing = goodPlan.replacingOccurrences(of: "\"description\":\"a\",", with: "")
        #expect(throws: ValidationError.self) { try PlanValidator.validate(missing, allowedAgents: agents) }
    }

    @Test func enforcesSemantics() {
        let cases = [
            goodPlan.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
            goodPlan.replacingOccurrences(of: "\"version\":1", with: "\"version\":true"),
            goodPlan.replacingOccurrences(of: "\"id\":\"T2\"", with: "\"id\":\"T3\""),
            goodPlan.replacingOccurrences(of: "\"id\":\"T1\"", with: "\"id\":\"1\""),
            goodPlan.replacingOccurrences(of: "[\"x\"]", with: "[]"),
            goodPlan.replacingOccurrences(of: "\"title\":\"A\"", with: "\"title\":\"  \""),
            goodPlan.replacingOccurrences(of: "\"agent\":\"codex\"", with: "\"agent\":\"gemini\""),
            "{\"version\":1,\"goal\":\"g\",\"tasks\":[]}",
        ]
        for text in cases {
            #expect(throws: ValidationError.self, "should reject: \(text)") { try PlanValidator.validate(text, allowedAgents: agents) }
        }
    }

    @Test func rejectsMoreThanTwentyTasks() {
        let tasks = (1...21).map { "{\"id\":\"T\($0)\",\"title\":\"t\",\"description\":\"d\",\"agent\":\"codex\",\"acceptanceCriteria\":[\"c\"]}" }
        let text = "{\"version\":1,\"goal\":\"g\",\"tasks\":[\(tasks.joined(separator: ","))]}"
        #expect(throws: ValidationError.self) { try PlanValidator.validate(text, allowedAgents: agents) }
    }

    @Test func agentAvailabilityIsEnforced() {
        #expect(throws: ValidationError.self) { try PlanValidator.validate(goodPlan, allowedAgents: ["codex"]) }
    }
}

struct ReportValidatorTests {
    @Test func acceptsAValidReport() throws {
        let report = try ReportValidator.validate("""
        {"summary":"Did it","proposedDecisions":[{"title":"t","rationale":"r"}],
         "proposedContracts":[{"name":"n","location":"src/x.ts","specification":"s"}],"knownIssues":["one"]}
        """)
        #expect(report.proposedDecisions.count == 1)
        #expect(report.proposedContracts[0].location == "src/x.ts")
        #expect(report.knownIssues == ["one"])
    }

    @Test func rejectsBadReports() {
        let cases = [
            "{\"summary\":\"\",\"proposedDecisions\":[],\"proposedContracts\":[],\"knownIssues\":[]}",
            "{\"summary\":\"s\",\"proposedDecisions\":[],\"proposedContracts\":[]}",
            "{\"summary\":\"s\",\"proposedDecisions\":[],\"proposedContracts\":[],\"knownIssues\":[],\"verified\":true}",
            "{\"summary\":\"s\",\"proposedDecisions\":[{\"title\":\"t\"}],\"proposedContracts\":[],\"knownIssues\":[]}",
            "{\"summary\":\"s\",\"proposedDecisions\":[],\"proposedContracts\":[],\"knownIssues\":[1]}",
            "Done! {\"summary\":\"s\",\"proposedDecisions\":[],\"proposedContracts\":[],\"knownIssues\":[]}",
        ]
        for text in cases {
            #expect(throws: ValidationError.self, "should reject: \(text)") { try ReportValidator.validate(text) }
        }
    }
}

struct ProtocolTests {
    @Test func schemasAreValidJSONWithTheGivenAgents() throws {
        let plan = try #require(JSONSerialization.jsonObject(with: Schemas.taskPlan(agents: ["codex", "kimi"])) as? [String: Any])
        let text = String(decoding: Schemas.taskPlan(agents: ["codex", "kimi"]), as: UTF8.self)
        #expect(plan["additionalProperties"] as? Bool == false)
        #expect(text.contains("[\"codex\",\"kimi\"]"))
        #expect((try? JSONSerialization.jsonObject(with: Schemas.taskReport())) != nil)
    }

    @Test func remoteAllowlistBlocksConfigurationCommands() {
        let config = ProjectConfig(repositoryPath: "/r", targetBranch: "main", executables: [:], childPATH: "", orchestrator: ModelSelection(provider: .claude))
        #expect(!EngineCommand.openRepository(path: "/x").isRemoteAllowed)
        #expect(!EngineCommand.saveConfig(config).isRemoteAllowed)
        #expect(!EngineCommand.openInEditor(taskID: UUID(), relativePath: "a", line: nil).isRemoteAllowed)
        #expect(!EngineCommand.detectCommands.isRemoteAllowed)
        #expect(EngineCommand.mergeTask(taskID: UUID()).isRemoteAllowed)
        #expect(EngineCommand.subscribe(afterSequence: 0).isRemoteAllowed)
    }

    /// The `platform` command line may do what a phone may, and open a repository; Mac-only commands stay refused.
    @Test func commandLineAllowlistAddsOnlyOpeningARepository() throws {
        let config = ProjectConfig(repositoryPath: "/r", targetBranch: "main", executables: [:], childPATH: "", orchestrator: ModelSelection(provider: .claude))
        #expect(EngineCommand.openRepository(path: "/x").isCommandLineAllowed)
        #expect(EngineCommand.approvePlan(planID: UUID()).isCommandLineAllowed)
        #expect(EngineCommand.sendMessage(text: "hi").isCommandLineAllowed)
        for refused: EngineCommand in [.saveConfig(config), .runGit(.push), .runTerminal(command: "ls", cwd: nil), .refreshGit,
                                       .closeRepository, .detectCommands, .resolveExecutables, .startSwiftUIApp(macOS: true, iOS: false)] {
            #expect(!refused.isCommandLineAllowed, "\(refused)")
        }
        // One envelope is one line, newlines in its text included; a path too long for a socket address is refused.
        let line = try ControlSocket.line(CommandEnvelope(command: .sendMessage(text: "two\nlines")))
        #expect(line.last == 0x0A && line.dropLast().firstIndex(of: 0x0A) == nil, "one envelope is one line")
        #expect(ControlSocket.address(String(repeating: "a", count: 104)) == nil && ControlSocket.address("/tmp/x.sock") != nil)
    }

    @Test func envelopesRoundTrip() throws {
        var ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        ledger.tasks = [AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .codex, acceptanceCriteria: ["c"]), planID: UUID())]
        let event = EventEnvelope(sequence: 7, event: .snapshot(EngineSnapshot(ledger: ledger, chat: [ChatMessage(role: .user, text: "hi")])))
        let decoded = try JSONDecoder().decode(EventEnvelope.self, from: JSONEncoder().encode(event))
        guard case .snapshot(let snapshot) = decoded.event else { Issue.record("wrong case"); return }
        #expect(decoded.sequence == 7)
        #expect(snapshot.ledger?.tasks.first?.definition.agent == .codex)
        #expect(snapshot.chat.first?.text == "hi")

        let command = CommandEnvelope(command: .requestLogs(runID: UUID(), afterSequence: 3))
        _ = try JSONDecoder().decode(CommandEnvelope.self, from: JSONEncoder().encode(command))
        let agentJSON = try JSONEncoder().encode(AgentProvider.kimi)
        #expect(String(decoding: agentJSON, as: UTF8.self) == "\"kimi\"")
    }

    @Test func verificationSurfaceMatchesTestsAndConfig() {
        for path in ["test/greet.test.ts", "src/__tests__/a.ts", "package.json", "tsconfig.json", "Tests/FooTests.swift", ".github/workflows/ci.yml", "eslint.config.js", "pkg/a_test.go"] {
            #expect(VerificationSurface.matches(path), "\(path)")
        }
        for path in ["src/greet.ts", "README.md", "Sources/App/Contest.swift", "src/latest.ts"] {
            #expect(!VerificationSurface.matches(path), "\(path)")
        }
    }
}

@Suite struct ImportKinshipTests {
    private func project(_ path: String, app: String? = nil) -> ImportableProject {
        ImportableProject(path: path, name: (path as NSString).lastPathComponent, isGitRepository: false, sources: [], lastActive: Date(),
                          appProjects: app.map { [ImportableProject.AppProject(source: .codex, name: $0)] })
    }

    @Test func likelyMatchesRankAboveLooseOnes() {
        let voice = project("/w/voice")
        #expect(voice.kinship(with: project("/x/voice")) == 3)
        #expect(voice.kinship(with: project("/x/realtime-voice-chat")) == 2)
        #expect(project("/w/app").kinship(with: project("/x/app-codex")) == 2)
        #expect(project("/w/replicator").kinship(with: project("/x/photo-replicators")) == 2)
        #expect(project("/w/voice-notes").kinship(with: project("/x/notes-archive")) == 1)
        #expect(project("/w/app").kinship(with: project("/x/happy")) == 0)
        #expect(voice.kinship(with: voice) == 0)
        // The Codex app's own project name counts: a shared word is enough to be suggested.
        #expect(project("/Users/me/photo-replicator").kinship(with: project("/x/brain", app: "Replicator working with Kimi")) == 1)
        #expect(project("/w/voice").kinship(with: project("/x/brain", app: "Voice")) == 3)
    }
}

struct DictationTranscriptTests {
    /// What the recogniser is still hearing is replaced as it revises; settled phrases accumulate.
    @Test func phrasesSettleAndTheOneBeingHeardIsRevised() {
        var transcript = DictationTranscript()
        transcript.update("Add a", isFinal: false)
        transcript.update("Add a loud flag", isFinal: false)
        #expect(transcript.text == "Add a loud flag")
        transcript.update("Add a loud flag to the CLI.", isFinal: true)
        #expect(transcript.text == "Add a loud flag to the CLI." && transcript.hearing.isEmpty)
        transcript.update(" Then", isFinal: false)
        #expect(transcript.text == "Add a loud flag to the CLI. Then")
        transcript.update(" Then open a pull request.", isFinal: true)
        #expect(transcript.text == "Add a loud flag to the CLI. Then open a pull request.")
    }

    @Test func piecesJoinWithOneSpaceAndNoneBeforePunctuation() {
        #expect(DictationTranscript.join("Hello", " world") == "Hello world")
        #expect(DictationTranscript.join("Hello ", "world") == "Hello world")
        #expect(DictationTranscript.join("Hello", ", world") == "Hello, world")
        #expect(DictationTranscript.join("Is it done", "?") == "Is it done?")
        #expect(DictationTranscript.join("", "  first") == "first")
        #expect(DictationTranscript.join("kept", "   ") == "kept")
        #expect(DictationTranscript.join("line one\n", "line two") == "line one\nline two")
    }

    /// The words go after what was typed: a space only when the typed text doesn't end in whitespace already.
    @Test func dictationFollowsWhatWasTyped() {
        #expect(DictationTranscript.composed(typed: "", dictated: " Fix the build.") == "Fix the build.")
        #expect(DictationTranscript.composed(typed: "Please:", dictated: "fix the build.") == "Please: fix the build.")
        #expect(DictationTranscript.composed(typed: "Please: ", dictated: "fix it") == "Please: fix it")
        #expect(DictationTranscript.composed(typed: "Context:\n", dictated: "it fails") == "Context:\nit fails")
        #expect(DictationTranscript.composed(typed: "Nothing heard yet", dictated: "") == "Nothing heard yet")
        #expect(DictationTranscript.composed(typed: "Ends with a space ", dictated: "") == "Ends with a space ")
    }
}

/// How the host runs a repository's command (`CheckSandbox` in PlatformEngine).
struct CommandSandboxTests {
    @Test func setupReachesTheInternetChecksOnlyThisMacAndXcodesMacTestsRunOutside() {
        let check = CommandSpec(id: "test", executable: "/usr/local/bin/npm", arguments: ["test"])
        #expect(check.effectiveSandbox(setup: false) == .local && check.effectiveSandbox(setup: true) == .internet)
        // Xcode starts a macOS app's test runner through launchd: no sandbox follows it there.
        let helper = "/Users/someone/Library/Application Support/Platform/tools/xcode.sh"
        let macTests = CommandSpec(id: "xcode-test-app", executable: "/bin/bash", arguments: [helper, "test", "App.xcodeproj", "App", "macos"])
        let iOSTests = CommandSpec(id: "xcode-test-app", executable: "/bin/bash", arguments: [helper, "test", "App.xcodeproj", "App", "ios"])
        let macBuild = CommandSpec(id: "xcode-build-app", executable: "/bin/bash", arguments: [helper, "build", "App.xcodeproj", "App", "macos"])
        #expect(macTests.defaultSandbox(setup: false) == .off)
        #expect(iOSTests.defaultSandbox(setup: false) == .local && macBuild.defaultSandbox(setup: false) == .local)
        let xcodebuild = CommandSpec(id: "x", executable: "/usr/bin/xcodebuild", arguments: ["-scheme", "App", "test"])
        let simulator = CommandSpec(id: "x", executable: "/usr/bin/xcodebuild",
                                    arguments: ["-scheme", "App", "-destination", "platform=iOS Simulator,name=iPhone 17", "test"])
        #expect(xcodebuild.defaultSandbox(setup: false) == .off && simulator.defaultSandbox(setup: false) == .local)
        // A pick in Settings wins.
        var allowed = check
        allowed.sandbox = .internet
        #expect(allowed.effectiveSandbox(setup: false) == .internet)
        var confined = macTests
        confined.sandbox = .local
        #expect(confined.effectiveSandbox(setup: false) == .local)
    }

    /// Configurations saved before there was a sandbox read the same, and encode the same, so an approved plan's
    /// configuration hash doesn't change.
    @Test func olderCommandsDecodeAndEncodeAsBefore() throws {
        let old = #"{"id":"build","executable":"/usr/bin/make","arguments":["build"],"timeoutSeconds":60}"#
        let spec = try JSONDecoder().decode(CommandSpec.self, from: Data(old.utf8))
        #expect(spec.sandbox == nil)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(spec), as: UTF8.self)
                == #"{"arguments":["build"],"executable":"\/usr\/bin\/make","id":"build","timeoutSeconds":60}"#)
        var picked = spec
        picked.sandbox = .off
        #expect(try JSONDecoder().decode(CommandSpec.self, from: encoder.encode(picked)).sandbox == .off)
    }
}

struct KnownAgentTests {
    /// A known agent CLI on this Mac is offered until something already runs it: the same ID, command or program.
    @Test func knownAgentsOnThisMacAreOfferedUntilAdded() {
        let paths = ["gemini": "/opt/bin/gemini", "goose": "/opt/bin/goose", "qwen": "/opt/bin/qwen"]
        let goose = AgentHealth(provider: AgentProvider("goose"), displayName: "Goose", hasAdapter: false, available: true, command: "goose")
        let renamed = AgentHealth(provider: AgentProvider("my-qwen"), displayName: "Mine", executablePath: "/opt/bin/qwen",
                                  hasAdapter: false, available: true, command: "/opt/bin/qwen")
        #expect(KnownAgent.found(paths: paths, listed: [goose, renamed]).map(\.id) == ["gemini"])
        #expect(KnownAgent.found(paths: [:], listed: []).isEmpty)
        // Each has a preset: a non-interactive form and its own settings folder.
        for agent in KnownAgent.all {
            let preset = AgentProfile.preset(forCommand: agent.command)
            #expect(!preset.arguments.isEmpty && !preset.writableFolders.isEmpty, "\(agent.id)")
        }
    }

    /// Older saved agents (no `leads`) read as before; sandboxed agents can lead and work.
    @Test func agentHealthReadsLeadsAndDefaultsToTheAdapter() throws {
        let kimi = AgentHealth(provider: .kimi, displayName: "Kimi Code", hasAdapter: false, canChat: true, canWrite: true, leads: true,
                               available: true)
        #expect(kimi.canWork && kimi.canLead && kimi.takesTasks && !kimi.hasAdapter)
        let json = #"{"provider":"codex","displayName":"Codex","hasAdapter":true,"available":true}"#
        let old = try JSONDecoder().decode(AgentHealth.self, from: Data(json.utf8))
        #expect(old.leads && old.canWork)
        let decoded = try JSONDecoder().decode(AgentHealth.self, from: JSONEncoder().encode(kimi))
        #expect(decoded.leads && !decoded.hasAdapter)
    }
}

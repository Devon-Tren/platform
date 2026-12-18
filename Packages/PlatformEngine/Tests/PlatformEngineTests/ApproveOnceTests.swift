import Foundation
import Testing
@testable import PlatformEngine
import PlatformKit

/// Approve once and let the plan run; prompts that stay cacheable and cheap.
@Suite struct ApproveOnceTests {
    private let codex = AgentHealth(provider: .codex, displayName: "Codex", executablePath: "/bin/codex", hasAdapter: true, available: true,
                                    models: [ModelOption(id: "gpt-6.2-sol", name: "GPT-6.2-Sol")], efforts: ["low", "medium", "high", "xhigh"])
    private let kimi = AgentHealth(provider: AgentProvider("kimi"), displayName: "Kimi", hasAdapter: false, available: false, problem: "No adapter.")

    private func plan() -> ProposedPlan {
        let tasks = ["T1", "T2"].map {
            TaskDefinition(id: $0, title: "Task \($0)", description: "Do \($0).", agent: .claude, acceptanceCriteria: ["\($0) works"])
        }
        return ProposedPlan(plan: TaskPlan(goal: "Two steps", tasks: tasks), orchestrator: ModelSelection(provider: .codex),
                            requestText: "Do two things")
    }

    @Test func thePlanCardCanReassignATaskAndPutItBack() async throws {
        let engine = Engine(supportDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("approve-once-\(UUID())"))
        await engine.setAgentsForTesting([codex, kimi])
        let proposed = plan()
        await engine.setProposedPlanForTesting(proposed)

        let pick = ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "xhigh")
        try await engine.setPlanWorker(proposed.id, taskID: "T2", worker: pick)
        #expect(await engine.proposedPlanForTesting?.assignments == ["T2": pick])

        await #expect(throws: (any Error).self) { try await engine.setPlanWorker(proposed.id, taskID: "T9", worker: pick) }
        await #expect(throws: (any Error).self) {
            try await engine.setPlanWorker(proposed.id, taskID: "T1", worker: ModelSelection(provider: AgentProvider("kimi")))
        }
        await #expect(throws: (any Error).self) { try await engine.setPlanWorker(UUID(), taskID: "T1", worker: pick) }

        try await engine.setPlanWorker(proposed.id, taskID: "T2", worker: nil)
        #expect(await engine.proposedPlanForTesting?.assignments == nil)
    }

    /// Claude Code updated itself while Platform ran: for a moment it couldn't start, and the health check said it
    /// needed a newer version. It says what happened, and the next pick checks it again instead of refusing it until
    /// a relaunch.
    @Test func anAIThatUpdatedItselfIsCheckedAgainBeforeItIsRefused() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let fake = repo.support.deletingLastPathComponent().appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        func install(_ interpreter: String) throws {
            try """
            #!\(interpreter)
            case "$1" in
              --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
              auth) echo '{"loggedIn": true}'; exit 0 ;;
            esac
            exit 0
            """.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        try install("/nonexistent/sh")   // mid-update: there, but it can't start
        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/usr/bin/true")])
        config.executables["claude"] = fake.path
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)
        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)

        let before = try #require(await engine.agentHealth(.claude))
        #expect(before.available == false)
        #expect(before.problem?.contains("Didn't answer `--version`") == true, "\(before.problem ?? "")")
        #expect(before.problem?.contains("or newer is required") != true)

        try install("/bin/sh")   // the update finished
        let proposed = plan()
        await engine.setProposedPlanForTesting(proposed)
        try await engine.setPlanWorker(proposed.id, taskID: "T1", worker: ModelSelection(provider: .claude))
        #expect(await engine.agentHealth(.claude)?.available == true)
        #expect(await engine.proposedPlanForTesting?.assignments?["T1"]?.provider == .claude)
    }

    @Test func aProposedPlanSurvivesRelaunchingUntilItIsDecided() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(repo.config(verification: [CommandSpec(id: "check", executable: "/usr/bin/true")]), to: paths.config)
        func relaunch() async throws -> Engine {
            let engine = Engine(supportDirectory: repo.support)
            try await engine.openRepository(path: repo.root)
            return engine
        }

        // Proposed, then the app quits (or updates): the plan, its choices and its chat come back.
        var engine = try await relaunch()
        var proposed = plan()
        let thread = UUID()
        proposed.threadID = thread
        await engine.setProposedPlan(proposed, threadID: thread)
        await engine.setAgentsForTesting([codex])
        let pick = ModelSelection(provider: .codex, model: "gpt-6.2-sol")
        try await engine.setPlanWorker(proposed.id, taskID: "T1", worker: pick)
        engine = try await relaunch()
        #expect(await engine.proposedPlanForTesting?.id == proposed.id)
        #expect(await engine.proposedPlanForTesting?.assignments == ["T1": pick])
        #expect(await engine.proposedPlanThreadID == thread)
        #expect(await engine.snapshot().proposedPlan?.id == proposed.id)

        // Rejected: gone for good.
        try await engine.rejectPlan(proposed.id)
        #expect(!FileManager.default.fileExists(atPath: paths.proposedPlan.path))
        #expect(await (try relaunch()).proposedPlanForTesting == nil)

        // A saved plan that was approved meanwhile isn't offered again.
        let approved = plan()
        try AtomicJSON.write(approved, to: paths.proposedPlan)
        try await engine.updateLedger { ledger in
            ledger.plans.append(ApprovedPlan(id: approved.id, plan: approved.plan, approvedAt: Date(), initialCommit: "a",
                                             expectedTargetHead: "a", targetBranch: "main", configHash: "h", ledgerRevision: 0,
                                             workerModels: [:], status: .completed))
        }
        #expect(await (try relaunch()).proposedPlanForTesting == nil)
        #expect(!FileManager.default.fileExists(atPath: paths.proposedPlan.path))
    }

    @Test func approvalChoicesSurviveTheProtocolAndOldLedgers() throws {
        let command = EngineCommand.approvePlan(planID: UUID(), mergeWhenReady: true)
        let decoded = try JSONDecoder().decode(EngineCommand.self, from: JSONEncoder().encode(command))
        guard case .approvePlan(_, let merge) = decoded else { Issue.record("wrong case"); return }
        #expect(merge == true)
        #expect(EngineCommand.setPlanWorker(planID: UUID(), taskID: "T1", worker: nil).isRemoteAllowed)

        // A plan approved before this option existed waits for the user, as it always did.
        let old = ApprovedPlan(id: UUID(), plan: plan().plan, approvedAt: Date(), initialCommit: "a", expectedTargetHead: "a",
                               targetBranch: "main", configHash: "h", ledgerRevision: 0, workerModels: [:], status: .active)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        json.removeValue(forKey: "mergeWhenReady")
        let reloaded = try JSONDecoder().decode(ApprovedPlan.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(reloaded.mergeWhenReady == nil)
    }

    @Test func conversationWindowMovesTenMessagesAtATime() {
        func messages(_ n: Int) -> [ChatMessage] {
            (0..<n).map { ChatMessage(role: $0 % 2 == 0 ? .user : .assistant, text: "message \($0) " + String(repeating: "x", count: 2_000)) }
        }
        // Between steps, the next prompt only appends: every earlier record is identical, so the cache prefix holds.
        for n in [3, 12, 24, 33, 47] where (n + 1) % 10 != 0 && (n - 30 + 9) / 10 == (n + 1 - 30 + 9) / 10 {
            let before = Prompts.conversationRecords(messages(n)).map(\.text)
            let after = Prompts.conversationRecords(messages(n + 1)).map(\.text)
            #expect(Array(after.prefix(before.count)) == before, "n=\(n)")
        }
        let long = Prompts.conversationRecords(messages(45))
        #expect(long.count <= 30 && long.count >= 20)
        #expect(long.first?.text.count ?? 0 < 1_300)              // older messages shrink
        #expect(long.last?.text.count ?? 0 > 2_000)               // recent ones stay whole
        #expect(Prompts.conversationRecords(messages(45), limit: 10, characters: 100).count == 10)
    }

    @Test func theBriefIsSmallAndTheAnswersPerTurnPartComesLast() throws {
        let ledger = Ledger(projectID: "p", repositoryPath: "/tmp/p", targetBranch: "main")
        let bigContext = "PROJECT: app\n\n" + String(repeating: "context ", count: 20_000)
        let history = (0..<20).map { ChatMessage(role: $0 % 2 == 0 ? .user : .assistant, text: String(repeating: "y", count: 4_000)) }
        let brief = try Prompts.brief(message: "Add dark mode", ledger: ledger, conversation: history, lead: "Codex", roster: "- Codex",
                                      canPlan: true, context: bigContext, extras: PromptExtras(), general: false)
        #expect(brief.count < 25_000)
        #expect(brief.contains("Set plan to true when the user wants changes made"))

        let answer = try Prompts.orchestratedAnswer(message: "Add dark mode", ledger: ledger, conversation: history, lead: "Codex",
                                                    roster: "- Codex", consultations: [], willPlan: true, context: bigContext,
                                                    extras: PromptExtras(), general: false)
        let conversation = try #require(answer.range(of: "CONVERSATION:"))
        let rules = try #require(answer.range(of: "FOR THIS ANSWER:"))
        #expect(conversation.lowerBound < rules.lowerBound)
        #expect(answer.contains("the plan follows"))

        let consult = try Prompts.consult(message: "Add dark mode", ledger: ledger, conversation: history, name: "Claude Code",
                                          lead: "Codex", ask: "Which views need tokens?", context: nil, extras: PromptExtras(), general: false)
        #expect(consult.hasSuffix("ASK FROM CODEX: Which views need tokens?"))
    }

    @Test func smallTalkSkipsTheBriefButAGoAheadNeverDoes() {
        for text in ["thanks!", "Thank you", "hi", "perfect", "awesome, thanks"] { #expect(Engine.isSmallTalk(text), "\(text)") }
        for text in ["yes", "ok", "sure, do it", "go ahead", "build it", "thanks, now add tests", ""] { #expect(!Engine.isSmallTalk(text), "\(text)") }
    }

    @Test func nestedSwiftPackagesBecomeVerificationCommands() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nested-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        for package in ["Packages/Core", "Packages/UI", "Tools/NoTests"] {
            let folder = root.appendingPathComponent(package)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("Package.swift"))
            if package != "Tools/NoTests" { try FileManager.default.createDirectory(at: folder.appendingPathComponent("Tests"), withIntermediateDirectories: true) }
        }
        let detected = CommandDetector.detect(repositoryRoot: root.path, executables: ["swift": "/usr/bin/swift"])
        #expect(detected.verification.map(\.id) == ["test-core", "test-ui"])
        #expect(detected.verification.first?.arguments == ["test", "--package-path", "Packages/Core"])
    }
}

extension Engine {
    func setProposedPlanForTesting(_ plan: ProposedPlan?) { proposedPlan = plan }
    var proposedPlanForTesting: ProposedPlan? { proposedPlan }
}

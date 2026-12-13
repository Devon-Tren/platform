import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Kimi Code, which can only chat, reads each change while its checks run, read-only, and the reviewer gets its notes as
/// leads to check (`Autopilot.secondRead`). Through the real engine, git and verification, with scripted stand-ins:
/// Claude Code does the work, Codex reviews, Kimi Code reads along.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SecondReadTests {
    /// Writes result.txt once and keeps nothing else.
    static func fakeClaude() -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
          auth) echo '{"loggedIn": true}'; exit 0 ;;
        esac
        cat > /dev/null
        case " $* " in
          *" acceptEdits "*) ;;
          *) echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done"}'; exit 0 ;;
        esac
        echo "worker line" >> result.txt
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote result.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
        """#
    }

    /// Approves every review and keeps each review's prompt; briefs before the work.
    static func fakeCodex(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.173.0"; exit 0 ;;
          login) echo "Logged in using ChatGPT"; exit 0 ;;
        esac
        prompt=$(cat)
        base='__BASE__'
        if printf '%s' "$prompt" | grep -q "You are pairing with"; then
          review='{"approach":"Append a line to result.txt.","risks":[],"tests":[]}'
        else
          n=$(( $(cat "$base/review-count" 2>/dev/null || echo 0) + 1 )); echo $n > "$base/review-count"
          printf '%s' "$prompt" > "$base/review-prompt-$n.txt"
          review='{"verdict":"approve","summary":"Looks right.","issues":[],"followUps":[]}'
        fi
        esc=$(printf '%s' "$review" | sed 's/"/\\"/g')
        printf '%s\n' '{"type":"thread.started","thread_id":"fake"}'
        printf '{"type":"item.completed","item":{"id":"i1","type":"agent_message","text":"%s"}}\n' "$esc"
        printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    /// Answers like Kimi Code 2.1.1 in `--prompt` stream-json mode, with one concern (or garbage when `<base>/garbled`
    /// exists; after a minute when `<base>/slow` exists). Marks that it started, and keeps its arguments (NUL separated) and its prompt.
    static func fakeKimi(base: URL) -> String {
        #"""
        #!/bin/bash
        if [ "$1" = "--version" ]; then echo "2.1.1"; exit 0; fi
        base='__BASE__'
        touch "$base/kimi-started"
        printf '%s\0' "$@" > "$base/kimi-args"
        for a in "$@"; do case "$a" in --prompt=*) printf '%s' "${a#--prompt=}" > "$base/kimi-prompt.txt" ;; esac; done
        echo '{"role":"meta","type":"system.version","version":"2.1.1"}'
        if [ -e "$base/slow" ]; then sleep 60; fi
        if [ -e "$base/garbled" ]; then
          echo '{"role":"assistant","content":"I read it and it looks fine to me."}'
        else
          echo '{"role":"assistant","content":"```json\n{\"summary\":\"Appends one line to result.txt.\",\"concerns\":[\"result.txt: nothing checks the line is written once (KIMI-LEAD-1).\"]}\n```"}'
        fi
        echo '{"role":"meta","type":"session.resume_hint","session_id":"session_1","command":"kimi -r session_1","content":"x"}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    struct Outcome {
        let task: AgentTask
        let chat: [String]
        let base: URL
        let repo: TempRepo
        func file(_ name: String) -> String { (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        func kimiArguments() -> [String] {
            guard let data = FileManager.default.contents(atPath: base.appendingPathComponent("kimi-args").path) else { return [] }
            return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        }
    }

    private func run(flags: [String] = [], secondRead: Bool = true, timeLimit: Int? = nil) async throws -> Outcome {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", Self.fakeClaude()), ("codex", Self.fakeCodex(base: base)), ("kimi", Self.fakeKimi(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        for flag in flags { FileManager.default.createFile(atPath: base.appendingPathComponent(flag).path, contents: nil) }

        // The check passes only once Kimi Code has started, so a pass shows the read began while the checks ran.
        let check = secondRead ? "for i in $(seq 1 100); do [ -e '\(base.path)/kimi-started' ] && exit 0; sleep 0.1; done; exit 1" : "true"
        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/bash", arguments: ["-c", check])])
        config.executables["claude"] = base.appendingPathComponent("bin/claude").path
        config.executables["codex"] = base.appendingPathComponent("bin/codex").path
        config.executables["kimi"] = base.appendingPathComponent("bin/kimi").path
        config.orchestrator = ModelSelection(provider: .claude)
        if let timeLimit { config.plannerTimeoutSeconds = timeLimit }
        var autopilot = Autopilot(retries: 0, escalate: false, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        autopilot.secondReads = secondRead
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.agentHealth(.kimi)?.available == true)
        #expect(await engine.agentHealth(.kimi)?.hasAdapter == false)
        let claude = ModelSelection(provider: .claude)
        let task = TaskDefinition(id: "T1", title: "Write the result", description: "Write result.txt.", agent: .claude,
                                  acceptanceCriteria: ["result.txt is written"], kind: .implementation)
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Result", tasks: [task]), orchestrator: claude, requestText: "Write the result",
                                    assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(60)
        var ledger = await engine.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        return Outcome(task: try #require(ledger?.tasks.first), chat: await engine.chat.map(\.text), base: base, repo: repo)
    }

    @Test func kimiReadsTheChangeWhileItsChecksRunAndTheReviewerChecksWhatItFound() async throws {
        let outcome = try await run()
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .merged, "\(outcome.task.status) \(outcome.task.failureReason ?? "") \(outcome.chat)")

        // Kimi read the change, through its read-only agent file, never a mode that approves for it.
        let arguments = outcome.kimiArguments()
        #expect(arguments.contains("--agent-file") && arguments.contains("stream-json"))
        #expect(!arguments.contains { ["--yolo", "-y", "--auto", "--plan"].contains($0) })
        let asked = outcome.file("kimi-prompt.txt")
        #expect(asked.contains("read-only teammate") && asked.contains("cannot change anything or run commands"))
        #expect(asked.contains("+worker line") && asked.contains("Write the result"))
        #expect(asked.contains("Answer with only one JSON object"))

        // The reviewer got its notes as leads to check, not as findings.
        let review = outcome.file("review-prompt-1.txt")
        #expect(review.contains("A TEAMMATE'S READ OF THIS CHANGE:") && review.contains("leads, not findings"))
        #expect(review.contains("Kimi Code") && review.contains("KIMI-LEAD-1") && review.contains("Appends one line to result.txt."))
        // Its notes decided nothing: the review is the reviewer's.
        #expect(outcome.task.review?.reviewer.provider == .codex)
        #expect(outcome.chat.contains { $0.contains("T1: Kimi Code") && $0.contains("read the change while its checks ran")
                                        && $0.contains("raised 1 concern") }, "\(outcome.chat)")
    }

    /// A read that can't be parsed never holds the review up: it goes ahead without it.
    @Test func aReadThatCantBeParsedLeavesTheReviewAsItWas() async throws {
        let outcome = try await run(flags: ["garbled"])
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .merged, "\(outcome.task.status) \(outcome.chat)")
        #expect(outcome.file("kimi-prompt.txt").contains("read-only teammate"))
        #expect(!outcome.file("review-prompt-1.txt").contains("A TEAMMATE'S READ"))
        #expect(outcome.chat.contains { $0.contains("wasn't valid JSON") && $0.contains("goes ahead without it") }, "\(outcome.chat)")
    }

    /// A read still going at its time limit is stopped, and the review goes ahead without it.
    @Test func aReadPastItsTimeLimitIsStoppedAndLeftOut() async throws {
        let started = Date()
        let outcome = try await run(flags: ["slow"], timeLimit: 3)
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .merged, "\(outcome.task.status) \(outcome.chat)")
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(!outcome.file("review-prompt-1.txt").contains("A TEAMMATE'S READ"))
        #expect(outcome.chat.contains { $0.contains("couldn't read the change") && $0.contains("goes ahead without it") },
                "\(outcome.chat)")
    }

    @Test func withTheSettingOffKimiDoesntRead() async throws {
        let outcome = try await run(secondRead: false)
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .merged, "\(outcome.task.status) \(outcome.chat)")
        #expect(outcome.file("kimi-prompt.txt").isEmpty && outcome.kimiArguments().isEmpty)
        #expect(!outcome.file("review-prompt-1.txt").contains("A TEAMMATE'S READ"))
    }

    /// Only an AI without a built-in adapter may read along, and the reviewer's section says its notes decide nothing.
    @Test func onlyChatOnlyAIsReadAlong() {
        for provider in Engine.secondReaders { #expect(AgentAdapters.adapter(for: provider) == nil, "\(provider) can work") }
        let read = SecondRead(by: ModelSelection(provider: .kimi), summary: "s", concerns: ["a.py: wrong"])
        let block = PromptExtras.secondReadBlock(read, reader: "Kimi Code")
        #expect(block.contains("Raise one as an issue only when you confirm it") && block.contains("your verdict does"))
        #expect(block.contains("- a.py: wrong"))
        var extras = PromptExtras()
        extras.secondRead = block
        #expect(extras.block.contains("A TEAMMATE'S READ OF THIS CHANGE:"))
    }
}

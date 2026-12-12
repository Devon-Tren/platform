import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Before a retry, another AI reads why the attempt failed and the retry starts from its diagnosis; a check that fails once
/// and passes when run again on the same commit is flaky, not a failure. Through the real engine, git and verification,
/// with scripted stand-ins for both CLIs: Claude Code does the work, Codex reads the failure and reviews.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct RetryDiagnosisTests {
    /// Each worker run appends "worker <n>" to result.txt and keeps its prompt. With `<base>/breaks-first`, the first run
    /// also leaves a stray file named `broken`, which the check refuses; later runs remove it.
    static func fakeClaude(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
          auth) echo '{"loggedIn": true}'; exit 0 ;;
        esac
        prompt=$(cat)
        base='__BASE__'
        case " $* " in
          *" acceptEdits "*) ;;
          *) echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done"}'; exit 0 ;;
        esac
        n=$(( $(cat "$base/worker-count" 2>/dev/null || echo 0) + 1 )); echo $n > "$base/worker-count"
        printf '%s' "$prompt" > "$base/worker-prompt-$n.txt"
        echo "worker $n" >> result.txt
        if [ "$n" = 1 ] && [ -e "$base/breaks-first" ]; then echo broken > broken; else rm -f broken; fi
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote result.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    /// Reads a failure (keeping the prompt and its arguments) and answers with a diagnosis, or with something that isn't one
    /// when `<base>/garbled` exists. Briefs before the work and approves every review, keeping each review's prompt.
    static func fakeCodex(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.173.0"; exit 0 ;;
          login) echo "Logged in using ChatGPT"; exit 0 ;;
        esac
        prompt=$(cat)
        base='__BASE__'
        if printf '%s' "$prompt" | grep -q "find the root cause"; then
          printf '%s' "$prompt" > "$base/diagnosis-prompt.txt"
          printf '%s' "$*" > "$base/diagnosis-args.txt"
          if [ -e "$base/garbled" ]; then
            review='I looked around but could not say.'
          else
            review='{"cause":"work","summary":"The first attempt left a stray file named broken.","rootCause":"broken: written by the change; the check test ! -e broken refuses it.","fix":["Remove broken","Keep result.txt as it is"],"evidence":"the check exits 1 while broken exists"}'
          fi
        elif printf '%s' "$prompt" | grep -q "You are pairing with"; then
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

    struct Outcome {
        let task: AgentTask
        let chat: [String]
        let base: URL
        let repo: TempRepo
        func file(_ name: String) -> String { (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    }

    /// `check`: the shell check (`__BASE__` is the fakes' folder). `flags`: files made there (see the fakes).
    private func run(check: String, flags: [String] = [], diagnose: Bool = true) async throws -> Outcome {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", Self.fakeClaude(base: base)), ("codex", Self.fakeCodex(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        for flag in flags { FileManager.default.createFile(atPath: base.appendingPathComponent(flag).path, contents: nil) }

        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/bin/sh",
                                                            arguments: ["-c", check.replacingOccurrences(of: "__BASE__", with: base.path)])])
        config.executables["claude"] = base.appendingPathComponent("bin/claude").path
        config.executables["codex"] = base.appendingPathComponent("bin/codex").path
        config.orchestrator = ModelSelection(provider: .claude)
        // One retry, kept with Claude Code (no escalation), so Codex is the one who reads the failure and reviews.
        var autopilot = Autopilot(retries: 1, escalate: false, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: true)
        autopilot.draftFixPlans = false
        autopilot.diagnosesRetries = diagnose
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.agentHealth(.claude)?.available == true)
        #expect(await engine.agentHealth(.codex)?.available == true)
        let claude = ModelSelection(provider: .claude)
        let task = TaskDefinition(id: "T1", title: "Write the result", description: "Write result.txt.", agent: .claude,
                                  acceptanceCriteria: ["result.txt is written"], kind: .implementation)
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Result", tasks: [task]), orchestrator: claude, requestText: "Write the result",
                                    assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(60)
        var ledger = await engine.project?.store.ledger
        // Every case here ends merged; a failed attempt only passes through `.failed` on its way to the retry.
        while Date() < deadline, ledger?.activePlanID != nil {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        return Outcome(task: try #require(ledger?.tasks.first), chat: await engine.chat.map(\.text), base: base, repo: repo)
    }

    @Test func anotherAIReadsTheFailureAndTheRetryStartsFromItsDiagnosis() async throws {
        let outcome = try await run(check: "test ! -e broken", flags: ["breaks-first"])
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.chat)")
        let attempts = task.attempts ?? []
        #expect(attempts.map(\.outcome) == [.failed, .passed], "\(attempts)")
        #expect(attempts.map(\.worker.provider) == [.claude, .claude])

        // Codex read the failure read-only, with what failed and what the attempt changed.
        let asked = outcome.file("diagnosis-prompt.txt")
        #expect(asked.contains("find the root cause") && asked.contains("must not modify anything"))
        #expect(asked.contains("Verification command \"check\" failed") && asked.contains("attempt 1 by Claude Code: failed"))
        #expect(asked.contains("+broken"), "the failed change: \(asked)")
        #expect(outcome.file("diagnosis-args.txt").contains("read-only") && !outcome.file("diagnosis-args.txt").contains("workspace-write"))

        // The retry was told the cause and what to change, after the failure; the first attempt wasn't.
        let retried = outcome.file("worker-prompt-2.txt")
        #expect(retried.contains("DIAGNOSIS BEFORE THIS ATTEMPT:") && retried.contains("Cause: the change."))
        #expect(retried.contains("Root cause: broken: written by the change") && retried.contains("- Remove broken"))
        #expect(retried.contains("confirm the root cause"))
        #expect(!outcome.file("worker-prompt-1.txt").contains("DIAGNOSIS BEFORE THIS ATTEMPT"))

        // It's on the task, read once, and the chat says so.
        #expect(task.diagnosis?.attempt == 1 && task.diagnosis?.by.provider == .codex && task.diagnosis?.cause == .work)
        #expect(outcome.chat.contains { $0.contains("T1: before the retry, Codex") && $0.contains("read why attempt 1 failed (cause: the change)")
                                        && $0.contains("The first attempt left a stray file named broken.") && $0.contains("starts from that") },
                "\(outcome.chat)")
        // A real failure was run twice before it counted: no flaky note.
        #expect(!outcome.chat.contains { $0.contains("failed once, then passed") })
    }

    /// A diagnosis that can't be read never holds up the retry: it starts with the failure alone.
    @Test func aDiagnosisThatCantBeReadLeavesTheRetryAsItWas() async throws {
        let outcome = try await run(check: "test ! -e broken", flags: ["breaks-first", "garbled"])
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .merged, "\(outcome.task.status) \(outcome.chat)")
        #expect(outcome.file("diagnosis-prompt.txt").contains("find the root cause"))
        #expect(outcome.task.diagnosis == nil)
        let retried = outcome.file("worker-prompt-2.txt")
        #expect(retried.contains("Verification command \"check\" failed") && !retried.contains("DIAGNOSIS BEFORE THIS ATTEMPT"))
        #expect(!outcome.chat.contains { $0.contains("before the retry") }, "\(outcome.chat)")
    }

    @Test func withTheSettingOffNobodyReadsTheFailureFirst() async throws {
        let outcome = try await run(check: "test ! -e broken", flags: ["breaks-first"], diagnose: false)
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .merged, "\(outcome.task.status) \(outcome.chat)")
        #expect(outcome.file("diagnosis-prompt.txt").isEmpty && outcome.task.diagnosis == nil)
        #expect(!outcome.file("worker-prompt-2.txt").contains("DIAGNOSIS BEFORE THIS ATTEMPT"))
    }

    /// The check fails the first time it ever runs and passes after, like a timing test on a busy Mac: it's run again on
    /// the same commit, counts as passing, and the task merges on its first attempt. The reviewer reads the failed run.
    @Test func aCheckThatFailsOnceIsFlakyNotTheWorksFailure() async throws {
        let check = "echo run >> '__BASE__/check-runs'; [ $(wc -l < '__BASE__/check-runs') -ne 1 ] || { echo 'link loss: assert (26, 1) == (22, 1)'; exit 1; }"
        let outcome = try await run(check: check)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.chat)")
        #expect((task.attempts ?? []).map(\.outcome) == [.passed], "\(task.attempts ?? [])")
        #expect(outcome.file("worker-count").trimmingCharacters(in: .whitespacesAndNewlines) == "1")
        #expect(outcome.file("diagnosis-prompt.txt").isEmpty)
        let checked = try #require(task.verification?.commands.first)
        #expect(checked.passed && checked.failedFirstLog != nil)
        #expect(outcome.chat.contains { $0.contains("T1: \"check\" failed once, then passed when run again on the same commit")
                                        && $0.contains("isn't held against Claude Code") && $0.contains("The reviewer reads the failed run") },
                "\(outcome.chat)")
        let review = outcome.file("review-prompt-1.txt")
        #expect(review.contains("CHECKS THAT FAILED ONCE:") && review.contains("link loss: assert (26, 1) == (22, 1)"))
    }
}

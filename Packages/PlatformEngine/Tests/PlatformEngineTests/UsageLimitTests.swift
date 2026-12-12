import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Usage limits, through the real engine, git and verification with scripted stand-ins for both CLIs that refuse runs the
/// way the real ones did on Orbit: Claude Code with a "rejected" `rate_limit_event` and "You've hit your 5-hour limit",
/// Codex with "You've hit your usage limit". A refused run never uses up a try; when every AI is out the work waits for
/// the first one back; a review goes to whichever AI has room; and a change no AI could review never merges by itself.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct UsageLimitTests {
    /// Refuses every run before the epoch in `<base>/claude-until`, and reviews before `<base>/claude-review-until`.
    static func fakeClaude(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
          auth) echo '{"loggedIn": true}'; exit 0 ;;
        esac
        prompt=$(cat)
        base='__BASE__'
        now=$(date +%s)
        until=$(cat "$base/claude-until" 2>/dev/null || echo 0)
        if printf '%s' "$prompt" | grep -q "You are a code reviewer."; then
          review_until=$(cat "$base/claude-review-until" 2>/dev/null || echo 0)
          [ "$review_until" -gt "$until" ] && until=$review_until
        fi
        if [ "$now" -lt "$until" ]; then
          echo refused >> "$base/claude-refused"
          echo '{"type":"system","subtype":"init"}'
          echo '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":'"$until"',"rateLimitType":"five_hour","overageStatus":"rejected","unifiedWindows":{"five_hour":{"utilization":1.01,"resetsAt":'"$until"',"status":"rejected"}}}}'
          echo '{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"result":"You'"'"'ve hit your 5-hour limit · resets 9:10pm (America/New_York) · out of usage credits"}'
          exit 1
        fi
        # What the subscription has used after this run, when the test says (`claude-used`, `claude-resets`).
        if [ -f "$base/claude-used" ]; then
          used=$(cat "$base/claude-used"); resets=$(cat "$base/claude-resets")
          echo '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":'"$resets"',"rateLimitType":"five_hour","unifiedWindows":{"five_hour":{"utilization":'"$used"',"resetsAt":'"$resets"',"status":"allowed"}}}}'
        fi
        if printf '%s' "$prompt" | grep -q "You are a code reviewer."; then
          echo review >> "$base/claude-reviews"
          echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"ok","structured_output":{"verdict":"approve","summary":"Looks right.","issues":[],"followUps":[]}}'
          exit 0
        fi
        case " $* " in
          *" acceptEdits "*) ;;
          *) echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done"}'; exit 0 ;;
        esac
        echo work >> "$base/claude-worked"
        printf '%s' "$prompt" | grep -q "the wrong word" && echo told >> "$base/claude-told-review"
        echo "claude" >> result.txt
        if [ -f "$base/breaks" ]; then echo broken > broken; else rm -f broken; fi
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote result.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    /// Refuses every run before the epoch in `<base>/codex-until`, in Codex's words (two days, so it stays out).
    static func fakeCodex(base: URL) -> String {
        #"""
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.173.0"; exit 0 ;;
          login) echo "Logged in using ChatGPT"; exit 0 ;;
        esac
        prompt=$(cat)
        base='__BASE__'
        now=$(date +%s)
        until=$(cat "$base/codex-until" 2>/dev/null || echo 0)
        printf '%s\n' '{"type":"thread.started","thread_id":"fake"}'
        if [ "$now" -lt "$until" ]; then
          echo refused >> "$base/codex-refused"
          printf '%s\n' '{"type":"turn.failed","error":{"message":"You’ve hit your usage limit. Upgrade to Pro, or try again in 2 days."}}'
          exit 1
        fi
        if printf '%s' "$prompt" | grep -q "You are a code reviewer."; then
          # Drops the connection for as many reviews as `codex-drops` says, the way Codex did on a long review.
          drops=$(cat "$base/codex-drops" 2>/dev/null || echo 0)
          if [ "$drops" -gt 0 ]; then
            echo $((drops - 1)) > "$base/codex-drops"
            echo dropped >> "$base/codex-dropped"
            printf '%s\n' '{"type":"turn.failed","error":{"message":"stream disconnected before completion: idle timeout waiting for websocket"}}'
            exit 1
          fi
          printf '%s' "$prompt" | grep -q "the wrong word" && echo again >> "$base/codex-follow-ups"
          if [ -f "$base/codex-asks" ]; then
            # Asks for changes once, and Claude Code hits its limit for the seconds in the file.
            echo $(( now + $(cat "$base/codex-asks") )) > "$base/claude-until"
            rm -f "$base/codex-asks"
            review='{"verdict":"request_changes","summary":"Wrong word.","issues":["result.txt: the wrong word"],"followUps":[]}'
          else
            review='{"verdict":"approve","summary":"Looks right.","issues":[],"followUps":[]}'
          fi
        else
          # Like the real CLI, only a worker run (workspace-write) writes; a read-only one, such as a failure's diagnosis, can't.
          case " $* " in
            *" workspace-write "*)
              echo "codex" >> result.txt
              if [ -f "$base/breaks" ]; then echo broken > broken; else rm -f broken; fi ;;
          esac
          review='{"summary":"Wrote result.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}'
        fi
        esc=$(printf '%s' "$review" | sed 's/"/\\"/g')
        printf '{"type":"item.completed","item":{"id":"i1","type":"agent_message","text":"%s"}}\n' "$esc"
        printf '%s\n' '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":1}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    struct Outcome {
        let task: AgentTask
        let chat: [String]
        let base: URL
        let repo: TempRepo
        let engine: Engine
        func count(_ name: String) -> Int {
            ((try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        var said: String { chat.joined(separator: "\n") }
    }

    /// `limits`: seconds from now each file's limit lasts ("claude-until", "claude-review-until", "codex-until").
    /// `picked`: you picked Claude Code for T1 on the plan card; otherwise it was routed to Claude Code when the plan was drafted.
    private func run(limits: [String: Int], verification: [CommandSpec]? = nil, picked: Bool = true,
                     prepare: @Sendable (Engine, URL) async throws -> Void = { _, _ in },
                     until done: @escaping @Sendable (AgentTask) -> Bool) async throws -> Outcome {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", Self.fakeClaude(base: base)), ("codex", Self.fakeCodex(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        var config = repo.config(verification: verification
                                 ?? [CommandSpec(id: "written", executable: "/bin/sh", arguments: ["-c", "test -s result.txt"])])
        config.executables["claude"] = base.appendingPathComponent("bin/claude").path
        config.executables["codex"] = base.appendingPathComponent("bin/codex").path
        config.orchestrator = ModelSelection(provider: .claude)
        // One retry: a refused run must not use it up.
        var autopilot = Autopilot(retries: 1, escalate: true, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: true)
        autopilot.draftFixPlans = false
        autopilot.pairs = false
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
                                    assignments: picked ? ["T1": claude] : nil, routed: picked ? nil : ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        let now = Int(Date().timeIntervalSince1970)
        for (name, seconds) in limits {
            try "\(now + seconds)".write(to: base.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try await prepare(engine, base)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(60)
        var ledger = await engine.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            if await engine.activeRuns.isEmpty, let task = ledger?.tasks.first, done(task) { break }
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        return Outcome(task: try #require(ledger?.tasks.first), chat: await engine.chat.map(\.text), base: base, repo: repo, engine: engine)
    }

    @Test func whenEveryAIIsOutTheTaskWaitsForTheFirstOneBackWithoutUsingUpItsTries() async throws {
        // Long enough that Codex refuses before Claude Code is back, even on a busy Mac.
        let outcome = try await run(limits: ["claude-until": 10, "codex-until": 2 * 86_400]) { _ in false }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        // Claude Code refused, Codex refused, then Claude Code again once its limit lifted: one refusal each, no
        // going back and forth, and neither refusal used up the one retry.
        let attempts = task.attempts ?? []
        #expect(attempts.map(\.worker.provider) == [.claude, .codex, .claude], "\(attempts)")
        #expect(attempts.map { $0.quotaLimited == true } == [true, true, false], "\(attempts)")
        #expect(Engine.uncountedAttempts(task) == 2)
        #expect(outcome.count("claude-refused") == 1 && outcome.count("codex-refused") == 1, "\(outcome.chat)")
        #expect(outcome.said.contains("Every AI is at its usage limit, so it waits until Claude Code is back at"), "\(outcome.chat)")
        // Codex is still out, so Claude Code reviewed it rather than nobody.
        #expect(task.review?.reviewer.provider == .claude && task.review?.verdict == .approve)
    }

    @Test func aReviewerAtItsLimitHandsTheReviewToTheOtherAI() async throws {
        let outcome = try await run(limits: ["codex-until": 2 * 86_400]) { _ in false }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        #expect(task.review?.reviewer.provider == .claude && task.review?.verdict == .approve, "\(String(describing: task.review))")
        #expect(outcome.said.contains("Codex reached its usage limit during the review, so Claude Code"), "\(outcome.chat)")
        #expect(!outcome.said.contains("unreviewed"), "\(outcome.chat)")
        #expect(outcome.count("codex-refused") == 1 && outcome.count("claude-reviews") == 1)
    }

    @Test func aChangeNoAICouldReviewDoesNotMergeByItself() async throws {
        let outcome = try await run(limits: ["codex-until": 2 * 86_400, "claude-review-until": 2 * 86_400]) { task in
            task.status == .readyToMerge
        }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        // It passed every check, but the plan that merges as it goes leaves it for you.
        #expect(task.status == .readyToMerge, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        #expect(task.verification?.passed == true && task.review == nil)
        #expect(outcome.said.contains("It doesn't merge by itself unreviewed"), "\(outcome.chat)")
        // Both were asked; a limit two days off isn't waited for.
        #expect(outcome.count("codex-refused") >= 1 && outcome.count("claude-refused") >= 1)
        #expect(!outcome.said.contains("its review waits until"), "\(outcome.chat)")
    }

    /// A review whose connection dropped is run once more, and the change merges on that review.
    @Test func aReviewCutShortIsReviewedOnceMore() async throws {
        let outcome = try await run(limits: [:], prepare: { _, base in
            try "1".write(to: base.appendingPathComponent("codex-drops"), atomically: true, encoding: .utf8)
        }) { _ in false }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        #expect(task.review?.reviewer.provider == .codex && task.review?.verdict == .approve)
        #expect(outcome.said.contains("It is reviewed once more."), "\(outcome.chat)")
        #expect(outcome.count("codex-dropped") == 1 && outcome.count("claude-worked") == 1)
    }

    /// Cut short twice, the change waits for you unreviewed; Review again checks and reviews the same work (the AI that
    /// wrote it isn't run again, and no try is used), and the plan that merges as it goes merges it on that review.
    @Test func reviewAgainReviewsAChangeNoAICouldReview() async throws {
        let outcome = try await run(limits: [:], prepare: { _, base in
            try "2".write(to: base.appendingPathComponent("codex-drops"), atomically: true, encoding: .utf8)
        }) { $0.status == .readyToMerge }
        defer { outcome.repo.cleanUp() }
        let held = outcome.task
        #expect(held.status == .readyToMerge && held.review == nil && held.verification?.passed == true, "\(held.status) \(outcome.said)")
        #expect(outcome.said.contains("merge it from its task page, or review it again there"), "\(outcome.chat)")
        let candidate = held.candidateCommit
        try await outcome.engine.retryTask(held.id)
        let deadline = Date().addingTimeInterval(60)
        var task = held
        while Date() < deadline {
            task = try #require(await outcome.engine.project?.store.ledger.task(held.id))
            if task.status == .merged || task.status == .failed { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let said = await outcome.engine.chat.map(\.text).joined(separator: "\n")
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(said)")
        #expect(task.review?.reviewer.provider == .codex && task.review?.verdict == .approve)
        #expect(task.candidateCommit == candidate && (task.attempts ?? []).count == held.attempts?.count)
        #expect(outcome.count("claude-worked") == 1 && outcome.count("codex-dropped") == 2)
    }

    /// Quit while the task waits for Claude Code's limit to lift: the next launch starts it once it has, by itself.
    @Test func aTaskWaitingForAResetStartsWhenPlatformOpensAgain() async throws {
        let outcome = try await run(limits: ["claude-until": 6, "codex-until": 2 * 86_400]) { task in
            task.status == .queued && task.retryAfter != nil
        }
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .queued && outcome.task.retryAfter != nil, "\(outcome.task.status) \(outcome.chat)")
        await outcome.engine.prepareToQuit()

        let reopened = Engine(supportDirectory: outcome.repo.support)
        await reopened.loadQuotas()   // as `start()` does before it reopens the repository
        try await reopened.openRepository(path: outcome.repo.root)
        let deadline = Date().addingTimeInterval(40)
        var ledger = await reopened.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await reopened.project?.store.ledger
        }
        let chat = await reopened.chat.map(\.text)
        #expect(ledger?.tasks.first?.status == .merged, "\(String(describing: ledger?.tasks.first?.status)) \(chat)")
        #expect(outcome.count("claude-refused") == 1, "\(chat)")
    }

    /// Approved while both AIs are already known to be out: nothing is sent to them, the wait is kept in the ledger, and
    /// after a relaunch the plan starts by itself once Claude Code is back.
    @Test func aPlanApprovedWhileEveryAIIsOutStartsAfterARelaunchOnceOneIsBack() async throws {
        let back = Date().addingTimeInterval(6)
        let outcome = try await run(limits: ["codex-until": 2 * 86_400], prepare: { engine, base in
            let now = Date()
            // The stand-in refuses Claude Code until the very second Platform was told it's back.
            try "\(Int(back.timeIntervalSince1970))".write(to: base.appendingPathComponent("claude-until"), atomically: true, encoding: .utf8)
            var claude = AgentResult(runID: UUID(), exitCode: 1, signal: nil, outcome: .error, startedAt: now, finishedAt: now,
                                     error: "You've hit your 5-hour limit")
            claude.quota = ProviderQuota(provider: .claude, limitedUntil: back, observedAt: now, source: "test")
            await engine.observeQuota(claude, provider: .claude, now: now)
            let codex = AgentResult(runID: UUID(), exitCode: 1, signal: nil, outcome: .error, startedAt: now, finishedAt: now,
                                    error: "You've hit your usage limit. Try again in 2 days.")
            await engine.observeQuota(codex, provider: .codex, now: now)
        }) { task in
            task.status == .queued && task.retryAfter != nil
        }
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .queued && outcome.task.retryAfter != nil, "\(outcome.task.status) \(outcome.chat)")
        #expect(outcome.said.contains("nothing new starts until Claude Code is back at"), "\(outcome.chat)")
        await outcome.engine.prepareToQuit()

        let reopened = Engine(supportDirectory: outcome.repo.support)
        await reopened.loadQuotas()   // as `start()` does before it reopens the repository
        try await reopened.openRepository(path: outcome.repo.root)
        let deadline = Date().addingTimeInterval(40)
        var ledger = await reopened.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await reopened.project?.store.ledger
        }
        let chat = await reopened.chat.map(\.text)
        #expect(ledger?.tasks.first?.status == .merged, "\(String(describing: ledger?.tasks.first?.status)) \(chat)")
        // Nothing was sent to an AI known to be out.
        #expect(outcome.count("claude-refused") == 0 && outcome.count("codex-refused") == 0, "refused runs: Claude \(outcome.count("claude-refused")), Codex \(outcome.count("codex-refused"))")
    }

    /// T14 on Orbit: Claude Code hit its limit while fixing what the review asked for. The fix stays with Claude Code (a
    /// review round goes back to the AI that wrote the change), waits for its reset and carries on by itself.
    @Test func aReviewRoundALimitRefusesStaysWithItsAuthorAndCarriesOnAtTheReset() async throws {
        let outcome = try await run(limits: [:], prepare: { _, base in
            try "5".write(to: base.appendingPathComponent("codex-asks"), atomically: true, encoding: .utf8)
        }) { _ in false }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        let attempts = task.attempts ?? []
        #expect(attempts.map(\.worker.provider) == [.claude, .claude, .claude], "\(attempts)")
        #expect(attempts.first?.outcome == .changesRequested && attempts.count == 3 && attempts[1].stoppedByUsageLimit, "\(attempts)")
        #expect(outcome.count("claude-refused") == 1 && outcome.count("codex-refused") == 0, "\(outcome.chat)")
        #expect(outcome.said.contains("Claude Code is at its usage limit, so it waits until Claude Code is back at"), "\(outcome.chat)")
        #expect(!outcome.said.contains("is waiting for quota"), "\(outcome.chat)")
        // The refused run handed everything on: the run after it continued the reviewed work (result.txt keeps the first
        // run's line), was told what the review asked for, and Codex's next review followed up on its own.
        let merged = try String(contentsOfFile: outcome.repo.root + "/result.txt", encoding: .utf8)
        #expect(merged.split(separator: "\n").count == 2, "\(merged)")
        #expect(outcome.count("claude-told-review") == 1, "only the last run got to work, and it was told")
        #expect(outcome.count("codex-follow-ups") == 1, "\(outcome.chat)")
    }

    /// T18 on Orbit: its tries ran out, you retried it, and the AI it went to had just hit its limit. The refused run
    /// doesn't end it again: it carries on by itself (another AI with room takes it) instead of waiting for you.
    @Test func aTaskYouRetriedAfterItsTriesRanOutCarriesOnWhenALimitRefusesIt() async throws {
        let unbroken = [CommandSpec(id: "unbroken", executable: "/bin/sh", arguments: ["-c", "test ! -e broken"])]
        let outcome = try await run(limits: [:], verification: unbroken, prepare: { _, base in
            try "".write(to: base.appendingPathComponent("breaks"), atomically: true, encoding: .utf8)
        }) { task in task.status == .failed && (task.attempts?.count ?? 0) >= 2 }
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .failed, "\(outcome.task.status) \(outcome.said)")
        #expect(outcome.task.attempt - Engine.uncountedAttempts(outcome.task) > 1, "its one retry is used up")

        // Its work can pass now, but the AI it goes back to has just hit its limit (for two days).
        try FileManager.default.removeItem(at: outcome.base.appendingPathComponent("breaks"))
        let refuser = outcome.task.assignee.provider
        try "\(Int(Date().timeIntervalSince1970) + 2 * 86_400)"
            .write(to: outcome.base.appendingPathComponent("\(refuser.rawValue)-until"), atomically: true, encoding: .utf8)
        try await outcome.engine.retryTask(outcome.task.id)

        let deadline = Date().addingTimeInterval(45)
        var task = outcome.task
        while Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
            guard let now = await outcome.engine.project?.store.ledger.task(outcome.task.id) else { continue }
            task = now
            if [.merged, .readyToMerge].contains(task.status), await outcome.engine.activeRuns.isEmpty { break }
        }
        let chat = await outcome.engine.chat.map(\.text).joined(separator: "\n")
        // It passed every check on the other AI (whether it merged depends on who could review it).
        #expect([.merged, .readyToMerge].contains(task.status), "\(task.status) \(chat)")
        let attempts = task.attempts ?? []
        #expect(attempts.last?.worker.provider != refuser && attempts.last?.outcome == .passed, "\(attempts)")
        #expect(outcome.count("\(refuser.rawValue)-refused") >= 1)
        // Either its run was refused and handed on, or Platform had already seen the limit (another run of that AI was
        // refused first, such as the diagnosis after its tries ran out) and started it on the other AI: neither ends it.
        if attempts.dropLast().last?.stoppedByUsageLimit == true {
            #expect(chat.contains("reached its usage limit (this doesn't count as a try)"), "\(chat)")
        } else {
            #expect(chat.contains("T1 starts on") && chat.contains("reached its usage limit"), "\(chat)")
        }
        #expect(!chat.contains("is waiting for quota"), "\(chat)")
    }

    // MARK: - Who runs it, decided as it starts

    /// Claude Code was picked when the plan was approved, but by the time T1 starts its 5-hour window is 93% used: it starts
    /// on Codex instead of being cut off partway, and Claude Code (with room for a review) reviews it.
    @Test func aTaskStartsOnTheAIWithRoomWhenItsOwnIsNearlyOut() async throws {
        let outcome = try await run(limits: [:], picked: false, prepare: { engine, _ in
            let now = Date()
            var reading = AgentResult(runID: UUID(), exitCode: 0, signal: nil, outcome: .success, startedAt: now, finishedAt: now)
            reading.quota = ProviderQuota(provider: .claude, windows: [QuotaWindow(name: "five_hour", utilization: 0.93,
                                                                                    resetsAt: now.addingTimeInterval(3_600))],
                                          observedAt: now, source: "test")
            await engine.observeQuota(reading, provider: .claude, now: now)
        }) { _ in false }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        #expect(task.attempts?.map(\.worker.provider) == [.codex], "\(String(describing: task.attempts))")
        #expect(outcome.count("claude-worked") == 0, "Claude Code never started the work")
        #expect(outcome.said.contains("T1 starts on Codex"), "\(outcome.chat)")
        #expect(outcome.said.contains("instead of Claude Code"), "\(outcome.chat)")
        #expect(outcome.said.contains("5-hour limit is 93% used"), "\(outcome.chat)")
        #expect(task.review?.reviewer.provider == .claude, "the other AI still reviews it")
    }

    /// You picked Claude Code on the plan card, and it is known to be at its limit when T1 starts: rather than a run it
    /// would only refuse, T1 starts on Codex. Your pick holds otherwise (`aPickedAIStaysUnlessItIsAtItsLimit`).
    @Test func aPickedAIAtItsLimitHandsTheTaskOverBeforeARefusedRun() async throws {
        let outcome = try await run(limits: ["claude-until": 2 * 86_400], prepare: { engine, _ in
            let now = Date()
            var hit = AgentResult(runID: UUID(), exitCode: 1, signal: nil, outcome: .error, startedAt: now, finishedAt: now,
                                  error: "You've hit your 5-hour limit")
            hit.quota = ProviderQuota(provider: .claude, limitedUntil: now.addingTimeInterval(2 * 86_400), observedAt: now, source: "test")
            await engine.observeQuota(hit, provider: .claude, now: now)
        }) { _ in false }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        #expect(task.attempts?.map(\.worker.provider) == [.codex], "\(String(describing: task.attempts))")
        #expect(task.attempts?.first?.quotaLimited != true)
        #expect(outcome.count("claude-refused") == 0 && outcome.count("claude-worked") == 0, "\(outcome.chat)")
        #expect(outcome.said.contains("Claude Code reached its usage limit"), "\(outcome.chat)")
    }

    /// Each attempt records how much of its AI's windows went by while it ran, from the CLI's readings before and after.
    @Test func eachAttemptRecordsWhatItTookOfItsAIsUsage() async throws {
        let resets = Date().addingTimeInterval(3_600)
        let outcome = try await run(limits: [:], prepare: { engine, base in
            let now = Date()
            var reading = AgentResult(runID: UUID(), exitCode: 0, signal: nil, outcome: .success, startedAt: now, finishedAt: now)
            reading.quota = ProviderQuota(provider: .claude, windows: [QuotaWindow(name: "five_hour", utilization: 0.4, resetsAt: resets)],
                                          observedAt: now, source: "test")
            await engine.observeQuota(reading, provider: .claude, now: now)
            try "0.47".write(to: base.appendingPathComponent("claude-used"), atomically: true, encoding: .utf8)
            try "\(Int(resets.timeIntervalSince1970))".write(to: base.appendingPathComponent("claude-resets"), atomically: true, encoding: .utf8)
        }) { _ in false }
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.said)")
        #expect(task.attempts?.first?.worker.provider == .claude)
        #expect(task.attempts?.first?.quotaUsed == ["five_hour": 0.07], "\(String(describing: task.attempts?.first?.quotaUsed))")
    }

    /// The decision itself: what a task here typically takes, against what is left; a review's author and your pick stay.
    @Test func whoRunsATaskIsDecidedAsItStartsFromWhatATaskHereTakes() async throws {
        let outcome = try await run(limits: [:], prepare: { engine, _ in
            let now = Date()
            let claude = ModelSelection(provider: .claude)
            var reading = AgentResult(runID: UUID(), exitCode: 0, signal: nil, outcome: .success, startedAt: now, finishedAt: now)
            reading.quota = ProviderQuota(provider: .claude, windows: [QuotaWindow(name: "five_hour", utilization: 0.82,
                                                                                    resetsAt: now.addingTimeInterval(3_600)),
                                                                        QuotaWindow(name: "seven_day", utilization: 0.5,
                                                                                    resetsAt: now.addingTimeInterval(86_400))],
                                          observedAt: now, source: "test")
            await engine.observeQuota(reading, provider: .claude, now: now)
            func history(_ shares: [Double]) -> [AgentTask] {
                shares.enumerated().map { index, share in
                    var task = AgentTask(definition: TaskDefinition(id: "T\(index + 1)", title: "Earlier", description: "Earlier work.",
                                                                    agent: .claude, acceptanceCriteria: ["done"]), planID: UUID(), model: nil)
                    var attempt = TaskAttempt(number: 1, worker: claude, startedAt: now.addingTimeInterval(Double(-600 * (index + 1))), outcome: .passed)
                    attempt.quotaUsed = ["five_hour": share, "seven_day": 0.01]
                    task.attempts = [attempt]
                    return task
                }
            }
            let config = try #require(await engine.project?.config)
            var task = AgentTask(definition: TaskDefinition(id: "T9", title: "Next", description: "Next work.", agent: .claude,
                                                            acceptanceCriteria: ["done"], kind: .implementation), planID: UUID(), model: nil)
            // Routed as the plan was approved, before anything was measured: Claude Code, with 82% used.
            let planned = await engine.routedAssignment(for: task.definition, config: config, history: []).selection
            #expect(planned.provider == .claude)
            task.worker = planned
            // Tasks here take 8-10% of the 5-hour window, and 82% is used: it would likely run out partway.
            let big = history([0.08, 0.10, 0.09])
            let moved = await engine.startingWorker(for: task, planned: planned, config: config, history: big, now: now)
            #expect(moved?.selection.provider == .codex, "\(String(describing: moved))")
            #expect(moved?.reason?.contains("5-hour limit is 82% used") == true, "\(String(describing: moved?.reason))")
            #expect(moved?.reason?.contains("a task here takes about 9% of it") == true, "\(String(describing: moved?.reason))")
            // Smaller tasks fit in what is left: it stays.
            #expect(await engine.startingWorker(for: task, planned: planned, config: config, history: history([0.03, 0.04, 0.02]), now: now) == nil)
            // One measurement isn't a pattern yet.
            #expect(await engine.startingWorker(for: task, planned: planned, config: config, history: history([0.2]), now: now) == nil)
            // Fixing what its review asked for stays with the AI that wrote the change.
            var answering = task
            answering.attempts = [TaskAttempt(number: 1, worker: claude, outcome: .changesRequested)]
            answering.review = TaskReview(reviewer: ModelSelection(provider: .codex), verdict: .requestChanges, summary: "Fix it.", issues: ["I1: wrong"])
            #expect(await engine.startingWorker(for: answering, planned: planned, config: config, history: big, now: now) == nil)
            // A run something outside the work stopped continues on the same AI, even after a refused run in between.
            var interrupted = task
            var stopped = TaskAttempt(number: 1, worker: planned, outcome: .failed)
            stopped.interruption = .sleep
            var refused = TaskAttempt(number: 2, worker: planned, outcome: .failed)
            refused.quotaLimited = true
            interrupted.attempts = [stopped, refused]
            #expect(await engine.startingWorker(for: interrupted, planned: planned, config: config, history: big, now: now) == nil)
            // Your pick on the plan card stays while it has any room left.
            var picked = task
            picked.workerPicked = true
            #expect(await engine.startingWorker(for: picked, planned: planned, config: config, history: big, now: now) == nil)
            // With quota balancing off, only a limit moves it.
            var unbalanced = config
            var autopilot = unbalanced.effectiveAutopilot
            autopilot.balancesQuota = false
            unbalanced.autopilot = autopilot
            #expect(await engine.startingWorker(for: task, planned: planned, config: unbalanced, history: big, now: now) == nil)
        }) { _ in false }
        defer { outcome.repo.cleanUp() }
        // T1 itself was picked for Claude Code, which still has room: it ran there.
        #expect(outcome.task.status == .merged && outcome.task.attempts?.map(\.worker.provider) == [.claude], "\(outcome.said)")
    }

    /// One repository ran 53 tasks on Claude Code and 7 on Codex: feature work is routed to Claude, so Codex sat idle. A task nobody
    /// assigned goes to its route's other AI when the routed one is busy and the other is free, at no lower effort, and
    /// only when that AI has room; your pick stays, and so does a task whose AI the repository's record already chose.
    @Test func aTaskGoesToTheFreeAIWhenItsRoutedOneIsBusy() async throws {
        let outcome = try await run(limits: [:], prepare: { engine, _ in
            let now = Date()
            var config = try #require(await engine.project?.config)
            config.routing = WorkRouting(enabled: true, routes: [
                WorkRoute(kind: .implementation, worker: ModelSelection(provider: .claude, model: "opus", effort: "high"),
                          fallback: ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "medium")),
            ])
            let plan = UUID()
            func work(_ id: String) -> TaskDefinition {
                TaskDefinition(id: id, title: id, description: "Work.", agent: .claude, acceptanceCriteria: ["done"], kind: .implementation)
            }
            var running = AgentTask(definition: work("T2"), planID: plan, status: .running, model: "opus")
            running.worker = ModelSelection(provider: .claude, model: "opus", effort: "high")
            running.attempts = [TaskAttempt(number: 1, worker: running.worker!)]
            let task = AgentTask(definition: work("T3"), planID: plan, model: nil)
            let planned = ModelSelection(provider: .claude, model: "opus", effort: "high")
            let history = [running, task]

            let moved = try #require(await engine.startingWorker(for: task, planned: planned, config: config, history: history, now: now))
            #expect(moved.selection.provider == .codex)
            #expect(moved.selection.effort == "high", "never a lower effort than the route's: \(moved.selection)")
            #expect(moved.reason?.contains("already working on T2") == true, "\(String(describing: moved.reason))")
            // Claude Code free again: the route decides.
            var done = running
            done.status = .merged
            #expect(await engine.startingWorker(for: task, planned: planned, config: config, history: [done, task], now: now) == nil)
            // Your pick on the plan card stays.
            var picked = task
            picked.workerPicked = true
            #expect(await engine.startingWorker(for: picked, planned: planned, config: config, history: history, now: now) == nil)
            // Turned off in Autopilot: it stays.
            var unshared = config
            var autopilot = unshared.effectiveAutopilot
            autopilot.sharesWork = false
            unshared.autopilot = autopilot
            #expect(await engine.startingWorker(for: task, planned: planned, config: unshared, history: history, now: now) == nil)
            // Codex nearly out of its 5-hour window: no room for it, so it stays with Claude Code.
            var reading = AgentResult(runID: UUID(), exitCode: 0, signal: nil, outcome: .success, startedAt: now, finishedAt: now)
            reading.quota = ProviderQuota(provider: .codex, windows: [QuotaWindow(name: "five_hour", utilization: 0.97,
                                                                                   resetsAt: now.addingTimeInterval(3_600))],
                                          observedAt: now, source: "test")
            await engine.observeQuota(reading, provider: .codex, now: now)
            #expect(await engine.startingWorker(for: task, planned: planned, config: config, history: history, now: now) == nil)
        }) { _ in false }
        defer { outcome.repo.cleanUp() }
    }
}

import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// Review rounds, through the real engine, git and verification with scripted stand-ins for both CLIs: Claude Code writes
/// the change and Codex reviews it. When Codex asks for changes, Claude Code fixes them in its own work (no hand-off, no
/// fresh start, no retry used up) and Codex reads it again with what it asked for; after two rounds of concerns it's yours.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ReviewRoundTests {
    /// The worker appends "worker <n>" to result.txt, so the file shows whether each run built on the one before. Asked
    /// for a checklist of its fixes, it reports I1 fixed when `<base>/resolve` exists.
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
        resolutions='[]'
        if [ -e "$base/resolve" ] && printf '%s' "$prompt" | grep -q 'give "resolutions"'; then
          resolutions='[{"issue":"I1","status":"fixed","evidence":"tests: result.txt has two lines now"}]'
        fi
        echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote result.txt.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[],"resolutions":'"$resolutions"'}}'
        """#.replacingOccurrences(of: "__BASE__", with: base.path)
    }

    /// Before the work, the reviewer briefs the worker; before a retry after a failed attempt it reads the failure. Then it asks for changes; a follow-up review approves when
    /// `<base>/approve-follow-up` exists, or raises only a new concern in code it already read when `<base>/new-in-follow-up` does.
    /// With `<base>/rule-fixed` it rules I1 fixed; with `<base>/still-open`, not fixed (and says "approve" anyway). As the
    /// check of the finished plan, it finds an open concern still real when `<base>/concern-real` exists.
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
          cat result.txt > "$base/diagnosis-saw.txt" 2>/dev/null || : > "$base/diagnosis-saw.txt"
          review='{"cause":"work","summary":"The fix appended worker 2, which the check refuses.","rootCause":"result.txt: its last line is worker 2.","fix":["Append the next line"],"evidence":"the check exits 1 on worker 2"}'
        elif printf '%s' "$prompt" | grep -q "You are pairing with"; then
          printf '%s' "$prompt" > "$base/pair-prompt.txt"
          review='{"approach":"Append a line to result.txt and keep what is there.","risks":["result.txt: an earlier line lost"],"tests":["two runs leave two lines"]}'
        elif printf '%s' "$prompt" | grep -q "You are checking finished work"; then
          printf '%s' "$prompt" > "$base/result-check-prompt.txt"
          if [ -e "$base/concern-real" ]; then
            review='{"verdict":"request_changes","summary":"1 of 1 open concern remains.","issues":["T1 I1: result.txt is still a draft"],"followUps":[]}'
          else
            review='{"verdict":"approve","summary":"Everything asked for is in.","issues":[],"followUps":[]}'
          fi
        else
        n=$(( $(cat "$base/review-count" 2>/dev/null || echo 0) + 1 )); echo $n > "$base/review-count"
        printf '%s' "$prompt" > "$base/review-prompt-$n.txt"
        if [ -e "$base/approve-follow-up" ] && printf '%s' "$prompt" | grep -q "FOLLOW-UP REVIEW"; then
          review='{"verdict":"approve","summary":"The draft is finished now.","issues":[],"followUps":[]}'
        elif [ -e "$base/rule-fixed" ] && printf '%s' "$prompt" | grep -q "FOLLOW-UP REVIEW"; then
          review='{"verdict":"approve","summary":"Fixed.","issues":[],"followUps":[],"rulings":[{"issue":"I1","status":"fixed","note":"two lines now"}]}'
        elif [ -e "$base/still-open" ] && printf '%s' "$prompt" | grep -q "FOLLOW-UP REVIEW"; then
          review='{"verdict":"approve","summary":"Not yet.","issues":[],"followUps":[],"rulings":[{"issue":"I1","status":"not_fixed","note":"still one line"}]}'
        elif [ -e "$base/new-in-follow-up" ] && printf '%s' "$prompt" | grep -q "FOLLOW-UP REVIEW"; then
          review='{"verdict":"request_changes","summary":"Finished; one more idea.","issues":[{"problem":"result.txt: could say when it was written","reproduce":"","origin":"new","breaksCriterion":false}],"followUps":[]}'
        else
          review='{"verdict":"request_changes","summary":"result.txt is still a draft.","issues":[{"problem":"result.txt: still a draft; finish it","reproduce":"cat result.txt: it has one line; it should have two","origin":"new","breaksCriterion":true}],"followUps":[]}'
        fi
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
        var plan: ApprovedPlan?
        func file(_ name: String) -> String { (try? String(contentsOf: base.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    }

    /// `mergeOnPass`: whether a change that passes every check merges after the rounds (off here unless a test says).
    /// `flags`: files made in the fakes' folder (see them). `verification`: the shell check (passes by default).
    /// `checkResults`: the finished plan is checked against the request, and this waits for that check.
    private func run(approveFollowUp: Bool, newInFollowUp: Bool = false, mergeOnPass: Bool = false, flags: [String] = [],
                     verification: String = "true", checkResults: Bool = false, escalate: Bool = true,
                     setup: String? = nil) async throws -> Outcome {
        let repo = try await TempRepo()
        let base = repo.support.deletingLastPathComponent()
        for (name, script) in [("claude", Self.fakeClaude(base: base)), ("codex", Self.fakeCodex(base: base))] {
            let fake = base.appendingPathComponent("bin/\(name)")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try script.write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        }
        if approveFollowUp { FileManager.default.createFile(atPath: base.appendingPathComponent("approve-follow-up").path, contents: nil) }
        if newInFollowUp { FileManager.default.createFile(atPath: base.appendingPathComponent("new-in-follow-up").path, contents: nil) }
        for flag in flags { FileManager.default.createFile(atPath: base.appendingPathComponent(flag).path, contents: nil) }

        var config = repo.config(verification: [CommandSpec(id: "written", executable: "/bin/sh",
                                                            arguments: ["-c", verification.replacingOccurrences(of: "__BASE__", with: base.path)])])
        if let setup { config.setupCommands = [CommandSpec(id: "setup", executable: "/bin/sh", arguments: ["-c", setup])] }
        config.executables["claude"] = base.appendingPathComponent("bin/claude").path
        config.executables["codex"] = base.appendingPathComponent("bin/codex").path
        config.orchestrator = ModelSelection(provider: .claude)
        // One retry, with escalation on: a review round must neither use it up nor hand the task to another AI.
        var autopilot = Autopilot(retries: 1, escalate: escalate, crossReview: true, learn: false, checkPlans: false, checkResults: checkResults,
                                  learnRouting: false, repairInPlace: true)
        autopilot.draftFixPlans = false
        autopilot.mergesOnPass = mergeOnPass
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
                                  acceptanceCriteria: ["result.txt is finished"], kind: .implementation)
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Result", tasks: [task]), orchestrator: claude, requestText: "Write the result",
                                    assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(60)
        var ledger = await engine.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            let idle = await engine.activeRuns.isEmpty
            // Waiting for you: still concerns after the review rounds.
            if !mergeOnPass, idle, let done = ledger?.tasks.first, done.status == .readyToMerge, done.review?.verdict == .requestChanges { break }
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        while checkResults, Date() < deadline, ledger?.plans.first?.resultCheck == nil {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        return Outcome(task: try #require(ledger?.tasks.first), chat: await engine.chat.map(\.text), base: base, repo: repo,
                       plan: ledger?.plans.first)
    }

    @Test func theAuthorFixesWhatTheReviewerFoundAndTheReviewerChecksAgain() async throws {
        let outcome = try await run(approveFollowUp: true)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.chat)")
        // Both attempts were Claude Code's, with escalation on: the fix stayed with the AI that wrote the change.
        let attempts = task.attempts ?? []
        #expect(attempts.map(\.worker.provider) == [.claude, .claude], "\(attempts)")
        #expect(attempts.map(\.outcome) == [.changesRequested, .passed], "\(attempts)")
        #expect(attempts.last?.repair == true)
        // The fix built on the reviewed work.
        #expect(try String(contentsOfFile: outcome.repo.root + "/result.txt", encoding: .utf8) == "worker 1\nworker 2\n")
        // Before Claude Code started, Codex read the code and briefed it; the review held the change to that brief.
        #expect(outcome.file("pair-prompt.txt").contains("You are pairing with another AI agent (Claude Code"))
        #expect(outcome.file("worker-prompt-1.txt").contains("YOUR TEAMMATE'S NOTES:")
                && outcome.file("worker-prompt-1.txt").contains("two runs leave two lines"))
        #expect(outcome.file("review-prompt-1.txt").contains("WHAT YOU TOLD THE AGENT BEFORE IT STARTED"))
        #expect(task.teamNotes?.by.provider == .codex)
        #expect(outcome.chat.contains { $0.contains("read the code first and briefed Claude Code") }, "\(outcome.chat)")
        // Claude Code was told what Codex found, with how to see it fail, to turn into a failing test before the fix.
        let fixPrompt = outcome.file("worker-prompt-2.txt")
        #expect(fixPrompt.contains("result.txt: still a draft; finish it") && fixPrompt.contains("Reproduce: cat result.txt"))
        #expect(fixPrompt.contains("Fix these test first"))
        // Codex's second look checked its own findings first, with what the fix changed since it last read it.
        let followUp = outcome.file("review-prompt-2.txt")
        #expect(followUp.contains("FOLLOW-UP REVIEW (round 1 of 2)") && followUp.contains("result.txt: still a draft; finish it"))
        #expect(followUp.contains("WHAT THE FIX CHANGED") && followUp.contains("+worker 2"))
        #expect(!outcome.file("review-prompt-1.txt").contains("FOLLOW-UP REVIEW"))
        #expect(outcome.chat.contains { $0.contains("asked for changes (1 issue: I1). Claude Code") && $0.contains("fixes it in its own work") },
                "\(outcome.chat)")
        #expect(task.review?.verdict == .approve && task.review?.reviewer.provider == .codex)
    }

    /// The follow-up review finds nothing left of what it asked for, only a new idea about code it had already read: the
    /// rounds converge, and the change merges with the idea noted for later.
    @Test func aFollowUpReviewConvergesInsteadOfFindingSomethingNewEachRound() async throws {
        let outcome = try await run(approveFollowUp: false, newInFollowUp: true)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.chat)")
        #expect((task.attempts ?? []).map(\.outcome) == [.changesRequested, .passed])
        #expect(task.review?.verdict == .approve && task.review?.issues.isEmpty == true)
        #expect(task.review?.followUps?.first?.contains("could say when it was written") == true)
        #expect(outcome.chat.contains { $0.contains("found 1 new concern in code it had already read") }, "\(outcome.chat)")
        // It didn't rule on I1 (a review in the older form): an earlier issue not mentioned counts as fixed.
        #expect(outcome.chat.contains { $0.contains("I1 not mentioned, so taken as fixed") }, "\(outcome.chat)")
        #expect(outcome.chat.contains { $0.contains("noted for later") && $0.contains("could say when it was written") }, "\(outcome.chat)")
    }

    @Test func afterTwoRoundsOfConcernsItWaitsForYouWithItsRetryUnused() async throws {
        let outcome = try await run(approveFollowUp: false)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .readyToMerge && task.review?.verdict == .requestChanges, "\(task.status) \(outcome.chat)")
        // The first review and two review rounds, all Claude Code's, each building on the last; nothing merged.
        let attempts = task.attempts ?? []
        #expect(attempts.map(\.worker.provider) == [.claude, .claude, .claude], "\(attempts)")
        #expect(attempts.prefix(2).allSatisfy { $0.outcome == .changesRequested }, "\(attempts)")
        #expect(outcome.file("review-prompt-3.txt").contains("FOLLOW-UP REVIEW (round 2 of 2)"))
        #expect(outcome.chat.contains { $0.contains("still has concerns after 2 review rounds") }, "\(outcome.chat)")
        #expect(!FileManager.default.fileExists(atPath: outcome.repo.root + "/result.txt"))
        // Review rounds never used the retry: it is still there for a real failure.
        #expect(task.attempt - Engine.uncountedAttempts(task) <= 1)
    }

    /// Orbit's T7 on Dec 4: it passed, sat waiting for the user over the reviewer's last concerns, and then Platform was
    /// updated to Merge when checks pass. When Platform opens again with nothing to resume, the waiting work merges.
    @Test func aChangeLeftWaitingOnConcernsMergesWhenPlatformOpensAgain() async throws {
        let outcome = try await run(approveFollowUp: false)
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .readyToMerge && outcome.task.review?.verdict == .requestChanges)
        let paths = ProjectPaths(supportDirectory: outcome.repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: outcome.repo.root))
        var config = try JSONDecoder().decode(ProjectConfig.self, from: Data(contentsOf: paths.config))
        config.autopilot?.mergesOnPass = true
        try AtomicJSON.write(config, to: paths.config)

        let reopened = Engine(supportDirectory: outcome.repo.support)
        try await reopened.openRepository(path: outcome.repo.root)
        let deadline = Date().addingTimeInterval(30)
        var ledger = await reopened.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await reopened.project?.store.ledger
        }
        let chat = await reopened.chat.map(\.text)
        #expect(ledger?.tasks.first?.status == .merged, "\(chat)")
        #expect(FileManager.default.fileExists(atPath: outcome.repo.root + "/result.txt"))
    }

    /// "If it works just merge it": with Merge when checks pass on (the default), a change that passes every check merges
    /// after its review rounds, and the reviewer's last concerns are posted and kept instead of waiting for the user.
    @Test func afterTwoRoundsOfConcernsAChangeThatPassesMergesWithThemNoted() async throws {
        let outcome = try await run(approveFollowUp: false, mergeOnPass: true)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(outcome.chat)")
        #expect(task.verification?.passed == true && task.review?.verdict == .requestChanges)
        #expect((task.attempts ?? []).prefix(2).allSatisfy { $0.outcome == .changesRequested })
        let note = try #require(outcome.chat.first { $0.contains("still has concerns after its review rounds, so it merges as it is") }, "\(outcome.chat)")
        #expect(note.contains("result.txt: still a draft; finish it"))
        #expect(!outcome.chat.contains { $0.contains("Read the review on its task page before merging") })
        #expect(try String(contentsOfFile: outcome.repo.root + "/result.txt", encoding: .utf8) == "worker 1\nworker 2\nworker 3\n")
    }

    /// The fixer reports what it did about each issue, by ID; the follow-up review is shown that checklist, checks each
    /// claim and rules on each issue; the chat says which issues are done.
    @Test func theReviewerRulesOnEachIssueAgainstTheFixersChecklist() async throws {
        let outcome = try await run(approveFollowUp: false, flags: ["rule-fixed", "resolve"])
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.chat)")
        #expect(outcome.file("review-prompt-1.txt").contains("rulings (empty: this is a first review)"))
        let fixPrompt = outcome.file("worker-prompt-2.txt")
        #expect(fixPrompt.contains("- I1: result.txt: still a draft; finish it") && fixPrompt.contains(#"give "resolutions""#), "\(fixPrompt)")
        let followUp = outcome.file("review-prompt-2.txt")
        #expect(followUp.contains("I1: result.txt: still a draft; finish it"))
        #expect(followUp.contains("WHAT THE AGENT SAYS IT DID") && followUp.contains("- I1 fixed: tests: result.txt has two lines now"), "\(followUp)")
        #expect(task.report?.resolutions?.map(\.issue) == ["I1"])
        #expect(task.review?.rulings == [IssueRuling(issue: "I1", status: .fixed, note: "two lines now")])
        #expect(task.review?.verdict == .approve && task.answering == nil)
        #expect(outcome.chat.contains { $0.contains("checked the fix issue by issue: I1 fixed.") }, "\(outcome.chat)")
    }

    /// Orbit's T18: the fix for a review failed a check. The next attempt started over and was reviewed afresh: the ten
    /// issues it had been fixing were lost and the new review found new ones. Now the failed fix is repaired, still
    /// answering the review, and the review after it is that review's follow-up.
    @Test func aFixThatFailsItsChecksIsRepairedAndStillAnswersTheReview() async throws {
        // Escalation off: the repair stays with Claude Code (the scripted Codex only reviews).
        let outcome = try await run(approveFollowUp: false, flags: ["rule-fixed", "resolve", "fail-fix"],
                                    verification: #"if [ -e '__BASE__/fail-fix' ] && [ "$(tail -n 1 result.txt 2>/dev/null)" = 'worker 2' ]; then exit 1; fi"#,
                                    escalate: false, setup: "sleep 0.5")
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(task.failureReason ?? "") \(outcome.chat)")
        #expect((task.attempts ?? []).map(\.outcome) == [.changesRequested, .failed, .passed], "\(task.attempts ?? [])")
        // The failed fix was repaired, not redone: every run built on the one before.
        #expect(try String(contentsOfFile: outcome.repo.root + "/result.txt", encoding: .utf8) == "worker 1\nworker 2\nworker 3\n")
        // The repair was told the check that failed and the review it was still answering.
        let repair = outcome.file("worker-prompt-3.txt")
        #expect(repair.contains("was fixing what a reviewer") && repair.contains("- I1: result.txt: still a draft; finish it"), "\(repair)")
        #expect(repair.contains("Verification command \"written\" failed"))
        // Codex read the failed fix before the repair, with the review it was answering, and the repair starts from both.
        #expect(outcome.file("diagnosis-prompt.txt").contains("- I1: result.txt: still a draft; finish it"))
        // It read the failed fix itself, back in the worktree, never the commit under it while setup ran.
        #expect(outcome.file("diagnosis-prompt.txt").contains("holding the failed attempt's work"))
        #expect(outcome.file("diagnosis-saw.txt") == "worker 1\nworker 2\n")
        #expect(repair.contains("DIAGNOSIS BEFORE THIS ATTEMPT:") && repair.contains("Root cause: result.txt: its last line is worker 2."))
        #expect(task.diagnosis?.attempt == 2)
        // Two reviews in all: the first, and its follow-up after the repair, measured from the version it read.
        #expect(outcome.file("review-count").trimmingCharacters(in: .whitespacesAndNewlines) == "2")
        let followUp = outcome.file("review-prompt-2.txt")
        #expect(followUp.contains("FOLLOW-UP REVIEW (round 1 of 2)") && followUp.contains("I1: result.txt: still a draft"))
        #expect(followUp.contains("+worker 2") && followUp.contains("+worker 3"))
        #expect(outcome.chat.contains { $0.contains("finishing what the review asked for") }, "\(outcome.chat)")
        #expect(task.answering == nil && task.review?.verdict == .approve)
    }

    /// An issue the follow-up rules not fixed keeps its ID and says what is still wrong, round after round. It merges as it
    /// is after the rounds (Merge when checks pass), and the check of the finished plan reads it again: still real, it
    /// is a gap for a follow-up plan.
    @Test func anIssueStillOpenAfterTheRoundsReachesTheCheckOfTheFinishedPlan() async throws {
        let outcome = try await run(approveFollowUp: false, mergeOnPass: true, flags: ["still-open", "concern-real"], checkResults: true)
        defer { outcome.repo.cleanUp() }
        let task = outcome.task
        #expect(task.status == .merged, "\(task.status) \(outcome.chat)")
        // "approve" with an earlier issue ruled not fixed still asks for changes.
        #expect(task.review?.verdict == .requestChanges && task.review?.tracked.map(\.id) == ["I1"])
        #expect(task.review?.tracked.first?.stillWrong == "still one line")
        #expect(outcome.file("worker-prompt-3.txt").contains("Still wrong after the fix: still one line"))
        #expect(outcome.chat.contains { $0.contains("checked the fix issue by issue: I1 still open.") }, "\(outcome.chat)")
        #expect(outcome.chat.contains { $0.contains("the check at the end of the plan reads them again") }, "\(outcome.chat)")
        let check = outcome.file("result-check-prompt.txt")
        #expect(check.contains("OPEN REVIEW CONCERNS") && check.contains("T1 I1: result.txt: still a draft; finish it"), "\(check)")
        #expect(outcome.plan?.resultCheck?.passed == false && outcome.plan?.resultCheck?.issues == ["T1 I1: result.txt is still a draft"])
        #expect(outcome.chat.contains { $0.contains("found 1 gap") }, "\(outcome.chat)")
    }

    /// With nothing left open, the check of the finished plan isn't given any concerns to read.
    @Test func aPlanWithNothingLeftOpenGivesTheFinalCheckNoConcerns() async throws {
        let outcome = try await run(approveFollowUp: true, checkResults: true)
        defer { outcome.repo.cleanUp() }
        #expect(outcome.task.status == .merged)
        let check = outcome.file("result-check-prompt.txt")
        #expect(check.contains("You are checking finished work") && !check.contains("OPEN REVIEW CONCERNS"), "\(check)")
        #expect(outcome.plan?.resultCheck?.passed == true)
    }
}

import Foundation
import Testing
@testable import PlatformKit

/// How the two AIs work as one team: reviews that say how to see each problem fail, follow-up reviews that converge
/// instead of finding something new every round, the reviewer's brief before the work, and retries that wait their turn.
@Suite struct TeamworkTests {
    @Test func aReviewSaysHowToSeeEachProblemFail() throws {
        let json = #"""
        {"verdict":"request_changes","summary":"One race.","issues":[
          {"problem":"backend/devices/simulator.py:577: the endpoint loop exits while the microphone is still closing; await its close first.",
           "reproduce":"drop_link() then reconnect within 50 ms: two microphones are open; there should be one.",
           "origin":"new","breaksCriterion":true},
          {"problem":"README.md: the run command is out of date.","reproduce":"","origin":"new","breaksCriterion":false}],
         "followUps":["Log reconnects."]}
        """#
        let review = try ReviewValidator.validate(json)
        #expect(review.verdict == .requestChanges)
        #expect(review.items.count == 2)
        #expect(review.items[0].reproduce?.contains("two microphones") == true)
        #expect(review.items[1].reproduce == nil)
        // What the task records and the next attempt reads: the problem, then how to reproduce it.
        #expect(review.issues[0].hasPrefix("backend/devices/simulator.py:577") && review.issues[0].contains("\nReproduce: drop_link()"))
        #expect(review.issues[1] == "README.md: the run command is out of date.")

        let schema = String(decoding: Schemas.review(), as: UTF8.self)
        for key in ["\"reproduce\"", "\"origin\"", "\"breaksCriterion\"", "\"unfixed\"", "\"regression\""] { #expect(schema.contains(key)) }
        // Strict: an unknown origin is rejected, as is an unknown key.
        #expect(throws: ValidationError.self) {
            try ReviewValidator.validate(#"{"verdict":"approve","summary":"s","issues":[{"problem":"p","reproduce":"","origin":"maybe","breaksCriterion":false}],"followUps":[]}"#)
        }
        #expect(throws: ValidationError.self) {
            try ReviewValidator.validate(#"{"verdict":"approve","summary":"s","issues":[{"problem":"p","severity":"high"}],"followUps":[]}"#)
        }
        // Reviews in the older plain-text form still validate; they say nothing about where an issue came from.
        let older = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":["a.py: wrong"],"followUps":[]}"#)
        #expect(older.issues == ["a.py: wrong"] && older.items.first?.origin == nil)
    }

    /// Orbit's T6 went back three times, each review finding a different problem in code the one before had read.
    @Test func aFollowUpReviewHoldsTheChangeOnlyForWhatTheFixLeftOrBroke() throws {
        let json = #"""
        {"verdict":"request_changes","summary":"Round 1's race is fixed; the fix leaks a task; two other thoughts.","issues":[
          {"problem":"simulator.py:657: mic-off clears the tracked task before it finishes.","reproduce":"mic off, then on: the old task is still running.","origin":"regression","breaksCriterion":false},
          {"problem":"simulator.py:600: the earlier timeout is still unbounded.","reproduce":"","origin":"unfixed","breaksCriterion":false},
          {"problem":"simulator.py:120: frames could arrive out of order.","reproduce":"","origin":"new","breaksCriterion":false},
          {"problem":"protocol/messages.py: the device never reports its battery, which T6 must do.","reproduce":"","origin":"new","breaksCriterion":true}],
         "followUps":["Rename the loop."]}
        """#
        let (review, moved) = try ReviewValidator.validate(json).converging()
        #expect(moved == 1)
        #expect(review.verdict == .requestChanges)
        #expect(review.items.map(\.origin) == [.regression, .unfixed, .new])
        #expect(review.issues.count == 3 && review.issues.allSatisfy { !$0.contains("out of order") })
        #expect(review.followUps.first?.contains("frames could arrive out of order") == true)
        #expect(review.followUps.contains("Rename the loop."))

        // Only new concerns in code already read: it converges, and the change can merge with them noted for later.
        let onlyNew = #"{"verdict":"request_changes","summary":"Fixed; one more idea.","issues":[{"problem":"x.py: could cache this.","reproduce":"","origin":"new","breaksCriterion":false}],"followUps":[]}"#
        let (approved, count) = try ReviewValidator.validate(onlyNew).converging()
        #expect(count == 1 && approved.verdict == .approve && approved.issues.isEmpty && approved.followUps.count == 1)
        // Older plain-text issues are never moved: nothing says they are new.
        let older = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":["a.py: wrong"],"followUps":[]}"#)
        #expect(older.converging().moved == 0 && older.converging().review.verdict == .requestChanges)
    }

    @Test func theReviewerBriefsTheWorkerBeforeItStarts() throws {
        let codex = ModelSelection(provider: .codex, model: "gpt-5.5", effort: "high")
        let notes = try TeamNotes.validate(#"{"approach":"Extend DeviceInterface with an async close.","risks":["simulator.py: reconnect during close"," "],"tests":["drop then reconnect: one mic"]}"#,
                                           by: codex)
        #expect(notes.by == codex && notes.risks == ["simulator.py: reconnect during close"] && notes.tests.count == 1)
        #expect(throws: ValidationError.self) { try TeamNotes.validate(#"{"approach":"","risks":[],"tests":[]}"#, by: codex) }
        #expect(throws: ValidationError.self) { try TeamNotes.validate(#"{"approach":"a","risks":[],"tests":[],"code":"x"}"#, by: codex) }
        let schema = String(decoding: Schemas.teamNotes(), as: UTF8.self)
        #expect(schema.contains("\"approach\"") && schema.contains("\"risks\"") && schema.contains("\"tests\""))
        // Kept with the task, so retries and reviews read the same brief.
        var task = AgentTask(definition: TaskDefinition(id: "T1", title: "t", description: "d", agent: .claude, acceptanceCriteria: ["c"]),
                             planID: UUID())
        task.teamNotes = notes
        let decoded = try JSONDecoder().decode(AgentTask.self, from: JSONEncoder().encode(task))
        #expect(decoded.teamNotes == notes)
    }

    /// Before a retry another AI reads the failure; its answer is read strictly, like every structured answer.
    @Test func aDiagnosisBeforeARetryIsReadStrictly() throws {
        let codex = ModelSelection(provider: .codex)
        let json = #"""
        {"cause":"flaky","summary":"The reconnect test races the session expiry timer.",
         "rootCause":"tests/test_link.py:88 asserts within 50 ms of reconnect; on a busy Mac the timer fires later. Fairly sure.",
         "fix":["Drive the expiry with the fake clock instead of sleeping", " ", "Assert the isolation, not the timing"],
         "evidence":"verify log: AssertionError at test_link.py:88 after 0.051 s"}
        """#
        let diagnosis = try RetryDiagnosis.validate(json, attempt: 2, by: codex)
        #expect(diagnosis.cause == .flaky && diagnosis.cause.label == "a flaky test")
        #expect(diagnosis.attempt == 2 && diagnosis.by == codex)
        #expect(diagnosis.fix == ["Drive the expiry with the fake clock instead of sleeping", "Assert the isolation, not the timing"])
        // Round trip.
        let decoded = try JSONDecoder().decode(RetryDiagnosis.self, from: JSONEncoder().encode(diagnosis))
        #expect(decoded.rootCause == diagnosis.rootCause && decoded.fix == diagnosis.fix)

        // At most six steps, each kept short; long text is cut.
        let long = String(repeating: "x", count: 900)
        let many = #"{"cause":"work","summary":"s","rootCause":"r","fix":["# + (1...9).map { "\"\(long)\($0)\"" }.joined(separator: ",")
            + #"],"evidence":""}"#
        let cut = try RetryDiagnosis.validate(many, attempt: 1, by: codex)
        #expect(cut.fix.count == 6 && cut.fix.allSatisfy { $0.count == 600 })

        // Anything else is refused: an unknown cause, a missing or extra key, a fix that isn't a list.
        for bad in [#"{"cause":"luck","summary":"s","rootCause":"r","fix":[],"evidence":""}"#,
                    #"{"cause":"work","summary":"s","fix":[],"evidence":""}"#,
                    #"{"cause":"work","summary":"s","rootCause":"r","fix":[],"evidence":"","next":"retry"}"#,
                    #"{"cause":"work","summary":"s","rootCause":"r","fix":"rewrite it","evidence":""}"#,
                    #"{"cause":"work","summary":"","rootCause":"r","fix":[],"evidence":""}"#] {
            #expect(throws: ValidationError.self) { try RetryDiagnosis.validate(bad, attempt: 1, by: codex) }
        }
        // The setting is on unless turned off, and an older config without it still loads with it on.
        #expect(Autopilot().diagnosesRetries)
        let old = try JSONDecoder().decode(Autopilot.self, from: Data(#"{"retries":2,"escalate":true,"crossReview":true,"learn":true}"#.utf8))
        #expect(old.diagnosesRetries)
        #expect(!String(decoding: try JSONEncoder().encode(Autopilot()), as: UTF8.self).contains("diagnoseRetries"))
    }

    @Test func aTaskWaitingOutItsBackoffDoesntTakeALane() {
        let plan = UUID()
        func task(_ id: String, changes: [String]) -> AgentTask {
            AgentTask(definition: TaskDefinition(id: id, title: id, description: "d", agent: .claude, acceptanceCriteria: ["c"],
                                                 dependsOn: [], changes: changes), planID: plan)
        }
        var waiting = task("T1", changes: ["a.py"])
        waiting.attempt = 1
        waiting.retryAfter = Date().addingTimeInterval(120)
        let other = task("T2", changes: ["b.py"])
        #expect(PlanLanes.startable([waiting, other], lanes: 3, running: 0).map(\.definition.id) == ["T2"])
        #expect(PlanLanes.startable([waiting, other], lanes: 3, running: 0, now: Date().addingTimeInterval(121)).map(\.definition.id) == ["T1", "T2"])
        #expect(PlanLanes.startable([waiting], lanes: 1, running: 0).isEmpty)
        // In a plan from an older version every task needs the ones before it: a task waiting out its backoff still counts.
        var older = waiting
        older.definition.dependsOn = nil
        var next = other
        next.definition.dependsOn = nil
        #expect(PlanLanes.startable([older, next], lanes: 3, running: 0).isEmpty)
    }

    /// Orbit's T18 went back with ten issues and its fix was reviewed afresh, so nobody could tell which of the ten were
    /// done. Issues keep their IDs across rounds; the follow-up review rules on each by ID, and what it raises is numbered
    /// after every ID used before.
    @Test func reviewIssuesKeepTheirIDsAndTheFollowUpRulesOnEach() throws {
        let codex = ModelSelection(provider: .codex)
        let first = try ReviewValidator.validate(#"""
        {"verdict":"request_changes","summary":"Three problems.","issues":[
          {"problem":"a.py:1: wrong default.","reproduce":"call f(): 0; should be 1","origin":"new","breaksCriterion":true},
          {"problem":"b.py:2: unclosed file.","reproduce":"","origin":"new","breaksCriterion":false},
          {"problem":"c.py:3: off by one.","reproduce":"","origin":"new","breaksCriterion":false}],
         "followUps":[],"rulings":[]}
        """#).recorded(by: codex, following: nil)
        #expect(first.tracked.map(\.id) == ["I1", "I2", "I3"])
        #expect(first.issues[0].hasPrefix("I1: a.py:1: wrong default.") && first.issues[0].contains("\nReproduce: call f()"))
        #expect(first.verdict == .requestChanges && first.rulings == nil && first.lastIssueNumber == 3)

        // The follow-up: I1 fixed, I2 still open, I3 withdrawn (the fixer disputed it), one regression from the fix, and a
        // ruling on an ID the earlier review never had, which is dropped. IDs come in any spelling.
        let follow = try ReviewValidator.validate(#"""
        {"verdict":"approve","summary":"Mostly there.","issues":[
          {"problem":"a.py:9: the fix drops the cache.","reproduce":"","origin":"regression","breaksCriterion":false}],
         "followUps":[],"rulings":[
          {"issue":"i1","status":"fixed","note":"test_default passes"},
          {"issue":"#2","status":"not_fixed","note":"still leaks on the error path"},
          {"issue":"3","status":"withdrawn","note":"the context manager closes it"},
          {"issue":"I7","status":"fixed","note":""}]}
        """#)
        #expect(follow.rulings.map(\.issue) == ["I1", "I2", "I3", "I7"])
        let second = follow.recorded(by: codex, following: first)
        #expect(second.tracked.map(\.id) == ["I2", "I4"])
        #expect(second.tracked[0].stillWrong == "still leaks on the error path")
        #expect(second.issues[0].contains("b.py:2: unclosed file.") && second.issues[0].contains("Still wrong after the fix: still leaks"))
        #expect(second.rulings?.map(\.issue) == ["I1", "I2", "I3"])
        // An earlier issue still not fixed holds the change back, whatever the verdict said.
        #expect(second.verdict == .requestChanges)

        // The round after: I2 fixed, I4 not mentioned (taken as fixed); a new problem is numbered after I4.
        let third = try ReviewValidator.validate(#"""
        {"verdict":"request_changes","summary":"One criterion.","issues":[
          {"problem":"d.py: the export is missing.","reproduce":"","origin":"new","breaksCriterion":true}],
         "followUps":[],"rulings":[{"issue":"I2","status":"fixed","note":""}]}
        """#).recorded(by: codex, following: second)
        #expect(third.tracked.map(\.id) == ["I5"] && third.verdict == .requestChanges)

        // Nothing open and nothing raised: approved.
        let done = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"Done.","issues":[],"followUps":[],"rulings":[{"issue":"I5","status":"fixed","note":""}]}"#)
            .recorded(by: codex, following: third)
        #expect(done.verdict == .approve && done.issues.isEmpty && done.lastIssueNumber == 5)

        // An issue fixed without a ruling leaves no trace in the review after, yet its ID is never used again (Codex's
        // example: I1 ruled not fixed, I2 not mentioned; the next round's new issue is I3, not I2).
        let a = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":[{"problem":"p1","reproduce":"","origin":"new","breaksCriterion":false},{"problem":"p2","reproduce":"","origin":"new","breaksCriterion":false}],"followUps":[],"rulings":[]}"#)
            .recorded(by: codex, following: nil)
        let b = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":[],"followUps":[],"rulings":[{"issue":"I1","status":"not_fixed","note":"n"}]}"#)
            .recorded(by: codex, following: a)
        #expect(b.tracked.map(\.id) == ["I1"] && b.lastIssueNumber == 2)
        let c = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":[{"problem":"p3","reproduce":"","origin":"regression","breaksCriterion":false}],"followUps":[],"rulings":[{"issue":"I1","status":"fixed","note":""}]}"#)
            .recorded(by: codex, following: b)
        #expect(c.tracked.map(\.id) == ["I3"])
        // With no review before it (a replay cleared it), the task's own count still holds.
        let d = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":[{"problem":"p4","reproduce":"","origin":"new","breaksCriterion":false}],"followUps":[],"rulings":[]}"#)
            .recorded(by: codex, following: nil, atLeast: 3)
        #expect(d.tracked.map(\.id) == ["I4"] && d.numberedTo == 4)

        // A review from before IDs numbers its issues in order; the re-review of a replay numbers after the review it replaces.
        let older = TaskReview(reviewer: codex, verdict: .requestChanges, summary: "s", issues: ["a.py: wrong", "b.py: wrong"])
        #expect(older.tracked.map(\.id) == ["I1", "I2"] && older.tracked[1].problem == "b.py: wrong")
        let reReview = try ReviewValidator.validate(#"{"verdict":"request_changes","summary":"s","issues":[{"problem":"p","reproduce":"","origin":"new","breaksCriterion":false}],"followUps":[],"rulings":[]}"#)
            .recorded(by: codex, following: nil, numberedAfter: second)
        #expect(reReview.tracked.map(\.id) == ["I5"])

        // Strict about shape: a ruling must be an object with exactly its three keys and a known status.
        #expect(throws: ValidationError.self) {
            try ReviewValidator.validate(#"{"verdict":"approve","summary":"s","issues":[],"followUps":[],"rulings":[{"issue":"I1","status":"maybe","note":""}]}"#)
        }
        #expect(throws: ValidationError.self) {
            try ReviewValidator.validate(#"{"verdict":"approve","summary":"s","issues":[],"followUps":[],"rulings":[{"issue":"I1","status":"fixed"}]}"#)
        }
        let schema = String(decoding: Schemas.review(), as: UTF8.self)
        for key in ["\"rulings\"", "\"not_fixed\"", "\"withdrawn\""] { #expect(schema.contains(key)) }
    }

    /// The AI fixing a review says what it did about each issue, with evidence: the checklist the follow-up checks. A
    /// checklist it gets wrong never costs the attempt.
    @Test func aFixReportsWhatItDidAboutEachIssue() throws {
        let report = try ReportValidator.validate(#"""
        {"summary":"Fixed the review.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[],"resolutions":[
          {"issue":"I1","status":"fixed","evidence":"test_default failed before and passes now; a.py:1"},
          {"issue":"i3","status":"disputed","evidence":"the with-block closes the file (b.py:2)"},
          {"issue":"I1","status":"not_fixed","evidence":"a duplicate is dropped"},
          {"issue":"later","status":"fixed","evidence":"no such ID"},
          {"issue":"I4","status":"half","evidence":"no such status"},
          "not an object"]}
        """#)
        #expect(report.resolutions?.map(\.issue) == ["I1", "I3"])
        #expect(report.resolutions?.map(\.status) == [.fixed, .disputed])
        // Reports in the older four-key form still validate, without a checklist.
        let older = try ReportValidator.validate(#"{"summary":"s","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}"#)
        #expect(older.resolutions == nil)
        let schema = String(decoding: Schemas.taskReport(), as: UTF8.self)
        for key in ["\"resolutions\"", "\"evidence\"", "\"disputed\"", "\"not_fixed\""] { #expect(schema.contains(key)) }
    }

    /// What Kimi Code found reading a change: strict JSON, except that one Markdown fence is taken off, since a chat CLI
    /// has no schema option. Text around it is still rejected.
    @Test func aSecondReadIsReadStrictlyAfterOneFence() throws {
        let kimi = ModelSelection(provider: .kimi)
        let plain = try SecondRead.validate(#"{"summary":" Adds a line. ","concerns":["a.py: wrong", "  ", "b.py: off by one"]}"#, by: kimi)
        #expect(plain.summary == "Adds a line." && plain.concerns == ["a.py: wrong", "b.py: off by one"] && plain.by == kimi)
        let fenced = try SecondRead.validate("```json\n{\"summary\":\"Fine.\",\"concerns\":[]}\n```", by: kimi)
        #expect(fenced.summary == "Fine." && fenced.concerns.isEmpty)
        let bare = try SecondRead.validate("```\n{\"summary\":\"Fine.\",\"concerns\":[]}\n```", by: kimi)
        #expect(bare.summary == "Fine.")
        let many = try SecondRead.validate(#"{"summary":"s","concerns":[\#((1...12).map { "\"c\($0)\"" }.joined(separator: ","))]}"#, by: kimi)
        #expect(many.concerns.count == 8)
        for bad in ["Looks fine to me.", "Here it is: {\"summary\":\"s\",\"concerns\":[]}", #"{"summary":"","concerns":[]}"#,
                    #"{"summary":"s","concerns":"none"}"#, #"{"summary":"s","concerns":[],"verdict":"approve"}"#, #"{"summary":"s"}"#,
                    // A concern that isn't a string makes the read invalid; it never turns into "no concerns".
                    #"{"summary":"s","concerns":[{"file":"a.swift","problem":"bug"}]}"#, #"{"summary":"s","concerns":["a.py: x", 3]}"#] {
            #expect(throws: ValidationError.self, "\(bad)") { try SecondRead.validate(bad, by: kimi) }
        }
    }

    /// The second read is on unless turned off, also for a config saved before it existed.
    @Test func theSecondReadIsOnUnlessTurnedOff() throws {
        let saved = try JSONDecoder().decode(Autopilot.self, from: Data(#"{"retries":2,"escalate":true,"crossReview":true,"learn":true}"#.utf8))
        #expect(saved.secondReads && saved.secondRead == nil)
        var off = saved
        off.secondReads = false
        let again = try JSONDecoder().decode(Autopilot.self, from: JSONEncoder().encode(off))
        #expect(!again.secondReads)
    }
}

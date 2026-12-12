import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

@Suite struct QuotaTests {
    let now = Date(timeIntervalSince1970: 1_796_280_000)

    @Test func claudeRateLimitEventsBecomeQuotaWindows() throws {
        let line = #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1796290200,"rateLimitType":"five_hour","unifiedWindows":{"five_hour":{"utilization":0.55,"resetsAt":1796290200,"status":"allowed"},"seven_day":{"utilization":0.28,"resetsAt":1796652000,"status":"allowed"}}}}"#
        var normalizer = ClaudeNormalizer()
        #expect(normalizer.consume(line: line).isEmpty)
        let quota = try #require(normalizer.summary.quota)
        #expect(quota.provider == .claude)
        #expect(quota.windows.map(\.name) == ["five_hour", "seven_day"])
        #expect(quota.pressure(at: now) == 0.55)
        #expect(quota.summary(at: now) == "5-hour 55% · weekly 28%")
        #expect(!quota.isLimited(at: now))

        let refused = ClaudeNormalizer.parseQuota(["status": "rejected", "resetsAt": 1_796_290_200], now: now)
        #expect(refused.isLimited(at: now))
        #expect(refused.pressure(at: now) == 1)
    }

    @Test func windowsThatResetNoLongerCount() {
        let quota = ProviderQuota(provider: .claude, windows: [
            QuotaWindow(name: "five_hour", utilization: 0.97, resetsAt: now.addingTimeInterval(-60)),
            QuotaWindow(name: "seven_day", utilization: 0.4, resetsAt: now.addingTimeInterval(86_400)),
        ], source: "test")
        #expect(quota.pressure(at: now) == 0.4)
        #expect(quota.tightest(at: now)?.name == "seven_day")
    }

    @Test func limitErrorsAreRecognisedWithTheirResetTime() throws {
        let claude = try #require(QuotaPolicy.limitHit(in: "Claude AI usage limit reached|1796290200", now: now))
        #expect(claude == Date(timeIntervalSince1970: 1_796_290_200))
        let codex = try #require(QuotaPolicy.limitHit(in: "You've hit your usage limit. Upgrade to Pro, or try again in 2 hours 5 minutes.", now: now))
        #expect(codex == now.addingTimeInterval(2 * 3_600 + 5 * 60))
        let unknown = try #require(QuotaPolicy.limitHit(in: "error: rate_limit_exceeded", now: now))
        #expect(unknown == now.addingTimeInterval(30 * 60))
        #expect(QuotaPolicy.limitHit(in: "The tests failed: expected 3, got 4", now: now) == nil)
        #expect(QuotaPolicy.limitHit(in: nil, now: now) == nil)
    }

    /// What the CLIs printed when Orbit ran out at 7:13 PM (now is 1:40 AM in New York, 6:40 AM UTC).
    @Test func limitMessagesWithAClockTimeAreReadToTheMinute() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        // Claude Code names the window and its own time zone, whatever the Mac's is.
        let claude = "You've hit your 5-hour limit · resets 9:10pm (America/New_York) · out of usage credits"
        #expect(QuotaPolicy.limitHit(in: claude, now: now, timeZone: utc) == Date(timeIntervalSince1970: 1_796_350_200))
        // Codex gives a clock time in the Mac's own zone.
        let codex = "You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit https://chatgpt.com/settings/usage to purchase more credits or try again at 9:33 PM."
        #expect(QuotaPolicy.limitHit(in: codex, now: now, timeZone: utc) == Date(timeIntervalSince1970: 1_796_333_580))
        // Past midnight: tomorrow's 12:30 AM.
        #expect(QuotaPolicy.limitHit(in: "You've hit your weekly limit · resets 12:30am", now: now, timeZone: utc)
                == Date(timeIntervalSince1970: 1_796_344_200))
        #expect(QuotaPolicy.limitHit(in: "You've hit your Opus limit · resets in 3 days", now: now, timeZone: utc)
                == now.addingTimeInterval(3 * 86_400))
        // A limit without a reset it can read: half an hour. An hour alone isn't a clock time.
        #expect(QuotaPolicy.limitHit(in: "You've hit your Opus limit · resets 3", now: now, timeZone: utc) == now.addingTimeInterval(30 * 60))
        #expect(QuotaPolicy.limitHit(in: "Out of usage credits.", now: now) == now.addingTimeInterval(30 * 60))
        #expect(QuotaPolicy.limitHit(in: "error: expected 9:10pm, got 9:11pm", now: now) == nil)
        // A zone named by its abbreviation counts too, whatever the Mac's own zone is.
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        #expect(QuotaPolicy.limitHit(in: "You've hit your 5-hour limit · resets 9:10pm (UTC)", now: now, timeZone: newYork)
                == Date(timeIntervalSince1970: 1_796_332_200))
        // Refused inside the very minute it names: the end of that minute, not tomorrow.
        #expect(QuotaPolicy.limitHit(in: "You've hit your usage limit. Try again at 6:40 AM.", now: now.addingTimeInterval(10), timeZone: utc)
                == now.addingTimeInterval(60))
    }

    /// Claude Code says it refused the run in its own `rate_limit_event`; that counts whatever the error's wording.
    @Test func aRunTheCLIRefusedIsALimitHitWhateverItsWording() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("quota-refused-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let now = Date()
        let engine = Engine(supportDirectory: support)
        let refused = ClaudeNormalizer.parseQuota(["status": "rejected", "resetsAt": Int(now.timeIntervalSince1970) + 3_600], now: now)
        var hit = AgentResult(runID: UUID(), exitCode: 1, signal: nil, outcome: .error, startedAt: now, finishedAt: now,
                              error: "Something new the CLI says when you're out")
        hit.quota = refused
        #expect(await engine.hitQuotaLimit(hit, now: now))
        await engine.observeQuota(hit, provider: .claude, now: now)
        // The CLI's own reset time, not the half hour a message without one gets.
        #expect(await engine.limitEnds(.claude, now: now) == refused.limitedUntil)
        var other = hit
        other.quota = nil
        other.error = "The tests failed"
        #expect(await !engine.hitQuotaLimit(other, now: now))
    }

    @Test func workMovesOnlyWhenAnAIIsAboutToRunOut() {
        func quota(_ provider: AgentProvider, _ used: Double) -> ProviderQuota {
            ProviderQuota(provider: provider, windows: [QuotaWindow(name: "five_hour", utilization: used,
                                                                     resetsAt: now.addingTimeInterval(3_600))], source: "test")
        }
        #expect(QuotaPolicy.divertReason(quota(.claude, 0.89), to: quota(.codex, 0.1), otherName: "Codex", now: now) == nil)
        let reason = QuotaPolicy.divertReason(quota(.claude, 0.93), to: quota(.codex, 0.1), otherName: "Codex", now: now)
        #expect(reason?.contains("5-hour limit is 93% used") == true)
        #expect(reason?.contains("Codex takes it") == true)
        // Both nearly out: moving gains nothing, so the route's own pick stays.
        #expect(QuotaPolicy.divertReason(quota(.claude, 0.95), to: quota(.codex, 0.92), otherName: "Codex", now: now) == nil)
        // Unknown quota on the other side is not a reason to stay.
        #expect(QuotaPolicy.divertReason(quota(.claude, 0.95), to: nil, otherName: "Codex", now: now) != nil)
    }

    @Test func aRunsShareOfEachWindowComesFromTheReadingsBeforeAndAfter() {
        let resets = now.addingTimeInterval(3_600)
        func reading(_ fiveHour: Double, _ weekly: Double, at time: Date, fiveHourResets: Date? = nil) -> ProviderQuota {
            ProviderQuota(provider: .claude, windows: [QuotaWindow(name: "five_hour", utilization: fiveHour, resetsAt: fiveHourResets ?? resets),
                                                       QuotaWindow(name: "seven_day", utilization: weekly, resetsAt: now.addingTimeInterval(86_400))],
                          observedAt: time, source: "test")
        }
        let before = reading(0.40, 0.70, at: now.addingTimeInterval(-60))
        let after = reading(0.47, 0.71, at: now.addingTimeInterval(900))
        #expect(after.used(since: before, after: now, at: now.addingTimeInterval(900)) == ["five_hour": 0.07, "seven_day": 0.01])
        // The same reading again (the run reported nothing new) measures nothing.
        #expect(before.used(since: before, after: now, at: now) == nil)
        // A reading from long before the run would count other use too.
        #expect(after.used(since: reading(0.2, 0.6, at: now.addingTimeInterval(-3_600)), after: now, at: now) == nil)
        // A window that reset in between isn't compared; the weekly one still is.
        let reset = reading(0.05, 0.72, at: now.addingTimeInterval(900), fiveHourResets: now.addingTimeInterval(18_000))
        #expect(reset.used(since: before, after: now, at: now.addingTimeInterval(900)) == ["seven_day": 0.02])
        // A refusal isn't a measurement.
        var refused = after
        refused.limitedUntil = now.addingTimeInterval(3_600)
        #expect(refused.used(since: before, after: now, at: now.addingTimeInterval(900)) == nil)
        // Projected: the fullest window once one more task takes its typical share.
        #expect(abs(before.projected(adding: ["five_hour": 0.1, "seven_day": 0.01], at: now) - 0.71) < 0.0001)
        #expect(abs(before.projected(adding: ["five_hour": 0.35], at: now) - 0.75) < 0.0001)
        #expect(refused.projected(adding: [:], at: now) == 1)
    }

    @Test func whatATaskTypicallyTakesIsTheMedianOfItsNewestMeasurements() {
        #expect(QuotaPolicy.typicalUse([["five_hour": 0.08], ["five_hour": 0.30], ["five_hour": 0.09, "seven_day": 0.01]])
                == ["five_hour": 0.09])   // one weekly reading isn't enough
        #expect(QuotaPolicy.typicalUse([["five_hour": 0.04], ["five_hour": 0.06]]) == ["five_hour": 0.05])
        #expect(QuotaPolicy.typicalUse([["five_hour": 0.04]]).isEmpty)
        // Only the newest count: older tasks (here the big ones) fall out.
        let samples = Array(repeating: ["five_hour": 0.02], count: 9) + Array(repeating: ["five_hour": 0.5], count: 9)
        #expect(QuotaPolicy.typicalUse(samples) == ["five_hour": 0.02])
    }

    @Test func aTaskMovesWhenItsAIWouldRunOutBeforeItIsDone() {
        func quota(_ provider: AgentProvider, _ used: Double, limited: Bool = false) -> ProviderQuota {
            ProviderQuota(provider: provider, windows: [QuotaWindow(name: "five_hour", utilization: used, resetsAt: now.addingTimeInterval(3_600))],
                          limitedUntil: limited ? now.addingTimeInterval(3_600) : nil, source: "test")
        }
        let typical = ["five_hour": 0.09]
        // 82% used plus about 9% a task: it would pass 90% partway, so Codex takes it.
        let reason = QuotaPolicy.startReason(quota(.claude, 0.82), typical: typical, to: quota(.codex, 0.2), otherTypical: [:],
                                             otherName: "Codex", now: now)
        #expect(reason?.contains("5-hour limit is 82% used") == true && reason?.contains("a task here takes about 9% of it") == true, "\(String(describing: reason))")
        #expect(reason?.contains("Codex takes it so it isn't cut off partway") == true)
        // 75% plus 9% fits: it stays.
        #expect(QuotaPolicy.startReason(quota(.claude, 0.75), typical: typical, to: quota(.codex, 0.2), otherTypical: [:], otherName: "Codex", now: now) == nil)
        // The other would run out as well: nothing to gain.
        #expect(QuotaPolicy.startReason(quota(.claude, 0.82), typical: typical, to: quota(.codex, 0.85), otherTypical: ["five_hour": 0.1],
                                        otherName: "Codex", now: now) == nil)
        // At its limit it moves even to an AI that is nearly out (the run would only be refused), but not to one that is out.
        #expect(QuotaPolicy.startReason(quota(.claude, 1, limited: true), typical: [:], to: quota(.codex, 0.95), otherTypical: [:],
                                        otherName: "Codex", now: now)?.contains("reached its usage limit") == true)
        #expect(QuotaPolicy.startReason(quota(.claude, 1, limited: true), typical: [:], to: quota(.codex, 1, limited: true), otherTypical: [:],
                                        otherName: "Codex", now: now) == nil)
        // An AI you picked moves only at its limit.
        #expect(QuotaPolicy.startReason(quota(.claude, 0.97), typical: typical, to: quota(.codex, 0.2), otherTypical: [:], otherName: "Codex",
                                        onlyAtLimit: true, now: now) == nil)
        #expect(QuotaPolicy.startReason(quota(.claude, 1, limited: true), typical: typical, to: quota(.codex, 0.2), otherTypical: [:], otherName: "Codex",
                                        onlyAtLimit: true, now: now) != nil)
    }

    @Test func codexSessionRateLimitsAreRead() throws {
        let line = #"{"timestamp":"2026-12-03T08:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":64.0,"window_minutes":300,"resets_at":1796290200},"secondary":{"used_percent":30.0,"window_minutes":10080,"resets_at":1796652000},"plan_type":"plus"}}}"#
        let quota = try #require(CodexQuotaReader.parse(line: line, observedAt: now, now: now))
        #expect(quota.provider == .codex)
        #expect(quota.windows.map(\.name) == ["five_hour", "seven_day"])
        #expect(quota.pressure(at: now) == 0.64)
        let other = #"{"payload":{"rate_limits":{"limit_id":"premium","primary":null,"secondary":null}}}"#
        #expect(CodexQuotaReader.parse(line: other, observedAt: now, now: now) == nil)
    }

    @Test func codexSessionFilesAreFoundNewestFirst() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("quota-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let day = home.appendingPathComponent(".codex/sessions/2026/12/03")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let line = #"{"payload":{"rate_limits":{"limit_id":"codex","primary":{"used_percent":12.0,"window_minutes":300,"resets_at":4102444800}}}}"#
        try Data(("{\"type\":\"other\"}\n" + line + "\n").utf8).write(to: day.appendingPathComponent("rollout-a.jsonl"))
        let quota = try #require(CodexQuotaReader.latest(home: home.path, now: Date()))
        #expect(quota.windows.first?.utilization == 0.12)
        // Too old to trust.
        #expect(CodexQuotaReader.latest(home: home.path, now: Date().addingTimeInterval(13 * 3_600)) == nil)
    }

    @Test func limitHitsDontCountAsTheModelsFailures() {
        let opus = ModelSelection(provider: .claude, model: "opus", effort: "high")
        let route = WorkRoute(kind: .tests, worker: opus, fallback: ModelSelection(provider: .codex, effort: "high"))
        var tasks: [AgentTask] = []
        for index in 0..<4 {
            var task = AgentTask(definition: TaskDefinition(id: "T\(index + 1)", title: "t", description: "d", agent: .claude,
                                                            acceptanceCriteria: ["c"], kind: .tests), planID: UUID())
            var limited = TaskAttempt(number: 1, worker: opus, outcome: .failed)
            limited.quotaLimited = true
            task.attempts = [limited, TaskAttempt(number: 2, worker: opus, outcome: .passed)]
            tasks.append(task)
        }
        // Only quota hits on the first try: the record doesn't move the work.
        let choice = LearnedRouting.choose(route: route, kind: .tests, tasks: tasks, isUsable: { _ in true }, describe: { $0.provider.displayName })
        #expect(choice.selection == opus)
        #expect(choice.reason == nil)
        let records = TrackRecords.compute(tasks)
        #expect(records[TrackRecords.key(ModelSelection(provider: .claude, model: "opus"))]?.attempts == 4)
        #expect(Engine.uncountedAttempts(tasks[0]) == 1)
    }

    @Test func plannersPointWorkersAtTheFilesToStartWith() throws {
        let json = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"t","description":"d","agent":"claude","kind":"tests","dependsOn":[],"startHere":["Sources/App/Engine.swift","/etc/passwd","../outside.txt",""],"acceptanceCriteria":["c"]}]}"#
        let plan = try PlanValidator.validate(json, allowedAgents: ["claude"])
        #expect(plan.tasks[0].startHere == ["Sources/App/Engine.swift"])
        let schema = String(data: Schemas.taskPlan(agents: ["claude"]), encoding: .utf8) ?? ""
        #expect(schema.contains("startHere"))
        let older = #"{"version":1,"goal":"g","tasks":[{"id":"T1","title":"t","description":"d","agent":"claude","acceptanceCriteria":["c"]}]}"#
        #expect(try PlanValidator.validate(older, allowedAgents: ["claude"]).tasks[0].startHere == nil)

        let ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        let task = AgentTask(definition: plan.tasks[0], planID: UUID())
        let prompt = try Prompts.worker(task: task, ledger: ledger, worktree: "/w", baseCommit: "abc", retryContext: nil)
        #expect(prompt.contains("start there rather than surveying the whole repository"))
        #expect(prompt.contains("- Sources/App/Engine.swift"))
        #expect(!prompt.contains("expects this task to create or change"))
        // What the task will change, so it keeps to it while other tasks change other files.
        var changing = task
        changing.definition.changes = ["Sources/App/Engine.swift", "Tests/AppTests"]
        let told = try Prompts.worker(task: changing, ledger: ledger, worktree: "/w", baseCommit: "abc", retryContext: nil)
        #expect(told.contains("expects this task to create or change") && told.contains("- Tests/AppTests"))
        // The planner is asked for it, and for shared edits to go in one early task.
        let planner = try Prompts.planner(request: "r", ledger: ledger, conversation: [], agents: [])
        #expect(planner.contains("list in changes the files it will create or change") && planner.contains("one early task"))
    }

    @Test func readingsThatStillMeanSomethingSurviveARelaunch() {
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let reading = ProviderQuota(provider: .claude, windows: [
            QuotaWindow(name: "five_hour", utilization: 0.95, resetsAt: now.addingTimeInterval(-60)),      // already reset
            QuotaWindow(name: "seven_day", utilization: 0.40, resetsAt: now.addingTimeInterval(86_400)),   // still running
            QuotaWindow(name: "other", utilization: 0.70),                                                 // reset time unknown
        ], limitedUntil: now.addingTimeInterval(600), observedAt: now.addingTimeInterval(-3_600), source: "Claude Code")
        let kept = reading.carriedOver(at: now)
        #expect(kept?.windows.map(\.name) == ["seven_day", "other"])
        #expect(kept?.isLimited(at: now) == true)
        // Six hours later the unknown window is no longer trusted, and the limit has lifted.
        let later = now.addingTimeInterval(5 * 3_600)
        #expect(reading.carriedOver(at: later)?.windows.map(\.name) == ["seven_day"])
        #expect(reading.carriedOver(at: later)?.limitedUntil == nil)
        // Nothing left: dropped.
        #expect(ProviderQuota(provider: .codex, windows: [QuotaWindow(name: "five_hour", utilization: 1, resetsAt: now)],
                              observedAt: now, source: "x").carriedOver(at: now) == nil)
    }

    @Test func aLimitHitIsStillKnownAfterRelaunch() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("quota-relaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let now = Date()
        let first = Engine(supportDirectory: support)
        let hit = AgentResult(runID: UUID(), exitCode: 1, signal: nil, outcome: .error, startedAt: now, finishedAt: now,
                              error: "Claude AI usage limit reached|\(Int(now.addingTimeInterval(3_600).timeIntervalSince1970))")
        await first.observeQuota(hit, provider: .claude, now: now)
        let limited = try #require(await first.quota(.claude, now: now))
        #expect(limited.isLimited(at: now))

        let relaunched = Engine(supportDirectory: support)
        #expect(await relaunched.quota(.claude, now: now) == nil)
        await relaunched.loadQuotas(now: now)
        let carried = try #require(await relaunched.quota(.claude, now: now))
        #expect(carried.isLimited(at: now) && carried.limitedUntil == limited.limitedUntil)
        // Once it has lifted, a later relaunch forgets it.
        let afterwards = Engine(supportDirectory: support)
        await afterwards.loadQuotas(now: now.addingTimeInterval(7_200))
        #expect(await afterwards.quota(.claude, now: now.addingTimeInterval(7_200)) == nil)
    }

    /// Attempts recorded before Platform knew Claude Code's wording kept counting as tries (T18 on Orbit ran out of tries
    /// on three refusals). Read now, an agent failure whose message is a limit refusal doesn't count; nothing else changes.
    @Test func anOldAgentFailureThatWasALimitRefusalNoLongerCountsAsATry() {
        let claude = ModelSelection(provider: .claude)
        var legacy = TaskAttempt(number: 1, worker: claude, outcome: .failed,
                                 note: "The agent failed: You've hit your 5-hour limit · resets 9:10pm (America/New_York) · out of usage credits")
        #expect(legacy.stoppedByUsageLimit && !legacy.countsAgainstWorker)
        legacy.note = nil
        legacy.quotaLimited = true
        #expect(legacy.stoppedByUsageLimit)
        let failedCheck = TaskAttempt(number: 2, worker: claude, outcome: .failed, note: #"Verification failed at "pytest"."#)
        #expect(!failedCheck.stoppedByUsageLimit && failedCheck.countsAgainstWorker)
        let crashed = TaskAttempt(number: 3, worker: claude, outcome: .failed, note: "The agent failed: exit code 1")
        #expect(!crashed.stoppedByUsageLimit && crashed.countsAgainstWorker)
        // A review that quotes a limit message is not a refusal.
        let review = TaskAttempt(number: 4, worker: claude, outcome: .changesRequested,
                                 note: "The relay drops \"You've hit your usage limit\" from the server.")
        #expect(!review.stoppedByUsageLimit)
    }
}

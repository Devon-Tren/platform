import Foundation

// MARK: - Kinds of work

/// What sort of work a task is. The planner labels every task, and routing sends each kind to the
/// AI, model and thinking effort that is best at it.
public enum WorkKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case implementation, architecture, bugfix, refactor, tests, ui, docs, quick

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .implementation: "Feature work"
        case .architecture: "Architecture"
        case .bugfix: "Debugging"
        case .refactor: "Refactor"
        case .tests: "Tests"
        case .ui: "Interface"
        case .docs: "Docs"
        case .quick: "Quick edit"
        }
    }

    /// Also given to the planner, so it labels tasks the same way the user reads them.
    public var detail: String {
        switch self {
        case .implementation: "New features and heavy code generation across several files"
        case .architecture: "System design: module boundaries, data models, APIs, cross-cutting structure"
        case .bugfix: "Finding and fixing a defect: reading failures, tracing the cause"
        case .refactor: "Restructuring existing code without changing what it does"
        case .tests: "Writing or repairing tests and fixtures"
        case .ui: "Views, layout, styling and front-end behaviour"
        case .docs: "README, comments, changelogs and other prose"
        case .quick: "Small mechanical changes: renames, config, one-liners"
        }
    }

    public var symbol: String {
        switch self {
        case .implementation: "hammer"
        case .architecture: "square.stack.3d.up"
        case .bugfix: "ladybug"
        case .refactor: "arrow.triangle.2.circlepath"
        case .tests: "checkmark.seal"
        case .ui: "paintbrush.pointed"
        case .docs: "doc.text"
        case .quick: "bolt"
        }
    }
}

// MARK: - Thinking effort

public enum Effort {
    /// Every level any CLI accepts, lowest first.
    public static let levels = ["low", "medium", "high", "xhigh", "max", "ultra"]

    public static func label(_ effort: String) -> String {
        switch effort {
        case "xhigh": "Extra high"
        default: effort.prefix(1).uppercased() + effort.dropFirst()
        }
    }

    public static func short(_ effort: String) -> String {
        switch effort {
        case "medium": "Med"
        case "xhigh": "XHigh"
        default: label(effort)
        }
    }

    /// `effort` if the model accepts it, else the closest level below (or the lowest).
    public static func clamp(_ effort: String?, to supported: [String]) -> String? {
        guard let effort, !supported.isEmpty else { return nil }
        if supported.contains(effort) { return effort }
        guard let rank = levels.firstIndex(of: effort) else { return nil }
        return supported.last { (levels.firstIndex(of: $0) ?? 0) <= rank } ?? supported.first
    }

    /// One level up for a retry. Stops at "xhigh": max and ultra are for the user to choose.
    public static func raised(_ effort: String?, supported: [String]) -> String? {
        guard !supported.isEmpty else { return nil }
        let current = effort.flatMap { supported.firstIndex(of: $0) } ?? supported.firstIndex(of: "high") ?? 0
        let cap = supported.firstIndex(of: "xhigh") ?? supported.count - 1
        return supported[min(current + 1, max(cap, current))]
    }
}

// MARK: - Routing

/// One row of the routing table: who does this kind of work, and who takes over when they fail.
public struct WorkRoute: Codable, Sendable, Hashable, Identifiable {
    public var kind: WorkKind
    public var worker: ModelSelection
    /// The AI an escalation hands the task to; usually the other provider.
    public var fallback: ModelSelection?
    public var id: WorkKind { kind }

    public init(kind: WorkKind, worker: ModelSelection, fallback: ModelSelection? = nil) {
        self.kind = kind
        self.worker = worker
        self.fallback = fallback
    }
}

public struct WorkRouting: Codable, Sendable, Hashable {
    /// Off: every task runs with the agent the planner picked and the default worker model.
    public var enabled: Bool
    public var routes: [WorkRoute]

    public init(enabled: Bool = true, routes: [WorkRoute] = []) {
        self.enabled = enabled
        self.routes = routes
    }

    public func route(for kind: WorkKind?) -> WorkRoute? {
        guard enabled, let kind else { return nil }
        return routes.first { $0.kind == kind }
    }

    /// Platform's starting point, built from what is installed: heavy code generation to Claude Opus,
    /// architecture and system design to Codex's most capable model at high effort, debugging to
    /// Codex Sol, interface work to Codex Terra, tests and refactors to Sonnet, small work to the fast models. Any other
    /// agent that can take tasks (Kimi Code, Gemini, anything you added) gets the work those two would have had, with its
    /// own default model, and is the other AI of every route when only one of them is installed.
    public static func recommended(agents: [AgentHealth]) -> WorkRouting {
        let usable = agents.filter(\.takesTasks)
        let table: [(WorkKind, [(String, String, String)])] = [
            (.implementation, [("claude", "opus", "high"), ("codex", "gpt-6.2-sol", "high")]),
            (.architecture, [("codex", "gpt-6.2-astra", "xhigh"), ("claude", "fable", "high")]),
            (.bugfix, [("codex", "gpt-6.2-sol", "high"), ("claude", "opus", "high")]),
            (.refactor, [("claude", "sonnet", "high"), ("codex", "gpt-6.2-sol", "medium")]),
            (.tests, [("claude", "sonnet", "medium"), ("codex", "gpt-6.2-sol", "medium")]),
            (.ui, [("codex", "gpt-6.1-terra", "high"), ("claude", "opus", "high")]),
            (.docs, [("claude", "sonnet", "low"), ("codex", "gpt-6-luna", "low")]),
            (.quick, [("claude", "haiku", "low"), ("codex", "gpt-6-luna", "low")]),
        ]
        var routes: [WorkRoute] = []
        for (kind, preferences) in table {
            let choices = preferences.compactMap { pick(provider: $0.0, model: $0.1, effort: $0.2, from: usable) }
            guard let worker = choices.first ?? usable.first.map({ ModelSelection(provider: $0.provider) }) else { continue }
            let fallback = choices.first { $0.provider != worker.provider }
                ?? usable.first { $0.provider != worker.provider }.map { ModelSelection(provider: $0.provider) }
            routes.append(WorkRoute(kind: kind, worker: worker, fallback: fallback))
        }
        return WorkRouting(enabled: true, routes: routes)
    }

    /// The wanted model, or the same family under another version ("…-astra"); nil when neither is offered.
    static func pick(provider: String, model: String, effort: String, from agents: [AgentHealth]) -> ModelSelection? {
        guard let health = agents.first(where: { $0.provider.rawValue == provider }) else { return nil }
        let family = model.split(separator: "-").last.map(String.init) ?? model
        let chosen = health.models.first { $0.id == model }
            ?? health.models.first { $0.id.split(separator: "-").last.map(String.init) == family }
        // A known catalog without that family means the model is not offered here: try the next preference.
        guard chosen != nil || health.models.isEmpty else { return nil }
        let id = chosen?.id ?? model
        let supported = health.efforts(for: id)
        return ModelSelection(provider: health.provider, model: id, effort: supported.isEmpty ? nil : Effort.clamp(effort, to: supported))
    }
}

// MARK: - Autopilot

/// How much the engine does on its own between the user's approvals.
public struct Autopilot: Codable, Sendable, Hashable {
    /// Automatic retries after a failed attempt, each told what went wrong (0 = off).
    public var retries: Int
    /// Raise the thinking effort on the first retry, then hand the task to the route's fallback AI.
    public var escalate: Bool
    /// A second AI (the other provider when there is one) reviews every verified change before it is offered for merge.
    public var crossReview: Bool
    /// Remember what failed and what fixed it, and tell later planners and workers.
    public var learn: Bool
    /// A second AI checks each draft plan before the user sees it, and the planner fixes what it finds. Nil = on.
    public var checkPlans: Bool?
    /// When a plan completes, a second AI compares the merged work with the user's request and drafts a
    /// follow-up plan for anything missing (still for the user to approve). Nil = on.
    public var checkResults: Bool?
    /// Routing follows each AI's record here: a route that keeps failing first time hands the kind of work to
    /// the AI that has been passing it, and work that keeps needing a harder-thinking retry starts there. Nil = on.
    public var learnRouting: Bool?
    /// A retry after failed verification or a review's blocking issues keeps the failed attempt's changes
    /// and fixes what broke, instead of starting over. A repair that fails again starts clean. Nil = on.
    public var repairInPlace: Bool?
    /// New tasks move to the route's other AI when the first is about to hit its subscription limit, and a
    /// limit hit is retried on another AI without using up a retry. Never lowers a model or effort. Nil = on.
    public var balanceQuota: Bool?
    /// When a task fails for good and its diagnosis says the task or plan has to change, the lead drafts a
    /// recovery plan (the failed part done another way, the unfinished tasks carried over) for approval. Nil = on.
    public var draftFixPlans: Bool?
    /// How many tasks of a plan may run at once (1–4). Nil = `PlanLanes.standard`; 1 = one at a time. With more, a task
    /// starts early only when everything it depends on is merged and the files it is expected to change don't overlap
    /// any task in flight; each still runs in its own worktree, and merges stay one at a time, re-verified on the latest HEAD.
    public var parallelTasks: Int?
    /// The AI that will review a task reads the code first and briefs the AI doing it (the approach it would take,
    /// the risks, the tests to write), so the two work to the same picture and the review checks what was agreed.
    /// Read-only, like every reviewer. Needs cross-review. Nil = on.
    public var pairUp: Bool?

    public init(retries: Int = 2, escalate: Bool = true, crossReview: Bool = true, learn: Bool = true,
                checkPlans: Bool? = nil, checkResults: Bool? = nil, learnRouting: Bool? = nil, repairInPlace: Bool? = nil) {
        self.retries = retries
        self.escalate = escalate
        self.crossReview = crossReview
        self.learn = learn
        self.checkPlans = checkPlans
        self.checkResults = checkResults
        self.learnRouting = learnRouting
        self.repairInPlace = repairInPlace
    }

    public var plansChecked: Bool { get { checkPlans ?? true } set { checkPlans = newValue } }
    public var resultsChecked: Bool { get { checkResults ?? true } set { checkResults = newValue } }
    public var routingLearns: Bool { get { learnRouting ?? true } set { learnRouting = newValue } }
    public var repairs: Bool { get { repairInPlace ?? true } set { repairInPlace = newValue } }
    public var balancesQuota: Bool { get { balanceQuota ?? true } set { balanceQuota = newValue } }
    public var fixesFailures: Bool { get { draftFixPlans ?? true } set { draftFixPlans = newValue } }
    /// When lanes sit idle because every queued task waits on unfinished work, the lead and a second AI each read the
    /// code for what the waiting tasks really need; a dependency both say isn't needed is dropped, so the task starts
    /// now. Only ever removes waiting; the tasks themselves don't change. Nil = on.
    public var unblock: Bool?
    /// In a plan that merges as it goes: a change that passes every check merges once its review rounds are used up,
    /// even if the reviewer still has concerns (they are posted and kept with the task), instead of waiting for the
    /// user. Nil = on.
    public var mergeOnPass: Bool?
    /// With more than one lane: a task whose one unfinished dependency has passed its checks starts on top of that
    /// work, without waiting for its review and merge. It merges only after that task has, replayed on what merged
    /// and checked again. Nil = on.
    public var stack: Bool?
    public var pairs: Bool { get { pairUp ?? true } set { pairUp = newValue } }
    public var unblocks: Bool { get { unblock ?? true } set { unblock = newValue } }
    public var mergesOnPass: Bool { get { mergeOnPass ?? true } set { mergeOnPass = newValue } }
    public var stacks: Bool { get { stack ?? true } set { stack = newValue } }
    /// Before a retry after a failed attempt, another AI reads the failure (read-only: the failing check's output, the
    /// failed change, the code) and the retry starts from its diagnosis: the cause and what to change. Nil = on.
    public var diagnoseRetries: Bool?
    public var diagnosesRetries: Bool { get { diagnoseRetries ?? true } set { diagnoseRetries = newValue } }
    /// An AI that can only chat (Kimi Code) reads each change while its checks run, read-only, and the reviewer gets what
    /// it found as leads to check against the code. It never reviews: its notes decide nothing, and nothing waits for
    /// it longer than its time limit. Needs cross-review. Nil = on.
    public var secondRead: Bool?
    public var secondReads: Bool { get { secondRead ?? true } set { secondRead = newValue } }
    /// A task starting for the first time that nobody assigned goes to its route's other AI when the routed one is busy
    /// and the other is free, or has started two more of the plan's tasks (`WorkSharing`). Never to an AI short of room,
    /// never at a lower effort; the AI you pick on a plan card stays. Nil = on.
    public var shareWork: Bool?
    public var sharesWork: Bool { get { shareWork ?? true } set { shareWork = newValue } }
    public var lanes: Int {
        get { min(max(parallelTasks ?? PlanLanes.standard, 1), PlanLanes.maximum) }
        set { parallelTasks = newValue == PlanLanes.standard ? nil : min(max(newValue, 1), PlanLanes.maximum) }
    }
}

public extension ProjectConfig {
    var effectiveAutopilot: Autopilot { autopilot ?? Autopilot() }
}

// MARK: - Attempts, reviews and lessons

public struct TaskAttempt: Codable, Sendable, Hashable {
    public enum Outcome: String, Codable, Sendable {
        case running, passed, failed, cancelled
        case changesRequested = "changes-requested"
    }
    public var number: Int
    public var worker: ModelSelection
    public var startedAt: Date
    public var finishedAt: Date?
    public var outcome: Outcome
    public var note: String?
    /// This attempt continued from the previous one's changes rather than starting over.
    public var repair: Bool?
    /// The AI's subscription limit stopped it: not the model's failure, and it doesn't use up a retry.
    public var quotaLimited: Bool?
    /// The check it failed fails on the commit it started from too: the branch or the command is broken, not the work.
    public var baselineFailed: Bool?
    /// Something outside the work stopped it before it could be judged: not the AI's failure either.
    public var interruption: Interruption?
    /// It reached its time limit before it finished. It counts as a try (the limit is the run's own), but its unfinished
    /// changes were kept and the next attempt continues from them instead of starting over.
    public var outOfTime: Bool?
    /// Platform couldn't build its prompt (the project context didn't fit), so no AI ran: Platform's problem, not the
    /// AI's, and it doesn't use up a try. Read `promptNotBuilt`, which also knows attempts recorded before this flag.
    public var promptFailed: Bool?
    /// Its steps and how long each took, in order (the plan timeline). Nil for attempts made before Platform kept them.
    public var phases: [PhaseTiming]?
    /// How much of each of its AI's usage windows went by while it ran (window name -> share, 0...1), from the CLI's
    /// readings before and after. Other runs of that AI at the same time count too, which is what decides whether
    /// the next task fits (`QuotaPolicy.typicalUse`). Nil when it wasn't measured.
    public var quotaUsed: [String: Double]?

    /// What can stop an attempt before its work is judged. Each is run again by the same AI, continuing its unfinished
    /// work, without using up a retry.
    public enum Interruption: String, Codable, Sendable {
        /// The Mac went to sleep, and setup or the agent failed after it.
        case sleep
        /// Platform quit, crashed or was updated while it ran.
        case restart
        /// The agent's CLI went silent, with nothing of its own running, for longer than its heartbeat allows.
        case stall
        /// A setup command (an install, a download) failed before the agent started: the AI never ran, so it says
        /// nothing about the AI. Run again after a longer wait, since a network or package registry may need time.
        case setup
        /// Work that merged while it ran (parallel lanes) conflicts with its changes: it runs again on top of that work,
        /// with its changes kept and the conflicts marked for it to resolve.
        case conflict
    }

    /// Whether this attempt says anything about the AI that made it (a usage limit, a broken check or an interruption
    /// says nothing).
    public var countsAgainstWorker: Bool { !stoppedByUsageLimit && baselineFailed != true && interruption == nil && !promptNotBuilt }

    /// No AI ran because Platform couldn't build the prompt: flagged when it happened, or, for attempts recorded before
    /// Platform shaped the project context to fit, a failure whose note is the old "over the prompt budget" error.
    public var promptNotBuilt: Bool {
        if promptFailed == true { return true }
        guard outcome == .failed, let note, note.hasPrefix("The project context (") else { return false }
        return note.contains("over the prompt budget")
    }

    /// The AI's usage limit stopped it: flagged when it happened, or, for attempts recorded before Platform knew the CLI's
    /// wording (Claude Code's "You've hit your 5-hour limit"), an agent failure whose message is a limit refusal.
    public var stoppedByUsageLimit: Bool {
        if quotaLimited == true { return true }
        guard outcome == .failed, let note, note.hasPrefix("The agent failed: ") else { return false }
        return QuotaPolicy.limitHit(in: note) != nil
    }

    public init(number: Int, worker: ModelSelection, startedAt: Date = Date(), finishedAt: Date? = nil,
                outcome: Outcome = .running, note: String? = nil, repair: Bool? = nil) {
        self.number = number
        self.worker = worker
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.outcome = outcome
        self.note = note
        self.repair = repair
    }
}

public struct TaskReview: Codable, Sendable, Hashable {
    public enum Verdict: String, Codable, Sendable {
        case approve
        case requestChanges = "request_changes"
    }
    public var reviewer: ModelSelection
    public var verdict: Verdict
    public var summary: String
    /// Blocking problems; a request for changes sends the task back with these. Each starts with its ID ("I2: …").
    public var issues: [String]
    /// Worth doing later (hardening, rare edge cases); recorded with the merge, never blocking.
    public var followUps: [String]?
    public var reviewedAt: Date
    /// The blocking problems with their IDs, in the order of `issues`. Nil in reviews from before IDs.
    public var items: [ReviewIssue]?
    /// A follow-up review's ruling on each issue of the review before it. An earlier issue it doesn't rule on counts
    /// as fixed; one it rules not fixed stays open, under its own ID, in `items`.
    public var rulings: [IssueRuling]?
    /// The candidate it read and the commit that candidate was made on: what a fix for it is measured against.
    public var candidate: String?
    public var base: String?
    /// The highest issue number this review or any before it used (an issue fixed without a ruling leaves no other
    /// trace), so no ID is ever used twice.
    public var numberedTo: Int?

    public init(reviewer: ModelSelection, verdict: Verdict, summary: String, issues: [String], followUps: [String]? = nil,
                reviewedAt: Date = Date(), items: [ReviewIssue]? = nil, rulings: [IssueRuling]? = nil) {
        self.reviewer = reviewer
        self.verdict = verdict
        self.summary = summary
        self.issues = issues
        self.followUps = followUps
        self.reviewedAt = reviewedAt
        self.items = items
        self.rulings = rulings
    }

    /// The blocking issues with their IDs; a review from before IDs numbers them in order.
    public var tracked: [ReviewIssue] {
        items ?? issues.enumerated().map { ReviewIssue(id: "I\($0.offset + 1)", problem: $0.element) }
    }

    /// The highest issue number this review and the rounds before it used: the next round numbers after it.
    public var lastIssueNumber: Int {
        max(numberedTo ?? 0, (tracked.map(\.id) + (rulings ?? []).map(\.issue)).compactMap(ReviewIssue.number).max() ?? 0)
    }
}

/// A blocking issue a review raised. It keeps its ID ("I1", "I2"…) across review rounds while it stays open.
public struct ReviewIssue: Codable, Sendable, Hashable {
    public var id: String
    /// The file (and line), what is wrong and how to fix it.
    public var problem: String
    /// How to see it fail: inputs or steps, what happens and what should.
    public var reproduce: String?
    /// It means an acceptance criterion isn't met.
    public var breaksCriterion: Bool?
    /// What a follow-up review said is still wrong after a fix (it ruled the issue not fixed).
    public var stillWrong: String?

    public init(id: String, problem: String, reproduce: String? = nil, breaksCriterion: Bool? = nil, stillWrong: String? = nil) {
        self.id = id
        self.problem = problem
        self.reproduce = reproduce
        self.breaksCriterion = breaksCriterion
        self.stillWrong = stillWrong
    }

    /// As the review records it and the next attempt reads it.
    public var text: String {
        var text = problem
        if let reproduce { text += "\nReproduce: \(reproduce)" }
        if let stillWrong { text += "\nStill wrong after the fix: \(stillWrong)" }
        return text
    }

    /// The number in an ID: 2 for "I2".
    public static func number(_ id: String) -> Int? {
        id.hasPrefix("I") ? Int(id.dropFirst()) : nil
    }

    /// "I2" from "I2", "i2", "#2" or "2"; nil for anything else.
    public static func normalizedID(_ raw: String) -> String? {
        var text = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        if text.hasPrefix("#") { text = text.dropFirst() }
        if text.hasPrefix("I") { text = text.dropFirst() }
        guard let number = Int(text), number > 0, number < 10_000 else { return nil }
        return "I\(number)"
    }
}

/// A follow-up review's ruling on an issue the review before it raised.
public struct IssueRuling: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case fixed
        case notFixed = "not_fixed"
        /// The AI that wrote the change disputed it, and the reviewer agrees it isn't a problem.
        case withdrawn
    }
    public var issue: String
    public var status: Status
    /// What is still wrong (not fixed), or why it is fixed or withdrawn.
    public var note: String

    public init(issue: String, status: Status, note: String) {
        self.issue = issue
        self.status = status
        self.note = note
    }
}

/// What the AI that will review a task told the AI doing it, before it started (`Autopilot.pairUp`): the two work to the
/// same picture, and the review holds the change to it.
public struct TeamNotes: Codable, Sendable, Hashable {
    public var by: ModelSelection
    public var approach: String
    public var risks: [String]
    /// Tests worth writing: the cases the reviewer will look for.
    public var tests: [String]
    public var writtenAt: Date

    public init(by: ModelSelection, approach: String, risks: [String], tests: [String], writtenAt: Date = Date()) {
        self.by = by
        self.approach = approach
        self.risks = risks
        self.tests = tests
        self.writtenAt = writtenAt
    }

    /// Strictly, like every structured answer from a CLI.
    public static func validate(_ text: String, by: ModelSelection) throws -> TeamNotes {
        let root = try StrictJSON.object(from: text)
        var problems: [String] = []
        StrictJSON.checkKeys(root, exactly: ["approach", "risks", "tests"], at: "notes", into: &problems)
        let approach = StrictJSON.nonEmptyString(root["approach"], "notes.approach", into: &problems)
        func list(_ key: String) -> [String] {
            guard let raw = root[key] as? [Any] else {
                if root[key] != nil { problems.append("notes.\(key): must be an array") }
                return []
            }
            return raw.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                .prefix(8).map { String($0.prefix(600)) }
        }
        let risks = list("risks"), tests = list("tests")
        guard problems.isEmpty else { throw ValidationError(problems) }
        return TeamNotes(by: by, approach: String(approach.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3_000)),
                         risks: risks, tests: tests)
    }
}

/// What an AI that can only chat (Kimi Code) found when it read a change while its checks ran (`Engine.secondRead`):
/// leads for the reviewer to check, never a verdict. Read-only, like every reviewer.
public struct SecondRead: Codable, Sendable, Hashable {
    public var by: ModelSelection
    public var summary: String
    /// Specific problems it thinks the change has, each naming where.
    public var concerns: [String]
    public var writtenAt: Date

    public init(by: ModelSelection, summary: String, concerns: [String], writtenAt: Date = Date()) {
        self.by = by
        self.summary = summary
        self.concerns = concerns
        self.writtenAt = writtenAt
    }

    /// Strictly, like every structured answer from a CLI, except that a chat CLI has no schema option: one Markdown
    /// fence around the object is taken off first. Text before or after it is still rejected.
    public static func validate(_ text: String, by: ModelSelection) throws -> SecondRead {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```"), body.hasSuffix("```"), body.count > 6, let firstLine = body.firstIndex(of: "\n") {
            body = String(body[body.index(after: firstLine)..<body.index(body.endIndex, offsetBy: -3)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let root = try StrictJSON.object(from: body)
        var problems: [String] = []
        StrictJSON.checkKeys(root, exactly: ["summary", "concerns"], at: "read", into: &problems)
        let summary = StrictJSON.nonEmptyString(root["summary"], "read.summary", into: &problems)
        var concerns: [String] = []
        if let raw = root["concerns"] as? [Any] {
            for (index, item) in raw.enumerated() where !(item is String) {
                problems.append("read.concerns[\(index)]: must be a string")
            }
            concerns = raw.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                .prefix(8).map { String($0.prefix(600)) }
        } else if root["concerns"] != nil {
            problems.append("read.concerns: must be an array")
        }
        guard problems.isEmpty else { throw ValidationError(problems) }
        return SecondRead(by: by, summary: String(summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_500)),
                          concerns: concerns)
    }
}

/// What another AI found when it read a failed attempt before the retry (`Engine.diagnoseFailure`): the cause and the
/// fix the next attempt starts from. Read-only, like every reviewer.
public struct RetryDiagnosis: Codable, Sendable, Hashable {
    public enum Cause: String, Codable, Sendable, CaseIterable {
        /// The change is wrong or unfinished.
        case work
        /// A test or check is wrong, or expects something the task doesn't ask for.
        case test
        /// The environment, a tool or a dependency: nothing in the change can fix it.
        case setup
        /// The failure comes and goes (timing, ordering, shared state).
        case flaky
        case unclear

        public var label: String {
            switch self {
            case .work: "the change"
            case .test: "the test"
            case .setup: "the setup"
            case .flaky: "a flaky test"
            case .unclear: "unclear"
            }
        }
    }
    /// The failed attempt it read.
    public var attempt: Int
    public var by: ModelSelection
    public var cause: Cause
    /// One sentence for the chat.
    public var summary: String
    public var rootCause: String
    /// What the retry should do, most important first.
    public var fix: [String]
    public var evidence: String
    public var writtenAt: Date

    public init(attempt: Int, by: ModelSelection, cause: Cause, summary: String, rootCause: String, fix: [String],
                evidence: String, writtenAt: Date = Date()) {
        self.attempt = attempt
        self.by = by
        self.cause = cause
        self.summary = summary
        self.rootCause = rootCause
        self.fix = fix
        self.evidence = evidence
        self.writtenAt = writtenAt
    }

    /// Strictly, like every structured answer from a CLI.
    public static func validate(_ text: String, attempt: Int, by: ModelSelection) throws -> RetryDiagnosis {
        let root = try StrictJSON.object(from: text)
        var problems: [String] = []
        StrictJSON.checkKeys(root, exactly: ["cause", "summary", "rootCause", "fix", "evidence"], at: "diagnosis", into: &problems)
        let causeText = StrictJSON.nonEmptyString(root["cause"], "diagnosis.cause", into: &problems)
        let cause = Cause(rawValue: causeText)
        if !causeText.isEmpty, cause == nil {
            problems.append("diagnosis.cause: must be one of \(Cause.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        let summary = StrictJSON.nonEmptyString(root["summary"], "diagnosis.summary", into: &problems)
        let rootCause = StrictJSON.nonEmptyString(root["rootCause"], "diagnosis.rootCause", into: &problems)
        let evidence = (root["evidence"] as? String) ?? ""
        if root["evidence"] != nil, !(root["evidence"] is String) { problems.append("diagnosis.evidence: must be a string") }
        var fix: [String] = []
        if let raw = root["fix"] as? [Any] {
            fix = raw.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                .prefix(6).map { String($0.prefix(600)) }
        } else if root["fix"] != nil {
            problems.append("diagnosis.fix: must be an array")
        }
        guard problems.isEmpty, let cause else { throw ValidationError(problems.isEmpty ? ["diagnosis.cause: missing"] : problems) }
        func trimmed(_ text: String, _ limit: Int) -> String { String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit)) }
        return RetryDiagnosis(attempt: attempt, by: by, cause: cause, summary: trimmed(summary, 300), rootCause: trimmed(rootCause, 2_000),
                              fix: fix, evidence: trimmed(evidence, 2_000))
    }
}

/// Something an earlier task taught the engine about this repository.
public struct Lesson: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var text: String
    public var kind: WorkKind?
    public var sourceTaskID: String?
    public var createdAt: Date

    public init(id: UUID = UUID(), text: String, kind: WorkKind? = nil, sourceTaskID: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.kind = kind
        self.sourceTaskID = sourceTaskID
        self.createdAt = createdAt
    }
}

// MARK: - Track record

/// How an AI's attempts went in this repository.
public struct TrackRecord: Sendable, Hashable {
    public var attempts = 0
    public var passed = 0
    /// Tasks it finished on the first attempt.
    public var firstTry = 0
    public var passRate: Double { attempts == 0 ? 0 : Double(passed) / Double(attempts) }
    public init() {}
}

public enum TrackRecords {
    public static func key(_ selection: ModelSelection, kind: WorkKind? = nil) -> String {
        "\(selection.provider.rawValue)|\(selection.model ?? "")|\(kind?.rawValue ?? "")"
    }

    /// Keyed by `key(_:kind:)`, both per kind and overall (kind nil).
    public static func compute(_ tasks: [AgentTask]) -> [String: TrackRecord] {
        var records: [String: TrackRecord] = [:]
        for task in tasks {
            for attempt in task.attempts ?? [] where [.passed, .failed, .changesRequested].contains(attempt.outcome)
                && attempt.countsAgainstWorker {
                let worker = ModelSelection(provider: attempt.worker.provider, model: attempt.worker.model)
                for key in Set([key(worker, kind: task.definition.kind), key(worker)]) {
                    var record = records[key] ?? TrackRecord()
                    record.attempts += 1
                    if attempt.outcome == .passed {
                        record.passed += 1
                        if attempt.number == 1 { record.firstTry += 1 }
                    }
                    records[key] = record
                }
            }
        }
        return records
    }
}

/// The scoreboard: for each kind of work, how each AI has done on it here, best first.
public struct KindRecord: Sendable, Hashable, Identifiable {
    public struct Entry: Sendable, Hashable, Identifiable {
        public var selection: ModelSelection
        public var record: TrackRecord
        public var id: String { TrackRecords.key(selection) }
    }
    public var kind: WorkKind
    public var entries: [Entry]
    public var id: WorkKind { kind }
}

public extension TrackRecords {
    static func byKind(_ tasks: [AgentTask]) -> [KindRecord] {
        let records = compute(tasks)
        var seen: [WorkKind: [ModelSelection]] = [:]
        for task in tasks {
            guard let kind = task.definition.kind else { continue }
            for attempt in task.attempts ?? [] where [.passed, .failed, .changesRequested].contains(attempt.outcome) {
                let selection = ModelSelection(provider: attempt.worker.provider, model: attempt.worker.model)
                if !(seen[kind] ?? []).contains(selection) { seen[kind, default: []].append(selection) }
            }
        }
        return WorkKind.allCases.compactMap { kind in
            guard let selections = seen[kind] else { return nil }
            let entries = selections.compactMap { selection in
                records[key(selection, kind: kind)].map { KindRecord.Entry(selection: selection, record: $0) }
            }
            .sorted { ($0.record.passRate, $0.record.attempts) > ($1.record.passRate, $1.record.attempts) }
            return entries.isEmpty ? nil : KindRecord(kind: kind, entries: entries)
        }
    }
}

// MARK: - Stalled plans

public enum PlanProgress {
    /// Nothing is running or waiting to merge, a task is stuck, and nothing else can start until it's dealt
    /// with. A stalled plan doesn't block new work: a new plan can be drafted and approved, which sets it aside.
    public static func isStalled(_ tasks: [AgentTask]) -> Bool {
        guard tasks.contains(where: { $0.status == .failed }),
              !tasks.contains(where: { [.running, .verifying, .readyToMerge].contains($0.status) }) else { return false }
        return !tasks.contains { $0.status == .queued && prerequisitesMerged($0, in: tasks) }
    }

    /// Its dependencies (every earlier task when the plan didn't say) are merged.
    public static func prerequisitesMerged(_ task: AgentTask, in tasks: [AgentTask]) -> Bool {
        let needed = task.definition.dependsOn ?? tasks.prefix { $0.id != task.id }.map(\.definition.id)
        return needed.allSatisfy { id in tasks.first { $0.definition.id == id }?.status == .merged }
    }
}

// MARK: - Parallel lanes

/// Which tasks of a plan may run at the same time. One lane is the serial rule: the next task starts only when nothing
/// is running or waiting to merge. With more lanes (`standard` unless the user chose), a queued task starts as soon as
/// everything it depends on is merged and its footprint (the files the planner expects it to change, and the files it
/// changed once it has a candidate) shares no file or folder with any task in flight. Files tasks only read don't
/// count, and a footprint nobody knows (a plan from an older version) holds nothing up. The footprint only keeps
/// conflicts rare; what keeps the result correct is that each task has its own worktree, merges are fast-forward one
/// at a time, and a candidate is replayed on the latest HEAD and verified (and reviewed) again before it merges. A
/// replay that conflicts goes back to the AI that wrote it, with the conflicts marked in its files to resolve.
public enum PlanLanes {
    public static let maximum = 4
    /// Lanes when the user hasn't chosen.
    public static let standard = 3

    static let inFlight: Set<TaskStatus> = [.running, .verifying, .readyToMerge]

    /// Queued tasks to start now: work already underway first (see `progress`), then plan order. `starting`: tasks
    /// handed to a lane that the ledger doesn't show as running yet. `running`: lanes in use (a candidate waiting to
    /// merge doesn't use one).
    public static func startable(_ tasks: [AgentTask], lanes: Int, running: Int, starting: Set<UUID> = [], now: Date = Date(),
                                 stacking: Bool = false) -> [AgentTask] {
        // An interrupted task waiting out its backoff isn't ready yet; its own timer starts it. (It stays in `tasks`: an
        // older plan's task needs every earlier one merged, this one included.)
        func ready(_ task: AgentTask) -> Bool { task.status == .queued && (task.retryAfter ?? .distantPast) <= now }
        var busy = tasks.filter { inFlight.contains($0.status) || starting.contains($0.id) }
        var free = min(lanes, maximum) - running
        guard free > 0 else { return [] }
        let order = tasks.enumerated().sorted { a, b in
            (progress(a.element), a.offset) < (progress(b.element), b.offset)
        }.map(\.element)
        if lanes <= 1 {
            guard busy.isEmpty else { return [] }
            return order.first { ready($0) && PlanProgress.prerequisitesMerged($0, in: tasks) }.map { [$0] } ?? []
        }
        var picked: [AgentTask] = []
        for task in order where free > 0 && ready(task) && !starting.contains(task.id) {
            // Builds on merged work, or (stacking) on the passed candidate of its one unfinished dependency, which it
            // doesn't run beside: it builds on that work rather than changing the same base.
            let below: AgentTask?
            if PlanProgress.prerequisitesMerged(task, in: tasks) {
                below = nil
            } else if stacking, let base = stackBase(task, in: tasks) {
                below = base
            } else {
                continue
            }
            // Nor does work stacked on it: a task back for a review round must not wait for work that waits for it.
            let mine = footprint(task)
            guard busy.allSatisfy({ $0.id == below?.id || $0.stackedOn == task.definition.id || !overlaps(mine, footprint($0)) })
            else { continue }
            picked.append(task)
            busy.append(task)
            free -= 1
        }
        return picked
    }

    /// The task a waiting task can start on top of: its only unfinished dependency (directly or through others), once
    /// that one's candidate has passed every check (in review, or waiting to merge). Never one that is itself stacked, so
    /// a task builds on at most one piece of unmerged work. A task already built on that candidate and stopped partway
    /// (Platform restarted, or its run was interrupted) also carries on there while the one below waits to answer its
    /// review, as it would have had it not stopped; it still merges only after that one, replayed on its fix.
    public static func stackBase(_ task: AgentTask, in tasks: [AgentTask]) -> AgentTask? {
        let unmet = DependencyCheck.unmet(task, in: tasks)
        guard unmet.count == 1, let below = tasks.first(where: { $0.definition.id == unmet[0] }), below.stackedOn == nil,
              let candidate = below.candidateCommit, let verification = below.verification,
              verification.passed, verification.commit == candidate else { return nil }
        if [.verifying, .readyToMerge].contains(below.status) { return below }
        guard below.status == .queued, task.stackedOn == below.definition.id, task.baseCommit == candidate else { return nil }
        return below
    }

    /// How far a queued task already got, lowest first: a candidate waiting to be checked again after a restart; work
    /// to continue from (a review round, a repair, a run cut off after it changed files); a task that ran but kept
    /// nothing; one that never started. Work that is underway finishes before new work takes its files, so it isn't
    /// replayed onto (or conflicts with) changes made after it.
    static func progress(_ task: AgentTask) -> Int {
        if task.resumeChecks == true { return 0 }
        if task.repairFrom != nil { return 1 }
        return task.attempt > 0 ? 2 : 3
    }

    /// The files a task is expected to change, plus what its candidate changed. Where the planner only pointed it
    /// (`startHere`, plans from older versions) doesn't count: those are files to read, and every task reads the hubs.
    public static func footprint(_ task: AgentTask) -> Set<String> {
        Set(((task.definition.changes ?? []) + task.changedFiles).map(normalized).filter { !$0.isEmpty })
    }

    /// Two footprints overlap when they share a path, or one names a folder the other has a file in.
    public static func overlaps(_ a: Set<String>, _ b: Set<String>) -> Bool {
        if !a.isDisjoint(with: b) { return true }
        return a.contains { x in b.contains { y in x.hasPrefix(y + "/") || y.hasPrefix(x + "/") } }
    }

    static func normalized(_ path: String) -> String {
        var text = path.trimmingCharacters(in: .whitespaces)
        while text.hasPrefix("./") { text.removeFirst(2) }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}

// MARK: - Dependencies that aren't real

/// A plan's `dependsOn` can say more than the work needs (planners chain tasks that only come later in the story), and
/// then free lanes sit idle while everything waits on one task. Two AIs read the code and say, for each waiting task,
/// which unfinished tasks it really needs; a task stops waiting for one only when neither says it is needed. It only
/// ever narrows what a task waits for: the tasks themselves don't change.
public enum DependencyCheck {
    /// The tasks a task waits for directly (a plan from an older version: every earlier task).
    public static func direct(_ task: AgentTask, in tasks: [AgentTask]) -> [String] {
        task.definition.dependsOn ?? tasks.prefix { $0.id != task.id }.map(\.definition.id)
    }

    /// Every unfinished task it waits for, directly or through another, in plan order. A dependency on a task the
    /// plan doesn't have is unfinished forever.
    public static func unmet(_ task: AgentTask, in tasks: [AgentTask]) -> [String] {
        var found: Set<String> = [], queue = direct(task, in: tasks)
        while !queue.isEmpty {
            let id = queue.removeFirst()
            guard !found.contains(id), id != task.definition.id else { continue }
            guard let other = tasks.first(where: { $0.definition.id == id }) else { found.insert(id); continue }
            guard other.status != .merged else { continue }
            found.insert(id)
            queue += direct(other, in: tasks)
        }
        let order = tasks.map(\.definition.id)
        return found.sorted { (order.firstIndex(of: $0) ?? .max, $0) < (order.firstIndex(of: $1) ?? .max, $1) }
    }

    /// Queued tasks held back by unfinished work.
    public static func waiting(_ tasks: [AgentTask]) -> [AgentTask] {
        tasks.filter { $0.status == .queued && !PlanProgress.prerequisitesMerged($0, in: tasks) }
    }

    /// One AI's answer: for each waiting task it names, the unfinished tasks it needs (only those it waits for count).
    /// A task it doesn't name keeps everything.
    public static func parse(_ text: String, tasks: [AgentTask]) throws -> (needs: [String: Set<String>], why: [String: String]) {
        let root = try StrictJSON.object(from: text)
        var problems: [String] = []
        StrictJSON.checkKeys(root, exactly: ["tasks"], at: "check", into: &problems)
        guard problems.isEmpty, let list = root["tasks"] as? [Any] else {
            throw ValidationError(problems.isEmpty ? ["check.tasks: must be an array"] : problems)
        }
        let waiting = Dictionary(waiting(tasks).map { ($0.definition.id, Set(unmet($0, in: tasks))) }, uniquingKeysWith: { a, _ in a })
        var needs: [String: Set<String>] = [:], why: [String: String] = [:]
        for case let item as [String: Any] in list {
            guard let id = item["id"] as? String, let unmet = waiting[id], needs[id] == nil, let named = item["needs"] as? [Any] else { continue }
            needs[id] = Set(named.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespaces) }).intersection(unmet)
            if let reason = (item["why"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                why[id] = String(reason.prefix(400))
            }
        }
        return (needs, why)
    }

    public struct Change: Equatable, Sendable {
        /// What it waits for now: its merged dependencies and every unfinished task it still needs, listed directly.
        public var dependsOn: [String]
        /// The unfinished tasks it no longer waits for, directly or through another. Empty when only the list changed
        /// (a task it needs is now named directly, because the task it waited for it through stopped waiting).
        public var dropped: [String]
    }

    /// The new `dependsOn` of every waiting task whose waiting changes. A task answered by both waits for each
    /// unfinished task either says it needs; one they didn't both answer for keeps everything it waited for. Every
    /// task it still needs is named directly, so when a task in the middle of a chain stops waiting, the ones behind it
    /// still wait for what they need. Never adds anything a task didn't already wait for.
    public static func relaxed(_ tasks: [AgentTask], lead: [String: Set<String>], partner: [String: Set<String>]) -> [String: Change] {
        let order = tasks.map(\.definition.id)
        func sorted(_ ids: Set<String>) -> [String] { order.filter(ids.contains) + ids.subtracting(order).sorted() }
        let waiting = waiting(tasks)
        var before: [String: [String]] = [:], required: [String: Set<String>] = [:], merged: [String: Set<String>] = [:]
        var deps = Dictionary(tasks.map { ($0.definition.id, direct($0, in: tasks)) }, uniquingKeysWith: { a, _ in a })
        for task in waiting {
            let id = task.definition.id
            let unmet = unmet(task, in: tasks)
            before[id] = unmet
            merged[id] = Set(direct(task, in: tasks).filter { dep in tasks.first { $0.definition.id == dep }?.status == .merged })
            if let a = lead[id], let b = partner[id] {
                required[id] = a.union(b).intersection(unmet)
                deps[id] = sorted(merged[id, default: []].union(required[id, default: []]))
            } else {
                required[id] = Set(unmet)
            }
        }
        // What a task waits for in the new order, directly or through another.
        func reach(_ id: String) -> Set<String> {
            var found: Set<String> = [], queue = deps[id] ?? []
            while !queue.isEmpty {
                let next = queue.removeFirst()
                guard !found.contains(next), next != id else { continue }
                guard let other = tasks.first(where: { $0.definition.id == next }) else { found.insert(next); continue }
                guard other.status != .merged else { continue }
                found.insert(next)
                queue += deps[next] ?? []
            }
            return found
        }
        // Naming a needed task directly only makes others wait longer, so one pass in plan order settles it.
        for task in waiting {
            let id = task.definition.id
            let missing = required[id, default: []].subtracting(reach(id))
            if !missing.isEmpty { deps[id] = sorted(Set(deps[id] ?? []).union(missing)) }
        }
        var result: [String: Change] = [:]
        for task in waiting {
            let id = task.definition.id
            let now = deps[id] ?? []
            guard Set(now) != Set(direct(task, in: tasks)) else { continue }
            let still = reach(id)
            result[id] = Change(dependsOn: now, dropped: (before[id] ?? []).filter { !still.contains($0) })
        }
        return result
    }
}

// MARK: - Learned routing

/// The route says who should be good at a kind of work; the record in this repository says who has been.
/// Two rules, both needing evidence from several recent tasks before they change anything:
/// - a route that keeps failing first time hands the work to its fallback when the fallback has been passing it;
/// - work that keeps needing a harder-thinking retry by the same model starts at the effort that passed.
public enum LearnedRouting {
    public struct Choice: Sendable, Equatable {
        public var selection: ModelSelection
        /// Why the route was changed; nil when it was kept.
        public var reason: String?
        public init(selection: ModelSelection, reason: String? = nil) {
            self.selection = selection
            self.reason = reason
        }
    }

    /// Only the most recent tasks of a kind count: models and the repository both change.
    public static let window = 8
    /// Tasks first tried by the route's AI before its record can move the work elsewhere.
    public static let minimumTasks = 3

    public static func choose(route: WorkRoute, kind: WorkKind, tasks: [AgentTask], isUsable: (AgentProvider) -> Bool,
                              describe: (ModelSelection) -> String) -> Choice {
        let worker = route.worker
        let recent = tasks.filter { $0.definition.kind == kind }
            .compactMap { task -> [TaskAttempt]? in
                let finished = (task.attempts ?? []).filter { [.passed, .failed, .changesRequested].contains($0.outcome) && $0.countsAgainstWorker }
                return finished.isEmpty ? nil : finished.sorted { $0.number < $1.number }
            }
            .suffix(window)

        var firstTries = 0, firstPasses = 0
        var rescuedAt: [String] = []   // efforts at which the same model passed after failing first time
        var fallbackTries = 0, fallbackPasses = 0
        for attempts in recent {
            if let first = attempts.first, first.number == 1, same(first.worker, worker) {
                firstTries += 1
                if first.outcome == .passed {
                    firstPasses += 1
                } else if let rescue = attempts.dropFirst().prefix(while: { same($0.worker, worker) }).first(where: { $0.outcome == .passed }),
                          let effort = rescue.worker.effort {
                    rescuedAt.append(effort)
                }
            }
            if let fallback = route.fallback {
                for attempt in attempts where same(attempt.worker, fallback) {
                    fallbackTries += 1
                    if attempt.outcome == .passed { fallbackPasses += 1 }
                }
            }
        }
        guard firstTries >= minimumTasks else { return Choice(selection: worker) }
        let firstRate = Double(firstPasses) / Double(firstTries)
        let noun = "\(kind.title.lowercased()) task\(firstTries == 1 ? "" : "s")"

        // Rule 1: hand the kind of work to the AI that has been passing it.
        if let fallback = route.fallback, isUsable(fallback.provider), firstRate < 0.5, fallbackTries >= 2 {
            let fallbackRate = Double(fallbackPasses) / Double(fallbackTries)
            if fallbackRate >= 0.75, fallbackRate - firstRate >= 0.3 {
                return Choice(selection: fallback, reason:
                    "\(describe(worker)) passed \(firstPasses) of its last \(firstTries) \(noun) here first time; "
                    + "\(describe(fallback)) passed \(fallbackPasses) of \(fallbackTries) attempts.")
            }
        }
        // Rule 2: start at the effort that has been rescuing it.
        let failures = firstTries - firstPasses
        if rescuedAt.count >= 2, rescuedAt.count * 2 >= failures, firstRate < 0.67,
           let effort = mostCommon(rescuedAt), rank(effort) > rank(worker.effort) {
            var raised = worker
            raised.effort = effort
            return Choice(selection: raised, reason:
                "Starts at \(Effort.label(effort).lowercased()) effort: at \(worker.effort.map { Effort.label($0).lowercased() } ?? "its default") "
                + "it needed a retry \(failures) of the last \(firstTries) \(noun), and \(rescuedAt.count) passed thinking harder.")
        }
        return Choice(selection: worker)
    }

    static func same(_ a: ModelSelection, _ b: ModelSelection) -> Bool {
        a.provider == b.provider && (a.model ?? "") == (b.model ?? "")
    }

    static func rank(_ effort: String?) -> Int {
        effort.flatMap { Effort.levels.firstIndex(of: $0) } ?? -1
    }

    static func mostCommon(_ values: [String]) -> String? {
        var counts: [String: Int] = [:]
        for value in values { counts[value, default: 0] += 1 }
        return counts.max { $0.value == $1.value ? rank($0.key) < rank($1.key) : $0.value < $1.value }?.key
    }
}

// MARK: - Sharing the work

/// Every AI that can do tasks does part of a plan, not only the one each kind of work is routed to. As a task starts for
/// the first time (and nobody picked its AI on the plan card), it goes to its route's other AI when the routed one is
/// already working on another task and the other is free, or when the routed one has already started `lead` more of this
/// plan's tasks than the other. When both are working and another AI that takes tasks (Kimi Code, an agent you added)
/// is free, that one gets it (`helperReason`). Someone else still reviews it: one writes, another reviews, the writer fixes.
public enum WorkSharing {
    /// How many more of a plan's tasks the routed AI may start than its route's other AI before the next one is shared.
    public static let lead = 2

    /// Why `task` should go to `other` instead of `worker`, or nil when it stays. `starting` holds tasks whose AI was
    /// chosen a moment ago but that the ledger doesn't show running yet (tasks of one plan start side by side).
    public static func reason(for task: AgentTask, worker: AgentProvider, other: AgentProvider, tasks: [AgentTask],
                              starting: [UUID: AgentProvider] = [:]) -> String? {
        guard worker != other else { return nil }
        let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func busy(_ provider: AgentProvider) -> [String] { Self.busy(provider, besides: task, tasks: tasks, starting: starting) }
        func started(_ provider: AgentProvider) -> Int {
            var ids = Set<UUID>()
            for other in tasks where other.planID == task.planID && other.id != task.id {
                if let first = (other.attempts ?? []).first(where: { !$0.promptNotBuilt }), first.worker.provider == provider {
                    ids.insert(other.id)
                }
            }
            for (id, chosen) in starting where id != task.id && chosen == provider && byID[id]?.planID == task.planID { ids.insert(id) }
            return ids.count
        }
        let workerBusy = busy(worker)
        if !workerBusy.isEmpty, busy(other).isEmpty {
            return "\(worker.displayName) is already working on \(workerBusy.joined(separator: ", ")) and \(other.displayName) is free, "
                + "so both work at once."
        }
        let ahead = started(worker), behind = started(other)
        if ahead - behind >= lead {
            return "\(worker.displayName) has started \(ahead) of this plan's tasks and \(other.displayName) \(behind), so the work is shared."
        }
        return nil
    }

    /// The tasks `provider` is working on now (IDs), besides `task`.
    static func busy(_ provider: AgentProvider, besides task: AgentTask, tasks: [AgentTask], starting: [UUID: AgentProvider]) -> [String] {
        let byID = Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var ids = Set(tasks.filter { $0.id != task.id && $0.status == .running && $0.assignee.provider == provider }.map(\.id))
        ids.formUnion(starting.filter { $0.key != task.id && $0.value == provider }.map(\.key))
        return ids.compactMap { byID[$0]?.definition.id }.sorted()
    }

    /// Why `task` should go to `helper`, an AI outside its route, or nil: only when every AI of the route is working on
    /// another task and the helper is free.
    public static func helperReason(for task: AgentTask, route: [AgentProvider], helper: AgentProvider, tasks: [AgentTask],
                                    starting: [UUID: AgentProvider] = [:]) -> String? {
        guard !route.isEmpty, !route.contains(helper),
              busy(helper, besides: task, tasks: tasks, starting: starting).isEmpty else { return nil }
        var working: [String] = []
        for provider in route {
            let ids = busy(provider, besides: task, tasks: tasks, starting: starting)
            guard !ids.isEmpty else { return nil }
            working.append("\(provider.displayName) (\(ids.joined(separator: ", ")))")
        }
        let names = working.count == 1 ? working[0] : working.dropLast().joined(separator: ", ") + " and " + working[working.count - 1]
        return "\(names) \(working.count == 1 ? "is" : "are") already working and \(helper.displayName) is free, so it takes this one."
    }

    /// The route's other AI as the task's AI: its model, at an effort never below the one the task was routed at.
    public static func selection(_ other: ModelSelection, notBelow routed: ModelSelection) -> ModelSelection {
        var pick = other
        if rank(routed.effort) > rank(other.effort) { pick.effort = routed.effort }
        return pick
    }

    static func rank(_ effort: String?) -> Int {
        effort.flatMap { Effort.levels.firstIndex(of: $0) } ?? -1
    }
}

// MARK: - Reading a failure

/// The lead's recommendation after reading a failure, from the `NEXT:` line that ends its diagnosis.
public enum DiagnosisNext: String, Codable, Sendable {
    /// The failure looks transient: Retry as it is.
    case retry
    /// Retry with another AI, model or effort.
    case retryWith = "retry-with"
    /// Something outside the code needs fixing (a command, a tool, a setting).
    case setup
    /// The task or the plan has to change: Platform drafts a recovery plan.
    case replan

    /// The recommendation and the diagnosis without its `NEXT:` line.
    public static func parse(_ text: String) -> (next: DiagnosisNext?, text: String) {
        var lines = text.components(separatedBy: "\n")
        guard let index = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("NEXT:") }) else {
            return (nil, text)
        }
        let value = lines[index].trimmingCharacters(in: .whitespaces).dropFirst(5)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "`*."))).lowercased()
        lines.remove(at: index)
        let rest = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let word = value.split(whereSeparator: { $0 == " " || $0 == "|" || $0 == "," }).first.map(String.init) ?? value
        return (DiagnosisNext(rawValue: word), rest)
    }
}

/// One step of a task attempt and how long it took.
public struct PhaseTiming: Codable, Sendable, Hashable {
    public enum Phase: String, Codable, Sendable, CaseIterable {
        /// Setup commands (e.g. `npm ci`) in the new worktree.
        case setup
        /// The worker AI making the change.
        case agent
        /// Verification commands on the candidate.
        case checks
        /// The host taking screenshots for the review.
        case screenshots
        /// The other AI reviewing the candidate.
        case review
        /// The fast-forward merge (after any replay onto newer work).
        case merge

        public var title: String {
            switch self {
            case .setup: "Setup"
            case .agent: "Agent"
            case .checks: "Checks"
            case .screenshots: "Screenshots"
            case .review: "Review"
            case .merge: "Merge"
            }
        }
    }

    public var phase: Phase
    public var startedAt: Date
    public var finishedAt: Date

    public init(phase: Phase, startedAt: Date, finishedAt: Date) {
        self.phase = phase
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    public var duration: TimeInterval { max(0, finishedAt.timeIntervalSince(startedAt)) }
}

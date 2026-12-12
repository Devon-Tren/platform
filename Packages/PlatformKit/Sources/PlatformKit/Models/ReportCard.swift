import Foundation

// MARK: - Report card

/// Proof, from this repository's own ledger: how often work passes first time, what the checks stopped before it
/// reached your branch, what recovered on its own, and what it cost. Counts only finished attempts; an attempt cut
/// off by a subscription limit is not the model's failure and is left out.
public struct ReportCard: Sendable, Hashable {
    public struct Totals: Sendable, Hashable {
        public var plans = 0
        public var tasksMerged = 0
        public var firstTry = 0
        /// Finished attempts on merged tasks.
        public var attempts = 0
        /// Attempts that failed verification or errored, on any task.
        public var failedChecks = 0
        /// Attempts whose reviewer asked for changes.
        public var reviewRejections = 0
        /// Merged tasks that needed more than one attempt.
        public var recovered = 0
        /// Of those, ones whose passing attempt repaired the previous attempt's work.
        public var repaired = 0
        /// Draft plans a second AI found problems in before the user saw them.
        public var plansCorrected = 0
        /// Gaps the request check found after a plan merged.
        public var resultGaps = 0
        /// Tasks still failed (waiting for the user, or set aside).
        public var stuck = 0
        /// Minutes from start to merge, one per merged task with both times.
        public var minutes: [Double] = []
        /// Input + output tokens (cache reads excluded) per merged task that has usage.
        public var tokens: [Int] = []

        public var firstTryRate: Double? { tasksMerged == 0 ? nil : Double(firstTry) / Double(tasksMerged) }
        public var attemptsPerTask: Double? { tasksMerged == 0 ? nil : Double(attempts) / Double(tasksMerged) }
        public var stopped: Int { failedChecks + reviewRejections }
        public var medianMinutes: Double? { ReportCard.median(minutes) }
        public var medianTokens: Double? { ReportCard.median(tokens.map(Double.init)) }
    }

    public struct PlanRow: Sendable, Hashable, Identifiable {
        public var id: UUID
        public var goal: String
        public var approvedAt: Date?
        public var status: ApprovedPlan.Status
        public var tasks: Int
        public var totals: Totals
    }

    public var overall: Totals
    /// Newest first.
    public var plans: [PlanRow]
    /// Per AI and model, across every kind of work.
    public var byModel: [(selection: ModelSelection, record: TrackRecord)]

    public static func == (a: ReportCard, b: ReportCard) -> Bool { a.overall == b.overall && a.plans == b.plans }
    public func hash(into hasher: inout Hasher) { hasher.combine(overall); hasher.combine(plans) }

    public static func compute(plans: [ApprovedPlan], tasks: [AgentTask]) -> ReportCard {
        var rows: [PlanRow] = []
        var overall = Totals()
        for plan in plans {
            let own = tasks.filter { $0.planID == plan.id }
            guard !own.isEmpty else { continue }
            var totals = totals(for: own)
            totals.plans = 1
            if plan.planCheck.map({ !$0.passed }) == true { totals.plansCorrected = 1 }
            if let check = plan.resultCheck, !check.passed { totals.resultGaps = check.issues.count }
            rows.append(PlanRow(id: plan.id, goal: plan.plan.goal, approvedAt: plan.approvedAt, status: plan.status,
                                tasks: own.count, totals: totals))
            overall.add(totals)
        }
        rows.sort { ($0.approvedAt ?? .distantPast) > ($1.approvedAt ?? .distantPast) }
        let records = TrackRecords.compute(tasks)
        var models: [(ModelSelection, TrackRecord)] = []
        var seen = Set<String>()
        for task in tasks {
            for attempt in task.attempts ?? [] {
                let selection = ModelSelection(provider: attempt.worker.provider, model: attempt.worker.model)
                let key = TrackRecords.key(selection)
                guard seen.insert(key).inserted, let record = records[key], record.attempts > 0 else { continue }
                models.append((selection, record))
            }
        }
        models.sort { $0.1.attempts > $1.1.attempts }
        return ReportCard(overall: overall, plans: rows, byModel: models)
    }

    static func totals(for tasks: [AgentTask]) -> Totals {
        var totals = Totals()
        for task in tasks {
            let finished = (task.attempts ?? []).filter { $0.countsAgainstWorker && [.passed, .failed, .changesRequested].contains($0.outcome) }
            totals.failedChecks += finished.filter { $0.outcome == .failed }.count
            totals.reviewRejections += finished.filter { $0.outcome == .changesRequested }.count
            if task.status == .failed { totals.stuck += 1 }
            guard task.status == .merged else { continue }
            totals.tasksMerged += 1
            // Tasks merged before attempts were recorded count as one attempt.
            let attempts = max(1, finished.count)
            totals.attempts += attempts
            if attempts == 1 { totals.firstTry += 1 } else {
                totals.recovered += 1
                if finished.last?.repair == true { totals.repaired += 1 }
            }
            if let start = task.startedAt ?? finished.first?.startedAt, let end = task.mergedAt {
                totals.minutes.append(max(0, end.timeIntervalSince(start)) / 60)
            }
            if let tokens = tokens(task) { totals.tokens.append(tokens) }
        }
        return totals
    }

    /// Input (fresh and cache writes) plus output tokens over every run of the task. Cache reads are left out:
    /// they are re-reads of the same context and would swamp the number.
    public static func tokens(_ task: AgentTask) -> Int? {
        var total = 0
        var measured = false
        for run in task.usageHistory?.runs ?? [] {
            guard let usage = run.usage else { continue }
            total += (usage.inputTokens ?? 0) + (usage.cacheCreationInputTokens ?? 0) + (usage.outputTokens ?? 0)
            measured = true
        }
        return measured ? total : nil
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    // MARK: Text

    static func percent(_ value: Double?) -> String { value.map { "\(Int(($0 * 100).rounded()))%" } ?? "–" }

    static func duration(_ minutes: Double?) -> String {
        guard let minutes else { return "–" }
        if minutes < 1 { return "\(Int((minutes * 60).rounded()))s" }
        if minutes < 60 { return "\(Int(minutes.rounded()))m" }
        return "\(Int(minutes / 60))h \(Int(minutes.truncatingRemainder(dividingBy: 60).rounded()))m"
    }

    static func tokenCount(_ value: Double?) -> String {
        guard let value else { return "–" }
        if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
        if value >= 1_000 { return "\(Int((value / 1_000).rounded()))k" }
        return "\(Int(value))"
    }

    /// One line for a plan's completion message.
    public static func planLine(_ totals: Totals) -> String {
        var parts = ["first try \(totals.firstTry)/\(totals.tasksMerged)", "\(totals.attempts) attempt\(totals.attempts == 1 ? "" : "s")"]
        if totals.stopped > 0 {
            parts.append("\(totals.stopped) problem\(totals.stopped == 1 ? "" : "s") stopped before merge")
        }
        if totals.repaired > 0 { parts.append("\(totals.repaired) repaired in place") }
        if let tokens = totals.medianTokens { parts.append("\(tokenCount(tokens)) tokens per task") }
        return "**Report card:** " + parts.joined(separator: " · ")
    }

    /// The whole card as Markdown (tables and a chart), rendered by the app like a chat reply.
    public func markdown(describe: (ModelSelection) -> String) -> String {
        let o = overall
        guard o.tasksMerged + o.stuck > 0 else {
            return "## Report card\n\nNothing has run in this repository yet. After the first plan, this page shows how often work passes first time, what the checks stopped before it reached your branch, and what it cost."
        }
        var text = "## Report card\n\n"
        text += "**\(Self.percent(o.firstTryRate)) first try.** \(o.firstTry) of \(o.tasksMerged) merged task\(o.tasksMerged == 1 ? "" : "s") passed verification and review on their first attempt"
        text += o.stopped > 0 ? "; the checks stopped \(o.stopped) problem\(o.stopped == 1 ? "" : "s") before they reached your branch.\n\n" : ".\n\n"
        text += "| Measure | This repository |\n|---|---|\n"
        text += "| Tasks merged | \(o.tasksMerged) across \(o.plans) plan\(o.plans == 1 ? "" : "s") |\n"
        text += "| Attempts per merged task | \(o.attemptsPerTask.map { String(format: "%.2f", $0) } ?? "–") |\n"
        text += "| Stopped before merge | \(o.stopped) (\(o.failedChecks) failed check\(o.failedChecks == 1 ? "" : "s"), \(o.reviewRejections) review\(o.reviewRejections == 1 ? "" : "s") asking for changes) |\n"
        text += "| Recovered without you | \(o.recovered) task\(o.recovered == 1 ? "" : "s") passed on a later attempt (\(o.repaired) repaired in place) |\n"
        text += "| Plans corrected before you saw them | \(o.plansCorrected) |\n"
        text += "| Gaps found after merge | \(o.resultGaps) |\n"
        text += "| Still stuck | \(o.stuck) |\n"
        text += "| Median time per task | \(Self.duration(o.medianMinutes)) |\n"
        text += o.medianTokens == nil
            ? "| Median tokens per task | not recorded for these tasks yet |\n"
            : "| Median tokens per task | \(Self.tokenCount(o.medianTokens)) (input + output, cache reads excluded) |\n"

        let charted = plans.filter { $0.totals.tasksMerged > 0 }.prefix(12).reversed()
        if charted.count >= 2 {
            let labels = charted.enumerated().map { "\"Plan \($0.offset + 1)\"" }.joined(separator: ", ")
            let values = charted.map { String(Int((($0.totals.firstTryRate ?? 0) * 100).rounded())) }.joined(separator: ", ")
            text += "\n```chart\n{\"type\": \"line\", \"title\": \"First-try rate by plan, oldest to newest\", \"unit\": \"%\", \"labels\": [\(labels)], \"series\": [{\"name\": \"First try\", \"values\": [\(values)]}]}\n```\n"
        }

        if !plans.isEmpty {
            text += "\n### By plan\n\n| Plan | Merged | First try | Tries | Stopped | Time |\n|---|---|---|---|---|---|\n"
            for row in plans.prefix(15) {
                let goal = row.goal.replacingOccurrences(of: "|", with: "/")
                let name = goal.count > 48 ? String(goal.prefix(48)) + "…" : goal
                let t = row.totals
                text += "| \(name)\(row.status == .aborted ? " (set aside)" : "") | \(t.tasksMerged)/\(row.tasks) | \(t.firstTry)/\(t.tasksMerged) | \(t.attempts) | \(t.stopped) | \(Self.duration(t.medianMinutes)) |\n"
            }
        }
        if !byModel.isEmpty {
            text += "\n### By AI\n\n| AI | Attempts | Passed | First try |\n|---|---|---|---|\n"
            for entry in byModel.prefix(10) {
                text += "| \(describe(entry.selection)) | \(entry.record.attempts) | \(entry.record.passed) | \(entry.record.firstTry) |\n"
            }
        }
        text += "\nCounted from this repository's task history. Attempts cut off by a usage limit are left out."
        return text
    }
}

extension ReportCard.Totals {
    mutating func add(_ other: ReportCard.Totals) {
        plans += other.plans
        tasksMerged += other.tasksMerged
        firstTry += other.firstTry
        attempts += other.attempts
        failedChecks += other.failedChecks
        reviewRejections += other.reviewRejections
        recovered += other.recovered
        repaired += other.repaired
        plansCorrected += other.plansCorrected
        resultGaps += other.resultGaps
        stuck += other.stuck
        minutes += other.minutes
        tokens += other.tokens
    }
}

import Foundation
import PlatformKit

enum PlanCompletionSummary {
    /// Formats ledger data after any recoverable run records have been added to the tasks.
    static func text(plan: ApprovedPlan, tasks: [AgentTask]) -> String {
        let merged = tasks.filter { $0.planID == plan.id && $0.status == .merged }
        let count = merged.count
        let headline = "\(count == 1 ? "1 task" : "All \(count) tasks") merged into \(plan.targetBranch)"
        let timing = elapsed(approvedAt: plan.approvedAt, tasks: merged).map { " in \($0)." }
            ?? ". Elapsed time unavailable."
        return headline + timing + "\n\n" + tokenLine(tasks: merged)
    }

    private static func elapsed(approvedAt: Date?, tasks: [AgentTask]) -> String? {
        let dates = tasks.compactMap(\.mergedAt)
        guard let approvedAt, dates.count == tasks.count, let end = dates.max() else { return nil }
        let interval = end.timeIntervalSince(approvedAt)
        guard interval >= 0, let seconds = Int(exactly: interval.rounded(.down)) else { return nil }
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3_600)h \(seconds / 60 % 60)m"
    }

    private struct Counters {
        var sum: Decimal = 0
        var measured = false
        var partial = false

        mutating func add(_ value: Int?, partial: Bool) {
            if let value, value >= 0 {
                sum += Decimal(value)
                measured = true
            } else {
                self.partial = true
            }
            self.partial = self.partial || partial
        }

        func label(_ name: String) -> String {
            measured ? "\(compact(sum)) \(name)" : "\(name) unavailable"
        }
    }

    private struct ProviderTotals {
        var input = Counters()
        var output = Counters()
        var measured: Bool { input.measured || output.measured }
        var partial: Bool { input.partial || output.partial }

        mutating func add(_ usage: AgentUsage?, provider: AgentProvider) {
            let partial = usage?.isPartial == true
            input.add(usage?.inputTokens, partial: partial)
            if provider == .claude {
                input.add(usage?.cachedInputTokens, partial: partial)
                input.add(usage?.cacheCreationInputTokens, partial: partial)
            }
            output.add(usage?.outputTokens, partial: partial)
        }

        func label(_ provider: AgentProvider) -> String {
            let name = provider.displayName
            guard measured else { return "\(name) unavailable" }
            let count = compact(input.sum + output.sum)
            return "\(name) \(count)\(partial ? " partial" : "") (\(input.label("input")), \(output.label("output")))"
        }
    }

    private static func tokenLine(tasks: [AgentTask]) -> String {
        var unique: [UUID: TaskRunUsage] = [:]
        var hasGaps = false
        for task in tasks {
            guard let history = task.usageHistory else {
                hasGaps = hasGaps || task.attempt > 0 || !task.runIDs.isEmpty || task.agentResult != nil
                continue
            }
            hasGaps = hasGaps || history.hasLegacyGaps
            for run in history.runs where [.worker, .reviewer].contains(run.role) {
                if let usage = unique[run.runID]?.usage {
                    guard usage.isPartial == true, let replacement = run.usage, replacement.isPartial != true else { continue }
                }
                unique[run.runID] = run
            }
        }

        var totals: [AgentProvider: ProviderTotals] = [:]
        for run in unique.values { totals[run.provider, default: ProviderTotals()].add(run.usage, provider: run.provider) }
        let providers = totals.keys.sorted()
        guard totals.values.contains(where: \.measured) else {
            return (["Task tokens unavailable"] + providers.map(\.displayName)).joined(separator: " · ")
        }
        let title = hasGaps || totals.values.contains(where: \.partial) ? "Task tokens (partial)" : "Task tokens"
        return ([title] + providers.compactMap { totals[$0]?.label($0) }).joined(separator: " · ")
    }

    static func compact(_ count: Decimal) -> String {
        let units: [(Decimal, String)] = [(1_000, "K"), (1_000_000, "M"), (1_000_000_000, "B")]
        guard let index = units.lastIndex(where: { count >= $0.0 }) else {
            return NSDecimalNumber(decimal: count).stringValue
        }
        let (unit, suffix) = units[index]
        var scaled = count / unit
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 1, .plain)
        // Rounding can promote the value even before it reaches the next unit.
        if rounded == 1_000, index + 1 < units.count { return "1" + units[index + 1].1 }
        return NSDecimalNumber(decimal: rounded).stringValue + suffix
    }
}

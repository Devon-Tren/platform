import Foundation
import PlatformKit

/// The project context an AI reads before it works: one Markdown document, built to fit the prompt budget.
///
/// PROJECT.md (`ProjectMarkdown`) stays the complete record. What goes into a prompt is shaped instead, because merged
/// work grows with every task while the budget doesn't: a long-lived repository would otherwise outgrow it and no task
/// could start. Goals, constraints, decisions and contracts are always given whole. Merged tasks are given in full
/// (summary, files, known issues) only where they matter most: the running task's dependencies, the active plan's work
/// and the most recent tasks. Every other merged task is one line, and when even that is too much the oldest are only
/// counted. The AI is told what was shortened. Failed tasks' work never appears: only merged work is context.
public enum PromptContext {
    /// Merged tasks from earlier plans given in full besides the running task's dependencies and the active plan's work.
    static let recentInFull = 8
    /// How much of one merged task a full entry carries.
    static let summaryLimit = 3_000
    static let issuesLimit = 1_500
    static let filesShown = 25
    /// The longest a plan's goal runs as a heading.
    static let goalLimit = 160

    /// The context for `task` (nil for planning and chat), at most `budget` characters.
    /// Throws only when the parts that are always given whole are over the budget by themselves.
    public static func render(_ ledger: Ledger, for task: AgentTask? = nil, budget: Int) throws -> String {
        var fixedTop: [String] = ["# Project Context", "", "Target branch: \(ledger.targetBranch) · context revision \(ledger.revision)", ""]
        func section(_ title: String, _ items: [String]) -> [String] {
            ["## \(title)"] + (items.isEmpty ? ["(none)"] : items) + [""]
        }
        let goals = section("Goals", ledger.goals.map { "- \($0)" })
        let constraints = section("Constraints", ledger.constraints.map { "- \($0)" })
        let decisions = section("Architectural Decisions", ledger.decisions.map { "- \($0.id): \($0.title) — \($0.rationale)" })
        let contracts = section("Interface Contracts", ledger.contracts.map { "- \($0.id): \($0.name) · \($0.location) · \($0.specification)" })
        fixedTop += goals + constraints + decisions + contracts

        let merged = ledger.tasks.filter { $0.status == .merged }
        let active = ledger.activePlan
        let activeTasks = active.map { ledger.tasks(inPlan: $0.id) } ?? []
        let earlier = merged.filter { $0.planID != active?.id }

        // Which merged tasks are given in full, most important first: what the running task builds on, the active plan's
        // work (newest first), then the newest earlier work.
        let needs = Set(task.flatMap { $0.planID == active?.id ? $0.definition.dependsOn : nil } ?? [])
        let dependencies = activeTasks.filter { $0.status == .merged && needs.contains($0.definition.id) }
        let activeMerged = Array(activeTasks.filter { $0.status == .merged && !needs.contains($0.definition.id) }.reversed())
        let recent = Array(earlier.suffix(recentInFull).reversed())
        var inFull: [UUID] = (dependencies + activeMerged + recent).map(\.id)
        var full = Set(inFull)

        // Earlier work as one line per task, oldest first; the oldest are only counted when even that is too much.
        var leftOut = 0

        func document() -> String {
            var lines = fixedTop
            if let active {
                lines.append("## This Plan")
                lines.append("Goal: \(clip(oneLine(active.plan.goal), goalLimit))")
                lines += activeTasks.flatMap { task in
                    task.status == .merged ? entry(task, full: full.contains(task.id))
                        : ["- \(task.definition.id): \(task.status.rawValue) — \(oneLine(task.definition.title))"]
                }
                lines.append("")
            }
            let shown = earlier.dropFirst(leftOut)
            if !earlier.isEmpty {
                lines.append("## Earlier Merged Work")
                if leftOut > 0 {
                    lines.append("(\(leftOut) older merged task\(leftOut == 1 ? "" : "s") not listed.)")
                }
                var plan: UUID?
                for task in shown {
                    if task.planID != plan {
                        plan = task.planID
                        let goal = ledger.plans.first { $0.id == task.planID }.map { clip(oneLine($0.plan.goal), goalLimit) }
                        lines.append("### \(goal.map { "Plan: \($0)" } ?? "Earlier work")")
                    }
                    lines += entry(task, full: full.contains(task.id))
                }
                lines.append("")
            }
            let condensed = merged.count - full.count - leftOut
            if condensed > 0 || leftOut > 0 {
                var note = "Some merged work is shortened to fit: "
                note += full.isEmpty ? "no task is given in full" : "\(full.count) task\(full.count == 1 ? " is" : "s are") given in full"
                if condensed > 0 { note += ", \(condensed) \(condensed == 1 ? "is" : "are") one line each" }
                if leftOut > 0 { note += ", \(leftOut) older \(leftOut == 1 ? "is" : "are") only counted" }
                note += ". Their changes are in the repository's code; read it when you need more."
                lines.append(note)
                lines.append("")
            }
            return lines.joined(separator: "\n")
        }

        var text = document()
        // Over the budget: the least important full entries become one line each, then the oldest earlier lines are only
        // counted, and only then does what the running task builds on lose its detail.
        while text.count > budget {
            if inFull.count > dependencies.count {
                full.remove(inFull.removeLast())
            } else if leftOut < earlier.count {
                // Most of what is over at once, so a long history doesn't take one pass per task.
                let over = text.count - budget
                leftOut = min(earlier.count, leftOut + max(1, over / 80))
            } else if let last = inFull.popLast() {
                full.remove(last)
            } else {
                break
            }
            text = document()
        }
        guard text.count <= budget else {
            let whole = (goals + constraints).joined(separator: "\n").count
            throw PromptError(message: "The project context needs \(text.count) characters, over the prompt budget of \(budget), even with "
                + "merged work shortened: its decisions (\(ledger.decisions.count), \(decisions.joined(separator: "\n").count) characters), "
                + "contracts (\(ledger.contracts.count), \(contracts.joined(separator: "\n").count) characters) and goals and "
                + "constraints (\(whole) characters) are always given whole. Shorten the goals and constraints in Settings › Repository.")
        }
        return text
    }

    /// One merged task: in full (summary, files, known issues), or one line.
    static func entry(_ task: AgentTask, full: Bool) -> [String] {
        let head = "- \(task.definition.id): merged — \(oneLine(task.definition.title))"
        let files = task.changedFiles
        guard full else { return [head + (files.isEmpty ? "" : " (\(files.count) file\(files.count == 1 ? "" : "s"))")] }
        var lines = [head]
        if let summary = task.report?.summary, !summary.isEmpty {
            lines.append("  Summary: \(clip(oneLine(summary), summaryLimit))")
        }
        if !files.isEmpty {
            let more = files.count > filesShown ? " (+\(files.count - filesShown) more)" : ""
            lines.append("  Changed: \(files.prefix(filesShown).joined(separator: ", "))\(more)")
        }
        if let issues = task.report?.knownIssues, !issues.isEmpty {
            lines.append("  Known issues: \(clip(issues.map(oneLine).joined(separator: "; "), issuesLimit))")
        }
        return lines
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}

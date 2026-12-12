import Foundation
import PlatformKit

public enum TaskStateMachine {
    /// SPEC §5.4, plus `failed -> queued` for a user-requested retry, `ready-to-merge -> verifying` when parallel
    /// lanes replay a candidate on a newer HEAD and verify it again before it merges, and `running`/`verifying ->
    /// queued` when Platform stopped during a task and the next launch resumes it (Engine+Durability) or a replayed
    /// candidate's re-review couldn't run for usage limits and its checks run again later (`Engine.holdUnreviewed`).
    public static func canTransition(from: TaskStatus, to: TaskStatus) -> Bool {
        if from == to { return true }
        switch (from, to) {
        case (.queued, .running), (.running, .verifying), (.verifying, .readyToMerge), (.readyToMerge, .merged):
            return true
        case (.readyToMerge, .verifying):
            return true
        case (.running, .queued), (.verifying, .queued):
            return true
        case (.queued, .failed), (.running, .failed), (.verifying, .failed), (.readyToMerge, .failed):
            return true
        case (.failed, .queued):
            return true
        default:
            return false
        }
    }
}

public struct LedgerError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The only writer of `ledger.json` (SPEC §7.1). Every write validates task transitions,
/// bumps the revision, lands atomically, and regenerates `PROJECT.md`.
public actor LedgerStore {
    public private(set) var ledger: Ledger
    private let paths: ProjectPaths

    public init(paths: ProjectPaths, projectID: String, repositoryPath: String, targetBranch: String) throws {
        self.paths = paths
        if let existing = try AtomicJSON.read(Ledger.self, from: paths.ledger) {
            guard existing.schemaVersion == 1 else {
                throw LedgerError("ledger.json has schema version \(existing.schemaVersion); this build reads version 1.")
            }
            ledger = existing
        } else {
            ledger = Ledger(projectID: projectID, repositoryPath: repositoryPath, targetBranch: targetBranch)
            try AtomicJSON.write(ledger, to: paths.ledger)
            try? Data(ProjectMarkdown.render(ledger).utf8).write(to: paths.projectMarkdown, options: .atomic)
        }
    }

    /// Applies `body` to a copy. If validation or the write fails, memory and disk are unchanged.
    @discardableResult
    public func update(_ body: @Sendable (inout Ledger) throws -> Void) throws -> Ledger {
        var next = ledger
        try body(&next)

        let previous = Dictionary(uniqueKeysWithValues: ledger.tasks.map { ($0.id, $0.status) })
        for task in next.tasks {
            guard let old = previous[task.id] else { continue }
            guard TaskStateMachine.canTransition(from: old, to: task.status) else {
                throw LedgerError("Task \(task.definition.id) cannot go from \(old.rawValue) to \(task.status.rawValue).")
            }
        }
        guard Set(next.tasks.map(\.id)).count == next.tasks.count else { throw LedgerError("Duplicate task IDs.") }

        next.revision = ledger.revision + 1
        next.updatedAt = Date()
        try AtomicJSON.write(next, to: paths.ledger)
        ledger = next
        try? Data(ProjectMarkdown.render(next).utf8).write(to: paths.projectMarkdown, options: .atomic)
        return next
    }
}

/// A proposal that would change something already in the ledger. Never applied automatically.
public struct PromotionConflict: Sendable, Equatable {
    public var kind: String        // "decision" or "contract"
    public var existingID: String
    public var title: String
}

extension Ledger {
    /// Promotes a merged task's proposals into the shared context (SPEC §7.1: only on merge,
    /// exactly once). A proposal whose title or name matches an existing entry is not applied;
    /// it is returned so the user can decide.
    public mutating func promote(_ report: TaskReport, sourceTaskID: String) -> [PromotionConflict] {
        var conflicts: [PromotionConflict] = []
        func normalized(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

        for proposal in report.proposedDecisions {
            if let existing = decisions.first(where: { normalized($0.title) == normalized(proposal.title) }) {
                if existing.rationale != proposal.rationale {
                    conflicts.append(PromotionConflict(kind: "decision", existingID: existing.id, title: proposal.title))
                }
                continue
            }
            decisions.append(Decision(id: String(format: "D%03d", decisions.count + 1), title: proposal.title,
                                      rationale: proposal.rationale, sourceTaskID: sourceTaskID))
        }
        for proposal in report.proposedContracts {
            if let existing = contracts.first(where: { normalized($0.name) == normalized(proposal.name) }) {
                if existing.specification != proposal.specification || existing.location != proposal.location {
                    conflicts.append(PromotionConflict(kind: "contract", existingID: existing.id, title: proposal.name))
                }
                continue
            }
            contracts.append(InterfaceContract(id: String(format: "C%03d", contracts.count + 1), name: proposal.name,
                                               location: proposal.location, specification: proposal.specification,
                                               sourceTaskID: sourceTaskID))
        }
        return conflicts
    }

    mutating func updateTask(_ id: UUID, _ body: (inout AgentTask) -> Void) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { throw LedgerError("Unknown task \(id).") }
        body(&tasks[index])
    }

    mutating func updatePlan(_ id: UUID, _ body: (inout ApprovedPlan) -> Void) throws {
        guard let index = plans.firstIndex(where: { $0.id == id }) else { throw LedgerError("Unknown plan \(id).") }
        body(&plans[index])
    }
}

/// The generated, human-readable view of the ledger (SPEC §7.2), complete: what a prompt carries is shaped from the
/// same ledger by `PromptContext`. Failed tasks never appear as context; only merged work does.
public enum ProjectMarkdown {
    public static func render(_ ledger: Ledger) -> String {
        var lines: [String] = ["# Project Context", ""]
        func section(_ title: String, _ items: [String]) {
            lines.append("## \(title)")
            lines.append(contentsOf: items.isEmpty ? ["(none)"] : items)
            lines.append("")
        }
        section("Goals", ledger.goals.map { "- \($0)" })
        section("Constraints", ledger.constraints.map { "- \($0)" })
        section("Architectural Decisions", ledger.decisions.map { "- \($0.id): \($0.title) — \($0.rationale)" })
        section("Interface Contracts", ledger.contracts.map { "- \($0.id): \($0.name) · \($0.location) · \($0.specification)" })

        var progress: [String] = []
        for plan in ledger.plans {
            for task in ledger.tasks(inPlan: plan.id) where task.status == .merged || plan.id == ledger.activePlanID {
                var line = "- \(task.definition.id): \(task.status.rawValue) — \(task.definition.title)"
                if task.status == .merged, let summary = task.report?.summary { line += " — \(summary)" }
                progress.append(line)
            }
        }
        section("Task Progress", progress)
        lines.append("## Context Revision")
        lines.append("\(ledger.revision)")
        return lines.joined(separator: "\n") + "\n"
    }
}

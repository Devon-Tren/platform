import Foundation
import PlatformKit

public struct MergeError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    /// The candidate itself is no longer mergeable (as opposed to the repository being busy).
    public var invalidatesCandidate: Bool
    /// The target branch gained commits on top of the task's base (the user's own): the candidate can be replayed.
    public var targetAdvanced: Bool
    public init(_ message: String, invalidatesCandidate: Bool = false, targetAdvanced: Bool = false) {
        self.message = message
        self.invalidatesCandidate = invalidatesCandidate
        self.targetAdvanced = targetAdvanced
    }
    public var description: String { message }
}

public enum JournalResolution: Sendable, Equatable {
    /// HEAD is the candidate: the merge happened; finish the ledger transaction.
    case merged
    /// HEAD is still the base: the merge never happened; drop the journal.
    case neverHappened
    /// Anything else needs a person.
    case manual(String)
}

/// Fast-forward-only integration with a durable journal (SPEC §6). No auto-resolve, rebase
/// or force, ever.
public struct MergeManager: Sendable {
    public var git: GitManager
    public var paths: ProjectPaths

    public init(git: GitManager, paths: ProjectPaths) {
        self.git = git
        self.paths = paths
    }

    /// Re-checks everything, writes the journal, merges, and asserts the result. The caller
    /// records the merge in the ledger and then calls `clearJournal()`.
    public func merge(task: AgentTask, plan: ApprovedPlan, repository: String, currentConfigHash: String) async throws {
        guard task.status == .readyToMerge else { throw MergeError("Task \(task.definition.id) is not ready to merge.") }
        guard let candidate = task.candidateCommit, let base = task.baseCommit, let worktree = task.worktreePath else {
            throw MergeError("Task \(task.definition.id) has no candidate commit.", invalidatesCandidate: true)
        }
        guard let verification = task.verification, verification.passed else {
            throw MergeError("Task \(task.definition.id) has not passed verification.", invalidatesCandidate: true)
        }
        guard verification.commit == candidate else {
            throw MergeError("The verified commit is not the candidate commit.", invalidatesCandidate: true)
        }
        guard verification.configHash == plan.configHash, currentConfigHash == plan.configHash else {
            throw MergeError("The configuration changed after this candidate was verified.", invalidatesCandidate: true)
        }
        if FileManager.default.fileExists(atPath: paths.pendingMerge.path) {
            throw MergeError("An earlier merge was interrupted and has not been reconciled.")
        }

        // Your uncommitted edits may stay: a fast-forward that would overwrite them is refused by git itself.
        let root = try await git.inspect(repository)
        let problems = root.problems(targetBranch: plan.targetBranch, allowUncommitted: true)
        guard problems.isEmpty else { throw MergeError("The repository is not ready: \(problems.joined(separator: " "))") }
        if let head = root.head, head != base, (try? await git.isAncestor(base, of: head, in: repository)) == true {
            throw MergeError("\(plan.targetBranch) gained commits (\(head.prefix(8))) while \(task.definition.id) was being checked.",
                             invalidatesCandidate: true, targetAdvanced: true)
        }
        guard root.head == plan.expectedTargetHead, root.head == base else {
            throw MergeError("\(plan.targetBranch) moved since this task started (expected \(plan.expectedTargetHead.prefix(8)), found \((root.head ?? "none").prefix(8))). Restore it or abort the plan.")
        }

        let candidateState: RepositoryState
        do { candidateState = try await git.inspect(worktree) } catch {
            throw MergeError("The task's worktree is missing or unreadable.", invalidatesCandidate: true)
        }
        guard candidateState.head == candidate, candidateState.isClean else {
            throw MergeError("The task's worktree no longer matches the verified candidate.", invalidatesCandidate: true)
        }

        try AtomicJSON.write(MergeJournal(taskID: task.id, targetBranch: plan.targetBranch, baseCommit: base, candidateCommit: candidate),
                             to: paths.pendingMerge)
        do {
            try await git.mergeFastForwardOnly(repository: repository, candidate: candidate)
        } catch {
            // Nothing moved if git refused; confirm before dropping the journal.
            if (try? await git.head(repository)) == base { clearJournal() }
            throw MergeError("Fast-forward merge failed: \(error)")
        }
        guard try await git.head(repository) == candidate else {
            throw MergeError("After merging, HEAD is not the candidate commit. Inspect the repository by hand.")
        }
    }

    public func clearJournal() {
        try? FileManager.default.removeItem(at: paths.pendingMerge)
    }

    public func pendingJournal() -> MergeJournal? {
        (try? AtomicJSON.read(MergeJournal.self, from: paths.pendingMerge)) ?? nil
    }

    public func resolve(_ journal: MergeJournal, repository: String) async -> JournalResolution {
        guard let head = try? await git.head(repository) else { return .manual("Could not read HEAD.") }
        if head == journal.candidateCommit { return .merged }
        if head == journal.baseCommit { return .neverHappened }
        return .manual("HEAD (\(head.prefix(8))) is neither the base nor the candidate of the interrupted merge.")
    }

    /// Worktree and branch removal after a merge. A failure here never undoes the merge.
    public func cleanUp(task: AgentTask, repository: String) async -> String? {
        do {
            if let worktree = task.worktreePath { try await git.removeWorktree(repository: repository, path: worktree) }
            if let branch = task.branch { try await git.deleteBranch(repository: repository, branch: branch, force: false) }
            return nil
        } catch {
            return "\(error)"
        }
    }
}

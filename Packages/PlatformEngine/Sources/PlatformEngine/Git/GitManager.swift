import Foundation
import PlatformKit

public struct GitError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public struct GitOutput: Sendable {
    public var stdout: String
    public var stderr: String
    public var status: ExitStatus
    public var succeeded: Bool { status.isCleanSuccess }
}

/// What the host sees when it looks at a repository or worktree (SPEC §6 preflight).
public struct RepositoryState: Sendable, Equatable {
    public var root: String
    /// `nil` when HEAD is detached.
    public var branch: String?
    /// `nil` when the repository has no commits.
    public var head: String?
    /// Porcelain v1 entries ("?? path", " M path"). Empty means clean (tracked + non-ignored).
    public var dirtyEntries: [String]
    /// "merge", "rebase", "cherry-pick", … when one is in progress.
    public var operationInProgress: String?

    public var isClean: Bool { dirtyEntries.isEmpty }

    /// Reasons this repository cannot take or continue a plan. Empty means ready.
    /// `allowUncommitted`: the user's own edits in the working tree don't block work that happens in worktrees.
    public func problems(targetBranch: String?, allowUncommitted: Bool = false) -> [String] {
        var problems: [String] = []
        if head == nil { problems.append("The repository has no commits.") }
        if branch == nil {
            problems.append("HEAD is detached.")
        } else if let targetBranch, branch != targetBranch {
            problems.append("On branch \"\(branch ?? "")\", expected \"\(targetBranch)\".")
        }
        if let operationInProgress { problems.append("A \(operationInProgress) is in progress.") }
        if !isClean, !allowUncommitted {
            let sample = dirtyEntries.prefix(3).joined(separator: ", ")
            problems.append("The working tree has \(dirtyEntries.count) uncommitted change\(dirtyEntries.count == 1 ? "" : "s") (\(sample)\(dirtyEntries.count > 3 ? ", …" : "")).")
        }
        return problems
    }
}

/// Every git call the host makes. The agent never commits, branches or merges; this does.
public struct GitManager: Sendable {
    public let git: String
    public let environment: [String: String]

    public init(git: String, childPATH: String) {
        self.git = git
        var environment = ShellEnvironment.childEnvironment(path: childPATH)
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // Reads such as `git status` would otherwise refresh and rewrite the index, holding .git/index.lock while
        // they do; a commit you make in a terminal at that moment fails with "index.lock: File exists".
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["LC_ALL"] = "C"
        self.environment = environment
    }

    // MARK: Running

    /// `extra`: variables added to the child environment for this call (e.g. `GIT_INDEX_FILE`).
    public func run(_ arguments: [String], in directory: String, timeout: Duration = .seconds(120),
                    network: Bool = false, extra: [String: String] = [:]) async throws -> GitOutput {
        let output = try await Subprocess.run(SpawnRequest(
            executable: git, arguments: arguments, cwd: directory,
            environment: (network ? networkEnvironment : environment).merging(extra) { $1 }, timeout: timeout
        ))
        return GitOutput(
            stdout: output.stdout.joined(separator: "\n"),
            stderr: output.stderr.joined(separator: "\n"),
            status: output.status
        )
    }

    /// Runs git and throws unless it exits 0.
    @discardableResult
    public func check(_ arguments: [String], in directory: String, timeout: Duration = .seconds(120)) async throws -> String {
        let output = try await run(arguments, in: directory, timeout: timeout)
        guard output.succeeded else {
            let detail = output.stderr.isEmpty ? output.stdout : output.stderr
            throw GitError("git \(arguments.prefix(3).joined(separator: " ")) failed: \(detail.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return output.stdout
    }

    // MARK: Inspection

    public func inspect(_ path: String) async throws -> RepositoryState {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GitError("\(path) is not a directory.")
        }
        let top = try await run(["rev-parse", "--show-toplevel"], in: path)
        guard top.succeeded, !top.stdout.isEmpty else { throw GitError("\(path) is not inside a git repository.") }
        let root = top.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let branchOutput = try await run(["symbolic-ref", "--short", "-q", "HEAD"], in: root)
        let branch = branchOutput.succeeded ? branchOutput.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let headOutput = try await run(["rev-parse", "-q", "--verify", "HEAD^{commit}"], in: root)
        let head = headOutput.succeeded ? headOutput.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil

        let status = try await check(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: root)
        let entries = status.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)

        var operation: String?
        for (marker, name) in [("MERGE_HEAD", "merge"), ("rebase-merge", "rebase"), ("rebase-apply", "rebase"),
                               ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect")] {
            let located = try await run(["rev-parse", "--git-path", marker], in: root)
            guard located.succeeded else { continue }
            var markerPath = located.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !markerPath.hasPrefix("/") { markerPath = (root as NSString).appendingPathComponent(markerPath) }
            if FileManager.default.fileExists(atPath: markerPath) {
                operation = name
                break
            }
        }
        return RepositoryState(root: root, branch: branch?.isEmpty == true ? nil : branch, head: head,
                               dirtyEntries: entries, operationInProgress: operation)
    }

    public func head(_ path: String) async throws -> String {
        try await check(["rev-parse", "--verify", "HEAD^{commit}"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func commitExists(_ sha: String, in path: String) async -> Bool {
        (try? await run(["cat-file", "-e", "\(sha)^{commit}"], in: path))?.succeeded ?? false
    }

    public func branchExists(_ branch: String, in path: String) async -> Bool {
        (try? await run(["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], in: path))?.succeeded ?? false
    }

    // MARK: Worktrees

    public func addWorktree(repository: String, branch: String, path: String, base: String) async throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try await check(["worktree", "add", "-b", branch, path, base], in: repository)
    }

    /// A worktree at `commit` with no branch, for running commands on a commit without touching any branch.
    public func addDetachedWorktree(repository: String, path: String, commit: String) async throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try await check(["worktree", "add", "--detach", path, commit], in: repository)
    }

    /// Removes the worktree directory and its registration. Never fails on an already-missing one.
    public func removeWorktree(repository: String, path: String) async throws {
        if FileManager.default.fileExists(atPath: path) {
            try await check(["worktree", "remove", "--force", path], in: repository)
        }
        try await check(["worktree", "prune"], in: repository)
    }

    public func deleteBranch(repository: String, branch: String, force: Bool) async throws {
        guard await branchExists(branch, in: repository) else { return }
        try await check(["branch", force ? "-D" : "-d", branch], in: repository)
    }

    // MARK: Candidate

    /// Stages everything, checks for whitespace errors and conflict markers, and commits as
    /// the host. Returns the new commit. Throws when there is nothing to commit.
    public func commitCandidate(worktree: String, message: String) async throws -> String {
        let unstagedCheck = try await run(["diff", "--check"], in: worktree)
        guard unstagedCheck.succeeded else {
            throw GitError("git diff --check found problems:\n\(unstagedCheck.stdout.prefix(2000))")
        }
        try await check(["add", "-A"], in: worktree)
        let stagedCheck = try await run(["diff", "--cached", "--check"], in: worktree)
        guard stagedCheck.succeeded else {
            throw GitError("git diff --cached --check found problems (whitespace errors or conflict markers):\n\(stagedCheck.stdout.prefix(2000))")
        }
        let quiet = try await run(["diff", "--cached", "--quiet"], in: worktree)
        if quiet.status.exitCode == 0 { throw GitError("The agent finished without changing any files.") }

        var arguments: [String] = []
        // Use the user's identity when they have one; never block on signing or run repo hooks.
        let name = try await run(["config", "user.name"], in: worktree)
        let email = try await run(["config", "user.email"], in: worktree)
        if !name.succeeded || name.stdout.isEmpty { arguments += ["-c", "user.name=Platform"] }
        if !email.succeeded || email.stdout.isEmpty { arguments += ["-c", "user.email=platform@localhost"] }
        arguments += ["-c", "commit.gpgsign=false", "commit", "--no-verify", "-q", "-m", message]
        try await check(arguments, in: worktree)
        return try await head(worktree)
    }

    /// Records the worktree's files as they are now (tracked and new, never ignored ones) as a commit on top of `base`,
    /// kept under `ref` in `repository`: unfinished work a later attempt continues from (`applyUncommitted`). Never
    /// merged. It goes through a private copy of the index, so the worktree's own index, HEAD and files are untouched
    /// and an agent can keep working while it runs. Returns the commit, the one already under `ref` when nothing changed
    /// since, or nil when the files match `base`.
    public func saveProgress(worktree: String, base: String, ref: String, repository: String, message: String) async throws -> String? {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("platform-progress-\(UUID().uuidString).index").path
        defer { try? FileManager.default.removeItem(atPath: index) }
        // Starting from the worktree's own index keeps git's record of unchanged files, so only edited files are read.
        let ownIndex = try await check(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: worktree)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if (try? FileManager.default.copyItem(atPath: ownIndex, toPath: index)) == nil {
            _ = try await run(["read-tree", base], in: worktree, extra: ["GIT_INDEX_FILE": index])
        }
        let privateIndex = ["GIT_INDEX_FILE": index]
        let added = try await run(["add", "-A"], in: worktree, timeout: .seconds(300), extra: privateIndex)
        guard added.succeeded else { throw GitError("git add (saving progress) failed: \(added.stderr)") }
        let written = try await run(["write-tree"], in: worktree, extra: privateIndex)
        guard written.succeeded else { throw GitError("git write-tree (saving progress) failed: \(written.stderr)") }
        let tree = written.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if tree == (try await check(["rev-parse", "\(base)^{tree}"], in: worktree)).trimmingCharacters(in: .whitespacesAndNewlines) {
            return nil
        }
        let kept = try await run(["rev-parse", "--verify", "-q", ref], in: repository)
        let previous = kept.succeeded ? kept.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if let previous {
            let sameTree = try await run(["rev-parse", "\(previous)^{tree}"], in: repository)
            let sameBase = try await run(["rev-parse", "\(previous)^"], in: repository)
            if sameTree.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == tree,
               sameBase.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == base { return previous }
        }
        let identity = try await hostIdentity(in: worktree)
        let commit = try await check(identity + ["commit-tree", tree, "-p", base, "-m", message], in: worktree)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try await check(["update-ref", ref, commit], in: repository)
        return commit
    }

    /// Identity flags for host-made commits when the user has none configured; never signing.
    func hostIdentity(in directory: String) async throws -> [String] {
        var arguments: [String] = []
        let name = try await run(["config", "user.name"], in: directory)
        let email = try await run(["config", "user.email"], in: directory)
        if !name.succeeded || name.stdout.isEmpty { arguments += ["-c", "user.name=Platform"] }
        if !email.succeeded || email.stdout.isEmpty { arguments += ["-c", "user.email=platform@localhost"] }
        return arguments + ["-c", "commit.gpgsign=false"]
    }

    /// `ancestor` is `commit` or one of its ancestors.
    public func isAncestor(_ ancestor: String, of commit: String, in repository: String) async throws -> Bool {
        try await run(["merge-base", "--is-ancestor", ancestor, commit], in: repository).succeeded
    }

    /// Keeps a commit reachable under a host-owned ref (`refs/platform/…`), or drops it (`commit` nil).
    public func pin(_ ref: String, to commit: String?, in repository: String) async throws {
        if let commit { try await check(["update-ref", ref, commit], in: repository) }
        else { _ = try await run(["update-ref", "-d", ref], in: repository) }
    }

    /// Puts an earlier attempt's changes back into a fresh worktree, uncommitted, so a repair attempt continues
    /// from them. Returns false, leaving the worktree clean at its base, when they no longer apply.
    public func applyUncommitted(_ commit: String, worktree: String) async throws -> Bool {
        let picked = try await run(["cherry-pick", "--no-commit", commit], in: worktree)
        _ = try? await run(["cherry-pick", "--quit"], in: worktree)
        guard picked.succeeded else {
            try await check(["reset", "--hard", "-q"], in: worktree)
            try await check(["clean", "-fdq"], in: worktree)
            return false
        }
        try await check(["reset", "-q"], in: worktree)   // unstaged: the host stages everything when it commits
        return true
    }

    /// Like `applyUncommitted`, but where the commit conflicts with the worktree's HEAD (work that merged meanwhile), the
    /// conflicted files keep git's markers for the agent to resolve, and the rest applies as usual. Returns the conflicted
    /// paths ([] when it applied cleanly), or nil when it could not apply at all (the worktree is then clean again).
    public func applyKeepingConflicts(_ commit: String, worktree: String) async throws -> [String]? {
        let picked = try await run(["cherry-pick", "--no-commit", commit], in: worktree)
        let unmerged = picked.succeeded ? [] : ((try? await check(["diff", "--name-only", "--diff-filter=U", "-z"], in: worktree)) ?? "")
            .split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        _ = try? await run(["cherry-pick", "--quit"], in: worktree)
        guard picked.succeeded || !unmerged.isEmpty else {
            try await check(["reset", "--hard", "-q"], in: worktree)
            try await check(["clean", "-fdq"], in: worktree)
            return nil
        }
        try await check(["reset", "-q"], in: worktree)   // unstaged, markers and all: the host stages everything when it commits
        return unmerged
    }

    /// Replays the worktree's task commit on top of `newBase` (the target branch moved under it).
    /// Returns the new candidate, or nil when it no longer applies (the rebase is undone).
    /// `from`: the commit the task's own work sits on. Only the commits after it are replayed, so a task that started on
    /// another task's unmerged candidate (stacking) never carries that candidate along.
    public func rebaseCandidate(worktree: String, onto newBase: String, from oldBase: String? = nil) async throws -> String? {
        let identity = try await hostIdentity(in: worktree)
        let range = oldBase.map { ["--onto", newBase, $0] } ?? [newBase]
        let rebased = try await run(identity + ["rebase", "--no-verify", "-q"] + range, in: worktree, timeout: .seconds(300))
        guard rebased.succeeded else {
            _ = try? await run(["rebase", "--abort"], in: worktree)
            return nil
        }
        return try await head(worktree)
    }

    public func changedFiles(repository: String, base: String, candidate: String) async throws -> [TaskDiff.File] {
        let raw = try await check(["diff", "--name-status", "-z", "--no-renames", base, candidate], in: repository)
        let fields = raw.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var files: [TaskDiff.File] = []
        var index = 0
        while index + 1 < fields.count {
            files.append(TaskDiff.File(status: fields[index], path: fields[index + 1]))
            index += 2
        }
        return files
    }

    /// Always between immutable SHAs, so the reviewed diff is exactly what was verified.
    public func diff(repository: String, taskID: UUID, base: String, candidate: String) async throws -> TaskDiff {
        let stat = try await check(["diff", "--stat", base, candidate], in: repository)
        let files = try await changedFiles(repository: repository, base: base, candidate: candidate)
        let unified = try await check(["diff", "--no-ext-diff", "--no-textconv", "--no-color", base, candidate], in: repository)
        return TaskDiff(
            taskID: taskID, baseCommit: base, candidateCommit: candidate, stat: stat, files: files, unified: unified,
            verificationSurface: files.map(\.path).filter(VerificationSurface.matches)
        )
    }

    // MARK: Remotes (only ever started by the user)

    /// Fetch, pull and push need the user's SSH agent and must fail instead of waiting for a prompt.
    var networkEnvironment: [String: String] {
        var environment = self.environment
        if let socket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] { environment["SSH_AUTH_SOCK"] = socket }
        environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        return environment
    }

    /// Removes a user name or token from a remote URL ("https://me:token@host/x" → "https://host/x").
    public static func redact(_ text: String) -> String {
        text.replacingOccurrences(of: #"(://)[^/@\s]+@"#, with: "$1", options: .regularExpression)
    }

    /// Tracked files and untracked ones git doesn't ignore, relative to `root`, sorted, at most `limit`. A tracked file
    /// deleted from the working tree is left out.
    public func files(_ root: String, limit: Int) async throws -> (paths: [String], truncated: Bool) {
        let listed = try await check(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], in: root, timeout: .seconds(30))
        var seen = Set<String>()
        var paths: [String] = []
        for entry in listed.split(separator: "\0", omittingEmptySubsequences: true) {
            let path = String(entry)
            guard seen.insert(path).inserted, FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(path)) else { continue }
            paths.append(path)
        }
        paths.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        return (Array(paths.prefix(limit)), paths.count > limit)
    }

    /// Find in Files: `git grep` over the files git doesn't ignore (tracked and untracked), text files only, at most
    /// `FileSearchResults.perFile` lines a file and `FileSearchResults.limit` in all. A query git can't read (a broken
    /// regular expression) comes back as a problem, not an error.
    public func search(_ root: String, _ query: FileSearchQuery) async throws -> FileSearchResults {
        var result = FileSearchResults(repositoryPath: root, query: query, hits: [], truncated: false)
        guard !query.text.isEmpty else { return result }
        var arguments = ["grep", "-n", "-I", "-z", "--untracked", "--no-color", "--max-count", "\(FileSearchResults.perFile)"]
        if !query.matchCase { arguments.append("-i") }
        if query.wholeWord { arguments.append("-w") }
        arguments.append(query.regex ? "-E" : "-F")
        arguments += ["-e", query.text, "--"]
        let output = try await run(arguments, in: root, timeout: .seconds(20))
        // 1 is "nothing matched"; anything else that isn't 0 is git refusing the query.
        if output.status.timedOut {
            result.problem = "The search took too long. Try more specific text."
            return result
        }
        guard output.succeeded || output.status.exitCode == 1 else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            result.problem = detail.isEmpty ? "git grep couldn't run this search." : detail.replacingOccurrences(of: "fatal: ", with: "")
            return result
        }
        (result.hits, result.truncated) = Self.parseGrep(output.stdout, limit: FileSearchResults.limit)
        return result
    }

    /// `git grep -n -z` lines: path NUL line NUL text.
    static func parseGrep(_ output: String, limit: Int) -> ([FileSearchResults.Hit], Bool) {
        var hits: [FileSearchResults.Hit] = []
        var perFile: [String: Int] = [:]
        var truncated = false
        for record in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = record.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, let line = Int(fields[1]) else { continue }
            guard hits.count < limit else { truncated = true; break }
            let path = String(fields[0])
            perFile[path, default: 0] += 1
            if perFile[path]! >= FileSearchResults.perFile { truncated = true }
            var text = String(fields[2]).replacingOccurrences(of: "\t", with: "    ")
            if text.count > FileSearchResults.lineLength { text = String(text.prefix(FileSearchResults.lineLength)) + "…" }
            hits.append(.init(path: path, line: line, text: text))
        }
        return (hits, truncated)
    }

    public func overview(_ root: String) async throws -> GitOverview {
        let state = try await inspect(root)
        var overview = GitOverview(branch: state.branch, head: state.head)

        let upstream = try await run(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], in: root)
        if upstream.succeeded { overview.upstream = upstream.stdout.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        var unpushed = Set<String>()
        if overview.upstream != nil {
            let counts = try await run(["rev-list", "--left-right", "--count", "HEAD...@{u}"], in: root)
            let parts = counts.stdout.split(whereSeparator: { $0 == "\t" || $0 == " " }).compactMap { Int($0) }
            if parts.count == 2 { overview.ahead = parts[0]; overview.behind = parts[1] }
            let list = try await run(["rev-list", "@{u}..HEAD"], in: root)
            unpushed = Set(list.stdout.split(separator: "\n").map(String.init))
        }

        let remotes = try await run(["remote", "-v"], in: root)
        for line in remotes.stdout.split(separator: "\n") where line.hasSuffix("(fetch)") {
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if fields.count >= 2 { overview.remotes.append(.init(name: String(fields[0]), url: Self.redact(String(fields[1])))) }
        }

        if state.head != nil {
            let log = try await run(["log", "-n", "30", "--format=%H%x1f%s%x1f%an%x1f%at%x1e"], in: root)
            for record in log.stdout.split(separator: "\u{1e}") {
                let f = record.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
                guard f.count == 4 else { continue }
                overview.commits.append(.init(sha: f[0], subject: f[1], author: f[2],
                                              date: Date(timeIntervalSince1970: TimeInterval(f[3]) ?? 0), unpushed: unpushed.contains(f[0])))
            }
        }

        let status = try await check(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: root)
        let fields = status.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var i = 0
        while i < fields.count {
            let entry = fields[i]
            i += 1
            guard entry.count > 3 else { continue }
            let xy = Array(entry.prefix(2))
            let path = String(entry.dropFirst(3))
            if xy[0] == "R" || xy[0] == "C" { i += 1 }   // the original path follows a rename
            if xy == ["?", "?"] {
                overview.changes.append(.init(code: "?", path: path, staged: false))
            } else {
                let staged = xy[0] != " "
                let letter = xy.contains("U") ? "U" : String(staged ? xy[0] : xy[1])
                overview.changes.append(.init(code: letter, path: path, staged: staged))
            }
        }

        let fetchHead = try await run(["rev-parse", "--git-path", "FETCH_HEAD"], in: root)
        if fetchHead.succeeded {
            var path = fetchHead.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.hasPrefix("/") { path = (root as NSString).appendingPathComponent(path) }
            overview.lastFetch = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        overview.refreshedAt = Date()
        return overview
    }

    /// Never forces and never rewrites history: pull only fast-forwards, push only adds commits.
    /// Returns a one-line summary.
    public func perform(_ action: GitAction, in root: String) async throws -> String {
        let state = try await inspect(root)
        func remote(for branch: String) async throws -> String {
            let configured = try await run(["config", "--get", "branch.\(branch).remote"], in: root)
            if configured.succeeded, let name = configured.stdout.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { return name }
            let remotes = try await run(["remote"], in: root).stdout.split(separator: "\n").map(String.init)
            if remotes.contains("origin") { return "origin" }
            guard let first = remotes.first else {
                throw GitError("This repository has no remote. Add one with `git remote add origin <url>`.")
            }
            return first
        }
        func network(_ arguments: [String]) async throws -> String {
            let output = try await run(arguments, in: root, timeout: .seconds(180), network: true)
            guard output.succeeded else {
                let detail = (output.stderr.isEmpty ? output.stdout : output.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                let lines = detail.split(separator: "\n").suffix(4).joined(separator: "\n")
                throw GitError(Self.redact(lines.isEmpty ? "git \(arguments.first ?? "") failed." : lines))
            }
            return output.stderr + output.stdout
        }

        switch action {
        case .fetch:
            guard let branch = state.branch else { _ = try await network(["fetch", "--prune"]); return "Fetched." }
            let name = try await remote(for: branch)
            _ = try await network(["fetch", "--prune", name])
            return "Fetched from \(name)."
        case .pull:
            guard let branch = state.branch else { throw GitError("HEAD is detached; check out a branch to pull.") }
            let upstream = try await run(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], in: root)
            guard upstream.succeeded else { throw GitError("\(branch) has no upstream branch to pull from. Push it first.") }
            let output = try await network(["pull", "--ff-only", "--no-rebase"])
            return output.contains("Already up to date") ? "Already up to date." : "Pulled into \(branch)."
        case .push:
            guard let branch = state.branch else { throw GitError("HEAD is detached; check out a branch to push.") }
            guard state.head != nil else { throw GitError("There are no commits to push.") }
            let name = try await remote(for: branch)
            let merge = try await run(["config", "--get", "branch.\(branch).merge"], in: root)
            if merge.succeeded, let ref = merge.stdout.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                _ = try await network(["push", "--no-verify", name, "HEAD:\(ref)"])
                return "Pushed \(branch) to \(name)/\(ref.replacingOccurrences(of: "refs/heads/", with: ""))."
            }
            _ = try await network(["push", "--no-verify", "--set-upstream", name, "HEAD:refs/heads/\(branch)"])
            return "Pushed \(branch) to \(name)/\(branch) and set it as the upstream."
        }
    }

    // MARK: Merge

    public func mergeFastForwardOnly(repository: String, candidate: String) async throws {
        try await check(["merge", "--ff-only", "--no-overwrite-ignore", candidate], in: repository)
    }
}

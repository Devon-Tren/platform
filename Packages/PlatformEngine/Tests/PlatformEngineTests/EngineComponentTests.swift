import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// A disposable git repository in the temp directory.
struct TempRepo {
    let root: String
    let support: URL
    let git = GitManager(git: "/usr/bin/git", childPATH: "/usr/bin:/bin:/usr/sbin:/sbin")

    init() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("platform-test-\(UUID().uuidString)")
        let repo = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        root = repo.resolvingSymlinksInPath().path
        support = base.appendingPathComponent("support")
        try await git.check(["init", "-q", "-b", "main"], in: root)
        try await git.check(["config", "user.name", "Test"], in: root)
        try await git.check(["config", "user.email", "test@example.invalid"], in: root)
        try write("README.md", "hello\n")
        try write(".gitignore", "ignored/\n")
        try await git.check(["add", "-A"], in: root)
        try await git.check(["commit", "-q", "-m", "initial"], in: root)
    }

    func write(_ path: String, _ text: String, in directory: String? = nil) throws {
        let url = URL(fileURLWithPath: directory ?? root).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }

    var paths: ProjectPaths { ProjectPaths(supportDirectory: support, projectID: "test") }

    func config(verification: [CommandSpec]) -> ProjectConfig {
        var config = ProjectConfig(repositoryPath: root, targetBranch: "main", executables: ["git": "/usr/bin/git"],
                                   childPATH: "/usr/bin:/bin:/usr/sbin:/sbin", orchestrator: ModelSelection(provider: .codex))
        config.verificationCommands = verification
        return config
    }

    /// A worktree with one host-committed change, as the scheduler would leave it.
    func candidate(taskID: UUID = UUID(), file: String = "src/new.txt") async throws -> (task: AgentTask, base: String, candidate: String, worktree: String) {
        let base = try await git.head(root)
        let worktree = paths.worktree(taskID).path
        let branch = "platform/task-\(taskID.uuidString.lowercased())"
        try await git.addWorktree(repository: root, branch: branch, path: worktree, base: base)
        try write(file, "content\n", in: worktree)
        let candidate = try await git.commitCandidate(worktree: worktree, message: "platform: T1 - test")
        var task = AgentTask(id: taskID, definition: TaskDefinition(id: "T1", title: "test", description: "d", agent: .codex, acceptanceCriteria: ["c"]), planID: UUID())
        task.worktreePath = worktree
        task.branch = branch
        task.baseCommit = base
        task.candidateCommit = candidate
        return (task, base, candidate, worktree)
    }
}

private func sh(_ id: String, _ script: String, timeout: Int = 30) -> CommandSpec {
    CommandSpec(id: id, executable: "/bin/sh", arguments: ["-c", script], timeoutSeconds: timeout)
}

@Suite(.timeLimit(.minutes(2)))
struct GitManagerTests {
    @Test func preflightRejectsDirtyDetachedAndWrongBranch() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        var state = try await repo.git.inspect(repo.root)
        #expect(state.problems(targetBranch: "main").isEmpty)
        #expect(state.branch == "main")
        #expect(!state.problems(targetBranch: "release").isEmpty)

        try repo.write("untracked.txt", "x")
        state = try await repo.git.inspect(repo.root)
        #expect(!state.isClean)
        #expect(state.problems(targetBranch: "main").count == 1)

        try FileManager.default.removeItem(atPath: repo.root + "/untracked.txt")
        try repo.write("ignored/file.txt", "x")            // ignored files do not make it dirty
        #expect(try await repo.git.inspect(repo.root).isClean)

        try await repo.git.check(["checkout", "-q", "--detach"], in: repo.root)
        state = try await repo.git.inspect(repo.root)
        #expect(state.branch == nil)
        #expect(state.problems(targetBranch: "main").contains("HEAD is detached."))
    }

    /// Platform reads the repository you also use from a terminal, so its reads never take the index lock.
    @Test func readingTheRepositoryLeavesTheIndexAlone() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        #expect(repo.git.environment["GIT_OPTIONAL_LOCKS"] == "0")
        // A tracked file with a new timestamp and the same content: a plain `git status` would rewrite the index.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: repo.root + "/README.md")
        let index = URL(fileURLWithPath: repo.root + "/.git/index")
        let before = try Data(contentsOf: index)
        #expect(try await repo.git.inspect(repo.root).isClean)
        _ = try await repo.git.check(["status", "--porcelain"], in: repo.root)
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func rejectsNonRepositoriesAndEmptyRepositories() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("platform-norepo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let git = GitManager(git: "/usr/bin/git", childPATH: "/usr/bin:/bin")
        await #expect(throws: GitError.self) { _ = try await git.inspect(directory.path) }
        try await git.check(["init", "-q", "-b", "main"], in: directory.path)
        let state = try await git.inspect(directory.path)
        #expect(state.head == nil)
        #expect(state.problems(targetBranch: "main").contains("The repository has no commits."))
    }

    @Test func findInFilesSearchesTrackedAndUntrackedTextButNotIgnored() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        try repo.write("src/a.swift", "let total = 1\nlet Totals = [total]\n\tprint(total)\n")
        try repo.write("notes: today.txt", "total here too\n")  // a colon in the name survives -z
        try repo.write("ignored/b.swift", "let total = 2\n")
        try Data([0, 1, 2, 116, 111, 116, 97, 108]).write(to: URL(fileURLWithPath: repo.root).appendingPathComponent("blob.bin"))

        let found = try await repo.git.search(repo.root, FileSearchQuery(text: "total"))
        #expect(found.problem == nil)
        #expect(Set(found.hits.map(\.path)) == ["src/a.swift", "notes: today.txt"])
        #expect(found.hits.filter { $0.path == "src/a.swift" }.map(\.line) == [1, 2, 3])
        #expect(found.hits.first { $0.line == 3 }?.text == "    print(total)")

        let cased = try await repo.git.search(repo.root, FileSearchQuery(text: "Totals", matchCase: true))
        #expect(cased.hits.map(\.line) == [2])
        let word = try await repo.git.search(repo.root, FileSearchQuery(text: "total", matchCase: true, wholeWord: true))
        #expect(word.hits.filter { $0.path == "src/a.swift" }.map(\.line) == [1, 2, 3])
        let regex = try await repo.git.search(repo.root, FileSearchQuery(text: "^let [A-Z]", matchCase: true, regex: true))
        #expect(regex.hits.map(\.line) == [2])
        let literal = try await repo.git.search(repo.root, FileSearchQuery(text: "[total]"))
        #expect(literal.hits.map(\.line) == [2])

        let none = try await repo.git.search(repo.root, FileSearchQuery(text: "nowhere to be found"))
        #expect(none.hits.isEmpty && none.problem == nil)
        let broken = try await repo.git.search(repo.root, FileSearchQuery(text: "(unclosed", regex: true))
        #expect(broken.hits.isEmpty && broken.problem != nil)
    }

    @Test func findInFilesStopsAtItsLimit() {
        let output = (1...30).map { "f.txt\0\($0)\0line \($0)" }.joined(separator: "\n") + "\n"
        let (hits, truncated) = GitManager.parseGrep(output, limit: 10)
        #expect(hits.count == 10 && truncated)
        let long = GitManager.parseGrep("f.txt\0" + "1\0" + String(repeating: "x", count: 1_000) + "\n", limit: 10).0
        #expect(long.first?.text.count == FileSearchResults.lineLength + 1)
    }

    @Test func worktreeEditLeavesRootUntouchedAndHostCommits() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let made = try await repo.candidate()
        #expect(made.candidate != made.base)
        #expect(!made.worktree.hasPrefix(repo.root))

        let root = try await repo.git.inspect(repo.root)
        #expect(root.head == made.base)
        #expect(root.isClean)
        #expect(root.branch == "main")
        #expect(!FileManager.default.fileExists(atPath: repo.root + "/src/new.txt"))

        let diff = try await repo.git.diff(repository: repo.root, taskID: made.task.id, base: made.base, candidate: made.candidate)
        #expect(diff.files == [TaskDiff.File(status: "A", path: "src/new.txt")])
        #expect(diff.unified.contains("+content"))
        #expect(diff.stat.contains("1 file changed"))
        #expect(diff.verificationSurface.isEmpty)
        let message = try await repo.git.check(["log", "-1", "--format=%s", made.candidate], in: repo.root)
        #expect(message == "platform: T1 - test")
    }

    @Test func candidateNeedsAChangeAndRejectsConflictMarkers() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let base = try await repo.git.head(repo.root)
        let worktree = repo.paths.worktree(UUID()).path
        try await repo.git.addWorktree(repository: repo.root, branch: "platform/task-x", path: worktree, base: base)
        await #expect(throws: GitError.self) { _ = try await repo.git.commitCandidate(worktree: worktree, message: "m") }
        try repo.write("a.txt", "<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> other\n", in: worktree)
        await #expect(throws: GitError.self) { _ = try await repo.git.commitCandidate(worktree: worktree, message: "m") }
        #expect(try await repo.git.head(worktree) == base)
    }

    @Test func surfacesTestAndConfigEdits() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let made = try await repo.candidate(file: "test/thing.test.ts")
        let diff = try await repo.git.diff(repository: repo.root, taskID: made.task.id, base: made.base, candidate: made.candidate)
        #expect(diff.verificationSurface == ["test/thing.test.ts"])
    }
}

@Suite(.timeLimit(.minutes(2)))
struct MergeManagerTests {
    private func ready(_ repo: TempRepo) async throws -> (task: AgentTask, plan: ApprovedPlan, hash: String) {
        var made = try await repo.candidate()
        let config = repo.config(verification: [sh("ok", "true")])
        let hash = ConfigHash.compute(config)
        made.task.status = .readyToMerge
        made.task.verification = VerificationResult(taskID: made.task.id, commit: made.candidate, configHash: hash, passed: true,
                                                    commands: [], mapd: MapdResult(status: .disabled), startedAt: Date(), finishedAt: Date())
        let plan = ApprovedPlan(id: made.task.planID, plan: TaskPlan(goal: "g", tasks: [made.task.definition]), approvedAt: Date(),
                                initialCommit: made.base, expectedTargetHead: made.base, targetBranch: "main", configHash: hash,
                                ledgerRevision: 0, workerModels: [:], status: .active)
        return (made.task, plan, hash)
    }

    @Test func mergesFastForwardWritesJournalFirstAndCleansUp() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let (task, plan, hash) = try await ready(repo)
        let manager = MergeManager(git: repo.git, paths: repo.paths)

        try await manager.merge(task: task, plan: plan, repository: repo.root, currentConfigHash: hash)
        #expect(try await repo.git.head(repo.root) == task.candidateCommit)
        // The journal is still there: it is only cleared after the ledger records the merge.
        let journal = try #require(manager.pendingJournal())
        #expect(journal == MergeJournal(taskID: task.id, targetBranch: "main", baseCommit: task.baseCommit ?? "", candidateCommit: task.candidateCommit ?? ""))
        #expect(await manager.resolve(journal, repository: repo.root) == .merged)
        manager.clearJournal()

        #expect(await manager.cleanUp(task: task, repository: repo.root) == nil)
        #expect(!FileManager.default.fileExists(atPath: task.worktreePath ?? ""))
        #expect(!(await repo.git.branchExists(task.branch ?? "", in: repo.root)))
        #expect(FileManager.default.fileExists(atPath: repo.root + "/src/new.txt"))
    }

    @Test func externalHeadChangeBlocksMerge() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let (task, plan, hash) = try await ready(repo)
        try repo.write("other.txt", "someone else\n")
        try await repo.git.check(["add", "-A"], in: repo.root)
        try await repo.git.check(["commit", "-q", "-m", "external"], in: repo.root)
        let moved = try await repo.git.head(repo.root)

        let manager = MergeManager(git: repo.git, paths: repo.paths)
        await #expect(throws: MergeError.self) {
            try await manager.merge(task: task, plan: plan, repository: repo.root, currentConfigHash: hash)
        }
        #expect(try await repo.git.head(repo.root) == moved)
        #expect(manager.pendingJournal() == nil)
    }

    @Test func refusesOverwritingEditsChangedConfigAndTamperedCandidate() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let (task, plan, hash) = try await ready(repo)
        let manager = MergeManager(git: repo.git, paths: repo.paths)

        await #expect(throws: MergeError.self) {
            try await manager.merge(task: task, plan: plan, repository: repo.root, currentConfigHash: "different")
        }

        // Your own uncommitted file where the candidate adds one: git refuses the fast-forward and nothing moves.
        try repo.write("src/new.txt", "yours\n")
        await #expect(throws: MergeError.self) {
            try await manager.merge(task: task, plan: plan, repository: repo.root, currentConfigHash: hash)
        }
        #expect(try await repo.git.head(repo.root) == task.baseCommit)
        #expect(try String(contentsOfFile: repo.root + "/src/new.txt", encoding: .utf8) == "yours\n")
        #expect(manager.pendingJournal() == nil)
        try FileManager.default.removeItem(atPath: repo.root + "/src/new.txt")

        try repo.write("sneaky.txt", "after verification\n", in: task.worktreePath)
        do {
            try await manager.merge(task: task, plan: plan, repository: repo.root, currentConfigHash: hash)
            Issue.record("merge should have been refused")
        } catch let error as MergeError {
            #expect(error.invalidatesCandidate)
        }
        #expect(try await repo.git.head(repo.root) == task.baseCommit)
    }

    @Test func unrelatedUncommittedEditsDoNotBlockMerge() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let (task, plan, hash) = try await ready(repo)
        try repo.write("notes.txt", "work in progress\n")
        try repo.write("README.md", "hello, edited\n")

        let manager = MergeManager(git: repo.git, paths: repo.paths)
        try await manager.merge(task: task, plan: plan, repository: repo.root, currentConfigHash: hash)
        #expect(try await repo.git.head(repo.root) == task.candidateCommit)
        #expect(try String(contentsOfFile: repo.root + "/notes.txt", encoding: .utf8) == "work in progress\n")
        #expect(try String(contentsOfFile: repo.root + "/README.md", encoding: .utf8) == "hello, edited\n")
        manager.clearJournal()
    }

    @Test func journalResolution() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let (task, _, _) = try await ready(repo)
        let manager = MergeManager(git: repo.git, paths: repo.paths)
        let journal = MergeJournal(taskID: task.id, targetBranch: "main", baseCommit: task.baseCommit ?? "", candidateCommit: task.candidateCommit ?? "")
        #expect(await manager.resolve(journal, repository: repo.root) == .neverHappened)
        try repo.write("other.txt", "x\n")
        try await repo.git.check(["add", "-A"], in: repo.root)
        try await repo.git.check(["commit", "-q", "-m", "external"], in: repo.root)
        guard case .manual = await manager.resolve(journal, repository: repo.root) else {
            Issue.record("expected manual resolution")
            return
        }
    }
}

@Suite(.timeLimit(.minutes(2)))
struct VerificationEngineTests {
    private func verify(_ repo: TempRepo, _ commands: [CommandSpec], setup: [CommandSpec] = [], mapd: ProjectConfig.MapdConfig = .init(),
                        approvedHash: String? = nil) async throws -> VerificationResult {
        let made = try await repo.candidate()
        var config = repo.config(verification: commands)
        config.setupCommands = setup
        config.mapd = mapd
        return await VerificationEngine(git: repo.git, config: config).verify(
            taskID: made.task.id, worktree: made.worktree, candidateCommit: made.candidate,
            approvedConfigHash: approvedHash ?? ConfigHash.compute(config), logDirectory: repo.support.appendingPathComponent("logs")
        ) { _ in }
    }

    @Test func passingCommandsPass() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let result = try await verify(repo, [sh("build", "echo building"), sh("test", "test -f src/new.txt")], setup: [sh("install", "true")])
        #expect(result.passed)
        #expect(result.commands.map(\.commandID) == ["build", "test"])
        #expect(result.mapd.status == .disabled)
        let log = try String(contentsOfFile: result.commands[0].logPath, encoding: .utf8)
        #expect(log.contains("building"))
    }

    @Test func failingTestFailsAndStopsAtTheFirstFailure() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let result = try await verify(repo, [sh("build", "true"), sh("test", "echo boom 1>&2; exit 3"), sh("lint", "true")])
        #expect(!result.passed)
        #expect(result.commands.map(\.commandID) == ["build", "test"])
        #expect(result.commands[1].exitCode == 3)
        #expect(!result.commands[1].passed)
        // It failed both times it ran: a real failure, with no flaky first run to show.
        #expect(result.commands[1].failedFirstLog == nil)
    }

    /// A check that fails, then passes when run again on the same commit, is flaky: it counts as passing, and the failed
    /// run's log is kept for the reviewer. One that fails twice still fails; one that timed out isn't run again.
    @Test func aCheckThatFailsOnceIsRunAgainAndCountsAsFlaky() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let runs = repo.support.appendingPathComponent("runs").path
        // Fails the first time (no marker yet), passes after: the marker lives outside the worktree.
        let flaky = sh("test", "echo run >> '\(runs)'; [ $(wc -l < '\(runs)') -ge 2 ] || { echo 'timing assertion failed' 1>&2; exit 1; }")
        let result = try await verify(repo, [sh("build", "true"), flaky, sh("lint", "true")])
        #expect(result.passed, "\(result.commands)")
        #expect(result.commands.map(\.commandID) == ["build", "test", "lint"])
        let test = result.commands[1]
        #expect(test.passed && test.failedFirstLog != nil && test.failedFirstLog != test.logPath)
        #expect(try String(contentsOfFile: try #require(test.failedFirstLog), encoding: .utf8).contains("timing assertion failed"))
        #expect(try String(contentsOfFile: runs, encoding: .utf8) == "run\nrun\n")
        #expect(result.commands[0].failedFirstLog == nil && result.commands[2].failedFirstLog == nil)
        // The reviewer is shown the failed run.
        let block = try #require(PromptExtras.flakyChecksBlock(result.commands))
        #expect(block.contains("CHECKS THAT FAILED ONCE") && block.contains("\"test\" failed the first time")
                && block.contains("timing assertion failed"))
        #expect(PromptExtras.flakyChecksBlock([result.commands[0]]) == nil)
        // Every flaky check reaches the reviewer, however many: each with the end of its failed run and its whole log.
        let many = (1...5).map { n in
            var command = result.commands[1]
            command.commandID = "check-\(n)"
            return command
        }
        let all = try #require(PromptExtras.flakyChecksBlock(many))
        #expect((1...5).allSatisfy { all.contains("\"check-\($0)\" failed the first time") } && all.contains(test.failedFirstLog!))

        // A timeout isn't run again: another run would take as long.
        let repo2 = try await TempRepo()
        defer { repo2.cleanUp() }
        let counted = repo2.support.appendingPathComponent("slow-runs").path
        let slow = try await verify(repo2, [sh("slow", "echo run >> '\(counted)'; sleep 30", timeout: 1)])
        #expect(!slow.passed && slow.commands[0].timedOut && slow.commands[0].failedFirstLog == nil)
        #expect(try String(contentsOfFile: counted, encoding: .utf8) == "run\n")
        #expect(!VerificationEngine.worthRunningAgain(slow.commands[0]))

        // A failure that wrote into the worktree (a snapshot test recording its reference) isn't run again: the second
        // run would pass on what the first one wrote.
        let repo3 = try await TempRepo()
        defer { repo3.cleanUp() }
        let snapshot = try await verify(repo3, [sh("snapshot", "[ -f reference.txt ] || { echo recorded > reference.txt; echo 'no reference: recorded'; exit 1; }")])
        #expect(!snapshot.passed && snapshot.commands.count == 1 && snapshot.commands[0].failedFirstLog == nil)
        #expect(!FileManager.default.fileExists(atPath: snapshot.commands[0].logPath.replacingOccurrences(of: ".log", with: "-again.log")))

        // A failure that created an ignored file (a test database) is run again without it: the second run starts where the
        // first one did, fails the same way and isn't called flaky. What setup left there stays.
        let repo4 = try await TempRepo()
        defer { repo4.cleanUp() }
        let fresh = try await verify(repo4, [sh("init", "[ -f ignored/state.db ] || { mkdir -p ignored/db; touch ignored/state.db ignored/db/x; echo 'fresh start broken'; exit 1; }")],
                                     setup: [sh("install", "mkdir -p ignored && echo kept > ignored/setup.txt")])
        #expect(!fresh.passed && fresh.commands.count == 1 && fresh.commands[0].failedFirstLog == nil, "\(fresh.commands)")
        let again = fresh.commands[0].logPath.replacingOccurrences(of: ".log", with: "-again.log")
        #expect((try String(contentsOfFile: again, encoding: .utf8)).contains("fresh start broken"))
        let worktree = repo4.paths.worktree(fresh.taskID).path
        #expect(try String(contentsOfFile: worktree + "/ignored/setup.txt", encoding: .utf8) == "kept\n")
    }

    @Test func timeoutMissingExecutableAndNoCommandsFail() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let slow = try await verify(repo, [sh("slow", "sleep 30", timeout: 1)])
        #expect(!slow.passed)
        #expect(slow.commands[0].timedOut)

        let repo2 = try await TempRepo()
        defer { repo2.cleanUp() }
        let missing = try await verify(repo2, [CommandSpec(id: "x", executable: "/definitely/not/here", arguments: [])])
        #expect(!missing.passed)
        #expect(missing.commands[0].error != nil)

        let repo3 = try await TempRepo()
        defer { repo3.cleanUp() }
        let none = try await verify(repo3, [])
        #expect(!none.passed)
    }

    @Test func dirtyCandidateIsRejected() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        // A command that writes a tracked-visible file changes the candidate under test.
        let result = try await verify(repo, [sh("build", "echo generated > leftover.txt"), sh("test", "true")])
        #expect(!result.passed)
        #expect(result.failure?.contains("leftover.txt") == true)
        #expect(result.commands.count == 1)

        let repo2 = try await TempRepo()
        defer { repo2.cleanUp() }
        // Writing only to ignored paths is fine.
        #expect(try await verify(repo2, [sh("build", "mkdir -p ignored && echo x > ignored/out.txt")]).passed)
    }

    @Test func changedConfigAndMapdRules() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        #expect(!(try await verify(repo, [sh("ok", "true")], approvedHash: "stale")).passed)

        let repo2 = try await TempRepo()
        defer { repo2.cleanUp() }
        // Enabled without a command fails; the disabled stub is never substituted.
        let enabledNoCommand = try await verify(repo2, [sh("ok", "true")], mapd: .init(enabled: true, command: nil))
        #expect(!enabledNoCommand.passed)
        #expect(enabledNoCommand.mapd.status == .failed)

        let repo3 = try await TempRepo()
        defer { repo3.cleanUp() }
        let passing = try await verify(repo3, [sh("ok", "true")], mapd: .init(enabled: true, command: sh("mapd", #"echo '{"ok":true}'"#)))
        #expect(passing.passed)
        #expect(passing.mapd.reportJSON == #"{"ok":true}"#)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct LedgerStoreTests {
    private func store(_ repo: TempRepo) throws -> LedgerStore {
        try LedgerStore(paths: repo.paths, projectID: "test", repositoryPath: repo.root, targetBranch: "main")
    }

    private func task(_ id: String = "T1") -> AgentTask {
        AgentTask(definition: TaskDefinition(id: id, title: "Title \(id)", description: "d", agent: .codex, acceptanceCriteria: ["c"]), planID: UUID())
    }

    @Test func revisionIncrementsAndSurvivesReload() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let first = try store(repo)
        let t = task()
        #expect(await first.ledger.revision == 0)
        try await first.update { $0.tasks.append(t) }
        try await first.update { $0.goals.append("Ship it") }
        #expect(await first.ledger.revision == 2)

        let reloaded = try store(repo)
        #expect(await reloaded.ledger.revision == 2)
        #expect(await reloaded.ledger.tasks.first?.id == t.id)
        let markdown = try String(contentsOf: repo.paths.projectMarkdown, encoding: .utf8)
        #expect(markdown.contains("- Ship it"))
        #expect(markdown.contains("## Context Revision\n2"))
    }

    @Test func invalidTransitionsAndFailedWritesChangeNothing() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let ledgerStore = try store(repo)
        let t = task()
        try await ledgerStore.update { $0.tasks.append(t) }
        await #expect(throws: LedgerError.self) {
            try await ledgerStore.update { try $0.updateTask(t.id) { $0.status = .merged } }
        }
        await #expect(throws: LedgerError.self) {
            try await ledgerStore.update { try $0.updateTask(t.id) { $0.status = .readyToMerge } }
        }
        #expect(await ledgerStore.ledger.revision == 1)
        #expect(await ledgerStore.ledger.tasks[0].status == .queued)
        let onDisk = try #require(try AtomicJSON.read(Ledger.self, from: repo.paths.ledger))
        #expect(onDisk.revision == 1)

        for status in [TaskStatus.running, .verifying, .readyToMerge, .merged] {
            try await ledgerStore.update { try $0.updateTask(t.id) { $0.status = status } }
        }
        await #expect(throws: LedgerError.self) {
            try await ledgerStore.update { try $0.updateTask(t.id) { $0.status = .failed } }
        }
    }

    /// The write is temp-file + rename, so a reader (or a relaunch after kill -9) only ever
    /// sees a complete ledger.
    @Test func readersNeverSeeAPartialLedgerDuringWrites() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let ledgerStore = try store(repo)
        let url = repo.paths.ledger
        let reader = Task.detached {
            var reads = 0
            while !Task.isCancelled {
                guard let data = try? Data(contentsOf: url) else { continue }
                _ = try AtomicJSON.decoder().decode(Ledger.self, from: data)
                reads += 1
            }
            return reads
        }
        let padding = String(repeating: "x", count: 20_000)
        for index in 0..<150 {
            try await ledgerStore.update { $0.constraints = ["\(index) \(padding)"] }
        }
        reader.cancel()
        #expect(try await reader.value > 0)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: repo.paths.root.path).contains { $0.contains(".tmp") || $0.hasPrefix(".dat") })
    }

    @Test func promotionHappensOnceAndNeverOverwrites() {
        var ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        let report = TaskReport(summary: "s",
                                proposedDecisions: [.init(title: "Use JSON", rationale: "simple")],
                                proposedContracts: [.init(name: "Settings", location: "src/settings.ts", specification: "v1")])
        #expect(ledger.promote(report, sourceTaskID: "T1").isEmpty)
        #expect(ledger.decisions.map(\.id) == ["D001"])
        #expect(ledger.contracts.map(\.id) == ["C001"])
        #expect(ledger.decisions[0].sourceTaskID == "T1")

        // Same proposal again: nothing duplicated.
        #expect(ledger.promote(report, sourceTaskID: "T1").isEmpty)
        #expect(ledger.decisions.count == 1)

        // A proposal that changes an existing entry is reported, not applied.
        let changed = TaskReport(summary: "s", proposedDecisions: [.init(title: "use json", rationale: "actually YAML")],
                                 proposedContracts: [.init(name: "Settings", location: "src/settings.ts", specification: "v2")])
        let conflicts = ledger.promote(changed, sourceTaskID: "T2")
        #expect(conflicts.map(\.existingID) == ["D001", "C001"])
        #expect(ledger.decisions[0].rationale == "simple")
        #expect(ledger.contracts[0].specification == "v1")
    }

    @Test func failedTasksNeverReachTheContext() throws {
        var ledger = Ledger(projectID: "p", repositoryPath: "/r", targetBranch: "main")
        var failed = task("T1")
        failed.status = .failed
        failed.report = TaskReport(summary: "SECRET-FAILED-SUMMARY")
        var merged = task("T2")
        merged.status = .merged
        merged.report = TaskReport(summary: "merged summary")
        ledger.tasks = [failed, merged]
        let context = try PromptContext.render(ledger, budget: Prompts.contextBudgetCharacters)
        #expect(!context.contains("SECRET-FAILED-SUMMARY"))
        #expect(context.contains("merged summary"))
        #expect(!ProjectMarkdown.render(ledger).contains("SECRET-FAILED-SUMMARY"))
    }
}

struct AdapterTests {
    private func fixture(_ name: String) throws -> [String] {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func normalize(_ lines: [String], with normalizer: any AgentEventNormalizer) -> ([AgentEventKind], NormalizedSummary) {
        var normalizer = normalizer
        var events: [AgentEventKind] = []
        for line in lines { events.append(contentsOf: normalizer.consume(line: line)) }
        return (events, normalizer.summary)
    }

    @Test func codexPlannerFixtureYieldsAValidatablePlan() throws {
        let (events, summary) = normalize(try fixture("codex-planner"), with: CodexAdapter().makeNormalizer())
        #expect(summary.sessionID != nil)
        #expect(summary.failure == nil)
        let usage = try #require(summary.usage)
        #expect(usage.inputTokens == 52789)
        #expect(usage.cachedInputTokens == 34688)
        #expect(usage.outputTokens == 578)
        #expect(usage.reasoningOutputTokens == 132)
        #expect(usage.reportedCostUSD == nil)            // never inferred
        #expect(events.contains { if case .toolStart(_, "shell", _) = $0 { true } else { false } })
        #expect(events.contains { if case .toolEnd = $0 { true } else { false } })

        // The final message is the plan JSON. This capture used ids "1"/"2", so the host rejects it,
        // which is the behaviour the validator exists for.
        let final = try #require(summary.finalText)
        #expect(throws: ValidationError.self) { try PlanValidator.validate(final, allowedAgents: ["claude", "codex"]) }
        let fixed = final.replacingOccurrences(of: "\"id\": \"1\"", with: "\"id\": \"T1\"").replacingOccurrences(of: "\"id\": \"2\"", with: "\"id\": \"T2\"")
        #expect(try PlanValidator.validate(fixed, allowedAgents: ["claude", "codex"]).tasks.count == 2)
    }

    @Test func codexWorkerFixtureYieldsFileChangesAndAReport() throws {
        let (events, summary) = normalize(try fixture("codex-worker"), with: CodexAdapter().makeNormalizer())
        let changed = events.compactMap { if case .fileChange(let paths) = $0 { paths } else { nil } }.flatMap { $0 }
        #expect(changed.count == 2)
        #expect(changed.allSatisfy { $0.hasSuffix("farewell.ts") || $0.hasSuffix("farewell.test.ts") })
        let report = try ReportValidator.validate(try #require(summary.finalText))
        #expect(report.summary.contains("farewell"))
        #expect(report.knownIssues.count == 1)
        #expect(!events.contains { if case .raw(let json) = $0 { !json.contains("thread.started") } else { false } })
    }

    @Test func claudePlannerFixtureYieldsAValidPlanFromStructuredOutput() throws {
        let (events, summary) = normalize(try fixture("claude-planner"), with: ClaudeAdapter().makeNormalizer())
        #expect(summary.failure == nil)
        #expect(summary.sessionID != nil)
        let plan = try PlanValidator.validate(try #require(summary.structuredOutputJSON), allowedAgents: ["claude", "codex"])
        #expect(plan.tasks.map(\.id) == ["T1", "T2"])
        #expect(plan.tasks.map(\.agent) == [.claude, .codex])
        let usage = try #require(summary.usage)
        #expect(usage.inputTokens == 10)
        #expect(usage.outputTokens == 2156)
        #expect(usage.cachedInputTokens == 37797)
        #expect(usage.cacheCreationInputTokens == 11526)
        #expect(usage.reasoningOutputTokens == 105)
        #expect(try #require(usage.reportedCostUSD) > 0.14)
        let tools = events.compactMap { if case .toolStart(_, let name, _) = $0 { name } else { nil } }
        #expect(tools.contains("Read") && tools.contains("Glob") && tools.last == "StructuredOutput")
        #expect(events.filter { if case .toolEnd = $0 { true } else { false } }.count == 11)
        // Only the rate-limit notices and the init event are unknown to the normalizer.
        let raw = events.compactMap { if case .raw(let json) = $0 { json } else { nil } }
        #expect(raw.allSatisfy { $0.contains("rate_limit_event") || $0.contains("\"subtype\":\"init\"") })
    }

    @Test func claudeWorkerFixtureYieldsAValidReport() throws {
        let (events, summary) = normalize(try fixture("claude-worker"), with: ClaudeAdapter().makeNormalizer())
        #expect(summary.failure == nil)
        let report = try ReportValidator.validate(try #require(summary.structuredOutputJSON))
        #expect(report.summary.contains("shout"))
        let writes = events.filter { if case .toolStart(_, "Write", _) = $0 { true } else { false } }
        #expect(writes.count == 2)
        #expect(summary.usage?.reportedCostUSD != nil)
    }

    @Test func claudeAuthErrorFixtureIsReportedAsAFailure() throws {
        let (events, summary) = normalize(try fixture("claude-auth-error"), with: ClaudeAdapter().makeNormalizer())
        #expect(summary.sessionID == "92d60218-a7dd-4215-8347-a88ffa549a0b")
        // subtype is "success" in this fixture; is_error is what marks the failure.
        #expect(summary.failure?.contains("Failed to authenticate") == true)
        #expect(events.contains { if case .error = $0 { true } else { false } })
        #expect(events.contains { if case .message(let text) = $0 { text.contains("Failed to authenticate") } else { false } })
        #expect(summary.usage?.inputTokens == 0)
        #expect(summary.usage?.reportedCostUSD == 0)
    }

    @Test func unknownAndMalformedLinesBecomeRawNeverACrash() {
        for adapter in [CodexAdapter().makeNormalizer(), ClaudeAdapter().makeNormalizer()] as [any AgentEventNormalizer] {
            var normalizer = adapter
            for line in ["not json", "{\"type\":\"brand.new.event\",\"x\":1}", "{\"no_type\":true}", "[1,2,3]", "", "{\"type\":\"item.completed\",\"item\":{\"type\":\"hologram\"}}"] {
                let events = normalizer.consume(line: line)
                #expect(events == [.raw(json: line)], "line: \(line)")
            }
        }
    }

    @Test func argumentsNeverBypassSandboxesOrApprovals() {
        let directory = URL(fileURLWithPath: "/tmp/run")
        for role in [AgentRole.planner, .worker, .reviewer, .chat] {
            let invocation = AgentInvocation(role: role, model: "m", schemaJSON: role == .chat ? nil : "{}", schemaPath: role == .chat ? nil : "/tmp/run/schema.json", runDirectory: directory)
            let codex = CodexAdapter().arguments(for: invocation)
            #expect(codex.first == "exec")
            #expect(codex.last == "-")
            #expect(codex.contains("--ephemeral"))
            #expect(!codex.contains { $0.contains("danger") || $0.contains("bypass") || $0 == "--full-auto" })
            // The user's own Codex setup stays out: no config.toml (MCP servers, plugins, notify, trusted folders) and
            // no .rules, and nothing that would trust a folder or layer a profile back on.
            #expect(codex.contains("--ignore-user-config") && codex.contains("--ignore-rules"))
            #expect(CodexAdapter.isolation == ["--ignore-user-config", "--ignore-rules"])
            #expect(!codex.contains { $0 == "--trust" || $0 == "-p" || $0.hasPrefix("--profile") || $0.contains("hook") || $0.contains("mcp") })
            #expect(codex.contains(role == .worker ? "workspace-write" : "read-only"))
            #expect(codex.contains("--output-schema") == (role != .chat))

            let claude = ClaudeAdapter().arguments(for: invocation)
            #expect(!claude.contains { $0 == "--bare" || $0.contains("dangerously") || $0 == "bypassPermissions" })
            #expect(claude.contains("--safe-mode") && claude.contains("--no-session-persistence") && claude.contains("--strict-mcp-config"))
            #expect(claude.contains(role == .worker ? "acceptEdits" : "plan"))
            #expect(!claude.contains { $0.contains("Bash") })
            #expect(claude.contains("--json-schema") == (role != .chat))

            // Kimi's prompt mode approves every tool call itself, so it always runs in its sandbox, with an agent file
            // that can only read, or as a worker read and edit files: never run commands.
            let kimi = KimiAdapter().arguments(for: invocation)
            #expect(!kimi.contains { ["--yolo", "-y", "--yes", "--auto", "--plan"].contains($0) || $0.contains("dangerously") })
            #expect(kimi.first == "--agent-file" && kimi.contains("stream-json"))
            #expect(KimiAdapter().launch(executable: "kimi", arguments: kimi, invocation: invocation).executable == "/usr/bin/sandbox-exec")
        }
        #expect(KimiAdapter.allowedTools == ["Read", "Grep", "Glob"])
        #expect(KimiAdapter.workerTools == ["Read", "Grep", "Glob", "Write", "Edit"])
        #expect(KimiAdapter.workerDeniedTools.contains("Bash") && !KimiAdapter.workerTools.contains("Bash"))
        #expect(KimiAdapter.agentFile.contains("tools: [Read, Grep, Glob]"))
        #expect(KimiAdapter.workerAgentFile.contains("tools: [Read, Grep, Glob, Write, Edit]"))
        #expect(AgentAdapters.adapter(for: .kimi) == nil, "Kimi must never get a built-in adapter or host scripts")
        #expect(VersionParser.parse("2.1.335 (Claude Code)") == [2, 1, 335])
        #expect(VersionParser.isAtLeast([2, 1, 335], [2, 1, 259]))
        #expect(!VersionParser.isAtLeast([2, 1, 225], [2, 1, 259]))
        #expect(ClaudeAdapter().isLoggedIn(output: "{\"loggedIn\": false}", exitCode: 0) == false)
        #expect(ClaudeAdapter().isLoggedIn(output: "{\"loggedIn\": true}", exitCode: 0))
        #expect(CodexAdapter().isLoggedIn(output: "Logged in using ChatGPT", exitCode: 0))
        #expect(!CodexAdapter().isLoggedIn(output: "Not logged in", exitCode: 1))
    }
}

struct CommandDetectorTests {
    @Test func detectsNodeScriptsThatExist() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("platform-detect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"scripts":{"build":"tsc","test":"x","test:ci":"y","lint":"z"}}"#.utf8).write(to: directory.appendingPathComponent("package.json"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("package-lock.json"))

        let detected = CommandDetector.detect(repositoryRoot: directory.path, executables: ["npm": "/opt/bin/npm"])
        #expect(detected.setup == [CommandSpec(id: "install", executable: "/opt/bin/npm", arguments: ["ci"], timeoutSeconds: 600)])
        #expect(detected.verification.map(\.id) == ["build", "test", "lint"])       // no typecheck script, so none proposed
        #expect(detected.verification[1].arguments == ["run", "test:ci"])

        let missing = CommandDetector.detect(repositoryRoot: directory.path, executables: [:])
        #expect(missing.verification.isEmpty)
        #expect(missing.missingTools == ["npm"])
    }
}

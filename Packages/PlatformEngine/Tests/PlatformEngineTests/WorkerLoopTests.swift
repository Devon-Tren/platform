import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// The loop a worker closes on its own before the host verifies: it runs the repository's checks through the host's
/// `check` script, fixes what fails, looks at the interface with `look`, and the reviewer then sees the host's own
/// screenshots. Through the real engine, git and verification with a scripted stand-in for the Claude CLI.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorkerLoopTests {
    /// As a worker: writes a wrong version of the file named by `FAKE-WRITE:<path>`, runs the `check` script the host
    /// allowed (`Bash(<path>)`), fixes the file (with the contents of `FAKE-FROM:<path>` when given), runs it again
    /// and runs `look`. As a reviewer: approves, noting whether
    /// the prompt carried screenshots and whether it can read them. Every argument and result goes to `__LOG__`.
    static let fakeClaude = #"""
    #!/bin/sh
    case "$1" in
      --version) echo "2.1.300 (Claude Code)"; exit 0 ;;
      auth) echo '{"loggedIn": true}'; exit 0 ;;
    esac
    log='__LOG__'
    prompt=$(cat)
    check=""; look=""; run=""
    for a in "$@"; do
      case "$a" in
        Bash\(*/check\)) check=${a#Bash(}; check=${check%)} ;;
        Bash\(*/look\)) look=${a#Bash(}; look=${look%)} ;;
        Bash\(*/run\)) run=${a#Bash(}; run=${run%)} ;;
      esac
    done
    case "$prompt" in
      *"You are a code reviewer"*)
        { echo "== reviewer"; for a in "$@"; do printf '[%s]\n' "$a"; done
          case "$prompt" in *"SCREENSHOTS OF THE CHANGE"*) echo "REVIEW-PROMPT-HAS-SCREENSHOTS" ;; esac
          for picture in $(printf '%s\n' "$prompt" | sed -n 's/^- \(\/.*\.png\)$/\1/p'); do
            [ -r "$picture" ] && echo "REVIEW-READ:$(cat "$picture")"
          done; } >> "$log"
        printf '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"verdict":"approve","summary":"Looks right.","issues":[],"followUps":[]}}\n'
        exit 0 ;;
    esac
    { echo "== worker"; for a in "$@"; do printf '[%s]\n' "$a"; done
      case "$prompt" in *"CHECKS YOU CAN RUN"*) echo "WORKER-PROMPT-HAS-CHECKS" ;; esac
      case "$prompt" in *"SEEING THE INTERFACE"*) echo "WORKER-PROMPT-HAS-LOOK" ;; esac; } >> "$log"
    file=$(printf '%s' "$prompt" | sed -n 's|.*FAKE-WRITE:\([A-Za-z0-9._/-]*\).*|\1|p' | head -n 1)
    mkdir -p "$(dirname "$file")"
    echo "wrong" > "$file"
    { echo "CHECK-PATH:$check"; echo "-- first check"; "$check"; echo "first exit $?"; } >> "$log" 2>&1
    echo "right" > "$file"
    from=$(printf '%s' "$prompt" | sed -n 's|.*FAKE-FROM:\([A-Za-z0-9._/-]*\).*|\1|p' | head -n 1)
    [ -n "$from" ] && cp "$from" "$file"
    { echo "-- second check"; "$check"; echo "second exit $?"; } >> "$log" 2>&1
    { echo "-- look"; "$look"; echo "look exit $?"; } >> "$log" 2>&1
    # An experiment of its own, in the sandbox: it reads the fixed file; it can't write outside the worktree.
    { echo "-- run"; "$run" 'echo "RUN-SAW:$(cat '"$file"')"; touch "$HOME/platform-fake-escape" 2>/dev/null || echo RUN-CONFINED'; echo "run exit $?"; } >> "$log" 2>&1
    echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"session_id":"fake","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1},"result":"done","structured_output":{"summary":"Wrote the file and ran the checks.","proposedDecisions":[],"proposedContracts":[],"knownIssues":[]}}'
    """#

    @Test func theWorkerRunsTheChecksFixesWhatFailsAndTheReviewerSeesTheScreens() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let base = repo.support.deletingLastPathComponent()
        let log = base.appendingPathComponent("fake.log")
        let fake = base.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fakeClaude.replacingOccurrences(of: "__LOG__", with: log.path).write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        let file = "src/components/Banner.tsx"
        // Passes on main (no banner yet), fails on the worker's first draft, passes on its fix.
        var config = repo.config(verification: [CommandSpec(id: "not-wrong", executable: "/bin/sh", arguments: ["-c", "! grep -q wrong \(file)"])])
        config.screenshotCommand = CommandSpec(id: "screens", executable: "/bin/sh",
                                               arguments: ["-c", "cat \(file) > '{out}/home.png'"])
        config.executables["claude"] = fake.path
        config.orchestrator = ModelSelection(provider: .claude)
        var autopilot = Autopilot(retries: 0, escalate: false, crossReview: true, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.agentHealth(.claude)?.available == true)

        let claude = ModelSelection(provider: .claude)
        // The worker's prompt shows the path as it is (no JSON-escaped slashes), so the stand-in finds it whole.
        let task = TaskDefinition(id: "T1", title: "Add the banner", description: "Write the banner. FAKE-WRITE:\(file)", agent: .claude,
                                  acceptanceCriteria: ["The banner says right"], startHere: [file])
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Banner", tasks: [task]), orchestrator: claude,
                                    requestText: "Add the banner", assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        let deadline = Date().addingTimeInterval(60)
        var ledger = await engine.project?.store.ledger
        while Date() < deadline, ledger?.activePlanID != nil || ledger?.plans.last?.status != .completed {
            try await Task.sleep(for: .milliseconds(100))
            ledger = await engine.project?.store.ledger
        }
        let done = try #require(ledger)
        let t1 = try #require(done.tasks.first)
        #expect(t1.status == .merged, "\(t1.status) \(t1.failureReason ?? "")")
        #expect(try String(contentsOfFile: repo.root + "/" + file, encoding: .utf8) == "right\n")
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""

        // The worker was given exactly the host's scripts, none of the user's settings, and told how to use them.
        let checkPath = try #require(text.split(separator: "\n").first { $0.hasPrefix("CHECK-PATH:") }.map { String($0.dropFirst(11)) })
        #expect(checkPath.hasPrefix(WorkerTools.root().path + "/") && checkPath.hasSuffix("/check"), "\(checkPath)")
        let tools = (checkPath as NSString).deletingLastPathComponent
        #expect(text.contains("[--allowedTools]\n[Bash(\(checkPath))]\n[Bash(\(checkPath) not-wrong)]\n[Bash(\(tools)/look)]\n[Bash(\(tools)/run)]\n[Bash(\(tools)/run *)]\n[Task]\n"),
                "\(text)")
        #expect(text.contains("[--setting-sources]\n[]\n[--permission-mode]\n[acceptEdits]"))
        #expect(text.contains("[Read,Glob,Grep,Edit,Write,Bash,Task]"))
        // Its own command ran in the worktree, inside the sandbox.
        #expect(text.contains("RUN-SAW:right") && text.contains("RUN-CONFINED") && text.contains("run exit 0"), "\(text)")
        #expect(!FileManager.default.fileExists(atPath: NSHomeDirectory() + "/platform-fake-escape"))
        #expect(!text.contains("[WebSearch]"), "a worker was given web research")
        #expect(text.contains("WORKER-PROMPT-HAS-CHECKS") && text.contains("WORKER-PROMPT-HAS-LOOK"))

        // The check failed on the wrong file and passed on the fixed one, exactly as verification then did.
        #expect(text.contains("── not-wrong FAILED (exit 1)\n") && text.contains("first exit 1"), "\(text)")
        #expect(text.contains("── not-wrong passed\n") && text.contains("All checks passed.") && text.contains("second exit 0"), "\(text)")
        #expect(text.contains("Screenshots (open each with the Read tool):") && text.contains("/screens/home.png") && text.contains("look exit 0"),
                "\(text)")

        // The host took its own pictures of the verified candidate, and the reviewer could open them.
        let pictures = try #require(t1.screenshots)
        #expect(pictures.count == 1 && pictures[0].hasSuffix("/host-screens/home.png"), "\(pictures)")
        let folder = (pictures[0] as NSString).deletingLastPathComponent
        #expect(text.contains("REVIEW-PROMPT-HAS-SCREENSHOTS"))
        #expect(text.contains("[--add-dir]\n[\(folder)]\n"), "\(text)")
        #expect(text.contains("REVIEW-READ:right"), "\(text)")
        #expect(text.contains("== reviewer\n[-p]") && text.contains("[plan]"))
        #expect(t1.review?.verdict == .approve)

        // The scripts are gone once the run ends.
        #expect(!FileManager.default.fileExists(atPath: checkPath))
    }

    /// A plan like the one Settings asks for when there's no way to take screenshots: once the task that adds the
    /// hook merges, Platform uses it. A hook that was already there (one you removed from the settings) isn't.
    @Test func aMergedTaskThatAddsAScreenshotHookIsPickedUp() async throws {
        for hadHook in [false, true] {
            let repo = try await TempRepo()
            defer { repo.cleanUp() }
            if hadHook {
                try repo.write("scripts/screenshots.sh", "#!/bin/bash\n")
                try await repo.git.check(["add", "-A"], in: repo.root)
                try await repo.git.check(["commit", "-q", "-m", "hook"], in: repo.root)
            }
            let base = repo.support.deletingLastPathComponent()
            let fake = base.appendingPathComponent("bin/claude")
            try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.fakeClaude.replacingOccurrences(of: "__LOG__", with: base.appendingPathComponent("fake.log").path)
                .write(to: fake, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
            var config = repo.config(verification: [CommandSpec(id: "ok", executable: "/usr/bin/true")])
            config.screenshotCommandSeen = true   // you had one and removed it
            config.executables["claude"] = fake.path
            config.orchestrator = ModelSelection(provider: .claude)
            var autopilot = Autopilot(retries: 0, escalate: false, crossReview: false, learn: false, checkPlans: false, checkResults: false,
                                      learnRouting: false, repairInPlace: false)
            autopilot.draftFixPlans = false
            config.autopilot = autopilot
            let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
            try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
            try AtomicJSON.write(config, to: paths.config)

            let engine = Engine(supportDirectory: repo.support)
            try await engine.openRepository(path: repo.root)
            let file = hadHook ? "scripts/other.sh" : "scripts/screenshots.sh"
            let task = TaskDefinition(id: "T1", title: "Add a screenshot hook", description: "FAKE-WRITE:\(file)", agent: .claude,
                                      acceptanceCriteria: ["It writes PNGs"])
            let claude = ModelSelection(provider: .claude)
            let proposed = ProposedPlan(plan: TaskPlan(goal: "Screenshots", tasks: [task]), orchestrator: claude,
                                        requestText: ScreenshotHook.planRequest, assignments: ["T1": claude])
            await engine.setProposedPlanForTesting(proposed)
            try await engine.approvePlan(proposed.id, mergeWhenReady: true)
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline, await engine.project?.store.ledger.plans.last?.status != .completed {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(await engine.project?.store.ledger.tasks.first?.status == .merged)
            let saved = try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config))
            let chat = await engine.chat.map(\.text)
            if hadHook {
                #expect(saved.screenshotCommand == nil, "a hook you had and removed came back")
                #expect(!chat.contains { $0.contains("takes screenshots with it") })
            } else {
                #expect(saved.screenshotCommand?.arguments == ["scripts/screenshots.sh", "{out}"])
                #expect(await engine.project?.config.screenshotCommand == saved.screenshotCommand)
                #expect(chat.contains { $0.contains("T1 added scripts/screenshots.sh, so Platform takes screenshots with it from now on") }, "\(chat)")
            }
        }
    }

    /// orbit's case: a Python service whose `simulator-ui/` holds only a README until a task makes it a web front
    /// end. Once that task merges, Platform takes screenshots of it, and when the plan finishes setup installs its
    /// dependencies (setup can't change while the plan that was approved with it runs).
    @Test(.enabled(if: Screenshots.browser() != nil, "needs a browser for Platform's web helper"))
    func aMergedTaskThatMakesASubfolderAFrontEndIsPickedUpWithItsSetup() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        try repo.write("simulator-ui/README.md", "The simulator's interface goes here.\n")
        try await repo.git.check(["add", "-A"], in: repo.root)
        try await repo.git.check(["commit", "-q", "-m", "readme"], in: repo.root)
        let base = repo.support.deletingLastPathComponent()
        let fake = base.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.fakeClaude.replacingOccurrences(of: "__LOG__", with: base.appendingPathComponent("fake.log").path)
            .write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let package = base.appendingPathComponent("ui-package.json")
        try #"{"name":"simulator-ui","scripts":{"dev":"vite","build":"vite build"},"devDependencies":{"vite":"5"}}"#
            .write(to: package, atomically: true, encoding: .utf8)

        var config = repo.config(verification: [CommandSpec(id: "ok", executable: "/usr/bin/true")])
        config.executables["claude"] = fake.path
        config.executables["npm"] = "/opt/npm"
        config.orchestrator = ModelSelection(provider: .claude)
        var autopilot = Autopilot(retries: 0, escalate: false, crossReview: false, learn: false, checkPlans: false, checkResults: false,
                                  learnRouting: false, repairInPlace: false)
        autopilot.draftFixPlans = false
        config.autopilot = autopilot
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(config, to: paths.config)

        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(await engine.project?.config.screenshotCommand == nil, "a README isn't a front end")
        let task = TaskDefinition(id: "T1", title: "Build the simulator UI", description: "FAKE-WRITE:simulator-ui/package.json FAKE-FROM:\(package.path)",
                                  agent: .claude, acceptanceCriteria: ["It serves the simulator"])
        let claude = ModelSelection(provider: .claude)
        let proposed = ProposedPlan(plan: TaskPlan(goal: "Simulator UI", tasks: [task]), orchestrator: claude,
                                    requestText: "Build the simulator UI", assignments: ["T1": claude])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)
        let deadline = Date().addingTimeInterval(60)
        // The setup is saved, then said in the chat.
        while Date() < deadline, await !engine.chat.contains(where: { $0.text.contains("Setup now installs") }) {
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(await engine.project?.store.ledger.tasks.first?.status == .merged)
        let saved = try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config))
        let arguments = saved.screenshotCommand?.arguments ?? []
        #expect(arguments.first?.hasSuffix("/tools/web-screens.sh") == true && Array(arguments.dropFirst()) == ["{out}", "--in", "simulator-ui"])
        #expect(saved.setupCommands.last.map { [$0.id] + $0.arguments } == ["simulator-ui-install", "--prefix", "simulator-ui", "install"])
        #expect(saved.pendingFrontEndSetup == nil && saved.screenshotCommandSeen == true)
        let chat = await engine.chat.map(\.text)
        #expect(chat.contains { $0.contains("T1 made simulator-ui a web front end, so Platform takes screenshots of it from now on")
            && $0.contains("added when this plan finishes") }, "\(chat)")
        #expect(chat.contains { $0.contains("Setup now installs simulator-ui's dependencies (npm --prefix simulator-ui install)") }, "\(chat)")
    }
}

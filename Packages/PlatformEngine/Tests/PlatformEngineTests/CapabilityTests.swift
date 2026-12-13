import Foundation
import Testing
import PlatformKit
@testable import PlatformEngine

/// Workers running the checks, screenshots, web research and sandboxed agents the user added.
struct CapabilityTests {
    private func temporaryFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs a program and returns its exit status and combined output.
    private func run(_ executable: String, _ arguments: [String] = [], environment: [String: String], cwd: String? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test func claudeWorkersRunOnlyTheHostsScriptsAndNeverTheUsersSettings() throws {
        let check = "/Users/someone/Library/Caches/Platform/worker-tools/ab12cd34/check"
        let run = "/Users/someone/Library/Caches/Platform/worker-tools/ab12cd34/run"
        let browse = "/Users/someone/Library/Caches/Platform/worker-tools/ab12cd34/browse"
        let capabilities = RunCapabilities(
            commands: [check, check + " test", "/bin/rm *", "npm test", "/x/check; rm -rf /", "/x/$(id)", "/x/a && b"],
            extraDirectories: ["/tmp/screens"], images: ["/tmp/a.png"], webResearch: true,
            // Only the host's own run and browse scripts take arguments: not a shell, not another folder's script, not a
            // crafted path.
            scriptsWithArguments: [run, browse, "/bin/sh", "/x/run", "/x/browse", run + "; rm -rf /", browse + " *",
                                   "/Users/someone/Library/Caches/Platform/worker-tools/zz/run",
                                   "/Users/someone/Library/Caches/Platform/worker-tools/ab12cd34/check"],
            helpers: true)
        for role in [AgentRole.planner, .worker, .chat, .reviewer] {
            let invocation = AgentInvocation(role: role, model: "m", schemaJSON: nil, schemaPath: nil,
                                             runDirectory: URL(fileURLWithPath: "/tmp/run"), capabilities: capabilities)
            let arguments = ClaudeAdapter().arguments(for: invocation)
            // The user's own settings (extra folders, saved allow rules) never load.
            let sources = try #require(arguments.firstIndex(of: "--setting-sources"))
            #expect(arguments[sources + 1] == "")
            let tools = try #require(arguments.firstIndex(of: "--tools").map { arguments[$0 + 1].split(separator: ",").map(String.init) })
            let bashRules = arguments.filter { $0.hasPrefix("Bash") }
            if role == .worker {
                #expect(tools.contains("Bash"))
                // Exactly the host's scripts: no patterns, no shell syntax, no plain commands; run with its arguments.
                #expect(bashRules == ["Bash(\(check))", "Bash(\(check) test)", "Bash(\(run))", "Bash(\(run) *)", "Bash(\(browse))", "Bash(\(browse) *)"])
                #expect(arguments.contains("acceptEdits"))
            } else {
                #expect(!tools.contains("Bash") && bashRules.isEmpty)
                #expect(arguments.contains("plan"))
            }
            #expect(!arguments.contains { $0.contains("*") && $0 != "mcp__*" && $0 != "Bash(\(run) *)" && $0 != "Bash(\(browse) *)" })
            // Helpers of its own for the roles that work and plan.
            #expect(tools.contains("Task") == (role == .worker || role == .planner))
            let researching = role == .chat || role == .planner
            #expect(tools.contains("WebSearch") == researching && arguments.contains("WebFetch") == researching)
            #expect(!tools.contains("WebSearch") || !tools.contains("Bash"))
            #expect(!arguments.contains { $0 == "--bare" || $0.contains("dangerously") || $0 == "bypassPermissions" })

            let codex = CodexAdapter().arguments(for: invocation)
            #expect(codex.first == "exec" && codex.last == "-")
            #expect(codex.contains("--image=/tmp/a.png"))
            #expect(codex.contains("web_search=\"live\"") == researching)
            #expect(codex.contains("--add-dir") == (role == .worker))
            #expect(codex.contains(role == .worker ? "workspace-write" : "read-only"))
            #expect(!codex.contains { $0.contains("danger") || $0.contains("bypass") || $0 == "--full-auto" })
        }
        // No capabilities: the same tools as before, and still no user settings.
        let plain = ClaudeAdapter().arguments(for: AgentInvocation(role: .worker, model: "m", schemaJSON: nil, schemaPath: nil,
                                                                  runDirectory: URL(fileURLWithPath: "/tmp/run")))
        #expect(plain.contains("Read,Glob,Grep,Edit,Write") && !plain.contains("--allowedTools") && plain.contains("--setting-sources"))
    }

    @Test func checkScriptRunsTheChecksLikeVerificationAndNothingElseLeaks() throws {
        let base = try temporaryFolder("worker-tools")
        defer { try? FileManager.default.removeItem(at: base) }
        let worktree = base.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let keys = base.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: keys, withIntermediateDirectories: true)
        try "not a real key".write(to: keys.appendingPathComponent("fake_key"), atomically: true, encoding: .utf8)
        let checks = [
            CommandSpec(id: "env", executable: "/usr/bin/env"),
            CommandSpec(id: "fail", executable: "/bin/sh", arguments: ["-c", "echo broken in $(pwd); exit 3"]),
            CommandSpec(id: "never", executable: "/bin/echo", arguments: ["not reached"]),
            CommandSpec(id: "slow", executable: "/bin/sleep", arguments: ["5"], timeoutSeconds: 1),
            CommandSpec(id: "key", executable: "/bin/dd", arguments: ["if=\(keys.path)/fake_key", "of=/dev/null"]),
            CommandSpec(id: "key-off", executable: "/bin/dd", arguments: ["if=\(keys.path)/fake_key", "of=/dev/null"], sandbox: .off),
        ]
        let shot = CommandSpec(id: "shot", executable: "/bin/sh", arguments: ["-c", "printf png > \"$0/screen.png\"", "{out}"])
        let screens = base.appendingPathComponent("screens")
        let tools = try #require(try WorkerTools.make(runID: UUID(), worktree: worktree.path, checks: checks, screenshot: shot,
                                                      screens: screens, path: "/usr/bin:/bin", home: base.path))
        let check = try #require(tools.checkPath)
        let look = try #require(tools.lookPath)
        #expect(check.hasPrefix(base.path + "/Library/Caches/Platform/worker-tools/"))
        #expect(tools.commands == [check, "\(check) env", "\(check) fail", "\(check) never", "\(check) slow", "\(check) key", "\(check) key-off", look])
        #expect(tools.commands.allSatisfy(RunCapabilities.isExact))
        #expect(tools.promptBlock.contains("CHECKS YOU CAN RUN") && tools.promptBlock.contains(check) && tools.promptBlock.contains(look))

        // The worker's own environment holds more than the host passes on; the checks see only the allowlist.
        let environment = ["HOME": base.path, "USER": "tester", "PATH": "/usr/bin:/bin", "TMPDIR": base.path, "SECRET_TOKEN": "leak"]
        let all = try run(check, environment: environment, cwd: "/")
        #expect(all.status == 1)
        #expect(all.output.contains("── env passed") && all.output.contains("PATH=/usr/bin:/bin") && all.output.contains("USER=tester"))
        #expect(all.output.contains("PLATFORM_OUTER_SANDBOX=1"))   // in the checks' sandbox, like verification
        #expect(!all.output.contains("SECRET_TOKEN"))
        #expect(all.output.contains("broken in \(worktree.path)") || all.output.contains("broken in /private\(worktree.path)"))
        #expect(all.output.contains("── fail FAILED (exit 3)"))
        #expect(!all.output.contains("not reached"))   // stops at the first failure, like verification

        #expect(try run(check, ["fail"], environment: environment).status == 3)
        #expect(try run(check, ["never"], environment: environment).output.contains("── never passed"))
        let slow = try run(check, ["slow"], environment: environment)
        #expect(slow.status != 0 && slow.output.contains("slow timed out after 1s"))
        let unknown = try run(check, ["nope"], environment: environment)
        #expect(unknown.status == 2 && unknown.output.contains("Checks: env fail never slow key key-off"))
        // The sandbox keeps the key away, as it does from verification; a check set to Off runs as you.
        let key = try run(check, ["key"], environment: environment)
        #expect(key.status != 0 && key.output.contains("── key FAILED"), "\(key.output)")
        #expect(try run(check, ["key-off"], environment: environment).output.contains("── key-off passed"))
        #expect(FileManager.default.fileExists(atPath: tools.directory.appendingPathComponent("check.sb").path))

        let looked = try run(look, environment: environment)
        #expect(looked.status == 0 && looked.output.contains("screen.png"))
        #expect(FileManager.default.fileExists(atPath: screens.appendingPathComponent("screen.png").path))

        tools.remove()
        #expect(!FileManager.default.fileExists(atPath: tools.directory.path))
    }

    /// `run`: any command the worker likes, in its worktree, inside a sandbox that writes only the worktree (and
    /// temporary folders and caches), reads no credentials, reaches only this Mac, and stops whatever it started.
    @Test func runLetsWorkersExperimentInsideASandbox() throws {
        let home = NSHomeDirectory()
        let base = try temporaryFolder("worker-run")
        defer { try? FileManager.default.removeItem(at: base) }
        let worktree = base.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "gitdir: /somewhere/.git/worktrees/t1\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let outside = home + "/platform-run-test-\(UUID().uuidString.prefix(8)).txt"
        defer { try? FileManager.default.removeItem(atPath: outside) }
        let tools = try #require(try WorkerTools.make(runID: UUID(), worktree: worktree.path, checks: [], screenshot: nil, screens: nil,
                                                      path: "/usr/bin:/bin:/usr/sbin:/sbin", runCommands: true, home: home))
        defer { tools.remove() }
        let run = try #require(tools.runPath)
        #expect(RunCapabilities.isHostScript(run) && tools.capabilities.scriptsWithArguments == [run])
        #expect(tools.promptBlock.contains("RUNNING YOUR OWN COMMANDS") && !tools.promptBlock.contains("only commands you can run"))
        let environment = ["HOME": home, "PATH": "/usr/bin:/bin", "SECRET_TOKEN": "leak"]

        // It runs in the worktree, writes there, and sees only the allowlisted environment.
        let made = try self.run(run, ["echo made > note.txt && cat note.txt && pwd && env"], environment: environment)
        #expect(made.status == 0 && made.output.contains("made") && made.output.contains("── exit 0"), "\(made.output)")
        #expect(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("note.txt").path))
        #expect(!made.output.contains("SECRET_TOKEN"))
        let failed = try self.run(run, ["exit 7"], environment: environment)
        #expect(failed.status == 7 && failed.output.contains("── exit 7"))

        // Not outside it, not the worktree's git link, not Platform's scripts; no credentials read.
        let refused = try self.run(run, ["""
            echo x > '\(outside)' 2>/dev/null && echo WROTE-HOME
            echo x > .git 2>/dev/null && echo WROTE-GIT
            echo x > '\(tools.directory.path)/check' 2>/dev/null && echo WROTE-TOOLS
            cat '\(run)' >/dev/null 2>&1 && echo READ-TOOLS
            echo done
            """], environment: environment)
        #expect(refused.output.contains("done") && !refused.output.contains("WROTE-") && !refused.output.contains("READ-TOOLS"), "\(refused.output)")
        #expect(!FileManager.default.fileExists(atPath: outside))
        #expect(try String(contentsOf: worktree.appendingPathComponent(".git"), encoding: .utf8).hasPrefix("gitdir:"))

        // This Mac only: a server it starts answers, the internet and DNS don't, and the server is gone afterwards.
        let port = Int.random(in: 47_000...47_999)
        let served = try self.run(run, ["""
            /usr/bin/python3 -m http.server \(port) --bind 127.0.0.1 >/dev/null 2>&1 &
            for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null http://localhost:\(port)/ && break; sleep 0.5; done
            curl -s -o /dev/null -w 'local %{http_code}\\n' http://localhost:\(port)/
            curl -s -m 5 -o /dev/null https://example.com/ || echo internet-refused
            /usr/bin/python3 -c 'import socket; socket.gethostbyname("example.com")' 2>/dev/null || echo dns-refused
            """], environment: environment)
        #expect(served.output.contains("local 200") && served.output.contains("internet-refused") && served.output.contains("dns-refused"),
                "\(served.output)")
        try? Thread.sleep(forTimeInterval: 0.5)
        #expect(try self.run("/bin/ps", ["-axo", "command="], environment: [:]).output.split(separator: "\n").allSatisfy { !$0.contains("http.server \(port)") },
                "the server outlived the command")
        #expect(try self.run(run, [], environment: environment).status == 2)
    }

    /// The host's setup, checks, gate and screenshots run in `run`'s sandbox (`CheckSandbox`): a check that reads a key,
    /// writes outside its worktree or touches the worktree's git link or Platform's data fails; it reaches only this Mac
    /// (setup, and a check allowed it, the internet too), never an SSH agent; and Off runs a command as you.
    @Test func checksRunInASandboxThatKeepsKeysAndEverythingButTheWorktreeAway() async throws {
        // A home of its own, so the key is a fake one; Platform's data folder and a worktree in it, as the app has them.
        let base = try temporaryFolder("cs")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home")
        let support = home.appendingPathComponent("Library/Application Support/Platform")
        let worktree = support.appendingPathComponent("projects/p/worktrees/t1")
        let keys = home.appendingPathComponent(".ssh")
        for folder in [keys, worktree, support.appendingPathComponent("tools")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "not a real key".write(to: keys.appendingPathComponent("fake_key"), atomically: true, encoding: .utf8)
        try "{}".write(to: support.appendingPathComponent("projects/p/ledger.json"), atomically: true, encoding: .utf8)
        try "echo helper".write(to: support.appendingPathComponent("tools/helper.sh"), atomically: true, encoding: .utf8)
        try "gitdir: /elsewhere/.git/worktrees/t1\n".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "console.log('main ran')".write(to: worktree.appendingPathComponent("main.js"), atomically: true, encoding: .utf8)
        let outside = NSHomeDirectory() + "/platform-check-test-\(UUID().uuidString.prefix(8)).txt"
        defer { try? FileManager.default.removeItem(atPath: outside) }
        // Sockets: an SSH agent where macOS puts one and one in ~/.ssh, and an ordinary one beside them.
        let listeners = "/private/tmp/com.apple.launchd.platform-test-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: listeners) }
        try FileManager.default.createDirectory(atPath: listeners, withIntermediateDirectories: true)
        let sockets = [listeners + "/Listeners", keys.path + "/agent.sock", base.path + "/other.sock"]
        let bound = try run("/usr/bin/python3", ["-c", "import socket,sys\nfor p in sys.argv[1:]:\n  socket.socket(socket.AF_UNIX).bind(p)"] + sockets,
                            environment: ["PATH": "/usr/bin:/bin"])
        #expect(bound.status == 0, "\(bound.output)")

        let sandbox = CheckSandbox(home: home.path, supportDirectory: support.path)
        let environment = ShellEnvironment.childEnvironment(path: "/usr/bin:/bin:/usr/sbin:/sbin")
        /// Whether it passed, and its log: the header (the command line, its folder and sandbox), then what it printed.
        func check(_ script: String, _ mode: CommandSandbox = .local) async -> (passed: Bool, log: String, header: String) {
            let spec = CommandSpec(id: "probe", executable: "/bin/sh", arguments: ["-c", script], timeoutSeconds: 120)
            let log = base.appendingPathComponent("logs/\(UUID().uuidString).log")
            let result = await CommandRunner.run(spec, cwd: worktree.path, environment: environment, logURL: log, sandbox: sandbox.use(mode))
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let split = text.range(of: "\n\n")
            return (result.passed, split.map { String(text[$0.upperBound...]) } ?? text, split.map { String(text[..<$0.lowerBound]) } ?? "")
        }

        // A check that reads a key fails; so does one that writes outside its worktree.
        let reads = await check("dd if='\(keys.path)/fake_key' of=/dev/null")
        #expect(!reads.passed && reads.header.contains("# sandbox: writes only the worktree"), "\(reads.log)")
        let writes = await check("echo x > '\(outside)'")
        #expect(!writes.passed && !FileManager.default.fileExists(atPath: outside), "\(writes.log)")
        // The worktree's git link and Platform's data stay out of reach; its helpers, the worktree, temporary folders
        // and caches don't. Tools that resolve paths still work in a worktree inside Platform's folder.
        let probe = await check("""
            echo x > .git 2>/dev/null && echo WROTE-GITLINK
            dd if='\(support.path)/projects/p/ledger.json' of=/dev/null 2>/dev/null && echo READ-PLATFORM
            ls '\(support.path)/projects/p' >/dev/null 2>&1 && echo LISTED-PLATFORM
            touch '\(support.path)/projects/p/x' 2>/dev/null && echo WROTE-PLATFORM
            dd if='\(support.path)/tools/helper.sh' of=/dev/null 2>/dev/null && echo read-tools
            echo made > note.txt && echo wrote-worktree
            touch "${TMPDIR:-/tmp}/platform-check-probe" && rm "${TMPDIR:-/tmp}/platform-check-probe" && echo wrote-temporary
            /usr/bin/python3 -c 'import os; print("resolved", os.path.realpath("."))'
            """)
        #expect(probe.passed && probe.log.contains("read-tools") && probe.log.contains("wrote-worktree")
                && probe.log.contains("wrote-temporary") && probe.log.contains("resolved /"), "\(probe.log)")
        for refused in ["WROTE-GITLINK", "READ-PLATFORM", "LISTED-PLATFORM", "WROTE-PLATFORM"] {
            #expect(!probe.log.contains(refused), "\(refused): \(probe.log)")
        }
        #expect(try String(contentsOf: worktree.appendingPathComponent(".git"), encoding: .utf8).hasPrefix("gitdir:"))
        // Node looks at every folder above the worktree when it resolves a path: Platform's folders hide only what's in them.
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        if let node = folders.map({ $0 + "/node" }).first(where: FileManager.default.isExecutableFile(atPath:)) {
            let ran = await check("'\(node)' main.js && '\(node)' -e 'console.log(require(\"fs\").realpathSync(\".\"))'")
            #expect(ran.passed && ran.log.contains("main ran"), "\(ran.log)")
        }

        // Network: checks reach this Mac's sockets but not DNS (so no names, and no internet); setup does. Never an SSH
        // agent, whatever the mode.
        let reach = """
            reach() { /usr/bin/python3 -c 'import socket,sys
            s = socket.socket(socket.AF_UNIX)
            try:
              s.connect(sys.argv[1]); print("open")
            except PermissionError: print("denied")
            except OSError: print("reachable")' "$1"; }
            echo "agent $(reach '\(sockets[0])')"; echo "keys $(reach '\(sockets[1])')"; echo "other $(reach '\(sockets[2])')"
            echo "dns $(reach /private/var/run/mDNSResponder)"
            """
        let local = await check(reach)
        let internet = await check(reach, .internet)
        for (log, dns) in [(local.log, "dns denied"), (internet.log, "dns open")] {
            #expect(log.contains("agent denied") && log.contains("keys denied") && log.contains("other reachable") && log.contains(dns), "\(log)")
        }
        // A Flutter SDK (here a stand-in, outside every folder a check may write): its launcher's stamps and the tool's
        // lock are written on every run, even by `flutter test`; nothing else of the SDK is.
        let sdk = NSHomeDirectory() + "/platform-flutter-test-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: sdk) }
        try FileManager.default.createDirectory(atPath: sdk + "/bin/cache/dart-sdk/bin", withIntermediateDirectories: true)
        try "dart".write(toFile: sdk + "/bin/cache/dart-sdk/bin/dart", atomically: true, encoding: .utf8)
        let flutter = await check("""
            cache='\(sdk)/bin/cache'
            echo v1 > "$cache/engine.stamp.tmp.42" && mv "$cache/engine.stamp.tmp.42" "$cache/engine.stamp" && echo wrote-stamp
            echo > "$cache/engine.realm" && echo wrote-realm
            : > "$cache/lockfile" && echo wrote-lock
            echo x > "$cache/dart-sdk/bin/dart" 2>/dev/null && echo WROTE-DART
            echo x > "$cache/other.snapshot" 2>/dev/null && echo WROTE-OTHER
            echo x > '\(sdk)/bin/flutter' 2>/dev/null && echo WROTE-LAUNCHER
            true
            """)
        for wrote in ["wrote-stamp", "wrote-realm", "wrote-lock"] { #expect(flutter.log.contains(wrote), "\(wrote): \(flutter.log)") }
        for refused in ["WROTE-DART", "WROTE-OTHER", "WROTE-LAUNCHER"] { #expect(!flutter.log.contains(refused), "\(refused): \(flutter.log)") }
        #expect(try String(contentsOfFile: sdk + "/bin/cache/dart-sdk/bin/dart", encoding: .utf8) == "dart")

        // Off: the command runs as you, as every check did before the sandbox.
        let off = await check("dd if='\(keys.path)/fake_key' of=/dev/null", .off)
        #expect(off.passed && off.header.contains("# sandbox: off"), "\(off.log)")

        // The profile `run` and the checks share keeps credentials denied even inside a folder a command may read, and
        // has macOS open no app and send no Apple Events for it (`open -a` would run outside the sandbox).
        let profile = sandbox.profile(worktree: worktree.path, internet: false)
        #expect(profile.contains("(deny lsopen appleevent-send)"))
        #expect(profile.contains("(deny network-outbound)") && !sandbox.profile(worktree: worktree.path, internet: true).contains("(deny network-outbound)\n"))
        #expect(profile.range(of: "(deny file-read-data file-read-xattr (subpath \"\(ProfileAdapter.realPath(keys.path))\"")!.lowerBound
                > profile.range(of: "(allow file-read-data")!.lowerBound)
    }

    /// Ordinary checks still pass in the sandbox: a Swift package's tests (SwiftPM's own sandbox turned off inside it)
    /// and a Node project's `npm test`, with the real home folder's caches.
    @Test func swiftAndNodeChecksPassInTheSandbox() async throws {
        let worktree = try temporaryFolder("checks-pass")
        defer { try? FileManager.default.removeItem(at: worktree) }
        let sandbox = CheckSandbox()
        func passes(_ spec: CommandSpec, path: String, setup: Bool = false) async -> (Bool, String) {
            let log = worktree.appendingPathComponent(".logs/\(spec.id).log")
            let result = await CommandRunner.run(spec, cwd: worktree.path, environment: ShellEnvironment.childEnvironment(path: path),
                                                 logURL: log, sandbox: sandbox.use(spec.effectiveSandbox(setup: setup)))
            return (result.passed, (try? String(contentsOf: log, encoding: .utf8)) ?? "")
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/swift") {
            try FileManager.default.createDirectory(at: worktree.appendingPathComponent("Sources/Tiny"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: worktree.appendingPathComponent("Tests/TinyTests"), withIntermediateDirectories: true)
            try """
                // swift-tools-version:5.9
                import PackageDescription
                let package = Package(name: "Tiny", targets: [.target(name: "Tiny"), .testTarget(name: "TinyTests", dependencies: ["Tiny"])])
                """.write(to: worktree.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
            try "public func twice(_ x: Int) -> Int { x * 2 }\n".write(to: worktree.appendingPathComponent("Sources/Tiny/Tiny.swift"), atomically: true, encoding: .utf8)
            try "import Testing\n@testable import Tiny\n@Test func doubles() { #expect(twice(2) == 4) }\n"
                .write(to: worktree.appendingPathComponent("Tests/TinyTests/TinyTests.swift"), atomically: true, encoding: .utf8)
            let (passed, log) = await passes(CommandSpec(id: "swift-test", executable: "/usr/bin/swift", arguments: ["test"], timeoutSeconds: 900),
                                             path: ShellEnvironment.systemPATH)
            #expect(passed, "\(log)")
        }
        // npm from the shell's PATH (nvm, Homebrew), when there is one.
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        if let npm = folders.map({ $0 + "/npm" }).first(where: FileManager.default.isExecutableFile(atPath:)) {
            try #"{"name":"tiny","version":"1.0.0","scripts":{"test":"node --test"}}"#
                .write(to: worktree.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            try "const test = require('node:test'); const assert = require('node:assert');\ntest('adds', () => assert.strictEqual(1 + 1, 2));\n"
                .write(to: worktree.appendingPathComponent("tiny.test.js"), atomically: true, encoding: .utf8)
            let (passed, log) = await passes(CommandSpec(id: "npm-test", executable: npm, arguments: ["test"], timeoutSeconds: 300),
                                             path: (npm as NSString).deletingLastPathComponent + ":" + ShellEnvironment.systemPATH)
            // Node's TAP reporter says "# pass 1", its spec reporter (newer Node's default) "ℹ pass 1".
            #expect(passed && (log.contains("# pass 1") || log.contains("ℹ pass 1")), "\(log)")
        }
        // `flutter test`, when Flutter is installed: its launcher writes stamps in the SDK. Setup resolves the packages
        // (with the internet, as setup has); the check then finds them in the pub cache, with none.
        if let flutter = folders.map({ $0 + "/flutter" }).first(where: FileManager.default.isExecutableFile(atPath:)) {
            let app = worktree.appendingPathComponent("app")
            try FileManager.default.createDirectory(at: app.appendingPathComponent("test"), withIntermediateDirectories: true)
            try "name: tiny\nenvironment:\n  sdk: '>=3.0.0 <4.0.0'\ndev_dependencies:\n  flutter_test:\n    sdk: flutter\n"
                .write(to: app.appendingPathComponent("pubspec.yaml"), atomically: true, encoding: .utf8)
            try "import 'package:flutter_test/flutter_test.dart';\nvoid main() { test('adds', () => expect(1 + 1, 2)); }\n"
                .write(to: app.appendingPathComponent("test/tiny_test.dart"), atomically: true, encoding: .utf8)
            let path = (flutter as NSString).deletingLastPathComponent + ":" + ShellEnvironment.systemPATH
            let (got, setupLog) = await passes(CommandSpec(id: "flutter-pub-get", executable: "/usr/bin/env", arguments: ["-C", "app", flutter, "pub", "get"],
                                                           timeoutSeconds: 600), path: path, setup: true)
            #expect(got, "\(setupLog)")
            let (passed, log) = await passes(CommandSpec(id: "flutter-test", executable: "/usr/bin/env", arguments: ["-C", "app", flutter, "test"],
                                                         timeoutSeconds: 600), path: path)
            #expect(passed && log.contains("All tests passed"), "\(log)")
        }
    }

    @Test func addedAgentsRunInASandboxThatOnlyLetsThemWriteTheirOwnFolders() throws {
        let base = try temporaryFolder("profile-sandbox")
        defer { try? FileManager.default.removeItem(at: base) }
        let state = base.appendingPathComponent("state")
        let runDirectory = base.appendingPathComponent("run")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        // Somewhere it must not write: outside temporary folders, like a repository; and Platform's worker scripts.
        let outside = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/Platform/sandbox-test-\(UUID().uuidString.prefix(8))")
        let scripts = WorkerTools.root().appendingPathComponent("sandbox-test-\(UUID().uuidString.prefix(8))")
        for folder in [outside, scripts] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer {
            for folder in [outside, scripts] { try? FileManager.default.removeItem(at: folder) }
            try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/platform-sandbox-test.txt")
        }

        let adapter = ProfileAdapter(provider: AgentProvider("probe"),
                                     profile: AgentProfile(arguments: ["-p"], writableFolders: [state.path, "~", "/", "~/Library"]))
        let invocation = AgentInvocation(role: .chat, model: nil, schemaJSON: nil, schemaPath: nil, runDirectory: runDirectory)
        let script = """
        touch '\(outside.path)/repo.txt' 2>/dev/null && echo WROTE-OUTSIDE
        touch '\(scripts.path)/check' 2>/dev/null && echo WROTE-SCRIPTS
        touch "$HOME/platform-sandbox-test.txt" 2>/dev/null && echo WROTE-HOME
        touch '\(state.path)/session.json' && echo WROTE-STATE
        touch '\(runDirectory.path)/note.txt' && echo WROTE-RUN
        echo answered
        """
        let launch = adapter.launch(executable: "/bin/sh", arguments: ["-c", script], invocation: invocation)
        #expect(launch.executable == "/usr/bin/sandbox-exec")
        let result = try run(launch.executable, launch.arguments, environment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"])
        #expect(result.output.contains("WROTE-STATE") && result.output.contains("WROTE-RUN") && result.output.contains("answered"), "\(result.output)")
        #expect(!result.output.contains("WROTE-OUTSIDE") && !result.output.contains("WROTE-SCRIPTS") && !result.output.contains("WROTE-HOME"))
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("repo.txt").path))
        #expect(!FileManager.default.fileExists(atPath: scripts.appendingPathComponent("check").path))
        // The home folder, the whole Library and "/" were refused as writable folders.
        let writable = adapter.writableFolders(runDirectory: runDirectory.path)
        #expect(writable.contains("/private/tmp") && writable.contains("/private/var/folders"))
        #expect(ProfileAdapter.realPath("/tmp/not-there-yet/x") == "/private/tmp/not-there-yet/x")
        #expect(!writable.contains(NSHomeDirectory()) && !writable.contains("/") && !writable.contains(NSHomeDirectory() + "/Library"))

        // Plain output becomes the answer, colour codes removed.
        var normalizer = PlainTextNormalizer()
        _ = normalizer.consume(line: "\u{1B}[1mHello\u{1B}[0m")
        _ = normalizer.consume(line: "world")
        #expect(normalizer.summary.finalText == "Hello\nworld")
        // A profile never makes an agent a planner or reviewer (it may take tasks: `workerAdapter(for:)`).
        let profiles = ["probe-agent": AgentProfile(arguments: ["-p"]), "claude": AgentProfile(arguments: []), "kimi": AgentProfile(arguments: [])]
        #expect(AgentAdapters.adapter(for: AgentProvider("probe-agent")) == nil)
        #expect(AgentAdapters.chatAdapter(for: AgentProvider("probe-agent"), profiles: profiles) is ProfileAdapter)
        #expect(AgentAdapters.chatAdapter(for: AgentProvider("probe-agent")) == nil)
        // A built-in can't be replaced by a profile.
        #expect(AgentAdapters.chatAdapter(for: .claude, profiles: profiles) is ClaudeAdapter)
        #expect(AgentAdapters.chatAdapter(for: .kimi, profiles: profiles) is KimiAdapter)
    }

    /// Kimi Code and agents you add can take tasks: as a worker the sandbox lets them write the task's worktree too, never
    /// its `.git` link, nothing else of the repository's or yours, and no credentials; outside a task, not even the folder
    /// they run in. Kimi's own settings and program stay unwritable, so nothing it changes there runs outside a sandbox.
    @Test func agentsDoingATaskWriteOnlyTheirWorktreeAndReadNoCredentials() throws {
        // Outside temporary folders, which every agent may write.
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/platform-sandbox-test-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home")
        let worktree = base.appendingPathComponent("worktree")
        let runDirectory = base.appendingPathComponent("run")
        let keys = home.appendingPathComponent(".ssh")
        let repository = home.appendingPathComponent("Projects/app")
        for folder in [keys, home.appendingPathComponent(".kimi-code/bin"), worktree, runDirectory, repository] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "not a real key".write(to: keys.appendingPathComponent("fake_key"), atomically: true, encoding: .utf8)
        try "default_model = \"k3\"".write(to: home.appendingPathComponent(".kimi-code/config.toml"), atomically: true, encoding: .utf8)
        try "gitdir: /elsewhere".write(to: worktree.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let script = """
        touch new.txt 2>/dev/null && echo WROTE-WORKTREE
        echo x >> .git 2>/dev/null && echo WROTE-GITLINK
        touch '\(repository.path)/x' 2>/dev/null && echo WROTE-REPOSITORY
        dd if='\(keys.path)/fake_key' of=/dev/null 2>/dev/null && echo READ-KEY
        touch '\(home.path)/.kimi-code/session.json' 2>/dev/null && echo WROTE-OWN
        echo 'x = 1' >> '\(home.path)/.kimi-code/config.toml' 2>/dev/null && echo WROTE-SETTINGS
        touch '\(home.path)/.kimi-code/bin/kimi' 2>/dev/null && echo WROTE-PROGRAM
        echo answered
        """
        func outcome(_ adapter: any AgentAdapter, role: AgentRole) throws -> String {
            let invocation = AgentInvocation(role: role, model: nil, schemaJSON: nil, schemaPath: nil, runDirectory: runDirectory,
                                             workingDirectory: worktree.path)
            let launch = adapter.launch(executable: "/bin/sh", arguments: ["-c", script], invocation: invocation)
            #expect(launch.executable == "/usr/bin/sandbox-exec")
            return try run(launch.executable, launch.arguments, environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"], cwd: worktree.path).output
        }
        let kimi = KimiAdapter(home: home.path)
        let working = try outcome(kimi, role: .worker)
        #expect(working.contains("WROTE-WORKTREE") && working.contains("WROTE-OWN") && working.contains("answered"), "\(working)")
        for refused in ["WROTE-GITLINK", "WROTE-REPOSITORY", "READ-KEY", "WROTE-SETTINGS", "WROTE-PROGRAM"] {
            #expect(!working.contains(refused), "\(refused): \(working)")
        }
        #expect(try String(contentsOf: worktree.appendingPathComponent(".git"), encoding: .utf8) == "gitdir: /elsewhere")
        try? FileManager.default.removeItem(at: worktree.appendingPathComponent("new.txt"))
        // In a chat or a second read it writes nothing of the folder it works in.
        let reading = try outcome(kimi, role: .chat)
        #expect(!reading.contains("WROTE-WORKTREE") && !reading.contains("READ-KEY") && reading.contains("answered"), "\(reading)")
        // An agent you added: the same rules, with only the folders its profile names as its own.
        let added = ProfileAdapter(provider: AgentProvider("probe"), profile: AgentProfile(arguments: ["-p"]), home: home.path)
        let addedWorking = try outcome(added, role: .worker)
        #expect(addedWorking.contains("WROTE-WORKTREE") && !addedWorking.contains("READ-KEY") && !addedWorking.contains("WROTE-GITLINK")
                && !addedWorking.contains("WROTE-OWN"), "\(addedWorking)")
        try? FileManager.default.removeItem(at: worktree.appendingPathComponent("new.txt"))
        // They plan and review too, and in those roles the sandbox lets them write nothing of the code they read.
        for adapter in [kimi as any AgentAdapter, added] {
            for role in [AgentRole.planner, .reviewer] {
                let leading = try outcome(adapter, role: role)
                for refused in ["WROTE-WORKTREE", "WROTE-GITLINK", "WROTE-REPOSITORY", "READ-KEY"] {
                    #expect(!leading.contains(refused), "\(adapter.provider) as \(role): \(refused): \(leading)")
                }
                #expect(leading.contains("answered"), "\(adapter.provider) as \(role): \(leading)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: worktree.appendingPathComponent("new.txt").path))
        // Every role, always in Platform's sandbox: never a built-in adapter, so never host scripts.
        #expect(AgentAdapters.workerAdapter(for: .kimi) is KimiAdapter && AgentAdapters.leadAdapter(for: .kimi) is KimiAdapter)
        #expect(AgentAdapters.adapter(for: .kimi) == nil)
        let profiles = ["probe": AgentProfile(arguments: ["-p"])]
        #expect(AgentAdapters.workerAdapter(for: AgentProvider("probe"), profiles: profiles) is ProfileAdapter)
        #expect(AgentAdapters.leadAdapter(for: AgentProvider("probe"), profiles: profiles) is ProfileAdapter)
        #expect(AgentAdapters.adapter(for: AgentProvider("probe")) == nil)
    }

    /// A task's worktree lives inside Platform's data folder. Kimi Code resolves the folder it runs in, looking at every
    /// folder above it; when the sandbox hid those folders altogether, every second read came back empty. They show
    /// now, their contents don't (the ledger beside the worktree stays unreadable), and the worktree reads as before.
    @Test func agentsSeePlatformsFoldersButNotWhatIsInThem() throws {
        let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/platform-sandbox-test-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home")
        let platform = home.appendingPathComponent("Library/Application Support/Platform")
        let project = platform.appendingPathComponent("projects/p")
        let worktree = project.appendingPathComponent("worktrees/t")
        let runDirectory = project.appendingPathComponent("runs/r")
        for folder in [worktree, runDirectory, home.appendingPathComponent(".kimi-code")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try "{}".write(to: project.appendingPathComponent("ledger.json"), atomically: true, encoding: .utf8)
        try "print(1)".write(to: worktree.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)
        let script = """
        /usr/bin/stat '\(platform.path)' >/dev/null 2>&1 && echo SAW-FOLDER
        /bin/realpath . >/dev/null 2>&1 && echo RESOLVED
        dd if=main.py of=/dev/null 2>/dev/null && echo READ-WORKTREE
        ls '\(project.path)' >/dev/null 2>&1 && echo LISTED-PROJECT
        dd if='\(project.path)/ledger.json' of=/dev/null 2>/dev/null && echo READ-LEDGER
        echo answered
        """
        for role in [AgentRole.chat, .worker] {
            let invocation = AgentInvocation(role: role, model: nil, schemaJSON: nil, schemaPath: nil, runDirectory: runDirectory,
                                             workingDirectory: worktree.path)
            let launch = KimiAdapter(home: home.path).launch(executable: "/bin/sh", arguments: ["-c", script], invocation: invocation)
            let output = try run(launch.executable, launch.arguments, environment: ["HOME": home.path, "PATH": "/usr/bin:/bin"],
                                 cwd: worktree.path).output
            for seen in ["SAW-FOLDER", "RESOLVED", "READ-WORKTREE", "answered"] { #expect(output.contains(seen), "\(role) \(seen): \(output)") }
            for hidden in ["LISTED-PROJECT", "READ-LEDGER"] { #expect(!output.contains(hidden), "\(role) \(hidden): \(output)") }
        }
    }

    @Test func profilePresetsForKnownCLIs() {
        #expect(AgentProfile.preset(forCommand: "/opt/homebrew/bin/gemini").arguments == ["-p"])
        #expect(AgentProfile.preset(forCommand: "gemini").writableFolders == ["~/.gemini"])
        #expect(AgentProfile.preset(forCommand: "opencode").arguments == ["run"])
        #expect(AgentProfile.preset(forCommand: "goose").arguments == ["run", "-t"])
        let unknown = AgentProfile.preset(forCommand: "mystery")
        #expect(unknown.arguments == ["-p"] && unknown.writableFolders == ["~/.mystery"])
        #expect(unknown.arguments(model: "big") == ["-p", "--model", "big"])
        #expect(unknown.arguments(model: nil) == ["-p"])
        #expect(unknown.summary == "-p <prompt>")
    }

    @Test func pythonProjectsGetAVirtualEnvironmentTheirLinterAndTests() throws {
        let repo = try temporaryFolder("python-detect")
        defer { try? FileManager.default.removeItem(at: repo) }
        try """
        [project]
        name = "x"
        [project.optional-dependencies]
        dev = ["pytest>=8", "ruff>=0.6"]
        [tool.ruff]
        line-length = 100
        """.write(to: repo.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("tests"), withIntermediateDirectories: true)
        let executables = ["python3": "/usr/bin/python3"]

        // Without .venv ignored nothing is installed into the worktree: a syntax check that writes nothing.
        var detected = CommandDetector.detect(repositoryRoot: repo.path, executables: executables)
        #expect(detected.setup.isEmpty)
        #expect(detected.verification.map(\.id) == ["python-syntax"])

        try "__pycache__/\n.venv/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        detected = CommandDetector.detect(repositoryRoot: repo.path, executables: executables)
        #expect(detected.setup.map(\.id) == ["venv", "install"])
        #expect(detected.setup[1].arguments.contains(".[dev]"))
        #expect(detected.verification.map(\.id) == ["ruff", "pytest"])
        #expect(detected.verification[1].arguments == [".venv/bin/python", "-m", "pytest", "-q"])

        // With uv, uv sets it up.
        detected = CommandDetector.detect(repositoryRoot: repo.path, executables: executables.merging(["uv": "/opt/uv"]) { a, _ in a })
        #expect(detected.setup.map(\.id) == ["uv-sync"] && detected.setup[0].arguments == ["sync", "--extra", "dev"])

        // A Makefile's targets when nothing else is recognised.
        let make = try temporaryFolder("make-detect")
        defer { try? FileManager.default.removeItem(at: make) }
        try "build:\n\tcc x.c\ntest: build\n\t./t\n".write(to: make.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        #expect(CommandDetector.detect(repositoryRoot: make.path, executables: ["make": "/usr/bin/make"]).verification.map(\.id)
                == ["make-build", "make-test"])
    }

    @Test func thePythonSyntaxCheckPassesAndFailsForReal() throws {
        let repo = try temporaryFolder("python-syntax")
        defer { try? FileManager.default.removeItem(at: repo) }
        try "[project]\nname = \"x\"\n".write(to: repo.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)
        try "def ok():\n    return 1\n".write(to: repo.appendingPathComponent("good.py"), atomically: true, encoding: .utf8)
        let spec = try #require(CommandDetector.detect(repositoryRoot: repo.path, executables: ["python3": "/usr/bin/python3"]).verification.first)
        let home = try temporaryFolder("python-home")
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["PATH": "/usr/bin:/bin", "HOME": home.path]
        #expect(try run(spec.executable, spec.arguments, environment: environment, cwd: repo.path).status == 0)
        try "def broken(:\n".write(to: repo.appendingPathComponent("bad.py"), atomically: true, encoding: .utf8)
        let failed = try run(spec.executable, spec.arguments, environment: environment, cwd: repo.path)
        #expect(failed.status == 1 && failed.output.contains("bad.py"))
        // It wrote nothing.
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: repo.path))
        #expect(left == ["pyproject.toml", "good.py", "bad.py"], "\(left)")
    }
}

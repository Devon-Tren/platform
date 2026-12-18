import Foundation
import PlatformKit

/// Scripts the host writes for one worker run, so the worker can do what the host would do after it, while it works:
/// - `check` runs the repository's checks exactly as verification will (same commands, order, environment variables,
///   time limits and sandbox, stopping at the first failure); `check <id>` runs one;
/// - `look` runs the repository's screenshot command into the run's screenshots folder, in the same sandbox as the
///   host's pictures, and lists the pictures;
/// - `run '<command>'` runs any command the worker wants, to investigate and experiment, inside a sandbox
///   (`sandboxProfile`): it writes only the worktree, temporary folders and build caches, reads no credentials, and
///   reaches only this Mac, so nothing can be downloaded, pushed or sent. Whatever it starts stops when it ends;
/// - `browse <step> ...` starts the app the way `look` does (Platform's web helper) and uses it in a headless browser,
///   one step at a time (open, click, type, press, select, wait, text, shot, ...), inside the same sandbox, so the
///   app and the browser reach only this Mac too.
///
/// They sit in `~/Library/Caches/Platform/worker-tools/<run>/`, outside the worktree, temporary folders and every
/// folder a worker or a sandboxed agent may write, so nothing an agent does can change what they run. A Claude worker
/// gets `check` and `look` as exact `Bash(<path>)` rules and `run` and `browse` with any arguments, and no other command; Codex
/// runs them inside its own sandbox, where it already runs commands of its own.
public struct WorkerTools: Sendable {
    public let directory: URL
    public let checkPath: String?
    public let lookPath: String?
    /// `run '<command>'`: the worker's own commands, in a sandbox.
    public let runPath: String?
    /// `browse <step> ...`: the worker uses the app in a headless browser, in the same sandbox.
    public let browsePath: String?
    /// Where `look` writes pictures (the worker may read and write it).
    public let screensDirectory: String?
    /// Check IDs `check <id>` accepts, in order.
    public let checkIDs: [String]
    let checkLines: [String]
    let lookLine: String?

    /// Exact command lines the worker may run.
    public var commands: [String] {
        var commands: [String] = []
        if let checkPath { commands += [checkPath] + checkIDs.map { "\(checkPath) \($0)" } }
        if let lookPath { commands.append(lookPath) }
        return commands
    }

    public var capabilities: RunCapabilities {
        RunCapabilities(commands: commands, extraDirectories: screensDirectory.map { [$0] } ?? [],
                        scriptsWithArguments: [runPath, browsePath].compactMap { $0 })
    }

    static func root(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent("Library/Caches/Platform/worker-tools", isDirectory: true)
    }

    /// Nil when there is nothing to run, or the folder's path can't be written as a plain command. `sandbox` is the one
    /// the host's checks run in (by default, the one for `home`).
    public static func make(runID: UUID, worktree: String, checks: [CommandSpec], screenshot: CommandSpec?, screens: URL?,
                            path: String, runCommands: Bool = false, browse: CommandSpec? = nil,
                            home: String = NSHomeDirectory(), sandbox: CheckSandbox? = nil) throws -> WorkerTools? {
        guard !checks.isEmpty || screenshot != nil || runCommands || browse != nil else { return nil }
        let sandbox = sandbox ?? CheckSandbox(home: home)
        let directory = root(home: home).appendingPathComponent(String(runID.uuidString.prefix(8)).lowercased(), isDirectory: true)
        guard RunCapabilities.isExact(directory.path + "/check") else { return nil }
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        // The checks' sandbox, as verification runs each command: its profile, or "" for one that runs outside it.
        func profile(for command: CommandSpec, named name: String, writable: [String] = []) throws -> String {
            let mode = command.effectiveSandbox(setup: false)
            guard mode != .off else { return "" }
            let url = directory.appendingPathComponent(name + (mode == .internet ? "-internet" : "") + ".sb")
            try write(sandbox.profile(worktree: worktree, internet: mode == .internet, writable: writable), to: url)
            return url.path
        }
        var checkPath: String?
        var ids: [String] = []
        if !checks.isEmpty {
            let url = directory.appendingPathComponent("check")
            let profiles = try checks.map { try profile(for: $0, named: "check") }
            try write(checkScript(worktree: worktree, checks: checks, profiles: profiles, path: path), to: url)
            checkPath = url.path
            ids = checks.map(\.id).filter(isPlainID)
        }
        var lookPath: String?
        var screensPath: String?
        if let screenshot, let screens {
            try FileManager.default.createDirectory(at: screens, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("look")
            let lookProfile = try profile(for: screenshot, named: "look", writable: [screens.path])
            try write(lookScript(worktree: worktree, command: screenshot, screens: screens.path, profile: lookProfile, path: path), to: url)
            lookPath = url.path
            screensPath = screens.path
        }
        var runPath: String?
        if runCommands {
            let profile = directory.appendingPathComponent("run.sb")
            try write(sandboxProfile(worktree: worktree, home: home, platformData: [sandbox.supportDirectory]), to: profile)
            let url = directory.appendingPathComponent("run")
            try write(runScript(worktree: worktree, profile: profile.path, path: path), to: url)
            runPath = url.path
        }
        // `browse` drives the app with Platform's web helper, which lives in Platform's support folder: the sandbox lets
        // it read the helper and write the pictures, and nothing else of Platform's.
        var browsePath: String?
        if let browse, Screenshots.isWebHelper(browse), let helper = browse.arguments.first, let screens {
            try FileManager.default.createDirectory(at: screens, withIntermediateDirectories: true)
            let profile = directory.appendingPathComponent("browse.sb")
            try write(sandboxProfile(worktree: worktree, home: home, writable: [screens.path],
                                     readable: [screens.path, (helper as NSString).deletingLastPathComponent],
                                     platformData: [sandbox.supportDirectory]), to: profile)
            let url = directory.appendingPathComponent("browse")
            try write(browseScript(worktree: worktree, command: browse, screens: screens.path, profile: profile.path, path: path), to: url)
            browsePath = url.path
            screensPath = screens.path
        }
        return WorkerTools(directory: directory, checkPath: checkPath, lookPath: lookPath, runPath: runPath, browsePath: browsePath,
                           screensDirectory: screensPath,
                           checkIDs: ids, checkLines: checks.map { "- \($0.id): \(Self.display($0))" },
                           lookLine: screenshot.map { Self.display($0) })
    }

    public func remove() { try? FileManager.default.removeItem(at: directory) }

    /// The worker prompt's section on them.
    public var promptBlock: String {
        var block = ""
        if let checkPath {
            block += """
            CHECKS YOU CAN RUN:
            After you finish, the host runs these checks on your change, in this order; the task fails if any fails:
            \(checkLines.joined(separator: "\n"))
            Run them yourself before you finish, with exactly this command (allow it up to 10 minutes): \(checkPath)
            \(checkIDs.isEmpty ? "" : "Or one at a time: \(checkPath) <\(checkIDs.joined(separator: "|"))>\n")\
            It prints each check's output and exit code. Fix what fails and run them again until they pass. Never change
            tests or check configuration to make one pass.\(runPath == nil ? " These are the only commands you can run." : "")

            """
        }
        if let runPath {
            block += """
            RUNNING YOUR OWN COMMANDS:
            \(runPath) '<command>' runs one shell command in your worktree and prints its output and exit code. Quote the
            whole command. It runs in a sandbox: it can read the repository and your tools, write only your worktree,
            temporary folders and build caches, and reach only this Mac (localhost): no internet, so nothing can be
            installed or downloaded. Each command may take up to 10 minutes, and anything it starts stops when it ends,
            so start a server and query it in the same command: '(npm run dev &) ; sleep 5; curl -s localhost:5173'.
            Use it the way a careful engineer would: reproduce a failure before fixing it, run the one test that matters
            (pytest -x tests/test_a.py::test_b, swift test --filter Name, npx vitest run file), print what you're unsure
            of, try a small script to check an assumption, then fix and run the checks. swift and xcodebuild work here
            as usual (Platform turns off their own sandboxes and code signing, which can't work inside this one). The
            host does every git write: never commit, branch, stash or reset.

            """
        }
        if let browsePath {
            block += """
            USING THE APP:
            \(browsePath) <step> ... starts the app (its dev server, or its pages) and uses it like a person would, in a
            headless browser, one step after another; then it prints what happened, what the page shows, its console
            errors and a picture of the result. Steps:
              open /path · click "<text>" · type "<field>" "<text>" · press Enter|Tab|Escape|ArrowDown|... ·
              select "<drop-down>" "<option>" · hover "<text>" · scroll down|up|top|bottom · wait "<text>"|<ms> · back ·
              phone · desktop · text · shot <name>
            A target is what a button, link or field says (its label, placeholder or aria-label) or a CSS selector. Each
            call starts fresh (a new browser, nobody signed in), so put a whole journey in one call:
              \(browsePath) open /login type Email a@b.co type Password hunter22 click "Sign in" wait Welcome shot signed-in
            Open the pictures with the Read tool. Use it to reproduce a bug the way a person meets it, and to prove what
            you built works when used, not only that it renders. It runs in a sandbox: the app and the browser reach only
            this Mac, and only the app's own pages open.

            """
        }
        if let lookPath, let screensDirectory {
            block += """
            SEEING THE INTERFACE:
            \(lookPath) takes screenshots of the app (\(lookLine ?? "the repository's screenshot command")) into \(screensDirectory)
            and prints their paths. After you change anything visible, run it, open each picture with the Read tool and
            check it against the acceptance criteria: nothing cut off, overlapping, misaligned, unreadable or off-style.
            Fix what looks wrong and look again.

            """
        }
        return block
    }

    // MARK: - Scripts

    static func isPlainID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 40 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    static func display(_ spec: CommandSpec) -> String {
        ([(spec.executable as NSString).lastPathComponent] + spec.arguments).joined(separator: " ")
    }

    /// Single-quoted for bash.
    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func write(_ script: String, to url: URL) throws {
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// The child environment verification uses (`ShellEnvironment.passthroughVariables` and the repository's PATH),
    /// rebuilt from the caller's variables: no value but PATH is written into the script.
    private static func environmentPrefix(path: String) -> String {
        let passthrough = ShellEnvironment.passthroughVariables.map { "${\($0):+\"\($0)=$\($0)\"}" }.joined(separator: " ")
        return "/usr/bin/env -i \(passthrough) PATH=\(quote(path))"
    }

    /// Runs a command with a time limit; SIGALRM ends it like the host's timeout.
    private static let limited = "/usr/bin/perl -e 'alarm shift @ARGV; exec @ARGV or die \"Could not start $ARGV[0]: $!\\n\"'"

    /// The lines that define `confined <limit> <profile> <program> <arguments...>`: it runs a repository command the way
    /// the host does, with the child environment and a time limit, in the checks' sandbox (`CheckSandbox`) unless its
    /// profile is "" (it runs outside the sandbox) or this script already runs inside another sandbox (Codex's), where a
    /// second can't start and the one around it confines the command instead.
    static func confinedPrelude(path: String) -> String {
        """
        wrapper=\(quote(CheckSandbox.script))
        nested=""
        /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2>/dev/null || nested=1
        confined() {
          local limit="$1" profile="$2"; shift 2
          if [ -z "$profile" ] || [ -n "$nested" ]; then
            \(environmentPrefix(path: path)) \(limited) "$limit" "$@"
          else
            \(environmentPrefix(path: path)) PLATFORM_OUTER_SANDBOX=1 \(limited) "$limit" /usr/bin/sandbox-exec -f "$profile" /bin/bash -c "$wrapper" "$@"
          fi
        }
        """
    }

    /// `profiles[i]` is the sandbox profile check `i` runs in, or "" when it runs outside the sandbox.
    static func checkScript(worktree: String, checks: [CommandSpec], profiles: [String], path: String) -> String {
        let functions = checks.enumerated().map { index, spec in
            "check_\(index + 1)() { run \(quote(spec.id)) \(quote(display(spec))) \(max(1, spec.timeoutSeconds)) \(quote(profiles[index])) "
                + ([spec.executable] + spec.arguments).map(quote).joined(separator: " ") + "; }"
        }.joined(separator: "\n")
        let all = checks.indices.map { "check_\($0 + 1) || exit 1" }.joined(separator: "\n    ")
        let cases = checks.enumerated().filter { isPlainID($0.element.id) }
            .map { "  \(quote($0.element.id))) check_\($0.offset + 1); exit $? ;;" }.joined(separator: "\n")
        let names = checks.map(\.id).filter(isPlainID).joined(separator: " ")
        return """
        #!/bin/bash
        # Written by Platform for one task attempt. Runs this repository's checks the way the host will verify the
        # change: same commands, order, environment, time limits and sandbox, stopping at the first failure.
        cd \(quote(worktree)) || { echo "The task's worktree is gone."; exit 1; }
        \(confinedPrelude(path: path))
        run() {
          local id="$1" shown="$2" limit="$3" profile="$4"; shift 4
          local log; log="$(mktemp "${TMPDIR:-/tmp}/platform-check.XXXXXX")" || exit 1
          echo "── $id: $shown"
          confined "$limit" "$profile" "$@" >"$log" 2>&1
          local code=$?
          local lines; lines=$(wc -l <"$log" | tr -d ' ')
          if [ "$lines" -gt 150 ]; then echo "… $((lines - 150)) earlier lines not shown"; fi
          tail -n 150 "$log"; rm -f "$log"
          if [ $code -eq 0 ]; then echo "── $id passed"
          elif [ $code -eq 142 ]; then echo "── $id timed out after ${limit}s"
          else echo "── $id FAILED (exit $code)"; fi
          echo
          return $code
        }
        \(functions)
        case "${1:-all}" in
          all)
            \(all)
            echo "All checks passed."; exit 0 ;;
        \(cases)
          *) echo "No check called \\"$1\\". Checks: \(names)"; exit 2 ;;
        esac

        """
    }

    /// What `run` may do: everything a build or test needs, nothing that leaves this Mac or touches what isn't the task's.
    /// The host's checks run in it too (`CheckSandbox`).
    /// - writes: the worktree (not its `.git` link), temporary folders and developer caches (npm, pip, SwiftPM, Cargo,
    ///   Go, DerivedData, pub and Dart's), never Platform's own folders. And of a Flutter SDK (wherever it is installed),
    ///   only the files its launcher writes on every run: the engine stamp, its realm and the tool's lock, which hold no
    ///   code and which the next run writes again (`flutterFiles`);
    /// - reads: everything but credentials (`AgentSandbox.credentials` and keychains) and what is in Platform's own
    ///   folders, except the task's worktree, which lives there. Platform's folders hide their contents, not that they
    ///   exist: tools that resolve a path (Node's `realpath`) look at every folder above the worktree;
    /// - network: this Mac only (a dev server and the tests that call it), and local sockets; not even DNS lookups. Never
    ///   Platform's own command-line socket (`ControlServer`), with or without the internet
    ///   (`localhost` still resolves from /etc/hosts), so nothing leaves through a name either. With `internet` (setup,
    ///   and checks the user allowed it), everywhere;
    /// - never the sockets that would act with the user's keys or outside any sandbox: SSH and GPG agents, Docker; and
    ///   it can't have macOS open an app or a file (Launch Services) or send Apple Events, which would run outside it.
    ///   (macOS already refuses to start launchd jobs from inside a sandbox like this one.)
    /// A rule for one kind of read wins over `file-read*` whatever their order, so credentials are refused both ways,
    /// after the folders a command may read.
    /// `writable` and `readable` add folders of Platform's own (the pictures and the web helper, for `browse`);
    /// `platformData` adds Platform's data folder when it isn't in its usual place.
    static func sandboxProfile(worktree: String, home: String, writable extraWritable: [String] = [], readable extraReadable: [String] = [],
                               platformData extraPlatformData: [String] = [], internet: Bool = false) -> String {
        func literal(_ path: String) -> String {
            "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        func real(_ path: String) -> String { ProfileAdapter.realPath(path) }
        func subpaths(_ paths: [String]) -> String { paths.map { "(subpath \(literal(real($0))))" }.joined(separator: " ") }
        let caches = ["Library/Caches", ".cache", ".npm", "Library/pnpm", ".bun/install/cache", ".yarn/berry/cache", "Library/Developer/Xcode/DerivedData",
                      ".swiftpm", ".cargo/registry", ".cargo/git", "go/pkg/mod", ".pub-cache", ".dart-tool", ".dartServer"].map { home + "/" + $0 }
        let platform = AgentSandbox.platformData.map { home + "/" + $0 } + extraPlatformData
        let credentials = (AgentSandbox.credentials + ["Library/Keychains"]).map { home + "/" + $0 }
        // Agents that sign with the user's keys, and daemons that run whatever they're asked outside any sandbox.
        let agents = [".ssh", ".gnupg", ".docker", ".orbstack", ".colima", "Library/Group Containers/2BUA8C4S2C.com.1password",
                      "Library/Containers/com.maxgoedjen.Secretive.SecretAgent"].map { home + "/" + $0 }
        let network = internet ? "" : """
            (deny network-outbound)
            (allow network-outbound (remote ip "localhost:*") (remote unix-socket))
            (deny network-outbound (literal "/private/var/run/mDNSResponder"))

            """
        return """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* \(subpaths([worktree, "/private/tmp", "/private/var/folders"] + caches)) (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (literal "/dev/ptmx") (literal "/dev/dtracehelper") (regex #"^/dev/ttys[0-9]+$") (regex #"^/dev/fd/"))
        (allow file-write* (regex #"\(flutterFiles)"))
        (deny file-write* \(subpaths(platform)))
        (allow file-write* \(subpaths([worktree] + extraWritable)))
        (deny file-write* (literal \(literal(real(worktree) + "/.git"))))
        (deny file-read-data file-read-xattr \(subpaths(platform)))
        (allow file-read-data file-read-xattr \(subpaths([worktree] + extraReadable)))
        (deny file-read* \(subpaths(credentials)))
        (deny file-read-data file-read-xattr \(subpaths(credentials)))
        \(network)(deny network-outbound \(subpaths(agents)) \(subpaths(platform.map { $0 + "/" + ControlSocket.folderName })) (literal "/private/var/run/docker.sock") (regex #"^/private/tmp/com\\.apple\\.launchd\\.[^/]+/Listeners$"))
        (deny lsopen appleevent-send)

        """
    }

    /// The files a Flutter SDK's launcher (`bin/internal/update_engine_version.sh`) and tool write in its `bin/cache` on
    /// every run, even `flutter test`: the engine stamp (through a temporary file), its realm and the tool's lock. Only
    /// these names, in a folder that already exists: no code, no downloads, and the next run writes them again.
    static let flutterFiles = #"^/.+/bin/cache/(engine\.stamp|engine\.stamp\.tmp\.[0-9]+|engine\.realm|lockfile)$"#

    /// Bash functions `run` defines before the worker's command (and exports to the scripts it starts), and the host's
    /// checks before theirs (`CheckSandbox`): SwiftPM, Xcode and the Swift compiler sandbox package manifests, plugins,
    /// build scripts and macros (`#Preview`), and a sandbox can't start inside another, so they would fail inside this
    /// one. These turn their own sandboxes off, and code signing (which needs the keychain the sandbox hides); the
    /// sandbox around them still confines everything they do. `platform_swift <program> ...` and
    /// `platform_xcodebuild <program> ...` do the same for a program given by its path.
    static let toolPrelude = #"""
        platform_swift() {
          local program="$1"; shift
          case "${1:-}" in
            build|test|run) local sub="$1"; shift; "$program" "$sub" --disable-sandbox "$@" ;;
            package) shift; "$program" package --disable-sandbox "$@" ;;
            *) "$program" "$@" ;;
          esac
        }
        platform_xcodebuild() {
          local program="$1"; shift
          local extra=() a
          for a in "$@"; do
            case "$a" in build|test|build-for-testing|test-without-building|analyze|archive|install|clean)
              extra=(-skipMacroValidation -skipPackagePluginValidation ENABLE_USER_SCRIPT_SANDBOXING=NO CODE_SIGNING_ALLOWED=NO
                     'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox') ;;
            esac
          done
          # (macOS's bash 3.2 calls an empty array unbound under set -u, hence the + form.)
          "$program" -IDEPackageSupportDisableManifestSandbox=YES -IDEPackageSupportDisablePluginExecutionSandbox=YES "$@" ${extra[@]+"${extra[@]}"}
        }
        swift() { platform_swift "$(type -P swift || echo swift)" "$@"; }
        xcodebuild() { platform_xcodebuild "$(type -P xcodebuild || echo xcodebuild)" "$@"; }
        export -f platform_swift platform_xcodebuild swift xcodebuild
        """#

    static func runScript(worktree: String, profile: String, path: String) -> String {
        """
        #!/bin/bash
        # Written by Platform for one task attempt. Runs one command the worker chose, in its worktree, inside the
        # sandbox in run.sb (writes only the worktree, temporary folders and caches; reaches only this Mac), with
        # verification's environment and a 10-minute limit. Everything it starts is stopped when it ends.
        cd \(quote(worktree)) || { echo "The task's worktree is gone."; exit 1; }
        if [ $# -eq 0 ] || [ -z "$*" ]; then echo "Usage: run '<command>' (one shell command, quoted)"; exit 2; fi
        command="$*"
        prelude=\(quote(toolPrelude))
        log="$(mktemp "${TMPDIR:-/tmp}/platform-run.XXXXXX")" || exit 1
        me=$$
        # Its own process group, so whatever it starts can be stopped with it; a watchdog in that group stops it too if
        # this script is killed outright.
        set -m
        (
          ( while kill -0 "$me" 2>/dev/null; do sleep 1; done; kill -KILL 0 2>/dev/null ) &
          exec \(environmentPrefix(path: path)) \(limited) 600 /usr/bin/sandbox-exec -f \(quote(profile)) /bin/bash -c "$prelude
        $command"
        ) </dev/null >"$log" 2>&1 &
        job=$!
        set +m
        trap 'kill -KILL -- -$job 2>/dev/null; rm -f "$log"; exit 143' TERM INT HUP
        wait "$job"
        code=$?
        kill -TERM -- -"$job" 2>/dev/null; sleep 0.2; kill -KILL -- -"$job" 2>/dev/null
        lines=$(wc -l <"$log" | tr -d ' ')
        if [ "$lines" -gt 200 ]; then echo "… $((lines - 200)) earlier lines not shown"; fi
        tail -n 200 "$log"; rm -f "$log"
        if [ $code -eq 142 ]; then echo "── timed out after 10 minutes"; else echo "── exit $code"; fi
        exit $code

        """
    }

    /// `browse`: Platform's web helper with `--drive` and the worker's steps, in the sandbox, with the child environment
    /// and a time limit; the dev server and the browser stop with it.
    static func browseScript(worktree: String, command: CommandSpec, screens: String, profile: String, path: String) -> String {
        let arguments = command.arguments.map { $0.replacingOccurrences(of: "{out}", with: screens) }
        return """
        #!/bin/bash
        # Written by Platform for one task attempt. Starts the app with Platform's web helper and uses it in a headless
        # browser, one step at a time, inside the sandbox in browse.sb (the app and the browser reach only this Mac).
        cd \(quote(worktree)) || { echo "The task's worktree is gone."; exit 1; }
        if [ $# -eq 0 ]; then
          echo 'Usage: browse <step> ...  e.g. browse open /login type Email a@b.co click "Sign in" wait Welcome shot signed-in'
          echo "Steps: open, click, type, press, select, hover, scroll, wait, back, phone, desktop, text, shot."
          exit 2
        fi
        mkdir -p \(quote(screens))
        log="$(mktemp "${TMPDIR:-/tmp}/platform-browse.XXXXXX")" || exit 1
        me=$$
        # Its own process group, like run: the dev server and the browser stop with it.
        set -m
        (
          ( while kill -0 "$me" 2>/dev/null; do sleep 1; done; kill -KILL 0 2>/dev/null ) &
          exec \(environmentPrefix(path: path)) PLATFORM_OUTER_SANDBOX=1 \(limited) 360 /usr/bin/sandbox-exec -f \(quote(profile)) \\
            \(([command.executable] + arguments).map(quote).joined(separator: " ")) --drive "$@"
        ) </dev/null >"$log" 2>&1 &
        job=$!
        set +m
        trap 'kill -KILL -- -$job 2>/dev/null; rm -f "$log"; exit 143' TERM INT HUP
        wait "$job"
        code=$?
        kill -TERM -- -"$job" 2>/dev/null; sleep 0.2; kill -KILL -- -"$job" 2>/dev/null
        lines=$(wc -l <"$log" | tr -d ' ')
        if [ "$lines" -gt 150 ]; then echo "… $((lines - 150)) earlier lines not shown"; fi
        tail -n 150 "$log"; rm -f "$log"
        if [ $code -eq 142 ]; then echo "── timed out after 6 minutes"; else echo "── exit $code"; fi
        exit $code

        """
    }

    /// `profile`: the sandbox profile the screenshot command runs in, or "" when it runs outside the sandbox.
    static func lookScript(worktree: String, command: CommandSpec, screens: String, profile: String, path: String) -> String {
        let arguments = command.arguments.map { $0.replacingOccurrences(of: "{out}", with: screens) }
        return """
        #!/bin/bash
        # Written by Platform for one task attempt. Takes screenshots of the app with the repository's screenshot command,
        # in the sandbox the host takes them in.
        cd \(quote(worktree)) || { echo "The task's worktree is gone."; exit 1; }
        \(confinedPrelude(path: path))
        out=\(quote(screens))
        mkdir -p "$out" && find "$out" -type f -delete
        log="$(mktemp "${TMPDIR:-/tmp}/platform-look.XXXXXX")" || exit 1
        confined \(max(1, command.timeoutSeconds)) \(quote(profile)) \(([command.executable] + arguments).map(quote).joined(separator: " ")) >"$log" 2>&1
        code=$?
        tail -n 40 "$log"; rm -f "$log"
        pictures=$(find "$out" -type f \\( -iname '*.png' -o -iname '*.jpg' -o -iname '*.jpeg' \\) | sort | head -n 12)
        if [ -z "$pictures" ]; then echo "No screenshots were written to $out (exit $code)."; exit 1; fi
        echo "Screenshots (open each with the Read tool):"
        echo "$pictures"

        """
    }
}

extension Engine {
    /// Runs the repository's screenshot command into `folder` with the child environment, in the checks' sandbox
    /// (which also lets it write `folder`). The pictures it wrote (at most 8), or nil with what went wrong.
    func takeScreenshots(_ command: CommandSpec, worktree: String, into folder: URL, logURL: URL) async -> (pictures: [String], problem: String?) {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var spec = command
        spec.arguments = command.arguments.map { $0.replacingOccurrences(of: "{out}", with: folder.path) }
        let result = await CommandRunner.run(spec, cwd: worktree, environment: childEnvironment(), logURL: logURL,
                                             sandbox: checkSandbox.use(command.effectiveSandbox(setup: false), writing: [folder.path]))
        let pictures = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { ["png", "jpg", "jpeg"].contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted().prefix(8).map { folder.appendingPathComponent($0).path }
        if pictures.isEmpty {
            return ([], result.passed ? "the screenshot command wrote no pictures to {out}" : "the screenshot command failed (\(result.error ?? "exit \(result.exitCode.map(String.init) ?? "none")"))")
        }
        return (pictures, nil)
    }

    /// Whether a task's change is something to look at: interface work, or files that draw it.
    static func touchesInterface(_ definition: TaskDefinition, changed: [String]) -> Bool {
        if definition.kind == .ui { return true }
        let extensions: Set<String> = ["css", "scss", "sass", "less", "html", "htm", "tsx", "jsx", "vue", "svelte", "astro", "xib", "storyboard"]
        return changed.contains { path in
            let lower = path.lowercased()
            return extensions.contains((lower as NSString).pathExtension)
                || lower.contains("/views/") || lower.contains("/components/") || lower.contains("/ui/")
                || lower.hasSuffix("view.swift") || lower.contains("/screens/") || lower.contains("/pages/")
        }
    }
}

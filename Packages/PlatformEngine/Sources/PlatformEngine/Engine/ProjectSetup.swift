import Foundation
import PlatformKit

/// Suggests setup and verification commands from what the repository contains. The user
/// reviews them in Settings; the planner can never supply commands (SPEC §4 rule 7).
public enum CommandDetector {
    public struct Detected: Sendable, Equatable {
        public var setup: [CommandSpec] = []
        public var verification: [CommandSpec] = []
        /// Tools the repository needs that were not found in the shell.
        public var missingTools: [String] = []
    }

    public static let candidateTools = ["npm", "pnpm", "yarn", "bun", "swift", "cargo", "go", "make", "python3", "uv"]

    /// `xcodeHelper` is Platform's Xcode helper (`XcodeHelper.install`), which builds and tests a repository's Xcode
    /// apps; without it an Xcode project only counts as a missing tool.
    public static func detect(repositoryRoot: String, executables: [String: String], xcodeHelper: URL? = nil) -> Detected {
        var detected = Detected()
        let root = URL(fileURLWithPath: repositoryRoot)
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
        func tool(_ name: String) -> String? {
            if let path = executables[name] { return path }
            if !detected.missingTools.contains(name) { detected.missingTools.append(name) }
            return nil
        }

        if exists("package.json") {
            let node = nodeCommands(root: root, folder: nil, tool: tool)
            detected.setup += node.setup
            detected.verification += node.verification
        }
        if exists("Package.swift"), let swift = tool("swift") {
            detected.verification.append(CommandSpec(id: "swift-build", executable: swift, arguments: ["build"], timeoutSeconds: 900))
            detected.verification.append(CommandSpec(id: "swift-test", executable: swift, arguments: ["test"], timeoutSeconds: 900))
        } else {
            // Swift packages one or two folders down (an app repository with `Packages/Core/Package.swift`).
            let nested = nestedSwiftPackages(root: root)
            if !nested.isEmpty, let swift = tool("swift") {
                for path in nested {
                    let id = "test-" + (path.split(separator: "/").last.map(String.init) ?? path).lowercased()
                    detected.verification.append(CommandSpec(id: id, executable: swift, arguments: ["test", "--package-path", path], timeoutSeconds: 900))
                }
            }
        }
        if exists("Cargo.toml"), let cargo = tool("cargo") {
            detected.verification.append(CommandSpec(id: "cargo-build", executable: cargo, arguments: ["build", "--locked"], timeoutSeconds: 900))
            detected.verification.append(CommandSpec(id: "cargo-test", executable: cargo, arguments: ["test", "--locked"], timeoutSeconds: 900))
        }
        if exists("go.mod"), let go = tool("go") {
            detected.verification.append(CommandSpec(id: "go-build", executable: go, arguments: ["build", "./..."], timeoutSeconds: 600))
            detected.verification.append(CommandSpec(id: "go-test", executable: go, arguments: ["test", "./..."], timeoutSeconds: 900))
        }
        if exists("pyproject.toml") || exists("setup.py") || exists("setup.cfg") || exists("requirements.txt") {
            let python = detectPython(root: root, exists: exists, tool: tool)
            detected.setup += python.setup
            detected.verification += python.verification
        }
        // Xcode apps (macOS and iOS): each one built, or tested when its scheme runs tests, by Platform's helper.
        if let project = XcodeProject.find(root: root) {
            if let helper = xcodeHelper {
                let xcode = XcodeHelper.commands(helper: helper, project: project)
                detected.setup += xcode.setup
                detected.verification += xcode.verification
            } else if !detected.missingTools.contains("xcodebuild") {
                detected.missingTools.append("xcodebuild")
            }
        }
        // A Makefile's own test and lint targets, when nothing else was recognised.
        if detected.verification.isEmpty, exists("Makefile"), let make = tool("make"),
           let makefile = try? String(contentsOf: root.appendingPathComponent("Makefile"), encoding: .utf8) {
            for target in ["build", "test", "lint", "check"] where makefile.range(of: "(?m)^\(target):", options: .regularExpression) != nil {
                detected.verification.append(CommandSpec(id: "make-\(target)", executable: make, arguments: [target], timeoutSeconds: 900))
            }
        }
        // A web front end in a subfolder (`simulator-ui/` beside a Python service, say) that nothing at the top
        // installs: its own install and checks, run from the top with the package manager's folder option.
        if let folder = frontEndNeedingItsOwnCommands(root: root) {
            let node = nodeCommands(root: root, folder: folder, tool: tool)
            detected.setup += node.setup
            detected.verification += node.verification
        }
        return detected
    }

    /// A JavaScript project's install (setup) and its build, typecheck, test and lint scripts (verification), for the
    /// top of the repository or for `folder` inside it. A folder's commands still run from the top of the worktree,
    /// through the package manager's own folder option, and their IDs start with the folder's name.
    static func nodeCommands(root: URL, folder: String?, tool: (String) -> String?) -> (setup: [CommandSpec], verification: [CommandSpec]) {
        let directory = folder.map { root.appendingPathComponent($0) } ?? root
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) }
        let manager = exists("pnpm-lock.yaml") ? "pnpm" : exists("yarn.lock") ? "yarn" : exists("bun.lockb") || exists("bun.lock") ? "bun" : "npm"
        guard let executable = tool(manager) else { return ([], []) }
        func inFolder(_ arguments: [String]) -> [String] {
            guard let folder else { return arguments }
            return switch manager {
            case "npm": ["--prefix", folder] + arguments
            case "pnpm": ["--dir", folder] + arguments
            case "yarn": ["--cwd", folder] + arguments
            default: [arguments[0], "--cwd", folder] + arguments.dropFirst()
            }
        }
        let prefix = folder.map { ($0.split(separator: "/").last.map(String.init) ?? $0).lowercased() + "-" } ?? ""
        let package = Screenshots.packageJSON(directory) ?? [:]
        var setup: [CommandSpec] = []
        var verification: [CommandSpec] = []
        // A folder with nothing to install needs no install.
        if folder == nil || Screenshots.hasDependencies(package) {
            let install: [String] = switch manager {
            case "npm": exists("package-lock.json") ? ["ci"] : ["install"]
            case "pnpm": ["install", "--frozen-lockfile"]
            case "yarn": ["install", "--frozen-lockfile"]
            default: ["install"]
            }
            setup.append(CommandSpec(id: prefix + "install", executable: executable, arguments: inFolder(install), timeoutSeconds: 600))
        }
        let scripts = package["scripts"] as? [String: Any] ?? [:]
        // First script that exists in each group; a missing script would be a guaranteed fail.
        for (id, names) in [("build", ["build"]), ("typecheck", ["typecheck", "type-check", "tsc"]),
                            ("test", ["test:ci", "test"]), ("lint", ["lint"])] {
            if let name = names.first(where: { scripts[$0] != nil }) {
                verification.append(CommandSpec(id: prefix + id, executable: executable, arguments: inFolder(["run", name]),
                                                timeoutSeconds: id == "test" ? 600 : 300))
            }
        }
        return (setup, verification)
    }

    /// The subfolder holding the repository's web front end when nothing at the top installs or checks it: no
    /// package.json there, or one that is neither a front end itself nor a workspace containing it.
    static func frontEndNeedingItsOwnCommands(root: URL) -> String? {
        if let top = Screenshots.packageJSON(root) {
            let workspace = top["workspaces"] != nil
                || FileManager.default.fileExists(atPath: root.appendingPathComponent("pnpm-workspace.yaml").path)
            guard !workspace, !Screenshots.isServedFrontEnd(top) else { return nil }
        }
        return Screenshots.nestedFrontEnd(root: root)
    }

    /// The setup command that installs a subfolder front end's dependencies, unless setup already does (or nothing
    /// needs installing).
    static func frontEndInstall(root: URL, folder: String, executables: [String: String], setup: [CommandSpec]) -> [CommandSpec] {
        guard frontEndNeedingItsOwnCommands(root: root) == folder,
              !setup.contains(where: { $0.arguments.contains(folder) }) else { return [] }
        return nodeCommands(root: root, folder: folder, tool: { executables[$0] }).setup
    }

    /// Python: a virtual environment inside the worktree (when `.venv` is ignored) with the project installed, then
    /// its linter and tests, the way a typical CI runs them. Without one, a syntax check of every file.
    static func detectPython(root: URL, exists: (String) -> Bool, tool: (String) -> String?) -> (setup: [CommandSpec], verification: [CommandSpec]) {
        var detected = (setup: [CommandSpec](), verification: [CommandSpec]())
        let pyproject = (try? String(contentsOf: root.appendingPathComponent("pyproject.toml"), encoding: .utf8)) ?? ""
        let ignore = (try? String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8)) ?? ""
        let venvIgnored = ignore.split(separator: "\n").contains { ["/.venv", ".venv", ".venv/", "/.venv/", ".venv*"].contains($0.trimmingCharacters(in: .whitespaces)) }
        let hasTests = exists("tests") || exists("test") || pyproject.contains("[tool.pytest")
        let usesRuff = pyproject.contains("[tool.ruff") || exists("ruff.toml") || exists(".ruff.toml")
        let devExtra = pyproject.range(of: "(?m)^dev\\s*=", options: .regularExpression) != nil
        let venvPython = [".venv/bin/python"]

        if venvIgnored, let uv = tool("uv"), !pyproject.isEmpty {
            detected.setup.append(CommandSpec(id: "uv-sync", executable: uv, arguments: devExtra ? ["sync", "--extra", "dev"] : ["sync"], timeoutSeconds: 900))
        } else if venvIgnored, let python = tool("python3") {
            detected.setup.append(CommandSpec(id: "venv", executable: python, arguments: ["-m", "venv", ".venv"], timeoutSeconds: 300))
            var install = ["-m", "pip", "install", "--quiet", "--disable-pip-version-check"]
            if !pyproject.isEmpty || exists("setup.py") || exists("setup.cfg") {
                install += ["-e", devExtra ? ".[dev]" : "."]
            } else {
                install += ["-r", "requirements.txt"]
            }
            if exists("requirements-dev.txt") { install += ["-r", "requirements-dev.txt"] }
            detected.setup.append(CommandSpec(id: "install", executable: "/usr/bin/env", arguments: venvPython + install, timeoutSeconds: 900))
        } else if let python = tool("python3") {
            // No environment to install into: check that every file at least parses (writes nothing).
            let script = "import ast, pathlib, sys\nfailed = 0\nfor p in pathlib.Path('.').rglob('*.py'):\n    if {'.venv', 'venv', 'node_modules', '.git'} & set(p.parts): continue\n    try: ast.parse(p.read_bytes(), str(p))\n    except SyntaxError as e: print(f'{p}:{e.lineno}: {e.msg}'); failed = 1\nsys.exit(failed)"
            detected.verification.append(CommandSpec(id: "python-syntax", executable: python, arguments: ["-c", script], timeoutSeconds: 120))
            return detected
        } else {
            return detected
        }
        if usesRuff {
            detected.verification.append(CommandSpec(id: "ruff", executable: "/usr/bin/env", arguments: venvPython + ["-m", "ruff", "check", "."], timeoutSeconds: 300))
        }
        if hasTests {
            detected.verification.append(CommandSpec(id: "pytest", executable: "/usr/bin/env", arguments: venvPython + ["-m", "pytest", "-q"], timeoutSeconds: 900))
        }
        if !usesRuff, !hasTests {
            detected.verification.append(CommandSpec(id: "python-compile", executable: "/usr/bin/env", arguments: venvPython + ["-m", "compileall", "-q", "."], timeoutSeconds: 300))
        }
        return detected
    }

    /// Relative paths of folders (one or two levels down, outside build output) that hold a Package.swift
    /// with a Tests folder, sorted.
    static func nestedSwiftPackages(root: URL) -> [String] {
        let fm = FileManager.default
        let skip: Set<String> = [".build", ".git", "node_modules", "DerivedData", "Pods", ".swiftpm"]
        func children(_ url: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
                .filter { !skip.contains($0.lastPathComponent) && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        }
        func isTestedPackage(_ folder: URL) -> Bool {
            fm.fileExists(atPath: folder.appendingPathComponent("Package.swift").path)
                && fm.fileExists(atPath: folder.appendingPathComponent("Tests").path)
        }
        var found: [String] = []
        for first in children(root) {
            if isTestedPackage(first) { found.append(first.lastPathComponent) }
            for second in children(first) where isTestedPackage(second) {
                found.append(first.lastPathComponent + "/" + second.lastPathComponent)
            }
        }
        return found.sorted()
    }
}

/// Finds every agent CLI and reports whether Platform can actually use it right now.
enum AgentHealthChecker {
    static func check(settings: AgentSettings = AgentSettings(), customAgents: [ProjectConfig.CustomAgent], executables: [String: String],
                      childPATH: String) async -> [AgentHealth] {
        func cli(_ agent: ProjectConfig.CustomAgent) -> AgentCLI { AgentCLI(id: agent.id, displayName: agent.displayName, command: agent.command) }
        let clis = AgentCLIRegistry.merged(settings: settings.agents.map(cli), project: customAgents.map(cli))
        let environment = ShellEnvironment.childEnvironment(path: childPATH)
        // Agents the user added run from their profiles, always in `AgentSandbox`: they chat, plan, review and take tasks.
        let profiles = AgentAdapters.profiles(customAgents + settings.agents)

        return await withTaskGroup(of: (Int, AgentHealth).self) { group in
            for (index, cli) in clis.enumerated() {
                group.addTask {
                    let provider = AgentProvider(cli.id)
                    let full = AgentAdapters.adapter(for: provider)
                    let adapter = AgentAdapters.chatAdapter(for: provider, profiles: profiles)
                    let writes = AgentAdapters.workerAdapter(for: provider, profiles: profiles) != nil
                    let leads = AgentAdapters.leadAdapter(for: provider, profiles: profiles) != nil
                    let path = cli.command.hasPrefix("/")
                        ? (ShellEnvironment.isExecutableFile(cli.command) ? cli.command : nil)
                        : executables[cli.command]
                    guard let path else {
                        return (index, AgentHealth(provider: provider, displayName: cli.displayName, hasAdapter: full != nil,
                                                   canChat: adapter != nil, canWrite: writes, leads: leads, available: false,
                                                   problem: cli.command.hasPrefix("/") ? "No program at \(cli.command)." : "Not found in your shell's PATH.",
                                                   command: cli.command, isBuiltIn: cli.isBuiltIn))
                    }
                    var health = AgentHealth(provider: provider, displayName: cli.displayName, executablePath: path,
                                             hasAdapter: full != nil, canChat: adapter != nil, canWrite: writes, leads: leads, available: false,
                                             command: cli.command, isBuiltIn: cli.isBuiltIn)
                    let home = environment["HOME"] ?? "/"
                    if let adapter {
                        (health.models, health.defaultModel) = adapter.modelCatalog(home: home)
                        (health.efforts, health.defaultEffort) = adapter.effortCatalog(home: home)
                    }
                    func probe(_ arguments: [String]) async -> (text: String, exitCode: Int32?)? {
                        guard let output = try? await Subprocess.run(SpawnRequest(
                            executable: path, arguments: arguments, cwd: home, environment: environment, timeout: .seconds(20)
                        )) else { return nil }
                        return ((output.stdout + output.stderr).joined(separator: "\n"), output.status.exitCode)
                    }

                    // No answer at all (it timed out or couldn't start, as while the CLI updates itself) says nothing
                    // about its version: say what happened, and the engine checks again before it's needed.
                    guard let version = await probe(["--version"]) else {
                        health.problem = "Didn't answer `--version` (it may have been updating). Platform checks it again before it's needed."
                        return (index, health)
                    }
                    if version.exitCode == 0, let firstLine = version.text.split(separator: "\n").first {
                        health.version = String(firstLine.prefix(80))
                    } else {
                        health.problem = "`--version` failed: \(version.text.prefix(200))"
                        return (index, health)
                    }
                    guard let adapter else {
                        health.problem = "Installed, but Platform has no adapter for it yet, so it can't answer in chats or run tasks."
                        return (index, health)
                    }
                    if let minimum = adapter.minimumVersion {
                        guard let parsed = health.version.flatMap(VersionParser.parse), VersionParser.isAtLeast(parsed, minimum) else {
                            health.problem = "Version \(minimum.map(String.init).joined(separator: ".")) or newer is required."
                            return (index, health)
                        }
                    }
                    if let arguments = adapter.loginCheckArguments, let login = await probe(arguments),
                       !adapter.isLoggedIn(output: login.text, exitCode: login.exitCode) {
                        health.problem = "Not logged in. \(adapter.loginHint)"
                        return (index, health)
                    }
                    health.available = true
                    return (index, health)
                }
            }
            var results: [(Int, AgentHealth)] = []
            for await result in group { results.append(result) }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }
}

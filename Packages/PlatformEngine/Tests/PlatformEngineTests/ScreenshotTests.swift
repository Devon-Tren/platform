import Foundation
import Testing
import PlatformKit
@testable import PlatformEngine

/// Platform finding a way to take screenshots by itself: a repository's own hook, its web front end (Platform's
/// helper with a browser already on this Mac), or a plain static site; and an agent-added hook being picked up.
@Suite(.serialized, .timeLimit(.minutes(3)))
struct ScreenshotTests {
    private func folder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ text: String, _ path: String, in root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    @Test func eachKindOfRepositoryGetsTheRightCommand() throws {
        let helper = URL(fileURLWithPath: "/support/tools/web-screens.sh")
        let npm = ["npm": "/opt/npm"]
        func detect(_ files: [String: String], helper: URL? = helper) throws -> CommandSpec? {
            let root = try folder("screens-detect")
            defer { try? FileManager.default.removeItem(at: root) }
            for (path, text) in files { try write(text, path, in: root) }
            return Screenshots.detect(root: root, executables: npm, helper: helper)
        }

        // The repository's own hook wins, whatever else is there.
        let hook = try detect(["scripts/screenshots.sh": "#!/bin/bash\n", "package.json": #"{"scripts":{"dev":"vite"},"devDependencies":{"vite":"5"}}"#])
        #expect(hook?.executable == "/bin/bash" && hook?.arguments == ["scripts/screenshots.sh", "{out}"])
        #expect(try detect([".platform/screenshots": "#!/bin/bash\n"])?.arguments == [".platform/screenshots", "{out}"])
        // Then a screenshots script in package.json.
        let script = try detect(["package.json": #"{"scripts":{"screenshots":"playwright test shots","dev":"next dev"}}"#])
        #expect(script?.executable == "/opt/npm" && script?.arguments == ["run", "screenshots", "--", "{out}"])
        // A front end with a dev server: Platform's helper.
        let web = try detect(["package.json": #"{"scripts":{"dev":"next dev"},"dependencies":{"next":"15","react":"19"}}"#])
        #expect(web?.arguments == [helper.path, "{out}"])
        // A server with no front end, or a front end with nothing to serve it: nothing to look at.
        #expect(try detect(["package.json": #"{"scripts":{"start":"node api.js"},"dependencies":{"express":"4"}}"#]) == nil)
        #expect(try detect(["package.json": #"{"scripts":{"build":"tsc"},"dependencies":{"react":"19"}}"#]) == nil)
        // A static site.
        #expect(try detect(["docs/index.html": "<h1>hi</h1>"])?.arguments == [helper.path, "{out}"])
        // No browser on this Mac: no web command (a hook still works).
        #expect(try detect(["index.html": "<h1>hi</h1>"], helper: nil) == nil)
        #expect(try detect(["scripts/screenshots": "#!/bin/bash\n"], helper: nil) != nil)
        // Nothing at all.
        #expect(try detect(["main.go": "package main\n"]) == nil)
    }

    @Test func frontEndsOneOrTwoFoldersDownAreFound() throws {
        let helper = URL(fileURLWithPath: "/support/tools/web-screens.sh")
        func find(_ files: [String: String]) throws -> Screenshots.Found? {
            let root = try folder("screens-nested")
            defer { try? FileManager.default.removeItem(at: root) }
            for (path, text) in files { try write(text, path, in: root) }
            return Screenshots.find(root: root, executables: ["npm": "/opt/npm"], helper: helper)
        }
        let vite = #"{"scripts":{"dev":"vite"},"devDependencies":{"vite":"5","react":"19"}}"#

        // A Python service with its front end beside it, once the front end has code.
        let beside = try #require(try find(["pyproject.toml": "[project]\n", "simulator-ui/package.json": vite]))
        #expect(beside.kind == .web && beside.folder == "simulator-ui" && beside.source == "simulator-ui/package.json")
        #expect(beside.command.arguments == [helper.path, "{out}", "--in", "simulator-ui"])
        #expect(try find(["pyproject.toml": "[project]\n", "simulator-ui/README.md": "Coming soon"]) == nil)

        // A monorepo: the app under apps/ with the likeliest name, and an app before a library's Storybook.
        let workspace = #"{"private":true,"workspaces":["apps/*","packages/*"],"scripts":{"dev":"turbo dev"},"devDependencies":{"turbo":"2"}}"#
        #expect(try find(["package.json": workspace, "apps/admin/package.json": vite, "apps/web/package.json": vite,
                          "packages/ui/package.json": vite])?.folder == "apps/web")
        #expect(try find(["apps/admin/package.json": vite, "packages/ui/package.json": vite])?.folder == "apps/admin")
        // A front end at the top wins over one below.
        let top = try find(["package.json": vite, "docs/package.json": vite])
        #expect(top?.kind == .web && top?.folder == nil)

        // Dependencies, examples, build output and reports aren't the app.
        #expect(try find(["node_modules/vite/package.json": vite, "examples/demo/package.json": vite, "coverage/index.html": "<h1>",
                          "htmlcov/index.html": "<h1>", "build/index.html": "<h1>"]) == nil)
        // A plain page in a front-end folder, but not in any folder (`guide` isn't `ui`), and not a built one.
        let page = try find(["main.go": "package main\n", "frontend/index.html": "<h1>hi</h1>"])
        #expect(page?.kind == .site && page?.command.arguments == [helper.path, "{out}", "--in", "frontend"])
        #expect(try find(["guide/index.html": "<h1>hi</h1>"]) == nil)
        #expect(try find(["web/index.html": "<div id=root>", "web/package.json": #"{"scripts":{"build":"vite build"},"devDependencies":{"vite":"5"}}"#]) == nil)
    }

    @Test func aFrontEndInASubfolderGetsItsOwnInstallAndChecks() throws {
        let tools = ["npm": "/opt/npm", "pnpm": "/opt/pnpm", "python3": "/usr/bin/python3"]
        func detect(_ files: [String: String]) throws -> CommandDetector.Detected {
            let root = try folder("screens-commands")
            defer { try? FileManager.default.removeItem(at: root) }
            for (path, text) in files { try write(text, path, in: root) }
            return CommandDetector.detect(repositoryRoot: root.path, executables: tools)
        }
        let ui = #"{"scripts":{"dev":"vite","build":"vite build","lint":"eslint ."},"devDependencies":{"vite":"5"}}"#

        // Beside a Python service: run from the top of the worktree, inside the folder.
        let python = try detect(["pyproject.toml": "[project]\nname = 'x'\n", ".gitignore": ".venv\n",
                                 "simulator-ui/package.json": ui, "simulator-ui/package-lock.json": "{}"])
        #expect(python.setup.map(\.id) == ["venv", "install", "simulator-ui-install"])
        #expect(python.setup.last?.arguments == ["--prefix", "simulator-ui", "ci"])
        #expect(python.verification.filter { $0.id.hasPrefix("simulator-ui-") }.map(\.arguments)
                == [["--prefix", "simulator-ui", "run", "build"], ["--prefix", "simulator-ui", "run", "lint"]])
        // pnpm's own folder option.
        let pnpm = try detect(["web/package.json": ui, "web/pnpm-lock.yaml": ""])
        #expect(pnpm.setup.map(\.arguments) == [["--dir", "web", "install", "--frozen-lockfile"]])
        // A workspace at the top installs and checks it already.
        let workspace = try detect(["package.json": #"{"workspaces":["apps/*"],"scripts":{"build":"turbo build"}}"#, "apps/web/package.json": ui])
        #expect(workspace.setup.map(\.id) == ["install"] && workspace.verification.map(\.id) == ["build"])
    }

    /// The dev server's port is picked at random from 4300–5899, where Chrome refuses 5060 and 5061 (ERR_UNSAFE_PORT):
    /// one of those made `browse` and the pictures fail now and then (seen as a flaky `browse` test).
    @Test func theDevServerNeverGetsAPortChromeRefuses() throws {
        let script = Screenshots.webHelperScript
        let pick = try #require(script.range(of: "candidate=$((4300 + RANDOM % 1600))"))
        let skip = try #require(script.range(of: #"case "$candidate" in 5060|5061) continue ;; esac"#))
        #expect(pick.upperBound < skip.lowerBound)
    }

    @Test(.enabled(if: Screenshots.browser() != nil, "needs Chrome, Chromium, Edge, Brave or Playwright's browser"))
    func theWebHelperServesThePagesShootsThemAndLeavesNothingRunning() async throws {
        let support = try folder("screens-support")
        defer { try? FileManager.default.removeItem(at: support) }
        let helper = try #require(Screenshots.installWebHelper(supportDirectory: support))
        #expect(helper.path.hasPrefix(support.path + "/tools/"))
        // Installing again leaves it alone; an older copy is replaced.
        try "old".write(to: helper, atomically: true, encoding: .utf8)
        _ = Screenshots.installWebHelper(supportDirectory: support)
        #expect(try String(contentsOf: helper, encoding: .utf8) == Screenshots.webHelperScript)

        func shoot(_ root: URL, in app: String? = nil, paths: [String] = [], timeout: Int = 120, path: String) async throws -> (CommandResult, [String], String) {
            let out = root.appendingPathComponent("out")
            let arguments = [helper.path, out.path] + (app.map { ["--in", $0] } ?? []) + paths
            let spec = CommandSpec(id: "screens", executable: "/bin/bash", arguments: arguments, timeoutSeconds: timeout)
            let log = root.appendingPathComponent("screens.log")
            // In the checks' sandbox, as the host takes them: the helper's Chrome starts without a sandbox of its own.
            let result = await CommandRunner.run(spec, cwd: root.path, environment: ShellEnvironment.childEnvironment(path: path), logURL: log,
                                                 sandbox: CheckSandbox(supportDirectory: support.path).use(.local, writing: [out.path]))
            let pictures = ((try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []).sorted()
            for picture in pictures {
                let data = try Data(contentsOf: out.appendingPathComponent(picture))
                #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "\(picture) is not a PNG")
            }
            return (result, pictures, (try? String(contentsOf: log, encoding: .utf8)) ?? "")
        }

        // A static site: the files themselves, desktop and phone sized.
        let site = try folder("screens-static")
        defer { try? FileManager.default.removeItem(at: site) }
        try write("<!doctype html><h1>Static</h1>", "index.html", in: site)
        let (staticResult, staticPictures, staticLog) = try await shoot(site, path: ShellEnvironment.systemPATH)
        #expect(staticResult.passed, "\(staticLog)")
        #expect(staticPictures == ["home-phone.png", "home.png"])

        // A dev server that ignores PORT and prints its own address in colour, as Vite does.
        let resolution = try await ShellEnvironment.resolve(tools: ["node", "npm"])
        guard resolution.missing.isEmpty else { return }
        let app = try folder("screens-dev")
        defer { try? FileManager.default.removeItem(at: app) }
        let server = """
        const http = require('http');
        const s = http.createServer((q, r) => { r.writeHead(200, {'content-type': 'text/html'}); r.end('<h1>' + q.url + '</h1>'); });
        s.listen(0, '127.0.0.1', () => setTimeout(() => console.log('  \\x1b[1mLocal\\x1b[22m: \\x1b[36mhttp://localhost:\\x1b[1m' + s.address().port + '\\x1b[22m/'), 300));
        """
        try write(#"{"name":"x","scripts":{"dev":"node server.js"},"devDependencies":{"vite":"*"}}"#, "package.json", in: app)
        try write("", "node_modules/.keep", in: app)   // installed (by a setup command, in a real worktree)
        try write(server, "server.js", in: app)
        let (devResult, devPictures, devLog) = try await shoot(app, paths: ["/", "/settings"], path: resolution.path)
        #expect(devResult.passed, "\(devLog)")
        #expect(devPictures == ["home-phone.png", "home.png", "settings-phone.png", "settings.png"], "\(devLog)")
        #expect(devLog.contains("Serving at http://localhost:"))
        #expect(try running(app.path).isEmpty, "the dev server outlived the screenshots")

        // One that never answers, stopped by the command's time limit: nothing outlives the run either.
        try write("setInterval(() => {}, 1000);", "server.js", in: app)
        let (stuck, _, _) = try await shoot(app, timeout: 3, path: resolution.path)
        #expect(!stuck.passed && stuck.timedOut)
        try await Task.sleep(for: .milliseconds(500))
        #expect(try running(app.path).isEmpty, "a stuck dev server outlived the time limit")

        // A front end in a subfolder of a workspace: served from its folder, with the lockfile and the installed
        // dependencies at the top. Without them, a message that says what to do.
        let workspace = try folder("screens-workspace")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try write(#"{"name":"ui","scripts":{"dev":"node server.js"},"devDependencies":{"vite":"*"}}"#, "simulator-ui/package.json", in: workspace)
        try write(server, "simulator-ui/server.js", in: workspace)
        let (missing, _, missingLog) = try await shoot(workspace, in: "simulator-ui", path: resolution.path)
        #expect(!missing.passed && missingLog.contains("aren't installed here (no node_modules in simulator-ui)"), "\(missingLog)")
        try write("{}", "package-lock.json", in: workspace)
        try write("", "node_modules/.keep", in: workspace)
        let (nested, nestedPictures, nestedLog) = try await shoot(workspace, in: "simulator-ui", path: resolution.path)
        #expect(nested.passed, "\(nestedLog)")
        #expect(nestedPictures == ["home-phone.png", "home.png"], "\(nestedLog)")
        #expect(nestedLog.contains("Starting the dev server in simulator-ui: npm run dev"))
        #expect(try running(workspace.path).isEmpty, "the dev server outlived the screenshots")
    }

    @Test(.enabled(if: Screenshots.browser() != nil, "needs Chrome, Chromium, Edge, Brave or Playwright's browser"))
    func workersUseTheAppThroughBrowseInsideTheSandbox() async throws {
        let resolution = try await ShellEnvironment.resolve(tools: ["node", "npm"])
        guard resolution.missing.isEmpty else { return }
        let support = try folder("browse-support")
        defer { try? FileManager.default.removeItem(at: support) }
        let helper = try #require(Screenshots.installWebHelper(supportDirectory: support))
        let driver = helper.deletingLastPathComponent().appendingPathComponent("web-drive.mjs")
        #expect(try String(contentsOf: driver, encoding: .utf8) == Screenshots.webDriveScript)
        let command = CommandSpec(id: "screens", executable: "/bin/bash", arguments: [helper.path, "{out}"], timeoutSeconds: 300)
        #expect(Screenshots.isWebHelper(command))
        #expect(!Screenshots.isWebHelper(CommandSpec(id: "screens", executable: "/bin/bash", arguments: ["scripts/screenshots.sh", "{out}"])))

        // An app with a dev server: a form that adds tasks, a second page, and a request to the internet.
        let worktree = try folder("browse-app")
        defer { try? FileManager.default.removeItem(at: worktree) }
        try write(#"{"name":"tasks","scripts":{"dev":"node server.js"},"devDependencies":{"vite":"*"}}"#, "package.json", in: worktree)
        try write("", "node_modules/.keep", in: worktree)
        try write(#"""
        const http = require('http');
        const page = `<!doctype html><title>Tasks</title>
        <label>New task <input id="t"></label> <button id="add">Add</button> <ul id="list"></ul> <a href="/about">About</a>
        <script>
        document.getElementById('add').onclick = () => {
          const v = document.getElementById('t').value;
          if (!v) { console.error('empty title'); return; }
          const li = document.createElement('li'); li.textContent = 'Task: ' + v; document.getElementById('list').append(li);
        };
        fetch('https://example.com/ping').catch(() => console.error('the internet is out of reach'));
        </script>`;
        const s = http.createServer((q, r) => {
          if (q.url === '/') { r.writeHead(200, {'content-type': 'text/html'}); r.end(page); }
          else if (q.url === '/about') { r.writeHead(200, {'content-type': 'text/html'}); r.end('<h1>About this app</h1>'); }
          else { r.writeHead(404, {'content-type': 'text/html'}); r.end('<h1>Not found</h1>'); }
        });
        s.listen(Number(process.env.PORT), '127.0.0.1', () => console.log('Local: http://127.0.0.1:' + process.env.PORT + '/'));
        """#, "server.js", in: worktree)
        let screens = support.appendingPathComponent("runs/r1/screens")
        let tools = try #require(try WorkerTools.make(runID: UUID(), worktree: worktree.path, checks: [], screenshot: nil, screens: screens,
                                                      path: resolution.path, browse: command))
        defer { tools.remove() }
        let browse = try #require(tools.browsePath)
        #expect(RunCapabilities.isHostScript(browse) && tools.capabilities.scriptsWithArguments == [browse])
        #expect(tools.promptBlock.contains("USING THE APP") && tools.promptBlock.contains("\(browse) open /login"))
        // The sandbox lets it read the helper and write the pictures, though they sit in Platform's own folder.
        let profile = try String(contentsOf: tools.directory.appendingPathComponent("browse.sb"), encoding: .utf8)
        #expect(profile.contains("(allow file-write* (subpath \"\(ProfileAdapter.realPath(worktree.path))\") (subpath \"\(ProfileAdapter.realPath(screens.path))\"))"))
        #expect(profile.contains("(subpath \"\(ProfileAdapter.realPath(helper.deletingLastPathComponent().path))\")"))
        let environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "SECRET_TOKEN": "leak"]

        // A journey: type, click, wait, follow a link, read the page, take a picture.
        let used = try runProgram(browse, ["type", "New task", "Buy milk", "click", "Add", "wait", "Task: Buy milk", "shot", "added",
                                           "click", "About", "text", "shot", "about"], environment: environment)
        #expect(used.status == 0, "\(used.output)")
        #expect(used.output.contains("Starting the dev server: npm run dev"), "\(used.output)")
        #expect(used.output.contains(#"type "Buy milk" into input"#) && used.output.contains(#"wait for "Task: Buy milk": there"#), "\(used.output)")
        #expect(used.output.contains("click a \"About\"") && used.output.contains("About this app"), "\(used.output)")
        // The page's request to the internet doesn't leave this Mac; the console says so.
        #expect(used.output.contains("the internet is out of reach"), "\(used.output)")
        #expect(!used.output.contains("SECRET_TOKEN"))
        for picture in ["added.png", "about.png", "after.png"] {
            let data = try Data(contentsOf: screens.appendingPathComponent(picture))
            #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "\(picture) is not a PNG")
            #expect(used.output.contains(screens.appendingPathComponent(picture).path))
        }

        // What it can't find, it says, with what is there; pages off this Mac don't open; a missing page shows its status.
        let missing = try runProgram(browse, ["click", "Save"], environment: environment)
        #expect(missing.status == 1 && missing.output.contains(#"Couldn't find "Save""#) && missing.output.contains(#""Add""#), "\(missing.output)")
        let outside = try runProgram(browse, ["open", "https://example.com/"], environment: environment)
        #expect(outside.status == 1 && outside.output.contains("Only the app on this Mac opens here"), "\(outside.output)")
        let notFound = try runProgram(browse, ["open", "/nowhere"], environment: environment)
        #expect(notFound.status == 0 && notFound.output.contains("HTTP 404"), "\(notFound.output)")
        #expect(try runProgram(browse, [], environment: environment).status == 2)

        try await Task.sleep(for: .milliseconds(500))
        #expect(try running(worktree.path).isEmpty, "the dev server outlived browse")
        #expect(try running("platform-browser.").isEmpty, "the browser outlived browse")
    }

    /// Runs a program and returns its exit status and combined output.
    private func runProgram(_ executable: String, _ arguments: [String], environment: [String: String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// Processes whose command line mentions `path`.
    private func running(_ path: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,command="]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.contains(path) && !$0.contains("/bin/ps") }
            .joined(separator: "\n")
    }

    @Test func openingARepositoryLooksOnceAndARemovedCommandStaysRemoved() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        try repo.write("scripts/screenshots.sh", "#!/bin/bash\necho shot\n")
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        // Saved before Platform looked for screenshot commands.
        try AtomicJSON.write(repo.config(verification: [CommandSpec(id: "check", executable: "/usr/bin/true")]), to: paths.config)

        var engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        var config = try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config))
        #expect(config.screenshotCommand?.arguments == ["scripts/screenshots.sh", "{out}"])
        #expect(config.screenshotCommandSeen == true)

        // You remove it: opening again doesn't bring it back.
        config.screenshotCommand = nil
        try AtomicJSON.write(config, to: paths.config)
        engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config)).screenshotCommand == nil)
        // Detect from repository finds it again on request, and keeps it although this repository has no checks.
        await #expect(throws: (any Error).self) { try await engine.detectCommands() }
        #expect(try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config)).screenshotCommand?.arguments == ["scripts/screenshots.sh", "{out}"])
    }

    /// A front end written since the project was last opened (by hand, outside Platform): opening it sets up the
    /// screenshots and the setup command that installs the front end's dependencies.
    @Test(.enabled(if: Screenshots.browser() != nil, "needs a browser for Platform's web helper"))
    func openingARepositoryWhoseFrontEndAppearedSetsItUpWithItsInstall() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        var config = repo.config(verification: [CommandSpec(id: "check", executable: "/usr/bin/true")])
        config.executables["pnpm"] = "/opt/pnpm"
        try AtomicJSON.write(config, to: paths.config)
        var engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        #expect(try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config)).screenshotCommand == nil)

        try repo.write("simulator-ui/package.json", #"{"scripts":{"dev":"vite"},"devDependencies":{"vite":"5"}}"#)
        try repo.write("simulator-ui/pnpm-lock.yaml", "lockfileVersion: '9.0'\n")
        engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        let saved = try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config))
        #expect(saved.screenshotCommand?.arguments.suffix(3) == ["{out}", "--in", "simulator-ui"])
        #expect(saved.setupCommands.map { [$0.id] + $0.arguments } == [["simulator-ui-install", "--dir", "simulator-ui", "install", "--frozen-lockfile"]])
        #expect(saved.pendingFrontEndSetup == nil)
        #expect(await engine.chat.map(\.text).contains { $0.contains("Setup now installs simulator-ui's dependencies (pnpm --dir simulator-ui install --frozen-lockfile)") })
    }

    @Test func theScreenshotSetupRequestNamesTheHookPlatformLooksFor() {
        #expect(ScreenshotHook.planRequest.contains("scripts/screenshots.sh"))
        #expect(Screenshots.hookPaths.contains("scripts/screenshots.sh"))
        #expect(ScreenshotHook.planRequest.contains("DEBUG-only") && ScreenshotHook.planRequest.contains("alphaValue 0"))
    }
}

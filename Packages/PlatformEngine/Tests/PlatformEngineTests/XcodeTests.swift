import Foundation
import Testing
import PlatformKit
@testable import PlatformEngine

/// macOS and iOS apps: reading Xcode projects, the checks and screenshots Platform's Xcode helper gives them, the
/// starter for a new app, and Swift and Xcode builds inside a worker's sandbox.
struct XcodeTests {
    private func temporaryFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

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

    private let helper = URL(fileURLWithPath: "/Support/tools/xcode.sh")

    @Test func startersAreReadBackAsTheAppsTheyMake() throws {
        for (platforms, expected) in [([XcodeProject.Platform.macOS], [XcodeProject.Platform.macOS]), ([.iOS], [.iOS]), ([.iOS, .macOS], [.macOS, .iOS])] {
            let root = try temporaryFolder("starter")
            defer { try? FileManager.default.removeItem(at: root) }
            try XcodeStarter.write(root: root, name: "HabitTracker", platforms: Set(platforms))
            let project = try #require(XcodeProject.find(root: root))
            #expect(project.container == "HabitTracker.xcodeproj" && !project.remotePackages)
            #expect(project.apps.map(\.platform) == expected)
            #expect(project.apps.allSatisfy { $0.scheme == "HabitTracker" && $0.tests })
            #expect(project.marker == "HabitTracker.xcodeproj/project.pbxproj")
            #expect(project.synchronizedFolders && project.generator == nil)
            #expect(project.workerNotes.contains("joins its target without touching project.pbxproj") && project.workerNotes.contains("Swift Testing"))

            let commands = XcodeHelper.commands(helper: helper, project: project)
            #expect(commands.setup.isEmpty)
            if expected.count == 2 {
                #expect(commands.verification.map(\.id) == ["xcode-test-habittracker-macos", "xcode-test-habittracker-ios"])
            } else {
                #expect(commands.verification.map(\.id) == ["xcode-test-habittracker"])
                #expect(commands.verification.first?.arguments == [helper.path, "test", "HabitTracker.xcodeproj", "HabitTracker", expected[0].rawValue])
            }
            #expect(commands.verification.allSatisfy { $0.executable == "/bin/bash" && $0.timeoutSeconds == 1800 })
        }
    }

    @Test func aStarterNeverReplacesWhatIsThere() throws {
        let root = try temporaryFolder("starter-clash")
        defer { try? FileManager.default.removeItem(at: root) }
        try "# Mine\n".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "node_modules/\n.build/\n".write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let written = try XcodeStarter.write(root: root, name: "Notes", platforms: [.iOS])
        #expect(!written.contains("README.md") && written.contains(".gitignore") && written.contains("Notes/ContentView.swift"))
        #expect(try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8) == "# Mine\n")
        let ignore = try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8)
        #expect(ignore.hasPrefix("node_modules/\n.build/\n") && ignore.contains("xcuserdata/") && ignore.components(separatedBy: ".build/").count == 2)

        // A second app of the same name would overwrite the first: nothing is written.
        try "changed".write(to: root.appendingPathComponent("Notes/ContentView.swift"), atomically: true, encoding: .utf8)
        #expect(throws: EngineError.self) { try XcodeStarter.write(root: root, name: "Notes", platforms: [.macOS]) }
        #expect(try String(contentsOf: root.appendingPathComponent("Notes/ContentView.swift"), encoding: .utf8) == "changed")

        #expect(XcodeStarter.appName(from: "habit-tracker") == "HabitTracker")
        #expect(XcodeStarter.appName(from: "my app 2") == "MyApp2")
        #expect(XcodeStarter.appName(from: "2048") == "App2048")
        #expect(XcodeStarter.appName(from: "---") == "App")
    }

    @Test func workspacesSubfoldersAndSchemesWithoutTests() throws {
        let root = try temporaryFolder("xcode-layouts")
        defer { try? FileManager.default.removeItem(at: root) }
        let ios = root.appendingPathComponent("ios")
        try FileManager.default.createDirectory(at: ios, withIntermediateDirectories: true)
        try XcodeStarter.write(root: ios, name: "Shop", platforms: [.iOS])
        // No shared scheme: Xcode's automatic one builds it; there are no tests to run.
        try FileManager.default.removeItem(at: ios.appendingPathComponent("Shop.xcodeproj/xcshareddata"))
        // A workspace beside it, with CocoaPods' project left out and a package from the network.
        let workspace = ios.appendingPathComponent("Shop.xcworkspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try """
            <?xml version="1.0" encoding="UTF-8"?>
            <Workspace version = "1.0">
               <FileRef location = "group:Shop.xcodeproj"></FileRef>
               <FileRef location = "group:Pods/Pods.xcodeproj"></FileRef>
            </Workspace>
            """.write(to: workspace.appendingPathComponent("contents.xcworkspacedata"), atomically: true, encoding: .utf8)
        let pbxproj = ios.appendingPathComponent("Shop.xcodeproj/project.pbxproj")
        let text = try String(contentsOf: pbxproj, encoding: .utf8).replacingOccurrences(of: "/* Begin PBXFileReference section */", with: """
            /* Begin XCRemoteSwiftPackageReference section */
            \t\t7B0000000000000000000001 = {isa = XCRemoteSwiftPackageReference; repositoryURL = "https://example.com/lib.git"; requirement = {kind = upToNextMajorVersion; minimumVersion = 1.0.0;}; };
            /* End XCRemoteSwiftPackageReference section */

            /* Begin PBXFileReference section */
            """)
        try text.write(to: pbxproj, atomically: true, encoding: .utf8)
        // Build output and dependencies are never looked in.
        for skipped in ["Pods", "node_modules", ".build"] {
            let folder = root.appendingPathComponent(skipped)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try XcodeStarter.write(root: folder, name: "Ignored", platforms: [.macOS])
        }

        let project = try #require(XcodeProject.find(root: root))
        #expect(project.container == "ios/Shop.xcworkspace" && project.remotePackages)
        #expect(project.apps == [XcodeProject.App(scheme: "Shop", platform: .iOS, tests: false)])
        #expect(project.marker == "ios/Shop.xcworkspace/contents.xcworkspacedata")
        #expect(project.workerNotes.contains("its scheme runs no tests"))
        // Generated by XcodeGen: workers change its spec and regenerate.
        try "name: Shop\n".write(to: ios.appendingPathComponent("project.yml"), atomically: true, encoding: .utf8)
        #expect(XcodeProject.find(root: root)?.generator == "ios/project.yml")
        #expect(XcodeProject.find(root: root)?.workerNotes.contains("change ios/project.yml, then run `xcodegen generate`") == true)
        let commands = XcodeHelper.commands(helper: helper, project: project)
        #expect(commands.setup.map(\.arguments) == [[helper.path, "resolve", "ios/Shop.xcworkspace", "Shop"]])
        #expect(commands.verification.map(\.arguments) == [[helper.path, "build", "ios/Shop.xcworkspace", "Shop", "ios"]])

        // Not an app (a framework only): nothing.
        let library = try temporaryFolder("xcode-library")
        defer { try? FileManager.default.removeItem(at: library) }
        try XcodeStarter.write(root: library, name: "Kit", platforms: [.macOS])
        let kit = library.appendingPathComponent("Kit.xcodeproj/project.pbxproj")
        try String(contentsOf: kit, encoding: .utf8).replacingOccurrences(of: "com.apple.product-type.application", with: "com.apple.product-type.framework")
            .write(to: kit, atomically: true, encoding: .utf8)
        #expect(XcodeProject.find(root: library) == nil)
    }

    @Test func detectionGivesXcodeAppsChecksAndIOSAppsScreenshots() throws {
        let root = try temporaryFolder("xcode-detect")
        defer { try? FileManager.default.removeItem(at: root) }
        try XcodeStarter.write(root: root, name: "Field", platforms: [.iOS, .macOS])

        let detected = CommandDetector.detect(repositoryRoot: root.path, executables: [:], xcodeHelper: helper)
        #expect(detected.verification.map(\.id) == ["xcode-test-field-macos", "xcode-test-field-ios"] && detected.missingTools.isEmpty)
        let without = CommandDetector.detect(repositoryRoot: root.path, executables: [:])
        #expect(without.verification.isEmpty && without.missingTools == ["xcodebuild"])

        let found = try #require(Screenshots.find(root: root, executables: [:], helper: nil, xcodeHelper: helper))
        #expect(found.kind == .xcode && found.source == "Field.xcodeproj/project.pbxproj")
        #expect(found.command.arguments == [helper.path, "shots", "Field.xcodeproj", "Field", "{out}"])
        #expect(found.alreadyThere(before: "// !$*UTF8*$!") && !found.alreadyThere(before: nil))
        // A repository's own hook still comes first.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try "#!/bin/bash\n".write(to: root.appendingPathComponent("scripts/screenshots.sh"), atomically: true, encoding: .utf8)
        #expect(Screenshots.find(root: root, executables: [:], helper: nil, xcodeHelper: helper)?.kind == .hook)

        // A macOS app alone: a picture of its window would need Screen Recording, so it needs a hook of its own.
        let mac = try temporaryFolder("xcode-mac")
        defer { try? FileManager.default.removeItem(at: mac) }
        try XcodeStarter.write(root: mac, name: "Desk", platforms: [.macOS])
        #expect(Screenshots.find(root: mac, executables: [:], helper: nil, xcodeHelper: helper) == nil)
        #expect(CommandDetector.detect(repositoryRoot: mac.path, executables: [:], xcodeHelper: helper).verification.map(\.arguments)
                == [[helper.path, "test", "Desk.xcodeproj", "Desk", "macos"]])
    }

    /// Start a SwiftUI App: the starter is committed on its own (your other changes stay as they were), and its build,
    /// tests and pictures become the repository's checks and screenshot command.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/xcodebuild"), "needs Xcode"))
    func startingAnAppCommitsItAndMakesItsChecks() async throws {
        let repo = try await TempRepo()
        defer { repo.cleanUp() }
        let paths = ProjectPaths(supportDirectory: repo.support, projectID: ProjectPaths.projectID(forRepositoryRoot: repo.root))
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try AtomicJSON.write(repo.config(verification: []), to: paths.config)
        let engine = Engine(supportDirectory: repo.support)
        try await engine.openRepository(path: repo.root)
        try repo.write("README.md", "hello, edited\n")
        try repo.write("notes.txt", "mine\n")

        try await engine.startSwiftUIApp(macOS: false, iOS: true)
        let committed = try await repo.git.check(["show", "--name-only", "--format=%s", "HEAD"], in: repo.root)
            .split(separator: "\n").map(String.init)
        #expect(committed.first == "Start Repo, a SwiftUI app for iOS")
        #expect(Set(committed.dropFirst().filter { !$0.isEmpty }) == [
            ".gitignore", "Repo.xcodeproj/project.pbxproj", "Repo.xcodeproj/xcshareddata/xcschemes/Repo.xcscheme",
            "Repo/RepoApp.swift", "Repo/ContentView.swift", "Repo/Assets.xcassets/Contents.json",
            "Repo/Assets.xcassets/AccentColor.colorset/Contents.json", "Repo/Assets.xcassets/AppIcon.appiconset/Contents.json",
            "RepoTests/RepoTests.swift",
        ])
        let left = try await repo.git.check(["status", "--porcelain"], in: repo.root)
        #expect(left.contains(" M README.md") && left.contains("?? notes.txt") && left.split(separator: "\n").count == 2, "\(left)")

        let config = try #require(try AtomicJSON.read(ProjectConfig.self, from: paths.config))
        let helper = repo.support.appendingPathComponent("tools/xcode.sh").path
        #expect(config.verificationCommands.map(\.arguments) == [[helper, "test", "Repo.xcodeproj", "Repo", "ios"]])
        #expect(config.screenshotCommand?.arguments == [helper, "shots", "Repo.xcodeproj", "Repo", "{out}"])
        // Only once, and only where there is nothing to check.
        await #expect(throws: EngineError.self) { try await engine.startSwiftUIApp(macOS: true, iOS: false) }
    }

    /// The helper with a stand-in xcodebuild: the options Platform builds with, and only the lines that matter.
    @Test func theHelperBuildsInItsOwnFolderWithoutSigningAndShowsWhatMatters() throws {
        let base = try temporaryFolder("xcode-helper")
        defer { try? FileManager.default.removeItem(at: base) }
        let support = base.appendingPathComponent("support")
        guard let installed = XcodeHelper.install(supportDirectory: support) else { return }   // no Xcode on this Mac
        #expect(installed.path == support.path + "/tools/xcode.sh")
        #expect(XcodeHelper.install(supportDirectory: support) == installed)
        let repository = base.appendingPathComponent("repo")
        try XcodeStarter.write(root: repository, name: "App", platforms: [.macOS])
        let bin = base.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let arguments = base.appendingPathComponent("arguments.txt")
        let fake = bin.appendingPathComponent("xcodebuild")
        try """
            #!/bin/bash
            printf '%s\\n' "$@" > '\(arguments.path)'
            echo "CompileSwift normal arm64 (noise)"
            if [ -f '\(base.path)/fail' ]; then
              echo "/repo/App/ContentView.swift:4:9: error: cannot find 'Missing' in scope"
              echo "/repo/App/ContentView.swift:4:9: error: cannot find 'Missing' in scope"
              echo "** BUILD FAILED **"
              exit 65
            fi
            echo "** BUILD SUCCEEDED **"
            """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let temporary = base.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": temporary.path + "/"]

        let passed = try run("/bin/bash", [installed.path, "build", "App.xcodeproj", "App", "macos"], environment: environment, cwd: repository.path)
        #expect(passed.status == 0 && passed.output.contains("** BUILD SUCCEEDED **") && !passed.output.contains("noise"), "\(passed.output)")
        #expect(passed.output.contains("Full log: " + temporary.path + "/platform-xcode/repo-"))
        let given = try String(contentsOf: arguments, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(Array(given.prefix(4)) == ["-project", "App.xcodeproj", "-scheme", "App"])
        #expect(given.contains("CODE_SIGNING_ALLOWED=NO") && given.contains("-skipMacroValidation") && given.last == "build")
        #expect(given.firstIndex(of: "-destination").map { given[$0 + 1] } == "platform=macOS")
        let derived = try #require(given.firstIndex(of: "-derivedDataPath").map { given[$0 + 1] })
        #expect(derived.hasPrefix(temporary.path + "/platform-xcode/repo-"))
        #expect(try String(contentsOf: URL(fileURLWithPath: derived + "/worktree"), encoding: .utf8).hasSuffix("/repo\n"))
        // Outside a sandbox, Xcode keeps its own.
        #expect(!given.contains("-IDEPackageSupportDisableManifestSandbox=YES") && !given.contains("ENABLE_USER_SCRIPT_SANDBOXING=NO"))

        try "".write(to: base.appendingPathComponent("fail"), atomically: true, encoding: .utf8)
        let failed = try run("/bin/bash", [installed.path, "build", "App.xcodeproj", "App", "ios"], environment: environment, cwd: repository.path)
        #expect(failed.status == 65 && failed.output.contains("** BUILD FAILED **"), "\(failed.output)")
        #expect(failed.output.components(separatedBy: "error: cannot find 'Missing'").count == 4, "the error once, then the log's last lines")
        #expect(failed.output.contains("the log's last lines"))
        let ios = try String(contentsOf: arguments, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(ios.firstIndex(of: "-destination").map { ios[$0 + 1] } == "generic/platform=iOS Simulator")

        let usage = try run("/bin/bash", [installed.path, "build"], environment: environment, cwd: repository.path)
        #expect(usage.status == 2 && usage.output.contains("Usage"))
        let missing = try run("/bin/bash", [installed.path, "build", "Other.xcodeproj", "Other", "macos"], environment: environment, cwd: repository.path)
        #expect(missing.status == 1 && missing.output.contains("There's no Other.xcodeproj"))
    }

    /// Tests on an iPhone simulator that has finished starting up, without a sysdiagnose after a failure; a simulator
    /// that couldn't start the app gets one more try, a failing test doesn't. Inside another sandbox (Codex's), where
    /// tests can't start, the app and its tests are only built.
    @Test func testsGetASettledSimulatorAndOnlyBuildInsideAnotherSandbox() throws {
        let base = try temporaryFolder("xcode-tests")
        defer { try? FileManager.default.removeItem(at: base) }
        guard let installed = XcodeHelper.install(supportDirectory: base.appendingPathComponent("support")) else { return }
        let repository = base.appendingPathComponent("repo")
        try XcodeStarter.write(root: repository, name: "App", platforms: [.iOS])
        let bin = base.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let calls = base.appendingPathComponent("calls.txt")
        let iphone = "11111111-2222-3333-4444-555555555555"
        let scripts = [
            "xcrun": """
                #!/bin/bash
                echo "xcrun $*" >> '\(calls.path)'
                case "$*" in
                  "simctl list devices"*) printf -- '== Devices ==\\n-- iOS 27.0 --\\n    iPhone 17 (\(iphone)) (Shutdown)\\n' ;;
                esac
                """,
            "xcodebuild": """
                #!/bin/bash
                echo "xcodebuild $*" >> '\(calls.path)'
                if [ -f '\(base.path)/launch' ]; then
                  rm '\(base.path)/launch'
                  printf 'Testing failed:\\n\\tSimulator device failed to launch com.example.App.\\n** TEST FAILED **\\n'; exit 65
                fi
                if [ -f '\(base.path)/failing' ]; then
                  printf '✘ Test contentViewBuilds() recorded an issue\\n** TEST FAILED **\\n'; exit 65
                fi
                echo "** ${@: -1} SUCCEEDED **" | tr a-z- A-Z' '
                """,
        ]
        for (name, script) in scripts {
            try script.write(to: bin.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent(name).path)
        }
        let temporary = base.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": temporary.path + "/"]
        func lines() throws -> [String] {
            defer { try? FileManager.default.removeItem(at: calls) }
            return try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        // The app didn't start the first time: settled simulator, once more, then shut down again.
        try "".write(to: base.appendingPathComponent("launch"), atomically: true, encoding: .utf8)
        let retried = try run("/bin/bash", [installed.path, "test", "App.xcodeproj", "App", "ios"], environment: environment, cwd: repository.path)
        #expect(retried.status == 0 && retried.output.contains("trying once more") && retried.output.contains("** TEST SUCCEEDED **"), "\(retried.output)")
        let made = try lines()
        let builds = made.filter { $0.hasPrefix("xcodebuild ") }
        let booted = try #require(made.firstIndex(of: "xcrun simctl bootstatus \(iphone) -b"))
        #expect(builds.count == 2 && builds.allSatisfy { $0.contains("-destination platform=iOS Simulator,id=\(iphone)") && $0.contains("-collect-test-diagnostics never") && $0.hasSuffix(" test") })
        #expect(made.firstIndex(of: builds[0]).map { booted < $0 } == true, "booted before the tests")
        #expect(made.last == "xcrun simctl shutdown \(iphone)")
        #expect(!FileManager.default.fileExists(atPath: temporary.path + "/platform-xcode/locks/\(iphone)"))

        // A failing test is a failing test.
        try "".write(to: base.appendingPathComponent("failing"), atomically: true, encoding: .utf8)
        let failing = try run("/bin/bash", [installed.path, "test", "App.xcodeproj", "App", "ios"], environment: environment, cwd: repository.path)
        #expect(failing.status == 65 && failing.output.contains("✘ Test contentViewBuilds()") && !failing.output.contains("once more"), "\(failing.output)")
        #expect(try lines().filter { $0.hasPrefix("xcodebuild ") }.count == 1)
        try FileManager.default.removeItem(at: base.appendingPathComponent("failing"))

        // Inside a sandbox like Codex's, another can't start: build the app and its tests, never touch a simulator.
        let codexLike = #"(version 1)(deny default)(allow process-exec)(allow process-fork)(allow file-read*)(allow sysctl-read)"#
            + #"(allow mach-lookup)(allow signal (target self))(allow file-write* (subpath "/private/tmp") (subpath "/private/var/folders") (literal "/dev/null"))"#
        for platform in ["ios", "macos"] {
            let nested = try run("/usr/bin/sandbox-exec", ["-p", codexLike, "/bin/bash", installed.path, "test", "App.xcodeproj", "App", platform],
                                 environment: environment, cwd: repository.path)
            #expect(nested.status == 0 && nested.output.contains("Tests can't run inside this sandbox") && nested.output.contains("** BUILD FOR TESTING SUCCEEDED **"), "\(nested.output)")
            let inside = try lines()
            #expect(inside.count == 1 && inside[0].hasSuffix(" build-for-testing") && inside[0].contains("-IDEPackageSupportDisableManifestSandbox=YES"), "\(inside)")
            #expect(inside[0].contains(platform == "ios" ? "-destination generic/platform=iOS Simulator" : "-destination platform=macOS"))
        }

        // Inside the host's check sandbox (PLATFORM_OUTER_SANDBOX=1): an iOS app's tests still run, on the simulator, with
        // Xcode's own sandboxes off. A macOS app's can't (launchd starts their runner): it says how to run them instead.
        let profile = CheckSandbox().profile(worktree: repository.path, internet: false)
        let checking = environment.merging(["PLATFORM_OUTER_SANDBOX": "1"]) { $1 }
        let iOS = try run("/usr/bin/sandbox-exec", ["-p", profile, "/bin/bash", installed.path, "test", "App.xcodeproj", "App", "ios"],
                          environment: checking, cwd: repository.path)
        #expect(iOS.status == 0 && iOS.output.contains("** TEST SUCCEEDED **") && !iOS.output.contains("can't run"), "\(iOS.output)")
        let tested = try lines().filter { $0.hasPrefix("xcodebuild ") }
        #expect(tested.count == 1 && tested[0].hasSuffix(" test") && tested[0].contains("-IDEPackageSupportDisableManifestSandbox=YES"), "\(tested)")
        let macOS = try run("/usr/bin/sandbox-exec", ["-p", profile, "/bin/bash", installed.path, "test", "App.xcodeproj", "App", "macos"],
                            environment: checking, cwd: repository.path)
        #expect(macOS.status == 1 && macOS.output.contains("Set this check's sandbox to Off"), "\(macOS.output)")
        #expect(!FileManager.default.fileExists(atPath: calls.path))   // xcodebuild never started
    }

    /// SwiftPM sandboxes its manifests and a sandbox can't start inside another, so `swift build` would fail in `run`
    /// without the prelude; with it, a package builds and runs, and still writes nowhere else.
    @Test func swiftBuildsAndRunsInsideTheWorkersSandbox() throws {
        let base = try temporaryFolder("swift-run")
        defer { try? FileManager.default.removeItem(at: base) }
        let worktree = base.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("Sources/Tiny"), withIntermediateDirectories: true)
        try """
            // swift-tools-version:5.9
            import PackageDescription
            let package = Package(name: "Tiny", targets: [.executableTarget(name: "Tiny")])
            """.write(to: worktree.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try "print(\"tiny \\(6 * 7)\")\n".write(to: worktree.appendingPathComponent("Sources/Tiny/main.swift"), atomically: true, encoding: .utf8)
        let tools = try #require(try WorkerTools.make(runID: UUID(), worktree: worktree.path, checks: [], screenshot: nil, screens: nil,
                                                      path: "/usr/bin:/bin:/usr/sbin:/sbin", runCommands: true))
        defer { tools.remove() }
        let run = try #require(tools.runPath)
        #expect(tools.promptBlock.contains("swift and xcodebuild work here"))
        let built = try self.run(run, ["swift run Tiny 2>&1 | tail -n 3"], environment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"])
        #expect(built.output.contains("tiny 42") && built.output.contains("── exit 0"), "\(built.output)")
        #expect(FileManager.default.fileExists(atPath: worktree.appendingPathComponent(".build").path))
    }

    /// Real builds, tests and screenshots of the starters with Xcode (a minute or two each; no network, no quota).
    /// PLATFORM_XCODE_LIVE=1 swift test --package-path Packages/PlatformEngine --filter XcodeTests
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_XCODE_LIVE"] == "1"))
    func startersBuildTestAndShowThemselvesWithXcode() async throws {
        let base = try temporaryFolder("xcode-live")
        defer { try? FileManager.default.removeItem(at: base) }
        let support = base.appendingPathComponent("support")
        let installed = try #require(XcodeHelper.install(supportDirectory: support))
        let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "TMPDIR": FileManager.default.temporaryDirectory.path]
        // As the host runs them: in the checks' sandbox, except a macOS app's tests (launchd starts their runner).
        let sandbox = CheckSandbox(supportDirectory: support.path)
        func host(_ command: CommandSpec, in root: URL, writing: [String] = []) async -> (passed: Bool, log: String) {
            let log = base.appendingPathComponent("logs/\(root.lastPathComponent)-\(command.id).log")
            let result = await CommandRunner.run(command, cwd: root.path, environment: environment, logURL: log,
                                                 sandbox: sandbox.use(command.effectiveSandbox(setup: false), writing: writing))
            return (result.passed, (try? String(contentsOf: log, encoding: .utf8)) ?? "")
        }
        for (name, platforms) in [("LiveMac", Set([XcodeProject.Platform.macOS])), ("LivePhone", [.iOS]), ("LiveBoth", [.macOS, .iOS])] {
            let root = base.appendingPathComponent(name)
            try XcodeStarter.write(root: root, name: name, platforms: platforms)
            let project = try #require(XcodeProject.find(root: root))
            for check in XcodeHelper.commands(helper: installed, project: project).verification {
                let (passed, log) = await host(check, in: root)
                #expect(passed && log.contains("SUCCEEDED"), "\(check.id): \(log)")
                #expect(log.contains(check.runsMacTestsInXcode ? "# sandbox: off" : "# sandbox: writes only the worktree"), "\(check.id)")
            }
        }
        // The iPhone app, on Platform's own simulator.
        let phone = base.appendingPathComponent("LivePhone")
        let shots = base.appendingPathComponent("shots")
        let phoneProject = try #require(XcodeProject.find(root: phone))
        var command = try #require(XcodeHelper.screenshotCommand(helper: installed, project: phoneProject))
        command.arguments = command.arguments.map { $0 == "{out}" ? shots.path : $0 }
        let (shot, shotLog) = await host(command, in: phone, writing: [shots.path])
        #expect(shot && FileManager.default.fileExists(atPath: shots.appendingPathComponent("launch.png").path), "\(shotLog)")

        // A worker's `run` builds it too, inside the sandbox.
        let tools = try #require(try WorkerTools.make(runID: UUID(), worktree: phone.path, checks: [], screenshot: nil, screens: nil,
                                                      path: "/usr/bin:/bin:/usr/sbin:/sbin", runCommands: true))
        defer { tools.remove() }
        let sandboxed = try run(try #require(tools.runPath),
                                ["xcodebuild -project LivePhone.xcodeproj -scheme LivePhone -destination 'generic/platform=iOS Simulator' -derivedDataPath \"$TMPDIR/live-phone\" build 2>&1 | grep -E 'error|\\*\\*'"],
                                environment: environment)
        #expect(sandboxed.output.contains("** BUILD SUCCEEDED **"), "\(sandboxed.output)")
    }
}

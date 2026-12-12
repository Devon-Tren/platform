import Foundation
import PlatformKit

/// An Xcode project or workspace, read for what Platform needs to build, test and look at its apps: each app, the
/// platform it runs on, the scheme that builds it, and whether that scheme runs tests. Read from the files alone
/// (`project.pbxproj`, shared schemes, the workspace's contents), so nothing runs and nothing is resolved.
public struct XcodeProject: Sendable, Equatable {
    public enum Platform: String, Sendable { case macOS = "macos", iOS = "ios" }

    public struct App: Sendable, Equatable {
        public var scheme: String
        public var platform: Platform
        /// The scheme's Test action runs tests. Xcode's automatic schemes (no shared scheme) are only built.
        public var tests: Bool
    }

    /// Relative to the repository: "Platform.xcodeproj", "App.xcworkspace", "ios/App.xcodeproj".
    public var container: String
    public var apps: [App]
    /// Swift packages from the network, which a setup command resolves before anything works offline.
    public var remotePackages: Bool
    /// Its folders are kept in sync by Xcode (`PBXFileSystemSynchronizedRootGroup`): a new file joins the target.
    public var synchronizedFolders = false
    /// The XcodeGen spec it is generated from (`project.yml`), relative to the repository.
    public var generator: String?

    /// What a worker needs to know to change this project without breaking it (for its prompt).
    public var workerNotes: String {
        let platforms = Set(apps.map(\.platform))
        let kinds = platforms.count == 2 ? "macOS and iOS apps" : platforms.contains(.iOS) ? "an iOS app" : "a macOS app"
        var lines = ["XCODE PROJECT:", "This repository has \(kinds) in \(container) (schemes: \(Set(apps.map(\.scheme)).sorted().joined(separator: ", ")))."]
        if let generator {
            lines.append("The project is generated from \(generator) by XcodeGen: change \(generator), then run `xcodegen generate` so the "
                         + "project file matches; never edit the .xcodeproj by hand.")
        } else if synchronizedFolders {
            lines.append("Xcode keeps the app's folders in sync with the project: a new Swift file or asset in an app or test folder "
                         + "joins its target without touching project.pbxproj.")
        } else {
            lines.append("project.pbxproj lists every file: a new Swift file must also be added there (a PBXFileReference, a "
                         + "PBXBuildFile, its group and the target's Sources build phase) or the build won't see it. Where it fits, "
                         + "add to existing files instead.")
        }
        lines.append(apps.contains(where: \.tests)
            ? "The checks build each app and run its tests\(platforms.contains(.iOS) ? " (on an iPhone simulator for iOS)" : ""); "
              + "add tests for what you change to the test target (Swift Testing: import Testing, @Test, #expect)."
            : "The checks build each app; its scheme runs no tests.")
        return lines.joined(separator: "\n")
    }

    /// The file inside the container that says it is there: the project's `project.pbxproj`, the workspace's contents.
    public var marker: String {
        container + (container.hasSuffix(".xcworkspace") ? "/contents.xcworkspacedata" : "/project.pbxproj")
    }

    /// The repository's Xcode workspace or project with at least one macOS or iOS app, at the top or one folder down
    /// (`ios/`, `App/`), or nil. A workspace wins over a project beside it; CocoaPods' own project is skipped.
    public static func find(root: URL) -> XcodeProject? {
        let fm = FileManager.default
        func entries(_ folder: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
        func isFolder(_ url: URL) -> Bool {
            var directory: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
        }
        let skipped: Set<String> = ["Pods", "Carthage", "node_modules", "build", "Build", "DerivedData", "vendor"]
        let folders = [""] + entries(root).filter { name in
            !name.hasPrefix(".") && !name.contains(".") && !skipped.contains(name) && isFolder(root.appendingPathComponent(name))
        }
        for folder in folders {
            let directory = folder.isEmpty ? root : root.appendingPathComponent(folder)
            let prefix = folder.isEmpty ? "" : folder + "/"
            let names = entries(directory)
            for workspace in names where workspace.hasSuffix(".xcworkspace") {
                let url = directory.appendingPathComponent(workspace)
                let projects = workspaceProjects(url).filter { fm.fileExists(atPath: $0.appendingPathComponent("project.pbxproj").path) }
                if let found = read(container: prefix + workspace, projects: projects, schemeHolders: [url] + projects), !found.apps.isEmpty {
                    return found
                }
            }
            for name in names where name.hasSuffix(".xcodeproj") {
                let url = directory.appendingPathComponent(name)
                if let found = read(container: prefix + name, projects: [url], schemeHolders: [url]), !found.apps.isEmpty { return found }
            }
        }
        return nil
    }

    /// The projects a workspace lists (`contents.xcworkspacedata`), CocoaPods' own left out.
    static func workspaceProjects(_ workspace: URL) -> [URL] {
        guard let text = try? String(contentsOf: workspace.appendingPathComponent("contents.xcworkspacedata"), encoding: .utf8),
              let pattern = try? NSRegularExpression(pattern: #"location\s*=\s*"(?:group|container):([^"]+\.xcodeproj)""#) else { return [] }
        let base = workspace.deletingLastPathComponent()
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }.filter { !$0.hasPrefix("Pods/") }.map { base.appendingPathComponent($0) }
    }

    static func read(container: String, projects: [URL], schemeHolders: [URL]) -> XcodeProject? {
        var targets: [(name: String, platforms: [Platform])] = []
        var remote = false
        var synchronized = false
        for project in projects {
            guard let data = try? Data(contentsOf: project.appendingPathComponent("project.pbxproj")),
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let objects = plist["objects"] as? [String: [String: Any]],
                  let rootID = plist["rootObject"] as? String, let root = objects[rootID] else { continue }
            remote = remote || objects.values.contains { $0["isa"] as? String == "XCRemoteSwiftPackageReference" }
            synchronized = synchronized || objects.values.contains { $0["isa"] as? String == "PBXFileSystemSynchronizedRootGroup" }
            func settings(_ listID: Any?) -> [[String: Any]] {
                guard let id = listID as? String, let ids = objects[id]?["buildConfigurations"] as? [String] else { return [] }
                // Debug first: that's what a check builds.
                let configurations = ids.compactMap { objects[$0] }.sorted { a, _ in (a["name"] as? String) == "Debug" }
                return configurations.compactMap { $0["buildSettings"] as? [String: Any] }
            }
            let projectSettings = settings(root["buildConfigurationList"])
            for id in root["targets"] as? [String] ?? [] {
                guard let target = objects[id], target["isa"] as? String == "PBXNativeTarget",
                      target["productType"] as? String == "com.apple.product-type.application",
                      let name = target["name"] as? String else { continue }
                let all = settings(target["buildConfigurationList"]) + projectSettings
                let sdk = all.lazy.compactMap { $0["SDKROOT"] as? String }.first ?? ""
                let supported = all.lazy.compactMap { $0["SUPPORTED_PLATFORMS"] as? String }.first ?? ""
                // One target can run on both (`SDKROOT = auto`): it gets a check for each.
                let platforms: [Platform] = switch sdk {
                case "macosx": [.macOS]
                case "iphoneos": [.iOS]
                case "auto": (supported.contains("macosx") ? [.macOS] : []) + (supported.contains("iphoneos") ? [.iOS] : [])
                default: []
                }
                if !platforms.isEmpty { targets.append((name, platforms)) }
            }
        }
        guard !targets.isEmpty else { return nil }
        let schemes = sharedSchemes(in: schemeHolders)
        let apps = targets.flatMap { target -> [App] in
            // The shared scheme named after the app, else any shared scheme that builds it, else Xcode's automatic one.
            let builds = schemes.filter { $0.builds.contains(target.name) }
            let scheme = builds.first { $0.name == target.name } ?? builds.first
            return target.platforms.map { App(scheme: scheme?.name ?? target.name, platform: $0, tests: scheme?.tests ?? false) }
        }
        // XcodeGen's spec beside the project (or the workspace).
        let folder = (container as NSString).deletingLastPathComponent
        let spec = ["project.yml", "project.yaml"].first { name in
            projects.first.map { FileManager.default.fileExists(atPath: $0.deletingLastPathComponent().appendingPathComponent(name).path) } ?? false
        }.map { folder.isEmpty ? $0 : folder + "/" + $0 }
        return XcodeProject(container: container, apps: apps, remotePackages: remote, synchronizedFolders: synchronized, generator: spec)
    }

    struct Scheme: Equatable {
        var name: String
        /// Targets its Build action builds.
        var builds: Set<String>
        /// Its Test action has testables that aren't skipped.
        var tests: Bool
    }

    static func sharedSchemes(in holders: [URL]) -> [Scheme] {
        holders.flatMap { holder -> [Scheme] in
            let folder = holder.appendingPathComponent("xcshareddata/xcschemes")
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".xcscheme") }.sorted()
            return files.compactMap { file in
                guard let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8) else { return nil }
                return Scheme(name: String(file.dropLast(".xcscheme".count)), builds: Set(blueprints(section("BuildAction", of: text))),
                              tests: testables(section("TestAction", of: text)))
            }
        }
    }

    /// The text from `<Name` to `</Name>`, or "".
    static func section(_ name: String, of text: String) -> String {
        guard let start = text.range(of: "<\(name)"), let end = text.range(of: "</\(name)>", range: start.upperBound..<text.endIndex) else { return "" }
        return String(text[start.lowerBound..<end.upperBound])
    }

    static func blueprints(_ text: String) -> [String] {
        guard let pattern = try? NSRegularExpression(pattern: #"BlueprintName\s*=\s*"([^"]+)""#) else { return [] }
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// Whether a Test action has at least one testable that isn't skipped.
    static func testables(_ text: String) -> Bool {
        text.components(separatedBy: "<TestableReference").dropFirst().contains { block in
            let head = block.components(separatedBy: ">").first ?? ""
            return !head.replacingOccurrences(of: " ", with: "").contains("skipped=\"YES\"")
        }
    }
}

/// Platform's Xcode helper (`tools/xcode.sh` in its support folder, where no agent can write): the checks and the
/// screenshot command for Xcode projects. It builds each worktree in its own folder in the temporary folder (so the
/// worker's `check` and the host's verification share one incremental build, and nothing lands in the worktree),
/// without code signing, picks a simulator when it runs, and shows only errors, failed tests and the result.
/// `shots` installs an iOS app on a simulator of Platform's own (a separate device set, apart from the user's) and
/// takes a picture of it in light and dark mode.
public enum XcodeHelper {
    static let name = "xcode.sh"

    /// Writes the helper (refreshing an older copy) and returns it, or nil on a Mac without Xcode's tools.
    @discardableResult
    public static func install(supportDirectory: URL) -> URL? {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/xcodebuild") else { return nil }
        let url = supportDirectory.appendingPathComponent("tools/" + name)
        if (try? String(contentsOf: url, encoding: .utf8)) != script {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? Data(script.utf8).write(to: url, options: .atomic)) != nil else { return nil }
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// The setup (resolving network packages) and verification commands (each app built, or tested when its scheme has
    /// tests) for a project.
    public static func commands(helper: URL, project: XcodeProject) -> (setup: [CommandSpec], verification: [CommandSpec]) {
        func id(_ action: String, _ app: XcodeProject.App) -> String {
            let scheme = app.scheme.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
            // A scheme that runs on both platforms has a check for each.
            let shared = project.apps.filter { $0.scheme == app.scheme }.count > 1
            return "xcode-\(action)-" + scheme + (shared ? "-" + app.platform.rawValue : "")
        }
        var setup: [CommandSpec] = []
        if project.remotePackages, let first = project.apps.first {
            setup.append(CommandSpec(id: "xcode-resolve", executable: "/bin/bash",
                                     arguments: [helper.path, "resolve", project.container, first.scheme], timeoutSeconds: 900))
        }
        let verification = project.apps.map { app in
            let action = app.tests ? "test" : "build"
            return CommandSpec(id: id(action, app), executable: "/bin/bash",
                               arguments: [helper.path, action, project.container, app.scheme, app.platform.rawValue], timeoutSeconds: 1800)
        }
        return (setup, verification)
    }

    /// The screenshot command for a project's first iOS app, or nil.
    public static func screenshotCommand(helper: URL, project: XcodeProject) -> CommandSpec? {
        guard let app = project.apps.first(where: { $0.platform == .iOS }) else { return nil }
        return CommandSpec(id: "screens", executable: "/bin/bash", arguments: [helper.path, "shots", project.container, app.scheme, "{out}"],
                           timeoutSeconds: 900)
    }

    static var script: String {
        #"""
        #!/bin/bash
        # Written by Platform: builds, tests and takes pictures of the apps in an Xcode project, for Platform's checks.
        # Usage: xcode.sh build|test <project or workspace> <scheme> macos|ios
        #        xcode.sh resolve <project or workspace> <scheme>
        #        xcode.sh shots <project or workspace> <scheme> <folder>   (an iOS app, on a simulator of Platform's own)
        # Run from the worktree. Each worktree builds in its own folder under the temporary folder, without code signing;
        # only errors, failed tests and the result are shown, with the full log's path.
        usage() { echo "Usage: xcode.sh build|test <project or workspace> <scheme> macos|ios | resolve <project or workspace> <scheme> | shots <project or workspace> <scheme> <folder>"; }
        action="${1:-}"; container="${2:-}"; scheme="${3:-}"; arg="${4:-}"
        if [ -z "$action" ] || [ -z "$container" ] || [ -z "$scheme" ]; then usage; exit 2; fi
        case "$container" in *.xcworkspace) kind=-workspace ;; *) kind=-project ;; esac
        [ -e "$container" ] || { echo "There's no $container in $(pwd)."; exit 1; }
        here="$(pwd -P)"
        tmp="${TMPDIR:-/tmp}"; base="${tmp%/}/platform-xcode"
        derived="$base/$(basename "$here")-$(printf '%s' "$here" | /usr/bin/shasum | cut -c1-8)"
        mkdir -p "$derived" || exit 1
        printf '%s\n' "$here" > "$derived/worktree"
        xcodebuild="$(command -v xcodebuild || echo /usr/bin/xcodebuild)"
        options=(-derivedDataPath "$derived" -skipMacroValidation -skipPackagePluginValidation)
        settings=(CODE_SIGNING_ALLOWED=NO)
        nested=""; checking=""
        # Inside a sandbox (a worker's, or the checks'), Xcode's own sandboxes can't start; the one around it confines it.
        if ! /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2>/dev/null; then
          options+=(-IDEPackageSupportDisableManifestSandbox=YES)
          settings+=(ENABLE_USER_SCRIPT_SANDBOXING=NO 'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox')
          # Platform's checks run in a sandbox of their own (PLATFORM_OUTER_SANDBOX=1), where an iOS app's tests still
          # run: the simulator, which macOS starts, runs them. In another (Codex's) they can't.
          if [ "${PLATFORM_OUTER_SANDBOX:-}" = 1 ]; then checking=1; else nested=1; fi
        fi
        if [ -z "$nested" ]; then
          # Build folders of worktrees that are gone, untouched for an hour.
          for old in "$base"/*/; do
            [ -f "$old/worktree" ] || continue
            [ -d "$(cat "$old/worktree")" ] && continue
            [ -n "$(find "$old" -maxdepth 0 -mmin +60 2>/dev/null)" ] && rm -rf "$old"
          done
        fi
        uuid='[0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}'

        # The lines that matter from a log, then its path.
        show() {
          grep -E "error:|fatal error|Test Case .* failed|Testing failed|failed to launch|Failed to install or launch|\*\* [A-Z ]+ (SUCCEEDED|FAILED) \*\*|Executed [0-9]+ tests?|✘|Test run with|Failing tests:" "$1" \
            | grep -vE "SimServiceContext|SimDiskImageManager|OS_xpc_error|IDESimulatorAvailability" | awk '!seen[$0]++' | tail -n 80
          if [ "$2" -ne 0 ]; then echo "… the log's last lines:"; tail -n 20 "$1"; fi
          echo "Full log: $1"
        }
        xcode() { local log="$1"; shift; "$xcodebuild" "$kind" "$container" -scheme "$scheme" "${options[@]}" "$@" >"$log" 2>&1; }
        # Waits for a lock folder; one whose holder is gone is taken over.
        lock() {
          mkdir -p "$(dirname "$1")" || exit 1
          until mkdir "$1" 2>/dev/null; do
            holder="$(cat "$1/pid" 2>/dev/null)"
            if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then rm -rf "$1"; fi
            sleep 1
          done
          echo $$ > "$1/pid"
        }
        logname() { printf '%s' "$derived/$1-$scheme" | tr -c 'A-Za-z0-9._/-' '_'; printf '.log'; }

        case "$action" in
          build|test)
            # Inside another sandbox (Codex's) tests can't start: neither simulators nor the Mac's test runner are
            # reachable. Build the app and its tests, so what doesn't compile shows now; the host runs them.
            if [ "$action" = test ] && [ -n "$nested" ]; then
              echo "Tests can't run inside this sandbox, so this builds the app and its tests without running them. The host runs the tests after you finish."
              action=build-for-testing
            fi
            case "$arg" in
              macos)
                # A macOS app's tests: Xcode starts their runner through launchd, outside any sandbox, and inside one it
                # never connects. Platform runs this check outside its sandbox unless told otherwise.
                if [ "$action" = test ] && [ -n "$checking" ]; then
                  echo "A macOS app's tests can't run inside Platform's sandbox: Xcode starts their test runner through launchd."
                  echo "Set this check's sandbox to Off in Settings › Commands (the default for it) to run them."
                  exit 1
                fi
                destination="platform=macOS" ;;
              ios)
                if [ "$action" = test ]; then
                  listed="$(xcrun simctl list devices available 2>&1)" || {
                    echo "Couldn't reach the iOS simulators:"; printf '%s\n' "$listed" | grep -iE "error|unable" | head -n 3; exit 1; }
                  # An iPhone simulator that is already running, else one of the newest iOS. One test run at a time on
                  # it (another worktree's would replace the app), and one this started is shut down again.
                  iphones="$(printf '%s\n' "$listed" | awk '/^-- iOS /{ios=1; next} /^-- /{ios=0} ios && /iPhone/')"
                  udid="$(printf '%s\n' "$iphones" | grep '(Booted)' | grep -oE "$uuid" | tail -n 1)"
                  [ -n "$udid" ] || udid="$(printf '%s\n' "$iphones" | grep -oE "$uuid" | tail -n 1)"
                  [ -n "$udid" ] || { echo "No iPhone simulator is installed (Xcode → Settings → Components)."; exit 1; }
                  destination="platform=iOS Simulator,id=$udid"
                  held="$base/locks/$udid"
                  lock "$held"
                  running="$(xcrun simctl list devices 2>/dev/null | grep "$udid" | grep -c '(Booted)')"
                  trap '[ "$running" = 0 ] && xcrun simctl shutdown "$udid" >/dev/null 2>&1; rm -rf "$held"' EXIT
                  # Booted and settled first: an app launched while it is still starting up often fails to start.
                  xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1
                else
                  destination="generic/platform=iOS Simulator"
                fi ;;
              *) usage; exit 2 ;;
            esac
            log="$(logname "$action")"
            # Diagnostics after a failure are a sysdiagnose of the simulator, which can wait out a 10-minute timeout.
            testing=()
            [ "$action" = test ] && testing=(-collect-test-diagnostics never)
            xcode "$log" -destination "$destination" "${testing[@]}" "${settings[@]}" "$action"
            code=$?
            # A simulator that couldn't start the app isn't a failing test: once more.
            if [ $code -ne 0 ] && [ "$action" = test ] && grep -qE "Failed to install or launch the test runner|Simulator device failed to launch" "$log"; then
              echo "The simulator couldn't start the app; trying once more."
              xcode "$log" -destination "$destination" "${testing[@]}" "${settings[@]}" "$action"
              code=$?
            fi
            show "$log" $code; exit $code ;;
          resolve)
            log="$(logname resolve)"
            xcode "$log" -resolvePackageDependencies
            code=$?; show "$log" $code; exit $code ;;
          shots)
            out="$arg"
            [ -n "$out" ] || { usage; exit 2; }
            mkdir -p "$out" || exit 1
            log="$(logname shots-build)"
            xcode "$log" -destination "generic/platform=iOS Simulator" "${settings[@]}" build || { show "$log" 1; exit 1; }
            products="$derived/Build/Products/Debug-iphonesimulator"
            app="$products/$scheme.app"
            [ -d "$app" ] || app="$(ls -dt "$products"/*.app 2>/dev/null | grep -v -- '-Runner.app$' | head -n 1)"
            [ -n "$app" ] && [ -d "$app" ] || { echo "The build made no iOS app to look at."; exit 1; }
            bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist" 2>/dev/null)"
            [ -n "$bundle" ] || { echo "$app has no bundle identifier."; exit 1; }
            # Platform's own simulators, in their own device set: never one of yours in Xcode.
            set="$base/simulators"
            mkdir -p "$set" || exit 1
            held="$set/.lock"
            lock "$held"
            device=""
            trap '[ -n "$device" ] && xcrun simctl --set "$set" shutdown "$device" >/dev/null 2>&1; rm -rf "$held"' EXIT
            sim() { xcrun simctl --set "$set" "$@"; }
            device="$(sim list devices 2>/dev/null | grep 'Platform iPhone' | grep -oE "$uuid" | head -n 1)"
            if [ -z "$device" ]; then
              runtime="$(xcrun simctl list runtimes available 2>/dev/null | grep -E '^iOS ' | tail -n 1 | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+')"
              type="$(xcrun simctl list devicetypes 2>/dev/null | grep -E '^iPhone [0-9]+ Pro \(' | tail -n 1 | grep -oE 'com\.apple\.CoreSimulator\.SimDeviceType\.[A-Za-z0-9.-]+')"
              [ -n "$type" ] || type="$(xcrun simctl list devicetypes 2>/dev/null | grep -E '^iPhone' | tail -n 1 | grep -oE 'com\.apple\.CoreSimulator\.SimDeviceType\.[A-Za-z0-9.-]+')"
              if [ -z "$runtime" ] || [ -z "$type" ]; then echo "No iOS simulator runtime is installed (Xcode → Settings → Components)."; exit 1; fi
              device="$(sim create "Platform iPhone" "$type" "$runtime")" || { echo "Couldn't create a simulator."; exit 1; }
            fi
            sim bootstatus "$device" -b >/dev/null 2>&1 || { echo "The simulator didn't start."; exit 1; }
            sim ui "$device" appearance light >/dev/null 2>&1
            sim install "$device" "$app" || { echo "Couldn't install $app on the simulator."; exit 1; }
            sim launch "$device" "$bundle" >/dev/null || { echo "$bundle didn't launch."; exit 1; }
            sleep 4
            sim io "$device" screenshot "$out/launch.png" >/dev/null 2>&1 || { echo "Couldn't take the picture."; exit 1; }
            shots="$out/launch.png"
            if sim ui "$device" appearance dark >/dev/null 2>&1; then
              sleep 2
              if sim io "$device" screenshot "$out/launch-dark.png" >/dev/null 2>&1; then
                # An app that always draws itself dark (or light) looks the same: one picture is enough.
                if cmp -s "$out/launch.png" "$out/launch-dark.png"; then rm -f "$out/launch-dark.png"; shots="$shots (the same in dark mode)"
                else shots="$shots and $out/launch-dark.png (dark mode)"; fi
              fi
            fi
            sim terminate "$device" "$bundle" >/dev/null 2>&1
            echo "Pictures of $bundle as it opens on an iPhone simulator: $shots"
            ;;
          *) usage; exit 2 ;;
        esac

        """#
    }
}

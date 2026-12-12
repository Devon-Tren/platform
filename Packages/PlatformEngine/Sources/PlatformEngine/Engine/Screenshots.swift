import Foundation
import PlatformKit

/// How Platform takes pictures of a repository's interface without anyone configuring it.
///
/// - A repository can ship its own hook (`scripts/screenshots.sh <folder>` and the like, or a `screenshots` npm
///   script): Platform runs it. That is how native apps (SwiftUI, AppKit) are covered: the app renders its own
///   screens in a debug build, which no tool outside it can do without taking over the screen.
/// - A web project, at the top of the repository or one or two folders down, gets Platform's own helper
///   (`web-screens.sh`, kept in Platform's support folder where no agent can write): it starts the dev server in the
///   front end's folder on a free port, waits for it, and saves a desktop and a phone-sized picture of each page with
///   a headless browser already on this Mac. Nothing is downloaded: the front end's dependencies come from the
///   project's setup commands (`CommandDetector` gives a front end in a subfolder its own install).
/// - An iOS app in an Xcode project gets Platform's Xcode helper (`xcode.sh shots`): it builds the app for the
///   simulator, installs it on a simulator of Platform's own and takes a picture of it as it opens, in light and dark
///   mode. A macOS app needs a hook: a picture of its window would need the Screen Recording permission.
/// - Anything else can ask an agent to add a hook (`ScreenshotHook.planRequest` in PlatformKit), through an
///   ordinary plan; `Engine.adoptScreenshotCommand` picks it up once it merges, as it does a front end or a hook a
///   task adds for its own reasons.
public enum Screenshots {
    /// Hook scripts a repository can provide, in the order Platform looks for them.
    public static let hookPaths = [".platform/screenshots.sh", ".platform/screenshots", "scripts/screenshots.sh", "scripts/screenshots"]

    /// What Platform found to take screenshots with, and why.
    public struct Found: Sendable, Equatable {
        public enum Kind: String, Sendable { case hook, script, web, site, xcode }
        public var kind: Kind
        /// The repository file that made Platform choose it: the hook, the package.json, the index.html.
        public var source: String
        /// The front end's folder inside the repository, when it isn't at the top.
        public var folder: String?
        public var command: CommandSpec

        /// Whether `source` as it was at an earlier commit (nil: it didn't exist) already made this choice, so a
        /// task that merely kept it didn't bring it in.
        func alreadyThere(before: String?) -> Bool {
            guard let before else { return false }
            switch kind {
            case .hook, .site, .xcode: return true
            case .script: return Screenshots.screenshotScript(Screenshots.parse(before)) != nil
            case .web: return Screenshots.parse(before).map(Screenshots.isServedFrontEnd) == true
            }
        }
    }

    /// The screenshot command for a repository, or nil. `helper` is Platform's web helper when a browser exists;
    /// `xcodeHelper` its Xcode helper when Xcode's tools do.
    public static func detect(root: URL, executables: [String: String], helper: URL?, xcodeHelper: URL? = nil) -> CommandSpec? {
        find(root: root, executables: executables, helper: helper, xcodeHelper: xcodeHelper)?.command
    }

    /// In order: the repository's own hook, a screenshots script in its package.json, its web front end (at the top,
    /// then one or two folders down: `web/`, `apps/web/`, a Python service's `simulator-ui/`), an iOS app in its Xcode
    /// project, then a static site (at the top, then in a front-end folder).
    public static func find(root: URL, executables: [String: String], helper: URL?, xcodeHelper: URL? = nil) -> Found? {
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }

        if let hook = hookPaths.first(where: exists) {
            return Found(kind: .hook, source: hook, folder: nil,
                         command: CommandSpec(id: "screens", executable: "/bin/bash", arguments: [hook, "{out}"], timeoutSeconds: 900))
        }
        let package = packageJSON(root)
        if let name = screenshotScript(package), let manager = packageManager(root, executables) {
            return Found(kind: .script, source: "package.json", folder: nil,
                         command: CommandSpec(id: "screens", executable: manager, arguments: ["run", name, "--", "{out}"], timeoutSeconds: 900))
        }
        func helped(_ kind: Found.Kind, _ source: String, in folder: String?, timeout: Int) -> Found? {
            guard let helper else { return nil }
            let arguments = [helper.path, "{out}"] + (folder.map { ["--in", $0] } ?? [])
            return Found(kind: kind, source: source, folder: folder,
                         command: CommandSpec(id: "screens", executable: "/bin/bash", arguments: arguments, timeoutSeconds: timeout))
        }
        let folders = helper == nil ? [] : nestedFolders(root)
        if let package, isServedFrontEnd(package), let found = helped(.web, "package.json", in: nil, timeout: 300) { return found }
        if let folder = folders.first(where: { packageJSON(root.appendingPathComponent($0)).map(isServedFrontEnd) == true }) {
            return helped(.web, folder + "/package.json", in: folder, timeout: 300)
        }
        if let xcodeHelper, let project = XcodeProject.find(root: root),
           let command = XcodeHelper.screenshotCommand(helper: xcodeHelper, project: project) {
            return Found(kind: .xcode, source: project.marker, folder: nil, command: command)
        }
        guard helper != nil else { return nil }
        // A static site. A package.json beside an index.html means the page is built (Vite's index.html shows nothing
        // without its dev server), so only folders without one.
        if package == nil, let page = staticRoots.map({ $0.isEmpty ? "index.html" : $0 + "/index.html" }).first(where: exists) {
            return helped(.site, page, in: nil, timeout: 120)
        }
        if let folder = folders.first(where: { looksLikeFrontEnd($0) && exists($0 + "/index.html") && !exists($0 + "/package.json") }) {
            return helped(.site, folder + "/index.html", in: folder, timeout: 120)
        }
        return nil
    }

    /// The best subfolder holding a web front end with something that serves it, or nil.
    static func nestedFrontEnd(root: URL) -> String? {
        nestedFolders(root).first { packageJSON(root.appendingPathComponent($0)).map(isServedFrontEnd) == true }
    }

    static let staticRoots = ["", "public", "docs", "site", "www"]

    /// Folders that hold build output, dependencies, environments, reports or tests rather than an app.
    static let skippedFolders: Set<String> = [
        "node_modules", "bower_components", "build", "dist", "out", "target", "vendor", "pods", "deriveddata", "carthage",
        "coverage", "htmlcov", "venv", "env", "__pycache__", "tmp", "temp", "test", "tests", "__tests__", "fixtures",
        "examples", "example", "spec", "e2e", "bin", "obj", "storybook-static",
    ]
    /// Folder names a front end usually has, best first.
    static let frontEndNames = ["web", "frontend", "front-end", "client", "app", "webapp", "web-app", "ui", "site", "www", "dashboard"]
    /// Monorepo folders that hold libraries; an app under `apps/` is the better guess.
    static let libraryParents: Set<String> = ["packages", "libs", "lib", "shared", "common", "modules"]

    /// Folders one and two levels down where a front end could live, best guess first: not under a library folder,
    /// then by name (`web`, `frontend`, `client`…, then names with such a word like `simulator-ui`), then nearer the
    /// top, then alphabetically.
    static func nestedFolders(_ root: URL) -> [String] {
        func children(_ path: String) -> [String] {
            let url = path.isEmpty ? root : root.appendingPathComponent(path)
            let entries = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                                          options: [.skipsHiddenFiles])) ?? []
            return entries.filter { entry in
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return values?.isDirectory == true && values?.isSymbolicLink != true
                    && !skippedFolders.contains(entry.lastPathComponent.lowercased())
            }.map { path.isEmpty ? $0.lastPathComponent : path + "/" + $0.lastPathComponent }
        }
        let folders = children("").flatMap { [$0] + children($0) }
        func rank(_ path: String) -> (Int, Int, Int, String) {
            let parts = path.split(separator: "/").map { $0.lowercased() }
            let library = parts.count > 1 && libraryParents.contains(parts[0]) ? 1 : 0
            let name = frontEndNames.firstIndex(of: parts[parts.count - 1])
                ?? (looksLikeFrontEnd(path) ? frontEndNames.count : frontEndNames.count + 1)
            return (library, name, parts.count, path)
        }
        return folders.sorted { rank($0) < rank($1) }
    }

    /// Whether a folder's name says it holds a front end: `web`, `simulator-ui`, `admin_frontend` (whole words only,
    /// so `build` and `guide` don't count).
    static func looksLikeFrontEnd(_ path: String) -> Bool {
        let name = (path.split(separator: "/").last.map(String.init) ?? path).lowercased()
        let words = Set(name.split(whereSeparator: { "-_. ".contains($0) }).map(String.init))
        return frontEndNames.contains(name)
            || !words.isDisjoint(with: ["web", "ui", "frontend", "front", "client", "app", "webapp", "site", "www", "dashboard"])
    }

    static let frontEndPackages: Set<String> = [
        "react", "react-dom", "vue", "svelte", "@sveltejs/kit", "next", "nuxt", "vite", "astro", "solid-js", "preact",
        "@angular/core", "lit", "parcel", "webpack-dev-server", "@remix-run/react", "gatsby", "ember-source", "alpinejs",
        "@builder.io/qwik", "react-scripts", "expo", "htmx.org",
    ]

    static func isFrontEnd(_ package: [String: Any]) -> Bool {
        let names = ["dependencies", "devDependencies"].flatMap { (package[$0] as? [String: Any])?.keys.map { $0 } ?? [] }
        return names.contains(where: frontEndPackages.contains)
    }

    /// A front end with a script that serves it (dev, start, serve or preview).
    static func isServedFrontEnd(_ package: [String: Any]) -> Bool {
        let scripts = package["scripts"] as? [String: Any] ?? [:]
        return ["dev", "start", "serve", "preview"].contains(where: { scripts[$0] != nil }) && isFrontEnd(package)
    }

    static func hasDependencies(_ package: [String: Any]) -> Bool {
        ["dependencies", "devDependencies"].contains { !((package[$0] as? [String: Any]) ?? [:]).isEmpty }
    }

    static func screenshotScript(_ package: [String: Any]?) -> String? {
        let scripts = package?["scripts"] as? [String: Any] ?? [:]
        return ["screenshots", "screenshot"].first(where: { scripts[$0] != nil })
    }

    static func packageJSON(_ root: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("package.json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func parse(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    static func packageManager(_ root: URL, _ executables: [String: String]) -> String? {
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) }
        let name = exists("pnpm-lock.yaml") ? "pnpm" : exists("yarn.lock") ? "yarn" : exists("bun.lockb") || exists("bun.lock") ? "bun" : "npm"
        return executables[name]
    }

    // MARK: - Browser

    /// Browsers that can take screenshots headless, in the order the helper tries them: Playwright's headless shell
    /// (made for this), then Chrome-family browsers already installed.
    static func browserCandidates(home: String) -> [String] {
        var candidates: [String] = []
        let playwright = home + "/Library/Caches/ms-playwright"
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: playwright)) ?? []).sorted { a, b in
            a.compare(b, options: .numeric) == .orderedDescending
        }
        for folder in folders where folder.hasPrefix("chromium_headless_shell-") {
            for arch in ["arm64", "x64"] {
                candidates.append("\(playwright)/\(folder)/chrome-headless-shell-mac-\(arch)/chrome-headless-shell")
            }
        }
        candidates += [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            home + "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Chromium.app/Contents/MacOS/Chromium",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
            "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
        ]
        for folder in folders where folder.hasPrefix("chromium-") {
            for arch in ["chrome-mac-arm64", "chrome-mac"] {
                candidates.append("\(playwright)/\(folder)/\(arch)/Chromium.app/Contents/MacOS/Chromium")
            }
        }
        return candidates
    }

    public static func browser(home: String = NSHomeDirectory()) -> String? {
        browserCandidates(home: home).first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: - The web helper

    /// Writes the web helper and its browser driver into Platform's support folder (refreshing older copies) and
    /// returns the helper, or nil when no browser on this Mac can take the pictures.
    @discardableResult
    public static func installWebHelper(supportDirectory: URL, home: String = NSHomeDirectory()) -> URL? {
        guard browser(home: home) != nil else { return nil }
        let url = supportDirectory.appendingPathComponent("tools/web-screens.sh")
        for (file, text, mode) in [(url, webHelperScript, 0o755), (url.deletingLastPathComponent().appendingPathComponent(driverName), webDriveScript, 0o644)] {
            if (try? String(contentsOf: file, encoding: .utf8)) != text {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard (try? Data(text.utf8).write(to: file, options: .atomic)) != nil else { return nil }
            }
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        return url
    }

    static let driverName = "web-drive.mjs"

    /// Whether a screenshot command is Platform's web helper, which can also drive the app (`--drive`).
    public static func isWebHelper(_ command: CommandSpec?) -> Bool {
        guard let command, command.executable == "/bin/bash", let script = command.arguments.first,
              script.hasSuffix("/tools/web-screens.sh") else { return false }
        let driver = (script as NSString).deletingLastPathComponent + "/" + driverName
        return FileManager.default.fileExists(atPath: driver)
    }

    static var webHelperScript: String {
        #"""
        #!/bin/bash
        # Written by Platform: the screenshot command for web projects.
        # Usage: web-screens.sh <folder> [--in <front end folder>] [path ...]
        #        web-screens.sh <folder> [--in <front end folder>] --drive <step> ...
        # Starts the project's dev server on a free port (or opens index.html when there is no server to start),
        # waits until it answers, and saves a desktop and a phone-sized picture of each path (default "/") with a
        # headless browser already on this Mac, using a throwaway profile. Stops the server when done. With --in,
        # the front end lives in that folder of the repository. With --drive, web-drive.mjs beside this script uses
        # the app instead, one step at a time (open, click, type, ...). Downloads nothing: the project's setup
        # commands install its dependencies.
        set -u
        usage="usage: web-screens.sh <folder> [--in <front end folder>] [--drive <step> ... | path ...]"
        out="${1:?$usage}"; shift
        app=""
        if [ "${1:-}" = "--in" ]; then app="${2:?$usage}"; shift 2; fi
        drive=0
        if [ "${1:-}" = "--drive" ]; then drive=1; shift; fi
        paths=("$@"); [ ${#paths[@]} -eq 0 ] && [ $drive -eq 0 ] && paths=("/")
        driver="$(cd "$(dirname "$0")" && pwd)/web-drive.mjs"
        mkdir -p "$out" && out=$(cd "$out" && pwd) || exit 1
        repo=$(pwd)
        if [ -n "$app" ]; then cd "$app" 2>/dev/null || { echo "There's no folder $app in the repository."; exit 1; }; fi
        root=$(pwd)
        log=$(mktemp "${TMPDIR:-/tmp}/platform-web.XXXXXX") || exit 1
        profile=$(mktemp -d "${TMPDIR:-/tmp}/platform-browser.XXXXXX") || exit 1
        server=""
        # The server stays in this run's process group (no job control), so whatever runs this still ends it if
        # this script is killed outright; normally it is stopped here, children first.
        descendants() { local child; for child in $(/usr/bin/pgrep -P "$1"); do descendants "$child"; echo "$child"; done; }
        cleanup() {
          if [ -n "$server" ]; then
            local tree; tree="$(descendants "$server") $server"
            kill -TERM $tree 2>/dev/null
            for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 $tree 2>/dev/null || break; sleep 0.3; done
            kill -KILL $tree 2>/dev/null
          fi
          rm -rf "$profile" "$log"
        }
        trap cleanup EXIT
        trap 'exit 143' TERM INT HUP
        trap 'exit 142' ALRM

        shopt -s nullglob
        browser=""
        shells=("$HOME"/Library/Caches/ms-playwright/chromium_headless_shell-*/chrome-headless-shell-mac-*/chrome-headless-shell)
        # (macOS's bash 3.2 calls an empty array unbound under set -u, hence the + form.)
        for candidate in ${shells[@]+"${shells[@]}"} \
          "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
          "$HOME/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
          "/Applications/Chromium.app/Contents/MacOS/Chromium" \
          "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" \
          "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser" \
          "$HOME"/Library/Caches/ms-playwright/chromium-*/chrome-mac*/Chromium.app/Contents/MacOS/Chromium; do
          if [ -x "$candidate" ]; then browser=$candidate; break; fi
        done
        shopt -u nullglob
        if [ -z "$browser" ]; then echo "No browser that can take screenshots headless (Chrome, Chromium, Edge or Brave)."; exit 1; fi

        tail_log() { /usr/bin/perl -pe 's/\e\[[0-9;?]*[ -\/]*[@-~]//g' "$log" | tail -n "${1:-25}"; }
        answers() { /usr/bin/curl -s -o /dev/null -m 5 "$1"; }

        # What serves the pages: the dev server, or the files themselves.
        script=""
        if [ -f package.json ]; then
          script=$(node -e 'const s=(require("./package.json").scripts)||{};for(const n of ["dev","start","serve","preview"])if(s[n]){console.log(n);break}' 2>/dev/null)
          if [ -z "$script" ]; then
            for name in dev start serve preview; do
              if /usr/bin/grep -Eq "\"$name\"[[:space:]]*:" package.json; then script=$name; break; fi
            done
          fi
        fi
        base=""
        if [ -n "$script" ]; then
          # The lockfile says which package manager; in a workspace it sits in a folder above the front end.
          lockdir=""
          dir=$root
          while :; do
            for lock in pnpm-lock.yaml yarn.lock bun.lockb bun.lock package-lock.json npm-shrinkwrap.json; do
              if [ -f "$dir/$lock" ]; then lockdir=$dir; break 2; fi
            done
            if [ "$dir" = "$repo" ] || [ "$dir" = / ]; then break; fi
            dir=$(dirname "$dir")
          done
          manager=npm
          if [ -n "$lockdir" ]; then
            [ -f "$lockdir/pnpm-lock.yaml" ] && manager=pnpm
            [ -f "$lockdir/yarn.lock" ] && manager=yarn
            { [ -f "$lockdir/bun.lockb" ] || [ -f "$lockdir/bun.lock" ]; } && manager=bun
          fi
          if [ ! -d node_modules ] && { [ -z "$lockdir" ] || [ ! -d "$lockdir/node_modules" ]; } \
             && /usr/bin/perl -0ne 'exit(/"(?:dev)?[dD]ependencies"\s*:\s*\{\s*"/ ? 0 : 1)' package.json; then
            echo "The front end's dependencies aren't installed here (no node_modules in ${app:-the repository})."
            echo "Setup commands install them in each task's worktree: Settings → Commands → Detect from repository adds one."
            exit 1
          fi
          port=""
          for _ in $(seq 1 60); do
            candidate=$((4300 + RANDOM % 1600))
            # Chrome refuses to load 5060 and 5061 (SIP), the only ports it blocks in this range.
            case "$candidate" in 5060|5061) continue ;; esac
            if ! (exec 3<>"/dev/tcp/127.0.0.1/$candidate") 2>/dev/null; then port=$candidate; break; fi
          done
          [ -z "$port" ] && { echo "No free port for the dev server."; exit 1; }
          echo "Starting the dev server${app:+ in $app}: $manager run $script (PORT=$port)"
          PORT=$port HOST=127.0.0.1 BROWSER=none NO_COLOR=1 FORCE_COLOR=0 CI=1 "$manager" run "$script" </dev/null >"$log" 2>&1 &
          server=$!
          for _ in $(seq 1 240); do
            if ! kill -0 "$server" 2>/dev/null; then echo "The dev server stopped before it answered:"; tail_log; exit 1; fi
            found=$(/usr/bin/perl -pe 's/\e\[[0-9;?]*[ -\/]*[@-~]//g' "$log" \
              | /usr/bin/grep -Eo 'https?://(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]|\[::\]):[0-9]+' | head -n 1)
            [ -z "$found" ] && (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && found="http://127.0.0.1:$port"
            if [ -n "$found" ]; then
              found=${found/0.0.0.0/127.0.0.1}; found=${found/\[::\]/127.0.0.1}
              if answers "$found/"; then base=$found; break; fi
            fi
            sleep 0.5
          done
          [ -z "$base" ] && { echo "The dev server didn't answer within 2 minutes:"; tail_log; exit 1; }
          echo "Serving at $base"
        else
          for folder in "" public docs site www; do
            if [ -f "$root/${folder:+$folder/}index.html" ]; then base="file://$root${folder:+/$folder}"; break; fi
          done
          [ -z "$base" ] && { echo "Nothing to look at: no dev, start, serve or preview script, and no index.html."; exit 1; }
          echo "Opening the files at $base"
        fi

        if [ $drive -eq 1 ]; then
          # Node 22 has the WebSocket the driver talks to the browser with.
          if ! node -e 'process.exit(typeof WebSocket === "function" ? 0 : 1)' 2>/dev/null; then
            echo "Using the app needs Node.js 22 or later on the repository's PATH (Settings → Commands)."; exit 1
          fi
          [ -f "$driver" ] || { echo "Platform's browser driver is missing ($driver)."; exit 1; }
          outer=(); [ "${PLATFORM_OUTER_SANDBOX:-}" = 1 ] && outer=(--outer-sandbox)
          echo
          /usr/bin/perl -e 'alarm shift @ARGV; exec @ARGV' 240 node "$driver" ${outer[@]+"${outer[@]}"} --browser "$browser" \
            --profile "$profile" --base "$base" --files "$repo" --out "$out" -- ${paths[@]+"${paths[@]}"}
          code=$?
          [ $code -eq 142 ] && echo "The steps didn't finish within 4 minutes."
          if [ $code -ne 0 ] && [ -n "$server" ] && [ -s "$log" ]; then echo; echo "The dev server's last lines:"; tail_log 20; fi
          exit $code
        fi

        shoot() {   # <file> <width> <height> <url>
          local flags=(--hide-scrollbars --mute-audio --no-first-run --no-default-browser-check --disable-gpu
                       --use-mock-keychain --password-store=basic --disable-background-networking --disable-component-update
                       --disable-sync --disable-extensions --disable-default-apps --no-pings --metrics-recording-only
                       --user-data-dir="$profile" --window-size="$2,$3" --virtual-time-budget=6000 --screenshot="$1")
          case "$browser" in *chrome-headless-shell) ;; *) flags=(--headless=new "${flags[@]}") ;; esac
          # Inside Platform's sandbox, which confines the whole browser, Chrome can't start its own.
          [ "${PLATFORM_OUTER_SANDBOX:-}" = 1 ] && flags=(--no-sandbox "${flags[@]}")
          /usr/bin/perl -e 'alarm shift @ARGV; exec @ARGV' 60 "$browser" "${flags[@]}" "$4" >>"$log" 2>&1
          [ -s "$1" ]
        }

        failed=0
        for path in "${paths[@]}"; do
          case "$path" in /*) ;; *) path="/$path" ;; esac
          name=$(printf '%s' "$path" | /usr/bin/sed -E 's#[^A-Za-z0-9]+#-#g; s#^-+##; s#-+$##')
          [ -z "$name" ] && name=home
          url="$base$path"
          [ "${base#file://}" != "$base" ] && [ "$path" = "/" ] && url="$base/index.html"
          if shoot "$out/$name.png" 1440 900 "$url" && shoot "$out/$name-phone.png" 390 844 "$url"; then
            echo "$name: $url"
          else
            echo "Couldn't take a picture of $url:"; tail_log 15; failed=1
          fi
        done
        exit $failed

        """#
    }
}

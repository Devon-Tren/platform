import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

extension Engine {
    /// Points the engine at a stand-in for a CLI, as if the login shell had found it there.
    func useExecutable(_ name: String, at path: String) { generalExecutables[name] = path }
}

/// GitHub through the GitHub CLI: signing in, listing repositories and cloning one, against a stand-in `gh` so no
/// real account or network is touched.
@Suite(.timeLimit(.minutes(2)))
struct GitHubTests {
    @Test func repositoryNamesComeFromWhatPeopleTypeOrPaste() {
        #expect(GitHubRepository.fullName(from: "octo-dev/orbit") == "octo-dev/orbit")
        #expect(GitHubRepository.fullName(from: " https://github.com/octo-dev/orbit ") == "octo-dev/orbit")
        #expect(GitHubRepository.fullName(from: "https://github.com/octo-dev/orbit/tree/main/src") == "octo-dev/orbit")
        #expect(GitHubRepository.fullName(from: "git@github.com:octo-dev/orbit.git") == "octo-dev/orbit")
        #expect(GitHubRepository.fullName(from: "github.com/octo-dev/orbit.js") == "octo-dev/orbit.js")
        #expect(GitHubRepository.fullName(from: "orbit") == nil)
        #expect(GitHubRepository.fullName(from: "https://gitlab.com/octo-dev/orbit") == nil)
        // Nothing that could pass for an option, or climb out of the folder it is cloned into.
        #expect(!GitHubRepository.isValidFullName("--upload-pack=touch/x"))
        #expect(!GitHubRepository.isValidFullName("../orbit"))
        #expect(!GitHubRepository.isValidFullName("octo/../x"))
        #expect(!GitHubRepository.isValidFullName("octo/he lios"))
        #expect(GitHubCloneRequest(fullName: "octo-dev/orbit", parentFolder: "/tmp/code").destination == "/tmp/code/orbit")
        #expect(GitHubCloneRequest(fullName: "octo-dev/orbit", parentFolder: "/tmp/code", folderName: " glasses ").destination == "/tmp/code/glasses")
    }

    @Test func theSignInCodeAndPageAreReadFromWhatTheCLIPrints() {
        #expect(GitHubCLI.signInPrompt("! First copy your one-time code: 4F2A-9B1C").code == "4F2A-9B1C")
        #expect(GitHubCLI.signInPrompt("Open this URL to continue in your web browser: https://github.com/login/device").url
                == "https://github.com/login/device")
        let nothing = GitHubCLI.signInPrompt("✓ Authentication complete.")
        #expect(nothing.code == nil && nothing.url == nil)
        #expect(GitHubCLI.problem("remote: Repository not found.\nfatal: repository 'https://me:secret@github.com/a/b.git/' not found", fallback: "x")
                == "fatal: repository 'https://github.com/a/b.git/' not found")
    }

    @Test func signingInListingAndCloningGoThroughTheGitHubCLI() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("github-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let clones = base.appendingPathComponent("code")
        try FileManager.default.createDirectory(at: clones, withIntermediateDirectories: true)
        let gh = try FakeGitHubCLI(in: base)

        let engine = Engine(supportDirectory: base.appendingPathComponent("support"))
        await engine.openGeneral()
        await engine.useExecutable("gh", at: gh.path)

        await engine.loadGitHub()
        try await until { await !engine.gitHub.loading }
        #expect(await engine.gitHub.state == .signedOut)

        try await engine.connectGitHub()
        try await until { await engine.gitHub.signInCode != nil }
        #expect(await engine.gitHub.signInCode == "AB12-CD34")
        #expect(await engine.gitHub.verificationURL == "https://github.com/login/device")
        try await until {
            let account = await engine.gitHub
            return account.state == .signedIn && !account.loading
        }
        let account = await engine.gitHub
        #expect(account.login == "octo-dev" && !account.signingIn && account.signInCode == nil)
        #expect(account.repositories.map(\.fullName) == ["octo-dev/orbit", "octo-org/notes"])   // newest push first
        #expect(account.repositories.first?.isPrivate == true && account.repositories.first?.summary == "Smart glasses")
        #expect(gh.calls().contains("auth setup-git --hostname github.com"))

        try await engine.cloneGitHubRepository(GitHubCloneRequest(fullName: "octo-dev/orbit", parentFolder: clones.path))
        try await until { await engine.gitHub.cloning == nil }
        #expect(await engine.gitHub.problem == nil)
        let destination = clones.appendingPathComponent("orbit").resolvingSymlinksInPath().path
        let opened = await engine.project?.repositoryRoot
        #expect(opened.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == destination)
        #expect(gh.calls().contains("repo clone octo-dev/orbit \(clones.appendingPathComponent("orbit").path)"))

        // The same folder again, or a name that isn't a repository, never reaches gh.
        await #expect(throws: EngineError.self) {
            try await engine.cloneGitHubRepository(GitHubCloneRequest(fullName: "octo-dev/orbit", parentFolder: clones.path))
        }
        await #expect(throws: EngineError.self) {
            try await engine.cloneGitHubRepository(GitHubCloneRequest(fullName: "--upload-pack=touch/x", parentFolder: clones.path))
        }
        #expect(gh.calls().filter { $0.hasPrefix("repo clone") }.count == 1)

        // gh gets the allowlisted environment plus its no-prompt switches: no tokens or API keys from the app.
        let allowed: Set<String> = Set(ShellEnvironment.passthroughVariables + ["PATH", "GH_PROMPT_DISABLED", "GH_NO_UPDATE_NOTIFIER",
                                                                               "GH_NO_EXTENSION_UPDATE_NOTIFIER", "NO_COLOR",
                                                                               "GIT_TERMINAL_PROMPT", "SSH_AUTH_SOCK", "GIT_SSH_COMMAND",
                                                                               "PWD", "SHLVL", "_", "OLDPWD"])
        let seen = gh.environmentNames()
        #expect(!seen.isEmpty && seen.isSubset(of: allowed), "unexpected: \(seen.subtracting(allowed).sorted())")
    }

    private func until(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out waiting")
    }
}

/// A `gh` that answers like the real one: signed out until `auth login` runs, two repositories, and clones that
/// make a small repository. It records each call and the names (never values) of its environment.
private struct FakeGitHubCLI {
    let path: String
    let log: String
    let names: String

    init(in base: URL) throws {
        let bin = base.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        path = bin.appendingPathComponent("gh").path
        log = base.appendingPathComponent("gh-calls.txt").path
        names = base.appendingPathComponent("gh-env.txt").path
        let marker = base.appendingPathComponent("signed-in").path
        let repos = #"[{"full_name":"octo-org/notes","private":false,"fork":true,"archived":false,"language":"Markdown","default_branch":"main","pushed_at":"2026-11-02T10:00:00Z","html_url":"https://github.com/octo-org/notes","description":null},{"full_name":"octo-dev/orbit","private":true,"fork":false,"archived":false,"language":"Swift","default_branch":"main","pushed_at":"2026-12-01T10:00:00Z","html_url":"https://github.com/octo-dev/orbit","description":" Smart glasses "}]"#
        let script = """
        #!/bin/bash
        echo "$*" >> '\(log)'
        env | cut -d= -f1 >> '\(names)'
        case "$1 $2" in
          "api user")
            if [ -f '\(marker)' ]; then echo octo-dev; exit 0; fi
            echo "To get started with GitHub CLI, please run:  gh auth login" >&2; exit 4 ;;
          "api user/repos"*)
            echo '\(repos)'; exit 0 ;;
          "auth login")
            echo "! First copy your one-time code: AB12-CD34" >&2
            echo "Open this URL to continue in your web browser: https://github.com/login/device" >&2
            sleep 1; touch '\(marker)'; echo "✓ Logged in as octo-dev" >&2; exit 0 ;;
          "auth setup-git")
            exit 0 ;;
          "repo clone")
            /usr/bin/git init -q -b main "$4" && cd "$4" && echo "# orbit" > README.md && /usr/bin/git add README.md \\
              && /usr/bin/git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q -m init && exit 0
            exit 1 ;;
        esac
        echo "unknown command" >&2; exit 1
        """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func calls() -> [String] {
        ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func environmentNames() -> Set<String> {
        Set(((try? String(contentsOfFile: names, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
    }
}

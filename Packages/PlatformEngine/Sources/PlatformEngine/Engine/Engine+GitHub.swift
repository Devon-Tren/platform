import Foundation
import PlatformKit

/// GitHub in the import sheet: the account the GitHub CLI is signed in to, its repositories, signing in, and cloning
/// one to open it as Platform's repository. Only ever started by the user.
extension Engine {
    func gitHubCLI() -> GitHubCLI? {
        let path = project?.config.childPATH ?? generalPATH ?? ShellEnvironment.systemPATH
        let known = (project?.config.executables["gh"] ?? generalExecutables["gh"]).flatMap {
            FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        }
        return (known ?? GitHubCLI.locate(path: path)).map { GitHubCLI(gh: $0, childPATH: path) }
    }

    private func publishGitHub() { emit(.gitHubUpdated(gitHub)) }

    /// Answers at once with what is known, then again once the GitHub CLI has said who is signed in and listed
    /// their repositories.
    func loadGitHub() {
        guard !gitHub.loading else { return publishGitHub() }
        guard let cli = gitHubCLI() else {
            gitHub = GitHubAccount(state: .noCLI)
            return publishGitHub()
        }
        gitHub.loading = true
        gitHub.problem = nil
        publishGitHub()
        Task {
            do {
                let login = try await cli.login()
                let repositories = login == nil ? [] : try await cli.repositories()
                self.gitHubLoaded(login: login, repositories: repositories, problem: nil)
            } catch {
                self.gitHubLoaded(login: nil, repositories: [], problem: "\(error)")
            }
        }
    }

    private func gitHubLoaded(login: String?, repositories: [GitHubRepository], problem: String?) {
        gitHub.loading = false
        gitHub.problem = problem
        if problem == nil {
            gitHub.state = login == nil ? .signedOut : .signedIn
            gitHub.login = login
            gitHub.repositories = repositories
        } else if gitHub.state == .unknown {
            gitHub.state = .signedOut
        }
        publishGitHub()
    }

    /// Signs in with the GitHub CLI in the browser: the user enters the one-time code it prints on github.com.
    func connectGitHub() throws {
        guard let cli = gitHubCLI() else { throw EngineError("Install the GitHub CLI first (brew install gh), then connect.") }
        guard gitHubSignIn == nil else { return publishGitHub() }
        let process = try cli.startSignIn()
        gitHubSignIn = process
        gitHub.signingIn = true
        gitHub.signInCode = nil
        gitHub.verificationURL = nil
        gitHub.problem = nil
        publishGitHub()
        Task {
            do { for try await _ in process.stdoutLines {} } catch {}
        }
        Task {
            var tail: [String] = []
            do {
                for try await line in process.stderrLines {
                    tail = Array((tail + [line]).suffix(6))
                    self.gitHubSignInSaid(line, process)
                }
            } catch {}
            let status = await process.exitStatus()
            await self.gitHubSignInEnded(process, succeeded: status.isCleanSuccess, tail: tail, cli: cli)
        }
    }

    private func gitHubSignInSaid(_ line: String, _ process: Subprocess) {
        guard gitHubSignIn === process else { return }
        let prompt = GitHubCLI.signInPrompt(line)
        var changed = false
        if let code = prompt.code, gitHub.signInCode != code { gitHub.signInCode = code; changed = true }
        if let url = prompt.url, gitHub.verificationURL != url { gitHub.verificationURL = url; changed = true }
        if changed { publishGitHub() }
    }

    private func gitHubSignInEnded(_ process: Subprocess, succeeded: Bool, tail: [String], cli: GitHubCLI) async {
        guard gitHubSignIn === process else { return }   // cancelled
        gitHubSignIn = nil
        gitHub.signingIn = false
        gitHub.signInCode = nil
        gitHub.verificationURL = nil
        if succeeded {
            await cli.setUpGit()
            loadGitHub()
        } else {
            gitHub.problem = GitHubCLI.problem(tail.joined(separator: "\n"), fallback: "Signing in to GitHub didn't finish.")
            publishGitHub()
        }
    }

    func cancelGitHubSignIn() async {
        if let process = gitHubSignIn {
            gitHubSignIn = nil
            await process.terminateGroup(grace: .seconds(2))
        }
        gitHub.signingIn = false
        gitHub.signInCode = nil
        gitHub.verificationURL = nil
        publishGitHub()
    }

    /// Clones into a new folder, then opens it like Open Repository does.
    func cloneGitHubRepository(_ request: GitHubCloneRequest) throws {
        guard !isBusy else { throw EngineError("Wait for the current work to finish before opening another repository.") }
        if let cloning = gitHub.cloning { throw EngineError("Still cloning \(cloning).") }
        guard GitHubRepository.isValidFullName(request.fullName) else { throw EngineError("“\(request.fullName)” isn't a GitHub repository name.") }
        let folderName = (request.destination as NSString).lastPathComponent
        guard !folderName.isEmpty, !folderName.contains("/"), !folderName.hasPrefix(".") else {
            throw EngineError("Pick a folder name without “/” that doesn't start with a dot.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: request.parentFolder, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw EngineError("\((request.parentFolder as NSString).abbreviatingWithTildeInPath) isn't a folder on this Mac.")
        }
        let destination = request.destination
        guard !FileManager.default.fileExists(atPath: destination) else {
            throw EngineError("\((destination as NSString).abbreviatingWithTildeInPath) already exists. Open it, or pick another folder name.")
        }
        let cli = gitHubCLI()
        let git = project?.git ?? GitManager(git: generalExecutables["git"] ?? "/usr/bin/git", childPATH: generalPATH ?? ShellEnvironment.systemPATH)
        gitHub.cloning = request.fullName
        gitHub.problem = nil
        publishGitHub()
        Task {
            do {
                if let cli {
                    try await cli.clone(request.fullName, to: destination)
                } else {
                    // No GitHub CLI: a public repository over HTTPS, or one the user's own git credentials reach.
                    let output = try await git.run(["clone", "--", "https://github.com/\(request.fullName).git", destination],
                                                   in: request.parentFolder, timeout: .seconds(30 * 60), network: true)
                    guard output.succeeded else {
                        throw EngineError(GitHubCLI.problem(output.stderr, fallback: "Couldn't clone \(request.fullName)."))
                    }
                }
            } catch {
                return self.gitHubCloneFinished(path: nil, problem: "\(error)")
            }
            do {
                try await self.openRepository(path: destination)
                self.gitHubCloneFinished(path: destination, problem: nil)
            } catch {
                self.gitHubCloneFinished(path: nil, problem: "Cloned to \((destination as NSString).abbreviatingWithTildeInPath), but couldn't open it: \(error)")
            }
        }
    }

    private func gitHubCloneFinished(path: String?, problem: String?) {
        gitHub.cloning = nil
        gitHub.problem = problem
        publishGitHub()
        if let path { emit(.gitHubCloned(path: path)) }
    }
}

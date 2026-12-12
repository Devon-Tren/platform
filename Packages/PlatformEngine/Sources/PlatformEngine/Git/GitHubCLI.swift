import Foundation
import PlatformKit

/// GitHub through the user's GitHub CLI (`gh`): its sign-in, their repositories, and clones. The token stays with
/// `gh` (in the macOS keychain); Platform never reads it, and nothing here prompts: `gh` and git fail instead.
public struct GitHubCLI: Sendable {
    public let gh: String
    public let environment: [String: String]

    public init(gh: String, childPATH: String, inheriting base: [String: String] = ProcessInfo.processInfo.environment) {
        self.gh = gh
        var environment = ShellEnvironment.childEnvironment(path: childPATH, inheriting: base)
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        environment["NO_COLOR"] = "1"
        // Clones go through git: the same no-prompt rules as fetch, pull and push.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        if let socket = base["SSH_AUTH_SOCK"] { environment["SSH_AUTH_SOCK"] = socket }
        environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        self.environment = environment
    }

    /// `gh` on the user's PATH, or where Homebrew puts it.
    public static func locate(path: String) -> String? {
        let directories = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        return directories.lazy.map { ($0 as NSString).appendingPathComponent("gh") }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static let host = "github.com"

    /// Who is signed in, or nil when no one is.
    public func login() async throws -> String? {
        let output = try await run(["api", "user", "--jq", ".login"], timeout: .seconds(30))
        if output.status.exitCode == 0 {
            return output.stdout.joined().trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        let message = output.stderr.joined(separator: "\n")
        // gh exits 4 when it needs a sign-in.
        if output.status.exitCode == 4 || message.contains("gh auth login") { return nil }
        throw EngineError(Self.problem(message, fallback: "The GitHub CLI couldn't reach GitHub."))
    }

    /// The repositories the user owns, collaborates on or can see through an organisation, newest push first.
    public func repositories(pages: Int = 5) async throws -> [GitHubRepository] {
        var all: [GitHubRepository] = []
        for page in 1...max(1, pages) {
            let output = try await run(["api", "user/repos?per_page=100&sort=pushed&affiliation=owner,collaborator,organization_member&page=\(page)"],
                                       timeout: .seconds(60))
            guard output.status.exitCode == 0 else {
                throw EngineError(Self.problem(output.stderr.joined(separator: "\n"), fallback: "Couldn't list your GitHub repositories."))
            }
            let batch = try Self.decodeRepositories(Data(output.stdout.joined(separator: "\n").utf8))
            all += batch
            if batch.count < 100 { break }
        }
        var seen = Set<String>()
        return all.filter { seen.insert($0.fullName.lowercased()).inserted }
            .sorted { ($0.pushedAt ?? .distantPast) > ($1.pushedAt ?? .distantPast) }
    }

    /// `gh auth login` in the browser. Its output carries the one-time code (see `signInPrompt`); it exits once
    /// the user approves, or fails.
    public func startSignIn() throws -> Subprocess {
        try Subprocess.spawn(SpawnRequest(executable: gh, arguments: ["auth", "login", "--hostname", Self.host, "--web",
                                                                      "--git-protocol", "https"],
                                          cwd: environment["HOME"] ?? NSTemporaryDirectory(), environment: environment,
                                          timeout: .seconds(15 * 60)))
    }

    /// Lets git use this sign-in for github.com, as `gh auth login` offers when run in a terminal.
    public func setUpGit() async {
        _ = try? await run(["auth", "setup-git", "--hostname", Self.host], timeout: .seconds(30))
    }

    /// Clones `fullName` into `destination` (which must not exist yet) with the protocol `gh` is set to use.
    public func clone(_ fullName: String, to destination: String) async throws {
        guard GitHubRepository.isValidFullName(fullName) else { throw EngineError("“\(fullName)” isn't a GitHub repository name.") }
        let output = try await run(["repo", "clone", fullName, destination], timeout: .seconds(30 * 60),
                                   cwd: (destination as NSString).deletingLastPathComponent)
        guard output.status.exitCode == 0 else {
            throw EngineError(Self.problem(output.stderr.joined(separator: "\n"), fallback: "Couldn't clone \(fullName)."))
        }
    }

    // MARK: Parsing

    /// The one-time code and the page to enter it on, from a line `gh auth login --web` prints.
    public static func signInPrompt(_ line: String) -> (code: String?, url: String?) {
        let code = line.range(of: #"\b[A-Z0-9]{4}-[A-Z0-9]{4}\b"#, options: .regularExpression).map { String(line[$0]) }
        let url = line.range(of: #"https://[^\s]+"#, options: .regularExpression).map { String(line[$0]) }
        return (code, url)
    }

    static func decodeRepositories(_ data: Data) throws -> [GitHubRepository] {
        struct Raw: Decodable {
            var fullName: String
            var description: String?
            var `private`: Bool?
            var fork: Bool?
            var archived: Bool?
            var language: String?
            var defaultBranch: String?
            var pushedAt: String?
            var htmlUrl: String?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let dates = ISO8601DateFormatter()
        return try decoder.decode([Raw].self, from: data).map { raw in
            GitHubRepository(fullName: raw.fullName, summary: raw.description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                             isPrivate: raw.private ?? false, isFork: raw.fork ?? false, isArchived: raw.archived ?? false,
                             language: raw.language, defaultBranch: raw.defaultBranch, pushedAt: raw.pushedAt.flatMap(dates.date(from:)),
                             webURL: raw.htmlUrl)
        }
    }

    /// The useful line of what gh or git printed, without credentials in URLs.
    static func problem(_ stderr: String, fallback: String) -> String {
        let lines = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let useful = lines.last { $0.lowercased().hasPrefix("fatal:") || $0.lowercased().hasPrefix("error") } ?? lines.first
        return useful.map { GitManager.redact(String($0.prefix(300))) } ?? fallback
    }

    private func run(_ arguments: [String], timeout: Duration, cwd: String? = nil) async throws -> CollectedOutput {
        try await Subprocess.run(SpawnRequest(executable: gh, arguments: arguments, cwd: cwd ?? environment["HOME"] ?? NSTemporaryDirectory(),
                                              environment: environment, timeout: timeout))
    }
}

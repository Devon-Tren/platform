import Foundation
import PlatformKit

/// Any agent CLI the user added, run from its `AgentProfile`: the profile's arguments, the prompt last (or on stdin),
/// and the whole of stdout as the answer.
///
/// Platform can't know what an unknown CLI does in its non-interactive mode (many approve their own tool calls), so it
/// confines it instead of trusting it: the CLI runs in `AgentSandbox`, which denies every file write except temporary
/// folders, the run's own folder and the folders the profile names for its settings and sessions, and every read of
/// credentials. As a worker (`AgentAdapters.workerAdapter(for:)`) it may also write the task's worktree, never its
/// `.git` link; anything it runs stays in the same sandbox. In every other role (chat, plan, review) it writes nothing
/// of the repository (`AgentAdapters.leadAdapter(for:)`). `AgentAdapters.adapter(for:)` never returns it: it gets no
/// host scripts, which can't start a sandbox inside this one.
public struct ProfileAdapter: AgentAdapter {
    public let provider: AgentProvider
    public let profile: AgentProfile
    let home: String

    public init(provider: AgentProvider, profile: AgentProfile, home: String = NSHomeDirectory()) {
        self.provider = provider
        self.profile = profile
        self.home = home
    }

    public var minimumVersion: [Int]? { nil }

    public func arguments(for invocation: AgentInvocation) -> [String] { profile.arguments(model: invocation.model) }

    /// The prompt as its own last argument, or on stdin.
    public var promptArgumentPrefix: String? { profile.promptInput == .argument ? "" : nil }

    public func launch(executable: String, arguments: [String], invocation: AgentInvocation) -> (executable: String, arguments: [String]) {
        AgentSandbox.launch(executable: executable, arguments: arguments, profile: sandboxProfile(invocation))
    }

    /// The schema goes in the prompt, and the answer's last JSON object is the response.
    public var takesSchema: Bool { false }

    public func makeNormalizer() -> any AgentEventNormalizer { PlainTextNormalizer() }

    public var loginCheckArguments: [String]? { nil }
    public func isLoggedIn(output: String, exitCode: Int32?) -> Bool { true }
    public var loginHint: String { "Sign in with the CLI in a terminal first." }

    static let sandboxExecutable = AgentSandbox.executable

    /// Folders it may write outside a task: temporary ones, the run's, and the profile's own (`~/` expanded), each
    /// resolved through symbolic links (/tmp is /private/tmp). Platform's worker scripts stay unwritable whatever the
    /// profile says.
    func writableFolders(runDirectory: String) -> [String] {
        (["/private/tmp", "/private/var/folders", runDirectory] + ownFolders()).map(Self.realPath)
    }

    /// The folders the profile names for its settings and sessions (`~/` expanded).
    func ownFolders() -> [String] {
        var folders: [String] = []
        for folder in profile.writableFolders {
            let trimmed = folder.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let expanded = trimmed == "~" ? home : trimmed.hasPrefix("~/") ? home + String(trimmed.dropFirst(1)) : trimmed
            // Only folders of its own: never the home folder, the whole Library or a root-level folder.
            guard expanded.hasPrefix("/"), expanded != home, expanded != home + "/Library",
                  expanded.split(separator: "/").count >= 3 else { continue }
            folders.append(expanded)
        }
        return folders
    }

    /// The path the sandbox sees: symbolic links resolved (/tmp is /private/tmp), through the deepest folder that
    /// exists. Not `resolvingSymlinksInPath`, which strips /private again.
    static func realPath(_ path: String) -> String {
        var existing = path
        var rest: [String] = []
        while !existing.isEmpty, existing != "/", !FileManager.default.fileExists(atPath: existing) {
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard let resolved = realpath(existing, nil) else { return path }
        defer { free(resolved) }
        return ([String(cString: resolved)] + rest).joined(separator: "/").replacingOccurrences(of: "//", with: "/")
    }

    func sandboxProfile(_ invocation: AgentInvocation) -> String {
        AgentSandbox.profile(home: home, runDirectory: invocation.runDirectory.path, workingDirectory: invocation.workingDirectory,
                             writesWorkingDirectory: invocation.role == .worker, ownFolders: ownFolders())
    }
}

/// Plain output: every stdout line is part of the answer (terminal colour codes removed).
struct PlainTextNormalizer: AgentEventNormalizer {
    private var lines: [String] = []

    var summary: NormalizedSummary {
        var summary = NormalizedSummary()
        let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        summary.finalText = text.isEmpty ? nil : text
        return summary
    }

    mutating func consume(line: String) -> [AgentEventKind] {
        let clean = Self.stripANSI(line)
        lines.append(clean)
        return clean.isEmpty ? [] : [.textDelta(text: clean + "\n")]
    }

    static func stripANSI(_ text: String) -> String {
        text.replacing(/\u{1B}\[[0-9;?]*[ -\/]*[@-~]/, with: "").replacing(/\u{1B}\][^\u{07}]*\u{07}/, with: "")
    }
}

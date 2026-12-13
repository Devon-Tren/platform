import Foundation

/// How Platform runs an agent CLI it has no adapter for. Enough to put a prompt in and read a plain-text answer out:
/// the arguments that come before the prompt, whether the prompt goes last in the arguments or on stdin, and the
/// folders the CLI keeps its own settings and sessions in. Platform runs it inside a macOS sandbox that lets it read
/// but not write anywhere else (and, only while it works on a task, that task's worktree), so it can take every role:
/// chat, plan, review and tasks.
public struct AgentProfile: Codable, Sendable, Hashable {
    public enum PromptInput: String, Codable, Sendable, CaseIterable {
        /// The prompt is the last argument.
        case argument
        /// The prompt is written to the CLI's standard input.
        case stdin

        public var title: String {
            switch self {
            case .argument: "Last argument"
            case .stdin: "Standard input"
            }
        }
    }

    /// Arguments before the prompt, e.g. `["-p"]` or `["run"]`.
    public var arguments: [String]
    /// Added when a model is chosen; `{model}` becomes its name, e.g. `["--model", "{model}"]`.
    public var modelArguments: [String]
    public var promptInput: PromptInput
    /// Folders it may write besides temporary ones; `~/` is the home folder.
    public var writableFolders: [String]

    public init(arguments: [String], modelArguments: [String] = [], promptInput: PromptInput = .argument,
                writableFolders: [String] = []) {
        self.arguments = arguments
        self.modelArguments = modelArguments
        self.promptInput = promptInput
        self.writableFolders = writableFolders
    }

    /// A starting point for a command: known agent CLIs get their own non-interactive form, anything else `-p <prompt>`.
    public static func preset(forCommand command: String) -> AgentProfile {
        let name = (command as NSString).lastPathComponent.lowercased()
        switch name {
        case "gemini":
            return AgentProfile(arguments: ["-p"], modelArguments: ["-m", "{model}"], writableFolders: ["~/.gemini"])
        case "qwen":
            return AgentProfile(arguments: ["-p"], modelArguments: ["-m", "{model}"], writableFolders: ["~/.qwen"])
        case "cursor-agent":
            return AgentProfile(arguments: ["-p", "--output-format", "text"], modelArguments: ["--model", "{model}"],
                                writableFolders: ["~/.cursor"])
        case "opencode":
            return AgentProfile(arguments: ["run"], modelArguments: ["-m", "{model}"],
                                writableFolders: ["~/.local/share/opencode", "~/.local/state/opencode", "~/.config/opencode"])
        case "goose":
            return AgentProfile(arguments: ["run", "-t"], writableFolders: ["~/.config/goose", "~/.local/share/goose", "~/.local/state/goose"])
        default:
            return AgentProfile(arguments: ["-p"], modelArguments: ["--model", "{model}"],
                                writableFolders: name.isEmpty ? [] : ["~/.\(name)"])
        }
    }

    /// The arguments for one run, before the prompt.
    public func arguments(model: String?) -> [String] {
        guard let model, !model.isEmpty, !modelArguments.isEmpty else { return arguments }
        return arguments + modelArguments.map { $0.replacingOccurrences(of: "{model}", with: model) }
    }

    /// How the arguments read in Settings: `-p <prompt>`.
    public var summary: String {
        let prompt = promptInput == .argument ? "<prompt>" : "< prompt on stdin"
        return (arguments + [prompt]).joined(separator: " ")
    }
}

/// Agent CLIs Platform knows how to run without being told (each has a `AgentProfile.preset`). One found on this Mac
/// that isn't added yet is offered with one click (`EngineStatus.foundAgents`); nothing runs it until the user adds it.
public struct KnownAgent: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var displayName: String
    public var command: String

    public init(id: String, displayName: String, command: String) {
        self.id = id
        self.displayName = displayName
        self.command = command
    }

    public static let all: [KnownAgent] = [
        KnownAgent(id: "gemini", displayName: "Gemini CLI", command: "gemini"),
        KnownAgent(id: "qwen", displayName: "Qwen Code", command: "qwen"),
        KnownAgent(id: "cursor", displayName: "Cursor Agent", command: "cursor-agent"),
        KnownAgent(id: "opencode", displayName: "OpenCode", command: "opencode"),
        KnownAgent(id: "goose", displayName: "Goose", command: "goose"),
    ]

    /// Those of `all` whose command was found (`paths`: command → program) and that no listed agent already runs.
    public static func found(paths: [String: String], listed: [AgentHealth]) -> [KnownAgent] {
        all.filter { known in
            paths[known.command] != nil
                && !listed.contains { $0.id == known.id || $0.command == known.command || $0.executablePath == paths[known.command] }
        }
    }
}

/// What agents may do beyond reading and editing, for every repository. Nil fields are on.
public struct AgentCapabilities: Codable, Sendable, Hashable {
    /// Workers run the repository's checks themselves (exactly those commands, nothing else) and fix what fails before
    /// handing in.
    public var workersRunChecks: Bool?
    /// With a screenshot command, workers take screenshots and look at them, and reviewers of interface work see them.
    public var screenshots: Bool?
    /// Chats and planning may search the web and read pages.
    public var webResearch: Bool?
    /// Workers run their own commands to investigate and experiment, in a sandbox: they write only their worktree
    /// and temporary folders and reach only this Mac.
    public var workersRunCommands: Bool?
    /// Workers use the web app they're changing: open pages, click, type and read them in a throwaway browser.
    public var workersUseTheApp: Bool?
    /// Claude Code workers and planners may hand parts of their work to helpers of their own, in parallel.
    public var helpers: Bool?

    public init(workersRunChecks: Bool? = nil, screenshots: Bool? = nil, webResearch: Bool? = nil,
                workersRunCommands: Bool? = nil, workersUseTheApp: Bool? = nil, helpers: Bool? = nil) {
        self.workersRunChecks = workersRunChecks
        self.screenshots = screenshots
        self.webResearch = webResearch
        self.workersRunCommands = workersRunCommands
        self.workersUseTheApp = workersUseTheApp
        self.helpers = helpers
    }

    public var runChecks: Bool { workersRunChecks ?? true }
    public var takeScreenshots: Bool { screenshots ?? true }
    public var searchWeb: Bool { webResearch ?? true }
    public var runCommands: Bool { workersRunCommands ?? true }
    public var useTheApp: Bool { workersUseTheApp ?? true }
    public var useHelpers: Bool { helpers ?? true }
}

/// Repository problems the app recognises, to offer a fix next to them.
public enum RepositoryProblem {
    /// No verification command: plans can't be approved. The app offers "Find checks" (`.detectCommands`).
    public static let noChecks = "This repository has no checks yet, so Platform can't tell whether a task worked. Find them, add a build, test or lint command in Settings → Commands, or start a new SwiftUI app."
}

/// What to ask for when a repository has no way to take screenshots yet: an ordinary plan, so an agent adds a
/// hook through the usual approval, worktree, checks and review.
public enum ScreenshotHook {
    public static let planRequest = """
    Add a screenshot hook so Platform's agents and reviewers can see this app's interface.

    The contract: an executable script at scripts/screenshots.sh that takes one argument, a folder, writes a PNG
    screenshot of each of the app's main screens into it (one file per screen, named after the screen, at most 8),
    and exits 0. It must not show windows on screen or take focus, need the network, a signed-in account or the
    user's own data (use sample data and a temporary data folder), or change anything outside build folders that
    are already ignored; it must finish within 10 minutes. Platform finds the script by itself after this merges.

    - SwiftUI or AppKit app: a DEBUG-only path that runs when an environment variable such as APP_SNAPSHOT_DIR is
      set. It switches to the accessory activation policy (no Dock icon, never activates), shows each main screen
      with representative sample data in a window with alphaValue 0, renders it with NSView.cacheDisplay(in:to:)
      (or ImageRenderer for a standalone view) into PNG files, and then quits. The script builds the Debug
      configuration (xcodebuild or swift build, into an ignored folder) and runs the app's binary with that
      variable and a temporary data folder. Release builds must not change.
    - Web app: start the dev server on a free port, take the pictures with a headless browser that's already
      installed, and stop the server.
    - Anything else (a terminal UI, a game, a Python GUI): render the main screens the way that toolkit allows.

    Keep it small, document it in the README, and don't change how the app behaves for its users.
    """
}

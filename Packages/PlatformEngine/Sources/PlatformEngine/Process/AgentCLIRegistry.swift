import Foundation

/// A coding-agent CLI the user can connect to Platform.
///
/// This only describes how to *find* the CLI. Running one as a planner or worker also needs
/// an adapter written against captured output (SPEC §5.1 "Fixtures first"); `hasAdapter`
/// says whether Platform ships one.
public struct AgentCLI: Codable, Sendable, Hashable, Identifiable {
    /// Stable identifier: lowercase letters, digits and dashes, starting with a letter.
    public var id: String
    public var displayName: String
    /// Either a plain command name looked up in the user's shell ("kimi"), or an absolute path.
    public var command: String
    public var isBuiltIn: Bool

    public init(id: String, displayName: String, command: String, isBuiltIn: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.command = command
        self.isBuiltIn = isBuiltIn
    }
}

public struct DetectedAgentCLI: Sendable, Equatable, Identifiable {
    public var cli: AgentCLI
    /// Absolute path of an executable file, or `nil` when the CLI was not found.
    public var executablePath: String?
    /// Whether Platform has an adapter that can run this CLI as a planner or worker.
    public var hasAdapter: Bool

    public var id: String { cli.id }
    public var isInstalled: Bool { executablePath != nil }
}

public enum AgentCLIRegistryError: Error, Sendable, Equatable {
    case invalidID(String)
    case duplicateID(String)
    case emptyDisplayName(id: String)
    case invalidCommand(id: String, command: String)
}

public enum AgentCLIRegistry {
    /// CLIs Platform looks for without being told.
    public static let builtIn: [AgentCLI] = [
        AgentCLI(id: "claude", displayName: "Claude Code", command: "claude", isBuiltIn: true),
        AgentCLI(id: "codex", displayName: "Codex", command: "codex", isBuiltIn: true),
        AgentCLI(id: "kimi", displayName: "Kimi Code", command: "kimi", isBuiltIn: true),
    ]

    /// IDs with a shipped adapter. Grows only when an adapter lands with its fixtures.
    public static let adapterIDs: Set<String> = ["claude", "codex"]

    /// Built-ins with the user's changes (an entry with a built-in's ID sets its name and command), then the user's
    /// own agents, then a repository's older per-project ones. Invalid entries and repeated IDs are skipped, so one bad
    /// entry never hides the rest; `validate(settings:)` reports them when they are saved.
    public static func merged(settings: [AgentCLI], project: [AgentCLI] = []) -> [AgentCLI] {
        var result: [AgentCLI] = builtIn.map { cli in
            guard let change = settings.first(where: { $0.id == cli.id }) else { return cli }
            var changed = cli
            let name = change.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { changed.displayName = name }
            let command = change.command.trimmingCharacters(in: .whitespaces)
            if !command.isEmpty { changed.command = command }
            return (try? validate(changed)) == nil ? cli : changed
        }
        var seen = Set(result.map(\.id))
        for var cli in settings + project where !seen.contains(cli.id) {
            cli.isBuiltIn = false
            cli.displayName = cli.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            cli.command = cli.command.trimmingCharacters(in: .whitespaces)
            guard (try? validate(cli)) != nil else { continue }
            seen.insert(cli.id)
            result.append(cli)
        }
        return result
    }

    /// Checks the user's agents before they are saved: valid IDs, names and commands, no ID twice. An entry for a
    /// built-in may leave its name or command empty to keep the default.
    public static func validate(settings: [AgentCLI]) throws {
        var seen = Set<String>()
        for cli in settings {
            guard seen.insert(cli.id).inserted else { throw AgentCLIRegistryError.duplicateID(cli.id) }
            if let builtIn = builtIn.first(where: { $0.id == cli.id }) {
                var changed = builtIn
                if !cli.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { changed.displayName = cli.displayName }
                if !cli.command.trimmingCharacters(in: .whitespaces).isEmpty { changed.command = cli.command.trimmingCharacters(in: .whitespaces) }
                try validate(changed)
            } else {
                var trimmed = cli
                trimmed.command = cli.command.trimmingCharacters(in: .whitespaces)
                try validate(trimmed)
            }
        }
    }

    /// Built-ins followed by the user's own entries, validated. A custom entry may not reuse
    /// a built-in ID.
    public static func merged(custom: [AgentCLI]) throws -> [AgentCLI] {
        var seen = Set<String>()
        var result: [AgentCLI] = []
        for var cli in builtIn + custom.map({ var c = $0; c.isBuiltIn = false; return c }) {
            try validate(cli)
            guard seen.insert(cli.id).inserted else { throw AgentCLIRegistryError.duplicateID(cli.id) }
            cli.displayName = cli.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(cli)
        }
        return result
    }

    public static func validate(_ cli: AgentCLI) throws {
        let idScalars = Array(cli.id.unicodeScalars)
        let idAllowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-".unicodeScalars)
        let letters = Set("abcdefghijklmnopqrstuvwxyz".unicodeScalars)
        guard let first = idScalars.first, letters.contains(first),
              idScalars.count <= 32, idScalars.allSatisfy(idAllowed.contains)
        else { throw AgentCLIRegistryError.invalidID(cli.id) }

        guard !cli.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentCLIRegistryError.emptyDisplayName(id: cli.id)
        }

        let command = cli.command
        let isAbsolute = command.hasPrefix("/") && !command.utf8.contains(0)
        guard isAbsolute || isPlainCommandName(command) else {
            throw AgentCLIRegistryError.invalidCommand(id: cli.id, command: command)
        }
    }

    /// Finds each CLI. Absolute paths are checked directly; plain names are resolved through
    /// the user's shell in one probe (SPEC §5.2). Order follows the input.
    public static func detect(
        _ clis: [AgentCLI],
        shell: String = "/bin/zsh",
        timeout: Duration = .seconds(30)
    ) async throws -> [DetectedAgentCLI] {
        for cli in clis { try validate(cli) }
        let names = Array(Set(clis.map(\.command).filter { !$0.hasPrefix("/") })).sorted()
        let resolved = names.isEmpty
            ? [:]
            : try await ShellEnvironment.resolve(tools: names, shell: shell, timeout: timeout).executables

        return clis.map { cli in
            let path: String?
            if cli.command.hasPrefix("/") {
                path = ShellEnvironment.isExecutableFile(cli.command) ? cli.command : nil
            } else {
                path = resolved[cli.command]
            }
            return DetectedAgentCLI(cli: cli, executablePath: path, hasAdapter: adapterIDs.contains(cli.id))
        }
    }

    private static func isPlainCommandName(_ name: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-".unicodeScalars)
        return !name.isEmpty && !name.hasPrefix("-") && name.unicodeScalars.allSatisfy(allowed.contains)
    }
}

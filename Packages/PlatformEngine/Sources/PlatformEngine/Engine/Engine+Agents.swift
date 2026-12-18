import Foundation
import PlatformKit

/// The user's agents: changes to the built-in ones and agents they added, the same in every repository.
extension Engine {
    static let agentSettingsFile = "agents.json"

    func saveAgentSettings(_ settings: AgentSettings) async throws {
        var clean = AgentSettings(capabilities: settings.capabilities)
        for agent in settings.agents {
            let id = agent.id.trimmingCharacters(in: .whitespaces)
            let name = agent.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = agent.command.trimmingCharacters(in: .whitespaces)
            let builtIn = AgentCLIRegistry.builtIn.contains { $0.id == id }
            guard builtIn || !command.isEmpty else { throw EngineError("\(name.isEmpty ? id : name): give the command or the program's path.") }
            // A built-in with nothing changed needs no entry.
            if builtIn, name.isEmpty || name == AgentCLIRegistry.builtIn.first(where: { $0.id == id })?.displayName,
               command.isEmpty || command == AgentCLIRegistry.builtIn.first(where: { $0.id == id })?.command { continue }
            // An added agent needs a profile to answer in chats; a known CLI gets its own, anything else `-p <prompt>`.
            var profile = builtIn ? nil : (agent.profile ?? AgentProfile.preset(forCommand: command))
            if var edited = profile {
                edited.arguments = edited.arguments.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                edited.modelArguments = edited.modelArguments.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                edited.writableFolders = edited.writableFolders.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                profile = edited
            }
            clean.agents.append(ProjectConfig.CustomAgent(id: id, displayName: name, command: command, profile: profile))
        }
        do {
            try AgentCLIRegistry.validate(settings: clean.agents.map { AgentCLI(id: $0.id, displayName: $0.displayName, command: $0.command) })
        } catch AgentCLIRegistryError.invalidID(let id) {
            throw EngineError("“\(id)” can't be an agent's ID: use lowercase letters, digits and dashes, starting with a letter.")
        } catch AgentCLIRegistryError.duplicateID(let id) {
            throw EngineError("There's already an agent called “\(id)”.")
        } catch AgentCLIRegistryError.emptyDisplayName(let id) {
            throw EngineError("Give “\(id)” a name.")
        } catch AgentCLIRegistryError.invalidCommand(_, let command) {
            throw EngineError("“\(command)” isn't a command: give a command name (like kimi) or the program's full path.")
        }
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try AtomicJSON.write(clean, to: supportDirectory.appendingPathComponent(Self.agentSettingsFile))
        agentSettings = clean
        agentExecutables = [:]
        lookedFor = []
        await recheckAgents()
        emit(.snapshot(await snapshot()))
    }

    /// How to run each agent the user added (Settings, then this repository's own list).
    var agentProfiles: [String: AgentProfile] {
        AgentAdapters.profiles((project?.config.customAgents ?? []) + agentSettings.agents)
    }

    /// Looks for every agent again and checks each one runs.
    func recheckAgents() async {
        let executables = await executablesForAgents(project?.config.executables ?? generalExecutables)
        let childPATH = project?.config.childPATH ?? generalPATH ?? ShellEnvironment.systemPATH
        status.agents = await AgentHealthChecker.check(settings: agentSettings, customAgents: project?.config.customAgents ?? [],
                                                       executables: executables, childPATH: childPATH)
        status.quotas = currentQuotas()
        status.foundAgents = foundAgents()
    }

    /// How long `recheckIfUnusable` waits before looking at the agents again.
    static let agentRecheckInterval: TimeInterval = 30

    /// Before an AI is called unusable for a task, a chat or an approval, its health is checked again (at most every
    /// `agentRecheckInterval`): health is otherwise only checked when a repository opens or the agent settings change,
    /// and a CLI that updated itself while Platform ran (the old one gone, the new one not yet answering) would stay
    /// "not usable" until a relaunch.
    func recheckIfUnusable(_ providers: [AgentProvider], usable: (AgentHealth) -> Bool = \.available) async {
        guard providers.contains(where: { provider in agentHealth(provider).map(usable) != true }) else { return }
        if let last = agentsRecheckedAt, Date().timeIntervalSince(last) < Self.agentRecheckInterval { return }
        agentsRecheckedAt = Date()
        await recheckAgents()
        emit(.statusUpdated(status))
    }

    /// `base` plus where the user's own agent commands are, found through the login shell the first time one is
    /// missing (a command added in Settings isn't in a repository's saved list of tools).
    func executablesForAgents(_ base: [String: String]) async -> [String: String] {
        var known = base.merging(agentExecutables) { current, _ in current }
        let commands = agentSettings.agents.map { $0.command.trimmingCharacters(in: .whitespaces) } + KnownAgent.all.map(\.command)
        let missing = Set(commands.filter { !$0.isEmpty && !$0.hasPrefix("/") && known[$0] == nil && !lookedFor.contains($0) })
        lookedFor.formUnion(missing)
        if !missing.isEmpty, let resolution = try? await ShellEnvironment.resolve(tools: missing.sorted()) {
            for (name, path) in resolution.executables { agentExecutables[name] = path; known[name] = path }
        }
        return known
    }

    /// Agent CLIs Platform knows that are on this Mac but not listed yet (`KnownAgent.found`).
    func foundAgents() -> [KnownAgent] {
        KnownAgent.found(paths: agentExecutables, listed: status.agents)
    }
}

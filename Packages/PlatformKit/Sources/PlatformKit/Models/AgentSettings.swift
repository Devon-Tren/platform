import Foundation

/// The user's agents, the same for every repository and general chats: changes to the built-in ones (their name or
/// where the CLI is) and agents they added. Saved in Platform's support folder as `agents.json`.
public struct AgentSettings: Codable, Sendable, Hashable {
    /// An entry with a built-in's ID (`claude`, `codex`, `kimi`) changes that agent; any other ID adds one.
    public var agents: [ProjectConfig.CustomAgent]
    /// Running checks, screenshots and web research. Nil = all on.
    public var capabilities: AgentCapabilities?

    public init(agents: [ProjectConfig.CustomAgent] = [], capabilities: AgentCapabilities? = nil) {
        self.agents = agents
        self.capabilities = capabilities
    }

    public var effectiveCapabilities: AgentCapabilities { capabilities ?? AgentCapabilities() }

    public func entry(_ id: String) -> ProjectConfig.CustomAgent? { agents.first { $0.id == id } }

    /// Sets or replaces the entry with this ID.
    public mutating func set(_ agent: ProjectConfig.CustomAgent) {
        if let i = agents.firstIndex(where: { $0.id == agent.id }) { agents[i] = agent } else { agents.append(agent) }
    }

    public mutating func remove(_ id: String) { agents.removeAll { $0.id == id } }

    /// A stable agent ID from a name: "Gemini CLI" -> "gemini-cli". Lowercase letters, digits and dashes, starting
    /// with a letter, at most 32 characters; nil when the name has no letters to start with.
    public static func id(forName name: String) -> String? {
        var id = ""
        var dash = false
        for scalar in name.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                if dash, !id.isEmpty { id.append("-") }
                id.unicodeScalars.append(scalar)
                dash = false
            } else {
                dash = true
            }
        }
        while let first = id.first, !first.isLetter { id.removeFirst() }
        id = String(id.prefix(32))
        while id.hasSuffix("-") { id.removeLast() }
        return id.isEmpty ? nil : id
    }
}

import Foundation
import Testing
@testable import PlatformEngine

@Suite(.timeLimit(.minutes(2)))
struct AgentCLIRegistryTests {

    @Test func builtInsAreValidAndIncludeKimi() throws {
        let merged = try AgentCLIRegistry.merged(custom: [])
        #expect(merged.map(\.id) == ["claude", "codex", "kimi"])
        #expect(merged.allSatisfy { $0.isBuiltIn })
    }

    @Test func customAgentsAreAppendedAndNeverMarkedBuiltIn() throws {
        let merged = try AgentCLIRegistry.merged(custom: [
            AgentCLI(id: "gemini", displayName: "  Gemini CLI ", command: "gemini", isBuiltIn: true),
            AgentCLI(id: "local-agent", displayName: "Local", command: "/opt/agents/bin/agent"),
        ])
        #expect(merged.map(\.id) == ["claude", "codex", "kimi", "gemini", "local-agent"])
        #expect(merged[3].displayName == "Gemini CLI")
        #expect(!merged[3].isBuiltIn)
    }

    @Test func rejectsBadCustomAgents() {
        #expect(throws: AgentCLIRegistryError.duplicateID("codex")) {
            _ = try AgentCLIRegistry.merged(custom: [AgentCLI(id: "codex", displayName: "Other", command: "other")])
        }
        for id in ["", "Gemini", "1agent", "a b", "a_b", String(repeating: "a", count: 33)] {
            #expect(throws: AgentCLIRegistryError.invalidID(id)) {
                try AgentCLIRegistry.validate(AgentCLI(id: id, displayName: "X", command: "x"))
            }
        }
        #expect(throws: AgentCLIRegistryError.emptyDisplayName(id: "x")) {
            try AgentCLIRegistry.validate(AgentCLI(id: "x", displayName: "  ", command: "x"))
        }
        for command in ["", "x; rm -rf /", "$(id)", "-rf", "a b", "../x", "bin/x"] {
            #expect(throws: AgentCLIRegistryError.invalidCommand(id: "x", command: command)) {
                try AgentCLIRegistry.validate(AgentCLI(id: "x", displayName: "X", command: command))
            }
        }
    }

    @Test func detectsByNameAndByAbsolutePath() async throws {
        let detected = try await AgentCLIRegistry.detect([
            AgentCLI(id: "by-name", displayName: "Git by name", command: "git"),
            AgentCLI(id: "by-path", displayName: "Shell by path", command: "/bin/sh"),
            AgentCLI(id: "missing-name", displayName: "Missing", command: "platform-no-such-agent"),
            AgentCLI(id: "missing-path", displayName: "Missing", command: "/definitely/not/here"),
            AgentCLI(id: "a-directory", displayName: "Directory", command: "/usr/bin"),
        ])
        #expect(detected.map(\.id) == ["by-name", "by-path", "missing-name", "missing-path", "a-directory"])
        #expect(detected[0].executablePath?.hasPrefix("/") == true)
        #expect(detected[1].executablePath == "/bin/sh")
        #expect(detected[2].executablePath == nil)
        #expect(detected[3].executablePath == nil)
        #expect(detected[4].executablePath == nil)
        #expect(detected.allSatisfy { !$0.hasAdapter })
    }

    /// Enforced only where PLATFORM_REQUIRE_AGENT_CLIS=1 (a Mac with every agent CLI installed), not in CI.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_REQUIRE_AGENT_CLIS"] == "1"))
    func detectsTheBuiltInAgentsOnThisMac() async throws {
        let detected = try await AgentCLIRegistry.detect(AgentCLIRegistry.builtIn)
        for agent in detected {
            print("PLATFORM-AGENT \(agent.id)=\(agent.executablePath ?? "not installed")")
        }
        #expect(detected.filter { !$0.isInstalled }.map(\.id) == [])
    }
}

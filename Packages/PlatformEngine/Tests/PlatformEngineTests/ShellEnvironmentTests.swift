import Foundation
import Testing
@testable import PlatformEngine

@Suite(.timeLimit(.minutes(2)))
struct ShellEnvironmentTests {

    @Test func childEnvironmentIsAnAllowlist() {
        let environment = ShellEnvironment.childEnvironment(path: "/x/bin:/usr/bin", inheriting: [
            "HOME": "/Users/someone", "USER": "someone", "LANG": "en_US.UTF-8",
            "PATH": "/host/path", "ANTHROPIC_API_KEY": "sk-secret", "OPENAI_API_KEY": "sk-secret",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
        ])
        #expect(environment == [
            "HOME": "/Users/someone", "USER": "someone", "LANG": "en_US.UTF-8", "PATH": "/x/bin:/usr/bin",
        ])
    }

    @Test func resolvesGitAndReportsMissingTools() async throws {
        let resolution = try await ShellEnvironment.resolve(tools: ["git", "platform-no-such-tool"])
        let git = try #require(resolution.executables["git"])
        #expect(git.hasPrefix("/"))
        #expect(FileManager.default.isExecutableFile(atPath: git))
        #expect(resolution.missing == ["platform-no-such-tool"])
        #expect(resolution.path.split(separator: ":").contains("/usr/bin"))
    }

    @Test func rejectsToolNamesThatAreNotPlainNames() async {
        for name in ["", "git; rm -rf /", "$(id)", "-rf", "a b", "../git"] {
            await #expect(throws: ShellEnvironmentError.invalidToolName(name)) {
                _ = try await ShellEnvironment.resolve(tools: [name])
            }
        }
    }

    /// Step 2 "Done when": claude, codex, git and npm all resolve on this Mac.
    /// Only enforced by scripts/verify-watch.sh, so the suite stays runnable elsewhere.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PLATFORM_REQUIRE_AGENT_CLIS"] == "1"))
    func resolvesTheAgentToolchainOnThisMac() async throws {
        let resolution = try await ShellEnvironment.resolve(tools: ["claude", "codex", "git", "npm"])
        print("PLATFORM-RESOLVED interactive=\(resolution.usedInteractiveShell)")
        for (tool, path) in resolution.executables.sorted(by: { $0.key < $1.key }) {
            print("PLATFORM-RESOLVED \(tool)=\(path)")
        }
        #expect(resolution.missing.isEmpty, "not found from zsh: \(resolution.missing)")
    }
}

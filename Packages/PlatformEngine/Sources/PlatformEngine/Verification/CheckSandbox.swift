import Foundation
import PlatformKit

/// The sandbox the host runs a repository's own commands in: setup, the checks, the gate, the screenshot command and
/// the baseline check, and the worker's `check` and `look`. They run code an agent wrote (its tests, its build
/// scripts, its app), so they get the worker's `run` sandbox (`WorkerTools.sandboxProfile`), around the whole command
/// and everything it starts:
/// - writes: the worktree (never its `.git` link), temporary folders and developer caches; never Platform's own folders,
///   except the pictures folder a screenshot command writes;
/// - reads: everything but credentials (`AgentSandbox.credentials`, keychains) and what is in Platform's data folder,
///   except the worktree and Platform's helpers in `tools/` (its Xcode and web helpers);
/// - network: as `CommandSpec.effectiveSandbox(setup:)` says. Setup reaches the internet: an install needs its
///   registry, and a dependency the change adds must install before its checks can pass. Checks, the gate and
///   screenshots reach only this Mac: they are where the agent's code runs, and with no way out nothing it can read
///   leaves the Mac (a list of credential folders is never complete: shell history, ~/.npmrc). The user can let a check
///   reach the internet, or run it outside the sandbox (what Xcode's macOS tests need, and get by default).
/// Inside it, `swift` and `xcodebuild` turn their own sandboxes off (`WorkerTools.toolPrelude`), and
/// `PLATFORM_OUTER_SANDBOX=1` tells Platform's helpers they are in it: Chrome starts without its own sandbox, and the
/// Xcode helper still runs an iOS app's tests (on a simulator, which macOS starts outside any sandbox).
public struct CheckSandbox: Sendable, Equatable {
    public var home: String
    /// Platform's data folder, where the worktrees live.
    public var supportDirectory: String

    public init(home: String = NSHomeDirectory(), supportDirectory: String? = nil) {
        self.home = home
        self.supportDirectory = supportDirectory ?? home + "/Library/Application Support/Platform"
    }

    /// Platform's helpers (`xcode.sh`, `web-screens.sh`), which checks and screenshot commands run.
    var tools: String { supportDirectory + "/tools" }

    /// One command's confinement.
    public struct Use: Sendable {
        public var sandbox: CheckSandbox
        public var mode: CommandSandbox
        /// Folders of Platform's own it also writes (a screenshot command's pictures).
        public var writable: [String]
    }

    public func use(_ mode: CommandSandbox, writing writable: [String] = []) -> Use {
        Use(sandbox: self, mode: mode, writable: writable)
    }

    public func profile(worktree: String, internet: Bool, writable: [String] = []) -> String {
        WorkerTools.sandboxProfile(worktree: worktree, home: home, writable: writable, readable: [tools] + writable,
                                   platformData: [supportDirectory], internet: internet)
    }

    /// Runs the program it is given (`$0`) with its arguments; `swift` and `xcodebuild` through the prelude's functions,
    /// so a check that is `swift test` itself turns SwiftPM's sandbox off too.
    static let dispatch = #"""
        case "${0##*/}" in
          swift) platform_swift "$0" "$@" ;;
          xcodebuild) platform_xcodebuild "$0" "$@" ;;
          *) exec "$0" "$@" ;;
        esac
        """#

    /// The bash script a sandboxed command runs through: `bash -c <script> <program> <arguments...>`.
    static var script: String { WorkerTools.toolPrelude + "\n" + dispatch }

    static let executable = "/usr/bin/sandbox-exec"

    /// The command line that runs `spec` in the sandbox.
    func launch(_ spec: CommandSpec, worktree: String, internet: Bool, writable: [String]) -> (executable: String, arguments: [String]) {
        (Self.executable, ["-p", profile(worktree: worktree, internet: internet, writable: writable), "/bin/bash", "-c", Self.script,
                           spec.executable] + spec.arguments)
    }
}

extension Engine {
    /// The sandbox this engine runs repositories' commands in.
    var checkSandbox: CheckSandbox { CheckSandbox(supportDirectory: supportDirectory.path) }
}

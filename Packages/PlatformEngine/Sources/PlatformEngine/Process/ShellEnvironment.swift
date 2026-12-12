import Foundation

public struct ShellResolution: Sendable, Equatable {
    /// tool name -> absolute path of an executable file. Only tools that were found.
    public var executables: [String: String]
    public var missing: [String]
    /// PATH as the shell saw it. Stored as `childPATH` and handed to every child.
    public var path: String
    /// True when the tools were only visible to an interactive shell (PATH set in ~/.zshrc,
    /// which is where nvm and most installers put it).
    public var usedInteractiveShell: Bool
}

public enum ShellEnvironmentError: Error, Sendable, Equatable {
    case invalidToolName(String)
    case shellFailed(exitCode: Int32?, signal: Int32?, timedOut: Bool)
}

/// SPEC §5.2. GUI apps do not inherit the terminal's PATH, so executables are resolved
/// once from the user's zsh and stored as absolute paths.
public enum ShellEnvironment {
    /// Variables copied from the host into children. Everything else is dropped, which is
    /// what keeps API-key variables away from the CLIs in subscription mode.
    public static let passthroughVariables = ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL"]

    static let systemPATH = "/usr/bin:/bin:/usr/sbin:/sbin"

    public static func childEnvironment(
        path: String,
        inheriting base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment: [String: String] = [:]
        for name in passthroughVariables {
            if let value = base[name] { environment[name] = value }
        }
        environment["PATH"] = path
        return environment
    }

    /// Asks zsh where each tool lives. Tries a login shell first (`-lc`, as specified); if
    /// anything is missing, retries as an interactive login shell (`-ilc`) and keeps
    /// whichever run found more. Missing tools are reported, not thrown.
    public static func resolve(
        tools: [String],
        shell: String = "/bin/zsh",
        timeout: Duration = .seconds(30),
        inheriting base: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> ShellResolution {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-".unicodeScalars)
        for tool in tools {
            let plainName = !tool.isEmpty && !tool.hasPrefix("-") && tool.unicodeScalars.allSatisfy { allowed.contains($0) }
            guard plainName else { throw ShellEnvironmentError.invalidToolName(tool) }
        }

        var best = try await probe(tools: tools, shell: shell, interactive: false, timeout: timeout, base: base)
        if !best.missing.isEmpty,
           let interactive = try? await probe(tools: tools, shell: shell, interactive: true, timeout: timeout, base: base),
           interactive.missing.count < best.missing.count {
            best = interactive
        }
        return best
    }

    private static func probe(
        tools: [String],
        shell: String,
        interactive: Bool,
        timeout: Duration,
        base: [String: String]
    ) async throws -> ShellResolution {
        // rc files can print anything, so the answer is fenced by one-time markers.
        let token = UUID().uuidString
        let begin = "__PLATFORM_ENV_BEGIN_\(token)__"
        let end = "__PLATFORM_ENV_END_\(token)__"
        // `whence -p` searches PATH only (ignores aliases and functions). The plain `whence`
        // fallback covers an alias that points straight at a binary; the host re-validates it.
        let script = """
        print -r -- "\(begin)"
        for t in "$@"; do
          p="$(whence -p -- "$t" 2>/dev/null)"
          [ -z "$p" ] && p="$(whence -- "$t" 2>/dev/null)"
          print -r -- "tool\t$t\t$p"
        done
        print -r -- "path\t$PATH"
        print -r -- "\(end)"
        """

        var environment = childEnvironment(path: systemPATH, inheriting: base)
        environment["TERM"] = "dumb"
        let home = environment["HOME"] ?? "/"

        let output = try await Subprocess.run(SpawnRequest(
            executable: shell,
            arguments: [interactive ? "-ilc" : "-lc", script, "platform-resolve"] + tools,
            cwd: FileManager.default.fileExists(atPath: home) ? home : "/",
            environment: environment,
            timeout: timeout
        ))

        guard !output.status.timedOut,
              let beginIndex = output.stdout.lastIndex(of: begin),
              let endIndex = output.stdout.lastIndex(of: end),
              beginIndex < endIndex
        else {
            throw ShellEnvironmentError.shellFailed(
                exitCode: output.status.exitCode,
                signal: output.status.signal,
                timedOut: output.status.timedOut
            )
        }

        var executables: [String: String] = [:]
        var path = ""
        for line in output.stdout[(beginIndex + 1)..<endIndex] {
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            if fields.count == 3, fields[0] == "tool", tools.contains(fields[1]) {
                if isExecutableFile(fields[2]) { executables[fields[1]] = fields[2] }
            } else if fields.count == 2, fields[0] == "path" {
                path = fields[1]
            }
        }
        return ShellResolution(
            executables: executables,
            missing: tools.filter { executables[$0] == nil },
            path: path,
            usedInteractiveShell: interactive
        )
    }

    static func isExecutableFile(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}

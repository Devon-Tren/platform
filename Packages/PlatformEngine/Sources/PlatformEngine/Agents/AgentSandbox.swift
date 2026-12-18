import Foundation
import PlatformKit

/// The sandbox Kimi Code and agents the user added always run in (`/usr/bin/sandbox-exec`, around the whole CLI and
/// everything it starts). Their CLIs approve their own tool calls when they run headless, so Platform confines the
/// process instead of trusting it:
/// - writes: temporary folders, the run's folder, the agent's own folders (its login, sessions and logs) and, only when
///   it works on a task, that task's worktree (never the worktree's `.git` link). Never Platform's worker scripts or
///   caches, and never `lockedPaths` inside its own folders: its settings and its program, which would run outside any
///   sandbox the next time the user starts the CLI themselves;
/// - reads: everything but credentials (SSH and GPG keys, cloud, Docker and GitHub logins, the other agents' logins)
///   and Platform's own data, except its own folders, the run's folder and the folder it works in (later rules win);
/// - network: open, so it can reach its own service; never Platform's own command-line socket (`ControlServer`).
/// Keychains stay readable: a CLI's own login may live there, and every item has its own access list.
enum AgentSandbox {
    static let executable = "/usr/bin/sandbox-exec"

    /// Credentials, relative to the home folder: SSH and GPG keys, cloud, Docker and GitHub logins, the agents' logins.
    static let credentials = [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config/gh", ".config/gcloud", ".netrc",
                              ".git-credentials", ".claude", ".claude.json", ".codex", ".kimi-code"]
    /// Platform's own data, relative to the home folder.
    static let platformData = ["Library/Application Support/Platform", "Library/Caches/Platform"]
    /// Credentials and Platform's data.
    static let secrets = credentials + platformData

    /// - Parameters:
    ///   - workingDirectory: where the CLI runs (the repository for a chat, the task's worktree for a worker).
    ///   - writesWorkingDirectory: true only for a worker.
    ///   - ownFolders: absolute folders of the agent's own (already checked: never the home folder or ~/Library).
    ///   - lockedPaths: absolute files or folders inside `ownFolders` it may never write.
    static func profile(home: String, runDirectory: String, workingDirectory: String?, writesWorkingDirectory: Bool,
                        ownFolders: [String], lockedPaths: [String] = []) -> String {
        func literal(_ path: String) -> String {
            "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        func real(_ path: String) -> String { ProfileAdapter.realPath(path) }
        func subpaths(_ paths: [String]) -> String { paths.map { "(subpath \(literal(real($0))))" }.joined(separator: " ") }

        var writable = ["/private/tmp", "/private/var/folders", runDirectory] + ownFolders
        var deniedWrites = [WorkerTools.root(home: home).path, home + "/Library/Caches/Platform"] + lockedPaths
        if writesWorkingDirectory, let workingDirectory {
            writable.append(workingDirectory)
            deniedWrites.append(workingDirectory + "/.git")
        }
        let readable = [runDirectory] + ownFolders + [workingDirectory].compactMap { $0 }
        // Platform's data hides its contents, not that its folders exist: a task's worktree lives inside it, and a CLI
        // that resolves the folder it runs in (Kimi Code does, as Node's `realpath` does) looks at every folder above
        // it. Hiding the folders themselves left Kimi unable to start there, answering nothing. Credentials stay hidden
        // entirely. A rule for one kind of read wins over `file-read*`, so the folders an agent may read are allowed both ways.
        return """
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* \(subpaths(writable)) (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (regex #"^/dev/ttys[0-9]+$") (regex #"^/dev/fd/"))
        (deny file-write* \(subpaths(deniedWrites)))
        (deny file-read* \(subpaths(credentials.map { home + "/" + $0 })))
        (deny file-read-data file-read-xattr \(subpaths(platformData.map { home + "/" + $0 })))
        (allow file-read* \(subpaths(readable)))
        (allow file-read-data file-read-xattr \(subpaths(readable)))
        (deny network-outbound \(subpaths(platformData.map { home + "/" + $0 + "/" + ControlSocket.folderName })))

        """
    }

    static func launch(executable: String, arguments: [String], profile: String) -> (executable: String, arguments: [String]) {
        (Self.executable, ["-p", profile, executable] + arguments)
    }
}

extension JSONText {
    /// The last complete JSON object in `text` (an agent without a schema option may print other lines before its
    /// report): braces inside strings don't count. Nil when there is none.
    static func lastObject(in text: String) -> String? {
        let bytes = Array(text.utf8)
        var spans: [ClosedRange<Int>] = []
        var depth = 0, start = 0, inString = false, escaped = false
        for (index, byte) in bytes.enumerated() {
            if inString {
                if escaped { escaped = false } else if byte == 0x5C { escaped = true } else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: if depth > 0 { inString = true }
            case 0x7B:
                if depth == 0 { start = index }
                depth += 1
            case 0x7D:
                guard depth > 0 else { continue }
                depth -= 1
                if depth == 0 { spans.append(start...index) }
            default: break
            }
        }
        for span in spans.reversed() {
            let candidate = String(decoding: bytes[span], as: UTF8.self)
            if (try? JSONSerialization.jsonObject(with: Data(candidate.utf8))) is [String: Any] { return candidate }
        }
        return nil
    }
}

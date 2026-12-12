import Foundation

// MARK: - Terminal

/// A command the host runs for you in the repository: a dev server, a script, a test run. It runs in a login
/// shell with your PATH, outside any agent sandbox, so it starts only when you run it or approve it.
public struct TerminalSession: Codable, Sendable, Hashable, Identifiable {
    public enum State: String, Codable, Sendable {
        case running, exited, failed, stopped
        public var label: String {
            switch self {
            case .running: "Running"
            case .exited: "Finished"
            case .failed: "Failed"
            case .stopped: "Stopped"
            }
        }
    }

    public var id: UUID
    public var command: String
    /// Absolute working directory.
    public var cwd: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var exitCode: Int32?
    public var state: State
    /// Local addresses the command printed ("http://localhost:5173/").
    public var urls: [String]
    /// Who asked for it; nil when you ran it yourself.
    public var requestedBy: String?
    public var lineCount: Int
    /// Lines that look like errors ("error", "Traceback", "panic:" …).
    public var errorCount: Int
    /// The last time the host fetched one of `urls`.
    public var lastCheck: URLCheck?

    public init(id: UUID = UUID(), command: String, cwd: String, startedAt: Date = Date(), state: State = .running,
                requestedBy: String? = nil) {
        self.id = id
        self.command = command
        self.cwd = cwd
        self.startedAt = startedAt
        self.state = state
        self.urls = []
        self.requestedBy = requestedBy
        self.lineCount = 0
        self.errorCount = 0
    }

    public var isRunning: Bool { state == .running }

    /// "npm run dev", shortened for lists.
    public var title: String {
        let line = command.split(separator: "\n").first.map(String.init) ?? command
        return line.count > 80 ? String(line.prefix(80)) + "…" : line
    }

    /// One line for prompts and lists: "npm run dev — running 4m, http://localhost:5173/, 2 error lines".
    public func summary(now: Date = Date()) -> String {
        var parts: [String] = []
        let seconds = Int((finishedAt ?? now).timeIntervalSince(startedAt))
        let duration = seconds < 60 ? "\(seconds)s" : seconds < 3_600 ? "\(seconds / 60)m" : "\(seconds / 3_600)h \(seconds / 60 % 60)m"
        switch state {
        case .running: parts.append("running \(duration)")
        case .exited: parts.append("finished in \(duration), exit 0")
        case .failed: parts.append("failed after \(duration)\(exitCode.map { ", exit \($0)" } ?? "")")
        case .stopped: parts.append("stopped after \(duration)")
        }
        if !urls.isEmpty { parts.append(urls.joined(separator: ", ")) }
        if errorCount > 0 { parts.append("\(errorCount) error line\(errorCount == 1 ? "" : "s")") }
        if let check = lastCheck { parts.append("last check: \(check.summary)") }
        return "`\(title)` — " + parts.joined(separator: ", ")
    }
}

/// The host fetched a local address and saw this.
public struct URLCheck: Codable, Sendable, Hashable {
    public var url: String
    public var statusCode: Int?
    public var title: String?
    public var bytes: Int
    public var milliseconds: Int
    public var error: String?
    public var checkedAt: Date

    public init(url: String, statusCode: Int? = nil, title: String? = nil, bytes: Int = 0, milliseconds: Int = 0,
                error: String? = nil, checkedAt: Date = Date()) {
        self.url = url
        self.statusCode = statusCode
        self.title = title
        self.bytes = bytes
        self.milliseconds = milliseconds
        self.error = error
        self.checkedAt = checkedAt
    }

    public var passed: Bool { error == nil && (statusCode.map { (200..<400).contains($0) } ?? false) }

    /// "200 OK in 41 ms, “Vite App”" or "connection refused".
    public var summary: String {
        if let error { return error }
        var text = statusCode.map { "HTTP \($0)" } ?? "no status"
        text += " in \(milliseconds) ms"
        if let title, !title.isEmpty { text += ", “\(title)”" }
        return text
    }
}

public enum TerminalText {
    /// Without colour codes and carriage-return redraws (progress bars keep only their last state).
    public static func clean(_ line: String) -> String {
        var text = line
        if let lastReturn = text.lastIndex(of: "\r"), text.index(after: lastReturn) < text.endIndex {
            text = String(text[text.index(after: lastReturn)...])
        }
        text = text.replacingOccurrences(of: #"\x{1B}\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\x{1B}\][^\x{07}\x{1B}]*(\x{07}|\x{1B}\\)"#, with: "", options: .regularExpression)
        return text.replacingOccurrences(of: "\r", with: "")
    }

    /// Local web addresses a dev server printed. 0.0.0.0 (listen on all interfaces) is reported as localhost.
    public static func localURLs(in line: String) -> [String] {
        let pattern = #"https?://(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]|[A-Za-z0-9-]+\.localhost)(:\d{2,5})?(/[^\s"'<>)\]]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(line.startIndex..., in: line)
        return regex.matches(in: line, range: range).compactMap { match in
            Range(match.range, in: line).map { String(line[$0]) }
        }
        .map { $0.replacingOccurrences(of: "://0.0.0.0", with: "://localhost").trimmingCharacters(in: CharacterSet(charactersIn: ".,;:")) }
    }

    /// Only these hosts can be fetched by "Check": the app never reaches out to the internet on its own.
    public static func isLocal(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"].contains(host) || host.hasSuffix(".localhost")
    }

    public static func isErrorLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        if lower.contains("0 errors") || lower.contains("no errors") || lower.contains("error: 0") { return false }
        let markers = ["error:", "error ", "[error]", "err!", "exception", "traceback (most recent call last)", "panic:",
                       "fatal:", "fatal error", "failed to compile", "uncaught", "eaddrinuse", "command not found",
                       "segmentation fault", "✘", "✗"]
        return markers.contains { lower.contains($0) }
    }

    /// Commands worth offering in a repository, best first: its dev servers and run scripts.
    public static func suggestions(root: String, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                                   read: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) -> [String] {
        func has(_ name: String) -> Bool { fileExists((root as NSString).appendingPathComponent(name)) }
        var out: [String] = []
        if let data = read((root as NSString).appendingPathComponent("package.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let scripts = object["scripts"] as? [String: Any] {
            let runner = has("pnpm-lock.yaml") ? "pnpm" : has("yarn.lock") ? "yarn" : (has("bun.lockb") || has("bun.lock")) ? "bun run" : "npm run"
            for name in ["dev", "start", "serve", "preview", "storybook", "test", "build", "lint"] where scripts[name] != nil {
                out.append(runner == "yarn" || runner == "pnpm" ? "\(runner) \(name)" : "\(runner) \(name)")
            }
        }
        if has("manage.py") { out.append("python3 manage.py runserver") }
        if has("bin/rails") { out.append("bin/rails server") }
        if has("Cargo.toml") { out.append("cargo run") }
        if has("go.mod") { out.append("go run .") }
        if has("Package.swift") { out.append(contentsOf: ["swift build", "swift test"]) }
        if has("docker-compose.yml") || has("compose.yaml") || has("docker-compose.yaml") { out.append("docker compose up") }
        if has("Makefile") { out.append("make") }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }
}

/// An AI in the chat asked the host to run a command. It runs only after you say yes, unless it is one you
/// already allowed for this repository (Settings, or "Always allow" on an earlier request).
public struct CommandRequest: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var command: String
    /// Why the AI wants it, in its words.
    public var reason: String
    public var requestedBy: String
    public var threadID: UUID?
    public var createdAt: Date

    public init(id: UUID = UUID(), command: String, reason: String, requestedBy: String, threadID: UUID?, createdAt: Date = Date()) {
        self.id = id
        self.command = command
        self.reason = reason
        self.requestedBy = requestedBy
        self.threadID = threadID
        self.createdAt = createdAt
    }
}

/// A command an AI asked Platform to run, written in its reply as a ```platform-run block.
public struct CommandAsk: Sendable, Hashable {
    public var command: String
    /// The sentence before the block, in the AI's words.
    public var reason: String

    public init(command: String, reason: String) {
        self.command = command
        self.reason = reason
    }

    public static let fence = "platform-run"
    public static let maxPerReply = 3

    /// The ```platform-run blocks in `text`, in order (at most `maxPerReply`).
    public static func parse(_ text: String) -> [CommandAsk] {
        var asks: [CommandAsk] = []
        var lines = text.components(separatedBy: "\n")[...]
        var before: [String] = []
        while let line = lines.popFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("```"), trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased() == fence else {
                before.append(line)
                continue
            }
            var body: [String] = []
            while let inner = lines.popFirst(), !inner.trimmingCharacters(in: .whitespaces).hasPrefix("```") { body.append(inner) }
            let command = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = before.reversed().first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?
                .trimmingCharacters(in: .whitespaces) ?? ""
            before = []
            if !command.isEmpty, !asks.contains(where: { $0.command == command }) {
                asks.append(CommandAsk(command: command, reason: String(reason.prefix(300))))
            }
            if asks.count == maxPerReply { break }
        }
        return asks
    }
}

import CryptoKit
import Foundation
import PlatformKit

/// Where one project's host-owned files live. Never inside the repository (SPEC §6, §7.1).
public struct ProjectPaths: Sendable, Equatable {
    public let root: URL

    public init(supportDirectory: URL, projectID: String) {
        root = supportDirectory.appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(projectID, isDirectory: true)
    }

    public var ledger: URL { root.appendingPathComponent("ledger.json") }
    public var projectMarkdown: URL { root.appendingPathComponent("PROJECT.md") }
    public var config: URL { root.appendingPathComponent("config.json") }
    public var conversation: URL { root.appendingPathComponent("conversation.json") }
    public var pendingMerge: URL { root.appendingPathComponent("pending-merge.json") }
    /// The plan waiting for approval, so quitting or updating the app doesn't lose it.
    public var proposedPlan: URL { root.appendingPathComponent("proposed-plan.json") }
    public var runs: URL { root.appendingPathComponent("runs", isDirectory: true) }
    public var worktrees: URL { root.appendingPathComponent("worktrees", isDirectory: true) }
    /// Chats and projects: `chats/index.json`, one file per chat, and a folder per project.
    public var chats: URL { root.appendingPathComponent("chats", isDirectory: true) }
    public var chatIndex: URL { chats.appendingPathComponent("index.json") }
    public func chatMessages(_ threadID: UUID) -> URL {
        chats.appendingPathComponent("threads", isDirectory: true).appendingPathComponent("\(threadID.uuidString).json")
    }
    public func chatAttachments(_ threadID: UUID) -> URL {
        chats.appendingPathComponent("attachments", isDirectory: true).appendingPathComponent(threadID.uuidString, isDirectory: true)
    }
    public func chatProject(_ folderID: UUID) -> URL {
        chats.appendingPathComponent("projects", isDirectory: true).appendingPathComponent(folderID.uuidString, isDirectory: true)
    }

    public func runDirectory(_ runID: UUID) -> URL { runs.appendingPathComponent(runID.uuidString, isDirectory: true) }
    public func worktree(_ taskID: UUID) -> URL { worktrees.appendingPathComponent(taskID.uuidString, isDirectory: true) }

    /// `sha256(realpath(repo root))`.
    public static func projectID(forRepositoryRoot root: String) -> String {
        let resolved = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        return SHA256.hash(data: Data(resolved.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static var defaultSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Platform", isDirectory: true)
    }
}

/// JSON files written with a temp file + rename, so a crash leaves the old file or the new
/// one, never a partial one.
public enum AtomicJSON {
    /// Match the whole-second precision of the ISO 8601 ledger encoding in memory.
    static func ledgerTimestamp() -> Date {
        Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    }

    public static func encoder(pretty: Bool = true) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder().encode(value).write(to: url, options: .atomic)
    }

    public static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try decoder().decode(type, from: Data(contentsOf: url))
    }
}

/// Written before a fast-forward merge and removed after the ledger records it (SPEC §6).
public struct MergeJournal: Codable, Sendable, Equatable {
    public var taskID: UUID
    public var targetBranch: String
    public var baseCommit: String
    public var candidateCommit: String
}

/// Per-Mac state that is not tied to one project.
struct AppState: Codable, Sendable {
    var lastRepository: String?
    var recentRepositories: [String] = []
}

public enum ConfigHash {
    /// Hash of everything that decides what code the host runs. An approval is bound to it.
    public static func compute(_ config: ProjectConfig) -> String {
        struct Relevant: Encodable {
            var setup: [CommandSpec]
            var verification: [CommandSpec]
            var mapd: ProjectConfig.MapdConfig
            var executables: [String: String]
            var childPATH: String
            var targetBranch: String
        }
        let relevant = Relevant(setup: config.setupCommands, verification: config.verificationCommands, mapd: config.mapd,
                                executables: config.executables, childPATH: config.childPATH, targetBranch: config.targetBranch)
        let data = (try? AtomicJSON.encoder(pretty: false).encode(relevant)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

import Foundation
import PlatformKit

/// Reads a data export from the Claude app or ChatGPT (Codex shares ChatGPT's), as the .zip the app sends or the
/// folder it unzips to. Neither format is documented and both have changed over time, so the reader is lenient: it
/// finds `conversations*.json` and `projects.json` wherever they sit, tells the apps apart by what's inside (Claude's
/// chats have `chat_messages`, ChatGPT's a `mapping` tree), reads every field as optional and skips what it can't
/// read. Only the JSON files are unzipped, into a temporary folder that is removed afterwards; nothing is sent anywhere.
enum ChatExportReader {
    struct Message: Equatable {
        var fromUser: Bool
        var text: String
        var date: Date?
    }

    struct Conversation {
        var chat: ChatExport.Chat
        var messages: [Message]
    }

    struct ProjectData {
        var project: ChatExport.Project
        var instructions: String?
        var documents: [(name: String, text: String)]
    }

    struct Loaded {
        var export: ChatExport
        var conversations: [Conversation]
        var projects: [ProjectData]
    }

    static let notAnExport = "This doesn't look like a Claude app or ChatGPT data export: there's no conversations.json or projects.json in it."

    static func load(_ path: String) throws -> Loaded {
        let (files, cleanUp) = try jsonFiles(path)
        defer { cleanUp() }
        var conversations: [RawConversation] = []
        var projects: [RawProject] = []
        for file in files {
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            if file.lastPathComponent.lowercased() == "projects.json" {
                projects += decodeList(RawProject.self, from: data, wrappedIn: "projects")
            } else {
                conversations += decodeList(RawConversation.self, from: data, wrappedIn: "conversations")
            }
        }
        let claude = conversations.filter { $0.chatMessages != nil }.count
        let chatgpt = conversations.filter { $0.mapping != nil }.count
        guard claude + chatgpt > 0 || !projects.isEmpty else { throw EngineError(notAnExport) }
        let app: ChatExport.App = chatgpt > claude ? .chatgpt : .claude

        var read: [Conversation] = conversations.compactMap { $0.chatMessages != nil ? claudeConversation($0) : chatGPTConversation($0) }
        read.sort { ($0.chat.updatedAt ?? .distantPast) > ($1.chat.updatedAt ?? .distantPast) }
        var projectData = projects.compactMap(project)
        if app == .chatgpt {
            // ChatGPT's projects aren't listed, and aren't named, in the export; their chats carry the project's id.
            let grouped = Dictionary(grouping: read.filter { $0.chat.projectID != nil }, by: { $0.chat.projectID! })
            for (id, chats) in grouped where !projectData.contains(where: { $0.project.id == id }) {
                projectData.append(ProjectData(project: ChatExport.Project(id: id, name: "", updatedAt: chats.compactMap(\.chat.updatedAt).max()),
                                               instructions: nil, documents: []))
            }
        }
        projectData.sort { ($0.project.updatedAt ?? .distantPast) > ($1.project.updatedAt ?? .distantPast) }
        let export = ChatExport(path: path, app: app, projects: projectData.map(\.project), chats: read.map(\.chat))
        return Loaded(export: export, conversations: read, projects: projectData)
    }

    // MARK: Files

    /// The export's JSON files, and how to remove what was unzipped for them.
    static func jsonFiles(_ path: String) throws -> (files: [URL], cleanUp: () -> Void) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw EngineError("\((path as NSString).lastPathComponent) is no longer on this Mac.")
        }
        if isDirectory.boolValue {
            let files = wanted(in: URL(fileURLWithPath: path), depth: 3)
            guard !files.isEmpty else { throw EngineError(notAnExport) }
            return (files, {})
        }
        guard path.lowercased().hasSuffix(".zip") else {
            throw EngineError("Choose the .zip the app sent you, or the folder it unzips to.")
        }
        let entries = try run(["-Z1", path]).split(whereSeparator: \.isNewline).map(String.init).filter(isWanted)
        guard !entries.isEmpty else { throw EngineError(notAnExport) }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("platform-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let cleanUp: () -> Void = { try? FileManager.default.removeItem(at: temporary) }
        do {
            // Entry names are passed as they are: unzip matches them literally unless they hold wildcards, which these don't.
            _ = try run(["-qq", "-o", path] + entries + ["-d", temporary.path])
        } catch {
            cleanUp()
            throw error
        }
        return (wanted(in: temporary, depth: 4), cleanUp)
    }

    static func isWanted(_ entry: String) -> Bool {
        if entry.hasPrefix("__MACOSX") || entry.hasSuffix("/") { return false }
        let name = (entry as NSString).lastPathComponent.lowercased()
        guard !name.hasPrefix("."), !name.contains("*"), !name.contains("?"), !name.contains("[") else { return false }
        return name == "projects.json" || (name.hasPrefix("conversations") && name.hasSuffix(".json"))
    }

    private static func wanted(in directory: URL, depth: Int) -> [URL] {
        guard depth >= 0, let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        var found: [URL] = []
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                found += wanted(in: item, depth: depth - 1)
            } else if isWanted(item.path) {
                found.append(item)
            }
        }
        return found
    }

    /// `/usr/bin/unzip` with these arguments; its output.
    private static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw EngineError("Couldn't open the export: it isn't a readable .zip (unzip exited \(process.terminationStatus)).")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// A JSON array of these (or an object holding one under `key`), keeping the elements that could be read.
    static func decodeList<T: Decodable>(_ type: T.Type, from data: Data, wrappedIn key: String) -> [T] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if let list = try? decoder.decode([Lenient<T>].self, from: data) { return list.compactMap(\.value) }
        if let wrapped = try? decoder.decode([String: [Lenient<T>]].self, from: data), let list = wrapped[key] {
            return list.compactMap(\.value)
        }
        return []
    }

    // MARK: Claude

    private static func claudeConversation(_ raw: RawConversation) -> Conversation? {
        let messages: [Message] = (raw.chatMessages ?? []).compactMap { message in
            var text = message.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty {
                text = (message.content ?? []).filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let attached = ((message.attachments ?? []) + (message.files ?? [])).compactMap(\.fileName).filter { !$0.isEmpty }
            if !attached.isEmpty { text += (text.isEmpty ? "" : "\n") + "[Attached: \(attached.joined(separator: ", "))]" }
            guard !text.isEmpty else { return nil }
            return Message(fromUser: message.sender != "assistant", text: text, date: date(message.createdAt))
        }
        guard !messages.isEmpty, let id = raw.uuid ?? raw.id else { return nil }
        let updated = date(raw.updatedAt) ?? messages.compactMap(\.date).max() ?? date(raw.createdAt)
        return Conversation(chat: chat(id: id, title: raw.name, projectID: raw.projectUuid ?? raw.project?.uuid, messages: messages,
                                       updatedAt: updated), messages: messages)
    }

    private static func project(_ raw: RawProject) -> ProjectData? {
        guard let id = raw.uuid ?? raw.id, let name = (raw.name ?? "").nilIfBlank else { return nil }
        let instructions = (raw.promptTemplate ?? raw.instructions ?? raw.customInstructions)?.nilIfBlank
        let documents: [(name: String, text: String)] = (raw.docs ?? raw.files ?? []).compactMap { doc in
            guard let text = (doc.content ?? doc.text ?? doc.extractedContent)?.nilIfBlank else { return nil }
            return (doc.filename ?? doc.fileName ?? doc.name ?? "Untitled.txt", text)
        }
        let project = ChatExport.Project(id: id, name: name, summary: raw.description?.nilIfBlank, hasInstructions: instructions != nil,
                                         documents: documents.map(\.name), updatedAt: date(raw.updatedAt) ?? date(raw.createdAt))
        return ProjectData(project: project, instructions: instructions, documents: documents)
    }

    // MARK: ChatGPT

    private static func chatGPTConversation(_ raw: RawConversation) -> Conversation? {
        guard let mapping = raw.mapping, let id = raw.conversationId ?? raw.id ?? raw.uuid else { return nil }
        // The branch shown in the app: from the current node back to the root.
        var cursor = raw.currentNode.flatMap { mapping[$0] != nil ? $0 : nil }
            ?? mapping.filter { ($0.value.children ?? []).isEmpty }.max { ($0.value.message?.createTime ?? 0) < ($1.value.message?.createTime ?? 0) }?.key
        var branch: [GPTMessage] = []
        var seen = Set<String>()
        while let key = cursor, let node = mapping[key], seen.insert(key).inserted {
            if let message = node.message { branch.append(message) }
            cursor = node.parent
        }
        let messages: [Message] = branch.reversed().compactMap { message in
            let role = message.author?.role
            guard role == "user" || role == "assistant", message.metadata?.isVisuallyHiddenFromConversation != true else { return nil }
            if role == "assistant", let recipient = message.recipient, recipient != "all" { return nil }   // a call to a tool
            guard let content = message.content, ["text", "multimodal_text", nil].contains(content.contentType) else { return nil }
            let text = ((content.parts ?? []).compactMap(\.text) + [content.text].compactMap { $0 })
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return Message(fromUser: role == "user", text: text, date: message.createTime.map(Date.init(timeIntervalSince1970:)))
        }
        guard !messages.isEmpty else { return nil }
        let project = raw.gizmoId.flatMap { $0.hasPrefix("g-p-") || raw.gizmoType == "snorlax" ? $0 : nil }
        let updated = raw.updateTime.map(Date.init(timeIntervalSince1970:)) ?? messages.compactMap(\.date).max()
        return Conversation(chat: chat(id: id, title: raw.title, projectID: project, messages: messages, updatedAt: updated), messages: messages)
    }

    // MARK: Shared

    private static func chat(id: String, title: String?, projectID: String?, messages: [Message], updatedAt: Date?) -> ChatExport.Chat {
        let firstAsk = messages.first { $0.fromUser }?.text ?? ""
        let oneLine = firstAsk.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("[Attached: ") }.joined(separator: " ")
        let title = title?.nilIfBlank ?? (oneLine.isEmpty ? "Untitled chat" : String(oneLine.prefix(60)))
        return ChatExport.Chat(id: id, title: title, projectID: projectID, messageCount: messages.count, updatedAt: updatedAt,
                               preview: String(oneLine.prefix(160)))
    }

    private nonisolated(unsafe) static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let iso = ISO8601DateFormatter()

    static func date(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        return isoFractional.date(from: text) ?? iso.date(from: text)
    }
}

// MARK: - What the exports hold (every field optional)

/// Decodes a `T`, or nothing when this element can't be read, so one odd chat doesn't stop the rest.
struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

private extension KeyedDecodingContainer {
    func optional<T: Decodable>(_ key: Key) -> T? { (try? decodeIfPresent(T.self, forKey: key)) ?? nil }
}

struct RawConversation: Decodable {
    var uuid, id, conversationId, name, title, summary, createdAt, updatedAt, projectUuid, currentNode, gizmoId, gizmoType: String?
    var project: Reference?
    var createTime, updateTime: Double?
    var chatMessages: [ClaudeMessage]?
    var mapping: [String: GPTNode]?

    struct Reference: Decodable { var uuid: String? }

    enum CodingKeys: String, CodingKey {
        case uuid, id, conversationId, name, title, summary, createdAt, updatedAt, projectUuid, currentNode, gizmoId, gizmoType
        case project, createTime, updateTime, chatMessages, mapping
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uuid = c.optional(.uuid); id = c.optional(.id); conversationId = c.optional(.conversationId)
        name = c.optional(.name); title = c.optional(.title); summary = c.optional(.summary)
        createdAt = c.optional(.createdAt); updatedAt = c.optional(.updatedAt); projectUuid = c.optional(.projectUuid)
        currentNode = c.optional(.currentNode); gizmoId = c.optional(.gizmoId); gizmoType = c.optional(.gizmoType)
        project = c.optional(.project); createTime = c.optional(.createTime); updateTime = c.optional(.updateTime)
        chatMessages = (c.optional(.chatMessages) as [Lenient<ClaudeMessage>]?)?.compactMap(\.value)
        mapping = (c.optional(.mapping) as [String: Lenient<GPTNode>]?)?.compactMapValues(\.value)
    }
}

struct ClaudeMessage: Decodable {
    var sender, text, createdAt: String?
    var content: [Block]?
    var attachments, files: [Attachment]?

    struct Block: Decodable {
        var type, text: String?
        enum CodingKeys: String, CodingKey { case type, text }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = c.optional(.type); text = c.optional(.text)
        }
    }

    struct Attachment: Decodable {
        var fileName: String?
        enum CodingKeys: String, CodingKey { case fileName }
        init(from decoder: Decoder) throws { fileName = try decoder.container(keyedBy: CodingKeys.self).optional(.fileName) }
    }

    enum CodingKeys: String, CodingKey { case sender, text, createdAt, content, attachments, files }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sender = c.optional(.sender); text = c.optional(.text); createdAt = c.optional(.createdAt)
        content = (c.optional(.content) as [Lenient<Block>]?)?.compactMap(\.value)
        attachments = (c.optional(.attachments) as [Lenient<Attachment>]?)?.compactMap(\.value)
        files = (c.optional(.files) as [Lenient<Attachment>]?)?.compactMap(\.value)
    }
}

struct GPTNode: Decodable {
    var message: GPTMessage?
    var parent: String?
    var children: [String]?

    enum CodingKeys: String, CodingKey { case message, parent, children }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = c.optional(.message); parent = c.optional(.parent); children = c.optional(.children)
    }
}

struct GPTMessage: Decodable {
    var author: Author?
    var content: Content?
    var createTime: Double?
    var recipient: String?
    var metadata: Metadata?

    struct Author: Decodable { var role: String? }

    struct Content: Decodable {
        var contentType: String?
        var parts: [Part]?
        var text: String?
        enum CodingKeys: String, CodingKey { case contentType, parts, text }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            contentType = c.optional(.contentType); parts = c.optional(.parts); text = c.optional(.text)
        }
    }

    /// A part of a message: text, or something else (an image, a file) that is skipped.
    struct Part: Decodable {
        var text: String?
        init(from decoder: Decoder) throws { text = try? decoder.singleValueContainer().decode(String.self) }
    }

    struct Metadata: Decodable {
        var isVisuallyHiddenFromConversation: Bool?
        enum CodingKeys: String, CodingKey { case isVisuallyHiddenFromConversation }
        init(from decoder: Decoder) throws {
            isVisuallyHiddenFromConversation = try decoder.container(keyedBy: CodingKeys.self).optional(.isVisuallyHiddenFromConversation)
        }
    }

    enum CodingKeys: String, CodingKey { case author, content, createTime, recipient, metadata }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        author = c.optional(.author); content = c.optional(.content); createTime = c.optional(.createTime)
        recipient = c.optional(.recipient); metadata = c.optional(.metadata)
    }
}

struct RawProject: Decodable {
    var uuid, id, name, description, promptTemplate, instructions, customInstructions, createdAt, updatedAt: String?
    var docs, files: [Doc]?

    struct Doc: Decodable {
        var filename, fileName, name, content, text, extractedContent: String?
        enum CodingKeys: String, CodingKey { case filename, fileName, name, content, text, extractedContent }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            filename = c.optional(.filename); fileName = c.optional(.fileName); name = c.optional(.name)
            content = c.optional(.content); text = c.optional(.text); extractedContent = c.optional(.extractedContent)
        }
    }

    enum CodingKeys: String, CodingKey {
        case uuid, id, name, description, promptTemplate, instructions, customInstructions, createdAt, updatedAt, docs, files
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uuid = c.optional(.uuid); id = c.optional(.id); name = c.optional(.name); description = c.optional(.description)
        promptTemplate = c.optional(.promptTemplate); instructions = c.optional(.instructions); customInstructions = c.optional(.customInstructions)
        createdAt = c.optional(.createdAt); updatedAt = c.optional(.updatedAt)
        docs = (c.optional(.docs) as [Lenient<Doc>]?)?.compactMap(\.value)
        files = (c.optional(.files) as [Lenient<Doc>]?)?.compactMap(\.value)
    }
}

extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

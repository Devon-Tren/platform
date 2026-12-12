import Foundation

// MARK: - Artifacts

/// Something an AI made in a chat that is worth keeping on its own: a page or prototype (```html), an SVG,
/// a diagram (```mermaid) or a chart (```chart). Platform lists them across chats so they can be opened
/// full-size, saved and reused without scrolling back.
public struct Artifact: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case page, svg, diagram, chart

        public var label: String {
            switch self {
            case .page: "Page"
            case .svg: "SVG"
            case .diagram: "Diagram"
            case .chart: "Chart"
            }
        }

        /// The file extension used when saving.
        public var fileExtension: String {
            switch self {
            case .page: "html"
            case .svg: "svg"
            case .diagram: "mmd"
            case .chart: "json"
            }
        }
    }

    /// "<message id>-<index of the block in the message>": stable across reloads.
    public var id: String
    public var kind: Kind
    public var title: String
    public var source: String
    public var threadID: UUID
    public var threadTitle: String
    public var messageID: UUID
    public var createdAt: Date
    public var provider: AgentProvider?

    public init(id: String, kind: Kind, title: String, source: String, threadID: UUID, threadTitle: String,
                messageID: UUID, createdAt: Date, provider: AgentProvider?) {
        self.id = id
        self.kind = kind
        self.title = title
        self.source = source
        self.threadID = threadID
        self.threadTitle = threadTitle
        self.messageID = messageID
        self.createdAt = createdAt
        self.provider = provider
    }
}

public enum ArtifactExtractor {
    /// The artifacts in one assistant message, in order. Small or unfinished blocks are skipped.
    public static func extract(_ message: ChatMessage, threadID: UUID, threadTitle: String) -> [Artifact] {
        guard message.role == .assistant, message.text.contains("```") else { return [] }
        var out: [Artifact] = []
        var heading: String?
        var lastLine: String?
        var lines = message.text.components(separatedBy: "\n")[...]
        var index = 0
        while let line = lines.popFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                heading = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                lastLine = nil
                continue
            }
            guard trimmed.hasPrefix("```") else {
                if !trimmed.isEmpty { lastLine = trimmed }
                continue
            }
            let fence = String(trimmed.prefix { $0 == "`" })
            let language = trimmed.dropFirst(fence.count).trimmingCharacters(in: .whitespaces).lowercased()
            var body: [String] = []
            var closed = false
            while let inner = lines.popFirst() {
                if inner.trimmingCharacters(in: .whitespaces) == fence { closed = true; break }
                body.append(inner)
            }
            let source = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            defer { index += 1 }
            guard closed, let kind = kind(language: language, source: source) else { continue }
            var title = title(kind: kind, source: source, heading: heading, lastLine: lastLine, threadTitle: threadTitle)
            let repeats = out.filter { $0.title == title || $0.title.hasPrefix(title + " (") }.count
            if repeats > 0 { title += " (\(repeats + 1))" }
            lastLine = nil
            out.append(Artifact(id: "\(message.id.uuidString)-\(index)", kind: kind, title: title, source: source,
                                threadID: threadID, threadTitle: threadTitle, messageID: message.id,
                                createdAt: message.timestamp, provider: message.provider))
        }
        return out
    }

    public static func kind(language: String, source: String) -> Artifact.Kind? {
        let start = source.prefix(400).lowercased()
        switch language {
        case "mermaid": return source.count >= 20 ? .diagram : nil
        case "chart", "json chart": return .chart
        case "svg": return .svg
        case "xml" where start.hasPrefix("<svg"): return .svg
        case "html", "htm":
            if start.hasPrefix("<svg") { return .svg }
            // A snippet is code; a page has a document or enough markup to stand on its own.
            let isPage = start.contains("<!doctype") || start.contains("<html") || start.contains("<body")
                || (source.count > 600 && (start.contains("<style") || start.contains("<div") || start.contains("<main")))
            return isPage ? .page : nil
        default: return nil
        }
    }

    static func title(kind: Artifact.Kind, source: String, heading: String?, lastLine: String?, threadTitle: String) -> String {
        if kind == .page, let range = source.range(of: #"<title[^>]*>([^<]{1,120})</title>"#, options: [.regularExpression, .caseInsensitive]) {
            let tag = source[range]
            if let open = tag.firstIndex(of: ">"), let close = tag.range(of: "</", options: .backwards) {
                let text = tag[tag.index(after: open)..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        if kind == .chart, let data = source.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let title = object["title"] as? String, !title.isEmpty {
            return title
        }
        // A short label right above the block ("**Request flow**", "The new schema:") names it better than the section.
        if let lastLine {
            let clean = lastLine.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " :"))
            let isLabel = lastLine.hasPrefix("**") || lastLine.hasSuffix(":")
            if isLabel, (4...70).contains(clean.count) { return clean }
        }
        if let heading, !heading.isEmpty { return String(heading.prefix(80)) }
        if let lastLine {
            let clean = lastLine.replacingOccurrences(of: "*", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " :"))
            if clean.count >= 4 { return clean.count > 80 ? String(clean.prefix(80)) + "…" : clean }
        }
        return "\(kind.label) in “\(threadTitle)”"
    }
}

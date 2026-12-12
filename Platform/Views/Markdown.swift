import AppKit
import SwiftUI
import PlatformKit

// MARK: - Blocks

/// One block of a Markdown reply.
indirect enum MarkdownBlock: Hashable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case list(ordered: Bool, start: Int, items: [MarkdownListItem])
    case quote([MarkdownBlock])
    /// `closed` is false while the reply is still streaming in and the fence has not ended.
    case code(language: String, body: String, closed: Bool)
    case table(header: [String], alignments: [TextAlignment], rows: [[String]])
    case rule
    case image(alt: String, source: String)
}

struct MarkdownListItem: Hashable {
    var text: String
    /// Task-list items: `- [ ]` and `- [x]`.
    var checked: Bool?
    var children: [MarkdownBlock]
}

/// GitHub-flavoured Markdown, block level: headings, paragraphs, nested lists, task lists, quotes,
/// fenced code, tables, rules and images. Inline styles are left to `AttributedString`.
enum MarkdownParser {
    static func parse(_ text: String) -> [MarkdownBlock] {
        parse(lines: text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))
    }

    static func parse(lines: [String]) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { i += 1; continue }

            if let fence = fence(trimmed) {
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                var closed = false
                i += 1
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix(fence), t.allSatisfy({ $0 == fence.first }) { closed = true; i += 1; break }
                    body.append(lines[i])
                    i += 1
                }
                blocks.append(.code(language: language.lowercased(), body: dedent(body).joined(separator: "\n"), closed: closed))
                continue
            }
            if let heading = heading(trimmed) {
                blocks.append(heading)
                i += 1
                continue
            }
            if isRule(trimmed) {
                blocks.append(.rule)
                i += 1
                continue
            }
            if trimmed.contains("|"), i + 1 < lines.count, let alignments = separator(lines[i + 1]) {
                let header = cells(trimmed)
                var rows: [[String]] = []
                i += 2
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty, t.contains("|") else { break }
                    rows.append(cells(t))
                    i += 1
                }
                let width = max(header.count, alignments.count)
                func pad(_ row: [String]) -> [String] { Array((row + Array(repeating: "", count: max(0, width - row.count))).prefix(width)) }
                blocks.append(.table(header: pad(header),
                                     alignments: Array((alignments + Array(repeating: .leading, count: width)).prefix(width)),
                                     rows: rows.map(pad)))
                continue
            }
            if trimmed.hasPrefix(">") {
                var inner: [String] = []
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var rest = t.dropFirst()
                    if rest.hasPrefix(" ") { rest = rest.dropFirst() }
                    inner.append(String(rest))
                    i += 1
                }
                blocks.append(.quote(parse(lines: inner)))
                continue
            }
            if let first = listMarker(line) {
                var items: [MarkdownListItem] = []
                var current: (text: [String], checked: Bool?, body: [String])?
                let baseIndent = first.indent
                func finish() {
                    guard let c = current else { return }
                    items.append(MarkdownListItem(text: c.text.joined(separator: "\n"), checked: c.checked, children: parse(lines: dedent(c.body))))
                    current = nil
                }
                while i < lines.count {
                    let l = lines[i]
                    let t = l.trimmingCharacters(in: .whitespaces)
                    if t.isEmpty {
                        // A blank line ends the list unless the list (or this item) continues after it.
                        var j = i + 1
                        while j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).isEmpty { j += 1 }
                        guard j < lines.count else { i = j; break }
                        if let m = listMarker(lines[j]), m.indent >= baseIndent, m.ordered == first.ordered || m.indent > baseIndent {
                            current?.body.append("")
                            i = j
                            continue
                        }
                        if indentation(lines[j]) > baseIndent + 1 { current?.body.append(""); i = j; continue }
                        break
                    }
                    if let m = listMarker(l), m.indent <= baseIndent + 1 {
                        guard m.ordered == first.ordered else { break }
                        finish()
                        current = (text: [m.text], checked: m.checked, body: [])
                        i += 1
                        continue
                    }
                    if indentation(l) > baseIndent || listMarker(l) != nil {
                        if current?.body.isEmpty == true, listMarker(l) == nil, fence(t) == nil {
                            current?.text.append(t)   // a wrapped line of the item's own text
                        } else {
                            current?.body.append(l)
                        }
                        i += 1
                        continue
                    }
                    // A lazy continuation line of the item's paragraph.
                    if current != nil, current?.body.isEmpty == true, !startsBlock(t) {
                        current?.text.append(t)
                        i += 1
                        continue
                    }
                    break
                }
                finish()
                blocks.append(.list(ordered: first.ordered, start: first.number, items: items))
                continue
            }
            if let image = imageLine(trimmed) {
                blocks.append(image)
                i += 1
                continue
            }
            var paragraph: [String] = [trimmed]
            i += 1
            while i < lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t.isEmpty || startsBlock(t) || listMarker(lines[i]) != nil { break }
                if t.contains("|"), i + 1 < lines.count, separator(lines[i + 1]) != nil { break }
                paragraph.append(t)
                i += 1
            }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
        }
        return blocks
    }

    // MARK: Pieces

    private static func fence(_ t: String) -> String? {
        if t.hasPrefix("```") { return String(t.prefix { $0 == "`" }) }
        if t.hasPrefix("~~~") { return String(t.prefix { $0 == "~" }) }
        return nil
    }

    private static func heading(_ t: String) -> MarkdownBlock? {
        let hashes = t.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), t.count == hashes || t.dropFirst(hashes).first == " " else { return nil }
        var text = t.dropFirst(hashes).trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("#") { text.removeLast() }
        return .heading(level: hashes, text: text.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ t: String) -> Bool {
        let compact = t.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let c = compact.first, "-*_".contains(c) else { return false }
        return compact.allSatisfy { $0 == c }
    }

    private static func startsBlock(_ t: String) -> Bool {
        fence(t) != nil || heading(t) != nil || isRule(t) || t.hasPrefix(">") || imageLine(t) != nil
    }

    /// `|---|:--:|--:|` → alignments, or nil when the line is not a table separator.
    private static func separator(_ line: String) -> [TextAlignment]? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-"), t.allSatisfy({ "|:- \t".contains($0) }) else { return nil }
        let parts = cells(t)
        guard !parts.isEmpty, parts.allSatisfy({ $0.contains("-") }) else { return nil }
        return parts.map { p in
            let left = p.hasPrefix(":"), right = p.hasSuffix(":")
            return left && right ? .center : right ? .trailing : .leading
        }
    }

    /// Splits a table row on unescaped pipes outside inline code.
    static func cells(_ row: String) -> [String] {
        var t = row.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|"), !t.hasSuffix("\\|") { t.removeLast() }
        var out: [String] = []
        var cell = ""
        var inCode = false
        var previous: Character = " "
        for ch in t {
            if ch == "`" { inCode.toggle() }
            if ch == "|", !inCode, previous != "\\" {
                out.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else if ch == "|", previous == "\\" {
                cell.removeLast()
                cell.append(ch)
            } else {
                cell.append(ch)
            }
            previous = ch
        }
        out.append(cell.trimmingCharacters(in: .whitespaces))
        return out
    }

    struct Marker { var indent: Int; var ordered: Bool; var number: Int; var text: String; var checked: Bool? }

    static func listMarker(_ line: String) -> Marker? {
        let indent = indentation(line)
        let t = line.trimmingCharacters(in: .whitespaces)
        var ordered = false
        var number = 1
        var rest: Substring
        if let c = t.first, "-*+".contains(c), t.dropFirst().first == " " {
            rest = t.dropFirst(2)
        } else {
            let digits = t.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count <= 4 else { return nil }
            let after = t.dropFirst(digits.count)
            guard let d = after.first, d == "." || d == ")", after.dropFirst().first == " " else { return nil }
            ordered = true
            number = Int(digits) ?? 1
            rest = after.dropFirst(2)
        }
        var checked: Bool?
        if rest.hasPrefix("[ ] ") { checked = false; rest = rest.dropFirst(4) }
        else if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") { checked = true; rest = rest.dropFirst(4) }
        return Marker(indent: indent, ordered: ordered, number: number, text: String(rest), checked: checked)
    }

    static func indentation(_ line: String) -> Int {
        var n = 0
        for ch in line {
            if ch == " " { n += 1 } else if ch == "\t" { n += 4 } else { break }
        }
        return n
    }

    private static func dedent(_ lines: [String]) -> [String] {
        let indents = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(indentation)
        guard let least = indents.min(), least > 0 else { return lines }
        return lines.map { line in
            var dropped = 0
            var index = line.startIndex
            while index < line.endIndex, dropped < least, line[index] == " " || line[index] == "\t" {
                dropped += line[index] == "\t" ? 4 : 1
                index = line.index(after: index)
            }
            return String(line[index...])
        }
    }

    private static func imageLine(_ t: String) -> MarkdownBlock? {
        guard t.hasPrefix("!["), t.hasSuffix(")"), let close = t.range(of: "]("),
              !t[t.index(t.startIndex, offsetBy: 2)..<close.lowerBound].contains("]") else { return nil }
        let alt = String(t[t.index(t.startIndex, offsetBy: 2)..<close.lowerBound])
        var source = String(t[close.upperBound..<t.index(before: t.endIndex)]).trimmingCharacters(in: .whitespaces)
        if let space = source.firstIndex(of: " ") { source = String(source[..<space]) }   // drop a "title"
        if source.hasPrefix("<"), source.hasSuffix(">") { source = String(source.dropFirst().dropLast()) }
        return source.isEmpty ? nil : .image(alt: alt, source: source)
    }

    // MARK: Inline

    /// Inline Markdown (bold, italic, code, links, strikethrough) with Platform's colours.
    static func inline(_ s: String) -> AttributedString {
        let cleaned = s.replacingOccurrences(of: "<br>", with: "\n").replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n")
        var out = (try? AttributedString(markdown: cleaned, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(cleaned)
        for run in out.runs where run.inlinePresentationIntent?.contains(.code) == true {
            out[run.range].foregroundColor = Palette.accentBright
            out[run.range].backgroundColor = Palette.accent.opacity(0.10)
        }
        for run in out.runs where run.link != nil {
            out[run.range].foregroundColor = Palette.accent
            out[run.range].underlineStyle = .single
        }
        return out
    }
}

// MARK: - View

/// Where relative image paths in a reply are looked up: the open repository.
private struct MarkdownBaseDirectoryKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    var markdownBaseDirectory: String? {
        get { self[MarkdownBaseDirectoryKey.self] }
        set { self[MarkdownBaseDirectoryKey.self] = newValue }
    }
}

/// A Markdown reply, rendered like ChatGPT or Claude: real tables, lists, quotes, code blocks, and
/// diagrams, charts and SVG drawn natively from fenced blocks.
struct RichText: View {
    let text: String
    var size: CGFloat = 14
    /// While a reply streams in, unfinished diagram and chart blocks show as code.
    var streaming = false

    var body: some View {
        BlockStack(blocks: MarkdownParser.parse(text), size: size, streaming: streaming)
    }
}

private struct BlockStack: View {
    let blocks: [MarkdownBlock]
    let size: CGFloat
    let streaming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.85) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                BlockView(block: block, size: size, streaming: streaming, first: index == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct BlockView: View {
    let block: MarkdownBlock
    let size: CGFloat
    let streaming: Bool
    let first: Bool

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(MarkdownParser.inline(text))
                .font(.system(size: level == 1 ? size + 6 : level == 2 ? size + 3 : size + 1, weight: .semibold))
                .foregroundStyle(Palette.text)
                .padding(.top, first ? 0 : (level <= 2 ? 8 : 4))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .paragraph(let text):
            Text(MarkdownParser.inline(text)).font(.system(size: size)).foregroundStyle(Palette.text).lineSpacing(size * 0.28)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        case .list(let ordered, let start, let items):
            ListBlock(ordered: ordered, start: start, items: items, size: size, streaming: streaming)
        case .quote(let blocks):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5).fill(Palette.accent.opacity(0.5)).frame(width: 3)
                BlockStack(blocks: blocks, size: size, streaming: streaming).opacity(0.85)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let language, let body, let closed):
            CodeFence(language: language, code: body, ready: closed || !streaming)
        case .table(let header, let alignments, let rows):
            TableBlock(header: header, alignments: alignments, rows: rows, size: size)
        case .rule:
            Rectangle().fill(Palette.hairline).frame(height: 1).padding(.vertical, 4)
        case .image(let alt, let source):
            MarkdownImage(alt: alt, source: source)
        }
    }
}

private struct ListBlock: View {
    let ordered: Bool
    let start: Int
    let items: [MarkdownListItem]
    let size: CGFloat
    let streaming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.45) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    marker(index: index, item: item)
                    VStack(alignment: .leading, spacing: size * 0.45) {
                        Text(MarkdownParser.inline(item.text)).font(.system(size: size)).foregroundStyle(Palette.text)
                            .lineSpacing(size * 0.28).textSelection(.enabled)
                            .strikethrough(item.checked == true, color: Palette.textFaint)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !item.children.isEmpty {
                            BlockStack(blocks: item.children, size: size, streaming: streaming)
                        }
                    }
                }
            }
        }
        .padding(.leading, 4)
    }

    @ViewBuilder private func marker(index: Int, item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square").font(.system(size: size - 1))
                .foregroundStyle(checked ? Palette.accent : Palette.textFaint)
        } else if ordered {
            Text("\(start + index).").font(.system(size: size, weight: .medium).monospacedDigit()).foregroundStyle(Palette.textMuted)
                .frame(minWidth: 18, alignment: .trailing)
        } else {
            Circle().fill(Palette.lavenderGray).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { d in d[.bottom] + size * 0.3 }
                .frame(width: 12)
        }
    }
}

/// A Markdown table drawn as a grid: header row, hairlines between rows, alignment from the separator row.
private struct TableBlock: View {
    let header: [String]
    let alignments: [TextAlignment]
    let rows: [[String]]
    let size: CGFloat

    var body: some View {
        let wide = header.count > 4
        Group {
            if wide {
                ScrollView(.horizontal) { grid(maxCell: 260) }.scrollIndicators(.visible)
            } else {
                grid(maxCell: nil)
            }
        }
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
    }

    private func grid(maxCell: CGFloat?) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { column, cell in
                    self.cell(cell, column: column, bold: true, maxWidth: maxCell)
                }
            }
            .background(Palette.accent.opacity(0.055))
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Rectangle().fill(Palette.hairline).frame(height: 1)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                        self.cell(cell, column: column, bold: false, maxWidth: maxCell)
                    }
                }
            }
        }
    }

    private func cell(_ text: String, column: Int, bold: Bool, maxWidth: CGFloat?) -> some View {
        let alignment = column < alignments.count ? alignments[column] : .leading
        let frameAlignment: Alignment = alignment == .center ? .center : alignment == .trailing ? .trailing : .leading
        return Text(MarkdownParser.inline(text))
            .font(.system(size: size - 1, weight: bold ? .semibold : .regular))
            .foregroundStyle(bold ? Palette.text : Palette.textSoft)
            .multilineTextAlignment(alignment)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: maxWidth ?? .infinity, alignment: frameAlignment)
            .frame(minWidth: maxWidth == nil ? nil : 80, alignment: frameAlignment)
            .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// A fenced block: a diagram, chart or SVG when Platform can draw it, else code.
private struct CodeFence: View {
    let language: String
    let code: String
    /// False while the fence is still streaming in.
    let ready: Bool

    var body: some View {
        switch language {
        case CommandAsk.fence where ready:
            CommandAskBlock(command: code)
        case "html" where ready && ArtifactExtractor.kind(language: "html", source: code) == .page:
            PageBlock(source: code)
        case "mermaid" where ready:
            DiagramBlock(source: code)
        case "chart" where ready, "json chart" where ready:
            ChartBlock(source: code)
        case "svg" where ready, "xml" where ready && code.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<svg"),
             "html" where ready && code.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<svg"):
            SVGBlock(source: code)
        default:
            CodeBlock(language: language, code: code)
        }
    }
}

struct CodeBlock: View {
    let language: String
    let code: String
    var note: String? = nil
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.textFaint)
                if let note { Text(note).font(.system(size: 11)).foregroundStyle(Palette.warn) }
                Spacer()
                CopyButton(text: code)
            }
            .padding(.horizontal, 12).frame(height: 30)
            .background(Palette.well)
            ScrollView(.horizontal) {
                Text(CodeHighlighter.highlight(code, language: language))
                    .font(.system(size: 12.5, design: .monospaced))
                    .lineSpacing(3).textSelection(.enabled).fixedSize().padding(12)
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.chrome, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
    }
}

struct CopyButton: View {
    let text: String
    var label = "Copy"
    @State private var copied = false

    var body: some View {
        Button {
            copy(text)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            Label(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "doc.on.doc").font(.system(size: 11))
                .foregroundStyle(Palette.textMuted)
        }
        .buttonStyle(.plain)
    }
}

/// Light syntax colouring: comments, strings, numbers and common keywords. Not a parser; enough to
/// make code in replies readable at a glance.
enum CodeHighlighter {
    static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "guard", "return", "for", "in", "while", "switch", "case", "default", "struct",
        "class", "enum", "protocol", "extension", "import", "public", "private", "internal", "static", "async", "await",
        "throws", "try", "catch", "do", "self", "nil", "true", "false", "init", "some", "any", "actor", "where",
        "def", "lambda", "from", "as", "with", "yield", "None", "True", "False", "and", "or", "not", "pass", "raise",
        "const", "function", "export", "new", "this", "null", "undefined", "typeof", "interface", "type", "implements",
        "fn", "pub", "mut", "impl", "use", "mod", "match", "package", "go", "defer", "chan", "select", "break", "continue",
    ]

    static func highlight(_ code: String, language: String) -> AttributedString {
        var out = AttributedString(code)
        out.foregroundColor = Palette.textSoft
        guard code.count < 40_000, !["", "text", "txt", "plain", "log", "output", "console"].contains(language) else { return out }
        let hashComments = ["python", "py", "bash", "sh", "zsh", "shell", "ruby", "rb", "yaml", "yml", "toml", "perl", "r", "dockerfile", "make", "makefile"]
            .contains(language)
        let ns = code as NSString
        func color(_ pattern: String, _ c: Color, options: NSRegularExpression.Options = []) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            for match in regex.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
                guard let range = Range(match.range, in: code), let r = Range(range, in: out) else { continue }
                out[r].foregroundColor = c
            }
        }
        color(#"\b\d+(\.\d+)?\b"#, Color(hex: 0xE8B3D6))
        let words = keywords.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        color("\\b(\(words))\\b", Palette.accent)
        color(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'"#, Color(hex: 0x9FD4B0))
        color(hashComments ? #"#[^\n]*"# : #"//[^\n]*|/\*[\s\S]*?\*/"#, Palette.textFaint)
        return out
    }
}

/// `![alt](source)`: a file in the repository, an absolute path, a data URI, or an https URL.
private struct MarkdownImage: View {
    let alt: String
    let source: String
    @Environment(\.markdownBaseDirectory) private var base

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if source.hasPrefix("https://") || source.hasPrefix("http://"), let url = URL(string: source) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): image.resizable().aspectRatio(contentMode: .fit)
                    case .failure: missing
                    default: ProgressView().controlSize(.small).frame(height: 80)
                    }
                }
                .frame(maxWidth: 640, maxHeight: 520, alignment: .leading)
            } else if let image = localImage {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: min(image.size.width, 640), maxHeight: 520, alignment: .leading)
            } else {
                missing
            }
            if !alt.isEmpty { Text(alt).font(.system(size: 11.5)).foregroundStyle(Palette.textFaint) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var localImage: NSImage? {
        if source.hasPrefix("data:image"), let comma = source.firstIndex(of: ","),
           let data = Data(base64Encoded: String(source[source.index(after: comma)...])) {
            return NSImage(data: data)
        }
        var path = source.hasPrefix("file://") ? (URL(string: source)?.path ?? source) : source
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/"), let base { path = (base as NSString).appendingPathComponent(path) }
        guard path.hasPrefix("/") else { return nil }
        return NSImage(contentsOfFile: path)
    }

    private var missing: some View {
        Label(source, systemImage: "photo").font(.system(size: 12)).foregroundStyle(Palette.textFaint)
            .padding(10).background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// A ```svg block, drawn by AppKit's SVG support. Scripts never run; files with them show as code.
private struct SVGBlock: View {
    let source: String
    @State private var showSource = false

    var body: some View {
        if source.range(of: "<script", options: .caseInsensitive) != nil {
            CodeBlock(language: "svg", code: source, note: "contains a script, not drawn")
        } else if let image = NSImage(data: Data(source.utf8)), image.size.width > 0 {
            VisualFrame(kind: "svg", source: source, showSource: $showSource, image: { image }) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: min(max(image.size.width, 240), 720), maxHeight: 560)
                    .padding(14)
                    .frame(maxWidth: .infinity)
            }
        } else {
            CodeBlock(language: "svg", code: source, note: "couldn't draw this SVG")
        }
    }
}

/// The frame around a drawn visual: its kind, Source / Copy image buttons, and the source on demand.
struct VisualFrame<Content: View>: View {
    let kind: String
    let source: String
    @Binding var showSource: Bool
    var image: (() -> NSImage?)? = nil
    @ViewBuilder let content: () -> Content
    @State private var copiedImage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Text(kind).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.textFaint)
                Spacer()
                if let image {
                    Button {
                        guard let img = image() else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.writeObjects([img])
                        copiedImage = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copiedImage = false }
                    } label: {
                        Label(copiedImage ? "Copied" : "Copy image", systemImage: copiedImage ? "checkmark" : "photo")
                            .font(.system(size: 11)).foregroundStyle(Palette.textMuted)
                    }
                    .buttonStyle(.plain)
                }
                Button { showSource.toggle() } label: {
                    Label(showSource ? "Hide source" : "Source", systemImage: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 11)).foregroundStyle(Palette.textMuted)
                }
                .buttonStyle(.plain)
                CopyButton(text: source, label: "Copy source")
            }
            .padding(.horizontal, 12).frame(height: 30)
            .background(Palette.well)
            content()
            if showSource {
                Rectangle().fill(Palette.hairline).frame(height: 1)
                ScrollView(.horizontal) {
                    Text(source).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.textSoft)
                        .textSelection(.enabled).fixedSize().padding(12)
                }
                .scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
    }
}

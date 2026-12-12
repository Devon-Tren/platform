import AppKit
import SwiftUI

// MARK: - Models

/// A flowchart, state diagram or mind map, reduced to nodes, edges and groups.
struct FlowGraph {
    enum Direction { case down, up, right, left }
    enum Shape { case rect, round, stadium, circle, diamond, hexagon, cylinder, subroutine, parallelogram, flag, start, end }
    enum LineStyle { case solid, dotted, thick }
    enum Head { case none, arrow, cross, circle }

    struct Node { var id: String; var label: String; var shape: Shape; var group: Int? }
    struct Edge { var from: Int; var to: Int; var label: String?; var style: LineStyle; var head: Head; var tail: Head }
    struct Group { var id: String; var title: String; var parent: Int? }

    var direction: Direction = .down
    var nodes: [Node] = []
    var edges: [Edge] = []
    var groups: [Group] = []
    private var index: [String: Int] = [:]

    @discardableResult
    mutating func node(_ id: String, label: String? = nil, shape: Shape? = nil, group: Int?) -> Int {
        if let i = index[id] {
            if let label { nodes[i].label = label }
            if let shape { nodes[i].shape = shape }
            if nodes[i].group == nil, label != nil || shape != nil { nodes[i].group = group }
            return i
        }
        let title = label ?? groups.first { $0.id == id }?.title ?? id
        index[id] = nodes.count
        nodes.append(Node(id: id, label: title, shape: shape ?? .rect, group: group))
        return nodes.count - 1
    }
}

struct SequenceDiagram {
    struct Participant { var id: String; var label: String; var actor: Bool }
    enum Head { case none, filled, cross, async }
    enum Item {
        case message(from: Int, to: Int, text: String, dashed: Bool, head: Head, both: Bool, number: Int?)
        case note(from: Int, to: Int, side: NoteSide, text: String)
        case blockStart(kind: String, label: String)
        case blockElse(kind: String, label: String)
        case blockEnd
    }
    enum NoteSide { case left, right, over }

    var title: String?
    var participants: [Participant] = []
    var items: [Item] = []

    mutating func participant(_ raw: String, label: String? = nil, actor: Bool = false) -> Int {
        let id = raw.trimmingCharacters(in: .whitespaces)
        if let i = participants.firstIndex(where: { $0.id == id }) {
            if let label { participants[i].label = label }
            if actor { participants[i].actor = true }
            return i
        }
        participants.append(Participant(id: id, label: label ?? id, actor: actor))
        return participants.count - 1
    }
}

// MARK: - Mermaid parser

enum MermaidDiagram {
    case flow(FlowGraph)
    case sequence(SequenceDiagram)
    case pie(ChartSpec)
    case unsupported(String)
}

/// The parts of Mermaid that AIs use for explanations: flowcharts, sequence and state diagrams, mind
/// maps and pie charts. Styling directives are ignored; Platform draws everything in its own style.
enum MermaidParser {
    static func parse(_ source: String) -> MermaidDiagram {
        var raw = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        // Front matter (--- … ---) and directives.
        if let first = raw.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
           raw[first].trimmingCharacters(in: .whitespaces) == "---",
           let close = raw[(first + 1)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            raw.removeSubrange(first...close)
        }
        raw = raw.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("%%") }
        guard let headerIndex = raw.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return .unsupported("")
        }
        let headerLine = raw[headerIndex].trimmingCharacters(in: .whitespaces)
        let keyword = String(headerLine.prefix { !$0.isWhitespace && $0 != ";" }).lowercased()
        let bodyRaw = Array(raw[(headerIndex + 1)...])
        switch keyword {
        case "flowchart", "graph", "flowchart-elk":
            var parts = splitStatements(headerLine)
            let header = parts.isEmpty ? headerLine : parts.removeFirst()
            let body = parts + bodyRaw.flatMap { splitStatements($0.trimmingCharacters(in: .whitespaces)) }
            return flowchart(header: header, body: body).map(MermaidDiagram.flow) ?? .unsupported("flowchart")
        case "sequencediagram":
            return sequence(bodyRaw.map { $0.trimmingCharacters(in: .whitespaces) }).map(MermaidDiagram.sequence) ?? .unsupported("sequence")
        case "statediagram", "statediagram-v2":
            return state(bodyRaw.flatMap { splitStatements($0.trimmingCharacters(in: .whitespaces)) }).map(MermaidDiagram.flow) ?? .unsupported("state")
        case "pie":
            return pie(header: headerLine, body: bodyRaw.map { $0.trimmingCharacters(in: .whitespaces) }).map(MermaidDiagram.pie) ?? .unsupported("pie")
        case "mindmap":
            return mindmap(bodyRaw).map(MermaidDiagram.flow) ?? .unsupported("mindmap")
        default:
            return .unsupported(keyword)
        }
    }

    /// Splits on `;` outside quotes and brackets.
    static func splitStatements(_ line: String) -> [String] {
        var out: [String] = []
        var current = ""
        var depth = 0
        var quoted = false
        for ch in line {
            if ch == "\"" { quoted.toggle() }
            if !quoted {
                if "[({".contains(ch) { depth += 1 }
                if "])}".contains(ch) { depth = max(0, depth - 1) }
            }
            if ch == ";", depth == 0, !quoted {
                out.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        out.append(current)
        return out.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func cleanLabel(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("\""), t.hasSuffix("\""), t.count >= 2 { t = String(t.dropFirst().dropLast()) }
        if t.hasPrefix("`"), t.hasSuffix("`"), t.count >= 2 { t = String(t.dropFirst().dropLast()) }
        t = t.replacingOccurrences(of: "<br>", with: "\n").replacingOccurrences(of: "<br/>", with: "\n")
            .replacingOccurrences(of: "<br />", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
        t = t.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "#quot;", with: "\"").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "**", with: "")
        t = t.replacingOccurrences(of: #"fa:fa-[\w-]+\s*"#, with: "", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Flowchart

    static func flowchart(header: String, body: [String]) -> FlowGraph? {
        var graph = FlowGraph()
        let words = header.split(separator: " ").map { $0.uppercased() }
        if words.count > 1 { graph.direction = direction(words[1]) }
        var stack: [Int] = []
        for line in body {
            let lower = line.lowercased()
            if lower.hasPrefix("subgraph") {
                let rest = line.dropFirst("subgraph".count).trimmingCharacters(in: .whitespaces)
                var id = rest
                var title = rest
                if let open = rest.firstIndex(where: { $0 == "[" }), rest.hasSuffix("]") {
                    id = rest[..<open].trimmingCharacters(in: .whitespaces)
                    title = cleanLabel(String(rest[rest.index(after: open)..<rest.index(before: rest.endIndex)]))
                } else {
                    title = cleanLabel(rest)
                    id = title
                }
                graph.groups.append(FlowGraph.Group(id: id, title: title.isEmpty ? id : title, parent: stack.last))
                stack.append(graph.groups.count - 1)
                continue
            }
            if lower == "end" { if !stack.isEmpty { stack.removeLast() }; continue }
            if ["classdef ", "class ", "style ", "linkstyle ", "click ", "direction ", "accTitle", "accDescr"].contains(where: { lower.hasPrefix($0.lowercased()) }) {
                continue
            }
            statement(line, into: &graph, group: stack.last)
        }
        return graph.nodes.isEmpty ? nil : graph
    }

    static func direction(_ token: String) -> FlowGraph.Direction {
        switch token.uppercased() {
        case "LR": .right
        case "RL": .left
        case "BT": .up
        default: .down
        }
    }

    private struct Cursor {
        let c: [Character]
        var p = 0
        init(_ s: String) { c = Array(s) }
        var atEnd: Bool { p >= c.count }
        var current: Character? { p < c.count ? c[p] : nil }
        func peek(_ s: String) -> Bool {
            let a = Array(s)
            guard p + a.count <= c.count else { return false }
            return Array(c[p..<(p + a.count)]) == a
        }
        mutating func skipSpaces() { while p < c.count, c[p] == " " || c[p] == "\t" { p += 1 } }
        func rest() -> String { p < c.count ? String(c[p...]) : "" }
    }

    private static let shapes: [(open: String, close: [String], shape: FlowGraph.Shape)] = [
        ("(((", [")))"], .circle), ("((", ["))"], .circle), ("([", ["])"], .stadium), ("[[", ["]]"], .subroutine),
        ("[(", [")]"], .cylinder), ("{{", ["}}"], .hexagon), ("[/", ["/]", "\\]"], .parallelogram),
        ("[\\", ["\\]", "/]"], .parallelogram), ("(", [")"], .round), ("[", ["]"], .rect), ("{", ["}"], .diamond), (">", ["]"], .flag),
    ]

    private static func statement(_ line: String, into graph: inout FlowGraph, group: Int?) {
        var cursor = Cursor(line)
        var left = nodeGroup(&cursor, into: &graph, group: group)
        guard !left.isEmpty else { return }
        while let edge = edge(&cursor) {
            let right = nodeGroup(&cursor, into: &graph, group: group)
            guard !right.isEmpty else { break }
            for a in left {
                for b in right {
                    graph.edges.append(FlowGraph.Edge(from: a, to: b, label: edge.label, style: edge.style, head: edge.head, tail: edge.tail))
                }
            }
            left = right
        }
    }

    private static func nodeGroup(_ cursor: inout Cursor, into graph: inout FlowGraph, group: Int?) -> [Int] {
        var ids: [Int] = []
        while true {
            guard let id = node(&cursor, into: &graph, group: group) else { break }
            ids.append(id)
            cursor.skipSpaces()
            if cursor.current == "&" { cursor.p += 1; continue }
            break
        }
        return ids
    }

    private static func node(_ cursor: inout Cursor, into graph: inout FlowGraph, group: Int?) -> Int? {
        cursor.skipSpaces()
        var id = ""
        while let ch = cursor.current {
            if ch.isLetter || ch.isNumber || ch == "_" || ch == "." && !cursor.peek(".-") {
                id.append(ch)
                cursor.p += 1
            } else if ch == "-", cursor.p + 1 < cursor.c.count, cursor.c[cursor.p + 1].isLetter || cursor.c[cursor.p + 1].isNumber {
                id.append(ch)
                cursor.p += 1
            } else {
                break
            }
        }
        guard !id.isEmpty else { return nil }
        var label: String?
        var shape: FlowGraph.Shape?
        for candidate in shapes where cursor.peek(candidate.open) {
            let start = cursor.p + candidate.open.count
            let text = String(cursor.c[start...])
            var bodyEnd: String.Index?
            var closeLength = 0
            if text.hasPrefix("\""), let quote = text.dropFirst().firstIndex(of: "\"") {
                let afterQuote = text[text.index(after: quote)...]
                for close in candidate.close {
                    if let r = afterQuote.range(of: close) { bodyEnd = r.lowerBound; closeLength = close.count; break }
                }
            } else {
                var best: (String.Index, Int)?
                for close in candidate.close {
                    if let r = text.range(of: close), best == nil || r.lowerBound < best!.0 { best = (r.lowerBound, close.count) }
                }
                if let best { bodyEnd = best.0; closeLength = best.1 }
            }
            guard let end = bodyEnd else { continue }
            label = cleanLabel(String(text[..<end]))
            shape = candidate.shape
            cursor.p = start + text.distance(from: text.startIndex, to: end) + closeLength
            break
        }
        if cursor.peek(":::") {
            cursor.p += 3
            while let ch = cursor.current, ch.isLetter || ch.isNumber || ch == "_" || ch == "-" { cursor.p += 1 }
        }
        return graph.node(id, label: label, shape: shape, group: group)
    }

    private struct EdgeSpec { var style: FlowGraph.LineStyle; var head: FlowGraph.Head; var tail: FlowGraph.Head; var label: String? }

    private static func edge(_ cursor: inout Cursor) -> EdgeSpec? {
        cursor.skipSpaces()
        let start = cursor.p
        var tail = FlowGraph.Head.none
        if cursor.current == "<" { tail = .arrow; cursor.p += 1 }
        else if let ch = cursor.current, ch == "x" || ch == "o", cursor.p + 1 < cursor.c.count, "-=".contains(cursor.c[cursor.p + 1]) {
            tail = ch == "x" ? .cross : .circle
            cursor.p += 1
        }
        var run = ""
        while let ch = cursor.current, "-=.".contains(ch) { run.append(ch); cursor.p += 1 }
        guard run.count >= 2, run.contains("-") || run.contains("=") else { cursor.p = start; return nil }
        var head = FlowGraph.Head.none
        if cursor.current == ">" { head = .arrow; cursor.p += 1 }
        else if let ch = cursor.current, ch == "x" || ch == "o",
                cursor.p + 1 >= cursor.c.count || cursor.c[cursor.p + 1] == " " || cursor.c[cursor.p + 1] == "|" {
            head = ch == "x" ? .cross : .circle
            cursor.p += 1
        }
        var style: FlowGraph.LineStyle = run.contains("=") ? .thick : run.contains(".") ? .dotted : .solid
        var label: String?
        // `A -- text --> B`, `A == text ==> B`, `A -. text .-> B`
        if head == .none, run.count == 2 || run == "-.", cursor.current == " " {
            let rest = cursor.rest()
            if let r = rest.range(of: #"\s(-{2,}>|-{3,}|={2,}>|={3,}|\.-+>|\.-+|-{2,}[xo]|={2,}[xo])"#, options: .regularExpression) {
                label = cleanLabel(String(rest[..<r.lowerBound]))
                let token = rest[r].trimmingCharacters(in: .whitespaces)
                head = token.hasSuffix(">") ? .arrow : token.hasSuffix("x") ? .cross : token.hasSuffix("o") ? .circle : .none
                style = token.contains("=") ? .thick : token.contains(".") ? .dotted : .solid
                cursor.p += rest.distance(from: rest.startIndex, to: r.upperBound)
            }
        }
        cursor.skipSpaces()
        if cursor.current == "|" {
            let rest = String(cursor.c[(cursor.p + 1)...])
            if let close = rest.firstIndex(of: "|") {
                label = cleanLabel(String(rest[..<close]))
                cursor.p += 1 + rest.distance(from: rest.startIndex, to: close) + 1
            }
        }
        return EdgeSpec(style: style, head: head, tail: tail, label: label?.isEmpty == true ? nil : label)
    }

    // MARK: State diagram

    static func state(_ body: [String]) -> FlowGraph? {
        var graph = FlowGraph()
        var stack: [(group: Int?, scope: String)] = [(nil, "")]
        var inNote = false
        func ref(_ token: String, from: Bool) -> Int {
            let scope = stack.last?.scope ?? ""
            if token == "[*]" {
                return graph.node((from ? "__start" : "__end") + scope, label: "", shape: from ? .start : .end, group: stack.last?.group)
            }
            return graph.node(token, group: stack.last?.group)
        }
        for line in body {
            let lower = line.lowercased()
            if inNote { if lower.hasPrefix("end note") { inNote = false }; continue }
            if lower.hasPrefix("note ") { if !line.contains(":") { inNote = true }; continue }
            if lower.hasPrefix("direction ") {
                if stack.count == 1 { graph.direction = direction(String(line.dropFirst(10))) }
                continue
            }
            if line == "--" || lower.hasPrefix("classdef") || lower.hasPrefix("class ") || lower.hasPrefix("accTitle") { continue }
            if line == "}" { if stack.count > 1 { stack.removeLast() }; continue }
            if lower.hasPrefix("state ") {
                var rest = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                let opens = rest.hasSuffix("{")
                if opens { rest = rest.dropLast().trimmingCharacters(in: .whitespaces) }
                var id = rest
                var label: String?
                if let r = rest.range(of: " as ") {
                    label = cleanLabel(String(rest[..<r.lowerBound]))
                    id = rest[r.upperBound...].trimmingCharacters(in: .whitespaces)
                }
                var shape = FlowGraph.Shape.round
                if id.contains("<<choice>>") { shape = .diamond }
                if id.contains("<<fork>>") || id.contains("<<join>>") { shape = .subroutine }
                id = id.replacingOccurrences(of: #"<<\w+>>"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                if opens {
                    graph.groups.append(FlowGraph.Group(id: id, title: label ?? id, parent: stack.last?.group))
                    stack.append((graph.groups.count - 1, id))
                } else {
                    graph.node(id, label: shape == .diamond || shape == .subroutine ? "" : label ?? id, shape: shape, group: stack.last?.group)
                }
                continue
            }
            if let r = line.range(of: "-->") {
                let from = line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                var to = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                var label: String?
                if let colon = to.firstIndex(of: ":") {
                    label = cleanLabel(String(to[to.index(after: colon)...]))
                    to = to[..<colon].trimmingCharacters(in: .whitespaces)
                }
                guard !from.isEmpty, !to.isEmpty else { continue }
                let a = ref(from, from: true)
                let b = ref(to, from: false)
                if graph.nodes[a].shape == .rect { graph.nodes[a].shape = .round }
                if graph.nodes[b].shape == .rect { graph.nodes[b].shape = .round }
                graph.edges.append(FlowGraph.Edge(from: a, to: b, label: label?.isEmpty == true ? nil : label, style: .solid, head: .arrow, tail: .none))
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let id = line[..<colon].trimmingCharacters(in: .whitespaces)
                let text = cleanLabel(String(line[line.index(after: colon)...]))
                guard !id.isEmpty, !id.contains(" ") else { continue }
                let i = graph.node(id, shape: .round, group: stack.last?.group)
                graph.nodes[i].label = graph.nodes[i].label == id ? "\(id)\n\(text)" : graph.nodes[i].label + "\n" + text
                continue
            }
            if !line.contains(" "), !line.isEmpty { graph.node(line, shape: .round, group: stack.last?.group) }
        }
        return graph.nodes.isEmpty ? nil : graph
    }

    // MARK: Mind map

    static func mindmap(_ lines: [String]) -> FlowGraph? {
        var graph = FlowGraph()
        graph.direction = .right
        var stack: [(indent: Int, node: Int)] = []
        var count = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("::") else { continue }
            let indent = MarkdownParser.indentation(line)
            var text = trimmed
            var shape: FlowGraph.Shape = stack.isEmpty ? .stadium : .round
            for (open, close, s) in [("((", "))", FlowGraph.Shape.circle), ("[", "]", .rect), ("(", ")", .round), ("{{", "}}", .hexagon), ("))", "((", .round)] {
                if let o = text.range(of: open), text.hasSuffix(close), o.lowerBound <= text.index(text.endIndex, offsetBy: -close.count) {
                    let inner = text[o.upperBound..<text.index(text.endIndex, offsetBy: -close.count)]
                    text = String(inner)
                    shape = s
                    break
                }
            }
            count += 1
            let id = graph.node("m\(count)", label: cleanLabel(text), shape: shape, group: nil)
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            if let parent = stack.last {
                graph.edges.append(FlowGraph.Edge(from: parent.node, to: id, label: nil, style: .solid, head: .none, tail: .none))
            }
            stack.append((indent, id))
        }
        return graph.nodes.isEmpty ? nil : graph
    }

    // MARK: Sequence

    static func sequence(_ body: [String]) -> SequenceDiagram? {
        var d = SequenceDiagram()
        var numbering: Int?
        var blocks: [String] = []
        let message = try? NSRegularExpression(pattern: #"^(.+?)\s*(<<-->>|<<->>|-->>|->>|--x|-x|--\)|-\)|-->|->)\s*[+-]?\s*([^:]+?)\s*(?::\s?(.*))?$"#)
        let note = try? NSRegularExpression(pattern: #"^[Nn]ote\s+(left of|right of|over)\s+([^:]+?)\s*:\s*(.*)$"#)
        let participant = try? NSRegularExpression(pattern: #"^(?:create\s+)?(participant|actor)\s+(.+?)(?:\s+as\s+(.+))?$"#)
        func groups(_ regex: NSRegularExpression?, _ line: String) -> [String?]? {
            guard let regex, let m = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            return (1..<m.numberOfRanges).map { i in Range(m.range(at: i), in: line).map { String(line[$0]) } }
        }
        for line in body where !line.isEmpty {
            let lower = line.lowercased()
            let firstWord = String(lower.prefix { !$0.isWhitespace })
            if firstWord == "autonumber" { numbering = 1; continue }
            if firstWord == "title" { d.title = cleanLabel(String(line.dropFirst(5))); continue }
            if ["activate", "deactivate", "destroy", "link", "links", "properties", "details"].contains(firstWord) { continue }
            if firstWord == "box" { blocks.append("box"); continue }
            if ["loop", "alt", "opt", "par", "critical", "break", "rect"].contains(firstWord) {
                blocks.append(firstWord)
                let label = firstWord == "rect" ? "" : cleanLabel(String(line.dropFirst(firstWord.count)))
                d.items.append(.blockStart(kind: firstWord, label: label))
                continue
            }
            if ["else", "and", "option"].contains(firstWord) {
                d.items.append(.blockElse(kind: firstWord, label: cleanLabel(String(line.dropFirst(firstWord.count)))))
                continue
            }
            if firstWord == "end" {
                if let last = blocks.popLast(), last != "box" { d.items.append(.blockEnd) }
                continue
            }
            if let g = groups(participant, line), let id = g[1] {
                _ = d.participant(id, label: g[2].map(cleanLabel), actor: g[0] == "actor")
                continue
            }
            if let g = groups(note, line), let side = g[0], let who = g[1] {
                let ids = who.split(separator: ",").map { d.participant(String($0)) }
                let text = cleanLabel(g[2] ?? "")
                let noteSide: SequenceDiagram.NoteSide = side.hasPrefix("left") ? .left : side.hasPrefix("right") ? .right : .over
                d.items.append(.note(from: ids.min() ?? 0, to: ids.max() ?? 0, side: noteSide, text: text))
                continue
            }
            if let g = groups(message, line), let fromRaw = g[0], let arrow = g[1], let toRaw = g[2] {
                let from = d.participant(fromRaw.trimmingCharacters(in: CharacterSet(charactersIn: "+- ")))
                let to = d.participant(toRaw.trimmingCharacters(in: CharacterSet(charactersIn: "+- ")))
                let head: SequenceDiagram.Head = arrow.hasSuffix(">>") ? .filled : arrow.hasSuffix("x") ? .cross : arrow.hasSuffix(")") ? .async : .none
                d.items.append(.message(from: from, to: to, text: cleanLabel(g[3] ?? ""), dashed: arrow.contains("--"),
                                        head: head, both: arrow.hasPrefix("<<"), number: numbering))
                if let n = numbering { numbering = n + 1 }
                continue
            }
        }
        // Blocks left open close at the end.
        let open = d.items.reduce(0) { count, item in
            switch item {
            case .blockStart: count + 1
            case .blockEnd: count - 1
            default: count
            }
        }
        for _ in 0..<max(0, open) { d.items.append(.blockEnd) }
        return d.participants.isEmpty ? nil : d
    }

    // MARK: Pie

    static func pie(header: String, body: [String]) -> ChartSpec? {
        var title: String?
        if let r = header.range(of: "title ", options: .caseInsensitive) { title = cleanLabel(String(header[r.upperBound...])) }
        var labels: [String] = []
        var values: [Double] = []
        for line in body {
            if line.lowercased().hasPrefix("title ") { title = cleanLabel(String(line.dropFirst(6))); continue }
            guard let colon = line.lastIndex(of: ":") else { continue }
            let label = cleanLabel(String(line[..<colon]))
            guard let value = Double(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)), !label.isEmpty else { continue }
            labels.append(label)
            values.append(value)
        }
        guard !values.isEmpty else { return nil }
        return ChartSpec(type: .pie, title: title, unit: nil, labels: labels, series: [ChartSpec.Series(name: title ?? "Share", values: values)])
    }
}

// MARK: - Measuring

@MainActor enum DiagramText {
    static var nodeFont: NSFont { .systemFont(ofSize: 12.5, weight: .medium) }
    static var labelFont: NSFont { .systemFont(ofSize: 11) }

    static func size(_ s: String, font: NSFont, maxWidth: CGFloat) -> CGSize {
        guard !s.isEmpty else { return .zero }
        let rect = (s as NSString).boundingRect(with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
                                                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        // SwiftUI sets text a hair wider than AppKit measures it; the slack keeps labels from truncating.
        return CGSize(width: ceil(rect.width) + 8, height: ceil(rect.height) + 1)
    }
}

// MARK: - Flow layout

/// A layered (Sugiyama-style) layout: break cycles, rank by longest path, route long edges through
/// virtual nodes, order each layer by barycentre, then place nodes to sit between their neighbours.
@MainActor struct FlowLayout {
    struct PlacedEdge {
        var edge: FlowGraph.Edge
        var points: [CGPoint]
        /// The chain runs against the edge's direction (it closed a cycle).
        var reversed: Bool
        var selfLoop: Bool
        var labelCenter: CGPoint?
        var labelSize: CGSize
    }
    struct PlacedGroup { var title: String; var frame: CGRect; var depth: Int }

    var frames: [CGRect] = []
    var edges: [PlacedEdge] = []
    var groups: [PlacedGroup] = []
    var size: CGSize = .zero
    let horizontal: Bool

    static let margin: CGFloat = 16

    static func nodeSize(_ node: FlowGraph.Node) -> CGSize {
        switch node.shape {
        case .start: return CGSize(width: 16, height: 16)
        case .end: return CGSize(width: 18, height: 18)
        default: break
        }
        let text = DiagramText.size(node.label, font: DiagramText.nodeFont, maxWidth: 170)
        var w = max(text.width + 26, 64)
        var h = max(text.height + 16, 36)
        switch node.shape {
        case .diamond:
            if node.label.isEmpty { return CGSize(width: 26, height: 26) }
            w = text.width + text.height * 1.6 + 30
            h = text.height * 2 + 24
        case .circle:
            let d = max(text.width, text.height) + 30
            w = d; h = d
        case .hexagon, .parallelogram, .flag: w += 24
        case .stadium: w += 14
        case .cylinder: h += 14
        case .subroutine: w += 14
        case .round: w += 6
        default: break
        }
        return CGSize(width: ceil(w), height: ceil(h))
    }

    init(_ graph: FlowGraph) {
        horizontal = graph.direction == .right || graph.direction == .left
        let n = graph.nodes.count
        let sizes = graph.nodes.map(Self.nodeSize)
        func thick(_ s: CGSize) -> CGFloat { horizontal ? s.width : s.height }
        func breadth(_ s: CGSize) -> CGFloat { horizontal ? s.height : s.width }

        // 1. Break cycles with a depth-first search; back edges are reversed for ranking.
        var adjacency = Array(repeating: [(Int, Int)](), count: n)
        for (i, e) in graph.edges.enumerated() where e.from != e.to { adjacency[e.from].append((e.to, i)) }
        var state = Array(repeating: 0, count: n)
        var reversed = Set<Int>()
        func visit(_ u: Int) {
            state[u] = 1
            for (v, i) in adjacency[u] {
                if state[v] == 1 { reversed.insert(i) } else if state[v] == 0 { visit(v) }
            }
            state[u] = 2
        }
        for u in 0..<n where state[u] == 0 { visit(u) }
        var dag: [(u: Int, v: Int, edge: Int)] = []
        for (i, e) in graph.edges.enumerated() where e.from != e.to {
            dag.append(reversed.contains(i) ? (e.to, e.from, i) : (e.from, e.to, i))
        }

        // 2. Rank by longest path from the sources, then pull lone sources down next to their targets.
        var rank = Array(repeating: 0, count: n)
        var indegree = Array(repeating: 0, count: n)
        var successors = Array(repeating: [Int](), count: n)
        for d in dag { indegree[d.v] += 1; successors[d.u].append(d.v) }
        var queue = (0..<n).filter { indegree[$0] == 0 }
        var remaining = indegree
        var order: [Int] = []
        while !queue.isEmpty {
            let u = queue.removeFirst()
            order.append(u)
            for v in successors[u] {
                rank[v] = max(rank[v], rank[u] + 1)
                remaining[v] -= 1
                if remaining[v] == 0 { queue.append(v) }
            }
        }
        for u in order.reversed() where indegree[u] == 0 && !successors[u].isEmpty {
            rank[u] = max(rank[u], (successors[u].map { rank[$0] }.min() ?? 1) - 1)
        }
        let maxRank = rank.max() ?? 0

        // 3. Virtual nodes along edges that span several ranks.
        struct Virtual { var real: Int?; var rank: Int; var size: CGSize; var group: Int? }
        var vnodes = (0..<n).map { Virtual(real: $0, rank: rank[$0], size: sizes[$0], group: graph.nodes[$0].group) }
        var chains: [Int: [Int]] = [:]
        var labelHolder: [Int: Int] = [:]
        var gapLabel = Array(repeating: CGFloat(0), count: maxRank + 1)
        for d in dag {
            var chain = [d.u]
            let span = rank[d.v] - rank[d.u]
            let edge = graph.edges[d.edge]
            let labelSize = edge.label.map { DiagramText.size($0, font: DiagramText.labelFont, maxWidth: 150) } ?? .zero
            let sharedGroup = graph.nodes[d.u].group == graph.nodes[d.v].group ? graph.nodes[d.u].group : nil
            if span > 1 {
                let middle = rank[d.u] + span / 2
                for r in (rank[d.u] + 1)..<rank[d.v] {
                    var size = horizontal ? CGSize(width: 0, height: 10) : CGSize(width: 10, height: 0)
                    if r == middle, labelSize != .zero {
                        size = CGSize(width: labelSize.width + 12, height: labelSize.height + 6)
                        labelHolder[d.edge] = vnodes.count
                    }
                    vnodes.append(Virtual(real: nil, rank: r, size: size, group: sharedGroup))
                    chain.append(vnodes.count - 1)
                }
            } else if labelSize != .zero, rank[d.u] < gapLabel.count {
                gapLabel[rank[d.u]] = max(gapLabel[rank[d.u]], horizontal ? labelSize.width + 16 : labelSize.height + 8)
            }
            chain.append(d.v)
            chains[d.edge] = chain
        }
        let count = vnodes.count
        var preds = Array(repeating: [Int](), count: count)
        var succs = Array(repeating: [Int](), count: count)
        for chain in chains.values {
            for (a, b) in zip(chain, chain.dropFirst()) { succs[a].append(b); preds[b].append(a) }
        }

        // 4. Order each layer: definition order, then barycentre sweeps that keep subgraphs together.
        var layers = Array(repeating: [Int](), count: maxRank + 1)
        for v in 0..<count { layers[vnodes[v].rank].append(v) }
        var position = Array(repeating: 0.0, count: count)
        for layer in layers { for (i, v) in layer.enumerated() { position[v] = Double(i) } }
        func reorder(_ r: Int, using neighbours: [[Int]]) {
            var key: [Int: Double] = [:]
            for v in layers[r] {
                let ns = neighbours[v]
                key[v] = ns.isEmpty ? position[v] : ns.map { position[$0] }.reduce(0, +) / Double(ns.count)
            }
            var groupKey: [Int: Double] = [:]
            var groupCount: [Int: Double] = [:]
            for v in layers[r] {
                if let g = vnodes[v].group { groupKey[g, default: 0] += key[v]!; groupCount[g, default: 0] += 1 }
            }
            for (g, total) in groupKey { groupKey[g] = total / groupCount[g]! }
            layers[r].sort { a, b in
                let ka = vnodes[a].group.flatMap { groupKey[$0] } ?? key[a]!
                let kb = vnodes[b].group.flatMap { groupKey[$0] } ?? key[b]!
                if ka != kb { return ka < kb }
                if vnodes[a].group != vnodes[b].group { return (vnodes[a].group ?? -1) < (vnodes[b].group ?? -1) }
                return key[a]! < key[b]!
            }
            for (i, v) in layers[r].enumerated() { position[v] = Double(i) }
        }
        if maxRank > 0 {
            for _ in 0..<6 {
                for r in 1...maxRank { reorder(r, using: preds) }
                for r in stride(from: maxRank - 1, through: 0, by: -1) { reorder(r, using: succs) }
            }
        }

        // 5. Coordinates. Along the rank axis: layer by layer. Across it: each node between its neighbours.
        let hasGroups = !graph.groups.isEmpty
        var thickness = Array(repeating: CGFloat(0), count: maxRank + 1)
        for v in 0..<count { thickness[vnodes[v].rank] = max(thickness[vnodes[v].rank], thick(vnodes[v].size)) }
        var rankStart = Array(repeating: Self.margin + (hasGroups ? 26 : 0), count: maxRank + 1)
        for r in 1..<(maxRank + 1) {
            let gap = (horizontal ? 64 : 50) + gapLabel[r - 1] + (hasGroups ? 22 : 0)
            rankStart[r] = rankStart[r - 1] + thickness[r - 1] + gap
        }
        func separation(_ a: Int, _ b: Int) -> CGFloat {
            let real = vnodes[a].real != nil && vnodes[b].real != nil
            let base: CGFloat = real ? (horizontal ? 22 : 30) : 12
            let groupGap: CGFloat = vnodes[a].group != vnodes[b].group && (vnodes[a].group != nil || vnodes[b].group != nil) ? 30 : 0
            return (breadth(vnodes[a].size) + breadth(vnodes[b].size)) / 2 + base + groupGap
        }
        var across = Array(repeating: CGFloat(0), count: count)
        for layer in layers {
            var cursor: CGFloat = 0
            for (i, v) in layer.enumerated() {
                if i > 0 { cursor += separation(layer[i - 1], v) }
                across[v] = cursor
            }
            // Centre each layer on zero to start.
            let mid = ((layer.first.map { across[$0] } ?? 0) + (layer.last.map { across[$0] } ?? 0)) / 2
            for v in layer { across[v] -= mid }
        }
        func place(_ layer: [Int], desired: [CGFloat]) {
            guard !layer.isEmpty else { return }
            var forward = desired
            for i in 1..<max(1, layer.count) where layer.count > 1 {
                forward[i] = max(forward[i], forward[i - 1] + separation(layer[i - 1], layer[i]))
            }
            var backward = desired
            if layer.count > 1 {
                for i in stride(from: layer.count - 2, through: 0, by: -1) {
                    backward[i] = min(backward[i], backward[i + 1] - separation(layer[i], layer[i + 1]))
                }
            }
            for (i, v) in layer.enumerated() { across[v] = (forward[i] + backward[i]) / 2 }
        }
        if maxRank > 0 {
            for _ in 0..<5 {
                for r in 1...maxRank {
                    place(layers[r], desired: layers[r].map { v in preds[v].isEmpty ? across[v] : preds[v].map { across[$0] }.reduce(0, +) / CGFloat(preds[v].count) })
                }
                for r in stride(from: maxRank - 1, through: 0, by: -1) {
                    place(layers[r], desired: layers[r].map { v in succs[v].isEmpty ? across[v] : succs[v].map { across[$0] }.reduce(0, +) / CGFloat(succs[v].count) })
                }
            }
        }
        let minAcross = (0..<count).map { across[$0] - breadth(vnodes[$0].size) / 2 }.min() ?? 0
        let acrossOffset = Self.margin + (hasGroups ? 18 : 0) - minAcross
        let rankEnd = rankStart[maxRank] + thickness[maxRank]
        func center(_ v: Int) -> CGPoint {
            var along = rankStart[vnodes[v].rank] + thickness[vnodes[v].rank] / 2
            if graph.direction == .up || graph.direction == .left { along = rankEnd + rankStart[0] - along }
            let a = across[v] + acrossOffset
            return horizontal ? CGPoint(x: along, y: a) : CGPoint(x: a, y: along)
        }
        frames = (0..<n).map { v in
            let c = center(v)
            return CGRect(x: c.x - sizes[v].width / 2, y: c.y - sizes[v].height / 2, width: sizes[v].width, height: sizes[v].height)
        }

        // 6. Edges: from the side of one node to the side of the next, through the virtual nodes.
        //    When several edges meet the same side of a node they're spread along it, ordered by where
        //    each one is heading, so they leave and arrive side by side instead of stacking on one point.
        func boundary(_ v: Int, far: Bool, offset t: CGFloat) -> CGPoint {
            let f = frames[v]
            let halfThick = horizontal ? f.width / 2 : f.height / 2
            let halfBreadth = horizontal ? f.height / 2 : f.width / 2
            let u = halfBreadth > 0 ? min(1, abs(t) / halfBreadth) : 0
            var depth = halfThick
            switch graph.nodes[v].shape {
            case .diamond: depth = halfThick * (1 - u)
            case .circle, .start, .end: depth = halfThick * sqrt(max(0, 1 - u * u))
            case .stadium:
                let r = f.height / 2
                if horizontal { depth = (f.width / 2 - r) + sqrt(max(0, r * r - t * t)) }
                else if abs(t) > f.width / 2 - r { let d = abs(t) - (f.width / 2 - r); depth = sqrt(max(0, r * r - d * d)) }
            case .hexagon where horizontal: depth = halfThick - min(14, f.width * 0.18) * u
            default: break
            }
            let along = (horizontal ? f.midX : f.midY) + (far ? depth : -depth)
            let side = (horizontal ? f.midY : f.midX) + t
            return horizontal ? CGPoint(x: along, y: side) : CGPoint(x: side, y: along)
        }
        struct End { var edge: Int; var first: Bool; var node: Int; var far: Bool; var heading: CGFloat }
        var ends: [End] = []
        for (i, edge) in graph.edges.enumerated() where edge.from != edge.to {
            guard let chain = chains[i], chain.count >= 2 else { continue }
            for first in [true, false] {
                let v = first ? chain[0] : chain[chain.count - 1]
                let toward = center(first ? chain[1] : chain[chain.count - 2])
                let far = horizontal ? toward.x >= frames[v].midX : toward.y >= frames[v].midY
                ends.append(End(edge: i, first: first, node: v, far: far, heading: horizontal ? toward.y : toward.x))
            }
        }
        var ports: [String: CGPoint] = [:]
        for side in Dictionary(grouping: ends, by: { "\($0.node)-\($0.far)" }).values {
            let sorted = side.sorted { $0.heading != $1.heading ? $0.heading < $1.heading : $0.edge < $1.edge }
            let v = sorted[0].node
            let reach: CGFloat = switch graph.nodes[v].shape {
            case .diamond: 0.35
            case .circle, .start, .end: 0.5
            default: 0.6
            }
            let usable = breadth(frames[v].size) / 2 * reach
            let spacing = sorted.count > 1 ? min(18, usable * 2 / CGFloat(sorted.count - 1)) : 0
            for (k, end) in sorted.enumerated() {
                let t = (CGFloat(k) - CGFloat(sorted.count - 1) / 2) * spacing
                ports["\(end.edge)-\(end.first)"] = boundary(v, far: end.far, offset: t)
            }
        }
        // Labels on edges between the same two nodes (either way) are pushed apart so they don't overlap.
        var pairTotal: [String: Int] = [:]
        var pairSeen: [String: Int] = [:]
        func pairKey(_ e: FlowGraph.Edge) -> String { "\(min(e.from, e.to))-\(max(e.from, e.to))" }
        for e in graph.edges where e.from != e.to { pairTotal[pairKey(e), default: 0] += 1 }
        for (i, edge) in graph.edges.enumerated() {
            let labelSize = edge.label.map { DiagramText.size($0, font: DiagramText.labelFont, maxWidth: 150) } ?? .zero
            if edge.from == edge.to {
                let f = frames[edge.from]
                let pts = horizontal
                    ? [CGPoint(x: f.midX - 10, y: f.maxY), CGPoint(x: f.midX - 18, y: f.maxY + 26), CGPoint(x: f.midX + 18, y: f.maxY + 26), CGPoint(x: f.midX + 10, y: f.maxY)]
                    : [CGPoint(x: f.maxX, y: f.midY - 8), CGPoint(x: f.maxX + 28, y: f.midY - 16), CGPoint(x: f.maxX + 28, y: f.midY + 16), CGPoint(x: f.maxX, y: f.midY + 8)]
                let labelCenter = horizontal ? CGPoint(x: f.midX, y: f.maxY + 26 + labelSize.height / 2 + 4)
                    : CGPoint(x: f.maxX + 34 + labelSize.width / 2, y: f.midY)
                edges.append(PlacedEdge(edge: edge, points: pts, reversed: false, selfLoop: true,
                                        labelCenter: edge.label == nil ? nil : labelCenter, labelSize: labelSize))
                continue
            }
            guard let chain = chains[i] else { continue }
            var points = chain.map(center)
            points[0] = ports["\(i)-true"] ?? points[0]
            points[points.count - 1] = ports["\(i)-false"] ?? points[points.count - 1]
            let key = pairKey(edge)
            let total = pairTotal[key] ?? 1
            let nth = pairSeen[key, default: 0]
            pairSeen[key] = nth + 1
            let lean = total > 1 ? CGFloat(nth) - CGFloat(total - 1) / 2 : 0
            var labelCenter: CGPoint?
            if edge.label != nil {
                if let holder = labelHolder[i] { labelCenter = center(holder) }
                else { labelCenter = CGPoint(x: (points[0].x + points[points.count - 1].x) / 2, y: (points[0].y + points[points.count - 1].y) / 2) }
                if lean != 0, var c = labelCenter {
                    let push = (horizontal ? labelSize.height / 2 + 6 : labelSize.width / 2 + 9) * (lean > 0 ? 1 : -1)
                    if horizontal { c.y += push } else { c.x += push }
                    labelCenter = c
                }
            }
            edges.append(PlacedEdge(edge: edge, points: points, reversed: reversed.contains(i), selfLoop: false,
                                    labelCenter: labelCenter, labelSize: labelSize))
        }

        // 7. Subgraph frames, innermost first so parents can wrap their children.
        func depth(_ g: Int) -> Int { var d = 0; var p = graph.groups[g].parent; while let q = p { d += 1; p = graph.groups[q].parent }; return d }
        var groupFrames: [Int: CGRect] = [:]
        for g in graph.groups.indices.sorted(by: { depth($0) > depth($1) }) {
            var box: CGRect?
            for (v, node) in graph.nodes.enumerated() where node.group == g { box = box.map { $0.union(frames[v]) } ?? frames[v] }
            for (child, frame) in groupFrames where graph.groups[child].parent == g { box = box.map { $0.union(frame) } ?? frame }
            guard var b = box else { continue }
            b = b.insetBy(dx: -14, dy: -12)
            b.origin.y -= 18
            b.size.height += 18
            groupFrames[g] = b
            groups.append(PlacedGroup(title: graph.groups[g].title, frame: b, depth: depth(g)))
        }
        groups.sort { $0.depth < $1.depth }

        var bounds = frames.reduce(CGRect.null) { $0.union($1) }
        for g in groups { bounds = bounds.union(g.frame) }
        for e in edges {
            for p in e.points { bounds = bounds.union(CGRect(origin: p, size: .zero)) }
            if let c = e.labelCenter { bounds = bounds.union(CGRect(x: c.x - e.labelSize.width / 2 - 6, y: c.y - e.labelSize.height / 2 - 3, width: e.labelSize.width + 12, height: e.labelSize.height + 6)) }
        }
        // Shift so nothing sits above or left of the margin.
        let dx = Self.margin - min(bounds.minX, Self.margin)
        let dy = Self.margin - min(bounds.minY, Self.margin)
        if dx != 0 || dy != 0 {
            frames = frames.map { $0.offsetBy(dx: dx, dy: dy) }
            groups = groups.map { PlacedGroup(title: $0.title, frame: $0.frame.offsetBy(dx: dx, dy: dy), depth: $0.depth) }
            edges = edges.map { e in
                var e = e
                e.points = e.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                e.labelCenter = e.labelCenter.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                return e
            }
            bounds = bounds.offsetBy(dx: dx, dy: dy)
        }
        size = CGSize(width: ceil(bounds.maxX + Self.margin), height: ceil(bounds.maxY + Self.margin))
    }
}

// MARK: - Drawing

enum DiagramStyle {
    static let nodeFill = Color(hex: 0x14121B)
    static let nodeStroke = Palette.accent.opacity(0.55)
    static let edge = Palette.lavenderGray.opacity(0.75)
    static let groupFill = Palette.accent.opacity(0.03)
    static let groupStroke = Palette.edge
}

struct NodeOutline: Shape {
    let kind: FlowGraph.Shape

    func path(in r: CGRect) -> Path {
        var p = Path()
        switch kind {
        case .rect, .subroutine: p.addRoundedRect(in: r, cornerSize: CGSize(width: 6, height: 6), style: .continuous)
        case .round: p.addRoundedRect(in: r, cornerSize: CGSize(width: 14, height: 14), style: .continuous)
        case .stadium: p.addRoundedRect(in: r, cornerSize: CGSize(width: r.height / 2, height: r.height / 2))
        case .circle, .start, .end: p.addEllipse(in: r)
        case .diamond:
            p.addLines([CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.midY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)])
            p.closeSubpath()
        case .hexagon:
            let i = min(14, r.width * 0.18)
            p.addLines([CGPoint(x: r.minX + i, y: r.minY), CGPoint(x: r.maxX - i, y: r.minY), CGPoint(x: r.maxX, y: r.midY),
                        CGPoint(x: r.maxX - i, y: r.maxY), CGPoint(x: r.minX + i, y: r.maxY), CGPoint(x: r.minX, y: r.midY)])
            p.closeSubpath()
        case .parallelogram:
            p.addLines([CGPoint(x: r.minX + 12, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX - 12, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)])
            p.closeSubpath()
        case .flag:
            p.addLines([CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY),
                        CGPoint(x: r.minX + 12, y: r.midY)])
            p.closeSubpath()
        case .cylinder:
            let ry: CGFloat = 6, k: CGFloat = 0.5523
            let rx = r.width / 2
            p.addEllipse(in: CGRect(x: r.minX, y: r.minY, width: r.width, height: ry * 2))
            p.move(to: CGPoint(x: r.minX, y: r.minY + ry))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY - ry))
            p.addCurve(to: CGPoint(x: r.midX, y: r.maxY), control1: CGPoint(x: r.minX, y: r.maxY - ry + k * ry), control2: CGPoint(x: r.midX - k * rx, y: r.maxY))
            p.addCurve(to: CGPoint(x: r.maxX, y: r.maxY - ry), control1: CGPoint(x: r.midX + k * rx, y: r.maxY), control2: CGPoint(x: r.maxX, y: r.maxY - ry + k * ry))
            p.addLine(to: CGPoint(x: r.maxX, y: r.minY + ry))
        }
        return p
    }
}

struct FlowDiagramView: View {
    let graph: FlowGraph
    let layout: FlowLayout

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(layout.groups.enumerated()), id: \.offset) { _, group in
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(DiagramStyle.groupFill)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DiagramStyle.groupStroke, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                    .frame(width: group.frame.width, height: group.frame.height)
                    .position(x: group.frame.midX, y: group.frame.midY)
                Text(group.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    .frame(width: max(0, group.frame.width - 20), alignment: .leading)
                    .position(x: group.frame.midX, y: group.frame.minY + 13)
            }
            Canvas { context, _ in
                for edge in layout.edges { draw(edge, in: &context) }
            }
            .frame(width: layout.size.width, height: layout.size.height)
            ForEach(Array(graph.nodes.enumerated()), id: \.offset) { index, node in
                nodeView(node).frame(width: layout.frames[index].width, height: layout.frames[index].height)
                    .position(x: layout.frames[index].midX, y: layout.frames[index].midY)
            }
            ForEach(Array(layout.edges.enumerated()), id: \.offset) { _, edge in
                if let label = edge.edge.label, let c = edge.labelCenter {
                    Text(label).font(.system(size: 11)).foregroundStyle(Palette.textMuted).multilineTextAlignment(.center)
                        .frame(width: edge.labelSize.width, height: edge.labelSize.height)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .position(c)
                }
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    @ViewBuilder private func nodeView(_ node: FlowGraph.Node) -> some View {
        switch node.shape {
        case .start:
            Circle().fill(Palette.lavenderGray)
        case .end:
            Circle().strokeBorder(Palette.lavenderGray, lineWidth: 1.5).overlay(Circle().fill(Palette.lavenderGray).padding(4))
        default:
            ZStack {
                NodeOutline(kind: node.shape).fill(node.shape == .diamond ? Color(hex: 0x1B1726) : DiagramStyle.nodeFill)
                NodeOutline(kind: node.shape).stroke(DiagramStyle.nodeStroke, lineWidth: 1.2)
                if node.shape == .subroutine {
                    HStack { Rectangle().fill(DiagramStyle.nodeStroke).frame(width: 1); Spacer(); Rectangle().fill(DiagramStyle.nodeStroke).frame(width: 1) }
                        .padding(.horizontal, 7)
                }
                Text(node.label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text)
                    .multilineTextAlignment(.center).lineSpacing(1).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, node.shape == .diamond ? 18 : 10)
            }
        }
    }

    private func draw(_ placed: FlowLayout.PlacedEdge, in context: inout GraphicsContext) {
        let pts = placed.points
        guard pts.count >= 2 else { return }
        var path = Path()
        path.move(to: pts[0])
        if placed.selfLoop, pts.count == 4 {
            path.addCurve(to: pts[3], control1: pts[1], control2: pts[2])
        } else {
            for (a, b) in zip(pts, pts.dropFirst()) {
                if layout.horizontal {
                    let dx = (b.x - a.x) / 2
                    path.addCurve(to: b, control1: CGPoint(x: a.x + dx, y: a.y), control2: CGPoint(x: b.x - dx, y: b.y))
                } else {
                    let dy = (b.y - a.y) / 2
                    path.addCurve(to: b, control1: CGPoint(x: a.x, y: a.y + dy), control2: CGPoint(x: b.x, y: b.y - dy))
                }
            }
        }
        let edge = placed.edge
        let style: StrokeStyle
        switch edge.style {
        case .solid: style = StrokeStyle(lineWidth: 1.3, lineCap: .round)
        case .dotted: style = StrokeStyle(lineWidth: 1.3, lineCap: .round, dash: [3, 4])
        case .thick: style = StrokeStyle(lineWidth: 2.6, lineCap: .round)
        }
        context.stroke(path, with: .color(DiagramStyle.edge), style: style)
        // Heads: the edge's target is the chain's end unless the chain was reversed to break a cycle.
        let endIndex = pts.count - 1
        func direction(at index: Int) -> CGVector {
            let tip = pts[index]
            let neighbour = index == 0 ? pts[1] : pts[index - 1]
            var v: CGVector
            if placed.selfLoop {
                v = CGVector(dx: tip.x - neighbour.x, dy: tip.y - neighbour.y)
            } else if layout.horizontal {
                v = CGVector(dx: tip.x > neighbour.x ? 1 : -1, dy: 0)
            } else {
                v = CGVector(dx: 0, dy: tip.y > neighbour.y ? 1 : -1)
            }
            let length = max(0.001, hypot(v.dx, v.dy))
            return CGVector(dx: v.dx / length, dy: v.dy / length)
        }
        let headIndex = placed.reversed ? 0 : endIndex
        let tailIndex = placed.reversed ? endIndex : 0
        drawHead(edge.head, at: pts[headIndex], direction: direction(at: headIndex), in: &context)
        drawHead(edge.tail, at: pts[tailIndex], direction: direction(at: tailIndex), in: &context)
    }

    private func drawHead(_ head: FlowGraph.Head, at tip: CGPoint, direction d: CGVector, in context: inout GraphicsContext) {
        let normal = CGVector(dx: -d.dy, dy: d.dx)
        switch head {
        case .none: return
        case .arrow:
            let back = CGPoint(x: tip.x - d.dx * 8.5, y: tip.y - d.dy * 8.5)
            var p = Path()
            p.move(to: tip)
            p.addLine(to: CGPoint(x: back.x + normal.dx * 4.5, y: back.y + normal.dy * 4.5))
            p.addLine(to: CGPoint(x: back.x - normal.dx * 4.5, y: back.y - normal.dy * 4.5))
            p.closeSubpath()
            context.fill(p, with: .color(Palette.lavenderGray))
        case .cross:
            let c = CGPoint(x: tip.x - d.dx * 6, y: tip.y - d.dy * 6)
            var p = Path()
            p.move(to: CGPoint(x: c.x - 4, y: c.y - 4)); p.addLine(to: CGPoint(x: c.x + 4, y: c.y + 4))
            p.move(to: CGPoint(x: c.x + 4, y: c.y - 4)); p.addLine(to: CGPoint(x: c.x - 4, y: c.y + 4))
            context.stroke(p, with: .color(Palette.lavenderGray), lineWidth: 1.5)
        case .circle:
            let c = CGPoint(x: tip.x - d.dx * 4.5, y: tip.y - d.dy * 4.5)
            context.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(Palette.lavenderGray))
        }
    }
}

// MARK: - Sequence layout and drawing

@MainActor struct SequenceLayout {
    struct Row {
        enum Kind { case message, selfMessage, note, blockLabel, blockDivider }
        var kind: Kind
        var item: SequenceDiagram.Item
        var y: CGFloat
        var labelRect: CGRect
    }
    struct Block { var kind: String; var label: String; var frame: CGRect; var dividers: [(y: CGFloat, label: String)] }

    var columns: [CGFloat] = []
    var boxes: [CGRect] = []
    var rows: [Row] = []
    var blocks: [Block] = []
    var lifelineEnd: CGFloat = 0
    var size: CGSize = .zero

    init(_ d: SequenceDiagram) {
        let margin: CGFloat = 16
        let headerFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        let textFont = NSFont.systemFont(ofSize: 11.5)
        let n = d.participants.count
        let boxSizes = d.participants.map { p -> CGSize in
            let t = DiagramText.size(p.label, font: headerFont, maxWidth: 150)
            return CGSize(width: max(t.width + 28 + (p.actor ? 16 : 0), 88), height: max(t.height + 16, 36))
        }
        let boxHeight = boxSizes.map(\.height).max() ?? 36
        var gaps = (0..<max(0, n - 1)).map { (boxSizes[$0].width + boxSizes[$0 + 1].width) / 2 + 28 }
        var extraRight: CGFloat = 0
        var extraLeft: CGFloat = 0
        func require(_ a: Int, _ b: Int, _ width: CGFloat) {
            guard a < b else { return }
            let current = gaps[a..<b].reduce(0, +)
            guard current < width else { return }
            let add = (width - current) / CGFloat(b - a)
            for i in a..<b { gaps[i] += add }
        }
        let sortedItems = d.items.sorted { lhs, rhs in
            func span(_ i: SequenceDiagram.Item) -> Int {
                if case .message(let f, let t, _, _, _, _, _) = i { return abs(t - f) }
                return 0
            }
            return span(lhs) < span(rhs)
        }
        for item in sortedItems {
            switch item {
            case .message(let from, let to, let text, _, _, _, let number):
                let label = (number.map { "\($0). " } ?? "") + text
                let w = DiagramText.size(label, font: textFont, maxWidth: 260).width
                if from == to {
                    if from < n - 1 { gaps[from] = max(gaps[from], w + 56) } else { extraRight = max(extraRight, w + 56) }
                } else {
                    require(min(from, to), max(from, to), w + 40)
                }
            case .note(let from, let to, let side, let text):
                let w = DiagramText.size(text, font: textFont, maxWidth: 220).width + 24
                switch side {
                case .over: require(from, to, w - 40)
                case .right: if from < n - 1 { gaps[from] = max(gaps[from], w + 40) } else { extraRight = max(extraRight, w + 16) }
                case .left: if from > 0 { gaps[from - 1] = max(gaps[from - 1], w + 40) } else { extraLeft = max(extraLeft, w + 16) }
                }
            default: break
            }
        }
        var x = margin + max(boxSizes.first?.width ?? 0, 0) / 2 + extraLeft
        for i in 0..<n {
            columns.append(x)
            boxes.append(CGRect(x: x - boxSizes[i].width / 2, y: margin, width: boxSizes[i].width, height: boxHeight))
            if i < n - 1 { x += gaps[i] }
        }
        var y = margin + boxHeight + 24
        var open: [(kind: String, label: String, top: CGFloat, minCol: Int, maxCol: Int, dividers: [(CGFloat, String)])] = []
        func touch(_ cols: Int...) {
            for i in open.indices { for c in cols { open[i].minCol = min(open[i].minCol, c); open[i].maxCol = max(open[i].maxCol, c) } }
        }
        for item in d.items {
            switch item {
            case .message(let from, let to, let text, _, _, _, let number):
                let label = (number.map { "\($0). " } ?? "") + text
                touch(from, to)
                if from == to {
                    let s = DiagramText.size(label, font: textFont, maxWidth: 240)
                    rows.append(Row(kind: .selfMessage, item: item, y: y,
                                    labelRect: CGRect(x: columns[from] + 34, y: y + 4, width: s.width, height: s.height)))
                    y += max(40, s.height + 18)
                } else {
                    let width = max(60, abs(columns[to] - columns[from]) - 28)
                    let s = DiagramText.size(label, font: textFont, maxWidth: width)
                    let mid = (columns[from] + columns[to]) / 2
                    rows.append(Row(kind: .message, item: item, y: y + s.height + 6,
                                    labelRect: CGRect(x: mid - s.width / 2, y: y, width: s.width, height: s.height)))
                    y += s.height + 30
                }
            case .note(let from, let to, let side, let text):
                touch(from, to)
                let s = DiagramText.size(text, font: textFont, maxWidth: 220)
                let w = s.width + 20, h = s.height + 12
                var rect: CGRect
                switch side {
                case .over:
                    let left = columns[from] - (from == to ? w / 2 : 30)
                    let right = columns[to] + (from == to ? w / 2 : 30)
                    let width = max(right - left, w)
                    rect = CGRect(x: (left + right) / 2 - width / 2, y: y, width: width, height: h)
                case .right: rect = CGRect(x: columns[from] + 12, y: y, width: w, height: h)
                case .left: rect = CGRect(x: columns[from] - 12 - w, y: y, width: w, height: h)
                }
                rows.append(Row(kind: .note, item: item, y: y, labelRect: rect))
                y += h + 14
            case .blockStart(let kind, let label):
                open.append((kind, label, y, Int.max, Int.min, []))
                y += 30
            case .blockElse(_, let label):
                if !open.isEmpty { open[open.count - 1].dividers.append((y, label)) }
                y += 28
            case .blockEnd:
                guard let b = open.popLast() else { continue }
                let minCol = b.minCol == Int.max ? 0 : b.minCol
                let maxCol = b.maxCol == Int.min ? max(0, n - 1) : b.maxCol
                let inset = CGFloat(open.count) * 8
                let left = columns[minCol] - boxSizes[minCol].width / 2 - 6 + inset
                let right = columns[maxCol] + boxSizes[maxCol].width / 2 + 6 - inset
                blocks.append(Block(kind: b.kind, label: b.label, frame: CGRect(x: left, y: b.top, width: max(right - left, 140), height: y - b.top + 4),
                                    dividers: b.dividers.map { (y: $0.0, label: $0.1) }))
                // Wider blocks enclose the ones inside them.
                if !open.isEmpty { open[open.count - 1].minCol = min(open[open.count - 1].minCol, minCol); open[open.count - 1].maxCol = max(open[open.count - 1].maxCol, maxCol) }
                y += 14
            }
        }
        lifelineEnd = y + 6
        var right = (columns.last ?? 0) + (boxSizes.last?.width ?? 0) / 2 + extraRight
        for r in rows { right = max(right, r.labelRect.maxX + 8) }
        for b in blocks { right = max(right, b.frame.maxX) }
        size = CGSize(width: ceil(right + margin), height: ceil(lifelineEnd + margin))
    }
}

struct SequenceDiagramView: View {
    let diagram: SequenceDiagram
    let layout: SequenceLayout

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(layout.blocks.enumerated()), id: \.offset) { _, block in
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.accent.opacity(0.025))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.lavenderGray.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                    .frame(width: block.frame.width, height: block.frame.height)
                    .position(x: block.frame.midX, y: block.frame.midY)
                HStack(spacing: 6) {
                    Text(block.kind).font(.system(size: 10.5, weight: .bold, design: .monospaced)).foregroundStyle(Palette.onAccent)
                        .padding(.horizontal, 6).frame(height: 17).background(Palette.accent.opacity(0.85), in: RoundedRectangle(cornerRadius: 4))
                    if !block.label.isEmpty { Text("[\(block.label)]").font(.system(size: 11)).foregroundStyle(Palette.textMuted).lineLimit(1) }
                }
                .frame(width: block.frame.width - 16, alignment: .leading)
                .position(x: block.frame.midX, y: block.frame.minY + 14)
                ForEach(Array(block.dividers.enumerated()), id: \.offset) { _, divider in
                    Path { p in
                        p.move(to: CGPoint(x: block.frame.minX, y: divider.y))
                        p.addLine(to: CGPoint(x: block.frame.maxX, y: divider.y))
                    }
                    .stroke(Palette.lavenderGray.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    Text(divider.label.isEmpty ? "else" : "[\(divider.label)]").font(.system(size: 11)).foregroundStyle(Palette.textMuted).lineLimit(1)
                        .frame(width: block.frame.width - 16, alignment: .leading)
                        .position(x: block.frame.midX, y: divider.y + 12)
                }
            }
            Canvas { context, _ in
                for (i, x) in layout.columns.enumerated() {
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: layout.boxes[i].maxY))
                    line.addLine(to: CGPoint(x: x, y: layout.lifelineEnd))
                    context.stroke(line, with: .color(Palette.lavenderGray.opacity(0.22)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
                for row in layout.rows { draw(row, in: &context) }
            }
            .frame(width: layout.size.width, height: layout.size.height)
            ForEach(Array(diagram.participants.enumerated()), id: \.offset) { i, p in
                HStack(spacing: 5) {
                    if p.actor { Image(systemName: "person.fill").font(.system(size: 11)).foregroundStyle(Palette.accent) }
                    Text(p.label).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.text).multilineTextAlignment(.center)
                }
                .frame(width: layout.boxes[i].width, height: layout.boxes[i].height)
                .background(DiagramStyle.nodeFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DiagramStyle.nodeStroke, lineWidth: 1.2))
                .position(x: layout.boxes[i].midX, y: layout.boxes[i].midY)
            }
            ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
                label(row)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    @ViewBuilder private func label(_ row: SequenceLayout.Row) -> some View {
        switch row.item {
        case .message(_, _, let text, _, _, _, let number):
            Text((number.map { "\($0). " } ?? "") + text).font(.system(size: 11.5)).foregroundStyle(Palette.textSoft)
                .multilineTextAlignment(row.kind == .selfMessage ? .leading : .center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: row.labelRect.width, alignment: row.kind == .selfMessage ? .leading : .center)
                .position(x: row.labelRect.midX, y: row.labelRect.midY)
        case .note(_, _, _, let text):
            Text(text).font(.system(size: 11.5)).foregroundStyle(Palette.text).multilineTextAlignment(.leading)
                .frame(width: row.labelRect.width - 20, height: row.labelRect.height - 12)
                .frame(width: row.labelRect.width, height: row.labelRect.height)
                .background(Palette.accentWash, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.accent.opacity(0.35), lineWidth: 1))
                .position(x: row.labelRect.midX, y: row.labelRect.midY)
        default:
            EmptyView()
        }
    }

    private func draw(_ row: SequenceLayout.Row, in context: inout GraphicsContext) {
        guard case .message(let from, let to, _, let dashed, let head, let both, _) = row.item else { return }
        let style = StrokeStyle(lineWidth: 1.3, lineCap: .round, dash: dashed ? [5, 4] : [])
        let color = GraphicsContext.Shading.color(DiagramStyle.edge)
        if row.kind == .selfMessage {
            let x = layout.columns[from]
            var p = Path()
            p.move(to: CGPoint(x: x, y: row.y + 4))
            p.addLine(to: CGPoint(x: x + 26, y: row.y + 4))
            p.addLine(to: CGPoint(x: x + 26, y: row.y + 24))
            p.addLine(to: CGPoint(x: x + 2, y: row.y + 24))
            context.stroke(p, with: color, style: style)
            arrow(head, tip: CGPoint(x: x + 1, y: row.y + 24), dx: -1, in: &context)
            return
        }
        let a = layout.columns[from], b = layout.columns[to]
        let dir: CGFloat = b > a ? 1 : -1
        var p = Path()
        p.move(to: CGPoint(x: a, y: row.y))
        p.addLine(to: CGPoint(x: b - dir * 1, y: row.y))
        context.stroke(p, with: color, style: style)
        arrow(head, tip: CGPoint(x: b - dir * 1, y: row.y), dx: dir, in: &context)
        if both { arrow(head, tip: CGPoint(x: a + dir * 1, y: row.y), dx: -dir, in: &context) }
    }

    private func arrow(_ head: SequenceDiagram.Head, tip: CGPoint, dx: CGFloat, in context: inout GraphicsContext) {
        switch head {
        case .none: return
        case .filled:
            var p = Path()
            p.move(to: tip)
            p.addLine(to: CGPoint(x: tip.x - dx * 9, y: tip.y - 4.5))
            p.addLine(to: CGPoint(x: tip.x - dx * 9, y: tip.y + 4.5))
            p.closeSubpath()
            context.fill(p, with: .color(Palette.lavenderGray))
        case .async:
            var p = Path()
            p.move(to: CGPoint(x: tip.x - dx * 9, y: tip.y - 5))
            p.addLine(to: tip)
            p.addLine(to: CGPoint(x: tip.x - dx * 9, y: tip.y + 5))
            context.stroke(p, with: .color(Palette.lavenderGray), lineWidth: 1.4)
        case .cross:
            let c = CGPoint(x: tip.x - dx * 6, y: tip.y)
            var p = Path()
            p.move(to: CGPoint(x: c.x - 4, y: c.y - 4)); p.addLine(to: CGPoint(x: c.x + 4, y: c.y + 4))
            p.move(to: CGPoint(x: c.x + 4, y: c.y - 4)); p.addLine(to: CGPoint(x: c.x - 4, y: c.y + 4))
            context.stroke(p, with: .color(Palette.lavenderGray), lineWidth: 1.5)
        }
    }
}

// MARK: - Block

/// A ```mermaid block drawn natively, with its source one click away.
struct DiagramBlock: View {
    let source: String
    @State private var showSource = false

    var body: some View {
        switch MermaidParser.parse(source) {
        case .flow(let graph):
            let layout = FlowLayout(graph)
            framed(kind: kindName, size: layout.size) { FlowDiagramView(graph: graph, layout: layout) }
        case .sequence(let diagram):
            let layout = SequenceLayout(diagram)
            framed(kind: diagram.title.map { "sequence · \($0)" } ?? "sequence", size: layout.size) {
                SequenceDiagramView(diagram: diagram, layout: layout)
            }
        case .pie(let spec):
            ChartBlock(spec: spec, source: source, kind: "pie")
        case .unsupported(let kind):
            CodeBlock(language: "mermaid", code: source,
                      note: kind.isEmpty ? "empty diagram" : "Platform can't draw \(kind) diagrams yet")
        }
    }

    private var kindName: String {
        let first = source.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("%%") }
        let word = first.map { String($0.trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace && $0 != ";" }).lowercased() } ?? ""
        switch word {
        case "statediagram", "statediagram-v2": return "state diagram"
        case "mindmap": return "mind map"
        default: return "flowchart"
        }
    }

    private func framed<Content: View>(kind: String, size: CGSize, @ViewBuilder content: @escaping () -> Content) -> some View {
        VisualFrame(kind: kind, source: source, showSource: $showSource, image: {
            let renderer = ImageRenderer(content: content().background(Palette.raised))
            renderer.scale = 2
            return renderer.nsImage
        }) {
            DiagramCanvas(size: size, content: content)
        }
    }
}

/// Centres a fixed-size drawing. A little too wide: scaled down to fit. Much too wide: scrolls sideways.
struct DiagramCanvas<Content: View>: View {
    let size: CGSize
    @ViewBuilder let content: () -> Content
    @State private var available: CGFloat = 0

    private var scale: CGFloat {
        guard available > 0, size.width > available else { return 1 }
        let fit = available / size.width
        return fit >= 0.7 ? fit : 1
    }

    var body: some View {
        let s = scale
        ScrollView(.horizontal) {
            content()
                .frame(width: size.width, height: size.height)
                .scaleEffect(s, anchor: .topLeading)
                .frame(width: size.width * s, height: size.height * s, alignment: .topLeading)
                .frame(minWidth: available)
        }
        .scrollIndicators(size.width * s > available + 1 ? .visible : .never)
        .frame(height: size.height * s)
        .frame(maxWidth: .infinity)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { available = geo.size.width }
                .onChange(of: geo.size.width) { _, w in available = w }
        })
        .padding(.vertical, 8)
    }
}

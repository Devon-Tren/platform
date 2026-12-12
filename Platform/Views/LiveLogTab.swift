import SwiftUI
import PlatformKit

private struct LogLine: Identifiable {
    enum Style { case normal, dim, error, strong }
    let id: String
    let time: Date
    let text: String
    let style: Style
}

struct LiveLogTab: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask
    @State private var chosenRun: UUID?

    private var runID: UUID? { chosenRun ?? task.runID ?? task.runIDs.last }
    private var events: [AgentEvent] { runID.flatMap { model.agentEvents[$0] } ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            if task.runIDs.count > 1 {
                HStack {
                    Text("Run").sectionLabel()
                    let runs = task.runIDs
                    MenuPicker(selection: Binding(get: { runID ?? runs.last! }, set: { chosenRun = $0 }), options: runs,
                               title: { id in "Attempt \((runs.firstIndex(of: id) ?? 0) + 1)" })
                        .frame(width: 140)
                    Spacer()
                }
                .padding(.horizontal, 28).padding(.vertical, 8)
            }
            logBody
        }
        .task(id: runID) {
            if let runID, (model.agentEvents[runID] ?? []).isEmpty {
                model.send(.requestLogs(runID: runID, afterSequence: 0))
            }
        }
    }

    @ViewBuilder private var logBody: some View {
        let lines = Self.lines(from: events)
        if lines.isEmpty {
            Text(runID == nil ? "This task has not started a run yet." : "No log events yet.")
                .foregroundStyle(Palette.textFaint).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(lines) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(Format.time(line.time)).foregroundStyle(Palette.textFaint).font(Palette.monoSmall)
                                Text(line.text).font(Palette.mono).foregroundStyle(color(line.style))
                                    .textSelection(.enabled)
                                    .lineLimit(line.style == .dim ? 1 : nil)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .id(line.id)
                        }
                    }
                    .padding(.horizontal, 28).padding(.vertical, 14)
                }
                .onChange(of: lines.last?.id) {
                    if task.status.isActive, let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onAppear { if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
    }

    private func color(_ s: LogLine.Style) -> Color {
        switch s {
        case .normal: Palette.text
        case .dim: Palette.textFaint
        case .error: Palette.fail
        case .strong: Palette.accent
        }
    }

    private static func compact(_ s: String, limit: Int = 400) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > limit ? String(one.prefix(limit)) + "…" : one
    }

    /// "Read  src/shout.ts" instead of the tool's raw JSON input. Paths are shown relative to the worktree.
    fileprivate static func describeTool(_ name: String, _ input: String) -> String {
        guard let data = input.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return "\(name)  \(compact(input))"
        }
        func relative(_ path: String) -> String {
            guard let range = path.range(of: "/worktrees/") else { return path }
            let rest = path[range.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return String(rest) }
            return String(rest[rest.index(after: slash)...])
        }
        var parts: [String] = []
        if let path = (object["file_path"] ?? object["path"] ?? object["notebook_path"]) as? String { parts.append(relative(path)) }
        if let pattern = object["pattern"] as? String { parts.append("\"\(pattern)\"") }
        if let content = object["content"] as? String {
            let n = content.split(separator: "\n", omittingEmptySubsequences: false).count
            parts.append("(\(n) line\(n == 1 ? "" : "s"))")
        }
        if let old = object["old_string"] as? String, let new = object["new_string"] as? String {
            parts.append("(−\(old.split(separator: "\n", omittingEmptySubsequences: false).count) +\(new.split(separator: "\n", omittingEmptySubsequences: false).count) lines)")
        }
        if name == "StructuredOutput" { parts.append("final report") }
        return parts.isEmpty ? "\(name)  \(compact(input))" : "\(name)  " + parts.joined(separator: "  ")
    }

    fileprivate static func lines(from events: [AgentEvent]) -> [LogLine] {
        var out: [LogLine] = []
        var deltaStart: AgentEvent?
        var delta = ""
        var lastStreamed: String?
        func flush() {
            if let d = deltaStart {
                out.append(LogLine(id: d.id, time: d.timestamp, text: delta, style: .normal))
                lastStreamed = delta.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            deltaStart = nil; delta = ""
        }
        for e in events {
            if case .textDelta(let t) = e.kind {
                if deltaStart == nil { deltaStart = e }
                delta += t
                continue
            }
            flush()
            // Claude streams a message as deltas and then repeats it whole; show it once.
            if case .message(let t) = e.kind, t.trimmingCharacters(in: .whitespacesAndNewlines) == lastStreamed {
                lastStreamed = nil
                continue
            }
            lastStreamed = nil
            let line: (String, LogLine.Style)
            switch e.kind {
            case .started(let pid): line = ("● started (pid \(pid))", .strong)
            case .message(let t): line = (t, .normal)
            case .textDelta: continue
            case .toolStart(_, let name, let input): line = ("▸ " + describeTool(name, input), .strong)
            case .toolEnd(_, let out): line = ("   ◂ \(compact(out, limit: 200))", .dim)
            case .fileChange(let paths): line = ("✎ " + paths.joined(separator: ", "), .normal)
            case .usage(let u):
                var parts: [String] = []
                if let v = u.inputTokens { parts.append("in \(v)") }
                if let v = u.outputTokens { parts.append("out \(v)") }
                if let v = u.cachedInputTokens { parts.append("cached \(v)") }
                if let v = u.reasoningOutputTokens { parts.append("reasoning \(v)") }
                line = ("usage " + (parts.isEmpty ? "reported" : parts.joined(separator: " · ")), .dim)
            case .stderr(let t): line = (t, .error)
            case .error(let m): line = ("error: \(m)", .error)
            case .raw(let json): line = ("raw \(compact(json, limit: 160))", .dim)
            case .finished(let code): line = ("■ finished" + (code.map { " (exit \($0))" } ?? ""), .strong)
            }
            out.append(LogLine(id: e.id, time: e.timestamp, text: line.0, style: line.1))
        }
        flush()
        return out
    }
}

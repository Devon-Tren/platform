import SwiftUI
import PlatformKit

struct DiffTab: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask
    @State private var rows: [Row] = []

    struct Row: Identifiable {
        enum Kind { case add, del, hunk, header, context }
        let id: Int
        let text: String
        let kind: Kind
    }

    var body: some View {
        Group {
            if task.candidateCommit == nil {
                Text("No candidate commit yet.").foregroundStyle(Palette.textFaint).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let diff = model.diffs[task.id] {
                content(diff)
            } else {
                Spinner(size: 22).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: task.candidateCommit) {
            if task.candidateCommit != nil { model.send(.requestDiff(taskID: task.id)) }
        }
    }

    private func content(_ diff: TaskDiff) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                if !diff.verificationSurface.isEmpty {
                    Callout(text: "Verification surface changed — this candidate edits tests or build/lint config:\n"
                            + diff.verificationSurface.joined(separator: "\n"), tint: Palette.warn)
                }
                if diff.truncated { Callout(text: "Diff truncated — showing only part of the full diff.", tint: Palette.warn, icon: "scissors") }
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(diff.files) { f in
                            HStack(spacing: 10) {
                                Text(f.status).font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(statusColor(f.status)).frame(width: 16)
                                Text(f.path).font(Palette.mono).foregroundStyle(Palette.text)
                                Spacer()
                            }
                            .padding(.vertical, 2).contentShape(Rectangle())
                            .onTapGesture(count: 2) { model.send(.openInEditor(taskID: task.id, relativePath: f.path, line: nil)) }
                            .help("Double-click to open in editor")
                        }
                    }
                }
                .frame(maxHeight: 130)
                Text(diff.stat).font(Palette.monoSmall).foregroundStyle(Palette.textMuted).textSelection(.enabled).lineLimit(8)
            }
            .padding(.horizontal, 28).padding(.vertical, 12)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            ScrollView([.horizontal, .vertical]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        Text(row.text.isEmpty ? " " : row.text)
                            .font(Palette.mono).foregroundStyle(fg(row.kind))
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 28)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(bg(row.kind))
                    }
                }
                .textSelection(.enabled)
            }
            .background(Palette.raised)
        }
        .onChange(of: diff, initial: true) { _, d in rows = Self.parse(d.unified) }
    }

    private func statusColor(_ s: String) -> Color {
        switch s.first { case "A": Palette.pass; case "D": Palette.fail; default: Palette.accent }
    }
    private func fg(_ k: Row.Kind) -> Color {
        switch k { case .add: Palette.pass; case .del: Palette.fail; case .hunk: Palette.accentBright; case .header: Palette.textMuted; case .context: Palette.text.opacity(0.85) }
    }
    private func bg(_ k: Row.Kind) -> Color {
        switch k { case .add: Palette.pass.opacity(0.08); case .del: Palette.fail.opacity(0.08); case .hunk: Palette.accent.opacity(0.12); default: .clear }
    }

    static func parse(_ unified: String) -> [Row] {
        unified.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { i, sub in
            let s = String(sub)
            let kind: Row.Kind
            if s.hasPrefix("@@") { kind = .hunk }
            else if s.hasPrefix("+++") || s.hasPrefix("---") || s.hasPrefix("diff ") || s.hasPrefix("index ") || s.hasPrefix("new file") || s.hasPrefix("deleted file") || s.hasPrefix("similarity") || s.hasPrefix("rename ") { kind = .header }
            else if s.hasPrefix("+") { kind = .add }
            else if s.hasPrefix("-") { kind = .del }
            else { kind = .context }
            return Row(id: i, text: s, kind: kind)
        }
    }
}

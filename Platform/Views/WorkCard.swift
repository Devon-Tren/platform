import AppKit
import SwiftUI
import PlatformKit

/// An approved plan in the chat it came from: each task's progress live, then what changed (the worker's summary, the
/// review, screenshots and the diff) with Merge right there. A small job reads like an edit in the conversation; the
/// work still runs in its own worktree, passes its checks and a second AI's review before anything merges.
struct WorkCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.inChatPanel) private var inPanel
    let plan: ApprovedPlan
    /// The summary Platform posted when the plan finished (a system message with the plan's id), if it has.
    let completion: ChatMessage?

    var body: some View {
        let tasks = model.ledger?.tasks(inPlan: plan.id) ?? []
        let single = tasks.count == 1 ? tasks.first : nil
        VStack(alignment: .leading, spacing: 0) {
            header(tasks)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            VStack(alignment: .leading, spacing: 12) {
                if let single {
                    TaskWork(task: single, expanded: true)
                } else {
                    Text(plan.plan.goal).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(tasks) { task in
                        TaskWork(task: task, expanded: task.status == .readyToMerge || task.status == .failed)
                        if task.id != tasks.last?.id { Rectangle().fill(Palette.hairline).frame(height: 1) }
                    }
                }
                if let completion {
                    DisclosureLine(title: "Plan summary") {
                        Text(completion.text).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textMuted)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(14)
        }
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(borderColor(tasks), lineWidth: 1))
        .padding(.leading, inPanel ? 0 : 36)
    }

    private func header(_ tasks: [AgentTask]) -> some View {
        let state = Self.state(tasks)
        return HStack(spacing: 8) {
            Group {
                if state.working { Spinner(size: 11) } else if tasks.allSatisfy({ $0.status == .merged }) {
                    DrawnCheck(color: Palette.pass, size: 11, lineWidth: 1.9)
                } else {
                    Image(systemName: state.symbol).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(state.color)
                        .transition(.tickIn)
                }
            }
            .frame(width: 14)
            .animation(.spring(response: 0.32, dampingFraction: 0.7), value: state.label)
            Text(tasks.count == 1 ? "Small job" : "Plan · \(tasks.count) tasks").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.text)
            Text(state.label).font(.system(size: 11.5)).foregroundStyle(state.color).lineLimit(1)
            Spacer(minLength: 8)
            if tasks.count > 1 {
                Button("Timeline") { model.selection = .timeline }.buttonStyle(HeaderChipStyle()).font(.system(size: 11, weight: .medium))
            }
        }
        .padding(.horizontal, 14).frame(height: 36)
        .background(Palette.well)
    }

    private func borderColor(_ tasks: [AgentTask]) -> Color {
        if tasks.contains(where: { $0.status == .failed }) { return Palette.fail.opacity(0.45) }
        if tasks.contains(where: { $0.status == .readyToMerge }) { return Palette.accent.opacity(0.55) }
        return Palette.sage.opacity(0.22)
    }

    struct State {
        let label: String
        let symbol: String
        let color: Color
        let working: Bool
    }

    static func state(_ tasks: [AgentTask]) -> State {
        if tasks.isEmpty { return State(label: "Starting", symbol: "clock", color: Palette.textFaint, working: true) }
        let merged = tasks.filter { $0.status == .merged }.count
        if merged == tasks.count {
            return State(label: tasks.count == 1 ? "Merged" : "All \(tasks.count) merged", symbol: "checkmark.circle.fill", color: Palette.pass, working: false)
        }
        if tasks.contains(where: { $0.status == .failed }) {
            return State(label: "Needs you: a task failed", symbol: "exclamationmark.circle.fill", color: Palette.fail, working: false)
        }
        let ready = tasks.filter { $0.status == .readyToMerge }.count
        if ready > 0, !tasks.contains(where: { $0.status.isActive }) {
            return State(label: ready == 1 ? "Ready to merge" : "\(ready) ready to merge", symbol: "arrow.triangle.merge", color: Palette.accentBright, working: false)
        }
        if tasks.contains(where: { $0.status.isActive }) {
            return State(label: tasks.count == 1 ? "Working" : "\(merged) of \(tasks.count) merged", symbol: "", color: Palette.accent, working: true)
        }
        return State(label: "Queued", symbol: "clock", color: Palette.textMuted, working: false)
    }
}

/// One task inside a work card: what it's doing now, then what it changed.
private struct TaskWork: View {
    /// A worker's or reviewer's line with its `code`, **bold** and links drawn, not shown as punctuation.
    static func inline(_ text: String) -> AttributedString {
        var out = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
        for run in out.runs where run.inlinePresentationIntent?.contains(.code) == true {
            out[run.range].font = .system(size: 11.5, design: .monospaced)
            out[run.range].foregroundColor = Palette.accentBright
        }
        return out
    }

    @Environment(AppModel.self) private var model
    let task: AgentTask
    let expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(task.definition.id).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.color(for: task.status))
                Text(task.definition.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                HStack(spacing: 4) {
                    ProviderAvatar(provider: task.assignee.provider, size: 14)
                    Text(model.shortLabel(task.assignee)).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1)
                }
                .fixedSize()
            }
            phaseLine
            if expanded || task.status == .merged {
                if let summary = task.report?.summary, !summary.isEmpty, task.candidateCommit != nil {
                    Text(Self.inline(summary)).font(.system(size: 12.5)).foregroundStyle(Palette.textSoft).lineSpacing(2)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let review = task.review, task.candidateCommit != nil { reviewLine(review) }
                if let shots = task.screenshots, !shots.isEmpty { Shots(paths: shots) }
                if task.candidateCommit != nil { InlineDiff(task: task) }
                if let reason = task.failureReason, task.status == .failed {
                    Text(reason).font(.system(size: 12)).foregroundStyle(Palette.fail).lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            actions
        }
    }

    private var phaseLine: some View {
        let phase = Self.phase(task, model: model)
        let checks = task.status == .verifying ? model.verificationProgress[task.id] ?? [] : []
        return HStack(spacing: 6) {
            if task.status == .merged {
                // The tick draws itself in as the change lands.
                DrawnCheck(color: Palette.pass, size: 10, lineWidth: 1.7).frame(width: 12)
            } else if task.status.isActive {
                Spinner(size: 9)
            } else {
                Image(systemName: phase.symbol).font(.system(size: 9.5, weight: .bold)).foregroundStyle(phase.color)
                    .transition(.tickIn)
            }
            if !checks.isEmpty {
                HStack(spacing: 3) {
                    ForEach(checks) { result in
                        Group {
                            if result.passed {
                                DrawnCheck(size: 7.5, lineWidth: 1.5).frame(width: 12, height: 12)
                                    .background(Palette.pass.opacity(0.14), in: Circle())
                            } else {
                                Image(systemName: "xmark").font(.system(size: 6, weight: .heavy)).foregroundStyle(Palette.fail)
                                    .frame(width: 12, height: 12).background(Palette.fail.opacity(0.14), in: Circle())
                            }
                        }
                        .help(result.commandID)
                        .transition(.tickIn)
                    }
                }
                .animation(.spring(response: 0.32, dampingFraction: 0.62), value: checks.count)
            }
            Text(phase.text).font(.system(size: 12)).foregroundStyle(phase.color).lineLimit(2)
                .shimmer(task.status.isActive)
            if !task.changedFiles.isEmpty, task.candidateCommit != nil {
                Text("· \(task.changedFiles.count) file\(task.changedFiles.count == 1 ? "" : "s")")
                    .font(.system(size: 12)).foregroundStyle(Palette.textFaint)
            }
        }
    }

    static func phase(_ task: AgentTask, model: AppModel) -> (text: String, symbol: String, color: Color) {
        let who = task.assignee.provider.displayName
        switch task.status {
        case .queued:
            if let after = task.retryAfter, after > Date() {
                return ("Waiting for an AI to have room (back \(after.formatted(date: .omitted, time: .shortened)))", "hourglass", Palette.textMuted)
            }
            let tasks = model.ledger?.tasks(inPlan: task.planID) ?? []
            let waiting = (task.definition.dependsOn ?? []).filter { id in tasks.first { $0.definition.id == id }?.status != .merged }
            return (waiting.isEmpty ? "Up next" : "Waiting for \(waiting.joined(separator: ", "))", "clock", Palette.textMuted)
        case .running:
            if task.answering != nil { return ("\(who) is answering the review", "", Palette.accent) }
            return (task.attempt > 1 ? "\(who) is on attempt \(task.attempt)" : "\(who) is making the change", "", Palette.accent)
        case .verifying:
            let results = model.verificationProgress[task.id] ?? []
            if results.isEmpty { return ("Running the checks", "", Palette.accentBright) }
            let failed = results.filter { !$0.passed }.count
            return ("Checks: \(results.count - failed) passed" + (failed > 0 ? ", \(failed) failed" : "") + ", then a second AI reviews it",
                    "", Palette.accentBright)
        case .readyToMerge:
            let approved = task.review?.verdict == .approve
            return (approved ? "Checks passed and the review approved it. Ready to merge." : "Checks passed. Ready to merge; the review left concerns.",
                    "checkmark.seal.fill", approved ? Palette.pass : Palette.warn)
        case .merged:
            return ("Merged\(task.mergedAt.map { " at \($0.formatted(date: .omitted, time: .shortened))" } ?? "")", "checkmark.circle.fill", Palette.pass)
        case .failed:
            return ("Stopped after \(task.attempt) attempt\(task.attempt == 1 ? "" : "s")", "xmark.circle.fill", Palette.fail)
        }
    }

    private func reviewLine(_ review: TaskReview) -> some View {
        let approved = review.verdict == .approve
        return HStack(alignment: .top, spacing: 7) {
            ProviderAvatar(provider: review.reviewer.provider, size: 14)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(review.reviewer.provider.displayName) reviewed it: \(approved ? "approved" : "has concerns")")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(approved ? Palette.pass : Palette.warn)
                if !review.summary.isEmpty {
                    Text(Self.inline(review.summary)).font(.system(size: 12)).foregroundStyle(Palette.textMuted).lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(review.issues.prefix(3).enumerated()), id: \.offset) { _, issue in
                    Text("• " + issue).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((approved ? Palette.pass : Palette.warn).opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            switch task.status {
            case .readyToMerge:
                Button("Merge") { model.send(.mergeTask(taskID: task.id)) }
                    .buttonStyle(.primary)
                    .disabled(model.status.merging)
                    .help("Fast-forward it into \(model.status.currentBranch ?? "your branch"). Nothing is pushed.")
                Button("View changes") { model.openTask(task.id, tab: .diff) }.buttonStyle(.secondary)
            case .failed:
                Button("Retry") { model.send(.retryTask(taskID: task.id)) }.buttonStyle(.primary)
                Button("Open") { model.openTask(task.id, tab: .log) }.buttonStyle(.secondary)
            case .merged:
                if task.candidateCommit != nil {
                    Button("View changes") { model.openTask(task.id, tab: .diff) }.buttonStyle(.secondary)
                }
                Button("Follow up") { followUp() }.buttonStyle(.secondary)
                    .help("Say what to change next: it builds on this merged work")
            case .running, .verifying:
                Button("Watch") { model.openTask(task.id, tab: task.status == .verifying ? .verification : .log) }.buttonStyle(.secondary)
            case .queued:
                EmptyView()
            }
        }
        .controlSize(.small)
    }

    /// The next small step, built on this merged one: say what to change and the AI proposes it as the next job.
    private func followUp() {
        model.composerText = "Following up on “\(task.definition.title)”: "
        model.revealChat()
    }
}

/// The first lines of a task's diff, as an editor shows a change inline; the whole diff opens in a tab.
private struct InlineDiff: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask
    @State private var open = true
    static let lines = 36

    var body: some View {
        let diff = model.diffs[task.id]
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.12)) { open.toggle() } } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(Palette.textFaint)
                    Text("Changes").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Palette.sage)
                    if let diff {
                        let counts = Self.counts(diff.unified)
                        Text("+\(counts.added)").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.pass)
                        Text("−\(counts.removed)").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.fail)
                    }
                    Spacer()
                    if diff == nil { Spinner(size: 9) }
                }
                .padding(.horizontal, 10).frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open, let diff {
                Rectangle().fill(Palette.hairline).frame(height: 1)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.files.prefix(8)) { file in
                        Button { model.openTask(task.id, tab: .diff) } label: {
                            HStack(spacing: 7) {
                                Text(file.status.prefix(1)).font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(file.status.hasPrefix("A") ? Palette.pass : file.status.hasPrefix("D") ? Palette.fail : Palette.sky)
                                    .frame(width: 12)
                                FileIcon(path: file.path, size: 11)
                                Text(file.path).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textSoft).lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).frame(height: 21).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if diff.files.count > 8 {
                        Text("and \(diff.files.count - 8) more").font(.system(size: 11)).foregroundStyle(Palette.textFaint).padding(.horizontal, 10).padding(.bottom, 4)
                    }
                }
                .padding(.vertical, 4)
                Rectangle().fill(Palette.hairline).frame(height: 1)
                let rows = Self.preview(diff.unified)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        Text(row.text.isEmpty ? " " : row.text)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(fg(row.kind))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 0.5)
                            .background(bg(row.kind))
                    }
                }
                .padding(.vertical, 4)
                .textSelection(.enabled)
                if Self.bodyLineCount(diff.unified) > rows.count {
                    Button { model.openTask(task.id, tab: .diff) } label: {
                        Text("Show the whole diff").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Palette.accent)
                            .padding(.horizontal, 10).frame(height: 24)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(Palette.chrome, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
        .task(id: task.candidateCommit) {
            if task.candidateCommit != nil, model.diffs[task.id]?.candidateCommit != task.candidateCommit {
                model.send(.requestDiff(taskID: task.id))
            }
        }
    }

    static func counts(_ unified: String) -> (added: Int, removed: Int) {
        var added = 0, removed = 0
        for line in unified.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+"), !line.hasPrefix("+++") { added += 1 }
            if line.hasPrefix("-"), !line.hasPrefix("---") { removed += 1 }
        }
        return (added, removed)
    }

    /// The diff without its file headers, cut to the first lines.
    static func preview(_ unified: String) -> [DiffTab.Row] {
        Array(DiffTab.parse(unified).filter { $0.kind != .header }.prefix(lines))
    }

    static func bodyLineCount(_ unified: String) -> Int {
        DiffTab.parse(unified).filter { $0.kind != .header }.count
    }

    private func fg(_ k: DiffTab.Row.Kind) -> Color {
        switch k { case .add: Palette.pass; case .del: Palette.fail; case .hunk: Palette.sky.opacity(0.85); case .header: Palette.textMuted; case .context: Palette.textSoft.opacity(0.8) }
    }
    private func bg(_ k: DiffTab.Row.Kind) -> Color {
        switch k { case .add: Palette.pass.opacity(0.09); case .del: Palette.fail.opacity(0.09); case .hunk: Palette.sky.opacity(0.07); default: .clear }
    }
}

/// Screenshots the host took of the change for its review: what it looks like, right in the chat.
private struct Shots: View {
    let paths: [String]
    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(paths.prefix(6), id: \.self) { path in
                    Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: {
                        Group {
                            if let image = NSImage(contentsOfFile: path) {
                                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                            } else {
                                Image(systemName: "photo").foregroundStyle(Palette.textFaint).frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                        .frame(width: 220, height: 138)
                        .background(Palette.well)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help((path as NSString).lastPathComponent)
                }
            }
        }
        .scrollIndicators(.never)
    }
}

/// A folded line that opens to show more.
struct DisclosureLine<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @State private var open = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.12)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).rotationEffect(.degrees(open ? 90 : 0))
                    Text(title).font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(Palette.sage)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { content }
        }
    }
}

// MARK: - Artifacts in a reply

/// A page an AI made, as a card in its reply: it opens in a tab beside the chat (and opens there by itself when the
/// reply arrives), so the conversation stays in view while you look at it.
struct ArtifactCard: View {
    @Environment(AppModel.self) private var model
    let kind: Artifact.Kind
    let source: String
    @State private var hovered = false

    var body: some View {
        let artifact = model.artifacts.first { $0.source == source.trimmingCharacters(in: .whitespacesAndNewlines) }
        let showing = artifact.map { model.activeTab == .artifact($0.id) } ?? false
        Button { model.openArtifact(source: source) } label: {
            HStack(spacing: 12) {
                Image(systemName: kind.icon).font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.warn)
                    .frame(width: 38, height: 38)
                    .background(Palette.warn.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(artifact?.title ?? Self.title(source) ?? kind.label).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.text).lineLimit(1)
                    Text(showing ? "\(kind.label) · open beside the chat" : "\(kind.label) · click to open beside the chat")
                        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                }
                Spacer(minLength: 8)
                Image(systemName: showing ? "eye" : "arrow.up.right.square").font(.system(size: 12))
                    .foregroundStyle(showing ? Palette.accent : Palette.sage)
            }
            .padding(10)
            .background(hovered ? Palette.cardHover : Palette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(showing ? Palette.accent.opacity(0.55) : Palette.edge, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .frame(maxWidth: 460, alignment: .leading)
    }

    /// A page's <title>, when it has one.
    static func title(_ html: String) -> String? {
        guard let open = html.range(of: "<title>", options: .caseInsensitive),
              let close = html.range(of: "</title>", options: .caseInsensitive, range: open.upperBound..<html.endIndex) else { return nil }
        let title = html[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }
}

// MARK: - Environment

private struct InChatPanelKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// The chat is in its panel beside the tabs (narrower), not filling the window.
    var inChatPanel: Bool {
        get { self[InChatPanelKey.self] }
        set { self[InChatPanelKey.self] = newValue }
    }
}

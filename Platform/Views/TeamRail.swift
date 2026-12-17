import AppKit
import SwiftUI
import PlatformKit

// MARK: - Team rail

/// The narrow column on the window's edge: where to go (Home and the side bar's views) above, and the team below,
/// each AI as a badge that breathes while it works. Click one for what it's doing and how much room it has left.
struct TeamRail: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(spacing: 4) {
            if model.hasRepository {
                RailButton(icon: "house", title: "Home", selected: model.activeTab == .home) {
                    model.open(.home, pinned: true)
                }
            }
            ForEach(SideActivity.allCases, id: \.self) { a in
                item(a)
            }
            if !team.isEmpty {
                Capsule().fill(Palette.hairline).frame(width: 18, height: 1).padding(.vertical, 7)
                ForEach(team) { agent in
                    TeamBadge(agent: agent)
                }
                Button {
                    model.requestedSettingsTab = SettingsTab.agents.rawValue
                    openSettings()
                } label: {
                    Image(systemName: "plus").font(.system(size: 12, weight: .medium))
                        .frame(width: 34, height: 34)
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Palette.sage.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                }
                .buttonStyle(RailButtonStyle(selected: false))
                .help("Add an agent")
            }
            Spacer(minLength: 8)
            SettingsLink {
                Image(systemName: "gearshape").font(.system(size: 15, weight: .regular))
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(RailButtonStyle(selected: false))
            .help("Settings (⌘,)")
        }
        .padding(.top, 2)
        .padding(.bottom, 8)
        .frame(width: 56)
    }

    /// Every AI that can take part, at most six.
    private var team: [AgentHealth] {
        Array(model.status.agents.filter { $0.canChat && ($0.available || $0.executablePath != nil) }.prefix(6))
    }

    private func item(_ a: SideActivity) -> some View {
        // Without a repository the side bar shows chats for every view that needs one.
        let shown: SideActivity = !model.hasRepository && model.activity.needsRepository ? .chats : model.activity
        let selected = model.sidebarVisible && shown == a
        let unavailable = a.needsRepository && !model.hasRepository
        return RailButton(icon: a.icon, title: unavailable ? "\(a.title) needs a repository" : a.title, selected: selected,
                          badge: badge(a)) {
            withAnimation(.easeOut(duration: 0.16)) { model.show(a) }
        }
        .disabled(unavailable)
        .opacity(unavailable ? 0.35 : 1)
    }

    private func badge(_ a: SideActivity) -> Int? {
        switch a {
        case .explorer, .search, .artifacts: nil
        case .chats: model.proposedPlan == nil ? nil : 1
        case .tasks: model.readyToMergeCount + model.failedCount
        case .git: model.gitOverview.map { $0.changes.count }
        case .terminal: model.runningTerminalCount + (model.status.commandRequests?.count ?? 0)
        }
    }
}

private struct RailButton: View {
    let icon: String
    let title: String
    let selected: Bool
    var badge: Int? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .regular))
                .frame(width: 38, height: 38)
                .overlay(alignment: .topTrailing) {
                    if let badge, badge > 0 {
                        Text("\(badge)").font(.system(size: 9, weight: .bold)).monospacedDigit().foregroundStyle(Palette.onAccent)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(Palette.accent, in: Capsule())
                            .background(Capsule().fill(Palette.chrome).padding(-2))
                            .offset(x: 3, y: -2)
                            .transition(.tickIn)
                    }
                }
        }
        .buttonStyle(RailButtonStyle(selected: selected))
        .help(title)
        .accessibilityLabel(title)
    }
}

struct RailButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, selected: selected) }

    private struct Styled: View {
        let configuration: Configuration
        let selected: Bool
        @State private var hovered = false
        var body: some View {
            configuration.label
                .foregroundStyle(selected ? Palette.accentBright : (hovered ? Palette.text : Palette.sage.opacity(0.8)))
                .background(selected ? Palette.selection : (hovered ? Palette.card.opacity(0.7) : .clear),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .scaleEffect(configuration.isPressed ? 0.94 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.12), value: hovered)
                .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
        }
    }
}

// MARK: - An AI on the team

/// What an AI is up to right now, for its badge and its card.
struct AgentActivity {
    enum State { case working, limited, problem, idle, missing }
    let state: State
    /// "Writing T3 · Settings screen", "Replying in the chat", "Ready".
    let line: String
    let task: AgentTask?

    @MainActor init(_ agent: AgentHealth, model: AppModel) {
        let quota = model.status.quotas?.first { $0.provider == agent.provider }
        let working = model.activePlanTasks.first { task in
            (task.status == .running || task.status == .verifying) && task.assignee.provider == agent.provider
        }
        let replying = model.isBusy && model.status.replyingProvider == agent.provider
        if !agent.available {
            state = agent.executablePath == nil ? .missing : .problem
            line = agent.problem ?? (agent.executablePath == nil ? "Not on this Mac" : "Needs attention")
            task = nil
        } else if let working {
            state = .working
            line = "\(working.status == .verifying ? "Checking" : "Writing") \(working.definition.id) · \(working.definition.title)"
            task = working
        } else if replying {
            state = .working
            line = model.status.plannerRunning ? "Planning" : "Replying in the chat"
            task = nil
        } else if let quota, quota.isLimited() {
            state = .limited
            line = quota.limitedUntil.map { "At its usage limit until \(Format.clock($0))" } ?? "At its usage limit"
            task = nil
        } else {
            state = .idle
            line = "Ready"
            task = nil
        }
    }

    @MainActor var dot: Color? {
        switch state {
        case .working: Palette.accent
        case .limited, .problem: Palette.warn
        case .missing: Palette.textFaint
        case .idle: nil
        }
    }
}

private struct TeamBadge: View {
    @Environment(AppModel.self) private var model
    let agent: AgentHealth
    @State private var showing = false

    var body: some View {
        let activity = AgentActivity(agent, model: model)
        Button { showing.toggle() } label: {
            ProviderAvatar(provider: agent.provider, size: 30)
                .breathing(activity.state == .working, depth: 0.05)
                .overlay(alignment: .bottomTrailing) {
                    if let dot = activity.dot {
                        Circle().fill(dot).frame(width: 8, height: 8)
                            .background(Circle().fill(Palette.chrome).padding(-2.5))
                            .offset(x: 2, y: 2)
                            .transition(.tickIn)
                    }
                }
                .opacity(activity.state == .missing ? 0.45 : 1)
                .frame(width: 38, height: 38)
        }
        .buttonStyle(RailButtonStyle(selected: showing))
        .help("\(agent.displayName) · \(activity.line)")
        .accessibilityLabel("\(agent.displayName), \(activity.line)")
        .popover(isPresented: $showing, arrowEdge: .trailing) {
            AgentCard(agent: agent, activity: activity) { showing = false }
                .environment(model)
        }
        .animation(.easeOut(duration: 0.2), value: activity.state)
    }
}

/// The card an AI's badge opens: what it's doing, how much room it has left this week, and its settings.
private struct AgentCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let agent: AgentHealth
    let activity: AgentActivity
    let close: () -> Void

    var body: some View {
        let quota = model.status.quotas?.first { $0.provider == agent.provider }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ProviderAvatar(provider: agent.provider, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.displayName).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.text)
                    Text(agent.version.map { "Version \($0)" } ?? (agent.executablePath ?? "Not found"))
                        .font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1)
                }
            }
            HStack(spacing: 7) {
                Circle().fill(activity.dot ?? Palette.pass).frame(width: 7, height: 7)
                    .breathing(activity.state == .working)
                Text(activity.line).font(.system(size: 12)).foregroundStyle(Palette.textSoft).lineLimit(2)
            }
            if let task = activity.task {
                Button {
                    model.openTask(task.id)
                    close()
                } label: { Label("Open \(task.definition.id)", systemImage: "arrow.up.right").font(.system(size: 11.5, weight: .medium)) }
                    .buttonStyle(HeaderChipStyle())
            }
            if let quota, !quota.windows.isEmpty || quota.isLimited() {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Room left").sectionLabel()
                    ForEach(quota.windows, id: \.name) { window in
                        RoomBar(label: window.label.capitalized, used: window.utilization, resetsAt: window.resetsAt)
                    }
                    Text("From \(quota.source)").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                }
            }
            HStack {
                Spacer()
                Button("Agent settings…") {
                    model.requestedSettingsTab = SettingsTab.agents.rawValue
                    openSettings()
                    close()
                }
                .buttonStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 280)
        .background(Palette.card)
    }
}

/// One usage window as a bar of the room it has left: calm while there's plenty, apricot as it runs low.
struct RoomBar: View {
    let label: String
    /// 0…1 used.
    let used: Double
    var resetsAt: Date? = nil

    var body: some View {
        let left = max(0, min(1, 1 - used))
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).font(.system(size: 11.5)).foregroundStyle(Palette.textSoft)
                Spacer()
                Text("\(Int((left * 100).rounded()))% left").font(.system(size: 11)).monospacedDigit().foregroundStyle(Palette.textMuted)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.well)
                    Capsule().fill(tint(left)).frame(width: max(4, geo.size.width * left))
                }
            }
            .frame(height: 5)
            if let resetsAt {
                Text("Resets \(Format.relative(resetsAt))").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            }
        }
    }

    private func tint(_ left: Double) -> Color {
        let usedShare = 1 - left
        if usedShare >= QuotaPolicy.divertAt { return Palette.fail }
        if usedShare >= QuotaPolicy.spareAt { return Palette.warn }
        return Palette.accent.opacity(0.85)
    }
}

// MARK: - Title bar status

/// The quiet line on the right of the title bar that replaced the status bar: what's running, the plan, the branch,
/// what's waiting for you. Each part opens where it's about.
struct TitleStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(full: true)
            line(full: false)
            Color.clear.frame(width: 0)
        }
    }

    private func line(full: Bool) -> some View {
        HStack(spacing: 2) {
            if let action = model.status.gitAction {
                HStack(spacing: 5) { Spinner(size: 9); Text(action.progressLabel) }.padding(.horizontal, 7)
            } else if let activity = model.status.activity, full {
                HStack(spacing: 5) { Spinner(size: 9); Text(activity).lineLimit(1) }.padding(.horizontal, 7)
            }
            if model.hasRepository {
                let tasks = model.activePlanTasks
                let working = tasks.filter { $0.status == .running || $0.status == .verifying }
                if !working.isEmpty {
                    item { if let first = working.first { model.openTask(first.id) } } label: {
                        Circle().fill(Palette.accent).frame(width: 6, height: 6).breathing(depth: 0.25)
                        Text("\(working.count) running").monospacedDigit()
                    }
                    .help(working.map { "\($0.definition.id) \($0.definition.title)" }.joined(separator: "\n"))
                }
                if let plan = model.ledger?.activePlan {
                    let merged = tasks.filter { $0.status == .merged }.count
                    item { model.selection = .timeline } label: {
                        Text(full ? "plan \(merged) of \(tasks.count) merged" : "\(merged)/\(tasks.count)").monospacedDigit()
                    }
                    .help("Plan: \(plan.plan.goal)")
                }
                // The branch is in the pill in the middle; here only how far it is from its upstream.
                if let o = model.gitOverview, o.upstream != nil, o.ahead + o.behind > 0 {
                    item { model.show(.git, toggle: false) } label: {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
                        Text("↓\(o.behind) ↑\(o.ahead)").monospacedDigit()
                    }
                    .help("Behind and ahead of \(o.upstream ?? "upstream")")
                }
                if let changes = model.gitOverview?.changes.count, changes > 0 {
                    item { model.show(.git, toggle: false) } label: {
                        Circle().fill(Palette.sky).frame(width: 5, height: 5)
                        Text(full ? "\(changes) changed" : "\(changes)").monospacedDigit()
                    }
                    .help("\(changes) uncommitted change\(changes == 1 ? "" : "s") in your working tree")
                }
                let problems = model.status.repositoryProblems
                if !problems.isEmpty {
                    item { model.show(.git, toggle: false) } label: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.warn)
                        Text("\(problems.count)")
                    }
                    .help(problems.joined(separator: "\n"))
                }
            }
            if model.attentionCount > 0 {
                item { model.hasRepository ? model.open(.home, pinned: true) : model.show(.tasks, toggle: false) } label: {
                    Circle().fill(Palette.warn).frame(width: 6, height: 6)
                    Text(full ? "\(model.attentionCount) need\(model.attentionCount == 1 ? "s" : "") you" : "\(model.attentionCount)")
                        .monospacedDigit()
                }
                .help("\(model.attentionCount) waiting for you")
            }
        }
        .font(.system(size: 11.5))
        .fixedSize()
    }

    private func item<L: View>(_ action: @escaping () -> Void, @ViewBuilder label: () -> L) -> some View {
        Button(action: action) {
            HStack(spacing: 5) { label() }.padding(.horizontal, 7).frame(height: 22)
        }
        .buttonStyle(StatusItemStyle())
    }
}

struct StatusItemStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }
    private struct Styled: View {
        let configuration: Configuration
        @State private var hovered = false
        var body: some View {
            configuration.label
                .foregroundStyle(hovered ? Palette.text : Palette.sage)
                .background(hovered ? Palette.card : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

import SwiftUI
import PlatformKit

// MARK: - Shared chip

/// The pill used along the bottom of the composer.
struct ChipLabel: View {
    var symbol: String?
    let text: String
    var detail: String?
    var tint: Color = Palette.textSoft
    var showsChevron = true
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.lavenderGray) }
            if !text.isEmpty {
                Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(hovered ? Palette.text : tint).lineLimit(1)
            }
            if let detail { Text(detail).font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).lineLimit(1) }
            if showsChevron { Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).foregroundStyle(Palette.textFaint) }
        }
        .padding(.horizontal, 9).frame(height: 28)
        .background(hovered ? Palette.accent.opacity(0.09) : Palette.accent.opacity(0.035), in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.edge, lineWidth: 1))
        .contentShape(Capsule())
        .onHover { hovered = $0 }
    }
}

// MARK: - Picking an AI, model and effort

/// Menu items: AI ▸ model ▸ effort. Used for routes, fallbacks and the orchestrator.
struct SelectionMenuItems: View {
    @Environment(AppModel.self) private var model
    let current: ModelSelection?
    var providers: [AgentProvider]? = nil
    /// A menu for who does a task (a route, a task on a plan card): every AI that takes tasks, not only the ones that plan.
    var tasks = false
    let pick: (ModelSelection) -> Void

    var body: some View {
        ForEach(agents) { agent in
            Menu(agent.displayName + (agent.available ? "" : " — not ready")) {
                ForEach(modelChoices(agent), id: \.self) { id in
                    let levels = agent.efforts(for: id)
                    if levels.isEmpty {
                        Button { pick(ModelSelection(provider: agent.provider, model: id)) } label: { check(modelTitle(agent, id), on: isCurrent(agent.provider, id)) }
                    } else {
                        Menu {
                            ForEach(levels, id: \.self) { level in
                                Button { pick(ModelSelection(provider: agent.provider, model: id, effort: level)) } label: {
                                    check(Effort.label(level), on: isCurrent(agent.provider, id) && current?.effort == level)
                                }
                            }
                            Divider()
                            Button { pick(ModelSelection(provider: agent.provider, model: id)) } label: {
                                check("CLI default effort" + (agent.defaultEffort.map { " (\(Effort.label($0).lowercased()))" } ?? ""),
                                      on: isCurrent(agent.provider, id) && current?.effort == nil)
                            }
                        } label: {
                            check(modelTitle(agent, id), on: isCurrent(agent.provider, id))
                        }
                    }
                }
            }
            .disabled(!agent.available)
        }
    }

    /// A chat participant's own menu (`providers` given) may be a chat-only AI; routes and workers any AI that takes
    /// tasks; the orchestrator only AIs that plan.
    private var agents: [AgentHealth] {
        guard let providers else { return tasks ? model.taskAgents : model.workAgents }
        return model.chatAgents.filter { providers.contains($0.provider) }
    }

    /// nil = the CLI's default model.
    private func modelChoices(_ agent: AgentHealth) -> [String?] {
        var ids: [String?] = [nil] + agent.models.map(\.id)
        if let custom = current?.model, current?.provider == agent.provider, !ids.contains(custom) { ids.append(custom) }
        return ids
    }

    private func modelTitle(_ agent: AgentHealth, _ id: String?) -> String {
        guard let id else { return "CLI default" + (agent.defaultModel.map { " (\($0))" } ?? "") }
        guard let option = agent.models.first(where: { $0.id == id }) else { return id }
        return option.detail.map { "\(option.name) — \($0)" } ?? option.name
    }

    private func isCurrent(_ provider: AgentProvider, _ id: String?) -> Bool {
        current?.provider == provider && current?.model == id
    }

    @ViewBuilder private func check(_ title: String, on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }
}

/// The orchestrator's thinking effort, one click away.
struct EffortMenu: View {
    @Environment(AppModel.self) private var model
    let selection: ModelSelection
    /// In the chat panel: the level alone.
    var compact = false
    let onChange: (String?) -> Void

    var body: some View {
        let health = model.agent(selection.provider)
        let levels = health?.efforts(for: selection.model) ?? []
        if !levels.isEmpty {
            Menu {
                Section("Thinking effort · \(selection.provider.displayName)") {
                    ForEach(levels, id: \.self) { level in
                        Button { onChange(level) } label: {
                            if selection.effort == level { Label(Effort.label(level), systemImage: "checkmark") } else { Text(Effort.label(level)) }
                        }
                    }
                    Divider()
                    Button { onChange(nil) } label: {
                        let title = "CLI default" + (health?.defaultEffort.map { " (\(Effort.label($0).lowercased()))" } ?? "")
                        if selection.effort == nil { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            } label: {
                ChipLabel(symbol: compact ? nil : "gauge.with.dots.needle.50percent",
                          text: Effort.short(selection.effort ?? health?.defaultEffort ?? "default"))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("How hard the orchestrator thinks before it answers")
        }
    }
}

// MARK: - Delegation

/// Opens the delegation panel: which AI does which kind of work, and what the engine does on its own.
struct DelegationButton: View {
    @Environment(AppModel.self) private var model
    /// In the chat panel beside the tabs: just the icon and the count.
    var compact = false

    var body: some View {
        @Bindable var model = model
        let routing = model.config?.routing
        Button { model.showDelegation.toggle() } label: {
            ChipLabel(symbol: "arrow.triangle.branch", text: compact ? "" : "Delegation",
                      detail: routing?.enabled == true ? "\(aisInUse(routing)) AIs" : "off")
        }
        .buttonStyle(.plain)
        .help("Choose which AI and model does each kind of work in a plan, and which read along")
        .popover(isPresented: $model.showDelegation, arrowEdge: .top) {
            ScrollView { DelegationPanel().padding(16) }
                .frame(width: 640, height: 580)
                .background(Palette.raised)
        }
    }
}

extension DelegationButton {
    /// The AIs a plan uses: every route's AI and second AI, every other AI that takes tasks (shared work), and Kimi Code
    /// reading each change.
    private func aisInUse(_ routing: WorkRouting?) -> Int {
        var providers = Set(routing?.routes.flatMap { [$0.worker.provider] + [$0.fallback?.provider].compactMap { $0 } } ?? [])
        let sharing = model.config?.effectiveAutopilot.sharesWork == true
        let reading = model.config?.effectiveAutopilot.secondReads == true
        for agent in model.status.agents where agent.available && ((sharing && agent.canWrite) || (reading && agent.provider == .kimi)) {
            providers.insert(agent.provider)
        }
        return providers.count
    }
}

/// The routing table and autopilot switches. In the composer's popover and in Settings.
struct DelegationPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let config = model.config {
            let routing = config.routing ?? WorkRouting.recommended(agents: model.status.agents)
            let autopilot = config.effectiveAutopilot
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Delegation").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.text)
                        Text("The planner labels every task with a kind of work; each kind goes to the AI that is best at it. Its second AI takes tasks when the first is busy or far ahead, and takes over when it fails.")
                            .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("Route by kind", isOn: Binding(get: { routing.enabled }, set: { on in
                        var r = routing; r.enabled = on; model.saveRouting(r)
                    }))
                    .toggleStyle(.lavender).fixedSize()
                }
                VStack(spacing: 0) {
                    HStack {
                        Text("WORK").frame(maxWidth: .infinity, alignment: .leading)
                        Text("DOES IT").frame(width: 184, alignment: .leading)
                        Text("SECOND AI").frame(width: 168, alignment: .leading)
                    }
                    .font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(Palette.textFaint)
                    .padding(.horizontal, 12).frame(height: 28)
                    Rectangle().fill(Palette.hairline).frame(height: 1)
                    ForEach(WorkKind.allCases) { kind in
                        routeRow(kind, routing: routing)
                        if kind != WorkKind.allCases.last { Rectangle().fill(Palette.hairline).frame(height: 1).padding(.horizontal, 12) }
                    }
                }
                .background(Palette.base, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                .opacity(routing.enabled ? 1 : 0.45)
                .disabled(!routing.enabled)

                readers(autopilot)

                scoreboard

                HStack {
                    Button("Use recommended") { model.saveRouting(WorkRouting.recommended(agents: model.status.agents)) }
                        .buttonStyle(.secondary)
                    Spacer()
                    if model.ledger.map({ !($0.lessons ?? []).isEmpty }) == true {
                        Text("\(model.ledger?.lessons?.count ?? 0) lessons learned").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                        Button("Forget") { model.send(.clearLessons) }.buttonStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Autopilot").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                    HStack(spacing: 10) {
                        Text("Automatic retries").font(.system(size: 12.5)).foregroundStyle(Palette.text)
                        Spacer()
                        MenuPicker(selection: Binding(get: { autopilot.retries }, set: { v in
                            var a = autopilot; a.retries = v; model.saveAutopilot(a)
                        }), options: [0, 1, 2, 3]) { $0 == 0 ? "Off" : "\($0)" }
                        .frame(width: 90)
                    }
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tasks at once").font(.system(size: 12.5)).foregroundStyle(Palette.text)
                            Text("Tasks that don't depend on each other run side by side, each by its own AI in its own worktree. Merges stay one at a time, each verified and reviewed again on the latest commit; a clash goes back to its AI to resolve. Choose One if your checks can't run twice at once (fixed ports, a shared database).")
                                .font(.system(size: 11)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        MenuPicker(selection: Binding(get: { autopilot.lanes }, set: { v in
                            var a = autopilot; a.lanes = v; model.saveAutopilot(a)
                        }), options: Array(1...PlanLanes.maximum)) { $0 == 1 ? "One" : "\($0)" }
                        .frame(width: 90)
                    }
                    autopilotToggle("Escalate: think harder, then hand the task to its second AI", \.escalate, autopilot)
                    autopilotToggle("Share the work: a task you didn't assign goes to its second AI when its own is busy and the second is free, or has started two more of the plan's tasks; when both are busy, to Kimi Code or an agent you added if one is free. Another AI reviews it. Only to an AI with room, never at a lower effort.", \.sharesWork, autopilot)
                    autopilotToggle("Cross-review: a second AI reviews every change that passes verification; when it asks for changes, the AI that wrote the change fixes them test first and it checks those fixes again (up to two rounds)", \.crossReview, autopilot)
                    autopilotToggle("Pair up: before a task starts, the AI that will review it reads the code and briefs the one doing it (approach, risks, tests), so they work to the same plan", \.pairs, autopilot)
                    autopilotToggle("Second read: Kimi Code, which can only chat, reads each change while its checks run (read-only) and the reviewer checks what it found against the code; its notes never decide a review", \.secondReads, autopilot)
                    autopilotToggle("Merge when checks pass: in a plan that merges as it goes, a change that passes every check merges once its review rounds are used up, with the reviewer's last concerns posted for later, instead of waiting for you", \.mergesOnPass, autopilot)
                    autopilotToggle("Start on passed work: when the one task a task needs has passed every check, the next one starts on top of it while it is reviewed, and merges right after it (replayed and checked again if it changed)", \.stacks, autopilot)
                    autopilotToggle("Unblock waiting work: when a lane would sit idle because every queued task waits on unfinished work, the lead and a second AI each read the code; a task starts sooner only when both agree it doesn't need what it was waiting for", \.unblocks, autopilot)
                    autopilotToggle("Learn: remember what failed and what fixed it, and tell later agents", \.learn, autopilot)
                    autopilotToggle("Check plans: a second AI reads each plan before you do, and the planner fixes what it finds", \.plansChecked, autopilot)
                    autopilotToggle("Check results: when a plan finishes, compare the merged work with your request and draft a plan for anything missing", \.resultsChecked, autopilot)
                    autopilotToggle("Learn routing: give each kind of work to the AI and effort that has been passing it here", \.routingLearns, autopilot)
                    autopilotToggle("Repair in place: a retry keeps the failed attempt's work and fixes what broke", \.repairs, autopilot)
                    autopilotToggle("Diagnose before retrying: when an attempt fails, another AI reads the failure first (read-only) and the retry starts from its diagnosis", \.diagnosesRetries, autopilot)
                    autopilotToggle("Recover stuck plans: when a task fails for good and needs a different approach, the lead drafts a recovery plan for you to approve", \.fixesFailures, autopilot)
                    autopilotToggle("Balance quota: as each task starts, it goes to an AI with room when its own would likely run out before the task is done, and a limit hit is retried there without using up a retry. Models and efforts are never lowered.", \.balancesQuota, autopilot)
                    Text("Nothing runs or merges without your approval of its plan, and nothing is pushed.")
                        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Delegation").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.text)
                Text("Open a repository to route plan work to different AIs. General chats only talk.")
                    .font(.system(size: 12)).foregroundStyle(Palette.textMuted)
            }
        }
    }

    private func routeRow(_ kind: WorkKind, routing: WorkRouting) -> some View {
        let route = routing.route(for: kind) ?? routing.routes.first { $0.kind == kind }
        return HStack(spacing: 10) {
            Image(systemName: kind.symbol).font(.system(size: 12)).foregroundStyle(Palette.accent).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(kind.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text)
                Text(kind.detail).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true).help(kind.detail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            selectionMenu(route?.worker, width: 184) { new in
                model.saveRouting(routing.updating(kind) { $0.worker = new })
            }
            selectionMenu(route?.fallback, width: 168, faint: true) { new in
                model.saveRouting(routing.updating(kind) { $0.fallback = new })
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 44)
    }

    private func selectionMenu(_ selection: ModelSelection?, width: CGFloat, faint: Bool = false,
                               pick: @escaping (ModelSelection) -> Void) -> some View {
        Menu {
            SelectionMenuItems(current: selection, tasks: true, pick: pick)
        } label: {
            HStack(spacing: 6) {
                if let selection { ProviderAvatar(provider: selection.provider, size: 15) }
                Text(selection.map { model.shortLabel($0) } ?? "None")
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(faint ? Palette.textMuted : Palette.text).lineLimit(1)
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 7).frame(width: width, height: 26)
            .background(Palette.accent.opacity(0.035), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .help(selection.map { model.longLabel($0) } ?? "")
    }

    /// AIs that run inside Platform's sandbox (Kimi Code, agents you add): what they do in a plan.
    @ViewBuilder private func readers(_ autopilot: Autopilot) -> some View {
        let readers = model.status.agents.filter { $0.canChat && !$0.hasAdapter }
        if !readers.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Kimi Code and agents you add").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                ForEach(readers) { agent in
                    HStack(alignment: .top, spacing: 10) {
                        ProviderAvatar(provider: agent.provider, size: 15)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.displayName).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text)
                            Text(readerDetail(agent, autopilot)).font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if agent.provider == .kimi {
                            Toggle("Second read", isOn: Binding(get: { autopilot.secondReads }, set: { v in
                                var a = autopilot; a.secondReads = v; model.saveAutopilot(a)
                            }))
                            .toggleStyle(.lavender).fixedSize()
                        }
                    }
                }
            }
        }
    }

    private func readerDetail(_ agent: AgentHealth, _ autopilot: Autopilot) -> String {
        guard agent.available else { return "Not available: \(agent.problem ?? "not found on this Mac")." }
        let tasks = agent.canWrite
            ? "Takes the tasks you route or pick for it, and one shared with it when both AIs of a route are busy, and can plan "
                + "and review. It runs in a sandbox that edits only a task's worktree (nothing at all when it plans or reviews), "
                + "runs no commands and reads none of your keys or logins; Platform runs the checks and another AI reviews "
                + "the change when there is one."
            : "Answers in chats, read-only."
        guard agent.provider == .kimi else { return tasks }
        return tasks + (autopilot.secondReads
            ? " It also reads every change while its checks run and gives the reviewer leads to check against the code."
            : " Second read is off.")
    }

    /// How each AI has done on each kind of work in this repository: what learned routing goes by.
    @ViewBuilder private var scoreboard: some View {
        let kinds = TrackRecords.byKind(model.ledger?.tasks ?? [])
        if !kinds.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Record in this repository").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                ForEach(kinds) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(row.kind.title).font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                            .frame(width: 96, alignment: .leading)
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(row.entries) { entry in
                                HStack(spacing: 4) {
                                    ProviderAvatar(provider: entry.selection.provider, size: 12)
                                    Text(model.shortLabel(entry.selection)).font(.system(size: 11.5)).foregroundStyle(Palette.text)
                                    Text("\(entry.record.passed)/\(entry.record.attempts) passed · \(entry.record.firstTry) first try")
                                        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                }
                            }
                        }
                    }
                }
                Text("Passed attempts out of all attempts on that kind of work here. Learned routing moves work when a route keeps failing first time.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func autopilotToggle(_ title: String, _ key: WritableKeyPath<Autopilot, Bool>, _ autopilot: Autopilot) -> some View {
        Toggle(title, isOn: Binding(get: { autopilot[keyPath: key] }, set: { v in
            var a = autopilot; a[keyPath: key] = v; model.saveAutopilot(a)
        }))
        .toggleStyle(.lavender)
    }
}

extension WorkRouting {
    /// A copy with one kind's route changed (added when missing).
    func updating(_ kind: WorkKind, _ change: (inout WorkRoute) -> Void) -> WorkRouting {
        var copy = self
        if let i = copy.routes.firstIndex(where: { $0.kind == kind }) {
            change(&copy.routes[i])
        } else if let first = copy.routes.first {
            var route = WorkRoute(kind: kind, worker: first.worker)
            change(&route)
            copy.routes.append(route)
        }
        return copy
    }
}

// MARK: - Slash commands

struct SlashCommand: Identifiable {
    let name: String
    let argument: String
    let detail: String
    var id: String { name }

    static let all: [SlashCommand] = [
        SlashCommand(name: "plan", argument: "<request>", detail: "Ask the orchestrator for a task plan"),
        SlashCommand(name: "model", argument: "<name>", detail: "Switch the orchestrator's model (opus, sonnet, astra…)"),
        SlashCommand(name: "effort", argument: "<level>", detail: "Set thinking effort: low, medium, high, xhigh, max"),
        SlashCommand(name: "delegate", argument: "", detail: "Choose which AI does each kind of work"),
        SlashCommand(name: "new", argument: "", detail: "Start a new chat"),
        SlashCommand(name: "clear", argument: "", detail: "Clear this chat's messages"),
        SlashCommand(name: "general", argument: "", detail: "Leave the repository for a general chat"),
    ]

    static func matching(_ text: String) -> [SlashCommand] {
        guard text.hasPrefix("/"), !text.contains(where: \.isWhitespace) else { return [] }
        let prefix = text.dropFirst().lowercased()
        return all.filter { $0.name.hasPrefix(prefix) }
    }
}

struct SlashSuggestions: View {
    let commands: [SlashCommand]
    let choose: (SlashCommand) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(commands) { command in
                Button { choose(command) } label: {
                    HStack(spacing: 8) {
                        Text("/" + command.name).font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.accent)
                        if !command.argument.isEmpty {
                            Text(command.argument).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.textFaint)
                        }
                        Spacer()
                        Text(command.detail).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    }
                    .padding(.horizontal, 10).frame(height: 28)
                }
                .buttonStyle(SideRowStyle(selected: command.id == commands.first?.id))
            }
        }
        .padding(4)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
    }
}

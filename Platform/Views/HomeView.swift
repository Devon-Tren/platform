import SwiftUI
import PlatformKit

/// The repository at a glance, the way an assistant would brief you: what needs you, what the team is doing right now,
/// and what finished while you were away. Beside it, when there's room: the plan and how much each AI has left.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    /// When Home was last looked at in this repository, read as it opens so "while you were away" holds still.
    @State private var lastSeen: Date?
    @State private var appeared = false

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                let wide = geo.size.width > 860
                HStack(alignment: .top, spacing: 28) {
                    VStack(alignment: .leading, spacing: 26) {
                        greeting
                        if !needsYou.isEmpty || model.proposedPlan != nil {
                            section("Needs you") {
                                if let proposed = model.proposedPlan { ProposedPlanCard(proposed: proposed) }
                                ForEach(needsYou) { task in NeedsYouCard(task: task) }
                            }
                        }
                        if !running.isEmpty {
                            section("Running") {
                                VStack(spacing: 0) {
                                    ForEach(Array(running.enumerated()), id: \.element.id) { index, task in
                                        if index > 0 { Rectangle().fill(Palette.hairline).frame(height: 1) }
                                        RunningRow(task: task)
                                    }
                                }
                                .homeCard(padding: 0)
                            }
                        }
                        if !finished.tasks.isEmpty {
                            section(finished.title) {
                                VStack(spacing: 0) {
                                    ForEach(Array(finished.tasks.enumerated()), id: \.element.id) { index, task in
                                        if index > 0 { Rectangle().fill(Palette.hairline).frame(height: 1) }
                                        FinishedRow(task: task)
                                    }
                                }
                                .homeCard(padding: 0)
                            }
                        }
                        if needsYou.isEmpty, running.isEmpty, finished.tasks.isEmpty, model.proposedPlan == nil {
                            quiet
                        }
                        if !wide { side }
                    }
                    .frame(maxWidth: 640, alignment: .leading)
                    if wide {
                        side.frame(width: 280)
                    }
                }
                .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 40)
                .frame(maxWidth: .infinity)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 6)
            }
            .scrollIndicators(.automatic)
        }
        .background(Palette.base)
        .onAppear {
            lastSeen = UserDefaults.standard.object(forKey: seenKey) as? Date
            withAnimation(.easeOut(duration: 0.35)) { appeared = true }
        }
        .onDisappear { UserDefaults.standard.set(Date(), forKey: seenKey) }
    }

    private var seenKey: String { "homeSeen:" + (model.status.repositoryPath ?? "") }

    // MARK: What it shows

    private var allTasks: [AgentTask] { model.ledger?.tasks ?? [] }

    private var needsYou: [AgentTask] {
        model.activePlanTasks.filter { $0.status == .failed || $0.status == .readyToMerge }
    }

    private var running: [AgentTask] {
        model.activePlanTasks.filter { $0.status == .running || $0.status == .verifying }
            .sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
    }

    /// Merged since you last looked, else the latest few.
    private var finished: (title: String, tasks: [AgentTask]) {
        let merged = allTasks.filter { $0.status == .merged }.sorted { ($0.mergedAt ?? .distantPast) > ($1.mergedAt ?? .distantPast) }
        if let lastSeen {
            let since = merged.filter { ($0.mergedAt ?? .distantPast) > lastSeen }
            if !since.isEmpty { return ("Finished while you were away", Array(since.prefix(8))) }
        }
        return ("Recently merged", Array(merged.prefix(4)))
    }

    // MARK: Pieces

    private var greeting: some View {
        let hour = Calendar.current.component(.hour, from: Date())
        let hello = hour < 5 ? "Working late" : hour < 12 ? "Good morning" : hour < 17 ? "Good afternoon" : "Good evening"
        let mergedToday = allTasks.filter { $0.status == .merged && $0.mergedAt.map(Calendar.current.isDateInToday) == true }.count
        return VStack(alignment: .leading, spacing: 12) {
            Text(hello).font(.system(size: 26, weight: .semibold)).foregroundStyle(Palette.text)
            HStack(spacing: 8) {
                if let name = model.repositoryName {
                    Chip(text: name, icon: "folder", tint: Palette.sage)
                }
                if mergedToday > 0 { Chip(text: "\(mergedToday) merged today", icon: "checkmark", tint: Palette.pass) }
                let waiting = needsYou.count + (model.proposedPlan == nil ? 0 : 1)
                if waiting > 0 { Chip(text: "\(waiting) need\(waiting == 1 ? "s" : "") you", dot: Palette.warn) }
                if !running.isEmpty { Chip(text: "\(running.count) running", dot: Palette.accent, breathing: true) }
            }
        }
    }

    private var quiet: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("All quiet.").font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.textSoft)
            Text("Ask for something in the chat and the team plans it, you approve, and they get to work.")
                .font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
            Button("Ask the team") { model.revealChat() }.buttonStyle(.primary).padding(.top, 6)
        }
        .homeCard()
    }

    @ViewBuilder private var side: some View {
        VStack(alignment: .leading, spacing: 26) {
            if let plan = model.timelinePlan {
                section("Plan") { PlanSummary(plan: plan) }
            }
            let quotas = (model.status.quotas ?? []).filter { q in model.status.agents.contains { $0.provider == q.provider && $0.canChat } }
            if quotas.contains(where: { !$0.windows.isEmpty }) {
                section("Room left this week") {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(quotas.filter { !$0.windows.isEmpty }, id: \.provider) { quota in
                            HStack(alignment: .top, spacing: 10) {
                                ProviderAvatar(provider: quota.provider, size: 22)
                                let week = quota.windows.first { $0.name.contains("seven") || $0.name.contains("week") } ?? quota.tightest()
                                if let week {
                                    RoomBar(label: quota.provider.displayName, used: quota.isLimited() ? 1 : week.utilization, resetsAt: week.resetsAt)
                                }
                            }
                        }
                    }
                    .homeCard()
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).sectionLabel()
            content()
        }
    }
}

// MARK: - Cards

private extension View {
    func homeCard(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.sage.opacity(0.1), lineWidth: 1))
    }
}

private struct Chip: View {
    let text: String
    var icon: String? = nil
    var tint: Color = Palette.sage
    var dot: Color? = nil
    var breathing = false

    var body: some View {
        HStack(spacing: 6) {
            if let dot { Circle().fill(dot).frame(width: 6, height: 6).breathing(breathing, depth: 0.25) }
            if let icon { Image(systemName: icon).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(tint) }
            Text(text).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Palette.textSoft).monospacedDigit()
        }
        .fixedSize()
        .padding(.horizontal, 10).frame(height: 24)
        .background(Palette.card, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.sage.opacity(0.1), lineWidth: 1))
    }
}

/// A change waiting on you: ready to merge, or stopped after its tries.
private struct NeedsYouCard: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask

    var body: some View {
        let ready = task.status == .readyToMerge
        let approved = task.review?.verdict == .approve
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProviderAvatar(provider: task.assignee.provider, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(task.definition.id) · \(task.definition.title)").font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Palette.text).lineLimit(1)
                    Text(subtitle(ready: ready, approved: approved)).font(.system(size: 12)).foregroundStyle(Palette.textMuted).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            if let review = task.review, !review.summary.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    ProviderAvatar(provider: review.reviewer.provider, size: 16)
                    Text(MarkdownParser.inline(review.summary)).font(.system(size: 12)).foregroundStyle(Palette.textSoft).lineLimit(3)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else if !ready, let reason = task.failureReason {
                Text(reason).font(.system(size: 12)).foregroundStyle(Palette.textSoft).lineLimit(3)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            HStack(spacing: 8) {
                if ready {
                    Button("Merge") { model.send(.mergeTask(taskID: task.id)) }
                        .buttonStyle(.primary).disabled(model.status.merging)
                        .help("Fast-forward it into \(model.status.currentBranch ?? "your branch"). Nothing is pushed.")
                    Button("View changes") { model.openTask(task.id, tab: .diff) }.buttonStyle(.secondary)
                } else {
                    Button("Retry") { model.send(.retryTask(taskID: task.id)) }.buttonStyle(.primary)
                    Button("Open") { model.openTask(task.id, tab: .log) }.buttonStyle(.secondary)
                }
            }
            .controlSize(.small)
        }
        .homeCard()
        .overlay(alignment: .leading) {
            Capsule().fill(ready ? (approved ? Palette.accent : Palette.warn) : Palette.fail)
                .frame(width: 3).padding(.vertical, 14)
        }
        .transition(.settle)
    }

    private func subtitle(ready: Bool, approved: Bool) -> String {
        if ready {
            let reviewer = task.review?.reviewer.provider.displayName
            return approved ? "Checks passed\(reviewer.map { " · \($0) approves" } ?? ""). Ready to merge."
                : "Checks passed. Ready to merge; the review left concerns."
        }
        return "Stopped after \(task.attempt) attempt\(task.attempt == 1 ? "" : "s")"
    }
}

/// A plan an AI proposed, waiting for your approval.
private struct ProposedPlanCard: View {
    @Environment(AppModel.self) private var model
    let proposed: ProposedPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProviderAvatar(provider: proposed.orchestrator.provider, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(proposed.plan.goal).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(2)
                    Text("A plan of \(proposed.plan.tasks.count) task\(proposed.plan.tasks.count == 1 ? "" : "s") is waiting for your approval.")
                        .font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                }
            }
            Button("Review the plan") { model.revealChat() }.buttonStyle(.primary).controlSize(.small)
        }
        .homeCard()
        .overlay(alignment: .leading) { Capsule().fill(Palette.accent).frame(width: 3).padding(.vertical, 14) }
    }
}

/// A task being written or checked: who, what it's doing, how long, and the checks ticking in.
private struct RunningRow: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask

    var body: some View {
        let checks = model.verificationProgress[task.id] ?? []
        let total = model.config?.verificationCommands.count ?? 0
        Button { model.openTask(task.id, tab: task.status == .verifying ? .verification : .log) } label: {
            HStack(spacing: 12) {
                ProviderAvatar(provider: task.assignee.provider, size: 26).breathing(depth: 0.04)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(task.definition.id) · \(task.definition.title)").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.text).lineLimit(1)
                    HStack(spacing: 8) {
                        if task.status == .verifying, total > 0 {
                            HStack(spacing: 3) {
                                ForEach(0..<min(total, 8), id: \.self) { i in tick(i < checks.count ? checks[i] : nil) }
                            }
                            .animation(.spring(response: 0.32, dampingFraction: 0.62), value: checks.count)
                        }
                        Text(step).font(.system(size: 12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                            .shimmer()
                    }
                }
                Spacer(minLength: 8)
                if let started = task.startedAt {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(Format.duration(context.date.timeIntervalSince(started)).replacingOccurrences(of: ".0s", with: "s"))
                            .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Palette.textFaint)
                    }
                    .frame(minWidth: 52, alignment: .trailing)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func tick(_ result: CommandResult?) -> some View {
        if let result {
            if result.passed {
                DrawnCheck(size: 8, lineWidth: 1.6).frame(width: 13, height: 13)
                    .background(Palette.pass.opacity(0.14), in: Circle())
                    .transition(.tickIn)
                    .help(result.commandID)
            } else {
                Image(systemName: "xmark").font(.system(size: 6.5, weight: .heavy)).foregroundStyle(Palette.fail)
                    .frame(width: 13, height: 13).background(Palette.fail.opacity(0.14), in: Circle())
                    .transition(.tickIn)
                    .help(result.commandID)
            }
        } else {
            Circle().strokeBorder(Palette.sage.opacity(0.25), lineWidth: 1).frame(width: 13, height: 13)
        }
    }

    private var step: String {
        let who = task.assignee.provider.displayName
        switch task.status {
        case .verifying:
            let results = model.verificationProgress[task.id] ?? []
            return results.isEmpty ? "Running the checks" : "then a second AI reviews it"
        default:
            if task.answering != nil { return "\(who) is answering the review" }
            return task.attempt > 1 ? "\(who) is on attempt \(task.attempt)" : "\(who) is writing the change"
        }
    }
}

private struct FinishedRow: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask

    var body: some View {
        Button { model.openTask(task.id, tab: .diff) } label: {
            HStack(spacing: 12) {
                DrawnCheck(color: Palette.pass, size: 11).frame(width: 22, height: 22)
                    .background(Palette.pass.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(task.definition.id) · \(task.definition.title)").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.text).lineLimit(1)
                    HStack(spacing: 5) {
                        Text(task.assignee.provider.displayName)
                        if let reviewer = task.review?.reviewer.provider, reviewer != task.assignee.provider {
                            Text("· reviewed by \(reviewer.displayName)")
                        }
                        let files = task.changedFiles.count
                        if files > 0 { Text("· \(files) file\(files == 1 ? "" : "s")") }
                    }
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textMuted).lineLimit(1)
                }
                Spacer(minLength: 8)
                if let merged = task.mergedAt {
                    Text(Format.ago(merged)).font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The plan as a row of dots, one per task in its state, and where it stands.
private struct PlanSummary: View {
    @Environment(AppModel.self) private var model
    let plan: ApprovedPlan

    var body: some View {
        let tasks = model.ledger?.tasks(inPlan: plan.id) ?? []
        let merged = tasks.filter { $0.status == .merged }.count
        Button { model.selection = .timeline } label: {
            VStack(alignment: .leading, spacing: 12) {
                Text(plan.plan.goal).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text).lineLimit(3)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 5) {
                    ForEach(tasks) { task in
                        let active = task.status == .running || task.status == .verifying
                        Circle().fill(Palette.color(for: task.status).opacity(task.status == .queued ? 0.35 : 1))
                            .frame(width: 9, height: 9)
                            .breathing(active, depth: 0.2)
                            .help("\(task.definition.id) \(task.definition.title) · \(task.status.label)")
                    }
                }
                Text("\(merged) of \(tasks.count) merged").font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Palette.textMuted)
            }
            .homeCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

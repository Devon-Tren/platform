import PlatformKit
import SwiftUI

/// What's happening on the Mac: the plan waiting for approval, tasks waiting for the user, and the running plan.
struct BoardView: View {
    @Environment(RemoteModel.self) private var model
    @State private var confirm: Confirmation?
    @State private var path: [UUID] = []

    private var board: RemoteBoard { model.board }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ConnectionBanner()
                    if board.hasSnapshot { statusCard }
                    if let proposed = board.proposedPlan { PlanCard(proposed: proposed) }
                    if !board.waitingTasks.isEmpty { waitingCard }
                    if let plan = board.activePlan { planCard(plan) } else if board.hasSnapshot && board.proposedPlan == nil { emptyCard }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .refreshable { model.refresh() }
            .background(Tone.base.ignoresSafeArea())
            .navigationTitle("Board")
            .toolbarBackground(Tone.base, for: .navigationBar)
            .navigationDestination(for: UUID.self) { id in TaskDetailView(taskID: id) }
        }
        .confirmation($confirm)
        #if DEBUG
        .onAppear {
            // `-task T4` opens that task, for screenshots of sample data.
            let arguments = ProcessInfo.processInfo.arguments
            if model.isDemo, let index = arguments.firstIndex(of: "-task"), index + 1 < arguments.count,
               let task = board.activeTasks.first(where: { $0.definition.id == arguments[index + 1] }) {
                path = [task.id]
            }
        }
        #endif
    }

    // MARK: Status

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: board.status.repositoryPath == nil ? "bubble.left.and.bubble.right" : "folder")
                    .foregroundStyle(Tone.lavenderGray)
                Text(repositoryName).font(.system(size: 16, weight: .semibold)).foregroundStyle(Tone.text).lineLimit(1)
                Spacer()
                if let branch = board.status.currentBranch {
                    Label(branch, systemImage: "arrow.triangle.branch").font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(Tone.textMuted).lineLimit(1)
                }
            }
            if let activity = activity {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(Tone.accent)
                    Text(activity).font(.system(size: 14)).foregroundStyle(Tone.textSoft).lineLimit(2)
                }
            } else {
                Text("Idle.").font(.system(size: 14)).foregroundStyle(Tone.textMuted)
            }
            ForEach(board.status.repositoryProblems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle").font(.system(size: 13)).foregroundStyle(Tone.warn)
            }
        }
        .card()
    }

    private var repositoryName: String {
        guard let path = board.status.repositoryPath else { return "General chats" }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var activity: String? {
        let status = board.status
        if status.merging { return status.activity ?? "Merging…" }
        if let activity = status.activity, !activity.isEmpty { return activity }
        if status.plannerRunning { return "Planning…" }
        if status.chatRunning { return status.replyingNote ?? "Answering in the chat…" }
        return nil
    }

    // MARK: Waiting for the user

    private var waitingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Waiting for you").sectionLabel()
            ForEach(board.waitingTasks) { task in
                VStack(alignment: .leading, spacing: 8) {
                    NavigationLink(value: task.id) { TaskRow(task: task) }.buttonStyle(.plain)
                    if let reason = waitingReason(task) {
                        Text(reason).font(.system(size: 13)).foregroundStyle(Tone.textMuted).lineLimit(3)
                    }
                    HStack(spacing: 8) {
                        if task.status == .readyToMerge {
                            Button("Merge") {
                                confirm = Confirmation(title: "Merge \(task.definition.id)?",
                                                       message: "Platform fast-forwards your branch on the Mac to this task's change. Nothing is pushed.",
                                                       action: "Merge") { model.send(.mergeTask(taskID: task.id)) }
                            }
                            .buttonStyle(.primary)
                        }
                        if task.status == .failed {
                            Button("Retry") { model.send(.retryTask(taskID: task.id)) }.buttonStyle(.primary)
                        }
                        NavigationLink("Details", value: task.id).buttonStyle(.secondary)
                    }
                }
                if task.id != board.waitingTasks.last?.id { Divider().overlay(Tone.hairline) }
            }
        }
        .card(tint: Tone.accent)
    }

    private func waitingReason(_ task: AgentTask) -> String? {
        if task.status == .failed { return task.failureReason ?? "It failed after its retries." }
        if let review = task.review, !review.issues.isEmpty {
            return "Review has \(review.issues.count) concern\(review.issues.count == 1 ? "" : "s"): \(review.issues[0])"
        }
        return "Passed its checks and review."
    }

    // MARK: The plan

    private func planCard(_ plan: ApprovedPlan) -> some View {
        let tasks = board.activeTasks
        let merged = tasks.filter { $0.status == .merged }.count
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(plan.status == .active ? "Running plan" : plan.status == .completed ? "Last plan · finished" : "Last plan · stopped")
                    .sectionLabel()
                Spacer()
                Text("\(merged) of \(tasks.count) merged").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Tone.textMuted)
            }
            Text(plan.plan.goal).font(.system(size: 15.5, weight: .medium)).foregroundStyle(Tone.text).lineLimit(4)
            ProgressBar(value: tasks.isEmpty ? 0 : Double(merged) / Double(tasks.count))
            if plan.mergeWhenReady == true && plan.status == .active {
                Label("Merges each task as it passes", systemImage: "arrow.triangle.merge")
                    .font(.system(size: 12.5)).foregroundStyle(Tone.textFaint)
            }
            VStack(spacing: 0) {
                ForEach(tasks) { task in
                    NavigationLink(value: task.id) {
                        TaskRow(task: task).padding(.vertical, 9).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if task.id != tasks.last?.id { Divider().overlay(Tone.hairline) }
                }
            }
            if plan.status == .active {
                Button("Stop Plan") {
                    confirm = Confirmation(title: "Stop this plan?",
                                           message: "Running tasks stop and nothing else starts. Merged tasks stay merged.",
                                           action: "Stop Plan", destructive: true) { model.send(.abortPlan(planID: plan.id)) }
                }
                .buttonStyle(.destructive)
            }
        }
        .card()
    }

    private var emptyCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No plan yet").font(.system(size: 15.5, weight: .medium)).foregroundStyle(Tone.text)
            Text("Ask for one in the Chat tab. You approve it here or on the Mac before anything runs.")
                .font(.system(size: 14)).foregroundStyle(Tone.textMuted)
        }
        .card()
    }
}

/// A plan waiting for the user's yes. Nothing runs until it's approved.
struct PlanCard: View {
    @Environment(RemoteModel.self) private var model
    let proposed: ProposedPlan
    @AppStorage("platform.plan.mergeWhenReady") private var mergeWhenReady = true
    @State private var confirm: Confirmation?

    var body: some View {
        let tasks = proposed.plan.tasks
        VStack(alignment: .leading, spacing: 12) {
            Text(proposed.smallJob == true ? "Small job · waiting for your approval" : "Plan · waiting for your approval").sectionLabel()
            Text(proposed.plan.goal).font(.system(size: 16, weight: .semibold)).foregroundStyle(Tone.text)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(tasks, id: \.id) { task in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(task.id).font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundStyle(Tone.accent)
                            .frame(width: 30, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.title).font(.system(size: 14.5)).foregroundStyle(Tone.textSoft)
                            Text(worker(for: task)).font(.system(size: 12)).foregroundStyle(Tone.textFaint)
                        }
                    }
                }
            }
            if let check = proposed.check {
                Label(check.passed ? "Checked by \(check.reviewer.provider.displayName): \(check.summary)"
                                   : "\(check.reviewer.provider.displayName) raised \(check.issues.count) point\(check.issues.count == 1 ? "" : "s")\(check.revised == true ? ", and the plan was revised" : ""): \(check.summary)",
                      systemImage: check.passed ? "checkmark.seal" : "exclamationmark.bubble")
                    .font(.system(size: 13)).foregroundStyle(Tone.textMuted).lineLimit(4)
            }
            if tasks.count > 1 {
                Toggle(isOn: $mergeWhenReady) {
                    Text("Merge each task as it passes, then start the next").font(.system(size: 14)).foregroundStyle(Tone.textSoft)
                }
                .tint(Tone.accent)
            }
            HStack(spacing: 8) {
                Button(mergeWhenReady && tasks.count > 1 ? "Approve and run all \(tasks.count)" : "Approve and run") {
                    model.send(.approvePlan(planID: proposed.id, mergeWhenReady: mergeWhenReady))
                }
                .buttonStyle(.primary)
                Button("Reject") {
                    confirm = Confirmation(title: "Reject this plan?", message: "Nothing from it runs. You can ask for a new one in the chat.",
                                           action: "Reject", destructive: true) { model.send(.rejectPlan(planID: proposed.id)) }
                }
                .buttonStyle(.destructive)
            }
        }
        .card(tint: Tone.accent)
        .confirmation($confirm)
    }

    private func worker(for task: TaskDefinition) -> String {
        let chosen = proposed.assignments?[task.id] ?? proposed.routed?[task.id]
        let provider = chosen?.provider ?? task.agent
        var parts = [provider.displayName]
        if let model = chosen?.model { parts.append(model) }
        if let note = proposed.routingNotes?[task.id] { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}

struct TaskRow: View {
    let task: AgentTask

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(status: task.status)
            Text(task.definition.id).font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundStyle(Tone.textMuted)
                .frame(width: 30, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.definition.title).font(.system(size: 14.5)).foregroundStyle(Tone.text).lineLimit(2)
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Tone.textFaint).lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Tone.textFaint)
        }
    }

    private var subtitle: String {
        var parts = [task.status.label]
        if let worker = task.worker?.provider ?? task.attempts?.last?.worker.provider { parts.append(worker.displayName) }
        if task.attempt > 1 { parts.append("attempt \(task.attempt)") }
        return parts.joined(separator: " · ")
    }
}

struct StatusDot: View {
    let status: TaskStatus

    var body: some View {
        ZStack {
            Circle().fill(Self.color(status).opacity(status == .queued ? 0 : 0.2)).frame(width: 14, height: 14)
            Circle().strokeBorder(Self.color(status), lineWidth: status == .queued ? 1.5 : 0)
                .background(Circle().fill(status == .queued ? .clear : Self.color(status))).frame(width: 8, height: 8)
        }
        .frame(width: 14, height: 14)
        .accessibilityLabel(status.label)
    }

    static func color(_ status: TaskStatus) -> Color {
        switch status {
        case .queued: Tone.textMuted
        case .running: Tone.accent
        case .verifying, .readyToMerge: Tone.accentBright
        case .failed: Tone.fail
        case .merged: Tone.pass
        }
    }
}

struct ProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Tone.accentWash)
                Capsule().fill(Tone.accent).frame(width: max(value > 0 ? 6 : 0, geometry.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 6)
    }
}

/// Shown while the phone isn't connected: why, and that it keeps trying.
struct ConnectionBanner: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        switch model.connection {
        case .connected:
            EmptyView()
        case .connecting:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Tone.accent)
                Text("Connecting to \(model.mac?.name ?? "your Mac")…").font(.system(size: 14)).foregroundStyle(Tone.textSoft)
            }
            .card()
        case .offline(let reason):
            VStack(alignment: .leading, spacing: 8) {
                Label(reason, systemImage: model.refused ? "lock.slash" : "wifi.exclamationmark")
                    .font(.system(size: 14)).foregroundStyle(Tone.warn)
                if model.refused {
                    // Forgetting it here leads back to the pairing screen.
                    Button("Pair Again") { model.forgetMac() }.buttonStyle(.primary)
                } else {
                    Text("It keeps trying while the app is open.").font(.system(size: 12.5)).foregroundStyle(Tone.textFaint)
                    Button("Try Now") { model.refresh() }.buttonStyle(.secondary)
                }
            }
            .card(tint: Tone.warn)
        }
    }
}

/// A yes/no question before something that's hard to take back.
struct Confirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let action: String
    var destructive = false
    let perform: () -> Void
}

extension View {
    func confirmation(_ request: Binding<Confirmation?>) -> some View {
        alert(request.wrappedValue?.title ?? "", isPresented: Binding(get: { request.wrappedValue != nil },
                                                                     set: { if !$0 { request.wrappedValue = nil } }),
              presenting: request.wrappedValue) { confirmation in
            Button(confirmation.action, role: confirmation.destructive ? .destructive : nil) { confirmation.perform() }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
    }
}

import AppKit
import SwiftUI
import PlatformKit

enum TaskTab: String, CaseIterable, Identifiable {
    case log = "Live Log", diff = "Diff", verification = "Verification", report = "Report", usage = "Usage"
    var id: String { rawValue }
}

struct TaskDetailView: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask
    @State private var confirm: ConfirmRequest?

    /// Kept per task, so a task opened from the chat on its diff stays there; a finished change opens on its diff.
    private var tab: TaskTab {
        get {
            model.taskTabs[task.id]
                ?? (task.candidateCommit != nil && [.readyToMerge, .merged].contains(task.status) ? .diff : .log)
        }
        nonmutating set { model.taskTabs[task.id] = newValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 28).padding(.top, 22).padding(.bottom, 14)
            tabBar.padding(.horizontal, 28)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            Group {
                switch tab {
                case .log: LiveLogTab(task: task)
                case .diff: DiffTab(task: task)
                case .verification: VerificationTab(task: task)
                case .report: ReportTab(task: task)
                case .usage: UsageTab(task: task)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .confirmOverlay($confirm)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(task.definition.id).font(.system(size: 14, weight: .bold, design: .monospaced)).foregroundStyle(Palette.accent)
                Text(task.definition.title).font(.system(size: 21, weight: .semibold)).foregroundStyle(Palette.text)
                StatusPill(status: task.status)
                Spacer()
            }
            HStack(spacing: 14) {
                if let kind = task.definition.kind { meta("Kind", kind.title) }
                meta("Agent", task.assignee.provider.displayName)
                meta("Model", model.shortLabel(task.assignee))
                meta("Attempt", task.attempt > 0 ? "\(task.attempt)" : "—")
                if let b = task.branch { meta("Branch", b, mono: true) }
                timing
            }
            if let reason = task.failureReason { Callout(text: reason) }
            if let attempts = task.attempts, attempts.count > 1 { attemptTrail(attempts) }
            if let review = task.review { reviewCard(review) }
            if let screenshots = task.screenshots, !screenshots.isEmpty { screenshotStrip(screenshots) }
            if let cleanup = task.cleanupError { Callout(text: "Cleanup failed: \(cleanup)", tint: Palette.warn) }
            actions
        }
    }

    /// Who tried, in order: the engine's escalation made visible.
    private func attemptTrail(_ attempts: [TaskAttempt]) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(attempts.enumerated()), id: \.offset) { index, attempt in
                if index > 0 { Image(systemName: "arrow.right").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Palette.textFaint) }
                HStack(spacing: 5) {
                    Image(systemName: attemptSymbol(attempt.outcome)).font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(attempt.outcome == .passed ? Palette.pass : attempt.outcome == .running ? Palette.accent : Palette.warn)
                    ProviderAvatar(provider: attempt.worker.provider, size: 14)
                    Text(model.shortLabel(attempt.worker)).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted)
                }
                .padding(.horizontal, 7).frame(height: 24)
                .background(Palette.card, in: Capsule())
                .help(attempt.note ?? attempt.outcome.rawValue)
            }
        }
    }

    private func attemptSymbol(_ outcome: TaskAttempt.Outcome) -> String {
        switch outcome {
        case .passed: "checkmark"
        case .running: "ellipsis"
        case .changesRequested: "text.bubble"
        case .failed, .cancelled: "xmark"
        }
    }

    /// What the change looked like when the host took screenshots for its review. Click one to open it.
    private func screenshotStrip(_ paths: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Screenshots for review").sectionLabel()
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(paths, id: \.self) { path in
                        Button { NSWorkspace.shared.open(URL(fileURLWithPath: path)) } label: {
                            Group {
                                if let image = NSImage(contentsOfFile: path) {
                                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                                } else {
                                    Image(systemName: "photo").foregroundStyle(Palette.textFaint).frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                            .frame(width: 180, height: 112)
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

    /// The second AI's verdict on the candidate.
    private func reviewCard(_ review: TaskReview) -> some View {
        let approved = review.verdict == .approve
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: approved ? "checkmark.seal" : "exclamationmark.bubble").font(.system(size: 12))
                    .foregroundStyle(approved ? Palette.pass : Palette.warn)
                Text(approved ? "Approved by \(model.longLabel(review.reviewer))" : "\(model.longLabel(review.reviewer)) asked for changes")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.text)
            }
            Text(review.summary).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(review.issues.enumerated()), id: \.offset) { _, issue in
                HStack(alignment: .top, spacing: 6) {
                    Text("•").foregroundStyle(Palette.textFaint)
                    Text(issue).font(.system(size: 12)).foregroundStyle(Palette.textMuted).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder((approved ? Palette.pass : Palette.warn).opacity(0.3), lineWidth: 1))
    }

    @ViewBuilder private var timing: some View {
        if let start = task.startedAt {
            if let end = task.finishedAt {
                meta("Time", "\(Format.time(start)) · \(Format.duration(end.timeIntervalSince(start)))")
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    meta("Time", "\(Format.time(start)) · \(Format.duration(max(0, ctx.date.timeIntervalSince(start))))")
                }
            }
        }
    }

    private func meta(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).sectionLabel()
            Text(value).font(mono ? .system(size: 12, design: .monospaced) : .system(size: 12.5)).foregroundStyle(Palette.text).lineLimit(1)
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if task.status == .readyToMerge {
                Button("Merge") { model.send(.mergeTask(taskID: task.id)) }
                    .buttonStyle(.primary).disabled(model.status.merging)
            }
            if task.status == .readyToMerge, task.review == nil, task.verification?.passed == true,
               model.config?.effectiveAutopilot.crossReview == true, model.ledger?.activePlanID == task.planID {
                // No AI could review it: its checks and review run again on the same work.
                Button("Review again") { model.send(.retryTask(taskID: task.id)) }
                    .buttonStyle(.secondary).disabled(model.status.merging)
            }
            if task.status == .readyToMerge {
                // The engine treats cancelling a waiting candidate as "the user rejected it".
                Button("Reject") { model.send(.cancelTask(taskID: task.id)) }
                    .buttonStyle(.secondaryDestructive).disabled(model.status.merging)
            }
            if task.status.isActive {
                Button("Cancel") { model.send(.cancelTask(taskID: task.id)) }.buttonStyle(.secondaryDestructive)
            }
            if task.status == .queued, isNextQueued {
                // Only reachable when "start the next task automatically" is off.
                Button("Start") { model.send(.retryTask(taskID: task.id)) }.buttonStyle(.primary)
            }
            if task.status == .failed {
                if model.ledger?.activePlanID == task.planID {
                    Button("Retry") { model.send(.retryTask(taskID: task.id)) }.buttonStyle(.secondary)
                }
                if task.worktreePath != nil {
                    Button("Discard worktree") {
                        let id = task.id
                        confirm = ConfirmRequest(title: "Discard the worktree for \(task.definition.id)?",
                                                 message: "The task's worktree and branch are removed. This cannot be undone.",
                                                 actionTitle: "Discard worktree") { model.send(.discardWorktree(taskID: id)) }
                    }.buttonStyle(.secondaryDestructive)
                }
            }
            if task.status == .merged, task.cleanupError != nil {
                Button("Retry cleanup") { model.send(.discardWorktree(taskID: task.id)) }.buttonStyle(.secondary)
            }
            if task.worktreePath != nil {
                Button("Reveal worktree") { model.send(.revealWorktree(taskID: task.id)) }.buttonStyle(.secondary)
            }
            Spacer()
            if model.ledger?.activePlanID == task.planID {
                Button("Abort plan") {
                    let planID = task.planID
                    confirm = ConfirmRequest(title: "Abort this plan?",
                                             message: "Running tasks are cancelled and queued tasks will not run.",
                                             actionTitle: "Abort plan") { model.send(.abortPlan(planID: planID)) }
                }.buttonStyle(.secondaryDestructive)
            }
        }
    }

    /// The first queued task of the active plan, with nothing running, failed or waiting ahead of it.
    private var isNextQueued: Bool {
        let tasks = model.activePlanTasks
        guard model.ledger?.activePlanID == task.planID,
              !tasks.contains(where: { $0.status.isActive || $0.status == .failed || $0.status == .readyToMerge }) else { return false }
        return tasks.first(where: { $0.status == .queued })?.id == task.id
    }

    private var tabBar: some View {
        HStack(spacing: 22) {
            ForEach(TaskTab.allCases) { t in
                Button { tab = t } label: {
                    Text(t.rawValue).font(.system(size: 13, weight: tab == t ? .semibold : .medium))
                        .foregroundStyle(tab == t ? Palette.accentBright : Palette.textMuted)
                        .padding(.bottom, 9)
                        .overlay(alignment: .bottom) {
                            Capsule().fill(tab == t ? Palette.accent : .clear).frame(height: 2)
                        }
                        .fixedSize()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
    }
}

/// The report card: this repository's record, rendered like a chat reply (tables and a chart).
struct ReportCardView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            RichText(text: model.reportCard.markdown { model.longLabel($0) })
                .padding(.horizontal, 28).padding(.vertical, 28)
                .frame(maxWidth: ChatView.column + 56, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .background(Palette.base)
    }
}

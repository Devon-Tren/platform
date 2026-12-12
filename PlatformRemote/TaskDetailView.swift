import PlatformKit
import SwiftUI

/// One task: what it is, how each attempt went, what the review said, and what the user can do about it.
struct TaskDetailView: View {
    @Environment(RemoteModel.self) private var model
    let taskID: UUID
    @State private var confirm: Confirmation?

    private var task: AgentTask? { model.board.ledger?.tasks.first { $0.id == taskID } }

    var body: some View {
        ScrollView {
            if let task {
                VStack(alignment: .leading, spacing: 14) {
                    header(task)
                    actions(task)
                    if task.status == .failed, let reason = task.failureReason {
                        section("Why it stopped") {
                            Text(reason).font(.system(size: 14)).foregroundStyle(Tone.textSoft)
                        }
                    }
                    if let review = task.review { reviewCard(review) }
                    if let attempts = task.attempts, !attempts.isEmpty { attemptsCard(attempts.reversed()) }
                    section("The task") {
                        Text(task.definition.description).font(.system(size: 14)).foregroundStyle(Tone.textSoft)
                        if !task.definition.acceptanceCriteria.isEmpty {
                            Text("Done when").font(.system(size: 13, weight: .semibold)).foregroundStyle(Tone.textMuted).padding(.top, 4)
                            ForEach(task.definition.acceptanceCriteria, id: \.self) { bullet($0) }
                        }
                    }
                    if !task.changedFiles.isEmpty {
                        section("Changed files · \(task.changedFiles.count)") {
                            ForEach(task.changedFiles.prefix(40), id: \.self) { path in
                                Text(path).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Tone.textSoft).lineLimit(1)
                                    .truncationMode(.head)
                            }
                            if task.changedFiles.count > 40 {
                                Text("and \(task.changedFiles.count - 40) more").font(.system(size: 12.5)).foregroundStyle(Tone.textFaint)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            } else {
                Text("This task isn't in the Mac's plan any more.").foregroundStyle(Tone.textMuted).padding(.top, 40)
            }
        }
        .background(Tone.base.ignoresSafeArea())
        .navigationTitle(task?.definition.id ?? "Task")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Tone.base, for: .navigationBar)
        .confirmation($confirm)
    }

    private func header(_ task: AgentTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(task.definition.title).font(.system(size: 20, weight: .semibold)).foregroundStyle(Tone.text)
            HStack(spacing: 8) {
                StatusDot(status: task.status)
                Text(task.status.label).font(.system(size: 14, weight: .medium)).foregroundStyle(StatusDot.color(task.status))
                if let worker = task.worker ?? task.attempts?.last?.worker {
                    Text("· \(describe(worker))").font(.system(size: 13.5)).foregroundStyle(Tone.textMuted).lineLimit(1)
                }
            }
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private func actions(_ task: AgentTask) -> some View {
        let title = "\(task.definition.id) · \(task.definition.title)"
        HStack(spacing: 8) {
            switch task.status {
            case .readyToMerge:
                Button("Merge") {
                    confirm = Confirmation(title: "Merge \(task.definition.id)?", message: "Platform fast-forwards your branch on the Mac to "
                                           + "this task's change. Nothing is pushed.", action: "Merge") { model.send(.mergeTask(taskID: task.id)) }
                }
                .buttonStyle(.primary)
            case .failed:
                Button("Retry") { model.send(.retryTask(taskID: task.id)) }.buttonStyle(.primary)
            case .running, .verifying:
                Button("Cancel Task") {
                    confirm = Confirmation(title: "Cancel \(title)?", message: "The AI stops now. You can retry it later.",
                                           action: "Cancel Task", destructive: true) { model.send(.cancelTask(taskID: task.id)) }
                }
                .buttonStyle(.destructive)
            case .queued, .merged:
                EmptyView()
            }
        }
    }

    private func reviewCard(_ review: TaskReview) -> some View {
        section("Review by \(review.reviewer.provider.displayName)") {
            Label(review.verdict == .approve ? "Approved" : "Asked for changes",
                  systemImage: review.verdict == .approve ? "checkmark.seal" : "arrow.uturn.backward")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(review.verdict == .approve ? Tone.pass : Tone.warn)
            Text(review.summary).font(.system(size: 14)).foregroundStyle(Tone.textSoft)
            if !review.issues.isEmpty {
                Text("Concerns").font(.system(size: 13, weight: .semibold)).foregroundStyle(Tone.textMuted).padding(.top, 4)
                ForEach(review.issues, id: \.self) { bullet($0) }
            }
            if let followUps = review.followUps, !followUps.isEmpty {
                Text("For later").font(.system(size: 13, weight: .semibold)).foregroundStyle(Tone.textMuted).padding(.top, 4)
                ForEach(followUps, id: \.self) { bullet($0) }
            }
        }
    }

    private func attemptsCard(_ attempts: [TaskAttempt]) -> some View {
        section("Attempts") {
            ForEach(attempts, id: \.number) { attempt in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Attempt \(attempt.number)").font(.system(size: 14, weight: .medium)).foregroundStyle(Tone.text)
                        Text(outcome(attempt)).font(.system(size: 13)).foregroundStyle(color(attempt.outcome))
                    }
                    Text(timing(attempt)).font(.system(size: 12.5)).foregroundStyle(Tone.textFaint)
                    if let note = attempt.note, !note.isEmpty {
                        Text(note).font(.system(size: 13)).foregroundStyle(Tone.textMuted).lineLimit(6)
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }

    private func outcome(_ attempt: TaskAttempt) -> String {
        switch attempt.outcome {
        case .running: "running"
        case .passed: "passed"
        case .failed: attempt.outOfTime == true ? "ran out of time" : attempt.quotaLimited == true ? "hit its usage limit" : "failed"
        case .cancelled: "cancelled"
        case .changesRequested: "sent back by review"
        }
    }

    private func color(_ outcome: TaskAttempt.Outcome) -> Color {
        switch outcome {
        case .running: Tone.accent
        case .passed: Tone.pass
        case .failed: Tone.fail
        case .cancelled: Tone.textMuted
        case .changesRequested: Tone.warn
        }
    }

    private func timing(_ attempt: TaskAttempt) -> String {
        var parts = [describe(attempt.worker), "started \(attempt.startedAt.formatted(date: .omitted, time: .shortened))"]
        if let finished = attempt.finishedAt {
            let minutes = Int(finished.timeIntervalSince(attempt.startedAt) / 60)
            parts.append(minutes < 1 ? "under a minute" : "\(minutes) min")
        }
        return parts.joined(separator: " · ")
    }

    private func describe(_ worker: ModelSelection) -> String {
        [worker.provider.displayName, worker.model, worker.effort].compactMap { $0 }.joined(separator: " · ")
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).sectionLabel()
            content()
        }
        .card()
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(Tone.lavenderGray).frame(width: 4, height: 4).offset(y: -3)
            Text(text).font(.system(size: 14)).foregroundStyle(Tone.textSoft).fixedSize(horizontal: false, vertical: true)
        }
    }
}

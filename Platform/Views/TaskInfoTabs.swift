import AppKit
import SwiftUI
import PlatformKit

struct VerificationTab: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask

    var body: some View {
        let verifying = task.status == .verifying
        let results: [CommandResult] = verifying ? (model.verificationProgress[task.id] ?? []) : (task.verification?.commands ?? [])
        let pending = verifying ? (model.config?.verificationCommands ?? []).filter { spec in !results.contains { $0.commandID == spec.id } } : []
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let v = task.verification, !verifying {
                    HStack(spacing: 8) {
                        Image(systemName: v.passed ? "checkmark.seal.fill" : "xmark.seal.fill").foregroundStyle(v.passed ? Palette.pass : Palette.fail)
                        Text(v.passed ? "Verification passed" : "Verification failed").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text)
                        Text("commit \(String(v.commit.prefix(7)))").font(Palette.monoSmall).foregroundStyle(Palette.textFaint)
                    }
                    if let f = v.failure { Callout(text: f) }
                } else if !verifying {
                    Text("No verification has run for this task.").foregroundStyle(Palette.textFaint)
                }
                ForEach(results) { r in resultRow(r) }
                ForEach(pending) { spec in
                    HStack(spacing: 10) {
                        Spinner(size: 13).frame(width: 16)
                        Text(spec.id).font(.system(size: 13, design: .monospaced)).foregroundStyle(Palette.textMuted)
                        Spacer()
                    }.card(padding: 10)
                }
                if let m = task.verification?.mapd, !verifying {
                    HStack(spacing: 10) {
                        Image(systemName: icon(for: m.status)).foregroundStyle(color(for: m.status)).frame(width: 16)
                        Text("Map'd").font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(Palette.text)
                        Badge(text: m.status.rawValue.capitalized, tint: color(for: m.status))
                        if let c = m.exitCode { Text("exit \(c)").font(Palette.monoSmall).foregroundStyle(Palette.textMuted) }
                        Spacer()
                        if let e = m.error { Text(e).font(.system(size: 12)).foregroundStyle(Palette.fail).lineLimit(2) }
                    }.card(padding: 10)
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 16)
        }
    }

    private func icon(for s: MapdResult.Status) -> String {
        switch s { case .passed: "checkmark.circle.fill"; case .failed: "xmark.circle.fill"; case .disabled: "minus.circle" }
    }
    private func color(for s: MapdResult.Status) -> Color {
        switch s { case .passed: Palette.pass; case .failed: Palette.fail; case .disabled: Palette.textFaint }
    }

    private func resultRow(_ r: CommandResult) -> some View {
        HStack(spacing: 10) {
            Image(systemName: r.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(r.passed ? Palette.pass : Palette.fail).frame(width: 16)
            Text(r.commandID).font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundStyle(Palette.text)
            Text(Format.duration(r.duration)).font(Palette.monoSmall).foregroundStyle(Palette.textMuted)
            if r.timedOut { Badge(text: "timed out", tint: Palette.fail) }
            else if let c = r.exitCode { Text("exit \(c)").font(Palette.monoSmall).foregroundStyle(r.passed ? Palette.textMuted : Palette.fail) }
            else if let s = r.signal { Text("signal \(s)").font(Palette.monoSmall).foregroundStyle(Palette.fail) }
            if let e = r.error { Text(e).font(.system(size: 12)).foregroundStyle(Palette.fail).lineLimit(1) }
            // Failed, then passed when run again on the same commit: flaky, and the failed run stays readable.
            if r.passed, r.failedFirstLog != nil { Badge(text: "flaky: passed on a second run", tint: Palette.warn) }
            Spacer()
            if r.passed, let first = r.failedFirstLog {
                Button("Failed run") { NSWorkspace.shared.open(URL(fileURLWithPath: first)) }.buttonStyle(.ghost)
            }
            Button("Open log") { NSWorkspace.shared.open(URL(fileURLWithPath: r.logPath)) }.buttonStyle(.ghost)
        }
        .card(padding: 10)
    }
}

struct ReportTab: View {
    let task: AgentTask
    var body: some View {
        ScrollView {
            if let r = task.report {
                VStack(alignment: .leading, spacing: 16) {
                    section("Summary") { Text(r.summary).foregroundStyle(Palette.text).textSelection(.enabled) }
                    if !r.proposedDecisions.isEmpty {
                        section("Proposed decisions") {
                            ForEach(Array(r.proposedDecisions.enumerated()), id: \.offset) { _, d in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(d.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                                    Text(d.rationale).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
                                }.card(padding: 10)
                            }
                        }
                    }
                    if !r.proposedContracts.isEmpty {
                        section("Proposed contracts") {
                            ForEach(Array(r.proposedContracts.enumerated()), id: \.offset) { _, c in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(c.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                                    Text(c.location).font(Palette.monoSmall).foregroundStyle(Palette.accent)
                                    Text(c.specification).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
                                }.card(padding: 10)
                            }
                        }
                    }
                    if !r.knownIssues.isEmpty {
                        section("Known issues") {
                            ForEach(Array(r.knownIssues.enumerated()), id: \.offset) { _, i in Callout(text: i, tint: Palette.warn) }
                        }
                    }
                }
                .padding(.horizontal, 28).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("No report yet.").foregroundStyle(Palette.textFaint).frame(maxWidth: .infinity).padding(40)
            }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) { Text(title).sectionLabel(); content() }
    }
}

struct UsageTab: View {
    let task: AgentTask
    var body: some View {
        let result = task.agentResult
        let u = result?.usage
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 0) {
                    row("Input tokens", Format.number(u?.inputTokens))
                    row("Output tokens", Format.number(u?.outputTokens))
                    row("Cached input tokens", Format.number(u?.cachedInputTokens))
                    row("Cache creation tokens", Format.number(u?.cacheCreationInputTokens))
                    row("Reasoning tokens", Format.number(u?.reasoningOutputTokens))
                    row("Cost (provider-reported estimate, not a bill)", u?.reportedCostUSD.map { $0.formatted(.currency(code: "USD").precision(.fractionLength(2...4))) } ?? "—")
                    row("Wall time", wall(result))
                    row("CLI version", result?.cliVersion ?? "—")
                    row("Session ID", result?.sessionID ?? "—", mono: true)
                }
                .card(padding: 4)
                Text("Values are exactly what the agent CLI reported. Missing values are shown as — and are never estimated.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 28).padding(.vertical, 16)
        }
    }

    private func wall(_ r: AgentResult?) -> String {
        if let r { return Format.duration(r.finishedAt.timeIntervalSince(r.startedAt)) }
        if let s = task.startedAt, let e = task.finishedAt { return Format.duration(e.timeIntervalSince(s)) }
        return "—"
    }

    private func row(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack {
            Text(label).foregroundStyle(Palette.textMuted)
            Spacer()
            Text(value).font(mono ? Palette.mono : .system(size: 13, weight: .medium)).foregroundStyle(value == "—" ? Palette.textFaint : Palette.text)
                .textSelection(.enabled)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12).padding(.vertical, 9)
    }
}

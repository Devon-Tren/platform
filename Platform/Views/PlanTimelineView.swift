import Charts
import SwiftUI
import PlatformKit

/// Where the plan's time went: each task's steps on one timeline (setup, agent, checks, review, merge), what ran side
/// by side, and how long work waited to start or to merge. From the steps the engine records on each attempt.
struct PlanTimelineView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let plan = model.timelinePlan, let ledger = model.ledger {
            // A running plan's open step grows while you watch.
            TimelineView(.periodic(from: .now, by: plan.status == .active ? 10 : 3_600)) { context in
                PlanTimelineContent(plan: plan, timeline: PlanTimeline(plan: plan, tasks: ledger.tasks, now: context.date))
            }
            .background(Palette.base)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "chart.bar.xaxis").font(.system(size: 22)).foregroundStyle(Palette.textFaint)
                Text("No plan yet").font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.textSoft)
                Text("Once you approve a plan, its timeline shows here.").font(.system(size: 12)).foregroundStyle(Palette.textMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.base)
        }
    }
}

/// The steps in their chart colours: `ChartPalette`'s first five hues, in this fixed order (checked for colour-blind
/// separation and contrast on Platform's dark surface). Screenshots are drawn as part of the checks.
enum PhaseStyle {
    static let order: [PhaseTiming.Phase] = [.agent, .checks, .review, .merge, .setup]
    /// An attempt from before Platform recorded each step, drawn as one bar.
    static let earlier = "Whole attempt"

    static func name(_ kind: PlanTimeline.Segment.Kind) -> String {
        switch kind {
        case .phase(.screenshots): PhaseTiming.Phase.checks.title
        case .phase(let phase): phase.title
        case .attempt: earlier
        }
    }

    static var domain: [String] { order.map(\.title) + [earlier] }
    static var range: [Color] { Array(ChartPalette.colors.prefix(order.count)) + [ChartPalette.other] }
    static func color(_ phase: PhaseTiming.Phase) -> Color {
        ChartPalette.colors[order.firstIndex(of: phase == .screenshots ? .checks : phase) ?? 0]
    }
}

private struct PlanTimelineContent: View {
    @Environment(AppModel.self) private var model
    let plan: ApprovedPlan
    let timeline: PlanTimeline
    @State private var hovered: PlanTimeline.Segment?
    @State private var hoveredGap: PlanTimeline.Axis.Gap?

    /// Tasks that have run at least once; the rest are counted below the table.
    private var started: [PlanTimeline.Row] { timeline.rows.filter { $0.attempts > 0 } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                tiles
                if started.isEmpty {
                    Text("No task has started yet.").font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading).card(padding: 14)
                } else {
                    chartCard
                    table
                }
                footnotes
            }
            .padding(.horizontal, 28).padding(.vertical, 24)
            .frame(maxWidth: 1_100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Plan timeline").sectionLabel()
            Text(plan.plan.goal).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text)
                .lineLimit(2).help(plan.plan.goal)
            let merged = timeline.rows.filter { $0.status == .merged }.count
            Text("\(merged) of \(timeline.rows.count) merged · approved \(plan.approvedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—")"
                 + (plan.status == .active ? "" : " · \(plan.status.rawValue)"))
                .font(.system(size: 12)).foregroundStyle(Palette.textMuted)
        }
    }

    // MARK: Numbers

    private var tiles: some View {
        let ai = timeline.totals[.agent] ?? 0
        let checks = (timeline.totals[.checks] ?? 0) + (timeline.totals[.screenshots] ?? 0)
        let review = timeline.totals[.review] ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                tile("Elapsed", Format.duration(timeline.wall), "since you approved it")
                tile("Working", Format.duration(timeline.working), "something ran " + percent(timeline.working, of: timeline.wall) + " of the time")
                tile("Idle", Format.duration(timeline.idle), "waiting for you, asleep or closed")
                tile("Side by side", timeline.parallelism > 0 ? String(format: "%.1f×", timeline.parallelism) : "—", "steps running at once")
            }
            HStack(spacing: 10) {
                tile("AI writing", Format.duration(ai), percent(ai, of: ai + checks + review) + " of step time")
                tile("Checks", Format.duration(checks), "verification and screenshots")
                tile("Review", Format.duration(review), "\(timeline.reviewRounds) review round\(timeline.reviewRounds == 1 ? "" : "s")")
                tile("Attempts", "\(timeline.attempts)", timeline.interruptions > 0
                     ? "\(timeline.interruptions) interrupted (free)" : "none interrupted")
            }
        }
    }

    private func percent(_ part: TimeInterval, of whole: TimeInterval) -> String {
        whole > 0 ? "\(Int((part / whole * 100).rounded()))%" : "—"
    }

    private func tile(_ label: String, _ value: String, _ note: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.textMuted)
            Text(value).font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text).monospacedDigit()
            Text(note).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 12)
    }

    // MARK: Chart

    private var labels: [String] { started.map(\.task) }

    /// Rows run top to bottom on a numeric axis (a category axis set the bars half a row off their labels): row `i` is
    /// centred at `count - i - 0.5`.
    private func rowCenter(_ task: String) -> Double? {
        labels.firstIndex(of: task).map { Double(labels.count - $0) - 0.5 }
    }

    private func task(atRow y: Double) -> String? {
        let index = labels.count - 1 - Int(y.rounded(.down))
        return labels.indices.contains(index) ? labels[index] : nil
    }

    private var chartCard: some View {
        let axis = timeline.axis
        let ticks = axis.ticks(count: 6)
        let tickLabels = Self.tickLabels(ticks)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                ForEach(Array(zip(PhaseStyle.domain, PhaseStyle.range)), id: \.0) { name, color in
                    if name != PhaseStyle.earlier || timeline.unitemized > 0 {
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                            Text(name).font(.system(size: 11.5)).foregroundStyle(Palette.textSoft)
                        }
                    }
                }
                Spacer()
            }
            Chart {
                // Long stretches when nothing ran, shrunk to a thin slice.
                ForEach(axis.gaps) { gap in
                    RectangleMark(xStart: .value("From", gap.from), xEnd: .value("To", gap.to))
                        .foregroundStyle(Color.white.opacity(hoveredGap == gap ? 0.07 : 0.035))
                        .annotation(position: .overlay, alignment: .top, spacing: 4) {
                            Text(Self.compact(gap.duration)).font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Palette.textFaint).fixedSize()
                        }
                }
                ForEach(timeline.segments) { segment in
                    if let center = rowCenter(segment.task) {
                        RectangleMark(xStart: .value("Start", axis.position(segment.start)), xEnd: .value("End", axis.position(segment.end)),
                                      yStart: .value("Row", center - 0.27), yEnd: .value("Row", center + 0.27))
                            .foregroundStyle(by: .value("Step", PhaseStyle.name(segment.kind)))
                            .cornerRadius(3, style: .continuous)
                            .opacity(hovered == nil || hovered?.id == segment.id ? 1 : 0.45)
                    }
                }
            }
            .chartForegroundStyleScale(domain: PhaseStyle.domain, range: PhaseStyle.range)
            .chartLegend(.hidden)
            .chartYScale(domain: 0...Double(max(labels.count, 1)))
            .chartXScale(domain: 0...max(axis.length, 60))
            .chartYAxis {
                AxisMarks(position: .leading, values: labels.compactMap(rowCenter)) { value in
                    AxisValueLabel {
                        Text(value.as(Double.self).flatMap(task(atRow:)) ?? "")
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.textMuted)
                    }
                }
            }
            .chartXAxis {
                AxisMarks(values: ticks.map { axis.position($0) }) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(Color.white.opacity(0.06))
                    AxisValueLabel {
                        Text(tickLabels.indices.contains(value.index) ? tickLabels[value.index] : "")
                            .font(.system(size: 10.5)).foregroundStyle(Palette.textMuted)
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                guard let plot = proxy.plotFrame else { return }
                                let origin = geo[plot].origin
                                let position: Double? = proxy.value(atX: location.x - origin.x)
                                let row: Double? = proxy.value(atY: location.y - origin.y)
                                let task = row.flatMap(self.task(atRow:))
                                hoveredGap = position.flatMap { position in axis.gaps.first { $0.from <= position && position <= $0.to } }
                                hovered = hoveredGap == nil ? position.flatMap { position in
                                    let when = axis.date(at: position)
                                    return timeline.segments.last { $0.task == task && $0.start <= when && when <= $0.end }
                                } : nil
                            case .ended:
                                hovered = nil
                                hoveredGap = nil
                            }
                        }
                }
            }
            .frame(height: CGFloat(max(labels.count, 1)) * 26 + 34)
            detail.frame(height: 18, alignment: .leading)
        }
        .card(padding: 14)
    }

    /// Clock times, with the day added where it changes (a plan that ran overnight).
    static func tickLabels(_ ticks: [Date]) -> [String] {
        let calendar = Calendar.current
        let spansDays = zip(ticks, ticks.dropFirst()).contains { !calendar.isDate($0, inSameDayAs: $1) }
        return ticks.indices.map { index in
            let time = ticks[index].formatted(.dateTime.hour().minute())
            guard spansDays, index == 0 || !calendar.isDate(ticks[index - 1], inSameDayAs: ticks[index]) else { return time }
            return ticks[index].formatted(.dateTime.weekday(.abbreviated)) + " " + time
        }
    }

    /// "14h", "2h 5m", "40m": for gap labels and the table, where tenths of a second are noise.
    static func compact(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3_600 { return s % 60 == 0 || s >= 600 ? "\(s / 60)m" : "\(s / 60)m \(s % 60)s" }
        let minutes = (s % 3_600) / 60
        return minutes == 0 || s >= 36_000 ? "\(s / 3_600)h" : "\(s / 3_600)h \(minutes)m"
    }

    /// What the pointer is on.
    @ViewBuilder private var detail: some View {
        if let gap = hoveredGap {
            Text("Nothing ran for \(Format.duration(gap.duration)) · \(Self.tickLabels([gap.start])[0])–\(Self.tickLabels([gap.end])[0])"
                 + " · shrunk to fit")
                .font(.system(size: 11.5)).foregroundStyle(Palette.textSoft)
        } else if let segment = hovered {
            HStack(spacing: 6) {
                Text(segment.task).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.accent)
                Text("\(PhaseStyle.name(segment.kind)) · attempt \(segment.attempt) · \(Format.duration(segment.duration))"
                     + " · \(Format.time(segment.start))–\(segment.live ? "now" : Format.time(segment.end))"
                     + (segment.interruption.map { " · cut off (\(Self.interruption($0)))" } ?? ""))
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textSoft)
            }
        } else {
            Text("Point at a bar for its step, attempt and time.").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
        }
    }

    static func interruption(_ kind: TaskAttempt.Interruption) -> String {
        switch kind {
        case .sleep: "the Mac slept"
        case .restart: "Platform restarted"
        case .stall: "the AI went silent"
        case .setup: "setup failed"
        case .conflict: "merged work conflicted"
        }
    }

    // MARK: Table

    private var table: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 0) {
            GridRow {
                ForEach(["Task", "", "Tries", "Agent", "Checks", "Review", "Waited to start", "Waited to merge", "Active"], id: \.self) { title in
                    Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.textMuted)
                }
            }
            .padding(.vertical, 8)
            ForEach(started) { row in
                Divider().overlay(Palette.hairline).gridCellUnsizedAxes(.horizontal)
                GridRow {
                    Button { model.selection = .task(row.id) } label: {
                        Text(row.task).font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Palette.color(for: row.status))
                    }
                    .buttonStyle(.plain).help("Open \(row.task)")
                    Text(row.title).font(.system(size: 12.5)).foregroundStyle(Palette.textSoft).lineLimit(1)
                        .frame(maxWidth: 320, alignment: .leading)
                    Text(row.attempts == 0 ? "—" : "\(row.attempts)"
                         + (row.reviewRounds > 0 ? " (\(row.reviewRounds) review)" : ""))
                    cell(row.phases[.agent])
                    cell(row.phases[.checks].map { $0 + (row.phases[.screenshots] ?? 0) })
                    cell(row.phases[.review])
                    cell(row.waitedToStart)
                    cell(row.waitedToMerge)
                    cell(row.active > 0 ? row.active : nil)
                }
                .font(.system(size: 12)).foregroundStyle(Palette.textSoft).monospacedDigit()
                .padding(.vertical, 7)
            }
        }
        .card(padding: 14)
    }

    @ViewBuilder private var footnotes: some View {
        let waiting = timeline.rows.count - started.count
        VStack(alignment: .leading, spacing: 4) {
            if waiting > 0 {
                Text("\(waiting) task\(waiting == 1 ? " hasn't" : "s haven't") started yet.")
            }
            if timeline.unitemized > 0 {
                Text("Attempts made before Platform recorded each step show as one grey bar.")
            }
            if !timeline.axis.gaps.isEmpty {
                Text("Long stretches when nothing ran are shrunk on the chart and labelled with their length.")
            }
        }
        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
    }

    private func cell(_ seconds: TimeInterval?) -> some View {
        Text(seconds.map(Self.compact) ?? "—").foregroundStyle(seconds == nil ? Palette.textFaint : Palette.textSoft)
    }
}

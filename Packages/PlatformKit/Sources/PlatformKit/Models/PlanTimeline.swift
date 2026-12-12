import Foundation

/// Where a plan's time went, from the steps its task attempts recorded (`TaskAttempt.phases`): what ran when, how
/// much of the time something was running at all, how much ran side by side, and how long work waited to start or
/// to merge.
public struct PlanTimeline: Sendable, Equatable {
    public struct Segment: Sendable, Hashable, Identifiable {
        public enum Kind: Sendable, Hashable {
            case phase(PhaseTiming.Phase)
            /// An attempt from before Platform recorded its steps.
            case attempt
        }

        public var id: String
        public var taskID: UUID
        public var task: String
        public var attempt: Int
        public var kind: Kind
        public var start: Date
        public var end: Date
        /// Still running: `end` is now.
        public var live: Bool
        /// What cut the attempt off, if something did.
        public var interruption: TaskAttempt.Interruption?

        public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
    }

    public struct Row: Sendable, Hashable, Identifiable {
        public var id: UUID
        public var task: String
        public var title: String
        public var status: TaskStatus
        public var attempts: Int
        public var reviewRounds: Int
        public var interruptions: Int
        /// Time each step took, over every attempt.
        public var phases: [PhaseTiming.Phase: TimeInterval]
        /// Time in attempts recorded without steps.
        public var unitemized: TimeInterval
        /// From when it could start (the plan was approved and what it depends on merged) to its first attempt: a lane
        /// or a file another task was changing held it back.
        public var waitedToStart: TimeInterval?
        /// From its last check or review to its merge: an automatic merge waits for the merge before it; otherwise you.
        public var waitedToMerge: TimeInterval?

        public var active: TimeInterval { phases.values.reduce(0, +) + unitemized }
    }

    public var start: Date
    public var end: Date
    public var segments: [Segment]
    public var rows: [Row]
    /// Each step's time summed over every task.
    public var totals: [PhaseTiming.Phase: TimeInterval]
    public var unitemized: TimeInterval
    /// Time anything at all was running.
    public var working: TimeInterval

    public var wall: TimeInterval { max(0, end.timeIntervalSince(start)) }
    /// Time nothing ran: waiting for you, the Mac asleep, Platform closed.
    public var idle: TimeInterval { max(0, wall - working) }
    /// Average number of steps running at once while anything ran.
    public var parallelism: Double {
        working > 0 ? (totals.values.reduce(0, +) + unitemized) / working : 0
    }
    public var interruptions: Int { rows.map(\.interruptions).reduce(0, +) }
    public var reviewRounds: Int { rows.map(\.reviewRounds).reduce(0, +) }
    public var attempts: Int { rows.map(\.attempts).reduce(0, +) }

    public init(plan: ApprovedPlan, tasks: [AgentTask], now: Date = Date()) {
        let mine = tasks.filter { $0.planID == plan.id }
        var segments: [Segment] = []
        var rows: [Row] = []
        var totals: [PhaseTiming.Phase: TimeInterval] = [:]
        var unitemizedTotal: TimeInterval = 0
        let approved = plan.approvedAt ?? mine.compactMap { $0.attempts?.first?.startedAt }.min() ?? now

        for task in mine {
            var row = Row(id: task.id, task: task.definition.id, title: task.definition.title, status: task.status,
                          attempts: task.attempts?.count ?? 0, reviewRounds: 0, interruptions: 0, phases: [:], unitemized: 0)
            let attempts = task.attempts ?? []
            for attempt in attempts {
                if attempt.outcome == .changesRequested { row.reviewRounds += 1 }
                if attempt.interruption != nil { row.interruptions += 1 }
                let phases = attempt.phases ?? []
                for (index, timing) in phases.enumerated() {
                    segments.append(Segment(id: "\(task.id)-\(attempt.number)-\(index)", taskID: task.id, task: task.definition.id,
                                            attempt: attempt.number, kind: .phase(timing.phase), start: timing.startedAt,
                                            end: timing.finishedAt, live: false, interruption: attempt.interruption))
                    row.phases[timing.phase, default: 0] += timing.duration
                    totals[timing.phase, default: 0] += timing.duration
                }
                let running = attempt.outcome == .running && task.status.isActive
                if running {
                    // The step under way now isn't recorded until it ends.
                    let from = phases.map(\.finishedAt).max() ?? attempt.startedAt
                    let phase: PhaseTiming.Phase = task.status == .verifying ? .checks : .agent
                    let segment = Segment(id: "\(task.id)-\(attempt.number)-live", taskID: task.id, task: task.definition.id,
                                          attempt: attempt.number, kind: .phase(phase), start: from, end: max(from, now), live: true,
                                          interruption: nil)
                    segments.append(segment)
                    row.phases[phase, default: 0] += segment.duration
                    totals[phase, default: 0] += segment.duration
                } else if phases.isEmpty {
                    // Recorded before steps were: the whole attempt as one bar.
                    let segment = Segment(id: "\(task.id)-\(attempt.number)", taskID: task.id, task: task.definition.id,
                                          attempt: attempt.number, kind: .attempt, start: attempt.startedAt,
                                          end: attempt.finishedAt ?? attempt.startedAt, live: false, interruption: attempt.interruption)
                    segments.append(segment)
                    row.unitemized += segment.duration
                    unitemizedTotal += segment.duration
                }
            }
            // Waiting to start: from when it could have started to its first attempt.
            if let first = attempts.first?.startedAt {
                let dependencies = Self.dependencies(of: task, in: mine)
                let ready = ([approved] + dependencies.compactMap(\.mergedAt)).max() ?? approved
                row.waitedToStart = max(0, first.timeIntervalSince(ready))
            }
            // Waiting to merge: from the last check or review to the merge.
            if let last = attempts.last, let merge = last.phases?.last(where: { $0.phase == .merge }) {
                let before = last.phases?.filter { $0.phase != .merge && $0.finishedAt <= merge.startedAt }.map(\.finishedAt).max()
                if let before { row.waitedToMerge = max(0, merge.startedAt.timeIntervalSince(before)) }
            }
            rows.append(row)
        }

        segments.sort { ($0.start, $0.task) < ($1.start, $1.task) }
        self.segments = segments
        self.rows = rows
        self.totals = totals
        self.unitemized = unitemizedTotal
        self.start = min(approved, segments.map(\.start).min() ?? approved)
        let active = mine.contains { $0.status.isActive }
        self.end = active ? max(now, segments.map(\.end).max() ?? now) : (segments.map(\.end).max() ?? approved)
        self.working = Self.union(segments.map { ($0.start, $0.end) })
    }

    /// The tasks `task` waits for: its `dependsOn`, or in older plans with none listed, every task before it.
    static func dependencies(of task: AgentTask, in tasks: [AgentTask]) -> [AgentTask] {
        if let ids = task.definition.dependsOn {
            return tasks.filter { ids.contains($0.definition.id) }
        }
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { return [] }
        return Array(tasks[..<index])
    }

    /// Total length of the time covered by any of the intervals.
    static func union(_ intervals: [(Date, Date)]) -> TimeInterval {
        merged(intervals).map { $0.1.timeIntervalSince($0.0) }.reduce(0, +)
    }

    /// The intervals with overlapping and touching ones joined, in order.
    static func merged(_ intervals: [(Date, Date)]) -> [(Date, Date)] {
        let sorted = intervals.filter { $0.1 > $0.0 }.sorted { $0.0 < $1.0 }
        var merged: [(Date, Date)] = []
        for interval in sorted {
            if let open = merged.last, interval.0 <= open.1 {
                merged[merged.count - 1].1 = max(open.1, interval.1)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    /// The time axis to draw this timeline on, with the long stretches when nothing ran shrunk.
    public var axis: Axis { Axis(start: start, end: end, busy: segments.map { ($0.start, $0.end) }) }
}

extension PlanTimeline {
    /// A time axis that shrinks the long stretches when nothing ran (a night, a closed lid, a weekend), so a plan that
    /// spanned days still shows its work at a readable scale. Each such gap takes a thin slice of the axis instead of
    /// its length. Positions are seconds along the axis.
    public struct Axis: Sendable, Equatable {
        public struct Gap: Sendable, Equatable, Identifiable {
            public var start: Date
            public var end: Date
            /// Where the gap's slice sits on the axis.
            public var from: Double
            public var to: Double

            public var id: Date { start }
            public var duration: TimeInterval { end.timeIntervalSince(start) }
            var width: Double { to - from }
        }

        public var start: Date
        public var end: Date
        public var gaps: [Gap]
        public var length: Double

        /// - Parameter threshold: idle stretches at least this long are shrunk (and only when that makes them shorter).
        public init(start: Date, end: Date, busy: [(Date, Date)], collapsingGapsLongerThan threshold: TimeInterval = 15 * 60) {
            let end = max(start, end)
            var idle: [(Date, Date)] = []
            var cursor = start
            for interval in PlanTimeline.merged(busy) {
                let from = max(interval.0, start), to = min(interval.1, end)
                guard to > from else { continue }
                if from > cursor { idle.append((cursor, from)) }
                cursor = max(cursor, to)
            }
            if end > cursor { idle.append((cursor, end)) }

            let wall = end.timeIntervalSince(start)
            let candidates = idle.filter { $0.1.timeIntervalSince($0.0) >= threshold }
            let kept = wall - candidates.map { $0.1.timeIntervalSince($0.0) }.reduce(0, +)
            // A slice about a twentieth of the work shown, so it reads as a break rather than as time.
            let width = max(60, kept * 0.05)
            var gaps: [Gap] = []
            var shift: TimeInterval = 0
            for (from, to) in candidates where to.timeIntervalSince(from) > width * 2 {
                let position = from.timeIntervalSince(start) - shift
                gaps.append(Gap(start: from, end: to, from: position, to: position + width))
                shift += to.timeIntervalSince(from) - width
            }
            self.start = start
            self.end = end
            self.gaps = gaps
            self.length = wall - shift
        }

        /// Where `date` falls on the axis.
        public func position(_ date: Date) -> Double {
            var shift: TimeInterval = 0
            for gap in gaps {
                if date <= gap.start { break }
                if date < gap.end { return gap.from + date.timeIntervalSince(gap.start) / gap.duration * gap.width }
                shift += gap.duration - gap.width
            }
            return date.timeIntervalSince(start) - shift
        }

        /// The time at a position on the axis.
        public func date(at position: Double) -> Date {
            var shift: TimeInterval = 0
            for gap in gaps {
                if position <= gap.from { break }
                if position < gap.to { return gap.start.addingTimeInterval((position - gap.from) / gap.width * gap.duration) }
                shift += gap.duration - gap.width
            }
            return start.addingTimeInterval(position + shift)
        }

        /// The stretches drawn at full scale, between the gaps.
        public var stretches: [(Date, Date)] {
            var stretches: [(Date, Date)] = []
            var cursor = start
            for gap in gaps {
                stretches.append((cursor, gap.start))
                cursor = gap.end
            }
            stretches.append((cursor, end))
            return stretches.filter { $0.1 > $0.0 }
        }

        /// Round clock times worth labelling, about `count` across the axis and never crowded: each stretch gets its
        /// round times (or, too short for one, its start), and a tick too close to the one before is dropped.
        public func ticks(count: Int = 6, timeZone: TimeZone = .current) -> [Date] {
            let count = Double(max(count, 1))
            let shown = length - gaps.map(\.width).reduce(0, +)
            let steps: [TimeInterval] = [1, 2, 5, 10, 15, 30, 60, 120, 180, 360, 720, 1_440].map { $0 * 60 }
            let step = steps.first { shown / $0 <= count } ?? steps[steps.count - 1]
            let spacing = length / count * 0.6
            var ticks: [Date] = []
            func add(_ date: Date) {
                if let last = ticks.last, position(date) - position(last) < spacing { return }
                ticks.append(date)
            }
            for (from, to) in stretches {
                let offset = TimeInterval(timeZone.secondsFromGMT(for: from))
                var time = ((from.timeIntervalSince1970 + offset) / step).rounded(.up) * step - offset
                let before = ticks.count
                while time <= to.timeIntervalSince1970 {
                    add(Date(timeIntervalSince1970: time))
                    time += step
                }
                if ticks.count == before { add(from) }
            }
            return ticks
        }
    }
}

import Foundation

// MARK: - Subscription quota

/// One usage window of a subscription (Claude's 5-hour and weekly limits, Codex's primary and secondary).
public struct QuotaWindow: Codable, Sendable, Hashable {
    /// "five_hour", "seven_day", or a CLI's own name.
    public var name: String
    /// 0…1 of the window used.
    public var utilization: Double
    public var resetsAt: Date?

    public init(name: String, utilization: Double, resetsAt: Date? = nil) {
        self.name = name
        self.utilization = utilization
        self.resetsAt = resetsAt
    }

    public var label: String {
        switch name {
        case "five_hour": "5-hour"
        case "seven_day": "weekly"
        default: name.replacingOccurrences(of: "_", with: " ")
        }
    }

    public func isLive(at now: Date) -> Bool { resetsAt.map { $0 > now } ?? true }
}

/// What an AI's subscription has left, as last reported.
public struct ProviderQuota: Codable, Sendable, Hashable {
    public var provider: AgentProvider
    public var windows: [QuotaWindow]
    /// The CLI said the limit was reached; nothing should be sent to it before this.
    public var limitedUntil: Date?
    public var observedAt: Date
    /// Where the numbers came from, for the UI ("Claude Code", "your last Codex session").
    public var source: String

    public init(provider: AgentProvider, windows: [QuotaWindow] = [], limitedUntil: Date? = nil,
                observedAt: Date = Date(), source: String) {
        self.provider = provider
        self.windows = windows
        self.limitedUntil = limitedUntil
        self.observedAt = observedAt
        self.source = source
    }

    public func isLimited(at now: Date = Date()) -> Bool { limitedUntil.map { $0 > now } ?? false }

    /// The fullest window that hasn't reset yet.
    public func tightest(at now: Date = Date()) -> QuotaWindow? {
        windows.filter { $0.isLive(at: now) }.max { $0.utilization < $1.utilization }
    }

    /// 0…1: how close this AI is to being cut off. 1 when it is.
    public func pressure(at now: Date = Date()) -> Double {
        if isLimited(at: now) { return 1 }
        return min(1, max(0, tightest(at: now)?.utilization ?? 0))
    }

    /// "5-hour 55% · weekly 28%", or "limit reached until 3:20 AM".
    public func summary(at now: Date = Date()) -> String {
        if let until = limitedUntil, until > now {
            return "limit reached until \(until.formatted(date: .omitted, time: .shortened))"
        }
        let live = windows.filter { $0.isLive(at: now) }
        guard !live.isEmpty else { return "no limits reported" }
        return live.map { "\($0.label) \(Int(($0.utilization * 100).rounded()))%" }.joined(separator: " · ")
    }
}

public extension ProviderQuota {
    /// How much of each window went by since `earlier` (window name -> share, 0...1): windows read both times that
    /// hadn't reset in between. Nil unless this reading was taken after `since` (a fresh one, not the same one again),
    /// `earlier` at most half an hour before it (an older one would count other use too), and neither is a refusal.
    func used(since earlier: ProviderQuota?, after since: Date, at now: Date = Date()) -> [String: Double]? {
        guard let earlier, observedAt > since, since.timeIntervalSince(earlier.observedAt) <= 30 * 60,
              !isLimited(at: now), !earlier.isLimited(at: earlier.observedAt) else { return nil }
        var used: [String: Double] = [:]
        for window in windows {
            guard let before = earlier.windows.first(where: { $0.name == window.name }) else { continue }
            switch (before.resetsAt, window.resetsAt) {
            case let (earlierReset?, laterReset?) where abs(earlierReset.timeIntervalSince(laterReset)) < 120: break
            case (nil, nil): break
            default: continue   // the window reset in between: its numbers aren't comparable
            }
            used[window.name] = (max(0, window.utilization - before.utilization) * 1_000).rounded() / 1_000
        }
        return used.isEmpty ? nil : used
    }

    /// 0...1+: how full the fullest window would be after one more task that takes `use` of each window (1 at the limit).
    func projected(adding use: [String: Double], at now: Date = Date()) -> Double {
        if isLimited(at: now) { return 1 }
        return windows.filter { $0.isLive(at: now) }.map { $0.utilization + (use[$0.name] ?? 0) }.max() ?? 0
    }

    /// How long a window whose reset time wasn't reported is trusted after it was read.
    static let unknownResetLifetime: TimeInterval = 5 * 3_600

    /// What is still true of this reading after Platform relaunches: a limit that hasn't lifted, and windows that
    /// haven't reset (one without a reported reset time for five hours at most). Nil when nothing is left.
    func carriedOver(at now: Date = Date()) -> ProviderQuota? {
        var kept = self
        kept.windows = windows.filter { window in
            if let resets = window.resetsAt { return resets > now }
            return now.timeIntervalSince(observedAt) < Self.unknownResetLifetime
        }
        if let until = limitedUntil, until <= now { kept.limitedUntil = nil }
        return kept.windows.isEmpty && kept.limitedUntil == nil ? nil : kept
    }
}

/// Spending each subscription where it lasts. Nothing here lowers a model or an effort: work only moves to
/// the route's other AI when the first is about to run out, so a plan keeps going instead of failing.
public enum QuotaPolicy {
    /// At this share of any window, new tasks go to the route's fallback AI.
    public static let divertAt = 0.9
    /// Reviews, checks and consultations prefer another AI from here on.
    public static let spareAt = 0.75

    /// The reason work moves away from `quota`'s AI, or nil when it can stay (`startReason` without a measured task).
    public static func divertReason(_ quota: ProviderQuota?, to other: ProviderQuota?, otherName: String,
                                    now: Date = Date()) -> String? {
        startReason(quota, typical: [:], to: other, otherTypical: [:], otherName: otherName, now: now)
    }

    /// Why a task starts on another AI than `quota`'s, or nil when it stays. It moves when its AI is at its usage limit
    /// and the other isn't (the run would only be refused), or, unless `onlyAtLimit`, when its fullest window would pass
    /// `divertAt` before the task is done (used now, plus what a task here typically takes: `typical`) and the other's
    /// wouldn't. What is left under `divertAt` stays for reviews. Nothing is lowered: only who runs it changes.
    public static func startReason(_ quota: ProviderQuota?, typical: [String: Double], to other: ProviderQuota?,
                                   otherTypical: [String: Double], otherName: String, onlyAtLimit: Bool = false,
                                   now: Date = Date()) -> String? {
        guard let quota else { return nil }
        let name = quota.provider.displayName
        if let until = quota.limitedUntil, until > now {
            if other?.isLimited(at: now) == true { return nil }   // both refuse: wait for the first reset instead
            return "\(name) reached its usage limit (until \(until.formatted(date: .omitted, time: .shortened))); \(otherName) takes it."
        }
        guard !onlyAtLimit, quota.projected(adding: typical, at: now) >= divertAt else { return nil }
        if let other, other.projected(adding: otherTypical, at: now) >= divertAt { return nil }   // both are tight: nothing to gain
        let live = quota.windows.filter { $0.isLive(at: now) }
        guard let window = live.max(by: { $0.utilization + (typical[$0.name] ?? 0) < $1.utilization + (typical[$1.name] ?? 0) })
        else { return nil }
        let percent = { (share: Double) in "\(Int((share * 100).rounded()))%" }
        let reset = window.resetsAt.map { ", resets \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
        if window.utilization < divertAt, let share = typical[window.name], share > 0 {
            return "\(name)'s \(window.label) limit is \(percent(window.utilization)) used\(reset), and a task here takes about "
                + "\(percent(max(share, 0.01))) of it; \(otherName) takes it so it isn't cut off partway."
        }
        return "\(name)'s \(window.label) limit is \(percent(window.utilization)) used\(reset); \(otherName) takes it so the plan doesn't stall."
    }

    /// What a task here typically takes of each window: the median of the measured attempts (`TaskAttempt.quotaUsed`,
    /// newest first), for each window measured at least twice.
    public static func typicalUse(_ samples: [[String: Double]], newest: Int = 9) -> [String: Double] {
        var byWindow: [String: [Double]] = [:]
        for sample in samples.prefix(newest) {
            for (window, share) in sample { byWindow[window, default: []].append(share) }
        }
        return byWindow.compactMapValues { shares in
            guard shares.count >= 2 else { return nil }
            let sorted = shares.sorted()
            let middle = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        }
    }

    private static let limitPatterns = [
        "usage limit", "rate limit", "limit reached", "hit your limit", "hit your usage limit",
        "usage_limit_reached", "rate_limit_exceeded", "quota exceeded", "insufficient_quota", "out of usage credits",
    ]
    /// Claude Code names the window: "You've hit your 5-hour limit", "hit your weekly limit", "hit your Opus limit".
    private static let namedLimit = #"hit your [a-z0-9 -]{0,24}limit"#

    /// When a CLI's error says its subscription limit was hit: when to try it again. Nil when it isn't a limit.
    /// A clock time without a time zone of its own ("try again at 9:33 PM") is read in `timeZone`.
    public static func limitHit(in text: String?, now: Date = Date(), timeZone: TimeZone = .current) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        let lower = text.lowercased()
        guard limitPatterns.contains(where: { lower.contains($0) })
            || lower.range(of: namedLimit, options: .regularExpression) != nil else { return nil }
        // Claude Code: "Claude AI usage limit reached|1796290200".
        if let match = lower.range(of: #"\|(\d{10})"#, options: .regularExpression) {
            let digits = lower[match].dropFirst()
            if let epoch = TimeInterval(digits) {
                let date = Date(timeIntervalSince1970: epoch)
                if date > now { return date }
            }
        }
        // Codex: "try again in 2 days 3 hours 5 minutes"; "resets in 3 days".
        if let range = lower.range(of: #"(?:try again|resets) in [^.\n·]*"#, options: .regularExpression) {
            let phrase = String(lower[range])
            var seconds: TimeInterval = 0
            for (unit, scale) in [("day", 86_400.0), ("hour", 3_600.0), ("minute", 60.0), ("second", 1.0)] {
                if let r = phrase.range(of: #"(\d+)\s*"# + unit, options: .regularExpression),
                   let value = Double(phrase[r].prefix { $0.isNumber }) {
                    seconds += value * scale
                }
            }
            if seconds > 0 { return now.addingTimeInterval(seconds) }
        }
        // A clock time: Claude Code "resets 9:10pm (America/New_York)", Codex "try again at 9:33 PM".
        if let at = clockTime(in: text, now: now, timeZone: timeZone) { return at }
        return now.addingTimeInterval(30 * 60)   // unknown reset: look again in half an hour
    }

    /// The next moment after `now` that the limit message's clock time comes round, in the time zone the message
    /// names ("America/New_York", "UTC", "EST") or else `timeZone`. Inside the named minute, the end of that minute
    /// (the message is precise to the minute). Nil without a clock time (an hour needs its minutes or am/pm).
    static func clockTime(in text: String, now: Date, timeZone: TimeZone) -> Date? {
        let pattern = #"(?:resets(?: at)?|reset at|try again at)\s+(\d{1,2})(?::(\d{2}))?\s*([ap]\.?\s?m\.?)?"#
            + #"(?:\s*\(?\b([A-Za-z_]+(?:/[A-Za-z0-9_+-]+){1,2}|UTC|GMT|[A-Z]{3,4})\b\)?)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let string = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: string.length)) else { return nil }
        func group(_ index: Int) -> String? {
            let range = match.range(at: index)
            return range.location == NSNotFound ? nil : string.substring(with: range)
        }
        guard var hour = group(1).flatMap({ Int($0) }), group(2) != nil || group(3) != nil else { return nil }
        let minute = group(2).flatMap { Int($0) } ?? 0
        if let half = group(3)?.lowercased() {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (half.hasPrefix("p") ? 12 : 0)
        }
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = group(4).flatMap { TimeZone(identifier: $0) ?? TimeZone(abbreviation: $0) } ?? timeZone
        guard let start = calendar.nextDate(after: now.addingTimeInterval(-60), matching: DateComponents(hour: hour, minute: minute, second: 0),
                                            matchingPolicy: .nextTime) else { return nil }
        return start > now ? start : start.addingTimeInterval(60)
    }
}

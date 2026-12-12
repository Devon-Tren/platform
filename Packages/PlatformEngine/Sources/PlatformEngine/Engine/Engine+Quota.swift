import Foundation
import PlatformKit

/// Subscription quota: what each AI has left, read from the CLIs themselves, so work goes where it can
/// finish. Nothing here lowers a model or an effort; it only moves work off an AI that is about to be
/// cut off, and keeps a limit hit from costing a task one of its retries.
extension Engine {
    /// Every agent run goes through here, so each one's quota report is kept.
    func runAgent(_ request: AgentRunRequest, onEvent: @escaping @Sendable (AgentEvent) async -> Void) async -> AgentResult {
        var request = request
        // Chats and planning may search the web unless it's turned off (Settings → Agents).
        if agentSettings.effectiveCapabilities.searchWeb, RunCapabilities.mayResearch(request.role) {
            request.capabilities.webResearch = true
        }
        // Workers and planners may split their work among helpers of their own (Claude Code's Task tool).
        if agentSettings.effectiveCapabilities.useHelpers, RunCapabilities.mayUseHelpers(request.role) {
            request.capabilities.helpers = true
        }
        let result = await AgentRunner.run(request, onEvent: onEvent)
        observeQuota(result, provider: request.adapter.provider)
        return result
    }

    func observeQuota(_ result: AgentResult, provider: AgentProvider, now: Date = Date()) {
        var changed = false
        if var reported = result.quota {
            reported.provider = provider
            if reported.limitedUntil == nil, let old = quotas[provider]?.limitedUntil, old > now, result.outcome != .success {
                reported.limitedUntil = old
            }
            quotas[provider] = reported
            changed = true
        }
        // The error's wording only when the CLI didn't report the refusal itself: its own reset time is exact.
        if result.outcome == .error, result.quota?.isLimited(at: now) != true, let until = QuotaPolicy.limitHit(in: result.error, now: now) {
            var quota = quotas[provider] ?? ProviderQuota(provider: provider, source: provider.displayName)
            quota.limitedUntil = max(until, quota.limitedUntil ?? until)
            quota.observedAt = now
            quotas[provider] = quota
            changed = true
        } else if result.outcome == .success, quotas[provider]?.limitedUntil != nil {
            quotas[provider]?.limitedUntil = nil   // it ran, so the limit is over
            changed = true
        }
        if changed {
            saveQuotas()
            publishQuotas()
        }
    }

    private var quotasURL: URL { supportDirectory.appendingPathComponent("quotas.json") }

    /// The last readings survive a relaunch, so a limit that was hit (or nearly) still steers new work.
    func loadQuotas(now: Date = Date()) {
        guard quotas.isEmpty, let saved = (try? AtomicJSON.read([ProviderQuota].self, from: quotasURL)) ?? nil else { return }
        for reading in saved {
            if let kept = reading.carriedOver(at: now) { quotas[kept.provider] = kept }
        }
    }

    func saveQuotas() {
        try? AtomicJSON.write(quotas.values.sorted { $0.provider.rawValue < $1.provider.rawValue }, to: quotasURL)
    }

    /// True when `result` failed because its AI's subscription limit was reached: the CLI refused the run (Claude Code's
    /// `rate_limit_event` says "rejected") or its error says so.
    func hitQuotaLimit(_ result: AgentResult, now: Date = Date()) -> Bool {
        guard result.outcome == .error else { return false }
        return result.quota?.isLimited(at: now) == true || QuotaPolicy.limitHit(in: result.error, now: now) != nil
    }

    /// When `provider`'s usage limit lifts; nil when it isn't at one.
    func limitEnds(_ provider: AgentProvider, now: Date = Date()) -> Date? {
        guard let until = quota(provider, now: now)?.limitedUntil, until > now else { return nil }
        return until
    }

    /// Every AI that can take work is at its usage limit: the one back first, and when. Nil while any has room.
    func everyAILimited(now: Date = Date()) -> (provider: AgentProvider, until: Date)? {
        var soonest: (provider: AgentProvider, until: Date)?
        for provider in status.agents.filter({ $0.available && $0.hasAdapter }).map(\.provider) {
            guard let until = limitEnds(provider, now: now) else { return nil }
            if soonest.map({ until < $0.until }) ?? true { soonest = (provider, until) }
        }
        return soonest
    }

    /// You retried: a limit you may have lifted since (more credits, another plan) is tried again, not waited out.
    func forgetUsageLimits() {
        let limited = quotas.keys.filter { quotas[$0]?.limitedUntil != nil }
        guard !limited.isEmpty else { return }
        for provider in limited { quotas[provider]?.limitedUntil = nil }
        saveQuotas()
        publishQuotas()
    }

    /// "9:10 PM", or "Sun 2:00 PM" when it isn't today.
    static func clock(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    func quota(_ provider: AgentProvider, now: Date = Date()) -> ProviderQuota? {
        if provider == .codex, quotas[.codex]?.windows.isEmpty ?? true, let read = codexSessionQuota(now: now) {
            var merged = read
            merged.limitedUntil = quotas[.codex]?.limitedUntil
            return merged
        }
        return quotas[provider]
    }

    func pressure(_ provider: AgentProvider, now: Date = Date()) -> Double {
        quota(provider, now: now)?.pressure(at: now) ?? 0
    }

    /// Out of quota right now, while some other AI can still take work.
    func isQuotaBlocked(_ provider: AgentProvider, now: Date = Date()) -> Bool {
        guard quota(provider, now: now)?.isLimited(at: now) == true else { return false }
        return status.agents.contains { $0.provider != provider && $0.available && $0.hasAdapter
            && quota($0.provider, now: now)?.isLimited(at: now) != true }
    }

    func currentQuotas(now: Date = Date()) -> [ProviderQuota] {
        status.agents.filter { $0.available && $0.hasAdapter }.map(\.provider).compactMap { quota($0, now: now) }
    }

    func publishQuotas(now: Date = Date()) {
        status.quotas = currentQuotas(now: now)
        emit(.statusUpdated(status))
    }

    /// Codex reports its limits only in the session files of its interactive runs (Platform's own runs are
    /// ephemeral). The newest one is read if it is recent; the windows are shared by every Codex run.
    func codexSessionQuota(now: Date = Date()) -> ProviderQuota? {
        if let cached = codexQuotaCache, now.timeIntervalSince(cached.readAt) < 60 { return cached.quota }
        let quota = CodexQuotaReader.latest(home: NSHomeDirectory(), now: now)
        codexQuotaCache = (now, quota)
        return quota
    }
}

enum CodexQuotaReader {
    /// The last `rate_limits` of the newest Codex session file modified in the last 12 hours.
    static func latest(home: String, now: Date = Date(), maxAge: TimeInterval = 12 * 3_600) -> ProviderQuota? {
        let root = URL(fileURLWithPath: home).appendingPathComponent(".codex/sessions")
        guard let file = newestSession(in: root, notBefore: now.addingTimeInterval(-maxAge)) else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: file.url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
        guard let data = try? handle.readToEnd(), let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
            if let quota = parse(line: String(line), observedAt: file.modified, now: now) { return quota }
        }
        return nil
    }

    static func parse(line: String, observedAt: Date, now: Date) -> ProviderQuota? {
        guard let object = JSONText.object(line), let limits = findRateLimits(object) else { return nil }
        if let id = limits["limit_id"] as? String, id != "codex" { return nil }
        var windows: [QuotaWindow] = []
        for key in ["primary", "secondary"] {
            guard let window = limits[key] as? [String: Any], let used = JSONText.double(window["used_percent"]) else { continue }
            let minutes = JSONText.int(window["window_minutes"]) ?? 0
            let name = minutes == 300 ? "five_hour" : minutes == 10_080 ? "seven_day" : "\(minutes / 60)-hour"
            let resets = JSONText.int(window["resets_at"]).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            windows.append(QuotaWindow(name: name, utilization: used / 100, resetsAt: resets))
        }
        guard !windows.isEmpty else { return nil }
        return ProviderQuota(provider: .codex, windows: windows, observedAt: observedAt,
                             source: "your last Codex session (\(observedAt.formatted(date: .omitted, time: .shortened)))")
    }

    private static func findRateLimits(_ value: Any) -> [String: Any]? {
        if let object = value as? [String: Any] {
            if let limits = object["rate_limits"] as? [String: Any] { return limits }
            for child in object.values { if let found = findRateLimits(child) { return found } }
        }
        return nil
    }

    private static func newestSession(in root: URL, notBefore: Date) -> (url: URL, modified: Date)? {
        let manager = FileManager.default
        // sessions/YYYY/MM/DD/rollout-*.jsonl: walk the newest days first.
        func children(_ url: URL) -> [URL] {
            ((try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
        }
        var best: (URL, Date)?
        for year in children(root).prefix(2) {
            for month in children(year).prefix(2) {
                for day in children(month).prefix(3) {
                    for file in children(day) where file.pathExtension == "jsonl" {
                        guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                              modified >= notBefore else { continue }
                        if best == nil || modified > best!.1 { best = (file, modified) }
                    }
                    if best != nil { return best }
                }
            }
        }
        return best
    }
}

import Foundation

/// Notices when a queue (the main thread, in the app) stops answering: every `interval` it sends the queue an empty
/// block and times how long the block waits. A wait of `threshold` or more is a hang, reported when the queue answers
/// again; one still waiting after `frozenAfter` is reported as frozen right away (a run that ends then was most likely
/// force-quit). Time is measured on the clock that stops while the Mac sleeps, so sleep is never a hang. Two loose
/// wakeups a second by default: it runs all day from the menu bar.
public final class HangWatchdog: @unchecked Sendable {
    private let watched: DispatchQueue
    private let interval: DispatchTimeInterval
    private let threshold: TimeInterval
    private let frozenAfter: TimeInterval
    private let onHang: @Sendable (Diagnostics.Hang) -> Void
    private let onFrozen: @Sendable (Date?) -> Void
    /// Everything below is only touched on this queue.
    private let queue = DispatchQueue(label: "dev.platform.hang-watchdog", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var outstanding: (sent: UInt64, at: Date)?
    private var frozen = false

    public init(watching watched: DispatchQueue = .main, interval: DispatchTimeInterval = .milliseconds(500),
                threshold: TimeInterval = 1, frozenAfter: TimeInterval = 5,
                onHang: @escaping @Sendable (Diagnostics.Hang) -> Void, onFrozen: @escaping @Sendable (Date?) -> Void = { _ in }) {
        self.watched = watched
        self.interval = interval
        self.threshold = threshold
        self.frozenAfter = frozenAfter
        self.onHang = onHang
        self.onFrozen = onFrozen
    }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        if let outstanding {
            let waited = Double(now &- outstanding.sent) / 1e9
            if !frozen, waited >= frozenAfter {
                frozen = true
                onFrozen(outstanding.at)
            }
            return
        }
        let sent = (sent: now, at: Date())
        outstanding = sent
        watched.async { [weak self] in
            let answered = DispatchTime.now().uptimeNanoseconds
            guard let self else { return }
            self.queue.async { self.answered(sent: sent, at: answered) }
        }
    }

    private func answered(sent: (sent: UInt64, at: Date), at answered: UInt64) {
        outstanding = nil
        let waited = Double(answered &- sent.sent) / 1e9
        if frozen {
            frozen = false
            onFrozen(nil)
        }
        if waited >= threshold { onHang(Diagnostics.Hang(at: sent.at, duration: waited)) }
    }
}

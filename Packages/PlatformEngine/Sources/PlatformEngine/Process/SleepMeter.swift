import Foundation

/// How long the Mac slept since the meter was made: the wall time `SuspendingClock` didn't see, because it stops while
/// the Mac sleeps and `ContinuousClock` doesn't. A run the Mac's sleep cut off (a closed lid, a dark wake with no
/// network) isn't the work's fault, so Platform runs it again instead of counting it as a failed try.
public struct SleepMeter: Sendable {
    private let continuous: ContinuousClock.Instant
    private let suspending: SuspendingClock.Instant
    private let pretended: Duration?

    /// `pretending`: tests only, the sleep to report instead of measuring it.
    public init(pretending: Duration? = nil) {
        continuous = ContinuousClock.now
        suspending = SuspendingClock.now
        pretended = pretending
    }

    /// Asleep since the meter was made.
    public var asleep: Duration {
        pretended ?? max(.zero, (ContinuousClock.now - continuous) - (SuspendingClock.now - suspending))
    }

    /// Enough sleep to have cut a run off: shorter naps (a display dimming, a moment's idle) don't count.
    public static let threshold: Duration = .seconds(30)

    public var slept: Bool { asleep >= Self.threshold }

    /// "12 minutes", "a minute", "40 seconds".
    public static func describe(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        if seconds < 60 { return "\(seconds) seconds" }
        let minutes = (seconds + 30) / 60
        return minutes == 1 ? "a minute" : "\(minutes) minutes"
    }
}

import Foundation
import os
import PlatformKit

/// Platform's own logs (Console.app or `log stream --predicate 'subsystem == "dev.platform.mac"'`) and signposts
/// (Instruments → Points of Interest). Task labels, phases, durations and outcomes are public; paths, commands and
/// error text are private (redacted unless a debugger or a configuration profile reveals them). Prompts, file contents
/// and the environment are never logged.
enum Log {
    static let subsystem = "dev.platform.mac"
    static let engine = Logger(subsystem: subsystem, category: "engine")
    static let scheduler = Logger(subsystem: subsystem, category: "scheduler")
    static let tasks = Logger(subsystem: subsystem, category: "tasks")
    static let agents = Logger(subsystem: subsystem, category: "agents")
    static let durability = Logger(subsystem: subsystem, category: "durability")
    static let merge = Logger(subsystem: subsystem, category: "merge")
    /// The app's own health: unexpected exits, hangs, diagnostic reports.
    static let app = Logger(subsystem: subsystem, category: "app")
    static let remote = Logger(subsystem: subsystem, category: "remote")
    static let signposter = OSSignposter(subsystem: subsystem, category: .pointsOfInterest)
}

/// A task step being timed: a signpost interval in Instruments, a log line when it ends, and a `PhaseTiming` on the
/// task's current attempt in the ledger (the plan timeline).
struct PhaseClock: Sendable {
    let phase: PhaseTiming.Phase
    let label: String
    let startedAt: Date
    let interval: OSSignpostIntervalState

    static func start(_ phase: PhaseTiming.Phase, label: String) -> PhaseClock {
        let id = Log.signposter.makeSignpostID()
        // Signpost names must be static strings.
        let interval = switch phase {
        case .setup: Log.signposter.beginInterval("setup", id: id, "\(label, privacy: .public)")
        case .agent: Log.signposter.beginInterval("agent", id: id, "\(label, privacy: .public)")
        case .checks: Log.signposter.beginInterval("checks", id: id, "\(label, privacy: .public)")
        case .screenshots: Log.signposter.beginInterval("screenshots", id: id, "\(label, privacy: .public)")
        case .review: Log.signposter.beginInterval("review", id: id, "\(label, privacy: .public)")
        case .merge: Log.signposter.beginInterval("merge", id: id, "\(label, privacy: .public)")
        }
        Log.tasks.info("\(label, privacy: .public) \(phase.rawValue, privacy: .public) started")
        return PhaseClock(phase: phase, label: label, startedAt: Date(), interval: interval)
    }

    func end() -> PhaseTiming {
        switch phase {
        case .setup: Log.signposter.endInterval("setup", interval)
        case .agent: Log.signposter.endInterval("agent", interval)
        case .checks: Log.signposter.endInterval("checks", interval)
        case .screenshots: Log.signposter.endInterval("screenshots", interval)
        case .review: Log.signposter.endInterval("review", interval)
        case .merge: Log.signposter.endInterval("merge", interval)
        }
        let timing = PhaseTiming(phase: phase, startedAt: startedAt, finishedAt: Date())
        Log.tasks.info("\(label, privacy: .public) \(phase.rawValue, privacy: .public) took \(timing.duration, format: .fixed(precision: 1), privacy: .public)s")
        return timing
    }
}

extension Engine {
    /// Times `body` as one step of the task's current attempt.
    func timed<T>(_ taskID: UUID, _ phase: PhaseTiming.Phase, label: String, _ body: () async -> T) async -> T {
        let clock = PhaseClock.start(phase, label: label)
        let value = await body()
        await recordPhase(taskID, clock.end())
        return value
    }

    /// Times `body` as one step of the task's current attempt, whether it returns or throws.
    func timedThrowing<T>(_ taskID: UUID, _ phase: PhaseTiming.Phase, label: String, _ body: () async throws -> T) async throws -> T {
        let clock = PhaseClock.start(phase, label: label)
        do {
            let value = try await body()
            await recordPhase(taskID, clock.end())
            return value
        } catch {
            await recordPhase(taskID, clock.end())
            throw error
        }
    }

    /// Adds a finished step to the task's latest attempt (even after the attempt itself finished: a merge comes later).
    func recordPhase(_ taskID: UUID, _ timing: PhaseTiming) async {
        _ = try? await updateLedger { ledger in
            try ledger.updateTask(taskID) { task in
                guard var attempts = task.attempts, !attempts.isEmpty else { return }
                attempts[attempts.count - 1].phases = (attempts[attempts.count - 1].phases ?? []) + [timing]
                task.attempts = attempts
            }
        }
    }
}

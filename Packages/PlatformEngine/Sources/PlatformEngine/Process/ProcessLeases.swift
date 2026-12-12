import Darwin
import Foundation
import os

/// The long-running processes this copy of Platform started (agents, setup and verification commands, terminals),
/// kept in a file while they run, so that after Platform crashes or is killed, the next launch stops what it left
/// behind before it resumes the work: an agent that outlived its Platform would otherwise keep editing a worktree the
/// resumed task is using.
///
/// Every process is a group leader (`Subprocess` spawns with SETSID), and a lease names it by pid *and* start time, so
/// a recycled pid is never signalled: a group is stopped only when its leader is the very process that was started,
/// or when the leader is gone but its group still exists (a pid can't be reused while it names a living group).
/// Each Platform process writes its own file, and a file is only acted on once the Platform that wrote it has exited,
/// so two copies running side by side (a debug build beside the installed app) never touch each other's processes.
public final class ProcessLeases: Sendable {
    public static let shared = ProcessLeases()

    struct Identity: Codable, Hashable, Sendable {
        var pid: Int32
        /// Start time in microseconds since 1970, from the kernel.
        var started: Int64
    }

    struct Record: Codable, Sendable {
        var owner: Identity
        var processes: [Identity]
    }

    private struct State {
        var file: URL?
        var owner: Identity?
        var processes: [Int32: Identity] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// Stops what earlier, exited copies of Platform left running in `folder`, then records this copy's processes
    /// there. Returns how many leftover process groups were stopped.
    @discardableResult
    public func start(in folder: URL) async -> Int {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stopped = await Self.reap(folder: folder)
        let me = getpid()
        guard let owner = Self.identity(of: me) else { return stopped }
        state.withLock { state in
            state.owner = owner
            state.file = folder.appendingPathComponent("\(owner.pid)-\(owner.started).json")
        }
        save()
        return stopped
    }

    /// A process `Subprocess` started with `leased: true`.
    func add(_ pid: pid_t) {
        guard let identity = Self.identity(of: pid) else { return }
        let recording = state.withLock { state -> Bool in
            guard state.file != nil else { return false }
            state.processes[pid] = identity
            return true
        }
        if recording { save() }
    }

    func remove(_ pid: pid_t) {
        let removed = state.withLock { state in state.processes.removeValue(forKey: pid) != nil }
        if removed { save() }
    }

    private func save() {
        let (file, record) = state.withLock { state -> (URL?, Record?) in
            guard let file = state.file, let owner = state.owner else { return (nil, nil) }
            return (file, Record(owner: owner, processes: state.processes.values.sorted { $0.pid < $1.pid }))
        }
        guard let file, let record, let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Platform is quitting: stops every process it still runs (a chat's or a review's agent, a command), so nothing
    /// it started outlives it. Waits up to `grace` for them to exit before killing them.
    public func stopAll(grace: Duration = .seconds(3)) async {
        let groups = state.withLock { state in state.processes.values.filter(Self.isLeftover).map(\.pid) }
        await Self.stop(groups, grace: grace)
        state.withLock { $0.processes = [:] }
        save()
    }

    // MARK: - Reaping

    /// Stops the process groups listed by every lease file whose Platform has exited, and removes those files.
    static func reap(folder: URL, grace: Duration = .seconds(3)) async -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return 0 }
        var groups: [pid_t] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(Record.self, from: data) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            if identity(of: record.owner.pid) == record.owner { continue }   // that Platform is still running
            groups += record.processes.filter(isLeftover).map(\.pid)
            try? FileManager.default.removeItem(at: file)
        }
        await stop(groups, grace: grace)
        Log.durability.notice("stopped \(groups.count) process group(s) an exited Platform left running")
        return groups.count
    }

    /// SIGTERM to each group, then SIGKILL to those still running after `grace`.
    private static func stop(_ groups: [pid_t], grace: Duration) async {
        guard !groups.isEmpty else { return }
        for group in groups { _ = kill(-group, SIGTERM) }
        let deadline = ContinuousClock.now + grace
        while ContinuousClock.now < deadline, groups.contains(where: { kill(-$0, 0) == 0 }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for group in groups where kill(-group, 0) == 0 { _ = kill(-group, SIGKILL) }
    }

    /// Whether a leased group is still running and certainly the one that was started.
    static func isLeftover(_ lease: Identity) -> Bool {
        if let now = identity(of: lease.pid) {
            // The leader is alive: only if it is the same process, still leading its own group.
            return now == lease && groupLeader(of: lease.pid) == lease.pid
        }
        // The leader is gone: its pid can't have been reused while members of its group still run.
        return kill(-lease.pid, 0) == 0
    }

    /// A process's pid and start time, for processes of this user only.
    static func identity(of pid: pid_t) -> Identity? {
        guard let info = kernelInfo(pid), info.kp_eproc.e_ucred.cr_uid == getuid() else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Identity(pid: pid, started: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec))
    }

    static func groupLeader(of pid: pid_t) -> pid_t? { kernelInfo(pid).map { $0.kp_eproc.e_pgid } }

    private static func kernelInfo(_ pid: pid_t) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return info
    }
}

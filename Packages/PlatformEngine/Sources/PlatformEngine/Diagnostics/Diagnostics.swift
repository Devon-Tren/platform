import Foundation
import os

/// Platform's own health, kept on this Mac: whether each run ended cleanly, when the main thread stopped responding,
/// and the crash and diagnostic reports macOS and MetricKit write about it. Nothing here leaves the Mac unless the
/// user exports it and sends the file on, and none of it holds prompts, chats, file contents or the environment.
public struct Diagnostics: Sendable {
    /// A run that ended without quitting: a crash, a force quit, a kill, or the Mac losing power.
    public struct UnexpectedExit: Codable, Sendable, Equatable, Identifiable {
        public var launchedAt: Date
        /// When it was last known to be running (it checks in every minute): roughly when it stopped.
        public var lastSeen: Date
        public var version: String
        /// It had stopped responding from then until it ended, so it was most likely force-quit while frozen.
        public var frozenSince: Date?
        /// When the next launch found it: macOS's report about it was written before then.
        public var foundAt: Date?
        public var id: Date { launchedAt }
    }

    /// The main thread didn't respond for `duration` seconds: the window froze.
    public struct Hang: Codable, Sendable, Equatable {
        public var at: Date
        public var duration: TimeInterval

        public init(at: Date, duration: TimeInterval) {
            self.at = at
            self.duration = duration
        }
    }

    /// A MetricKit diagnostic payload received, with what it holds. The payload itself is saved next to it.
    public struct SystemReport: Codable, Sendable, Equatable {
        public var receivedAt: Date
        public var periodEnd: Date
        public var crashes: Int
        public var hangs: Int
        public var cpuExceptions: Int
        public var diskWriteExceptions: Int
        public var file: String
    }

    struct Session: Codable, Sendable {
        var process: ProcessLeases.Identity
        var launchedAt: Date
        var lastSeen: Date
        var version: String
        var frozenSince: Date?
    }

    public let folder: URL
    /// Where macOS writes crash, hang and spin reports for the user's apps.
    let reportsFolder: URL

    public init(supportDirectory: URL,
                reportsFolder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")) {
        folder = supportDirectory.appendingPathComponent("diagnostics", isDirectory: true)
        self.reportsFolder = reportsFolder
    }

    static let keptExits = 20
    static let keptHangs = 200
    static let keptSystemReports = 30

    var sessionsFolder: URL { folder.appendingPathComponent("sessions", isDirectory: true) }
    var exitsFile: URL { folder.appendingPathComponent("unexpected-exits.json") }
    var hangsFile: URL { folder.appendingPathComponent("hangs.json") }
    var systemReportsFolder: URL { folder.appendingPathComponent("metrickit", isDirectory: true) }
    var systemReportsFile: URL { systemReportsFolder.appendingPathComponent("index.json") }

    // MARK: Sessions

    /// Records this launch, and returns the earlier runs that ended without quitting: their session file is still
    /// here and their process is gone. A copy still quitting while this one starts is left alone.
    @discardableResult
    public func beginSession(version: String, now: Date = Date()) -> [UnexpectedExit] {
        guard let me = ProcessLeases.identity(of: getpid()) else { return [] }
        return beginSession(version: version, process: me, now: now) { ProcessLeases.identity(of: $0.pid) == $0 }
    }

    func beginSession(version: String, process: ProcessLeases.Identity, now: Date,
                      isRunning: (ProcessLeases.Identity) -> Bool) -> [UnexpectedExit] {
        let fm = FileManager.default
        var found: [UnexpectedExit] = []
        for file in (try? fm.contentsOfDirectory(at: sessionsFolder, includingPropertiesForKeys: nil)) ?? []
        where file.pathExtension == "json" {
            guard let session = try? AtomicJSON.read(Session.self, from: file) else {
                try? fm.removeItem(at: file)
                continue
            }
            if session.process != process, isRunning(session.process) { continue }
            found.append(UnexpectedExit(launchedAt: session.launchedAt, lastSeen: session.lastSeen, version: session.version,
                                        frozenSince: session.frozenSince, foundAt: now))
            try? fm.removeItem(at: file)
        }
        try? AtomicJSON.write(Session(process: process, launchedAt: now, lastSeen: now, version: version), to: sessionFile(process))
        if !found.isEmpty {
            found.sort { $0.launchedAt < $1.launchedAt }
            let all = (unexpectedExits() + found).suffix(Self.keptExits)
            try? AtomicJSON.write(Array(all), to: exitsFile)
            Log.app.error("the last run ended without quitting (\(found.count) run(s))")
        }
        return found
    }

    /// Notes that this run is still alive, so an unexpected end can be dated.
    public func checkIn(now: Date = Date()) {
        updateSession { $0.lastSeen = now }
    }

    /// Notes that the main thread stopped responding at `since` (nil: it answers again). A run that ends while
    /// frozen was most likely force-quit.
    public func setFrozen(since: Date?) {
        if since != nil { Log.app.error("the main thread stopped responding") }
        updateSession { $0.frozenSince = since; if since == nil { $0.lastSeen = Date() } }
    }

    /// This run is quitting cleanly.
    public func endSession() {
        guard let me = ProcessLeases.identity(of: getpid()) else { return }
        try? FileManager.default.removeItem(at: sessionFile(me))
    }

    private func updateSession(_ change: (inout Session) -> Void) {
        guard let me = ProcessLeases.identity(of: getpid()), var session = try? AtomicJSON.read(Session.self, from: sessionFile(me))
        else { return }
        change(&session)
        try? AtomicJSON.write(session, to: sessionFile(me))
    }

    func sessionFile(_ process: ProcessLeases.Identity) -> URL {
        sessionsFolder.appendingPathComponent("\(process.pid)-\(process.started).json")
    }

    public func unexpectedExits() -> [UnexpectedExit] {
        ((try? AtomicJSON.read([UnexpectedExit].self, from: exitsFile)) ?? nil) ?? []
    }

    // MARK: Hangs

    public func record(_ hang: Hang) {
        Log.app.notice("the main thread didn't respond for \(hang.duration, format: .fixed(precision: 1), privacy: .public)s")
        let all = (hangs() + [hang]).suffix(Self.keptHangs)
        try? AtomicJSON.write(Array(all), to: hangsFile)
    }

    public func hangs() -> [Hang] {
        ((try? AtomicJSON.read([Hang].self, from: hangsFile)) ?? nil) ?? []
    }

    // MARK: Reports

    /// Platform's crash, hang and spin reports from macOS, newest first. `since` and `until` bound when they were
    /// written.
    public func crashReports(since: Date = .distantPast, until: Date = .distantFuture) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: reportsFolder, includingPropertiesForKeys: keys)) ?? []
        let dated = files.compactMap { file -> (URL, Date)? in
            guard Self.isPlatformReport(file.lastPathComponent),
                  let date = (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate,
                  date >= since, date <= until else { return nil }
            return (file, date)
        }
        return dated.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// `Platform-2026-12-04-120102.ips`, `Platform_2026-12-04-120102_Mac.hang` and the like; not another app whose
    /// name starts the same way.
    static func isPlatformReport(_ name: String) -> Bool {
        let extensions: Set<String> = ["ips", "crash", "hang", "spin", "diag"]
        guard name.hasPrefix("Platform"), let ext = name.split(separator: ".").last, extensions.contains(String(ext)) else { return false }
        let rest = name.dropFirst("Platform".count)
        return rest.first == "-" || rest.first == "_" || rest.first == "."
    }

    /// Saves a MetricKit diagnostic payload (JSON) and returns its entry. Oldest beyond the limit are removed.
    @discardableResult
    public func saveSystemReport(_ json: Data, periodEnd: Date, crashes: Int, hangs: Int, cpuExceptions: Int,
                                 diskWriteExceptions: Int, now: Date = Date()) -> SystemReport? {
        let stamp = Int(periodEnd.timeIntervalSince1970)
        let name = "payload-\(stamp)-\(json.count).json"
        var reports = systemReports()
        if let existing = reports.first(where: { $0.file == name }) { return existing }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: systemReportsFolder, withIntermediateDirectories: true)
            try json.write(to: systemReportsFolder.appendingPathComponent(name), options: .atomic)
        } catch {
            return nil
        }
        // Whole seconds, as the JSON keeps them, so a saved entry equals the one returned.
        func whole(_ date: Date) -> Date { Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)) }
        let report = SystemReport(receivedAt: whole(now), periodEnd: whole(periodEnd), crashes: crashes, hangs: hangs,
                                  cpuExceptions: cpuExceptions, diskWriteExceptions: diskWriteExceptions, file: name)
        reports.append(report)
        while reports.count > Self.keptSystemReports {
            try? fm.removeItem(at: systemReportsFolder.appendingPathComponent(reports.removeFirst().file))
        }
        try? AtomicJSON.write(reports, to: systemReportsFile)
        return report
    }

    public func systemReports() -> [SystemReport] {
        ((try? AtomicJSON.read([SystemReport].self, from: systemReportsFile)) ?? nil) ?? []
    }

    // MARK: Export

    /// Writes a zip for the user to send on if they choose: a summary of this Mac and Platform, the unexpected exits,
    /// hangs and MetricKit payloads kept here, Platform's crash reports from the last 30 days, and Platform's own log
    /// from the last day (the system redacts its private fields). No projects, ledgers, chats or agent output.
    public func export(to destination: URL, summary: [(String, String)], logWindow: String = "24h", now: Date = Date()) async throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("platform-diagnostics-\(UUID().uuidString)", isDirectory: true)
        let root = staging.appendingPathComponent(destination.deletingPathExtension().lastPathComponent, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let exits = unexpectedExits()
        let hangs = hangs()
        var lines = summary.map { "\($0.0): \($0.1)" }
        lines.append("Exported: \(now.formatted(.iso8601))")
        lines.append("Unexpected exits kept: \(exits.count)")
        lines.append("Hangs kept: \(hangs.count)" + (hangs.map(\.duration).max().map { String(format: ", longest %.1fs", $0) } ?? ""))
        try (lines.joined(separator: "\n") + "\n").write(to: root.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
        try AtomicJSON.write(exits, to: root.appendingPathComponent("unexpected-exits.json"))
        try AtomicJSON.write(hangs, to: root.appendingPathComponent("hangs.json"))
        if fm.fileExists(atPath: systemReportsFolder.path) {
            try fm.copyItem(at: systemReportsFolder, to: root.appendingPathComponent("metrickit"))
        }
        let reports = crashReports(since: now.addingTimeInterval(-30 * 86_400))
        if !reports.isEmpty {
            let folder = root.appendingPathComponent("crash-reports", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for report in reports { try? fm.copyItem(at: report, to: folder.appendingPathComponent(report.lastPathComponent)) }
        }

        let environment = ShellEnvironment.childEnvironment(path: ShellEnvironment.systemPATH)
        let log = try await Subprocess.run(SpawnRequest(
            executable: "/usr/bin/log",
            arguments: ["show", "--last", logWindow, "--info", "--style", "compact", "--predicate", "subsystem == \"\(Log.subsystem)\""],
            cwd: staging.path, environment: environment, timeout: .seconds(120)))
        try (log.stdout.joined(separator: "\n") + "\n").write(to: root.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)

        try? fm.removeItem(at: destination)
        let zip = try await Subprocess.run(SpawnRequest(
            executable: "/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", root.path, destination.path],
            cwd: staging.path, environment: environment, timeout: .seconds(120)))
        guard zip.status.isCleanSuccess else {
            throw DiagnosticsError.zipFailed(zip.stderr.suffix(3).joined(separator: " "))
        }
    }
}

public enum DiagnosticsError: Error, LocalizedError {
    case zipFailed(String)

    public var errorDescription: String? {
        switch self {
        case .zipFailed(let detail): "Could not write the diagnostics file\(detail.isEmpty ? "" : ": \(detail)")."
        }
    }
}

import Foundation
import os
import Testing
@testable import PlatformEngine

/// Platform's own health records (Diagnostics): runs that ended without quitting, hangs, macOS's crash reports,
/// MetricKit payloads and the export.
@Suite(.timeLimit(.minutes(1)))
struct DiagnosticsTests {
    let base: URL
    let diagnostics: Diagnostics
    let reports: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostics-\(UUID().uuidString)", isDirectory: true)
        reports = base.appendingPathComponent("DiagnosticReports", isDirectory: true)
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        diagnostics = Diagnostics(supportDirectory: base.appendingPathComponent("support"), reportsFolder: reports)
    }

    let first = ProcessLeases.Identity(pid: 999_001, started: 1)
    let second = ProcessLeases.Identity(pid: 999_002, started: 2)
    func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }

    @Test func aRunThatNeverQuitIsFoundAtTheNextLaunch() {
        #expect(diagnostics.beginSession(version: "1", process: first, now: at(0)) { _ in false }.isEmpty)
        let found = diagnostics.beginSession(version: "2", process: second, now: at(500)) { _ in false }
        #expect(found == [Diagnostics.UnexpectedExit(launchedAt: at(0), lastSeen: at(0), version: "1", frozenSince: nil, foundAt: at(500))])
        #expect(diagnostics.unexpectedExits() == found)
        // Found once: the next launch doesn't report it again.
        #expect(diagnostics.beginSession(version: "3", process: ProcessLeases.Identity(pid: 999_003, started: 3), now: at(900)) { $0 == second }.isEmpty)
    }

    @Test func aCopyStillQuittingIsLeftAlone() {
        _ = diagnostics.beginSession(version: "1", process: first, now: at(0)) { _ in false }
        #expect(diagnostics.beginSession(version: "2", process: second, now: at(10)) { $0 == first }.isEmpty)
        // It quit cleanly after all: nothing to report later either.
        try? FileManager.default.removeItem(at: diagnostics.sessionFile(first))
        #expect(diagnostics.beginSession(version: "3", process: ProcessLeases.Identity(pid: 999_003, started: 3), now: at(20)) { _ in false }
            .map(\.version) == ["2"])
    }

    @Test func aCleanQuitLeavesNothingAndAFreezeIsRemembered() throws {
        // This test process's own session, through the public calls the app makes.
        let clean = diagnostics.beginSession(version: "1", now: at(0))
        #expect(clean.isEmpty)
        diagnostics.endSession()
        #expect(diagnostics.beginSession(version: "2", process: second, now: at(10)) { _ in false }.isEmpty)
        try FileManager.default.removeItem(at: diagnostics.sessionFile(second))

        _ = diagnostics.beginSession(version: "3", now: at(20))
        diagnostics.checkIn(now: at(80))
        diagnostics.setFrozen(since: at(90))
        let found = diagnostics.beginSession(version: "4", process: second, now: at(200)) { _ in false }
        #expect(found.count == 1 && found.first?.lastSeen == at(80) && found.first?.frozenSince == at(90))
    }

    @Test func onlyPlatformsReportsCount() throws {
        #expect(Diagnostics.isPlatformReport("Platform-2026-12-04-120102.ips"))
        #expect(Diagnostics.isPlatformReport("Platform_2026-12-04-120102_Mac.hang"))
        #expect(Diagnostics.isPlatformReport("Platform.crash"))
        #expect(!Diagnostics.isPlatformReport("PlatformRemote-2026-12-04-120102.ips"))
        #expect(!Diagnostics.isPlatformReport("Platform-notes.txt"))
        #expect(!Diagnostics.isPlatformReport("Xcode-2026-12-04-120102.ips"))

        let fm = FileManager.default
        for (name, seconds) in [("Platform-a.ips", 100.0), ("Platform-b.ips", 300.0), ("Other-c.ips", 200.0)] {
            let file = reports.appendingPathComponent(name)
            try Data("{}".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: at(seconds)], ofItemAtPath: file.path)
        }
        #expect(diagnostics.crashReports().map(\.lastPathComponent) == ["Platform-b.ips", "Platform-a.ips"])
        #expect(diagnostics.crashReports(since: at(50), until: at(200)).map(\.lastPathComponent) == ["Platform-a.ips"])
    }

    @Test func aBlockedQueueIsAHangAndAFreeze() async throws {
        let watched = DispatchQueue(label: "watched")
        let seen = OSAllocatedUnfairLock(initialState: (hangs: [Diagnostics.Hang](), frozen: [Date?]()))
        let watchdog = HangWatchdog(watching: watched, interval: .milliseconds(50), threshold: 0.5, frozenAfter: 0.6,
                                    onHang: { hang in seen.withLock { $0.hangs.append(hang) } },
                                    onFrozen: { since in seen.withLock { $0.frozen.append(since) } })
        watchdog.start()
        try await Task.sleep(for: .milliseconds(300))
        #expect(seen.withLock { $0.hangs.isEmpty }, "a queue that answers isn't hung")
        watched.async { Thread.sleep(forTimeInterval: 1.2) }
        try await Task.sleep(for: .milliseconds(2_000))
        watchdog.stop()
        let result = seen.withLock { $0 }
        #expect(result.hangs.count == 1)
        #expect((result.hangs.first?.duration ?? 0) >= 0.9 && (result.hangs.first?.duration ?? 0) < 1.6)
        #expect(result.frozen.count == 2 && result.frozen.first! != nil && result.frozen.last! == nil)
    }

    @Test func systemReportsAreKeptOnceAndCapped() {
        let payload = Data(#"{"crashDiagnostics":[]}"#.utf8)
        let a = diagnostics.saveSystemReport(payload, periodEnd: at(0), crashes: 1, hangs: 0, cpuExceptions: 0, diskWriteExceptions: 0)
        let again = diagnostics.saveSystemReport(payload, periodEnd: at(0), crashes: 1, hangs: 0, cpuExceptions: 0, diskWriteExceptions: 0)
        #expect(a != nil && a == again && diagnostics.systemReports().count == 1)
        for n in 1...40 {
            diagnostics.saveSystemReport(payload, periodEnd: at(Double(n) * 86_400), crashes: 0, hangs: n, cpuExceptions: 0, diskWriteExceptions: 0)
        }
        let kept = diagnostics.systemReports()
        #expect(kept.count == Diagnostics.keptSystemReports && kept.last?.hangs == 40)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: diagnostics.systemReportsFolder.path)) ?? []
        #expect(files.filter { $0.hasPrefix("payload-") }.count == Diagnostics.keptSystemReports)
    }

    @Test func theExportHoldsTheRecordsReportsAndLog() async throws {
        _ = diagnostics.beginSession(version: "1", process: first, now: at(0)) { _ in false }
        _ = diagnostics.beginSession(version: "2", process: second, now: at(10)) { _ in false }
        diagnostics.record(Diagnostics.Hang(at: at(20), duration: 2.5))
        let report = reports.appendingPathComponent("Platform-2026-12-04-120102.ips")
        try Data("{}".utf8).write(to: report)

        let zip = base.appendingPathComponent("Platform Diagnostics.zip")
        try await diagnostics.export(to: zip, summary: [("Platform", "1.0 (1)")], logWindow: "1m")
        let listing = try await Subprocess.run(SpawnRequest(
            executable: "/usr/bin/unzip", arguments: ["-Z1", zip.path], cwd: base.path,
            environment: ShellEnvironment.childEnvironment(path: "/usr/bin:/bin"), timeout: .seconds(30)))
        let names = Set(listing.stdout)
        for expected in ["summary.txt", "unexpected-exits.json", "hangs.json", "log.txt", "crash-reports/Platform-2026-12-04-120102.ips"] {
            #expect(names.contains("Platform Diagnostics/\(expected)"), "\(expected) in \(names.sorted())")
        }
        try? FileManager.default.removeItem(at: base)
    }
}

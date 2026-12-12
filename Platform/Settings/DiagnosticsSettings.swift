import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PlatformEngine

/// Platform's own health on this Mac: runs that ended without quitting, times the window froze, and the crash and
/// diagnostic reports macOS and MetricKit wrote. Nothing is sent anywhere; Export writes a file to send on yourself.
struct DiagnosticsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var exits: [Diagnostics.UnexpectedExit] = []
    @State private var hangs: [Diagnostics.Hang] = []
    @State private var system: [Diagnostics.SystemReport] = []
    @State private var crashReports: [URL] = []
    @State private var exporting = false

    private var recentHangs: [Diagnostics.Hang] {
        let week = Date().addingTimeInterval(-7 * 86_400)
        return hangs.filter { $0.at >= week }
    }

    var body: some View {
        SettingsPage {
            Text("Platform's own health, kept on this Mac. Nothing is sent anywhere: Export writes a file for you to send on if you choose.")
                .font(.system(size: 12.5)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
            exitsCard
            hangsCard
            reportsCard
            exportCard
        }
        .task { reload() }
    }

    private func reload() {
        let diagnostics = model.diagnostics
        exits = diagnostics.unexpectedExits()
        hangs = diagnostics.hangs()
        system = diagnostics.systemReports()
        crashReports = diagnostics.crashReports(since: Date().addingTimeInterval(-30 * 86_400))
    }

    // MARK: Cards

    private var exitsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Unexpected quits").sectionLabel()
            if exits.isEmpty {
                Text("None recorded. Every run so far ended by quitting.").font(.system(size: 12.5)).foregroundStyle(Palette.textSoft)
            } else {
                ForEach(exits.suffix(5).reversed()) { exit in
                    HStack(spacing: 10) {
                        Image(systemName: exit.frozenSince != nil ? "snowflake" : "exclamationmark.triangle")
                            .font(.system(size: 11)).foregroundStyle(Palette.warn).frame(width: 14)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Ended around \(exit.lastSeen.formatted(date: .abbreviated, time: .shortened))")
                                .font(.system(size: 12.5)).foregroundStyle(Palette.text)
                            Text(detail(exit)).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted)
                        }
                        Spacer()
                        if let report = report(for: exit) {
                            Button("Show Report") { NSWorkspace.shared.activateFileViewerSelecting([report]) }.buttonStyle(.secondary)
                        }
                    }
                }
                Text("A run ends unexpectedly when it crashes, is force-quit or killed, or the Mac loses power. Running plans resume where they stopped either way.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func detail(_ exit: Diagnostics.UnexpectedExit) -> String {
        var parts = ["running since \(exit.launchedAt.formatted(date: .abbreviated, time: .shortened))", "version \(exit.version)"]
        if let frozen = exit.frozenSince {
            parts.insert("not responding from \(frozen.formatted(date: .omitted, time: .shortened)), most likely force-quit", at: 0)
        }
        return parts.joined(separator: " · ")
    }

    /// macOS's report about that run, if it wrote one: between its launch and the launch that found it.
    private func report(for exit: Diagnostics.UnexpectedExit) -> URL? {
        model.diagnostics.crashReports(since: exit.launchedAt, until: exit.foundAt ?? .distantFuture).first
    }

    private var hangsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Hangs").sectionLabel()
            let recent = recentHangs
            if recent.isEmpty {
                Text("The window hasn't stopped responding for a second or more in the last 7 days.")
                    .font(.system(size: 12.5)).foregroundStyle(Palette.textSoft)
            } else {
                let longest = recent.max { $0.duration < $1.duration }!
                Text("The window stopped responding for a second or more \(recent.count) time\(recent.count == 1 ? "" : "s") in the last 7 days; the longest was \(seconds(longest.duration)) on \(longest.at.formatted(date: .abbreviated, time: .shortened)).")
                    .font(.system(size: 12.5)).foregroundStyle(Palette.textSoft).fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 4) {
                    ForEach(Array(recent.suffix(5).reversed().enumerated()), id: \.offset) { _, hang in
                        GridRow {
                            Text(hang.at.formatted(date: .abbreviated, time: .standard)).foregroundStyle(Palette.textMuted)
                            Text(seconds(hang.duration)).foregroundStyle(Palette.textSoft).monospacedDigit()
                        }
                        .font(.system(size: 11.5))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func seconds(_ value: TimeInterval) -> String { String(format: "%.1f s", value) }

    private var reportsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("System reports").sectionLabel()
            HStack(spacing: 10) {
                Text(crashReports.isEmpty ? "macOS hasn't written a crash or hang report about Platform in the last 30 days."
                     : "macOS wrote \(crashReports.count) crash or hang report\(crashReports.count == 1 ? "" : "s") about Platform in the last 30 days.")
                    .font(.system(size: 12.5)).foregroundStyle(Palette.textSoft).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if let newest = crashReports.first {
                    Button("Show Newest") { NSWorkspace.shared.activateFileViewerSelecting([newest]) }.buttonStyle(.secondary)
                }
            }
            Text(metricKitLine).font(.system(size: 12.5)).foregroundStyle(Palette.textSoft).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var metricKitLine: String {
        guard !system.isEmpty else { return "MetricKit hasn't delivered a diagnostic report yet." }
        let crashes = system.map(\.crashes).reduce(0, +), hangs = system.map(\.hangs).reduce(0, +)
        let exceptions = system.map { $0.cpuExceptions + $0.diskWriteExceptions }.reduce(0, +)
        return "MetricKit delivered \(system.count) report\(system.count == 1 ? "" : "s"): \(crashes) crash\(crashes == 1 ? "" : "es"), "
            + "\(hangs) hang\(hangs == 1 ? "" : "s"), \(exceptions) CPU or disk-write exception\(exceptions == 1 ? "" : "s"), with call stacks."
    }

    private var exportCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button(exporting ? "Exporting…" : "Export Diagnostics…") { export() }.buttonStyle(.primary).disabled(exporting)
                Button("Show Folder") {
                    let folder = model.diagnostics.folder
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
                .buttonStyle(.secondary)
                if exporting { ProgressView().controlSize(.small) }
            }
            Text("A zip of the records above, Platform's crash reports from the last 30 days and its log from the last day. No projects, chats, prompts or file contents; the system hides the log's private fields. Crash reports include your user folder's path.")
                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Export

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Platform Diagnostics \(Date().formatted(.iso8601.year().month().day())).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        let diagnostics = model.diagnostics
        let summary = Self.summary()
        Task {
            do {
                try await diagnostics.export(to: url, summary: summary)
                model.toast("Saved \(url.lastPathComponent).", isError: false)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                model.toast(error.localizedDescription)
            }
            exporting = false
        }
    }

    /// This Mac and this copy of Platform, without the Mac's or the user's name.
    static func summary() -> [(String, String)] {
        let process = ProcessInfo.processInfo
        var model = [CChar](repeating: 0, count: 64)
        var size = model.count
        let hardware = sysctlbyname("hw.model", &model, &size, nil, 0) == 0 ? String(cString: model) : "unknown"
        return [
            ("Platform", AppModel.version),
            ("Bundle", Bundle.main.bundleIdentifier ?? "?"),
            ("macOS", process.operatingSystemVersionString),
            ("Mac", hardware),
            ("Processors", "\(process.activeProcessorCount)"),
            ("Memory", ByteCountFormatter.string(fromByteCount: Int64(process.physicalMemory), countStyle: .memory)),
            ("Mac uptime", Duration.seconds(process.systemUptime).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated))),
        ]
    }
}

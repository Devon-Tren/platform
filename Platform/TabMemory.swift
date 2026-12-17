import Foundation
import PlatformKit

/// A line Go to Line asked a file to show. Each request is new, so asking for the same line again scrolls again.
struct LineRequest: Equatable {
    let path: String
    let line: Int
    let id = UUID()
}

/// Opens Quick Open with `text` already typed: "" to find a file, ">" for commands, ":" for a line.
struct QuickOpenRequest: Equatable, Identifiable {
    let id = UUID()
    var text: String
}

extension Selection {
    var isFile: Bool {
        if case .file = self { true } else { false }
    }

    /// How a repository's tab is written down between launches; nil for tabs that aren't the repository's.
    var memory: String? {
        switch self {
        case .file(let path): "file:" + path
        case .task(let id): "task:" + id.uuidString
        case .report: "report"
        case .timeline: "timeline"
        case .home: "home"
        default: nil
        }
    }

    init?(memory: String) {
        if memory == "report" { self = .report }
        else if memory == "home" { self = .home }
        else if memory == "timeline" { self = .timeline }
        else if memory.hasPrefix("file:") { self = .file(String(memory.dropFirst(5))) }
        else if memory.hasPrefix("task:"), let id = UUID(uuidString: String(memory.dropFirst(5))) { self = .task(id) }
        else { return nil }
    }
}

/// VS Code opens a folder the way it was left: the same tabs, the same one in front. Platform keeps each repository's
/// tabs (files, tasks, the report and the timeline) and its recently opened files, and brings them back when the
/// repository opens again.
extension AppModel {
    /// Debug snapshots start from a known state and leave the debug build's settings alone.
    private var keepsTabs: Bool { ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_DIR"] == nil }

    func noteRecentFile(_ path: String) {
        guard recentFiles.first != path else { return }
        recentFiles.removeAll { $0 == path }
        recentFiles.insert(path, at: 0)
        if recentFiles.count > 40 { recentFiles.removeLast(recentFiles.count - 40) }
    }

    func rememberTabs() {
        guard keepsTabs, !switchingTabs, let repository = tabsRepository else { return }
        var entry: [String: Any] = ["tabs": tabs.compactMap(\.memory), "recent": recentFiles, "drafts": draftFiles]
        if let active = activeTab?.memory { entry["active"] = active }
        if let preview = previewTab?.memory { entry["preview"] = preview }
        UserDefaults.standard.set(entry, forKey: "tabs:" + repository)
    }

    /// Brings back the tabs the repository had open, those that can still open.
    func restoreTabs(ledger: Ledger?) {
        recentFiles = []
        draftFiles = []
        guard keepsTabs, let repository = tabsRepository,
              let entry = UserDefaults.standard.dictionary(forKey: "tabs:" + repository) else { return }
        let exists = { (path: String) in FileManager.default.fileExists(atPath: (repository as NSString).appendingPathComponent(path)) }
        recentFiles = ((entry["recent"] as? [String]) ?? []).filter(exists)
        // Files you started and that haven't been made yet stay started.
        draftFiles = ((entry["drafts"] as? [String]) ?? []).filter { !exists($0) }
        let saved = ((entry["tabs"] as? [String]) ?? []).compactMap(Selection.init(memory:)).filter { tab in
            switch tab {
            case .file(let path): exists(path) || draftFiles.contains(path)
            case .task(let id): ledger?.task(id) != nil
            case .timeline: ledger?.plans.isEmpty == false
            default: true
            }
        }
        guard !saved.isEmpty else { return }
        tabs += saved.filter { !tabs.contains($0) }
        for case .file(let path) in saved { expandFolders(containing: path) }
        let named = { (key: String) in (entry[key] as? String).flatMap(Selection.init(memory:)).flatMap { saved.contains($0) ? $0 : nil } }
        previewTab = named("preview")
        activeTab = named("active") ?? activeTab ?? saved.last
    }
}

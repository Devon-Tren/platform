import AppKit
import Foundation
import Observation
import PlatformEngine
import PlatformKit
import UserNotifications

enum Selection: Hashable {
    /// The active chat of the workspace.
    case chat
    /// The repository at a glance: what needs you, what's running, what finished while you were away.
    case home
    case project(UUID)
    case task(UUID)
    /// A command in the terminal, or the page for starting one (nil).
    case terminal(UUID?)
    /// A page, SVG, diagram or chart an AI made, by `Artifact.id`; nil shows the newest.
    case artifact(String?)
    /// What this repository's task history shows: first-try rate, what the checks caught, cost.
    case report
    /// Where the active (or latest) plan's time went: each task's steps on one timeline.
    case timeline
    /// A file of the repository, by its path relative to the repository's root.
    case file(String)
}

/// The activity bar: which list the side bar shows.
enum SideActivity: String, CaseIterable {
    case explorer, search, chats, tasks, git, terminal, artifacts
    var title: String {
        switch self {
        case .explorer: "Explorer"
        case .search: "Search"
        case .chats: "Chats"
        case .tasks: "Tasks"
        case .git: "Source Control"
        case .terminal: "Terminal"
        case .artifacts: "Artifacts"
        }
    }
    var icon: String {
        switch self {
        case .explorer: "doc.on.doc"
        case .search: "magnifyingglass"
        case .chats: "bubble.left.and.text.bubble.right"
        case .tasks: "checklist"
        case .git: "arrow.triangle.branch"
        case .terminal: "terminal"
        case .artifacts: "square.on.square"
        }
    }
    /// Tasks, source control and the terminal work on a repository; chats and artifacts also work without one.
    var needsRepository: Bool {
        switch self {
        case .chats, .artifacts: false
        case .explorer, .search, .tasks, .git, .terminal: true
        }
    }
}

struct Toast: Identifiable, Sendable {
    let id = UUID()
    let message: String
    let isError: Bool
}

/// Owns the engine and renders its events into observable state. Never mutates domain state itself.
@MainActor @Observable
final class AppModel {
    @ObservationIgnored let engine: Engine
    @ObservationIgnored let client: LocalEngineClient

    var ledger: Ledger?
    var config: ProjectConfig?
    var chat: [ChatMessage] = []
    var proposedPlan: ProposedPlan?
    var status = EngineStatus()
    /// Streaming assistant text per run, cleared when the final chat message arrives.
    var chatDelta: [UUID: String] = [:]
    var agentEvents: [UUID: [AgentEvent]] = [:]
    var verificationProgress: [UUID: [CommandResult]] = [:]
    var diffs: [UUID: TaskDiff] = [:]
    var toasts: [Toast] = []
    var receivedSnapshot = false
    var workspace = ChatWorkspace()
    var gitOverview: GitOverview?
    /// Commands the host runs in the repository, and the output kept for each.
    var terminals: [TerminalSession] = []
    var terminalOutput: [UUID: [String]] = [:]
    /// What the AIs made in this workspace's chats, newest first (loaded when Artifacts opens).
    var artifacts: [Artifact] = []
    @ObservationIgnored private var pendingArtifactSource: String?
    /// The device you picked for a page artifact, by chat and title, so every version of it keeps the choice.
    var artifactDevices: [String: ArtifactDevice] = [:]
    /// The number of the first kept line of each command's output.
    @ObservationIgnored private var terminalOutputStart: [UUID: Int] = [:]
    /// Open the command just started once it shows up.
    @ObservationIgnored private var pendingRun: (command: String, after: Date)?

    /// The editor's tabs, left to right. The chat is never a tab: it fills the window while no tab is open, and sits
    /// in its own panel beside the tabs once one is.
    var tabs: [Selection] = [] {
        didSet { rememberTabs() }
    }
    /// The tab in front; nil only while no tab is open.
    var activeTab: Selection? {
        didSet {
            if case .file(let path)? = activeTab { noteRecentFile(path) }
            rememberTabs()
        }
    }
    /// The tab the next single click in a side bar replaces, as in VS Code (shown in italics). Double-clicking a row
    /// or a tab keeps it.
    var previewTab: Selection?
    /// What the main area shows: the tab in front, or the chat while no tab is open. Setting it opens a tab (the chat
    /// only comes forward: its panel shows and the composer takes focus).
    var selection: Selection {
        get { activeTab ?? .chat }
        set {
            if newValue == .chat { revealChat() } else { open(newValue) }
        }
    }
    /// The chat beside the tabs.
    var chatPanelVisible = UserDefaults.standard.object(forKey: "chatPanelVisible") as? Bool ?? true {
        didSet { UserDefaults.standard.set(chatPanelVisible, forKey: "chatPanelVisible") }
    }
    var chatPanelWidth: Double = UserDefaults.standard.object(forKey: "chatPanelWidth") as? Double ?? 460 {
        didSet { UserDefaults.standard.set(chatPanelWidth, forKey: "chatPanelWidth") }
    }
    /// Long messages of yours shown in full (`UserBubble`); the rest stay folded. Kept here rather than in the bubble,
    /// which the chat's lazy list throws away once it scrolls far off.
    var unfoldedMessages: Set<UUID> = []
    #if DEBUG
    /// For the debug snapshots: the message the chat scrolls to the top of, as your own scrolling would.
    var snapshotScrollTarget: UUID?
    /// For the debug snapshots: counts presses of the chat's jump-to-latest arrow.
    var snapshotJumpToLatest = 0
    #endif
    /// The explorer's list of the repository's files, and the folders opened in it.
    var files: RepositoryFiles?
    var expandedFolders: Set<String> = []
    @ObservationIgnored private var filesRequested = false
    /// The repository the open tabs belong to.
    @ObservationIgnored private(set) var tabsRepository: String?
    /// Lines picked in a file's gutter, by path: the first and last line, counted from 1.
    var fileSelection: [String: ClosedRange<Int>] = [:]
    /// Files you started from the explorer that don't exist yet: their tab asks what they should hold, and an AI
    /// writes them as a small job. A file leaves the list once it's in the working tree.
    var draftFiles: [String] = [] { didSet { rememberTabs() } }
    /// The explorer's New File field: the folder it starts in ("" for the root), or nil while it's closed.
    var newFileFolder: String?
    /// What's typed in each file's chat bar, by path, so it survives switching tabs.
    var fileChatText: [String: String] = [:]
    var fileChatFocusRequest = 0
    /// A line to bring into view in a file that may already be open (Go to Line).
    var lineRequest: LineRequest?
    /// Find in Files (⇧⌘F): what the search view asks for, what came back, and whether an answer is on its way.
    var search = FileSearchQuery(text: "")
    /// What the search field holds; `search.text` catches up once typing pauses.
    var searchDraft = ""
    var searchResults: FileSearchResults?
    var searching = false
    var searchFocusRequest = 0
    /// Quick Open (⌘P) and the command palette (⇧⌘P), which are one box: nil while it's closed.
    var quickOpen: QuickOpenRequest?
    /// Commands run from the palette, most recent first: the next palette lists them first, as VS Code's does.
    var recentCommands: [String] = UserDefaults.standard.stringArray(forKey: "recentCommands") ?? [] {
        didSet { UserDefaults.standard.set(recentCommands, forKey: "recentCommands") }
    }
    /// The repository's files opened lately, most recent first: what an empty Quick Open offers.
    var recentFiles: [String] = []
    /// Tabs closed lately, the last one last, for Reopen Closed Tab (⇧⌘T).
    @ObservationIgnored var closedTabs: [Selection] = []
    /// While a repository's tabs are being put away or brought back, nothing is remembered or reopened.
    @ObservationIgnored private(set) var switchingTabs = false
    /// Chats whose replies have been seen, so an artifact opens beside the chat only when it's new.
    @ObservationIgnored private var seenMessages: Set<UUID> = []
    /// The delegation popover above the composer.
    var showDelegation = false
    /// No repository, but the chat shell instead of the welcome page.
    var generalChat = UserDefaults.standard.bool(forKey: "generalChat") {
        didSet { UserDefaults.standard.set(generalChat, forKey: "generalChat") }
    }
    var composerText = ""
    var composerFocusRequest = 0
    /// The composer's mic.
    let dictation = Dictation()
    /// The composer as it was when the mic started, and as dictation last left it.
    private var dictationTyped = ""
    private var dictationShown = ""
    var activity: SideActivity = SideActivity(rawValue: UserDefaults.standard.string(forKey: "sideActivity") ?? "") ?? .chats {
        didSet { UserDefaults.standard.set(activity.rawValue, forKey: "sideActivity") }
    }
    var sidebarVisible = true
    /// A confirmation shown over the whole window.
    var confirm: ConfirmRequest?
    /// Open the next project that appears (set when the user makes an empty one).
    var openNextNewProject = false
    /// The Import Project sheet and what it found in Claude Code's and Codex's histories.
    var showImport = false {
        didSet { if !showImport { chatExport = nil; readingExport = false } }
    }
    var importables: [ImportableProject] = []
    var scanningImports = false
    var importing = false
    /// A Claude app or ChatGPT data export opened in the import sheet, and whether it's being read.
    var chatExport: ChatExport?
    var readingExport = false
    /// Every other workspace's projects and chats (other repositories, or general chats), so the side bar lists
    /// everything and nothing seems to disappear when switching.
    var otherWorkspaces: [WorkspaceSummary] = []
    /// The user's agents, the same in every repository.
    var agentSettings = AgentSettings()
    /// An agent change is on its way to the engine; `agentSettingsError` says why the last one was refused.
    var savingAgents = false
    var agentSettingsError: String?
    /// A Settings tab to show the next time Settings opens or is in front ("Commands" from "Find checks").
    var requestedSettingsTab: String?
    /// A project in another workspace, shown once that workspace has opened.
    private var pendingProject: UUID?
    /// Which part of the Add a Project sheet is showing.
    var importTab: ImportTab = .history
    /// The user's GitHub, as the GitHub CLI sees it.
    var gitHub = GitHubAccount()
    /// The sign-in code already copied, and the one whose page was opened, so each happens once.
    private var gitHubCopiedCode: String?
    private var gitHubOpenedCode: String?

    static let eventCap = 5_000

    /// Platform's own health on this Mac: unexpected exits, hangs, crash reports (Settings › Diagnostics).
    let diagnostics: Diagnostics
    /// The iPhone remote (Settings › Remote): off until the user turns it on.
    @ObservationIgnored let remote: RemoteServer
    var remoteStatus = RemoteServer.Status()
    /// The `platform` command line's socket (Settings › Remote › Command line).
    @ObservationIgnored let control: ControlServer
    var controlStatus = ControlServer.Status()
    var commandLineEnabled = false
    var remoteEnabled = false
    private var watchdog: HangWatchdog?
    private var systemReports: SystemReports?

    init() {
        // PLATFORM_SUPPORT_DIR points a development build at a separate data folder.
        let override = ProcessInfo.processInfo.environment["PLATFORM_SUPPORT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let engine = Engine(supportDirectory: override)
        let client = LocalEngineClient(engine: engine)
        self.engine = engine
        self.client = client
        AppDelegate.engine = engine
        diagnostics = Diagnostics(supportDirectory: override ?? ProjectPaths.defaultSupportDirectory)
        remote = RemoteServer(engine: engine, store: RemoteStore(supportDirectory: override ?? ProjectPaths.defaultSupportDirectory),
                              macName: Self.computerName, appVersion: Self.version)
        control = ControlServer(engine: engine, supportDirectory: override ?? ProjectPaths.defaultSupportDirectory)
        if DebugSnapshots.recordsDiagnostics { startDiagnostics() }
        startRemote()
        startCommandLine()
        let stream = client.events
        Task { [weak self] in
            for await envelope in stream {
                guard let self else { return }
                self.reduce(envelope.event)
            }
        }
        Task { [weak self] in
            await engine.start()
            do { _ = try await client.send(.subscribe(afterSequence: 0)) }
            catch { self?.toast("Could not subscribe to engine: \(error.localizedDescription)") }
        }
        // A Debug build taking screenshots of itself never asks for anything.
        if !DebugSnapshots.isQuiet {
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        }
    }

    // MARK: Diagnostics

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// Records this run (so the next launch knows if it ended without quitting), watches the main thread for hangs,
    /// and saves MetricKit's diagnostic reports.
    private func startDiagnostics() {
        let diagnostics = diagnostics
        AppDelegate.diagnostics = diagnostics
        let exits = diagnostics.beginSession(version: Self.version)
        if let last = exits.last {
            let when = last.lastSeen.formatted(date: .omitted, time: .shortened)
            toast("Platform quit unexpectedly last time (around \(when))" + (last.frozenSince != nil ? ", after it stopped responding" : "")
                  + ". Details are in Settings › Diagnostics.")
        }
        let watchdog = HangWatchdog(onHang: { diagnostics.record($0) }, onFrozen: { diagnostics.setFrozen(since: $0) })
        watchdog.start()
        self.watchdog = watchdog
        let reports = SystemReports(diagnostics: diagnostics)
        reports.start()
        systemReports = reports
        Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                diagnostics.checkIn()
            }
        }
    }

    // MARK: Commands

    func send(_ command: EngineCommand) {
        let client = client
        Task { [weak self] in
            do { _ = try await client.send(command) }
            catch { self?.toast(error.localizedDescription) }
        }
    }

    // MARK: Terminal

    var runningTerminalCount: Int { terminals.filter(\.isRunning).count }

    func runCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingRun = (trimmed, Date().addingTimeInterval(-1))
        send(.runTerminal(command: trimmed, cwd: nil))
    }

    /// Puts the end of a command's output in the composer so the question comes with it.
    func askAbout(_ session: TerminalSession) {
        let tail = (terminalOutput[session.id] ?? []).suffix(60).joined(separator: "\n")
        composerText = "This is from the terminal, `\(session.command)` (\(session.state.label.lowercased())):\n```text\n\(tail)\n```\n"
        selection = .chat
        show(.chats, toggle: false)
        composerFocusRequest += 1
    }

    func answer(_ request: CommandRequest, approve: Bool, always: Bool = false) {
        send(.answerCommandRequest(requestID: request.id, approve: approve, alwaysAllow: always))
        if approve { pendingRun = (request.command, Date().addingTimeInterval(-1)) }
    }

    /// Opens something an AI made (a page, SVG, diagram or chart from a reply) in a tab beside the chat.
    func openArtifact(source: String) {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if let match = artifacts.first(where: { $0.source == source }) {
            // Another version already open switches to this one in its tab.
            let siblings = Set(versions(of: match).map(\.id))
            if !tabs.contains(.artifact(match.id)),
               case .artifact(let open?) = tabs.first(where: { if case .artifact(let id?) = $0 { siblings.contains(id) } else { false } }) {
                showVersion(match.id, replacing: open)
            } else {
                open(.artifact(match.id), pinned: true)
            }
            chatPanelVisible = true
            return
        }
        pendingArtifactSource = source
        send(.requestArtifacts)
    }

    // MARK: Tabs

    /// Brings a tab forward, opening it if needed. A tab opened unpinned replaces the preview tab, as a single click
    /// in VS Code's explorer does; a pinned one stays until closed.
    func open(_ tab: Selection, pinned: Bool = false) {
        guard tab != .chat else { return revealChat() }
        if let same = tabs.firstIndex(where: { Self.sameTab($0, tab) }) {
            if tabs[same] != tab {
                if previewTab == tabs[same] { previewTab = tab }
                tabs[same] = tab
            }
            if pinned, previewTab == tab { previewTab = nil }
        } else if !pinned, let preview = previewTab, let index = tabs.firstIndex(of: preview) {
            tabs[index] = tab
            previewTab = tab
        } else {
            let after = activeTab.flatMap { tabs.firstIndex(of: $0) }.map { $0 + 1 } ?? tabs.count
            tabs.insert(tab, at: min(after, tabs.count))
            previewTab = pinned ? nil : tab
        }
        activeTab = tab
    }

    /// The terminal and an artifact page that shows "the newest" are one tab each, whichever command or artifact
    /// they show.
    static func sameTab(_ a: Selection, _ b: Selection) -> Bool {
        switch (a, b) {
        case (.terminal, .terminal): true
        case (.artifact(nil), .artifact), (.artifact, .artifact(nil)): true
        default: a == b
        }
    }

    /// Which part of each open task shows: its log, diff, checks, report or usage.
    var taskTabs: [UUID: TaskTab] = [:]

    func openTask(_ id: UUID, tab: TaskTab? = nil, pinned: Bool = true) {
        if let tab { taskTabs[id] = tab }
        open(.task(id), pinned: pinned)
    }

    func pin(_ tab: Selection) {
        if previewTab == tab { previewTab = nil }
    }

    func closeTab(_ tab: Selection) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        if !switchingTabs { noteClosed(tab) }
        tabs.remove(at: index)
        if previewTab == tab { previewTab = nil }
        if activeTab == tab { activeTab = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)] }
        if tabs.isEmpty { chatPanelVisible = true }
    }

    func closeOtherTabs(_ tab: Selection) {
        tabs.filter { $0 != tab }.forEach(noteClosed)
        tabs = tabs.filter { $0 == tab }
        if previewTab != tab { previewTab = nil }
        activeTab = tabs.first
    }

    func closeAllTabs() {
        tabs.forEach(noteClosed)
        tabs = []
        previewTab = nil
        activeTab = nil
        chatPanelVisible = true
    }

    /// The tab after (or before) the one in front, round the ends (⌃⇥, ⌃⇧⇥).
    func cycleTab(by step: Int) {
        guard !tabs.isEmpty else { return }
        let index = activeTab.flatMap { tabs.firstIndex(of: $0) } ?? 0
        activeTab = tabs[((index + step) % tabs.count + tabs.count) % tabs.count]
    }

    /// Opens the tab closed last that can still open (⇧⌘T).
    func reopenClosedTab() {
        while let tab = closedTabs.popLast() {
            switch tab {
            case .task(let id) where ledger?.task(id) == nil: continue
            case .project(let id) where workspace.folder(id) == nil: continue
            case .file, .report, .timeline, .task, .terminal, .home: if !hasRepository { continue }
            default: break
            }
            return open(tab, pinned: true)
        }
    }

    private func noteClosed(_ tab: Selection) {
        closedTabs.removeAll { $0 == tab }
        closedTabs.append(tab)
        if closedTabs.count > 30 { closedTabs.removeFirst(closedTabs.count - 30) }
    }

    /// Shows the chat: beside the tabs if any are open, else filling the window.
    func revealChat() {
        chatPanelVisible = true
        composerFocusRequest += 1
    }

    // MARK: Files

    var explorerOpen: Bool { sidebarVisible && activity == .explorer && hasRepository }

    func refreshFiles() {
        guard hasRepository else { return }
        filesRequested = true
        send(.listFiles)
    }

    /// Opens a file of the repository (`path` relative to its root), with `lines` picked if given.
    func openFile(_ path: String, pinned: Bool = false, lines: ClosedRange<Int>? = nil) {
        if let lines { fileSelection[path] = lines }
        expandFolders(containing: path)
        open(.file(path), pinned: pinned)
    }

    /// Starts a file that doesn't exist yet (New File in the explorer): its tab opens with the chat bar at the
    /// bottom, where you say what it should hold. Platform never writes it itself: an AI does, as a small job you
    /// approve, checked and reviewed like any change. A path that's already a file just opens it.
    @discardableResult
    func startFile(_ typed: String) -> Bool {
        guard let path = Self.repositoryPath(typed) else {
            toast("A file name can't be empty, start with / or use .. to leave the repository.")
            return false
        }
        if let root = status.repositoryPath {
            var folder: ObjCBool = false
            if FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(path), isDirectory: &folder) {
                if folder.boolValue { toast("“\(path)” is a folder. Add the file's name after it."); return false }
                openFile(path, pinned: true)
                return true
            }
        }
        if !draftFiles.contains(path) { draftFiles.append(path) }
        openFile(path, pinned: true)
        fileChatFocusRequest += 1
        return true
    }

    /// Opens the explorer with its New File field, in the folder of the file in front.
    func newFile() {
        guard hasRepository else { return }
        show(.explorer, toggle: false)
        if case .file(let path) = activeTab { newFileFolder = (path as NSString).deletingLastPathComponent } else { newFileFolder = "" }
    }

    /// Drops a started file that was never made, and its tab.
    func discardDraft(_ path: String) {
        draftFiles.removeAll { $0 == path }
        fileChatText[path] = nil
        if tabs.contains(.file(path)) { closeTab(.file(path)) }
    }

    /// A path typed for a new file, made relative to the repository: no leading "./", no "..", no empty parts.
    static func repositoryPath(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("./") { text.removeFirst(2) }
        guard !text.isEmpty, !text.hasPrefix("/"), !text.hasPrefix("~"), !text.hasSuffix("/") else { return nil }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }), parts.first != ".git" else { return nil }
        return parts.joined(separator: "/")
    }

    /// Sends what's typed in a file's chat bar to the chat beside the tabs, with the file (and the lines picked in
    /// it) attached. The AI answers a question there, or proposes the change as a small job you approve; a file you
    /// started is always a request to write it.
    func sendFileChat(path: String, code: String?) {
        let text = (fileChatText[path] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isBusy, receivedSnapshot else { return }
        let message: String
        if draftFiles.contains(path) {
            message = "Create the new file `\(path)` (it doesn't exist yet): \(text)"
        } else if let lines = fileSelection[path], let code, !code.isEmpty {
            let place = lines.count == 1 ? "line \(lines.lowerBound)" : "lines \(lines.lowerBound)–\(lines.upperBound)"
            message = "In `\(path)` \(place):\n```\(FileKind(path: path).fence)\n\(code)\n```\n\(text)"
        } else {
            message = "In `\(path)`: \(text)"
        }
        send(.sendMessage(text: message))
        fileChatText[path] = nil
        if tabs.contains(.file(path)) { pin(.file(path)) }
        chatPanelVisible = true
    }

    /// Opens the explorer's folders down to `path`.
    func expandFolders(containing path: String) {
        var folder = (path as NSString).deletingLastPathComponent
        while !folder.isEmpty {
            expandedFolders.insert(folder)
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    /// Runs Find in Files for `search` (the search view waits for a pause in typing before it asks).
    func runSearch() {
        guard hasRepository, !search.text.isEmpty else { searchResults = nil; searching = false; return }
        searching = true
        send(.searchFiles(search))
    }

    /// Opens the search view with its field focused (⇧⌘F).
    func findInFiles() {
        show(.search, toggle: false)
        searchFocusRequest += 1
    }

    /// Picks a line of the file in front and brings it into view (Go to Line, ⌃G).
    func goToLine(_ line: Int) {
        guard case .file(let path)? = activeTab else { return }
        let line = max(1, line)
        fileSelection[path] = line...line
        lineRequest = LineRequest(path: path, line: line)
    }

    /// Puts lines of a file in the composer, with where they come from, so the next message can ask about them or
    /// ask for a change to them.
    func discuss(path: String, lines: ClosedRange<Int>?, code: String, change: Bool) {
        let language = FileKind(path: path).fence
        let place = lines.map { $0.count == 1 ? "line \($0.lowerBound)" : "lines \($0.lowerBound)–\($0.upperBound)" }
        let header = "`\(path)`" + (place.map { " \($0)" } ?? "")
        let lead = change ? "Change \(header): " : "About \(header): "
        composerText = lead + "\n```\(language)\n\(code)\n```\n"
        // Working from a preview tab keeps it, as editing does in VS Code.
        if tabs.contains(.file(path)) { pin(.file(path)) }
        revealChat()
    }

    /// The Add a Project sheet: open a repository, import from Claude Code and Codex (or an app's export), or
    /// clone from GitHub.
    func openImport(_ tab: ImportTab = .history) {
        importTab = tab
        showImport = true
        scanningImports = true
        send(.scanImports)
        if tab == .gitHub { loadGitHub() }
    }

    func showImportTab(_ tab: ImportTab) {
        importTab = tab
        if tab == .gitHub, gitHub.state == .unknown || gitHub.state == .noCLI || gitHub.repositories.isEmpty { loadGitHub() }
    }

    func loadGitHub() {
        guard !gitHub.loading, !gitHub.signingIn, gitHub.cloning == nil else { return }
        send(.loadGitHub)
    }

    /// The data export the Claude app or ChatGPT (Codex) lets you download, as the .zip or the folder it unzips to.
    func openChatExport() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.zip, .folder]
        panel.prompt = "Open"
        panel.message = "Choose the data export from the Claude app or ChatGPT: the .zip it sent you, or the folder it unzips to"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        readingExport = true
        send(.scanChatExport(path: url.path))
    }

    /// The AIs an imported project starts with: every installed one, Claude first.
    var defaultImportAIs: [ModelSelection] {
        let ready = chatAgents.filter(\.available)
        return ready.sorted { a, _ in a.provider == .claude }.map { agent in
            let preferred = agent.provider == .claude ? "opus" : agent.models.first?.id
            let model = agent.models.contains { $0.id == preferred } ? preferred : nil
            let effort = agent.efforts(for: model).contains("high") ? "high" : nil
            return ModelSelection(provider: agent.provider, model: model, effort: effort)
        }
    }

    func chooseRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose a git repository"
        if panel.runModal() == .OK, let url = panel.url { send(.openRepository(path: url.path)) }
    }

    /// Shows an activity in the side bar; clicking the one already shown hides the side bar, as in VS Code.
    func show(_ next: SideActivity, toggle: Bool = true) {
        if activity == next, sidebarVisible, toggle { sidebarVisible = false; return }
        activity = next
        sidebarVisible = true
        if next == .git { send(.refreshGit) }
        if next == .explorer { refreshFiles() }
        if next == .terminal, !isTerminalSelection { selection = .terminal(terminals.last?.id) }
        if next == .artifacts {
            send(.requestArtifacts)
            if !isArtifactSelection { selection = .artifact(nil) }
        }
    }

    func openChat(_ id: UUID) {
        if !hasRepository { generalChat = true }
        if workspace.activeThreadID != id { send(.selectChat(threadID: id)) }
        selection = .chat
        composerFocusRequest += 1
    }

    func openProject(_ id: UUID) {
        if !hasRepository { generalChat = true }
        selection = .project(id)
    }

    func newChat(in folderID: UUID? = nil) {
        if !hasRepository { generalChat = true }
        send(.newChat(folderID: folderID))
        selection = .chat
        composerFocusRequest += 1
    }

    /// Opens a chat or project that lives in another repository (or in general chats): Platform switches there, as
    /// Open Repository does, then shows it.
    func openElsewhere(_ place: WorkspaceSummary, thread: UUID? = nil, project: UUID? = nil) {
        if place.repositoryPath == nil { generalChat = true }
        pendingProject = project
        selection = .chat
        show(.chats, toggle: false)
        send(.switchWorkspace(repositoryPath: place.repositoryPath, threadID: thread))
    }

    /// Picks files to add as context to a project or one chat.
    func addContextFiles(to target: ContextTarget) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Text files are given to the AIs in full (up to 5 MB each). Other files are only named."
        if panel.runModal() == .OK, !panel.urls.isEmpty { send(.addContextFiles(paths: panel.urls.map(\.path), target: target)) }
    }

    /// Saves the user's agents; Settings shows `agentSettingsError` if the engine refuses them.
    func saveAgentSettings(_ settings: AgentSettings) {
        savingAgents = true
        agentSettingsError = nil
        send(.saveAgentSettings(settings))
    }

    func toast(_ message: String, isError: Bool = true) {
        let t = Toast(message: message, isError: isError)
        toasts.append(t)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            self?.dismissToast(t.id)
        }
    }

    func dismissToast(_ id: UUID) { toasts.removeAll { $0.id == id } }

    // MARK: Dictation

    /// The mic button and ⇧⌘D: starts listening, or stops and keeps what was heard. The words go after whatever is
    /// already in the composer.
    func toggleDictation() {
        if dictation.isActive {
            Task { await dictation.finish() }
            return
        }
        selection = .chat
        dictationTyped = composerText
        dictationShown = composerText
        dictation.onProblem = { [weak self] message in self?.toast(message) }
        dictation.start { [weak self] heard in
            guard let self else { return }
            let shown = DictationTranscript.composed(typed: dictationTyped, dictated: heard)
            dictationShown = shown
            composerText = shown
        }
        composerFocusRequest += 1
    }

    #if DEBUG
    /// For the debug snapshots: the composer as dictation leaves it, with the mic listening.
    func pretendDictating(_ heard: String, level: Double) {
        selection = .chat
        dictationTyped = ""
        dictationShown = heard
        composerText = heard
        dictation.pretendListening(level: level)
    }
    #endif

    /// Esc while the mic is on: drops what was heard and puts back what was typed.
    func cancelDictation() {
        guard dictation.isActive else { return }
        dictation.cancel()
        composerText = dictationTyped
    }

    /// Typing while the mic is on takes the composer back: the text stays as it is and listening stops.
    func composerEdited() {
        if dictation.isActive, composerText != dictationShown { dictation.cancel() }
    }

    // MARK: Derived

    var hasRepository: Bool { status.repositoryPath != nil || ledger != nil }
    /// Chats are on screen: a repository is open, or the user chose a general chat.
    var showsShell: Bool { hasRepository || generalChat }
    var repositoryName: String? { status.repositoryPath.map { ($0 as NSString).lastPathComponent } }
    var activePlanTasks: [AgentTask] {
        guard let ledger, let id = ledger.activePlanID else { return [] }
        return ledger.tasks(inPlan: id)
    }
    /// The plan the timeline shows: the active one, else the latest approved.
    var timelinePlan: ApprovedPlan? {
        guard let ledger else { return nil }
        return ledger.activePlan ?? ledger.plans.filter { $0.approvedAt != nil }.max { ($0.approvedAt ?? .distantPast) < ($1.approvedAt ?? .distantPast) }
    }
    var historyTasks: [AgentTask] {
        guard let ledger else { return [] }
        return ledger.tasks.filter { $0.planID != ledger.activePlanID }
    }
    var readyToMergeCount: Int { activePlanTasks.filter { $0.status == .readyToMerge }.count }
    var failedCount: Int { activePlanTasks.filter { $0.status == .failed }.count }
    var attentionCount: Int { readyToMergeCount + failedCount + (proposedPlan == nil ? 0 : 1) }
    var selectedTask: AgentTask? {
        if case .task(let id) = selection { return ledger?.task(id) }
        return nil
    }
    var isBusy: Bool { status.plannerRunning || status.chatRunning }
    var activeThread: ChatThread? { workspace.activeThread }
    var selectedProject: ChatFolder? {
        if case .project(let id) = selection { return workspace.folder(id) }
        return nil
    }

    func agent(_ provider: AgentProvider) -> AgentHealth? { status.agents.first { $0.provider == provider } }

    /// The AIs that answer in a chat; a chat with none set uses the default AI.
    func participants(of thread: ChatThread?) -> [ModelSelection] {
        if let p = thread?.participants, !p.isEmpty { return p }
        if let config { return [config.orchestrator] }
        return (workAgents.first(where: \.available) ?? chatAgents.first(where: \.available)).map { [ModelSelection(provider: $0.provider)] } ?? []
    }

    /// "Opus · High" — the model and effort, for chips and tables.
    func shortLabel(_ selection: ModelSelection) -> String {
        var parts = [modelLabel(selection)]
        if let effort = selection.effort { parts.append(Effort.short(effort)) }
        return parts.joined(separator: " · ")
    }

    /// "Claude Code · Opus · high effort".
    func longLabel(_ selection: ModelSelection) -> String {
        var parts = [selection.provider.displayName, modelLabel(selection)]
        if let effort = selection.effort { parts.append("\(Effort.label(effort).lowercased()) effort") }
        return parts.joined(separator: " · ")
    }

    /// Who will run a planned task, mirroring the engine: its route, else the planner's pick.
    func assignment(for definition: TaskDefinition) -> ModelSelection {
        let usable = { (p: AgentProvider) in self.agent(p)?.takesTasks == true }
        if let route = config?.routing?.route(for: definition.kind) {
            if usable(route.worker.provider) { return route.worker }
            if let fallback = route.fallback, usable(fallback.provider) { return fallback }
        }
        return ModelSelection(provider: definition.agent, model: config?.workerModels[definition.agent.rawValue])
    }

    func saveRouting(_ routing: WorkRouting) {
        guard var config else { return }
        config.routing = routing
        send(.saveConfig(config))
    }

    func saveAutopilot(_ autopilot: Autopilot) {
        guard var config else { return }
        config.autopilot = autopilot
        send(.saveConfig(config))
    }

    /// Changes the active chat's first AI (the orchestrator).
    func updateOrchestrator(_ change: (inout ModelSelection) -> Void) {
        guard let thread = activeThread else { return }
        var list = participants(of: thread)
        guard !list.isEmpty else { return }
        change(&list[0])
        send(.setParticipants(threadID: thread.id, participants: list))
    }

    /// `/command argument`. Returns false when the text is not a command.
    func runSlashCommand(_ text: String) -> Bool {
        guard text.hasPrefix("/") else { return false }
        let parts = text.dropFirst().split(separator: " ", maxSplits: 1).map(String.init)
        let name = parts.first?.lowercased() ?? ""
        let argument = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        switch name {
        case "plan":
            guard hasRepository else { toast("Open a repository to plan work."); return true }
            guard !argument.isEmpty else { toast("Say what to plan: /plan add a --loud flag"); return true }
            send(.generatePlan(text: argument))
        case "model":
            guard let first = participants(of: activeThread).first, let health = agent(first.provider) else { return true }
            let wanted = argument.lowercased()
            guard !wanted.isEmpty else { toast("Models for \(health.displayName): " + health.models.map(\.id).joined(separator: ", "), isError: false); return true }
            let match = health.models.first { $0.id.lowercased() == wanted || $0.name.lowercased() == wanted }
                ?? health.models.first { $0.id.lowercased().contains(wanted) || $0.name.lowercased().contains(wanted) }
            let other = chatAgents.first { $0.provider != first.provider && $0.models.contains { $0.id.lowercased().contains(wanted) } }
            if let match {
                updateOrchestrator { $0.model = match.id }
            } else if let other, let option = other.models.first(where: { $0.id.lowercased().contains(wanted) }) {
                updateOrchestrator { $0 = ModelSelection(provider: other.provider, model: option.id, effort: $0.effort) }
            } else {
                toast("No model matches “\(argument)”.")
            }
        case "effort":
            let level = argument.lowercased() == "extra high" ? "xhigh" : argument.lowercased()
            guard let first = participants(of: activeThread).first else { return true }
            let levels = agent(first.provider)?.efforts(for: first.model) ?? []
            if level == "default" { updateOrchestrator { $0.effort = nil } }
            else if levels.contains(level) { updateOrchestrator { $0.effort = level } }
            else { toast("Effort for \(first.provider.displayName): " + (levels.isEmpty ? "not adjustable" : levels.joined(separator: ", ")), isError: levels.isEmpty) }
        case "delegate", "routing":
            if hasRepository { showDelegation = true } else { toast("Open a repository to delegate plan work.") }
        case "new": newChat(in: activeThread?.folderID)
        case "clear": send(.clearChat)
        case "general":
            generalChat = true
            if hasRepository { send(.closeRepository) }
        default:
            toast("Unknown command /\(name). Try /plan, /model, /effort, /delegate, /new, /clear or /general.")
        }
        return true
    }

    /// The model's name; when the CLI picks the model, the one it uses by default.
    func modelLabel(_ selection: ModelSelection) -> String {
        let id = selection.model.flatMap { $0.isEmpty ? nil : $0 } ?? agent(selection.provider)?.defaultModel
        guard let id else { return "default model" }
        return agent(selection.provider)?.models.first { $0.id == id }?.name ?? id
    }

    /// Agents a chat can use: installed, with an adapter.
    /// AIs that can answer in chats (Kimi Code only reads).
    var chatAgents: [AgentHealth] { status.agents.filter(\.canChat) }
    /// AIs that can write plans and review: the default AI, reviewers. Every agent Platform can run (Kimi Code and agents
    /// you add are sandboxed read-only in those roles).
    var workAgents: [AgentHealth] { status.agents.filter(\.leads) }
    /// AIs that can be given tasks: routes and fallbacks (Kimi Code and agents you add are sandboxed to the task's worktree).
    var taskAgents: [AgentHealth] { status.agents.filter(\.canWrite) }

    // MARK: Reducer

    private func reduce(_ event: EngineEvent) {
        switch event {
        case .snapshot(let s):
            ledger = s.ledger
            config = s.config
            chat = s.chat
            proposedPlan = s.proposedPlan
            status = s.status
            workspace = s.workspace ?? ChatWorkspace()
            otherWorkspaces = s.otherWorkspaces ?? []
            agentSettings = s.agentSettings ?? AgentSettings()
            if savingAgents { savingAgents = false; agentSettingsError = nil }
            if let id = pendingProject, workspace.folder(id) != nil {
                selection = .project(id)
                pendingProject = nil
            }
            terminals = s.terminals ?? []
            terminalOutput = terminalOutput.filter { id, _ in terminals.contains { $0.id == id } }
            chatDelta = [:]
            receivedSnapshot = true
            seenMessages = Set(s.chat.map(\.id))
            if tabsRepository != s.status.repositoryPath {
                // Another repository (or none): its files, terminal and reports leave with it, and the tabs it had
                // open last time come back, as VS Code reopens a folder the way it was left.
                switchingTabs = true
                tabsRepository = s.status.repositoryPath
                files = nil
                expandedFolders = []
                fileSelection = [:]
                taskTabs = [:]
                closedTabs = []
                searchResults = nil
                for tab in tabs {
                    switch tab {
                    case .file, .terminal, .report, .timeline, .task, .home: closeTab(tab)
                    default: break
                    }
                }
                restoreTabs(ledger: s.ledger)
                // A repository with history opens on Home when nothing else was left open.
                if tabs.isEmpty, s.status.repositoryPath != nil, s.ledger?.tasks.isEmpty == false, !DebugSnapshots.isSnapshotting {
                    open(.home, pinned: true)
                }
                switchingTabs = false
                rememberTabs()
                if s.status.repositoryPath != nil, explorerOpen || filesRequested || tabs.contains(where: \.isFile) {
                    refreshFiles()
                }
            }
            if s.status.repositoryPath != nil { send(.refreshGit) } else { gitOverview = nil }
            validateSelection()
            updateDockBadge()
        case .commandAccepted:
            break
        case .commandRejected(_, let reason):
            importing = false
            pendingProject = nil
            if savingAgents { savingAgents = false; agentSettingsError = reason }
            toast(reason)
        case .chatMessage(let m):
            if let i = chat.firstIndex(where: { $0.id == m.id }) { chat[i] = m } else { chat.append(m) }
            if m.role == .assistant, activity == .artifacts, m.text.contains("```") { send(.requestArtifacts) }
            if m.role == .assistant { chatDelta = [:] }
            if m.role == .assistant, seenMessages.insert(m.id).inserted { openNewArtifacts(in: m) }
            else { seenMessages.insert(m.id) }
        case .chatCleared:
            chat = []
            chatDelta = [:]
        case .chatReplaced(_, let messages):
            chat = messages
            seenMessages.formUnion(messages.map(\.id))
        case .workspaceUpdated(let w):
            let known = Set(workspace.folders.map(\.id))
            workspace = w
            if openNextNewProject, let made = w.folders.first(where: { !known.contains($0.id) }) {
                openNextNewProject = false
                selection = .project(made.id)
            }
            validateSelection()
        case .gitOverview(let o):
            // New or deleted files show up in the explorer when Platform comes back to the front or git changes.
            if let o, Set(o.changes.map(\.path)) != Set(gitOverview?.changes.map(\.path) ?? []), files != nil { refreshFiles() }
            gitOverview = o
        case .gitActionFinished(_, let succeeded, let message):
            toast(message, isError: !succeeded)
        case .chatDelta(let runID, let text):
            chatDelta[runID, default: ""] += text
        case .planProposed(let p):
            proposedPlan = p
            updateDockBadge()
        case .ledgerUpdated(_, let newLedger):
            if let old = ledger {
                for t in old.tasks where t.status == .verifying {
                    if let n = newLedger.task(t.id), n.status != .verifying { verificationProgress[t.id] = nil }
                }
            }
            ledger = newLedger
            validateSelection()
            updateDockBadge()
        case .configUpdated(let c):
            config = c
        case .statusUpdated(let s):
            let headChanged = s.currentHead != status.currentHead || s.repositoryPath != status.repositoryPath
            if !s.chatRunning && !s.plannerRunning { chatDelta = [:] }
            status = s
            if headChanged { if s.repositoryPath != nil { send(.refreshGit) } else { gitOverview = nil } }
            if headChanged, s.repositoryPath != nil, files != nil || explorerOpen { refreshFiles() }
        case .agentEvent(_, let e):
            append(e, to: e.runID)
        case .verificationProgress(let taskID, let result):
            var list = verificationProgress[taskID] ?? []
            if let i = list.firstIndex(where: { $0.commandID == result.commandID }) { list[i] = result } else { list.append(result) }
            verificationProgress[taskID] = list
        case .diff(let d):
            diffs[d.taskID] = d
        case .logs(let runID, let events):
            var merged: [UInt64: AgentEvent] = [:]
            for e in agentEvents[runID] ?? [] { merged[e.sequence] = e }
            for e in events { merged[e.sequence] = e }
            var list = merged.values.sorted { $0.sequence < $1.sequence }
            if list.count > Self.eventCap { list.removeFirst(list.count - Self.eventCap) }
            agentEvents[runID] = list
        case .importableProjects(let found):
            importables = found
            scanningImports = false
        case .chatExportScanned(let export):
            readingExport = false
            if showImport { chatExport = export }
        case .gitHubUpdated(let account):
            gitHub = account
            // Like `gh auth login` in a terminal: the code goes on the clipboard and GitHub's page opens to paste it.
            if let code = account.signInCode, gitHubCopiedCode != code {
                gitHubCopiedCode = code
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            }
            if let code = account.signInCode, gitHubOpenedCode != code, let page = account.verificationURL.flatMap(URL.init(string:)),
               page.scheme == "https", page.host == "github.com" {
                gitHubOpenedCode = code
                NSWorkspace.shared.open(page)
            }
        case .gitHubCloned(let path):
            showImport = false
            toast("Cloned \((path as NSString).lastPathComponent) and opened it", isError: false)
        case .projectImported(let folderID):
            importing = false
            showImport = false
            if !hasRepository { generalChat = true }
            selection = .project(folderID)
            show(.chats, toggle: false)
            if let name = workspace.folder(folderID)?.name { toast("Imported \(name)", isError: false) }
        case .terminalsUpdated(let list):
            terminals = list
            terminalOutput = terminalOutput.filter { id, _ in list.contains { $0.id == id } }
            if let run = pendingRun, let made = list.last(where: { $0.command == run.command && $0.startedAt >= run.after }) {
                pendingRun = nil
                if isTerminalSelection || activity == .terminal { selection = .terminal(made.id) }
            }
            validateSelection()
        case .artifacts(let list):
            artifacts = list
            if let source = pendingArtifactSource {
                pendingArtifactSource = nil
                if let match = list.first(where: { $0.source == source }) {
                    open(.artifact(match.id), pinned: true)
                    chatPanelVisible = true
                }
            }
        case .fileSearch(let found):
            // Only the answer to what the search view asks now; an older one is already out of date.
            guard found.query == search, found.repositoryPath == status.repositoryPath else { break }
            searchResults = found
            searching = false
        case .files(let listed):
            guard listed.repositoryPath == status.repositoryPath else { break }
            files = listed
            let known = Set(listed.paths)
            // A file you started is made once it's listed: it shows like any other from then on.
            if draftFiles.contains(where: known.contains) { draftFiles.removeAll(where: known.contains) }
            for tab in tabs {
                if case .file(let path) = tab, !known.contains(path), !draftFiles.contains(path),
                   !FileManager.default.fileExists(atPath: (listed.repositoryPath as NSString).appendingPathComponent(path)) {
                    closeTab(tab)
                }
            }
        case .terminalOutput(let id, let lines, let first, let replace):
            mergeOutput(id, lines: lines, first: first, replace: replace)
        case .attention(let title, let body):
            if config?.notificationsEnabled ?? true { postNotification(title: title, body: body) }
        case .error(let message):
            importing = false
            readingExport = false
            searching = false
            toast(message)
        }
    }

    /// Batches and full fetches can cross on the way here; line numbers keep each line shown once.
    private func mergeOutput(_ id: UUID, lines: [String], first: Int, replace: Bool) {
        var kept: [String]
        var start: Int
        if replace || terminalOutput[id] == nil {
            kept = lines
            start = first
        } else {
            kept = terminalOutput[id] ?? []
            start = terminalOutputStart[id] ?? first
            let end = start + kept.count
            if first > end {
                send(.requestTerminalOutput(id: id))   // missed a batch: fetch it all again
                return
            }
            let skip = end - first
            if skip < lines.count { kept.append(contentsOf: lines[skip...]) }
        }
        if kept.count > Self.eventCap {
            let drop = kept.count - Self.eventCap
            kept.removeFirst(drop)
            start += drop
        }
        terminalOutput[id] = kept
        terminalOutputStart[id] = start
    }

    private func append(_ e: AgentEvent, to runID: UUID) {
        var list = agentEvents[runID] ?? []
        if let last = list.last, last.sequence >= e.sequence, list.contains(where: { $0.sequence == e.sequence }) { return }
        list.append(e)
        if list.count > Self.eventCap { list.removeFirst(list.count - Self.eventCap) }
        agentEvents[runID] = list
    }

    /// Things waiting on the user (plans to review, candidates to merge, failures) show on the Dock icon.
    private func updateDockBadge() {
        NSApp?.dockTile.badgeLabel = attentionCount > 0 ? "\(attentionCount)" : nil
    }

    /// Closes tabs whose task or project is gone, and points a terminal tab whose command was removed at the page for
    /// starting one.
    private func validateSelection() {
        for tab in tabs {
            switch tab {
            case .task(let id) where ledger?.task(id) == nil: closeTab(tab)
            case .project(let id) where workspace.folder(id) == nil: closeTab(tab)
            case .terminal(let id?) where !terminals.contains(where: { $0.id == id }):
                if let index = tabs.firstIndex(of: tab) { tabs[index] = .terminal(nil) }
                if activeTab == tab { activeTab = .terminal(nil) }
                if previewTab == tab { previewTab = .terminal(nil) }
            default: break
            }
        }
    }

    /// A page or SVG mockup in a new reply opens beside the chat, the way Claude and ChatGPT show what they made.
    /// A new version of one already open (the same chat and title) takes its place, as a simulator reloads, and the
    /// earlier versions stay a click away. Diagrams and charts read well where they are, in the reply; they open
    /// when clicked.
    private func openNewArtifacts(in message: ChatMessage) {
        guard let thread = activeThread, Date().timeIntervalSince(message.timestamp) < 120 else { return }
        let made: [Artifact] = ArtifactExtractor.extract(message, threadID: thread.id, threadTitle: thread.title)
        guard !made.isEmpty else { return }
        let ids = Set(made.map(\.id))
        artifacts.removeAll { ids.contains($0.id) }
        artifacts.insert(contentsOf: made, at: 0)
        guard let shown = made.first(where: { $0.kind == .page }) ?? made.first(where: { $0.kind == .svg }) else { return }
        let earlier = tabs.first { tab in
            guard case .artifact(let id?) = tab, id != shown.id, let open = artifacts.first(where: { $0.id == id }) else { return false }
            return open.threadID == shown.threadID && open.title == shown.title && open.kind == shown.kind
        }
        if case .artifact(let id?) = earlier {
            showVersion(shown.id, replacing: id)
        } else {
            open(.artifact(shown.id), pinned: true)
        }
        chatPanelVisible = true
    }

    /// Every version of a page or SVG the AIs sent in one chat under one title, oldest first.
    func versions(of artifact: Artifact) -> [Artifact] {
        artifacts.filter { $0.threadID == artifact.threadID && $0.title == artifact.title && $0.kind == artifact.kind }
            .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
    }

    /// Shows another version of an artifact in the tab the current one is in.
    func showVersion(_ id: String, replacing current: String) {
        let old = Selection.artifact(current), new = Selection.artifact(id)
        guard let index = tabs.firstIndex(of: old) else { return open(new, pinned: true) }
        if tabs.contains(new) { closeTab(old); activeTab = new; return }
        tabs[index] = new
        if previewTab == old { previewTab = new }
        if activeTab == old || activeTab == nil { activeTab = new }
    }

    func device(for artifact: Artifact) -> ArtifactDevice {
        artifactDevices[Self.deviceKey(artifact)] ?? ArtifactDevice.hinted(in: artifact.source) ?? .fill
    }

    func setDevice(_ device: ArtifactDevice, for artifact: Artifact) {
        artifactDevices[Self.deviceKey(artifact)] = device
    }

    private static func deviceKey(_ artifact: Artifact) -> String { artifact.threadID.uuidString + "|" + artifact.title }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(request) }
    }
}


extension AppModel {
    var isTerminalSelection: Bool {
        if case .terminal = selection { true } else { false }
    }
    var isArtifactSelection: Bool {
        if case .artifact = selection { true } else { false }
    }
}

extension AppModel {
    /// Computed from the ledger on demand; cheap (one pass over the tasks).
    var reportCard: ReportCard {
        ReportCard.compute(plans: ledger?.plans ?? [], tasks: ledger?.tasks ?? [])
    }
}

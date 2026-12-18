#if DEBUG
import AppKit
import SwiftUI
import PlatformKit
import PlatformEngine

/// Debug builds only: with PLATFORM_SNAPSHOT_DIR set, steps through the main screens and writes a PNG
/// of the window for each, so the UI can be checked when nobody can look at the screen.
///
/// With PLATFORM_SNAPSHOT_QUIET=1 as well (what `scripts/screenshots.sh` uses for Platform's own agents and
/// reviewers): no Dock icon, never takes focus, every window fully transparent (the pictures are drawn from the
/// views, not the screen), one PNG per screen and nothing else, and the app quits when it's done.
@MainActor enum DebugSnapshots {
    /// Taking screenshots of itself (in a throwaway data folder): nothing about its own health is recorded.
    static var isSnapshotting: Bool { ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_DIR"] != nil }
    /// Records its own health: always, except while snapshotting unless PLATFORM_SNAPSHOT_DIAGNOSTICS=1 (to picture
    /// the Diagnostics page with a run that ended without quitting).
    static var recordsDiagnostics: Bool {
        !isSnapshotting || ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_DIAGNOSTICS"] == "1"
    }

    static var isQuiet: Bool {
        ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_DIR"] != nil && ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_QUIET"] == "1"
    }
    /// Snapshots hold every movement still (the shimmer, breathing, the travelling edge) so pictures compare cleanly.
    static var stillFrames: Bool { isSnapshotting }

    private static var hiding: NSObjectProtocol?

    /// Before any window exists: an accessory app (no Dock icon, not activated) whose windows never show.
    static func prepareQuietLaunch() {
        guard isQuiet else { return }
        NSApp.setActivationPolicy(.accessory)
        // Every window, as soon as it updates (new ones included, before they're drawn).
        hiding = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { NSApp.windows.forEach(hide) }
        }
    }

    private static func hide(_ window: NSWindow) {
        guard window.alphaValue > 0 else { return }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.hasShadow = false
    }

    static func runIfRequested(_ model: AppModel, openSettings: @escaping () -> Void) {
        guard let dir = ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_DIR"] else { return }
        if isQuiet { NSApp.windows.forEach(hide) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if let repo = ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_REPO"] {
                model.send(.openRepository(path: repo))
                try? await Task.sleep(for: .seconds(4))
            } else if !model.hasRepository, let repo = model.status.recentRepositories.first {
                model.send(.openRepository(path: repo))
                try? await Task.sleep(for: .seconds(4))
            }
            let steps: [(String, () -> Void)] = [
                ("1-chat", {
                    model.closeAllTabs()
                    model.show(.chats, toggle: false)
                    model.selection = .chat
                    model.composerText = "Add a --loud flag to the CLI that calls shout()\nand cover it with a test"
                }),
                ("1a-dictation", {
                    model.show(.chats, toggle: false)
                    model.pretendDictating("Add a loud flag to the command line tool and cover it with a test, then open a pull request.",
                                           level: 0.72)
                }),
                ("1b-delegation", { model.dictation.stopPretending(); model.composerText = ""; model.showDelegation = true }),
                ("1c-plan", {
                    model.showDelegation = false
                    let tasks = [
                        TaskDefinition(id: "T1", title: "Design the flag parsing module", description: "Define how flags are parsed and validated.",
                                       agent: .codex, acceptanceCriteria: ["Parser API documented"], kind: .architecture),
                        TaskDefinition(id: "T2", title: "Implement --loud", description: "Wire the flag to shout().",
                                       agent: .claude, acceptanceCriteria: ["--loud prints upper case"], kind: .implementation),
                        TaskDefinition(id: "T3", title: "Cover --loud with tests", description: "Unit tests for the flag.",
                                       agent: .claude, acceptanceCriteria: ["Tests pass"], kind: .tests),
                    ]
                    model.proposedPlan = ProposedPlan(plan: TaskPlan(goal: "Add a --loud flag", tasks: tasks),
                                                      orchestrator: ModelSelection(provider: .claude, model: "opus", effort: "high"),
                                                      requestText: "Add a --loud flag", threadID: model.activeThread?.id,
                                                      assignments: ["T3": ModelSelection(provider: .codex, model: "gpt-6.2-sol", effort: "medium")])
                }),
                ("20-ide", {
                    // The IDE: the explorer, a file with lines picked, and the chat beside it.
                    model.proposedPlan = nil
                    model.closeAllTabs()
                    model.show(.explorer, toggle: false)
                    model.expandedFolders = ["Platform", "Platform/Views"]
                    model.chat = [
                        ChatMessage(role: .user, text: "About `Platform/Views/ChatView.swift` lines 7–20: why is the column fixed at 780?",
                                    timestamp: Date().addingTimeInterval(-90)),
                        ChatMessage(role: .assistant, text: "It keeps lines readable at about 90 characters when the chat fills the window. In the panel beside your tabs the chat uses the panel's whole width instead, so nothing is wasted.\n\nIf you want it wider when the window is large, it could grow to 900 above 1600 points. Want that as a small job?",
                                    timestamp: Date().addingTimeInterval(-60), provider: .claude),
                    ]
                    model.openFile("Platform/Views/ChatView.swift", pinned: true, lines: 7...20)
                }),
                ("26a0-chat-history", {
                    // A long run of ordinary messages in the chat beside a tab, to scroll up in.
                    model.closeAllTabs()
                    model.show(.explorer, toggle: false)
                    model.unfoldedMessages = []
                    var history: [ChatMessage] = []
                    for n in 1...80 {
                        let when = Date().addingTimeInterval(Double(n - 90) * 60)
                        if n % 4 == 0 {
                            history.append(ChatMessage(role: .user, text: "How is task \(n / 4) doing?", timestamp: when))
                        } else {
                            let role: ChatMessage.Role = n % 4 == 1 ? .assistant : .system
                            let text = "Update \(n): T\(n % 20 + 1) passed its checks and is waiting for its review. Nothing needs you yet."
                            history.append(ChatMessage(role: role, text: text, timestamp: when, provider: .claude))
                        }
                    }
                    model.chat = history
                    model.openFile("README.md", pinned: true)
                }),
                ("26a1-chat-scrolled-up", { model.snapshotScrollTarget = model.chat.dropFirst(30).first?.id }),
                ("26a2-chat-new-below", {
                    // Something arrives while you read further up: you stay where you are and the arrow gets a dot.
                    model.chat.append(ChatMessage(role: .system, text: "T3 passed its checks and is being reviewed."))
                }),
                ("26a3-chat-jumped", { model.snapshotJumpToLatest += 1 }),
                ("26-long-prompt", {
                    // A pasted spec thousands of lines long, in the chat beside a tab, with the work that followed.
                    model.closeAllTabs()
                    model.show(.explorer, toggle: false)
                    let spec = (1...2240).map { line in
                        line % 40 == 1 ? "## Section \(line / 40 + 1)" : "Requirement \(line): the ring app keeps every reading on the phone and explains each score."
                    }.joined(separator: "\n")
                    model.chat = [
                        ChatMessage(role: .user, text: "Plan: " + spec, timestamp: Date().addingTimeInterval(-600)),
                        ChatMessage(role: .assistant, text: "Proposed a plan with 20 tasks: build the ring app.", timestamp: Date().addingTimeInterval(-500), provider: .claude),
                        ChatMessage(role: .system, text: "T2 builds on your latest commit on main (1c35f0e5).", timestamp: Date().addingTimeInterval(-60)),
                    ]
                    model.openFile("README.md", pinned: true)
                }),
                ("26b-long-prompt-top", { scrollMain(to: 0) }),
                ("26c-long-prompt-unfolded", { if let first = model.chat.first { model.unfoldedMessages.insert(first.id) } }),
                ("26d-long-prompt-middle", { scrollMain(to: 0.5) }),
                ("26e-long-prompt-narrow", {
                    // The widest chat in a 1280-point window, with the explorer open: the chat narrows to leave the tab its
                    // room instead of running off the window's edge.
                    model.unfoldedMessages = []
                    model.chatPanelWidth = 760
                }),
                ("26f-project-narrow", {
                    model.chatPanelWidth = 460
                    if let folder = model.workspace.folders.first { model.selection = .project(folder.id) }
                    else { model.openNextNewProject = true; model.send(.createFolder(name: "Ring Companion", fromThread: nil)) }
                }),
                ("20b-ide-page", {
                    model.closeAllTabs()
                    model.show(.explorer, toggle: false)
                    model.openFile("README.md", pinned: true)
                    let reply = ChatMessage(role: .assistant, text: samplePage + "\n\nWhat would you change: the order of the totals, or the button?", provider: .claude)
                    model.chat = [ChatMessage(role: .user, text: "Sketch the new checkout as a clickable page"), reply]
                    model.artifacts = ArtifactExtractor.extract(reply, threadID: model.workspace.activeThreadID ?? UUID(), threadTitle: "Checkout")
                    if let page = model.artifacts.first { model.openArtifact(source: page.source) }
                }),
                ("20c-work-card", {
                    model.closeAllTabs()
                    model.show(.chats, toggle: false)
                    sampleWork(model, status: .readyToMerge)
                }),
                ("20d-work-panel", {
                    model.show(.explorer, toggle: false)
                    sampleWork(model, status: .verifying)
                    model.openFile("Platform/Views/WorkCard.swift", pinned: true)
                }),
                ("20e-plan-panel", {
                    // A plan proposed in the chat beside a file.
                    model.openFile(".gitignore", pinned: true)
                    let tasks = [
                        TaskDefinition(id: "T1", title: "Design the flag parsing module", description: "Define how flags are parsed and validated.",
                                       agent: .codex, acceptanceCriteria: ["Parser API documented"], kind: .architecture),
                        TaskDefinition(id: "T2", title: "Implement --loud", description: "Wire the flag to shout().",
                                       agent: .claude, acceptanceCriteria: ["--loud prints upper case"], kind: .implementation),
                    ]
                    model.proposedPlan = ProposedPlan(plan: TaskPlan(goal: "Add a --loud flag", tasks: tasks),
                                                      orchestrator: ModelSelection(provider: .claude, model: "opus", effort: "high"),
                                                      requestText: "Add a --loud flag", threadID: model.activeThread?.id)
                }),
                ("20f-plan-panel-bottom", { scrollMainToBottom() }),
                ("21-quick-open", {
                    // Quick Open (⌘P): a file found by a few of its letters, with recent files and chats.
                    model.proposedPlan = nil
                    model.closeAllTabs()
                    model.show(.explorer, toggle: false)
                    model.openFile("Platform/Views/Workbench.swift", pinned: true)
                    model.recentFiles = ["Platform/Views/Workbench.swift", "Platform/Views/ChatView.swift", "Platform/AppModel.swift", "README.md"]
                    model.quickOpen = QuickOpenRequest(text: "qopen")
                }),
                ("21b-quick-open-recent", { model.quickOpen = QuickOpenRequest(text: "") }),
                ("21c-palette", {
                    model.recentCommands = ["view.git", "chat.new", "go.file"]
                    model.quickOpen = QuickOpenRequest(text: ">")
                }),
                ("21d-palette-search", { model.quickOpen = QuickOpenRequest(text: ">tab") }),
                ("21e-go-to-line", { model.quickOpen = QuickOpenRequest(text: ":120") }),
                ("21f-line-shown", { model.quickOpen = nil; model.goToLine(120) }),
                ("21g-search", {
                    // Find in Files (⇧⌘F): matches grouped by file, the query highlighted in each line.
                    model.quickOpen = nil
                    model.search = FileSearchQuery(text: "quickOpen")
                    model.searchDraft = "quickOpen"
                    model.findInFiles()
                    model.runSearch()
                }),
                ("21h-search-open", {
                    if let hit = model.searchResults?.hits.first(where: { $0.path.hasSuffix("AppModel.swift") }) {
                        model.openFile(hit.path, lines: hit.line...hit.line)
                        model.goToLine(hit.line)
                    }
                }),
                ("2-new-chat", { model.show(.explorer, toggle: false); model.quickOpen = nil; model.proposedPlan = nil; model.closeAllTabs(); model.composerText = "/"; model.newChat() }),
                ("3-project", {
                    model.composerText = ""
                    if let f = model.workspace.folders.first { model.selection = .project(f.id) }
                    else { model.openNextNewProject = true; model.send(.createFolder(name: "CLI polish", fromThread: nil)) }
                }),
                ("4-git", { model.show(.git, toggle: false) }),
                ("5-tasks", {
                    model.show(.tasks, toggle: false)
                    if let t = model.ledger?.tasks.last { model.selection = .task(t.id) }
                }),
                ("6-confirm", {
                    model.show(.git, toggle: false)
                    model.confirm = ConfirmRequest(title: "Push 1 commit to origin/main?",
                                                   message: "This sends your commits to the remote, where others can see them. Platform never force-pushes.",
                                                   actionTitle: "Push", destructive: false) {}
                }),
                ("7-settings", { model.confirm = nil; openSettings() }),
                ("7b-settings-remote", {
                    // Sample status only: a Debug build taking screenshots never listens on the network.
                    var status = RemoteServer.Status()
                    status.listening = true
                    status.port = 52_731
                    status.devices = [
                        RemoteDevice(name: "iPhone", publicKey: Data(repeating: 1, count: 32), pairedAt: Date().addingTimeInterval(-3 * 86_400),
                                     lastSeen: Date()),
                        RemoteDevice(name: "iPad", publicKey: Data(repeating: 2, count: 32), pairedAt: Date().addingTimeInterval(-86_400),
                                     lastSeen: Date().addingTimeInterval(-7_200)),
                    ]
                    status.connected = [status.devices[0].id]
                    status.invitation = PairingInvitation(macName: "Mac", macKey: Data(repeating: 3, count: 32), token: Data(repeating: 4, count: 32),
                                                          hosts: ["192.168.1.20"], port: 52_731, expires: Date().addingTimeInterval(600))
                    model.remoteEnabled = true
                    model.remoteStatus = status
                    model.requestedSettingsTab = SettingsTab.remote.rawValue
                    openSettings()
                }),
                ("8-welcome", { NSApp.keyWindow?.performClose(nil); model.generalChat = false; model.send(.closeRepository) }),
                ("9-general", { model.generalChat = true; model.selection = .chat; model.newChat() }),
                ("10-import", { model.openImport() }),
                ("10a-import-open", { model.showImportTab(.open) }),
                ("10b-import-github", { model.showImportTab(.gitHub) }),
                ("10c-import-export", {
                    model.showImportTab(.history)
                    if let path = ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_EXPORT"] {
                        model.readingExport = true
                        model.send(.scanChatExport(path: path))
                    }
                }),
                ("10d-import-back", { model.chatExport = nil }),
                ("11-imported", {
                    let pick = model.importables.first { $0.name == "platform" } ?? model.importables.first { !$0.isGitRepository }
                    guard let pick else { model.showImport = false; return }
                    model.importing = true
                    model.send(.importProject(ImportRequest(path: pick.path, participants: model.defaultImportAIs)))
                }),
                ("11b-imported-bottom", { scrollMainToBottom() }),
                ("12-rich-a", {
                    model.closeAllTabs()
                    model.selection = .chat
                    model.chat = [ChatMessage(role: .user, text: "How would you spec out the division of labor?"), sampleReply]
                }),
                ("12-rich-b", { scrollMain(to: 0) }),
                ("13-real-a", {
                    guard let path = ProcessInfo.processInfo.environment["PLATFORM_SAMPLE_MESSAGE"],
                          let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                          let real = try? JSONDecoder().decode(ChatMessage.self, from: data) else { return }
                    model.closeAllTabs()
                    model.chat = [ChatMessage(role: .user, text: "how would you spec out the division of labor for the software development"), real]
                }),
                ("13-real-b", { scrollMain(to: 0) }),
                ("13-real-c", { scrollMain(to: 0.5) }),
                ("14-sample", { model.closeAllTabs(); model.chat = [ChatMessage(role: .user, text: "How would you spec out the division of labor?"), sampleReply] }),
                ("15-terminal-new", { model.show(.terminal, toggle: false); model.selection = .terminal(nil) }),
                ("15b-terminal-server", { model.runCommand("python3 -u -m http.server 8787 --bind 127.0.0.1") }),
                ("15c-terminal-checked", {
                    if let session = model.terminals.last, let url = session.urls.first {
                        model.send(.checkURL(url: url, terminalID: session.id))
                    }
                }),
                ("15d-terminal-failed", { model.runCommand("echo building; echo 'error: missing semicolon at src/app.ts:12' >&2; exit 2") }),
                ("15e-command-request", {
                    model.closeAllTabs()
                    model.show(.chats, toggle: false)
                    model.selection = .chat
                    model.chat = [ChatMessage(role: .user, text: "Does the dev server still start after the router change?"),
                                  ChatMessage(role: .assistant, text: "The router change looks right, but only starting it settles it.\n\nStarting the dev server will show whether it boots and serves the home page:\n```platform-run\nnpm run dev\n```", provider: .claude)]
                    model.status.commandRequests = [CommandRequest(command: "npm run dev", reason: "Starting the dev server will show whether it boots and serves the home page:",
                                                                   requestedBy: "Claude Code", threadID: model.workspace.activeThreadID)]
                }),
                ("15f-result-note", {
                    guard let path = ProcessInfo.processInfo.environment["PLATFORM_SAMPLE_CHAT"],
                          let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                          let chat = try? JSONDecoder().decode([ChatMessage].self, from: data) else { return }
                    model.status.commandRequests = nil
                    model.chat = chat
                }),
                ("15g-result-note-top", { scrollMain(to: 0.35) }),
                ("17-artifacts-page", {
                    let page = ChatMessage(role: .assistant, text: samplePage, provider: .claude)
                    model.artifacts = ArtifactExtractor.extract(page, threadID: UUID(), threadTitle: "Checkout redesign")
                        + ArtifactExtractor.extract(sampleReply, threadID: UUID(), threadTitle: "Division of labor")
                    model.activity = .artifacts
                    model.sidebarVisible = true
                    model.selection = .artifact(nil)
                }),
                ("17b-artifacts-diagram", { model.selection = .artifact(model.artifacts.first { $0.kind == .diagram }?.id) }),
                ("17c-page-in-chat", {
                    model.closeAllTabs()
                    model.activity = .chats
                    let reply = ChatMessage(role: .assistant, text: samplePage, provider: .claude)
                    model.chat = [ChatMessage(role: .user, text: "Sketch the new checkout as a clickable page"), reply]
                    model.artifacts = ArtifactExtractor.extract(reply, threadID: model.workspace.activeThreadID ?? UUID(), threadTitle: "Checkout")
                    if let page = model.artifacts.first { model.openArtifact(source: page.source) }
                }),
                ("18-report-card", {
                    if let path = ProcessInfo.processInfo.environment["PLATFORM_SAMPLE_LEDGER"],
                       let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                       let ledger = try? AtomicJSON.decoder().decode(Ledger.self, from: data) {
                        model.ledger = ledger
                    }
                    model.activity = .tasks
                    model.sidebarVisible = true
                    model.selection = .report
                }),
                ("18b-report-card-lower", { scrollMain(to: 0.6) }),
                ("18c-plan-timeline", {
                    if let path = ProcessInfo.processInfo.environment["PLATFORM_SAMPLE_LEDGER"],
                       let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                       let ledger = try? AtomicJSON.decoder().decode(Ledger.self, from: data) {
                        model.ledger = ledger
                    }
                    model.activity = .tasks
                    model.sidebarVisible = true
                    model.selection = .timeline
                }),
                ("18d-plan-timeline-lower", { scrollMain(to: 0.8) }),
                ("12-rich-c", { scrollMain(to: 0.12) }),
                ("12-rich-d", { scrollMain(to: 0.24) }),
                ("12-rich-e", { scrollMain(to: 0.36) }),
                ("12-rich-f", { scrollMain(to: 0.48) }),
                // New File: the explorer's field, then the started file's tab with the chat bar at the bottom.
                ("22-new-file", {
                    model.closeAllTabs()
                    model.show(.explorer, toggle: false)
                    model.expandedFolders = ["Platform", "Platform/Views"]
                    model.newFileFolder = "Platform/Views"
                }),
                ("22b-new-file-tab", {
                    model.newFileFolder = nil
                    model.chat = []
                    model.startFile("Platform/Views/OnboardingView.swift")
                    model.fileChatText["Platform/Views/OnboardingView.swift"] = "A first-run screen: pick a repository, check the agent CLIs are signed in, then start a chat"
                }),
                ("22c-file-chat", {
                    model.openFile("Platform/Views/ChatView.swift", pinned: true, lines: 9...10)
                    model.fileChatText["Platform/Views/ChatView.swift"] = "in this file, let the column grow to 900 on wide windows"
                }),
                // A mockup in a general chat, shown in a phone beside it like a simulator; then a Mac window, and a
                // revised version in place of the first.
                ("23-general", {
                    model.closeAllTabs()
                    model.draftFiles = []
                    model.generalChat = true
                    model.send(.closeRepository)
                }),
                ("23b-phone-mockup", {
                    let reply = ChatMessage(role: .assistant, text: samplePhone(revised: false), provider: .claude)
                    model.chat = [ChatMessage(role: .user, text: "I want a travel app that plans each day around the weather. What would the home screen look like?"), reply]
                    model.artifacts = ArtifactExtractor.extract(reply, threadID: travelThread, threadTitle: "Travel app")
                    if let page = model.artifacts.first { model.openArtifact(source: page.source) }
                }),
                ("23c-mac-mockup", {
                    if let page = model.artifacts.first { model.setDevice(.browser, for: page) }
                }),
                ("23d-revised", {
                    if let page = model.artifacts.first { model.setDevice(.phone, for: page) }
                    let first = model.artifacts
                    let reply = ChatMessage(role: .assistant, text: samplePhone(revised: true), provider: .claude)
                    model.chat.append(ChatMessage(role: .user, text: "Put the weather first and make the plan a timeline"))
                    model.chat.append(reply)
                    let next = ArtifactExtractor.extract(reply, threadID: travelThread, threadTitle: "Travel app")
                    model.artifacts = next + first
                    if let old = first.first, let new = next.first { model.showVersion(new.id, replacing: old.id) }
                }),
                ("24-home", {
                    // Home: a plan under way, one change waiting, two being written or checked, two merged.
                    model.artifacts = []
                    model.closeAllTabs()
                    model.show(.chats, toggle: false)
                    sampleTeam(model)
                    model.open(.home, pinned: true)
                }),
                ("24b-home-narrow", {
                    model.chatPanelWidth = 560
                }),
                ("25-settings-appearance", {
                    model.chatPanelWidth = 460
                    model.requestedSettingsTab = SettingsTab.appearance.rawValue
                    openSettings()
                }),
                ("25b-settings-appearance-harbor", {
                    model.requestedSettingsTab = SettingsTab.appearance.rawValue
                    openSettings()
                    if let harbor = ThemePreset.all.first(where: { $0.id == "harbor" }) { ThemeStore.shared.apply(harbor.choice) }
                }),
                ("25c-home-harbor", {
                    // Another scheme over the whole window: everything follows the three picks.
                    if let harbor = ThemePreset.all.first(where: { $0.id == "harbor" }) { ThemeStore.shared.apply(harbor.choice) }
                    for window in NSApp.windows where window.identifier?.rawValue.hasPrefix("main") != true && window.isVisible { window.close() }
                    model.closeAllTabs()
                    sampleTeam(model)
                    model.open(.home, pinned: true)
                }),
                ("25d-home-custom", {
                    // Picks of one's own, with High contrast.
                    ThemeStore.shared.apply(ThemeChoice(base: ThemeRGB(hex: 0x2A2420), structure: ThemeRGB(hex: 0x7A6A58),
                                                        accent: ThemeRGB(hex: 0xE9A27C), contrast: .high))
                }),
                ("25e-theme-standard", { ThemeStore.shared.reset() }),
            ]
            // A live run against real AIs (uses quota): a question that needs a command, approved here.
            if let question = ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_LIVE"] {
                model.show(.chats, toggle: false)
                model.selection = .chat
                model.newChat()
                try? await Task.sleep(for: .seconds(1))
                model.send(.sendMessage(text: question))
                for _ in 0..<240 where (model.status.commandRequests ?? []).isEmpty && !model.chat.contains(where: { $0.text.hasPrefix("**Ran**") }) {
                    try? await Task.sleep(for: .seconds(1))
                }
                snap("16-live-asked", dir: dir)
                if let request = model.status.commandRequests?.first { model.answer(request, approve: true) }
                for _ in 0..<300 {
                    try? await Task.sleep(for: .seconds(1))
                    if let ran = model.chat.lastIndex(where: { $0.text.hasPrefix("**Ran**") }),
                       model.chat.indices.contains(ran + 1), model.chat[(ran + 1)...].contains(where: { $0.role == .assistant }),
                       !model.isBusy { break }
                }
                try? await Task.sleep(for: .seconds(1))
                snap("16-live-answered", dir: dir)
                if let data = try? JSONEncoder().encode(model.chat) {
                    try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("16-live-chat.json"))
                }
                await model.engine.stopAllTerminals()
                return
            }
            let only = ProcessInfo.processInfo.environment["PLATFORM_SNAPSHOT_ONLY"]
            // PLATFORM_SNAPSHOT_ONLY: one step-name prefix, or several separated by commas.
            let prefixes = only?.split(separator: ",").map(String.init)
            for (name, step) in steps where prefixes == nil || prefixes!.contains(where: { name.hasPrefix($0) }) {
                // A skipped step can't close what an earlier one opened: start each from no confirmation or delegation
                // popover and, outside the import steps, no import sheet.
                model.confirm = nil
                model.showDelegation = false
                if !name.hasPrefix("10"), !name.hasPrefix("11") { model.showImport = false }
                step()
                if isQuiet { NSApp.windows.forEach(hide) }
                try? await Task.sleep(for: .seconds(name.contains("imported") ? 7 : 2.5))
                snap(name, dir: dir)
            }
            if isQuiet {
                // Nothing to save (a throwaway data folder). Not NSApp.terminate: called from this main-actor task it
                // would wait for the delegate's reply, which needs this same main queue.
                await model.engine.stopAllTerminals()
                exit(0)
            }
            model.generalChat = false
            if let repo = model.status.recentRepositories.first { model.send(.openRepository(path: repo)) }
        }
    }

    /// A small job approved in the active chat, at `status`, with its review and diff.
    /// A plan of five tasks across the team, for Home and the rail.
    static func sampleTeam(_ model: AppModel) {
        let now = Date()
        let planID = UUID()
        let specs: [(String, String, AgentProvider, TaskStatus)] = [
            ("T1", "Settings model and storage", .codex, .merged),
            ("T2", "Theme colours from three picks", .claude, .merged),
            ("T3", "Appearance tab in Settings", .claude, .running),
            ("T4", "Dock icon in the theme's colours", .codex, .readyToMerge),
            ("T5", "Snapshot scenes for Appearance", .kimi, .verifying),
            ("T6", "Guide and README", .claude, .queued),
        ]
        let definitions = specs.map { TaskDefinition(id: $0.0, title: $0.1, description: $0.1, agent: $0.2, acceptanceCriteria: [], kind: .implementation) }
        let plan = ApprovedPlan(id: planID, plan: TaskPlan(goal: "Let people pick Platform's colours in Settings", tasks: definitions),
                                approvedAt: now.addingTimeInterval(-3 * 3600), initialCommit: "a1b2c3d", expectedTargetHead: "a1b2c3d",
                                targetBranch: "main", configHash: "", ledgerRevision: 1, workerModels: [:], status: .active,
                                mergeWhenReady: false, threadID: model.workspace.activeThreadID)
        var ledger = Ledger(projectID: "sample", repositoryPath: model.status.repositoryPath ?? "", targetBranch: "main")
        ledger.plans = [plan]
        ledger.activePlanID = planID
        for (index, spec) in specs.enumerated() {
            var task = AgentTask(definition: definitions[index], planID: planID, status: spec.3)
            task.worker = ModelSelection(provider: spec.2, model: spec.2 == .codex ? "gpt-6.2-sol" : "opus", effort: "high")
            task.attempt = 1
            task.startedAt = now.addingTimeInterval(-Double(200 + index * 140))
            if spec.3 == .merged {
                task.mergedAt = now.addingTimeInterval(-Double(index == 0 ? 2 * 3600 : 50 * 60))
                task.changedFiles = index == 0 ? ["Platform/ThemeStore.swift", "Platform/Theme.swift"] : ["Platform/Theme.swift"]
                task.review = TaskReview(reviewer: ModelSelection(provider: spec.2 == .codex ? .claude : .codex, model: "x"), verdict: .approve,
                                         summary: "Looks right.", issues: [])
            }
            if spec.3 == .readyToMerge {
                task.candidateCommit = "e4f5a6b"
                task.changedFiles = ["Platform/ThemeStore.swift"]
                task.review = TaskReview(reviewer: ModelSelection(provider: .claude, model: "opus"), verdict: .approve,
                                         summary: "The icon keeps its glass and only its hue turns; the standard theme shows the shipped icon untouched.",
                                         issues: [])
            }
            ledger.tasks.append(task)
            if spec.3 == .verifying {
                model.verificationProgress[task.id] = ["build", "test"].map {
                    CommandResult(commandID: $0, exitCode: 0, signal: nil, duration: 12, passed: true, timedOut: false, logPath: "")
                }
            }
        }
        model.ledger = ledger
        model.status.quotas = [
            ProviderQuota(provider: .claude, windows: [QuotaWindow(name: "five_hour", utilization: 0.31, resetsAt: now.addingTimeInterval(9000)),
                                                       QuotaWindow(name: "seven_day", utilization: 0.46, resetsAt: now.addingTimeInterval(3 * 86_400))],
                          source: "Claude Code"),
            ProviderQuota(provider: .codex, windows: [QuotaWindow(name: "seven_day", utilization: 0.78, resetsAt: now.addingTimeInterval(2 * 86_400))],
                          source: "your last Codex session"),
        ]
    }

    static func sampleWork(_ model: AppModel, status: TaskStatus) {
        if model.workspace.activeThread == nil {
            let made = ChatThread(title: "Add a --loud flag", messageCount: 2)
            model.workspace.threads.insert(made, at: 0)
            model.workspace.activeThreadID = made.id
        }
        let thread = model.workspace.activeThreadID ?? UUID()
        let approved = Date().addingTimeInterval(-240)
        let planID = UUID()
        let definition = TaskDefinition(id: "T1", title: "Add a --loud flag to the CLI", description: "Wire --loud to shout() and test it.",
                                        agent: .claude, acceptanceCriteria: ["--loud prints the greeting in upper case", "A test covers it"],
                                        kind: .implementation)
        let plan = ApprovedPlan(id: planID, plan: TaskPlan(goal: definition.title, tasks: [definition]), approvedAt: approved,
                                initialCommit: "a1b2c3d", expectedTargetHead: "a1b2c3d", targetBranch: "main", configHash: "",
                                ledgerRevision: 1, workerModels: [:], status: .active, mergeWhenReady: false, threadID: thread)
        var task = AgentTask(definition: definition, planID: planID, status: status)
        task.worker = ModelSelection(provider: .claude, model: "opus", effort: "high")
        task.attempt = 1
        task.startedAt = approved.addingTimeInterval(5)
        task.baseCommit = "a1b2c3d"
        if status != .running && status != .queued {
            task.candidateCommit = "e4f5a6b"
            task.changedFiles = ["Sources/hello/main.swift", "Tests/helloTests/LoudTests.swift"]
        }
        if status == .readyToMerge || status == .merged {
            task.report = TaskReport(summary: "Added `--loud`: the CLI now passes the greeting through `shout()` when the flag is set, and a new test checks the upper-case output.")
            task.review = TaskReview(reviewer: ModelSelection(provider: .codex, model: "gpt-6.2-sol"), verdict: .approve,
                                     summary: "Small and correct: the flag is parsed once, shout() is reused, and the test covers both paths.", issues: [])
        }
        var ledger = model.ledger ?? Ledger(projectID: "sample", repositoryPath: model.status.repositoryPath ?? "", targetBranch: "main")
        ledger.plans.removeAll { $0.threadID == thread }
        ledger.plans.append(plan)
        ledger.tasks.append(task)
        model.ledger = ledger
        if status == .verifying {
            model.verificationProgress[task.id] = [CommandResult(commandID: "build", exitCode: 0, signal: nil, duration: 12, passed: true,
                                                                 timedOut: false, logPath: "")]
        }
        let diff = """
        diff --git a/Sources/hello/main.swift b/Sources/hello/main.swift
        --- a/Sources/hello/main.swift
        +++ b/Sources/hello/main.swift
        @@ -1,6 +1,11 @@
         import Foundation

        -let name = CommandLine.arguments.dropFirst().first ?? "world"
        -print(greet(name))
        +let arguments = CommandLine.arguments.dropFirst()
        +let loud = arguments.contains("--loud")
        +let name = arguments.first { !$0.hasPrefix("--") } ?? "world"
        +let greeting = greet(name)
        +print(loud ? shout(greeting) : greeting)
        diff --git a/Tests/helloTests/LoudTests.swift b/Tests/helloTests/LoudTests.swift
        new file mode 100644
        --- /dev/null
        +++ b/Tests/helloTests/LoudTests.swift
        @@ -0,0 +1,8 @@
        +import Testing
        +@testable import hello
        +
        +@Test func loudShouts() {
        +    #expect(shout(greet("ada")) == "HELLO, ADA!")
        +}
        """
        model.diffs[task.id] = TaskDiff(taskID: task.id, baseCommit: "a1b2c3d", candidateCommit: "e4f5a6b",
                                        stat: " 2 files changed, 13 insertions(+), 2 deletions(-)",
                                        files: [.init(status: "M", path: "Sources/hello/main.swift"), .init(status: "A", path: "Tests/helloTests/LoudTests.swift")],
                                        unified: diff, verificationSurface: [])
        model.chat = [
            ChatMessage(role: .user, text: "Add a --loud flag to the CLI that calls shout(), with a test", timestamp: approved.addingTimeInterval(-60)),
            ChatMessage(role: .assistant, text: "`main.swift` reads the name from the first argument and `shout()` already exists in `Greeting.swift`, so this is one small change: parse `--loud`, route the greeting through `shout()`, and add a test.\n\nNext I'd add `--quiet` the same way, if you want it.",
                        timestamp: approved.addingTimeInterval(-40), provider: .claude),
        ]
    }

    /// One chat for the mockup scenes, so the revised page is a second version of the first.
    static let travelThread = UUID()

    /// A phone mockup as an AI would send it, with the device named in its head.
    static func samplePhone(revised: Bool) -> String {
        let weather = #"<div class="wx"><div><b>18°</b><span>Lisbon · light rain until 11</span></div><i>☂︎</i></div>"#
        let plan = revised
            ? #"<ol class="line"><li><time>9:00</time><b>Café, Alfama</b><span>indoors while it rains</span></li><li><time>11:30</time><b>Tram 28</b><span>dry from 11</span></li><li><time>14:00</time><b>Belém</b><span>sun, 21°</span></li></ol>"#
            : #"<div class="card"><b>Tram 28</b><span>11:30 · dry from 11</span></div><div class="card"><b>Café, Alfama</b><span>9:00 · indoors</span></div><div class="card"><b>Belém</b><span>14:00 · sun, 21°</span></div>"#
        return """
        The home screen: today's plan, built around the forecast\(revised ? ", now weather first with the plan as a timeline" : "").

        ```html
        <!doctype html>
        <html><head><meta charset="utf-8"><meta name="platform-device" content="phone"><title>Travel app home</title>
        <style>
        body{margin:0;background:#F4F1EC;font-family:-apple-system,sans-serif;color:#1d1b20}
        header{padding:12px 20px 8px}h1{font-size:30px;margin:0}p.sub{margin:2px 0 0;color:#6b6670}
        .wx{margin:12px 16px;padding:16px 18px;border-radius:18px;background:#2B2F45;color:#fff;display:flex;justify-content:space-between;align-items:center}
        .wx b{font-size:34px;display:block}.wx span{opacity:.8;font-size:14px}.wx i{font-style:normal;font-size:34px}
        h2{font-size:13px;text-transform:uppercase;letter-spacing:.06em;color:#8a8490;margin:18px 20px 6px}
        .card{margin:8px 16px;padding:14px 16px;border-radius:14px;background:#fff;display:flex;flex-direction:column}
        .card span,.line span{color:#6b6670;font-size:14px}
        ol.line{list-style:none;margin:6px 16px;padding:0 0 0 18px;border-left:2px solid #c9c2d6}
        ol.line li{margin:0 0 16px;display:flex;flex-direction:column}ol.line time{font-size:12px;color:#7d6fa0;font-weight:600}
        nav{position:fixed;bottom:0;left:0;right:0;height:80px;background:#fff;display:flex;justify-content:space-around;padding-top:12px;color:#8a8490;font-size:12px}
        nav .on{color:#5b4b8a;font-weight:600}
        </style></head><body>
        <header><h1>Today</h1><p class="sub">Day 3 of 6 · Lisbon</p></header>
        \(revised ? weather + "<h2>Plan</h2>" + plan : "<h2>Plan</h2>" + plan + weather)
        <nav><span class="on">Today</span><span>Trip</span><span>Map</span><span>Saved</span></nav>
        </body></html>
        ```

        What would you change: the order, or how much each stop says?
        """
    }

    static let samplePage = #"""
    A clickable sketch of the new checkout: one column, totals always visible, Pay disabled until the card is valid.

    ```html
    <!doctype html>
    <html><head><title>Checkout prototype</title>
    <style>
    body{margin:0;font-family:-apple-system,system-ui;background:#0E0D12;color:#E8E5F1;display:flex;justify-content:center;padding:32px}
    .card{width:360px;background:#19181F;border:1px solid #2a2833;border-radius:12px;padding:20px}
    h1{font-size:18px;margin:0 0 14px} .row{display:flex;justify-content:space-between;margin:6px 0;color:#9C97AE}
    .total{color:#E8E5F1;font-weight:600;border-top:1px solid #2a2833;padding-top:10px;margin-top:10px}
    input{width:100%;box-sizing:border-box;background:#0E0D12;border:1px solid #2a2833;border-radius:8px;color:#E8E5F1;padding:10px;margin:14px 0 10px}
    button{width:100%;padding:10px;border-radius:8px;border:1px solid #A8A1C4;background:#16151C;color:#D9D3EE;font-weight:600}
    button:disabled{opacity:.4}
    </style></head>
    <body><div class="card"><h1>Checkout</h1>
    <div class="row"><span>Keyboard</span><span>$129.00</span></div>
    <div class="row"><span>Shipping</span><span>$6.00</span></div>
    <div class="row total"><span>Total</span><span>$135.00</span></div>
    <input id="card" placeholder="Card number" oninput="pay.disabled = this.value.replace(/\s/g,'').length < 16">
    <button id="pay" disabled onclick="this.textContent='Paid ✓'">Pay $135.00</button>
    </div></body></html>
    ```
    """#

    static let sampleReply = ChatMessage(role: .assistant, text: #"""
    One owner per task, a separate reviewer, and the engine routing work by evidence.

    ## Who does what

    | Role | Decides | Doesn't decide |
    |---|---|---|
    | **You** | Goal, plan approval, merge | Which model runs a task |
    | **Orchestrator** | Splits the goal into tasks with `kind` and acceptance criteria | Who implements |
    | **Engine** | Routing, retries, when review is required | Whether to merge |

    ```mermaid
    flowchart TD
      U([You]) -->|goal| O{Orchestrator}
      O -->|task graph| E[Engine]
      subgraph Run [Per task]
        E --> I[Implementer]
        I --> V[(Checks)]
        V -->|pass| R[Reviewer]
        V -.->|fail| I
      end
      R -->|approved| M[Merge queue]
      M --> U
    ```

    ```mermaid
    sequenceDiagram
      autonumber
      actor You
      participant O as Orchestrator
      participant C as Codex
      participant CC as Claude Code
      You->>O: How should we split the work?
      O->>C: Draft the data model
      O->>CC: Stress-test the routing
      alt input disagrees
        C-->>O: Contract first
        CC-->>O: Evidence-based routing
      else agrees
        C-->>O: Same plan
      end
      Note over O: Folds both into one answer
      O-->>You: One answer + plan
    ```

    ```mermaid
    stateDiagram-v2
      [*] --> Planned
      Planned --> Running : approved
      Running --> Verifying
      Verifying --> Review : checks pass
      Verifying --> Running : retry
      Review --> Ready : approved
      Ready --> [*]
    ```

    ```chart
    {"type": "bar", "title": "First-try pass rate by kind", "unit": "%", "labels": ["Feature", "Architecture", "Tests", "UI"],
     "series": [{"name": "Claude Code", "values": [82, 64, 91, 70]}, {"name": "Codex", "values": [74, 88, 79, 85]}]}
    ```

    ```mermaid
    pie title Where review time goes
      "Persistence" : 42
      "Git operations" : 27
      "UI" : 18
      "Docs" : 13
    ```

    ### Rollout
    1. Ship serial execution first
       - keep the verified worktree loop
       - one writer per task
    2. Add parallel runs once write scopes are detected

    - [x] Orchestrator as a project setting
    - [ ] Risk paths as globs

    > Any new commit invalidates the previous verification and review.

    ```swift
    // Route by track record
    func pick(_ kind: WorkKind) -> ModelSelection {
        let best = records.max { $0.firstTry < $1.firstTry }
        return best?.selection ?? routing.route(for: kind).worker
    }
    ```
    """#, provider: .codex,
    consultations: [Consultation(provider: .claude, model: "opus", effort: "high", ask: "Stress-test the routing proposal: who should decide assignments?",
                                 reply: "Let the **engine** assign from its track record; the orchestrator only labels work.\n\n| Signal | Use |\n|---|---|\n| First-try pass | primary |\n| Repairs | tie-break |")],
    orchestration: "Asked Claude Code to stress-test the routing proposal.")

    /// Scrolls the tallest scroll view in the main window to a fraction of its height.
    static func scrollMain(to fraction: CGFloat) {
        guard let root = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true })?.contentView else { return }
        var found: [NSScrollView] = []
        func walk(_ v: NSView) { if let s = v as? NSScrollView { found.append(s) }; v.subviews.forEach(walk) }
        walk(root)
        guard let scroll = found.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
              let doc = scroll.documentView else { return }
        let range = max(0, doc.frame.height - scroll.contentView.bounds.height)
        let y = doc.isFlipped ? range * fraction : range * (1 - fraction)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Scrolls the tallest scroll view in the main window to its end.
    static func scrollMainToBottom() {
        guard let root = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true })?.contentView else { return }
        var found: [NSScrollView] = []
        func walk(_ v: NSView) { if let s = v as? NSScrollView { found.append(s) }; v.subviews.forEach(walk) }
        walk(root)
        guard let scroll = found.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
              let doc = scroll.documentView else { return }
        let y = doc.isFlipped ? max(0, doc.frame.height - scroll.contentView.bounds.height) : 0
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    static func snap(_ name: String, dir: String) {
        // Popovers draw in their own windows.
        for window in NSApp.windows where window.isVisible && String(describing: type(of: window)).contains("Popover") {
            if let view = window.contentView?.superview ?? window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + "-popover.png"))
            }
        }
        for window in NSApp.windows where window.isVisible && window.isSheet {
            if let view = window.contentView?.superview ?? window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + "-sheet.png"))
            }
        }
        let settings = name.contains("settings")
        guard let window = NSApp.windows.first(where: { settings ? ($0.identifier?.rawValue.contains("Settings") == true || $0.title.contains("Settings") || $0.title == "Agents" || $0.title == "Repository") : $0.identifier?.rawValue.hasPrefix("main") == true })
                ?? (settings ? NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") != true && $0.frame.width > 300 }) : nil),
              let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        let url = URL(fileURLWithPath: dir).appendingPathComponent(name + ".png")
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        if !isQuiet, let content = window.contentView, let r2 = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: r2)
            try? r2.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + "-content.png"))
            let info = "frame \(window.frame) contentLayout \(window.contentLayoutRect) contentView \(content.frame) safe \(content.safeAreaInsets) styleMask \(window.styleMask.rawValue) toolbar \(window.toolbar != nil) transparent \(window.titlebarAppearsTransparent) bg \(window.backgroundColor.description) title \(window.titleVisibility.rawValue) class \(type(of: window))\n"
            try? info.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        }
    }
}
#else
/// Release builds never snapshot themselves.
@MainActor enum DebugSnapshots {
    static var isSnapshotting: Bool { false }
    static var recordsDiagnostics: Bool { true }
    static var isQuiet: Bool { false }
    static var stillFrames: Bool { false }
    static func prepareQuietLaunch() {}
}
#endif

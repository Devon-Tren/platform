import AppKit
import SwiftUI
import PlatformKit

// VS Code's Quick Open and Command Palette, which are one box. ⌘P finds a file, chat or task by a few of its
// letters; ">" (⇧⌘P) lists every command with its shortcut, the ones used lately first; ":" (⌃G) goes to a line of
// the file in front; "?" lists these. "name:42" opens a file at line 42. ↑↓ move, ↩ opens, esc closes.

/// One command of the palette. `id` stays the same across launches, so the palette can list recent ones first.
struct PaletteCommand {
    let id: String
    /// "Category: Action", as VS Code names its commands.
    let title: String
    var keys = ""
    var icon = "command"
    let run: () -> Void
}

/// A row of the box.
struct QuickRow: Identifiable {
    enum Icon {
        case file(String)
        case symbol(String)
    }
    enum Outcome {
        case close(() -> Void)
        /// Keeps the box open with this text instead (a prefix, or Go to Line from the file list).
        case type(String)
    }
    let id: String
    let icon: Icon
    let title: AttributedString
    var detail = AttributedString()
    var keys = ""
    /// Shown on a group's first row, as VS Code labels "recently opened" and "other commands".
    var section: String?
    let outcome: Outcome
}

// MARK: - Fuzzy matching

/// Matches a query against a name the way Quick Open does: every letter in order, case ignored. A run of letters
/// together, or one at the start of a word ("qo" for QuickOpen, "tm" for TabMemory), scores higher.
enum Fuzzy {
    struct Match {
        var score: Int
        /// Positions of the matched bytes in the UTF-8 of the text.
        var hits: [Int]
    }

    static func lowered(_ bytes: [UInt8]) -> [UInt8] {
        bytes.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }
    }

    /// The query lowercased, without spaces.
    static func query(_ text: String) -> [UInt8] {
        lowered(Array(text.utf8)).filter { $0 != 32 }
    }

    /// `lower` is `text` lowercased (same length); `text` keeps its case for camelCase word starts.
    static func match(_ q: [UInt8], lower: [UInt8], text: [UInt8]) -> Match? {
        guard !q.isEmpty else { return Match(score: 0, hits: []) }
        guard q.count <= lower.count else { return nil }
        func starts(_ i: Int) -> Bool {
            if i == 0 { return true }
            let before = text[i - 1]
            if before == 47 || before == 95 || before == 45 || before == 46 || before == 32 || before == 58 { return true }
            return text[i] >= 65 && text[i] <= 90 && before >= 97 && before <= 122
        }
        // All the letters together: the best place is a word start, then the earliest.
        var best: Match?
        var i = 0
        while i + q.count <= lower.count {
            if lower[i] == q[0], Array(lower[i..<(i + q.count)]) == q {
                let score = 200 + q.count * 12 + (starts(i) ? 60 : 0) - min(i, 40)
                if best == nil || score > best!.score { best = Match(score: score, hits: Array(i..<(i + q.count))) }
                if starts(i) { break }
            }
            i += 1
        }
        if let best { return best }
        // In order, with gaps: each letter at the next word start that has it, else the next place.
        var hits: [Int] = []
        var score = 0
        var at = 0
        for (n, c) in q.enumerated() {
            var found: Int?
            var j = at
            let remaining = q.count - n - 1
            while j < lower.count - remaining {
                if lower[j] == c {
                    if found == nil { found = j }
                    if starts(j) { found = j; break }
                }
                j += 1
            }
            guard let index = found else { return nil }
            score += 4
            if starts(index) { score += 14 }
            if let last = hits.last, last == index - 1 { score += 10 }
            score -= min(index - at, 8)
            hits.append(index)
            at = index + 1
        }
        return Match(score: score, hits: hits)
    }

    /// `text` with the bytes at `hits` (offset by `base`) in the highlight colour, whole characters at a time.
    static func highlight(_ text: String, hits: [Int], base: Int = 0, color: Color, hitColor: Color) -> AttributedString {
        let marked = Set(hits.map { $0 - base })
        var out = AttributedString()
        var offset = 0
        var run = ""
        var runHit = false
        func flush() {
            guard !run.isEmpty else { return }
            var piece = AttributedString(run)
            piece.foregroundColor = runHit ? hitColor : color
            if runHit { piece.font = .system(size: 13, weight: .semibold) }
            out += piece
            run = ""
        }
        for ch in text {
            let width = String(ch).utf8.count
            let hit = (offset..<(offset + width)).contains { marked.contains($0) }
            if hit != runHit { flush(); runHit = hit }
            run.append(ch)
            offset += width
        }
        flush()
        return out
    }
}

// MARK: - Commands

extension AppModel {
    /// Everything the palette can run right now. Commands that can't run are left out, as VS Code hides them.
    func paletteCommands(openSettings: @escaping () -> Void) -> [PaletteCommand] {
        var list: [PaletteCommand] = []
        func add(_ id: String, _ title: String, keys: String = "", icon: String = "command", when: Bool = true,
                 _ run: @escaping () -> Void) {
            if when { list.append(PaletteCommand(id: id, title: title, keys: keys, icon: icon, run: run)) }
        }
        let file: String? = { if case .file(let path)? = activeTab { path } else { nil } }()
        let overview = gitOverview
        let busy = status.gitAction != nil

        add("go.file", "Go to File…", keys: "⌘ P", icon: "doc.text.magnifyingglass") { [weak self] in
            self?.quickOpen = QuickOpenRequest(text: "")
        }
        add("go.line", "Go to Line…", keys: "⌃ G", icon: "number", when: file != nil) { [weak self] in
            self?.quickOpen = QuickOpenRequest(text: ":")
        }

        add("chat.new", "Chat: New Chat", keys: "⌘ N", icon: "square.and.pencil") { [weak self] in
            guard let self else { return }
            if !hasRepository { generalChat = true; selection = .chat }
            newChat(in: activeThread?.folderID)
        }
        add("chat.focus", "Chat: Focus the Message Box", icon: "text.cursor", when: showsShell) { [weak self] in self?.revealChat() }
        add("chat.panel", chatPanelVisible ? "Chat: Hide Chat Beside Tabs" : "Chat: Show Chat Beside Tabs", keys: "⌥ ⌘ B",
            icon: "sidebar.right", when: !tabs.isEmpty) { [weak self] in
            guard let self else { return }
            if chatPanelVisible { chatPanelVisible = false } else { revealChat() }
        }
        add("chat.dictate", dictation.isActive ? "Chat: Keep Dictation" : "Chat: Dictate a Message", keys: "⇧ ⌘ D",
            icon: "mic", when: Dictation.isSupported) { [weak self] in self?.toggleDictation() }
        add("chat.importExport", "Chat: Import Chats from a Claude or ChatGPT Export…", icon: "square.and.arrow.down") { [weak self] in
            self?.openChatExport()
        }
        add("plan.review", "Plan: Review the Proposed Plan", icon: "list.bullet.rectangle", when: proposedPlan != nil) { [weak self] in
            self?.revealChat()
        }

        add("repo.open", "File: Open Repository…", keys: "⌘ O", icon: "folder") { [weak self] in self?.chooseRepository() }
        add("file.new", "File: New File…", keys: "⌥ ⌘ N", icon: "doc.badge.plus", when: hasRepository) { [weak self] in self?.newFile() }
        add("repo.import", "File: Import Project…", keys: "⇧ ⌘ I", icon: "square.and.arrow.down.on.square") { [weak self] in
            self?.openImport()
        }
        add("repo.clone", "File: Clone from GitHub…", icon: "arrow.down.to.line") { [weak self] in self?.openImport(.gitHub) }
        for path in status.recentRepositories where path != status.repositoryPath {
            add("repo.recent:" + path, "File: Open Recent › " + (path as NSString).lastPathComponent, icon: "clock.arrow.circlepath") {
                [weak self] in self?.send(.openRepository(path: path))
            }
        }
        add("repo.general", "File: General Chat — No Repository", icon: "bubble.left.and.bubble.right", when: hasRepository) {
            [weak self] in
            guard let self else { return }
            generalChat = true
            selection = .chat
            send(.closeRepository)
        }
        add("repo.close", "File: Close Repository", icon: "xmark.square", when: hasRepository) { [weak self] in
            self?.generalChat = false
            self?.send(.closeRepository)
        }
        if let root = status.repositoryPath {
            add("repo.reveal", "File: Reveal Repository in Finder", icon: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root)])
            }
            if let file {
                let full = (root as NSString).appendingPathComponent(file)
                add("file.reveal", "File: Reveal Active File in Finder", icon: "magnifyingglass") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: full)])
                }
                add("file.copyPath", "File: Copy Path of Active File", icon: "doc.on.doc") { Self.copy(full) }
                add("file.copyRelative", "File: Copy Relative Path of Active File", icon: "doc.on.doc") { Self.copy(file) }
                add("file.openDefault", "File: Open Active File in Its App", icon: "arrow.up.forward.app") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: full))
                }
            }
        }

        add("view.explorer", "View: Show Explorer", keys: "⇧ ⌘ E", icon: SideActivity.explorer.icon, when: hasRepository) {
            [weak self] in self?.show(.explorer, toggle: false)
        }
        add("view.search", "Search: Find in Files", keys: "⇧ ⌘ F", icon: SideActivity.search.icon, when: hasRepository) {
            [weak self] in self?.findInFiles()
        }
        add("view.chats", "View: Show Chats", keys: "⌘ 1", icon: SideActivity.chats.icon) { [weak self] in self?.show(.chats, toggle: false) }
        add("view.tasks", "View: Show Tasks", keys: "⌘ 2", icon: SideActivity.tasks.icon, when: hasRepository) { [weak self] in
            self?.show(.tasks, toggle: false)
        }
        add("view.git", "View: Show Source Control", keys: "⌘ 3", icon: SideActivity.git.icon, when: hasRepository) { [weak self] in
            self?.show(.git, toggle: false)
        }
        add("view.terminal", "View: Show Terminal", keys: "⌘ 4", icon: SideActivity.terminal.icon, when: hasRepository) {
            [weak self] in self?.show(.terminal, toggle: false)
        }
        add("view.artifacts", "View: Show Artifacts", keys: "⌘ 5", icon: SideActivity.artifacts.icon) { [weak self] in
            self?.show(.artifacts, toggle: false)
        }
        add("view.sidebar", "View: Toggle Side Bar", keys: "⌘ B", icon: "sidebar.left") { [weak self] in self?.sidebarVisible.toggle() }
        add("view.timeline", "View: Open the Plan Timeline", icon: "chart.bar.xaxis",
            when: hasRepository && ledger?.plans.isEmpty == false) { [weak self] in self?.open(.timeline, pinned: true) }
        add("view.report", "View: Open the Report", icon: "chart.line.uptrend.xyaxis", when: hasRepository) { [weak self] in
            self?.open(.report, pinned: true)
        }
        if let tab = activeTab {
            add("view.closeTab", "View: Close Tab", keys: "⌘ W", icon: "xmark") { [weak self] in self?.closeTab(tab) }
            add("view.keepTab", "View: Keep Tab Open", icon: "pin", when: previewTab == tab) { [weak self] in self?.pin(tab) }
            add("view.closeOthers", "View: Close Other Tabs", icon: "xmark.square", when: tabs.count > 1) { [weak self] in
                self?.closeOtherTabs(tab)
            }
        }
        add("view.closeAll", "View: Close All Tabs", icon: "xmark.square", when: !tabs.isEmpty) { [weak self] in self?.closeAllTabs() }
        add("view.reopen", "View: Reopen Closed Tab", keys: "⇧ ⌘ T", icon: "arrow.uturn.backward", when: !closedTabs.isEmpty) {
            [weak self] in self?.reopenClosedTab()
        }
        add("view.nextTab", "View: Next Tab", keys: "⌃ ⇥", icon: "arrow.right", when: tabs.count > 1) { [weak self] in
            self?.cycleTab(by: 1)
        }
        add("view.previousTab", "View: Previous Tab", keys: "⌃ ⇧ ⇥", icon: "arrow.left", when: tabs.count > 1) { [weak self] in
            self?.cycleTab(by: -1)
        }

        if hasRepository {
            add("git.refresh", "Git: Refresh", icon: "arrow.clockwise") { [weak self] in self?.send(.refreshGit) }
            if let o = overview {
                add("git.fetch", "Git: Fetch", icon: "arrow.down.circle", when: !busy && !o.remotes.isEmpty) { [weak self] in
                    self?.send(.runGit(.fetch))
                }
                add("git.pull", o.behind > 0 ? "Git: Pull \(o.behind) Commit\(o.behind == 1 ? "" : "s")" : "Git: Pull",
                    icon: "arrow.down", when: !busy && o.upstream != nil) { [weak self] in self?.send(.runGit(.pull)) }
                let canPush = !o.remotes.isEmpty && (o.upstream == nil || o.ahead > 0)
                add("git.push", o.upstream == nil ? "Git: Publish Branch…" : "Git: Push…", icon: "arrow.up",
                    when: !busy && canPush) { [weak self] in self?.confirmPush(o) }
            }
            add("terminal.run", "Terminal: Run a Command…", icon: "terminal") { [weak self] in self?.open(.terminal(nil), pinned: true) }
            if let task = selectedTask, task.status == .readyToMerge, !status.merging {
                add("tasks.merge", "Tasks: Merge \(task.definition.id) \(task.definition.title)", keys: "⇧ ⌘ M",
                    icon: "arrow.triangle.merge") { [weak self] in self?.send(.mergeTask(taskID: task.id)) }
            }
        }

        add("settings.open", "Preferences: Open Settings", keys: "⌘ ,", icon: "gearshape") { openSettings() }
        for tab in [SettingsTab.agents, .delegation, .commands, .remote] {
            add("settings." + tab.rawValue.lowercased(), "Preferences: \(tab.rawValue) Settings", icon: tab.icon) { [weak self] in
                self?.requestedSettingsTab = tab.rawValue
                openSettings()
            }
        }
        add("help.quickOpen", "Help: What Quick Open Can Do", icon: "questionmark.circle") { [weak self] in
            self?.quickOpen = QuickOpenRequest(text: "?")
        }
        return list
    }

    /// A push always asks first (Platform never pushes on its own, and never force-pushes).
    func confirmPush(_ o: GitOverview) {
        let branch = o.branch ?? "HEAD"
        let remote = o.upstream ?? "\(o.remotes.first(where: { $0.name == "origin" })?.name ?? o.remotes.first?.name ?? "origin")/\(branch)"
        let title = o.upstream == nil ? "Publish \(branch) to \(remote)?"
            : "Push \(o.ahead) commit\(o.ahead == 1 ? "" : "s") to \(remote)?"
        confirm = ConfirmRequest(title: title,
                                 message: "This sends your commits to the remote, where others can see them. Platform never force-pushes.",
                                 actionTitle: o.upstream == nil ? "Publish" : "Push", destructive: false) { [weak self] in
            self?.send(.runGit(.push))
        }
    }

    func noteCommandRun(_ id: String) {
        recentCommands.removeAll { $0 == id }
        recentCommands.insert(id, at: 0)
        if recentCommands.count > 30 { recentCommands.removeLast(recentCommands.count - 30) }
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - The box

/// Quick Open and the command palette, over the top of the window as in VS Code.
struct QuickOpenOverlay: View {
    @Environment(AppModel.self) private var model
    var top: CGFloat

    var body: some View {
        if let request = model.quickOpen {
            ZStack(alignment: .top) {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { model.quickOpen = nil }
                QuickOpenBox(request: request)
                    .id(request.id)
                    .padding(.top, top)
            }
            .transition(.opacity)
        }
    }
}

private struct QuickOpenBox: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let request: QuickOpenRequest
    @State private var text = ""
    @State private var rows: [QuickRow] = []
    @State private var selected = 0
    @State private var index: [Entry] = []
    @State private var monitor: Any?
    @FocusState private var focused: Bool

    /// A file of the repository, ready to match.
    struct Entry {
        let path: String
        let text: [UInt8]
        let lower: [UInt8]
        /// Where the file's name starts in `text`.
        let nameStart: Int
        let name: [UInt8]
        let nameLower: [UInt8]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: text.hasPrefix(">") ? "chevron.right" : "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 14)
                TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(Palette.textFaint))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.text)
                    .focused($focused)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.accent.opacity(0.55), lineWidth: 1))
            .padding(8)
            if !rows.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { n, row in
                                QuickRowView(row: row, selected: n == selected)
                                    .id(n)
                                    .onTapGesture { choose(n) }
                                    .onHover { if $0 { selected = n } }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                    }
                    .frame(maxHeight: 420)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: selected) { _, n in proxy.scrollTo(n) }
                }
            }
        }
        .frame(width: 640)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 26, y: 10)
        .onAppear {
            text = request.text
            if model.files == nil { model.refreshFiles() }
            buildIndex()
            refresh()
            focused = true
            caretToEnd()
            watchKeys()
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
        .onChange(of: text) { _, _ in refresh() }
        .onChange(of: model.files?.paths.count) { _, _ in buildIndex(); refresh() }
    }

    private var placeholder: String {
        if text.hasPrefix(">") { return "" }
        return model.hasRepository ? "Search files, chats and tasks by name  (> commands, : line, ? help)"
            : "Search chats by name  (> commands, ? help)"
    }

    // MARK: Keys

    /// ↑ ↓ (and ⌃P ⌃N) move, ↩ opens, esc closes; everything else types.
    private func watchKeys() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            let control = event.modifierFlags.contains(.control)
            let handled = MainActor.assumeIsolated { () -> Bool in
                switch code {
                case 125: move(1)
                case 126: move(-1)
                case 45 where control: move(1)
                case 35 where control: move(-1)
                case 36, 76: choose(selected)
                case 53: model.quickOpen = nil
                default: return false
                }
                return true
            }
            return handled ? nil : event
        }
    }

    /// The field selects all it holds when it takes focus; a ">" typed over by the first key would leave the
    /// commands, so the caret goes after it, as in VS Code.
    private func caretToEnd() {
        for delay in [0.05, 0.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.selectedRange().length > 0 else { return }
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            }
        }
    }

    private func move(_ step: Int) {
        guard !rows.isEmpty else { return }
        selected = (selected + step + rows.count) % rows.count
    }

    private func choose(_ n: Int) {
        guard rows.indices.contains(n) else { return }
        switch rows[n].outcome {
        case .type(let next):
            text = next
            caretToEnd()
        case .close(let run):
            model.quickOpen = nil
            run()
        }
    }

    // MARK: Results

    private func buildIndex() {
        index = (model.files?.paths ?? []).map { path in
            let bytes = Array(path.utf8)
            let slash = bytes.lastIndex(of: 47).map { $0 + 1 } ?? 0
            let lower = Fuzzy.lowered(bytes)
            return Entry(path: path, text: bytes, lower: lower, nameStart: slash,
                         name: Array(bytes[slash...]), nameLower: Array(lower[slash...]))
        }
    }

    private func refresh() {
        selected = 0
        if text.hasPrefix(">") {
            rows = commandRows(String(text.dropFirst()))
        } else if text.hasPrefix(":") {
            rows = lineRows(String(text.dropFirst()))
        } else if text.hasPrefix("?") {
            rows = helpRows()
        } else {
            rows = fileRows(text)
        }
    }

    private func plain(_ text: String, _ color: Color = Palette.text) -> AttributedString {
        var out = AttributedString(text)
        out.foregroundColor = color
        return out
    }

    private func commandRows(_ query: String) -> [QuickRow] {
        let commands = model.paletteCommands(openSettings: { openSettings() })
        let recent = model.recentCommands
        let rank = { (id: String) in recent.firstIndex(of: id) ?? Int.max }
        let q = Fuzzy.query(query)
        func row(_ c: PaletteCommand, _ hits: [Int], section: String?) -> QuickRow {
            QuickRow(id: c.id, icon: .symbol(c.icon),
                     title: Fuzzy.highlight(c.title, hits: hits, color: Palette.text, hitColor: Palette.accentBright),
                     keys: c.keys, section: section,
                     outcome: .close { [model] in
                         model.noteCommandRun(c.id)
                         c.run()
                     })
        }
        if q.isEmpty {
            let used = commands.filter { rank($0.id) != .max }.sorted { rank($0.id) < rank($1.id) }.prefix(6)
            let usedIDs = Set(used.map(\.id))
            let rest = commands.filter { !usedIDs.contains($0.id) }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return used.enumerated().map { n, c in row(c, [], section: n == 0 ? "recently used" : nil) }
                + rest.enumerated().map { n, c in row(c, [], section: n == 0 && !used.isEmpty ? "other commands" : nil) }
        }
        let scored: [(PaletteCommand, Fuzzy.Match)] = commands.compactMap { c in
            let bytes = Array(c.title.utf8)
            return Fuzzy.match(q, lower: Fuzzy.lowered(bytes), text: bytes).map { (c, $0) }
        }
        let sorted = scored.sorted { a, b in
            a.1.score != b.1.score ? a.1.score > b.1.score : rank(a.0.id) < rank(b.0.id)
        }
        if sorted.isEmpty {
            return [QuickRow(id: "none", icon: .symbol("questionmark.circle"), title: plain("No matching commands", Palette.textMuted),
                             outcome: .type(">"))]
        }
        return sorted.map { row($0.0, $0.1.hits, section: nil) }
    }

    private func lineRows(_ query: String) -> [QuickRow] {
        guard case .file(let path)? = model.activeTab else {
            return [QuickRow(id: "nofile", icon: .symbol("doc.text.magnifyingglass"),
                             title: plain("Open a file first, then go to one of its lines", Palette.textMuted),
                             detail: plain("Go to File…  ⌘P", Palette.textFaint), outcome: .type(""))]
        }
        let name = (path as NSString).lastPathComponent
        guard let line = Int(query.trimmingCharacters(in: .whitespaces)), line > 0 else {
            return [QuickRow(id: "hint", icon: .symbol("number"), title: plain("Type a line number to go to in \(name)", Palette.textMuted),
                             outcome: .type(":"))]
        }
        return [QuickRow(id: "line", icon: .file(path), title: plain("Go to line \(line)"), detail: plain(path, Palette.textFaint),
                         outcome: .close { [model] in model.goToLine(line) })]
    }

    private func helpRows() -> [QuickRow] {
        var help: [(String, String, String)] = []
        help.append(("…", model.hasRepository ? "Go to a file, chat or task by name" : "Go to a chat by name", ""))
        help.append((">", "Show and run commands", ">"))
        if model.hasRepository { help.append((":", "Go to a line in the file in front", ":")) }
        help.append(("?", "This list", "?"))
        return help.map { prefix, title, next in
            QuickRow(id: "help" + prefix, icon: .symbol("questionmark.circle"), title: plain(title),
                     detail: plain(prefix, Palette.accent), outcome: .type(next))
        }
    }

    private func fileRows(_ raw: String) -> [QuickRow] {
        // "name:42" opens the file at line 42, as in VS Code.
        var query = raw.trimmingCharacters(in: .whitespaces)
        var line: Int?
        if let colon = query.lastIndex(of: ":"), let n = Int(query[query.index(after: colon)...]), n > 0 {
            line = n
            query = String(query[..<colon])
        }
        let q = Fuzzy.query(query)
        let recent = model.recentFiles
        var out: [QuickRow] = []

        func fileRow(_ path: String, hits: [Int], section: String?) -> QuickRow {
            let slash = path.lastIndex(of: "/")
            let name = slash.map { String(path[path.index(after: $0)...]) } ?? path
            let folder = slash.map { String(path[..<$0]) } ?? ""
            let nameStart = folder.isEmpty ? 0 : folder.utf8.count + 1
            return QuickRow(id: "file:" + path, icon: .file(path),
                            title: Fuzzy.highlight(name, hits: hits, base: nameStart, color: Palette.text, hitColor: Palette.accentBright),
                            detail: Fuzzy.highlight(folder, hits: hits, color: Palette.textFaint, hitColor: Palette.lavenderGray),
                            section: section,
                            outcome: .close { [model] in
                                model.openFile(path, pinned: true, lines: line.map { $0...$0 })
                                if let line { model.goToLine(line) }
                            })
        }

        if q.isEmpty {
            let known = Set(index.map(\.path))
            let recents = recent.filter { known.isEmpty || known.contains($0) }.prefix(20)
            out += recents.enumerated().map { n, path in fileRow(path, hits: [], section: n == 0 ? "recently opened" : nil) }
            if out.isEmpty, model.hasRepository {
                out.append(QuickRow(id: "hint", icon: .symbol("doc.text.magnifyingglass"),
                                    title: plain("Type part of a file's name to find it", Palette.textMuted),
                                    detail: plain("> commands   : line   ? help", Palette.textFaint), outcome: .type("")))
            }
            out += chatRows(q, limit: model.hasRepository ? 0 : 8, section: "recent chats")
            return out
        }

        let rank = { (path: String) in recent.firstIndex(of: path) ?? Int.max }
        let pathQuery = q.contains(47)
        var scored: [(Entry, Int, [Int])] = []
        for entry in index {
            if !pathQuery, let m = Fuzzy.match(q, lower: entry.nameLower, text: entry.name) {
                scored.append((entry, m.score + 1_000, m.hits.map { $0 + entry.nameStart }))
            } else if let m = Fuzzy.match(q, lower: entry.lower, text: entry.text) {
                scored.append((entry, m.score, m.hits))
            }
        }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            let ra = rank(a.0.path), rb = rank(b.0.path)
            if ra != rb { return ra < rb }
            return a.0.text.count < b.0.text.count
        }
        out += scored.prefix(60).enumerated().map { n, s in fileRow(s.0.path, hits: s.2, section: n == 0 ? "files" : nil) }
        out += chatRows(q, limit: 6, section: "chats")
        out += taskRows(q, limit: 6)
        if out.isEmpty {
            out.append(QuickRow(id: "none", icon: .symbol("questionmark.circle"),
                                title: plain(model.files == nil && model.hasRepository ? "Reading the repository's files…" : "Nothing matches",
                                             Palette.textMuted),
                                detail: plain("> to search commands instead", Palette.textFaint), outcome: .type(">" + query)))
        }
        return out
    }

    private func chatRows(_ q: [UInt8], limit: Int, section: String) -> [QuickRow] {
        guard limit > 0 else { return [] }
        let threads = model.workspace.threads.sorted { $0.updatedAt > $1.updatedAt }
        var found: [(ChatThread, Fuzzy.Match)] = []
        for thread in threads {
            let bytes = Array(thread.title.utf8)
            if let m = Fuzzy.match(q, lower: Fuzzy.lowered(bytes), text: bytes) { found.append((thread, m)) }
        }
        if !q.isEmpty { found.sort { $0.1.score > $1.1.score } }
        return found.prefix(limit).enumerated().map { n, item in
            let (thread, m) = item
            return QuickRow(id: "chat:" + thread.id.uuidString, icon: .symbol("bubble.left"),
                            title: Fuzzy.highlight(thread.title, hits: m.hits, color: Palette.text, hitColor: Palette.accentBright),
                            detail: plain("\(model.workspace.folder(thread.folderID)?.name ?? "Chat") · \(Format.ago(thread.updatedAt)) ago",
                                          Palette.textFaint),
                            section: n == 0 ? section : nil,
                            outcome: .close { [model] in model.openChat(thread.id) })
        }
    }

    private func taskRows(_ q: [UInt8], limit: Int) -> [QuickRow] {
        guard let ledger = model.ledger else { return [] }
        var found: [(AgentTask, String, Fuzzy.Match)] = []
        for task in ledger.tasks.reversed() {
            let label = "\(task.definition.id) \(task.definition.title)"
            let bytes = Array(label.utf8)
            if let m = Fuzzy.match(q, lower: Fuzzy.lowered(bytes), text: bytes) { found.append((task, label, m)) }
        }
        found.sort { $0.2.score > $1.2.score }
        return found.prefix(limit).enumerated().map { n, item in
            let (task, label, m) = item
            return QuickRow(id: "task:" + task.id.uuidString, icon: .symbol("checklist"),
                            title: Fuzzy.highlight(label, hits: m.hits, color: Palette.text, hitColor: Palette.accentBright),
                            detail: plain(Self.words(task.status), Palette.textFaint),
                            section: n == 0 ? "tasks" : nil,
                            outcome: .close { [model] in model.openTask(task.id) })
        }
    }
}

extension QuickOpenBox {
    static func words(_ status: TaskStatus) -> String {
        switch status {
        case .queued: "waiting"
        case .running: "working"
        case .verifying: "checking"
        case .failed: "needs you"
        case .readyToMerge: "ready to merge"
        case .merged: "merged"
        }
    }
}

private struct QuickRowView: View {
    let row: QuickRow
    let selected: Bool

    var body: some View {
        HStack(spacing: 9) {
            switch row.icon {
            case .file(let path): FileIcon(path: path, size: 12.5).frame(width: 16)
            case .symbol(let name):
                Image(systemName: name).font(.system(size: 11.5)).foregroundStyle(selected ? Palette.accentBright : Palette.lavenderGray)
                    .frame(width: 16)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.title).font(.system(size: 13)).lineLimit(1)
                Text(row.detail).font(.system(size: 11.5)).lineLimit(1).truncationMode(.head)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            if let section = row.section {
                Text(section).font(.system(size: 11)).foregroundStyle(Palette.textFaint).fixedSize()
            }
            if !row.keys.isEmpty {
                HStack(spacing: 3) {
                    ForEach(Array(row.keys.split(separator: " ").enumerated()), id: \.offset) { _, key in
                        Text(key).font(.system(size: 10.5, weight: .medium, design: .monospaced)).foregroundStyle(Palette.lavenderGray)
                            .padding(.horizontal, 4).frame(minWidth: 18, minHeight: 17)
                            .background(Palette.base, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
                    }
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(selected ? Palette.accentWash : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(alignment: .leading) {
            if selected { RoundedRectangle(cornerRadius: 1).fill(Palette.accent).frame(width: 2, height: 16) }
        }
        .contentShape(Rectangle())
    }
}

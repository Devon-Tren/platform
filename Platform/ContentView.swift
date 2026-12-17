import AppKit
import SwiftUI
import PlatformKit

/// VS Code's frame around a chat-first app: title bar, activity bar, side bar, editor tabs, the chat, status bar.
/// While no tab is open the chat fills the window; once one is (a file, a task's changes, something an AI made), the
/// chat moves to a panel beside the tabs, the way Claude and ChatGPT show an artifact next to the conversation.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        // The content keeps out of the window's title-bar area (backgrounds still bleed into it), and the
        // title bar is drawn over that area last, at the height macOS gives it.
        GeometryReader { geo in
            let titleHeight = max(geo.safeAreaInsets.top, 28)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ActivityBar()
                    if model.sidebarVisible {
                        SideBar()
                            .frame(width: 276)
                            .background(Palette.raised)
                            .overlay(alignment: .trailing) { Rectangle().fill(Palette.edge).frame(width: 1) }
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    main
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Palette.base)
                }
                StatusBar()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) { TitleBar(height: titleHeight).offset(y: -titleHeight) }
            .overlay { QuickOpenOverlay(top: 6) }
            .animation(.easeOut(duration: 0.1), value: model.quickOpen?.id)
        }
        .background(Palette.chrome)
        .background(WindowChrome())
        .overlay(alignment: .bottomTrailing) { ToastStack().padding(.trailing, 16).padding(.bottom, 36) }
        .confirmOverlay(Binding(get: { model.confirm }, set: { model.confirm = $0 }))
        .sheet(isPresented: Binding(get: { model.showImport }, set: { model.showImport = $0 })) {
            ImportProjectSheet().environment(model).preferredColorScheme(.dark)
        }
        .tint(Palette.accent)
        .animation(.easeOut(duration: 0.16), value: model.sidebarVisible)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.hasRepository { model.send(.refreshGit) }
        }
        #if DEBUG
        .task { DebugSnapshots.runIfRequested(model, openSettings: { openSettings() }) }
        #endif
    }

    @ViewBuilder private var main: some View {
        if !model.showsShell {
            WelcomeView()
        } else if model.tabs.isEmpty {
            ChatView()
        } else {
            HStack(spacing: 0) {
                EditorArea()
                    .frame(minWidth: 360, maxWidth: .infinity)
                if model.chatPanelVisible {
                    PanelResizer()
                    ChatView()
                        .environment(\.inChatPanel, true)
                        .frame(width: model.chatPanelWidth)
                        .background(Palette.base)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.16), value: model.chatPanelVisible)
        }
    }
}

// MARK: - Title bar

struct TitleBar: View {
    @Environment(AppModel.self) private var model
    var height: CGFloat = 32

    var body: some View {
        ZStack {
            TitleBarDragArea()
            HStack(spacing: 6) {
                Spacer().frame(width: 76)
                Button { withAnimation { model.sidebarVisible.toggle() } } label: {
                    Image(systemName: "sidebar.left").font(.system(size: 12.5))
                }
                .buttonStyle(IconButtonStyle(size: 24))
                .help("Toggle side bar (⌘B)")
                Spacer()
                if model.showsShell, !model.tabs.isEmpty {
                    Button { withAnimation { model.chatPanelVisible.toggle() } } label: {
                        Image(systemName: "sidebar.right").font(.system(size: 12.5))
                            .foregroundStyle(model.chatPanelVisible ? Palette.accent : Palette.lavenderGray)
                    }
                    .buttonStyle(IconButtonStyle(size: 24))
                    .help(model.chatPanelVisible ? "Hide the chat (⌥⌘B)" : "Show the chat beside the tabs (⌥⌘B)")
                    .padding(.trailing, 8)
                }
            }
            HStack(spacing: 6) {
                RepositorySwitcher()
                Button { model.quickOpen = QuickOpenRequest(text: "") } label: {
                    Image(systemName: "magnifyingglass").font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(IconButtonStyle(size: 24))
                .help("Go to a file, chat or task (⌘P) · Show all commands (⇧⌘P)")
            }
            .padding(.leading, 30)
        }
        .frame(height: height)
        .background(Palette.chrome)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }
}

/// Empty title-bar space moves the window and double-clicks like a native title bar.
private struct TitleBarDragArea: View {
    var body: some View {
        if #available(macOS 15.0, *) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .simultaneousGesture(TapGesture(count: 2).onEnded { doubleClick() })
                .allowsWindowActivationEvents(true)
        } else {
            Color.clear
        }
    }

    /// Follows System Settings › Desktop & Dock › "Double-click a window's title bar to".
    private func doubleClick() {
        guard let window = NSApp.keyWindow else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.performMiniaturize(nil)
        case "None": break
        default: window.performZoom(nil)
        }
    }
}

/// The search-box-shaped control in the middle of the title bar, like VS Code's command center.
struct RepositorySwitcher: View {
    @Environment(AppModel.self) private var model
    @State private var hovered = false

    var body: some View {
        Menu {
            Button("Open Repository…") { model.chooseRepository() }
            Button("Import from Claude Code or Codex…") { model.openImport() }
            Button("Clone from GitHub…") { model.openImport(.gitHub) }
            if !model.status.recentRepositories.isEmpty {
                Section("Recent") {
                    ForEach(model.status.recentRepositories, id: \.self) { path in
                        Button((path as NSString).lastPathComponent + "   " + (path as NSString).abbreviatingWithTildeInPath) {
                            model.send(.openRepository(path: path))
                        }
                    }
                }
            }
            Divider()
            Button("General Chat — No Repository") {
                model.generalChat = true
                model.selection = .chat
                if model.hasRepository { model.send(.closeRepository) }
            }
            if model.hasRepository {
                if let path = model.status.repositoryPath {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                }
                Button("Close Repository") {
                    model.generalChat = false
                    model.send(.closeRepository)
                }
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: model.hasRepository ? "folder" : model.generalChat ? "bubble.left.and.bubble.right" : "folder.badge.plus")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.accent)
                Text(model.repositoryName ?? (model.generalChat ? "General chat" : "Open a repository"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(model.hasRepository ? Palette.text : Palette.textMuted)
                if let branch = model.status.currentBranch {
                    Text(branch).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.lavenderGray.opacity(0.8))
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Palette.lavenderGray.opacity(0.7))
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 280)
            .frame(height: 22)
            .background(hovered ? Palette.cardHover : Palette.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(hovered ? Palette.accent.opacity(0.45) : Palette.edge, lineWidth: 1))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(model.status.repositoryPath ?? "Open a git repository (⌘O)")
    }
}

// MARK: - Activity bar

struct ActivityBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 2) {
            ForEach(SideActivity.allCases, id: \.self) { a in
                item(a)
            }
            Spacer()
            SettingsLink {
                Image(systemName: "gearshape").font(.system(size: 17, weight: .light))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(ActivityButtonStyle(selected: false))
            .help("Settings (⌘,)")
            .padding(.bottom, 4)
        }
        .padding(.top, 4)
        .frame(width: 44)
        .background(Palette.chrome)
        .overlay(alignment: .trailing) { Rectangle().fill(Palette.hairline).frame(width: 1) }
    }

    private func item(_ a: SideActivity) -> some View {
        // Without a repository the side bar shows chats for every view that needs one.
        let shown: SideActivity = !model.hasRepository && model.activity.needsRepository ? .chats : model.activity
        let selected = model.sidebarVisible && shown == a
        return Button { withAnimation { model.show(a) } } label: {
            Image(systemName: a.icon).font(.system(size: 17, weight: .light))
                .frame(width: 44, height: 44)
                .overlay(alignment: .topTrailing) {
                    if let n = badge(a), n > 0 {
                        Text("\(n)").font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.onAccent)
                            .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                            .background(Palette.accent, in: Capsule())
                            // Up in the corner with a ring of the rail's colour, so it doesn't sit on the icon.
                            .background(Capsule().fill(Palette.chrome).padding(-2))
                            .padding(.top, 3).padding(.trailing, 2)
                    }
                }
        }
        .buttonStyle(ActivityButtonStyle(selected: selected))
        .disabled(a.needsRepository && !model.hasRepository)
        .opacity(a.needsRepository && !model.hasRepository ? 0.35 : 1)
        .help(a.needsRepository && !model.hasRepository ? "\(a.title) needs a repository" : a.title)
    }

    private func badge(_ a: SideActivity) -> Int? {
        switch a {
        case .explorer, .search: nil
        case .chats: model.proposedPlan == nil ? nil : 1
        case .tasks: model.readyToMergeCount + model.failedCount
        case .git: model.gitOverview.map { $0.changes.count }
        case .terminal: model.runningTerminalCount + (model.status.commandRequests?.count ?? 0)
        case .artifacts: nil
        }
    }
}

struct ActivityButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, selected: selected) }

    private struct Styled: View {
        let configuration: Configuration
        let selected: Bool
        @State private var hovered = false
        var body: some View {
            configuration.label
                .foregroundStyle(selected ? Palette.accentBright : (hovered ? Palette.text : Palette.lavenderGray.opacity(0.72)))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous).fill(selected ? Palette.accent : .clear)
                        .frame(width: 2).padding(.vertical, 9)
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

// MARK: - Side bar

struct SideBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if !model.hasRepository && model.activity == .artifacts {
                ArtifactsSidebar()
            } else if !model.hasRepository {
                // Without a repository the side bar shows chats: general chats and every repository's projects and
                // chats stay listed, so history never seems to vanish between projects.
                ChatsSidebar()
            } else {
                switch model.activity {
                case .explorer: ExplorerSidebar()
                case .search: SearchSidebar()
                case .chats: ChatsSidebar()
                case .tasks: TasksSidebar()
                case .git: SourceControlSidebar()
                case .terminal: TerminalSidebar()
                case .artifacts: ArtifactsSidebar()
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// "CHATS   + ⋯" — the uppercase header VS Code puts on every side bar view.
struct SideBarHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 2) {
            Text(title).font(.system(size: 11, weight: .semibold)).tracking(0.8).textCase(.uppercase)
                .foregroundStyle(Palette.lavenderGray)
            Spacer()
            trailing
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(height: 34)
    }
}

extension SideBarHeader where Trailing == EmptyView {
    init(title: String) { self.init(title: title) { EmptyView() } }
}

/// A collapsible section header inside a side bar ("▾ PROJECTS").
struct SectionHeader<Trailing: View>: View {
    let title: String
    @Binding var expanded: Bool
    var count: Int? = nil
    @ViewBuilder var trailing: Trailing
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button { withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() } } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 10)
                    Text(title).font(.system(size: 10.5, weight: .bold)).tracking(0.7).textCase(.uppercase)
                    if let count { Text("\(count)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Palette.textFaint) }
                    Spacer()
                }
                .foregroundStyle(hovered ? Palette.lavenderGray : Palette.lavenderGray.opacity(0.78))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if hovered { trailing }
        }
        .padding(.leading, 8).padding(.trailing, 6)
        .frame(height: 24)
        .onHover { hovered = $0 }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(title: String, expanded: Binding<Bool>, count: Int? = nil) {
        self.init(title: title, expanded: expanded, count: count) { EmptyView() }
    }
}

/// One line in a side bar list: flat, lavender wash when selected.
struct SideRowStyle: ButtonStyle {
    var selected: Bool
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, selected: selected) }

    private struct Styled: View {
        let configuration: Configuration
        let selected: Bool
        @State private var hovered = false
        var body: some View {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(selected ? Palette.accentWash : (hovered || configuration.isPressed ? Palette.accent.opacity(0.045) : .clear),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(alignment: .leading) {
                    if selected {
                        RoundedRectangle(cornerRadius: 1, style: .continuous).fill(Palette.accent)
                            .frame(width: 2).padding(.vertical, 5)
                    }
                }
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

// MARK: - Status bar

struct StatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            if model.showsShell {
                // VS Code's remote indicator: where you are, in the one solid block of the chrome.
                Button { model.show(model.hasRepository ? .explorer : .chats, toggle: false) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 9.5, weight: .bold))
                        Text(model.repositoryName ?? "General").font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    }
                    .foregroundStyle(Color.white.opacity(0.95))
                    .padding(.horizontal, 9).frame(height: 24)
                    .background(Palette.statusBlock)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.status.repositoryPath ?? "General chats: no repository")
                .padding(.leading, -6).padding(.trailing, 4)
            }
            if model.hasRepository {
                item { model.show(.git, toggle: false) } label: {
                    Image(systemName: "arrow.triangle.branch")
                    Text(model.status.currentBranch ?? "detached")
                    if let o = model.gitOverview, o.upstream != nil {
                        Text("↓\(o.behind) ↑\(o.ahead)").monospacedDigit()
                    }
                }
                .help("Source Control")
                if let changes = model.gitOverview?.changes.count, changes > 0 {
                    item { model.show(.git, toggle: false) } label: {
                        Circle().fill(Palette.sky).frame(width: 6, height: 6)
                        Text("\(changes) changed").monospacedDigit()
                    }
                    .help("\(changes) uncommitted change\(changes == 1 ? "" : "s") in your working tree")
                }
                if let plan = model.ledger?.activePlan {
                    let tasks = model.activePlanTasks
                    let merged = tasks.filter { $0.status == .merged }.count
                    let working = tasks.filter { $0.status == .running || $0.status == .verifying }
                    item { model.selection = .timeline } label: {
                        if working.isEmpty {
                            Image(systemName: "list.bullet.rectangle").foregroundStyle(Palette.accent)
                        } else {
                            Spinner(size: 9)
                        }
                        Text("\(merged)/\(tasks.count) merged").monospacedDigit()
                        if let first = working.first {
                            Text("· \(first.definition.id) \(first.status == .verifying ? "checking" : "working")").foregroundStyle(Palette.textFaint)
                        }
                    }
                    .help("Plan: \(plan.plan.goal)")
                }
                if let action = model.status.gitAction {
                    HStack(spacing: 5) { Spinner(size: 9); Text(action.progressLabel) }.padding(.horizontal, 8)
                }
                let problems = model.status.repositoryProblems
                if !problems.isEmpty {
                    item { model.show(.git, toggle: false) } label: {
                        Image(systemName: "exclamationmark.triangle")
                        Text("\(problems.count)")
                    }
                    .help(problems.joined(separator: "\n"))
                }
            }
            if let activity = model.status.activity {
                HStack(spacing: 6) {
                    Spinner(size: 9)
                    Text(activity).lineLimit(1)
                }
                .padding(.horizontal, 8)
            }
            Spacer(minLength: 8)
            if case .file(let path)? = model.activeTab {
                let kind = FileKind(path: path)
                if let picked = model.fileSelection[path] {
                    Text(picked.count == 1 ? "Ln \(picked.lowerBound)" : "Ln \(picked.lowerBound)–\(picked.upperBound)")
                        .monospacedDigit().padding(.horizontal, 7)
                }
                HStack(spacing: 5) {
                    FileIcon(path: path, size: 10.5)
                    Text(kind.language)
                }
                .padding(.horizontal, 7)
                Rectangle().fill(Palette.hairline).frame(width: 1, height: 12).padding(.horizontal, 4)
            }
            ForEach(model.status.agents.filter(\.canChat)) { agent in
                let quota = model.status.quotas?.first { $0.provider == agent.provider }
                HStack(spacing: 4) {
                    Circle().fill(agent.available ? Palette.pass : (agent.executablePath == nil ? Palette.textFaint : Palette.warn))
                        .frame(width: 6, height: 6)
                    Text(agent.displayName)
                    if let quota, quota.isLimited() || quota.tightest() != nil {
                        let pressure = quota.pressure()
                        Text(quota.isLimited() ? "limit" : "\(Int((pressure * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(pressure >= QuotaPolicy.divertAt ? Palette.fail
                                             : pressure >= QuotaPolicy.spareAt ? Palette.warn : Palette.textFaint)
                    }
                }
                .padding(.horizontal, 6)
                .help("\(agent.displayName)\(agent.version.map { " \($0)" } ?? "")\(agent.problem.map { "\n\($0)" } ?? "")"
                      + (quota.map { "\nUsage: \($0.summary()) (from \($0.source))" } ?? ""))
            }
            if model.attentionCount > 0 {
                item { model.show(.tasks, toggle: false) } label: {
                    Image(systemName: "bell.badge")
                    Text("\(model.attentionCount)")
                }
                .help("\(model.attentionCount) waiting for you")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Palette.lavenderGray.opacity(0.85))
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(Palette.chrome)
        .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }

    private func item<L: View>(_ action: @escaping () -> Void, @ViewBuilder label: () -> L) -> some View {
        Button(action: action) {
            HStack(spacing: 5) { label() }.padding(.horizontal, 7).frame(height: 24)
        }
        .buttonStyle(StatusItemStyle())
    }
}

struct StatusItemStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }
    private struct Styled: View {
        let configuration: Configuration
        @State private var hovered = false
        var body: some View {
            configuration.label
                .foregroundStyle(hovered ? Palette.accentBright : Palette.lavenderGray.opacity(0.85))
                .background(hovered ? Palette.accentWash : .clear)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

// MARK: - Empty states

/// A large faint < > behind empty screens, its two halves framing the content between them.
struct ChevronWatermark: View {
    var width: CGFloat = 760
    var body: some View {
        ChevronPair()
            .stroke(Palette.accent.opacity(0.065), style: StrokeStyle(lineWidth: width * 0.016, lineCap: .round, lineJoin: .round))
            .frame(width: width, height: width * 0.5)
            .accessibilityHidden(true)
    }
}

struct ChevronPair: Shape {
    func path(in r: CGRect) -> Path {
        let arm = r.width * 0.2
        var p = Path()
        p.move(to: CGPoint(x: r.minX + arm, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX, y: r.midY))
        p.addLine(to: CGPoint(x: r.minX + arm, y: r.maxY))
        p.move(to: CGPoint(x: r.maxX - arm, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
        p.addLine(to: CGPoint(x: r.maxX - arm, y: r.maxY))
        return p
    }
}

/// One "Action    ⌘K" line of the shortcut lists on empty screens.
struct ShortcutRow: View {
    let title: String
    let keys: String
    var action: (() -> Void)? = nil
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 24) {
            Text(title).foregroundStyle(hovered && action != nil ? Palette.accentBright : Palette.lavenderGray)
                .frame(width: 170, alignment: .trailing)
            HStack(spacing: 3) {
                ForEach(Array(keys.split(separator: " ").enumerated()), id: \.offset) { _, key in
                    Text(key).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Palette.lavenderGray)
                        .padding(.horizontal, 5).frame(minWidth: 20, minHeight: 19)
                        .background(Palette.card, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
                }
            }
            .frame(width: 130, alignment: .leading)
        }
        .font(.system(size: 12.5))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture { action?() }
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            ChevronWatermark(width: 820)
            VStack(spacing: 28) {
                VStack(spacing: 6) {
                    Text("Platform").font(.system(size: 26, weight: .semibold)).foregroundStyle(Palette.text)
                    Text("Your coding agents as one team: plans you approve, checks that must pass, a second AI's review.")
                        .font(.system(size: 13)).foregroundStyle(Palette.lavenderGray)
                }
                TeamReadiness()
                VStack(spacing: 9) {
                    ShortcutRow(title: "Open Repository", keys: "⌘ O") { model.chooseRepository() }
                    ShortcutRow(title: "General Chat", keys: "⌘ N") {
                        model.generalChat = true
                        model.selection = .chat
                        model.newChat()
                    }
                    ShortcutRow(title: "Import Project", keys: "⇧ ⌘ I") { model.openImport() }
                    ShortcutRow(title: "Clone from GitHub", keys: "") { model.openImport(.gitHub) }
                    ShortcutRow(title: "Show All Commands", keys: "⇧ ⌘ P") { model.quickOpen = QuickOpenRequest(text: ">") }
                    ShortcutRow(title: "Settings", keys: "⌘ ,")
                    ShortcutRow(title: "Toggle Side Bar", keys: "⌘ B")
                }
                if !model.status.recentRepositories.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Recent").sectionLabel().padding(.leading, 8).padding(.bottom, 2)
                        ForEach(model.status.recentRepositories.prefix(6), id: \.self) { path in
                            Button { model.send(.openRepository(path: path)) } label: {
                                HStack(spacing: 10) {
                                    Text((path as NSString).lastPathComponent).foregroundStyle(Palette.accent)
                                        .font(.system(size: 12.5, weight: .medium))
                                    Text((path as NSString).deletingLastPathComponent.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                        .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textFaint)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                            }
                            .buttonStyle(SideRowStyle(selected: false))
                        }
                    }
                    .frame(width: 420)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Which agents are ready, which are on this Mac but not added yet, and what to do when there are none.
private struct TeamReadiness: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let ready = model.status.agents.filter(\.available)
        let found = model.status.foundAgents ?? []
        VStack(spacing: 10) {
            if ready.isEmpty {
                Text(model.status.agents.isEmpty ? "Looking for coding agents on this Mac…" : "No coding agent is ready on this Mac yet.")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
                Text("Install and sign in to any agent CLI: Claude Code, Codex, Gemini CLI, Kimi Code, Qwen Code, Cursor, OpenCode, Goose or your own. Platform runs it with your own subscription.")
                    .font(.system(size: 12)).foregroundStyle(Palette.lavenderGray)
                    .multilineTextAlignment(.center).frame(maxWidth: 460)
            } else {
                HStack(spacing: 16) {
                    ForEach(ready) { agent in
                        HStack(spacing: 6) {
                            ProviderAvatar(provider: agent.provider, size: 14)
                            Text(agent.displayName).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text)
                        }
                    }
                }
                Text(ready.count == 1
                     ? "\(ready[0].displayName) plans, works and reviews its own changes. Add a second agent and they check each other's work."
                     : "They plan, work and review each other's changes. Open a repository and ask for something.")
                    .font(.system(size: 12)).foregroundStyle(Palette.lavenderGray)
                    .multilineTextAlignment(.center).frame(maxWidth: 460)
            }
            if !found.isEmpty || ready.isEmpty {
                Button(found.isEmpty ? "Agents…" : "Add \(ListFormatter.localizedString(byJoining: found.map(\.displayName)))…") {
                    model.requestedSettingsTab = SettingsTab.agents.rawValue
                    openSettings()
                }
                .buttonStyle(.secondary)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .background(Palette.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
    }
}

// MARK: - Toasts

struct ToastStack: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(model.toasts) { toast in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: toast.isError ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(toast.isError ? Palette.fail : Palette.accent)
                    Text(toast.message).font(.system(size: 12.5)).foregroundStyle(Palette.text)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .frame(maxWidth: 380, alignment: .leading)
                .background(Palette.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
                .overlay(alignment: .leading) {
                    Rectangle().fill(toast.isError ? Palette.fail : Palette.accent).frame(width: 2).padding(.vertical, 1)
                }
                .shadow(color: .black.opacity(0.5), radius: 14, y: 4)
                .onTapGesture { model.dismissToast(toast.id) }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.toasts.count)
    }
}

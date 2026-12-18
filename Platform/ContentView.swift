import AppKit
import SwiftUI
import PlatformKit

/// The window: a dark desk (the title bar and the team rail) with the work set on rounded islands — the side bar,
/// the tabs, the chat. While no tab is open the chat fills the main island; once one is (Home, a file, a task's
/// changes, something an AI made), the chat moves to its own island beside the tabs, the way Claude and ChatGPT show
/// an artifact next to the conversation. What used to sit in a status bar is a quiet line in the title bar.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    #if DEBUG
    @Environment(\.openSettings) private var openSettings
    #endif

    /// The gap between islands and round the window's edge.
    static let gap: CGFloat = 8

    var body: some View {
        // The content keeps out of the window's title-bar area (backgrounds still bleed into it), and the
        // title bar is drawn over that area last, at the height macOS gives it.
        GeometryReader { geo in
            let titleHeight = max(geo.safeAreaInsets.top, 28) + 6
            HStack(spacing: 0) {
                TeamRail()
                HStack(spacing: Self.gap) {
                    if model.sidebarVisible {
                        SideBar()
                            .frame(width: 268)
                            .island()
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    main
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.trailing, Self.gap)
            }
            .padding(.top, titleHeight - max(geo.safeAreaInsets.top, 28))
            .padding(.bottom, Self.gap)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) { TitleBar(height: titleHeight).offset(y: -max(geo.safeAreaInsets.top, 28)) }
            .overlay { QuickOpenOverlay(top: 6) }
            .animation(.easeOut(duration: 0.1), value: model.quickOpen?.id)
        }
        .background(Palette.chrome)
        .background(WindowChrome())
        .overlay(alignment: .bottomTrailing) { ToastStack().padding(.trailing, 20).padding(.bottom, 20) }
        .confirmOverlay(Binding(get: { model.confirm }, set: { model.confirm = $0 }))
        .sheet(isPresented: Binding(get: { model.showImport }, set: { model.showImport = $0 })) {
            ImportProjectSheet().environment(model).preferredColorScheme(.dark)
        }
        .tint(Palette.accent)
        .animation(.easeOut(duration: 0.18), value: model.sidebarVisible)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.hasRepository { model.send(.refreshGit) }
        }
        #if DEBUG
        .task { DebugSnapshots.runIfRequested(model, openSettings: { openSettings() }) }
        #endif
    }

    @ViewBuilder private var main: some View {
        if !model.showsShell {
            WelcomeView().island()
        } else if model.tabs.isEmpty {
            ChatView().island()
        } else {
            GeometryReader { geo in
                let chatWidth = Self.chatPanelWidth(model.chatPanelWidth, in: geo.size.width)
                HStack(spacing: 0) {
                    EditorArea()
                        .island()
                        .frame(minWidth: Self.editorMinimum, maxWidth: .infinity)
                    if model.chatPanelVisible {
                        PanelResizer(shown: chatWidth)
                        ChatView()
                            .environment(\.inChatPanel, true)
                            .island()
                            .frame(width: chatWidth)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .animation(.spring(response: 0.36, dampingFraction: 0.86), value: model.chatPanelVisible)
            }
        }
    }

    /// The narrowest the tabs get beside the chat.
    static let editorMinimum: CGFloat = 360

    /// The chat beside the tabs at the width you dragged it to, narrowed when the window is too small to fit both, so
    /// nothing runs past the window's edge.
    static func chatPanelWidth(_ wanted: Double, in available: CGFloat) -> CGFloat {
        max(PanelResizer.narrowest, min(CGFloat(wanted), available - editorMinimum - gap))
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
                TitleStatus()
                if model.showsShell, !model.tabs.isEmpty {
                    Button { withAnimation { model.chatPanelVisible.toggle() } } label: {
                        Image(systemName: "sidebar.right").font(.system(size: 12.5))
                            .foregroundStyle(model.chatPanelVisible ? Palette.accent : Palette.sage)
                    }
                    .buttonStyle(IconButtonStyle(size: 24))
                    .help(model.chatPanelVisible ? "Hide the chat (⌥⌘B)" : "Show the chat beside the tabs (⌥⌘B)")
                }
            }
            .padding(.trailing, 10)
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
        .overlay(alignment: .bottom) {
            // Runs along the bottom of the title bar while tasks are being written or checked.
            if model.activePlanTasks.contains(where: { $0.status == .running || $0.status == .verifying }) {
                WorkingLine().padding(.horizontal, 64).transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.3), value: model.activePlanTasks.contains { $0.status == .running || $0.status == .verifying })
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

/// The pill in the middle of the title bar: which repository (and branch) this window is on.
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
                    Text(branch).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.sage.opacity(0.8))
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Palette.sage.opacity(0.7))
            }
            .padding(.horizontal, 14)
            .frame(minWidth: 260)
            .frame(height: 24)
            .background(hovered ? Palette.cardHover : Palette.base, in: Capsule())
            .overlay(Capsule().strokeBorder(hovered ? Palette.structure : Palette.sage.opacity(0.12), lineWidth: 1))
            .animation(.easeOut(duration: 0.12), value: hovered)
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

/// "Chats   + ⋯" — the title over each side bar view.
struct SideBarHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 2) {
            Text(title).font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Palette.text)
            Spacer()
            trailing
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(height: 40)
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
                .foregroundStyle(hovered ? Palette.sage : Palette.sage.opacity(0.78))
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

/// One line in a side bar list: flat, the selection fill when selected.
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
                .background(selected ? Palette.selection : (hovered || configuration.isPressed ? Palette.card.opacity(0.75) : .clear),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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
            .stroke(Palette.structure.opacity(0.06), style: StrokeStyle(lineWidth: width * 0.016, lineCap: .round, lineJoin: .round))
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
            Text(title).foregroundStyle(hovered && action != nil ? Palette.accentBright : Palette.sage)
                .frame(width: 170, alignment: .trailing)
            HStack(spacing: 3) {
                ForEach(Array(keys.split(separator: " ").enumerated()), id: \.offset) { _, key in
                    Text(key).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Palette.sage)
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
                        .font(.system(size: 13)).foregroundStyle(Palette.sage)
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
                    .font(.system(size: 12)).foregroundStyle(Palette.sage)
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
                    .font(.system(size: 12)).foregroundStyle(Palette.sage)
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
                .background(Palette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.sage.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
                .onTapGesture { model.dismissToast(toast.id) }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.82), value: model.toasts.count)
    }
}

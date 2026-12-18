import AppKit
import SwiftUI
import PlatformKit

// MARK: - Editor area

/// VS Code's editor group: a row of tabs over whatever the tab in front shows. Files, task changes, artifacts, the
/// terminal, projects and reports open here, beside the chat.
struct EditorArea: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            TabStrip()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.base)
        }
    }

    @ViewBuilder private var content: some View {
        switch model.activeTab {
        case .project(let id)?:
            if let folder = model.workspace.folder(id) { ProjectView(folder: folder).id(id) } else { EditorEmpty() }
        case .task(let id)?:
            if let task = model.ledger?.task(id) { TaskDetailView(task: task).id(id) } else { EditorEmpty() }
        case .terminal(let id)?:
            if model.hasRepository { TerminalView(sessionID: id).id(id) } else { EditorEmpty() }
        case .artifact(let id)?:
            ArtifactView(artifactID: id)
        case .report?:
            ReportCardView()
        case .timeline?:
            PlanTimelineView()
        case .home?:
            HomeView()
        case .file(let path)?:
            FileView(path: path).id(path)
        case .chat?, nil:
            EditorEmpty()
        }
    }
}

private struct EditorEmpty: View {
    var body: some View {
        ZStack { ChevronWatermark(width: 520) }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Tabs

/// What a tab shows in its label: a title and an icon in the kind's colour.
struct TabInfo {
    enum Icon {
        case symbol(String, Color)
        case file(String)
        case dot(Color)
    }
    let title: String
    let icon: Icon
    var detail: String? = nil

    @MainActor init(_ tab: Selection, model: AppModel) {
        switch tab {
        case .chat:
            self.init(title: "Chat", icon: .symbol("bubble.left", Palette.accent))
        case .project(let id):
            self.init(title: model.workspace.folder(id)?.name ?? "Project", icon: .symbol("folder.fill", Palette.accent))
        case .task(let id):
            if let task = model.ledger?.task(id) {
                self.init(title: "\(task.definition.id) \(task.definition.title)", icon: .dot(Palette.color(for: task.status)),
                          detail: task.status.label)
            } else {
                self.init(title: "Task", icon: .dot(Palette.textFaint))
            }
        case .terminal(let id):
            let session = id.flatMap { id in model.terminals.first { $0.id == id } }
            self.init(title: session.map { String($0.command.prefix(28)) } ?? "Terminal", icon: .symbol("terminal", Palette.pass))
        case .artifact(let id):
            let artifact = id.flatMap { id in model.artifacts.first { $0.id == id } } ?? (id == nil ? model.artifacts.first : nil)
            self.init(title: artifact?.title ?? "Artifacts", icon: .symbol(artifact?.kind.icon ?? "square.on.square", Palette.warn),
                      detail: artifact?.kind.label)
        case .report:
            self.init(title: "Report card", icon: .symbol("chart.line.uptrend.xyaxis", Palette.sky))
        case .timeline:
            self.init(title: "Timeline", icon: .symbol("chart.bar.xaxis", Palette.sky))
        case .home:
            self.init(title: "Home", icon: .symbol("house", Palette.accent))
        case .file(let path):
            self.init(title: (path as NSString).lastPathComponent, icon: .file(path), detail: path)
        }
    }

    init(title: String, icon: Icon, detail: String? = nil) {
        self.title = title
        self.icon = icon
        self.detail = detail
    }
}

struct TabIconView: View {
    let icon: TabInfo.Icon
    var body: some View {
        switch icon {
        case .symbol(let name, let color):
            Image(systemName: name).font(.system(size: 11, weight: .medium)).foregroundStyle(color).frame(width: 16)
        case .file(let path):
            FileIcon(path: path, size: 12.5)
        case .dot(let color):
            Circle().fill(color).frame(width: 7, height: 7).frame(width: 16)
        }
    }
}

struct TabStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(model.tabs, id: \.self) { tab in
                            TabItem(tab: tab).id(tab)
                                .transition(.asymmetric(insertion: .scale(scale: 0.92).combined(with: .opacity), removal: .opacity))
                        }
                    }
                    .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.tabs)
                }
                .scrollIndicators(.never)
                .onChange(of: model.activeTab) { _, tab in
                    if let tab { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(tab) } }
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                if !model.chatPanelVisible {
                    Button { model.revealChat() } label: {
                        Label("Chat", systemImage: "bubble.left.and.text.bubble.right").font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(HeaderChipStyle())
                    .help("Show the chat beside the tabs (⌥⌘B)")
                }
                Menu {
                    if let tab = model.activeTab {
                        Button("Close") { model.closeTab(tab) }
                        Button("Close Others") { model.closeOtherTabs(tab) }.disabled(model.tabs.count < 2)
                    }
                    Button("Close All") { model.closeAllTabs() }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Palette.sage)
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("Tab actions")
            }
            .padding(.horizontal, 6)
        }
        .padding(.leading, 6)
        .frame(height: 40)
        .background(Palette.base)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }
}

private struct TabItem: View {
    @Environment(AppModel.self) private var model
    let tab: Selection
    @State private var hovered = false

    var body: some View {
        let info = TabInfo(tab, model: model)
        let active = model.activeTab == tab
        let preview = model.previewTab == tab
        HStack(spacing: 6) {
            TabIconView(icon: info.icon)
            Text(info.title)
                .font(.system(size: 12, weight: active ? .medium : .regular))
                .italic(preview)
                .foregroundStyle(active ? Palette.text : Palette.sage)
                .lineLimit(1)
                .frame(maxWidth: 200, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Button { model.closeTab(tab) } label: {
                Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(hovered ? Palette.text : Palette.sage)
                    .frame(width: 16, height: 16)
                    .background(hovered ? Palette.cardHover : .clear, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(active || hovered ? 1 : 0)
            .help("Close")
        }
        .padding(.leading, 10).padding(.trailing, 5)
        .frame(height: 28)
        .background(active ? Palette.selection : (hovered ? Palette.card.opacity(0.7) : .clear),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .animation(.easeOut(duration: 0.12), value: hovered)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture { model.open(tab) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.pin(tab) })
        .contextMenu {
            Button("Close") { model.closeTab(tab) }
            Button("Close Others") { model.closeOtherTabs(tab) }
            Button("Close All") { model.closeAllTabs() }
            if preview { Divider(); Button("Keep Open") { model.pin(tab) } }
            if case .file(let path) = tab, let root = model.status.repositoryPath {
                Divider()
                Button("Copy Path") { copy(path) }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: (root as NSString).appendingPathComponent(path))])
                }
            }
        }
        .help(info.detail ?? info.title)
    }
}

/// A small outlined chip for header actions ("Chat", "Ask").
struct HeaderChipStyle: ButtonStyle {
    var tint: Color = Palette.sage
    func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration, tint: tint) }
    private struct Styled: View {
        let configuration: Configuration
        let tint: Color
        @State private var hovered = false
        var body: some View {
            configuration.label
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(hovered ? Palette.accentBright : tint)
                .padding(.horizontal, 8).frame(height: 22)
                .background(hovered ? Palette.accentWash : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

// MARK: - Chat panel

/// The gap between the tabs' island and the chat's: drag it to make the chat wider or narrower. A short bar shows in
/// the gap while the pointer is over it.
struct PanelResizer: View {
    @Environment(AppModel.self) private var model
    /// The chat's width on screen, which a small window narrows below the width you set: a drag starts from it.
    var shown: CGFloat
    @State private var start: Double?
    @State private var hovered = false

    static let narrowest: CGFloat = 340
    static let widest: CGFloat = 760

    var body: some View {
        Color.clear
            .frame(width: ContentView.gap)
            .overlay {
                Capsule().fill(start != nil ? Palette.accent : Palette.structure)
                    .frame(width: 3, height: 36)
                    .opacity(hovered || start != nil ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: hovered)
            }
            .contentShape(Rectangle())
            .onHover { inside in
                hovered = inside
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let from = start ?? Double(shown)
                    if start == nil { start = from }
                    model.chatPanelWidth = min(Double(Self.widest), max(Double(Self.narrowest), from - value.translation.width))
                }
                .onEnded { _ in start = nil })
            .zIndex(1)
    }
}

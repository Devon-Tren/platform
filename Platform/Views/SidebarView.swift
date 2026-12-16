import AppKit
import SwiftUI
import PlatformKit

// MARK: - Chats and projects

/// ChatGPT/Claude-style list: projects (folders of chats with shared files and instructions), then recent chats.
struct ChatsSidebar: View {
    @Environment(AppModel.self) private var model
    @State private var projectsExpanded = true
    @State private var recentsExpanded = true
    @State private var openFolders: Set<UUID> = []
    @State private var renaming: UUID?
    @State private var newProject: NewProjectDraft?

    struct NewProjectDraft: Equatable {
        var name = ""
        var fromThread: UUID?
    }

    var body: some View {
        let ws = model.workspace
        VStack(spacing: 0) {
            SideBarHeader(title: "Chats") {
                Button { model.newChat() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.icon).help("New chat (⌘N)")
                Button { startProject(from: nil) } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.icon).help("New project")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    newChatRow.padding(.bottom, 8)

                    let elsewhere = model.otherWorkspaces
                    let projectCount = ws.folders.count + elsewhere.reduce(0) { $0 + $1.folders.count }
                    SectionHeader(title: "Projects", expanded: $projectsExpanded, count: projectCount == 0 ? nil : projectCount) {
                        Button { startProject(from: nil) } label: { Image(systemName: "plus").font(.system(size: 11)) }
                            .buttonStyle(IconButtonStyle(size: 20)).help("New project")
                    }
                    if projectsExpanded {
                        if let draft = newProject { NewProjectField(draft: draft, commit: commitProject, cancel: { newProject = nil }) }
                        if projectCount == 0 && newProject == nil {
                            Text("Group chats with shared instructions, files and AIs.")
                                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                .padding(.horizontal, 26).padding(.vertical, 4)
                        }
                        ForEach(ws.folders) { folder in
                            ProjectRow(folder: folder, open: binding(for: folder.id), renaming: $renaming)
                            if openFolders.contains(folder.id) {
                                let chats = ws.threads.filter { $0.folderID == folder.id }
                                ForEach(chats) { ChatRow(thread: $0, indent: 30, renaming: $renaming, newProject: startProject) }
                                if chats.isEmpty {
                                    Text("No chats yet").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                        .padding(.leading, 34).padding(.vertical, 3)
                                }
                            }
                        }
                        // Projects in other repositories (or general chats): still here, a click away.
                        ForEach(elsewhere) { place in
                            ForEach(place.folders) { folder in
                                ElsewhereProjectRow(place: place, folder: folder, open: binding(for: folder.id))
                                if openFolders.contains(folder.id) {
                                    let chats = place.threads.filter { $0.folderID == folder.id }
                                    ForEach(chats) { ElsewhereChatRow(place: place, thread: $0, indent: 30) }
                                    if chats.isEmpty {
                                        Text("No chats yet").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                            .padding(.leading, 34).padding(.vertical, 3)
                                    }
                                }
                            }
                        }
                    }

                    let recents = recentItems(ws, elsewhere)
                    SectionHeader(title: "Recents", expanded: $recentsExpanded, count: recents.isEmpty ? nil : recents.count)
                        .padding(.top, 10)
                    if recentsExpanded {
                        ForEach(recents) { item in
                            if let place = item.place {
                                ElsewhereChatRow(place: place, thread: item.thread, indent: 12)
                            } else {
                                ChatRow(thread: item.thread, indent: 12, renaming: $renaming, newProject: startProject)
                            }
                        }
                        if recents.isEmpty {
                            Text("No chats").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).padding(.horizontal, 26)
                        }
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
        .onChange(of: model.workspace.activeThreadID, initial: true) { _, id in
            if let id, let folder = model.workspace.thread(id)?.folderID { openFolders.insert(folder) }
        }
    }

    private var newChatRow: some View {
        Button { model.newChat() } label: {
            HStack(spacing: 9) {
                Image(systemName: "square.and.pencil").font(.system(size: 12.5)).foregroundStyle(Palette.accent).frame(width: 16)
                Text("New chat").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
                Spacer()
                Text("⌘N").font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 10).frame(height: 30)
        }
        .buttonStyle(SideRowStyle(selected: false))
    }

    /// A chat not in a project, here or in another workspace (`place`).
    struct RecentItem: Identifiable {
        let thread: ChatThread
        let place: WorkspaceSummary?
        var id: UUID { thread.id }
    }

    /// The open workspace's chats outside projects, and other workspaces' that were talked in, newest first.
    private func recentItems(_ ws: ChatWorkspace, _ elsewhere: [WorkspaceSummary]) -> [RecentItem] {
        let here = ws.threads.filter { $0.folderID == nil }.map { RecentItem(thread: $0, place: nil) }
        let there = elsewhere.flatMap { place in place.threads.filter { $0.folderID == nil }.map { RecentItem(thread: $0, place: place) } }
        return (here + there).sorted { $0.thread.updatedAt > $1.thread.updatedAt }
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(get: { openFolders.contains(id) },
                set: { if $0 { openFolders.insert(id) } else { openFolders.remove(id) } })
    }

    private func startProject(from thread: UUID?) {
        projectsExpanded = true
        newProject = NewProjectDraft(fromThread: thread)
    }

    private func commitProject(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { newProject = nil; return }
        if newProject?.fromThread == nil { model.openNextNewProject = true }
        model.send(.createFolder(name: trimmed, fromThread: newProject?.fromThread))
        newProject = nil
    }
}

private struct NewProjectField: View {
    @Environment(AppModel.self) private var model
    let draft: ChatsSidebar.NewProjectDraft
    let commit: (String) -> Void
    let cancel: () -> Void
    @State private var name = ""
    @FocusState private var focused: Bool
    /// Where the field is in the window, and the watcher for clicks outside it.
    @State private var frame: CGRect = .zero
    @State private var clicks: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 7) {
                Image(systemName: "folder").font(.system(size: 12)).foregroundStyle(Palette.accent).frame(width: 16)
                TextField("Project name", text: $name)
                    .textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.text)
                    .focused($focused)
                    .onSubmit { commit(name) }
                    .onExitCommand { cancel() }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(Palette.base, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Palette.accent.opacity(0.6), lineWidth: 1))
            Text(draft.fromThread == nil ? "Return to create · Esc to cancel" : "The chat moves into the new project · Esc to cancel")
                .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).padding(.leading, 4)
            if draft.fromThread == nil {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Or add one from").font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.textFaint)
                        .padding(.leading, 4).padding(.top, 6).padding(.bottom, 2)
                    source("Open a repository", symbol: "folder", tab: .open)
                    source("Import from Claude Code or Codex", symbol: "clock.arrow.circlepath", tab: .history)
                    source("Import from GitHub", symbol: "arrow.down.circle", tab: .gitHub)
                }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { frame = geo.frame(in: .global) }
                .onChange(of: geo.frame(in: .global)) { _, new in frame = new }
        })
        .onAppear {
            focused = true
            // Clicking elsewhere before naming it closes the field. Buttons and empty space on the Mac don't take the
            // text field's focus, so watching focus alone misses most of those clicks.
            clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
                if Self.isOutside(event, frame), name.trimmingCharacters(in: .whitespaces).isEmpty {
                    DispatchQueue.main.async { cancel() }
                }
                return event
            }
        }
        .onDisappear {
            if let clicks { NSEvent.removeMonitor(clicks) }
            clicks = nil
        }
        .onChange(of: focused) { _, f in if !f && name.isEmpty { cancel() } }
    }

    /// Opens Add a Project at that tab instead of making an empty project.
    private func source(_ title: String, symbol: String, tab: ImportTab) -> some View {
        Button {
            cancel()
            model.openImport(tab)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Palette.lavenderGray).frame(width: 16)
                Text(title).font(.system(size: 12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).frame(height: 24).contentShape(Rectangle())
        }
        .buttonStyle(SideRowStyle(selected: false))
    }

    /// Whether a click landed outside `frame` (in the window's SwiftUI coordinates, origin top left).
    private static func isOutside(_ event: NSEvent, _ frame: CGRect) -> Bool {
        guard let view = event.window?.contentView else { return true }
        let point = view.convert(event.locationInWindow, from: nil)
        return !frame.contains(CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y))
    }
}

private struct ProjectRow: View {
    @Environment(AppModel.self) private var model
    let folder: ChatFolder
    @Binding var open: Bool
    @Binding var renaming: UUID?
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        let selected = model.showsShell && model.selection == .project(folder.id)
        Button {
            model.openProject(folder.id)
            open = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Palette.textFaint)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 12, height: 20)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.12)) { open.toggle() } }
                Image(systemName: open ? "folder.fill" : "folder").font(.system(size: 12))
                    .foregroundStyle(selected ? Palette.accent : Palette.lavenderGray)
                if renaming == folder.id {
                    TextField("Name", text: $name).textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.text)
                        .focused($focused)
                        .onSubmit { commitRename() }
                        .onExitCommand { renaming = nil }
                        .onAppear { name = folder.name; focused = true }
                } else {
                    Text(folder.name).font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Palette.text : Palette.textSoft).lineLimit(1)
                }
                Spacer(minLength: 4)
                if !folder.files.isEmpty {
                    Text("\(folder.files.count)").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Palette.textFaint)
                        .help("\(folder.files.count) context file\(folder.files.count == 1 ? "" : "s")")
                }
            }
            .padding(.leading, 4).padding(.trailing, 8).frame(height: 28)
        }
        .buttonStyle(SideRowStyle(selected: selected))
        .contextMenu { menu }
    }

    @ViewBuilder private var menu: some View {
        Button("New Chat in Project") { model.newChat(in: folder.id) }
        Button("Add Files…") { model.addContextFiles(to: .folder(folder.id)) }
        Button("Rename") { renaming = folder.id }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.directory)]) }
        Divider()
        Button("Delete Project…") {
            let id = folder.id
            model.confirm = ConfirmRequest(title: "Delete “\(folder.name)”?",
                                           message: "Its instructions and context files are deleted. Its chats are kept and move to Recents.",
                                           actionTitle: "Delete project") { model.send(.deleteFolder(folderID: id)) }
        }
    }

    private func commitRename() {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty, t != folder.name {
            var f = folder
            f.name = t
            model.send(.updateFolder(f))
        }
        renaming = nil
    }
}

/// Where a project or chat from another workspace lives: the repository's name, or General.
private struct PlaceLabel: View {
    let place: WorkspaceSummary
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: place.repositoryPath == nil ? "bubble.left" : "arrow.triangle.branch").font(.system(size: 8.5))
            Text(place.name).lineLimit(1)
        }
        .font(.system(size: 10.5)).foregroundStyle(Palette.lavenderGray.opacity(0.62))
        .help(place.repositoryPath.map { "In \(($0 as NSString).abbreviatingWithTildeInPath). Opening it switches to that repository." }
              ?? "In general chats. Opening it leaves the repository that's open.")
    }
}

/// A project in another repository (or general chats): opening it switches there.
private struct ElsewhereProjectRow: View {
    @Environment(AppModel.self) private var model
    let place: WorkspaceSummary
    let folder: ChatFolder
    @Binding var open: Bool

    var body: some View {
        Button { model.openElsewhere(place, project: folder.id) } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Palette.textFaint)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 12, height: 20)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.12)) { open.toggle() } }
                Image(systemName: "folder").font(.system(size: 12)).foregroundStyle(Palette.lavenderGray.opacity(0.75))
                Text(folder.name).font(.system(size: 13)).foregroundStyle(Palette.lavenderGray).lineLimit(1)
                Spacer(minLength: 4)
                PlaceLabel(place: place)
            }
            .padding(.leading, 4).padding(.trailing, 8).frame(height: 28)
        }
        .buttonStyle(SideRowStyle(selected: false))
        .contextMenu { Button("Open in \(place.name)") { model.openElsewhere(place, project: folder.id) } }
    }
}

/// A chat in another repository (or general chats): opening it switches there with the chat open.
private struct ElsewhereChatRow: View {
    @Environment(AppModel.self) private var model
    let place: WorkspaceSummary
    let thread: ChatThread
    var indent: CGFloat = 12

    var body: some View {
        Button { model.openElsewhere(place, thread: thread.id) } label: {
            HStack(spacing: 6) {
                Text(thread.title).font(.system(size: 13)).foregroundStyle(Palette.lavenderGray).lineLimit(1)
                Spacer(minLength: 4)
                PlaceLabel(place: place)
            }
            .padding(.leading, indent).padding(.trailing, 8).frame(height: 28)
        }
        .buttonStyle(SideRowStyle(selected: false))
        .contextMenu { Button("Open in \(place.name)") { model.openElsewhere(place, thread: thread.id) } }
        .help("\(thread.title) · \(Format.ago(thread.updatedAt))")
    }
}

struct ChatRow: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    var indent: CGFloat = 12
    @Binding var renaming: UUID?
    let newProject: (UUID?) -> Void
    @State private var title = ""
    @State private var hovered = false
    @FocusState private var focused: Bool

    var body: some View {
        // The chat on screen: in the main area with no tabs open, or in the panel beside them.
        let selected = model.showsShell && (model.tabs.isEmpty || model.chatPanelVisible) && model.workspace.activeThreadID == thread.id
        let replying = model.status.replyingThreadID == thread.id && model.isBusy
        Button { model.openChat(thread.id) } label: {
            HStack(spacing: 6) {
                if renaming == thread.id {
                    TextField("Title", text: $title).textFieldStyle(.plain).font(.system(size: 13)).foregroundStyle(Palette.text)
                        .focused($focused)
                        .onSubmit { commitRename() }
                        .onExitCommand { renaming = nil }
                        .onAppear { title = thread.title; focused = true }
                } else {
                    Text(thread.title).font(.system(size: 13))
                        .foregroundStyle(selected ? Palette.text : Palette.textSoft).lineLimit(1)
                }
                Spacer(minLength: 4)
                if replying {
                    Spinner(size: 10)
                } else if hovered {
                    Menu { menu } label: {
                        Image(systemName: "ellipsis").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.lavenderGray)
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                } else if thread.messageCount > 0 {
                    Text(Format.ago(thread.updatedAt)).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Palette.textFaint)
                }
            }
            .padding(.leading, indent).padding(.trailing, 8).frame(height: 28)
        }
        .buttonStyle(SideRowStyle(selected: selected))
        .onHover { hovered = $0 }
        .contextMenu { menu }
        .help(thread.title)
    }

    @ViewBuilder private var menu: some View {
        Button("Rename") { renaming = thread.id }
        Menu("Move to Project") {
            ForEach(model.workspace.folders) { f in
                Button(f.name) { model.send(.moveChat(threadID: thread.id, folderID: f.id)) }
                    .disabled(f.id == thread.folderID)
            }
            if thread.folderID != nil {
                Divider()
                Button("Remove from Project") { model.send(.moveChat(threadID: thread.id, folderID: nil)) }
            }
            if model.workspace.folders.isEmpty { Text("No projects yet") }
        }
        Button("New Project from Chat…") { newProject(thread.id) }
        Divider()
        Button("Delete Chat…") {
            let id = thread.id
            model.confirm = ConfirmRequest(title: "Delete “\(thread.title)”?",
                                           message: "The chat's messages and attached files are deleted. This cannot be undone.",
                                           actionTitle: "Delete chat") { model.send(.deleteChat(threadID: id)) }
        }
    }

    private func commitRename() {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty, t != thread.title { model.send(.renameChat(threadID: thread.id, title: t)) }
        renaming = nil
    }
}

// MARK: - Tasks

struct TasksSidebar: View {
    @Environment(AppModel.self) private var model
    @State private var boardExpanded = true
    @State private var historyExpanded = false

    private static let order: [TaskStatus] = [.running, .verifying, .readyToMerge, .failed, .queued, .merged]

    var body: some View {
        VStack(spacing: 0) {
            SideBarHeader(title: "Tasks")
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if let plan = model.proposedPlan {
                        Button { model.openChat(plan.threadID ?? model.workspace.activeThreadID ?? UUID()) } label: {
                            HStack(spacing: 8) {
                                Circle().fill(Palette.accent).frame(width: 7, height: 7)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Plan awaiting review").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.text)
                                    Text(plan.plan.goal).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted).lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                        }
                        .buttonStyle(SideRowStyle(selected: false))
                        .padding(.bottom, 6)
                    }

                    Button { model.selection = .report } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "chart.line.uptrend.xyaxis").font(.system(size: 11.5)).foregroundStyle(Palette.accent)
                                .frame(width: 16)
                            Text("Report card").font(.system(size: 12.5))
                                .foregroundStyle(model.selection == .report ? Palette.text : Palette.textSoft)
                            Spacer()
                            if let rate = model.reportCard.overall.firstTryRate {
                                Text("\(Int((rate * 100).rounded()))% first try").font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                            }
                        }
                        .padding(.horizontal, 10).frame(height: 28)
                    }
                    .buttonStyle(SideRowStyle(selected: model.selection == .report))
                    .padding(.bottom, model.timelinePlan == nil ? 6 : 0)

                    if model.timelinePlan != nil {
                        Button { model.selection = .timeline } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "chart.bar.xaxis").font(.system(size: 11.5)).foregroundStyle(Palette.accent)
                                    .frame(width: 16)
                                Text("Plan timeline").font(.system(size: 12.5))
                                    .foregroundStyle(model.selection == .timeline ? Palette.text : Palette.textSoft)
                                Spacer()
                            }
                            .padding(.horizontal, 10).frame(height: 28)
                        }
                        .buttonStyle(SideRowStyle(selected: model.selection == .timeline))
                        .padding(.bottom, 6)
                    }

                    let tasks = model.activePlanTasks
                    SectionHeader(title: "Active plan", expanded: $boardExpanded, count: tasks.isEmpty ? nil : tasks.count)
                    if boardExpanded {
                        if tasks.isEmpty {
                            Text("No active plan. Describe a change in a chat and press ⇧⌘↩ to plan it.")
                                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                .padding(.horizontal, 26).padding(.vertical, 4)
                        } else if let goal = model.ledger?.activePlan?.plan.goal {
                            Text(goal).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted).lineLimit(3)
                                .padding(.horizontal, 26).padding(.bottom, 6)
                        }
                        ForEach(Self.order, id: \.self) { status in
                            let group = tasks.filter { $0.status == status }
                            if !group.isEmpty {
                                HStack(spacing: 6) {
                                    Circle().fill(Palette.color(for: status)).frame(width: 5, height: 5)
                                    Text(status.label).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Palette.textFaint)
                                    Text("\(group.count)").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                                }
                                .padding(.leading, 26).padding(.top, 6).padding(.bottom, 2)
                                ForEach(group, id: \.id) { TaskRow(task: $0) }
                            }
                        }
                    }

                    let history = model.historyTasks
                    if !history.isEmpty {
                        SectionHeader(title: "History", expanded: $historyExpanded, count: history.count).padding(.top, 10)
                        if historyExpanded { ForEach(history.reversed(), id: \.id) { TaskRow(task: $0) } }
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
    }
}

struct TaskRow: View {
    @Environment(AppModel.self) private var model
    let task: AgentTask
    var body: some View {
        let selected = model.selection == .task(task.id)
        Button { model.selection = .task(task.id) } label: {
            HStack(spacing: 8) {
                Text(task.definition.id).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.color(for: task.status))
                    .frame(width: 26, alignment: .leading)
                Text(task.definition.title).font(.system(size: 12.5)).foregroundStyle(selected ? Palette.text : Palette.textSoft).lineLimit(1)
                Spacer(minLength: 4)
                if task.status.isActive { Spinner(size: 10) }
            }
            .padding(.leading, 26).padding(.trailing, 8).frame(height: 26)
        }
        .buttonStyle(SideRowStyle(selected: selected))
        .help("\(task.definition.id) · \(task.status.label)\n\(task.definition.title)")
    }
}

// MARK: - Source control

struct SourceControlSidebar: View {
    @Environment(AppModel.self) private var model
    @State private var changesExpanded = true
    @State private var commitsExpanded = true
    @State private var remotesExpanded = false

    var body: some View {
        let o = model.gitOverview
        let busy = model.status.gitAction != nil
        VStack(spacing: 0) {
            SideBarHeader(title: "Source Control") {
                if busy { Spinner(size: 11).padding(.horizontal, 6) }
                Button { model.send(.refreshGit) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.icon).help("Refresh").disabled(busy)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if let o {
                        branch(o, busy: busy).padding(.horizontal, 8).padding(.bottom, 12)
                        ForEach(model.status.repositoryProblems, id: \.self) { problem in
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(Palette.warn)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(problem).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
                                    if problem == RepositoryProblem.noChecks {
                                        Button("Find Checks") { model.send(.detectCommands) }.buttonStyle(.secondary)
                                        StartAppMenu()
                                    }
                                }
                            }
                            .font(.system(size: 11.5)).padding(.horizontal, 14).padding(.bottom, 8)
                        }

                        SectionHeader(title: "Changes", expanded: $changesExpanded, count: o.changes.count)
                        if changesExpanded {
                            if o.changes.isEmpty {
                                Text("Working tree clean").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                    .padding(.horizontal, 26).padding(.vertical, 3)
                            }
                            ForEach(o.changes) { ChangeRow(change: $0) }
                        }

                        SectionHeader(title: "Commits", expanded: $commitsExpanded, count: nil).padding(.top, 10)
                        if commitsExpanded {
                            ForEach(o.commits) { CommitRow(commit: $0) }
                            if o.commits.isEmpty {
                                Text("No commits").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).padding(.horizontal, 26)
                            }
                        }

                        SectionHeader(title: "Remotes", expanded: $remotesExpanded, count: o.remotes.count).padding(.top, 10)
                        if remotesExpanded {
                            ForEach(o.remotes) { r in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(r.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text)
                                    Text(r.url).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.textFaint)
                                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                                }
                                .padding(.leading, 26).padding(.trailing, 8).padding(.vertical, 3)
                                .help(r.url)
                            }
                            if o.remotes.isEmpty {
                                Text("No remotes. Add one with git remote add.").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                    .padding(.horizontal, 26)
                            }
                        }
                        Text("Refreshed \(Format.time(o.refreshedAt))").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                            .padding(.horizontal, 14).padding(.top, 14)
                    } else {
                        HStack(spacing: 8) { Spinner(size: 11); Text("Reading repository…") }
                            .font(.system(size: 12)).foregroundStyle(Palette.textMuted).padding(14)
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
        .onAppear { model.send(.refreshGit) }
    }

    private func branch(_ o: GitOverview, busy: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(Palette.accent)
                Text(o.branch ?? "detached HEAD").font(.system(size: 12.5, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.text)
                if let up = o.upstream {
                    Image(systemName: "arrow.right").font(.system(size: 9)).foregroundStyle(Palette.textFaint)
                    Text(up).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textMuted).lineLimit(1)
                }
            }
            Text(syncLine(o)).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted)
            HStack(spacing: 6) {
                Button { model.send(.runGit(.fetch)) } label: { Label("Fetch", systemImage: "arrow.down.circle").labelStyle(.titleOnly) }
                    .buttonStyle(.secondary).disabled(busy || o.remotes.isEmpty)
                    .help("Download new commits from the remote without changing your files")
                Button { model.send(.runGit(.pull)) } label: {
                    Text(o.behind > 0 ? "Pull \(o.behind)" : "Pull")
                }
                .buttonStyle(.secondary).disabled(busy || o.upstream == nil)
                .help("Fast-forward to the upstream branch. Never merges or rebases.")
                if o.upstream == nil && !o.remotes.isEmpty {
                    Button("Publish") { confirmPush(o) }.buttonStyle(.primary).disabled(busy)
                        .help("Push this branch and set its upstream")
                } else {
                    Button(o.ahead > 0 ? "Push \(o.ahead)" : "Push") { confirmPush(o) }
                        .buttonStyle(.primary).disabled(busy || o.ahead == 0 || o.remotes.isEmpty)
                        .help("Push your commits. Platform never force-pushes.")
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.base, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
    }

    private func syncLine(_ o: GitOverview) -> String {
        if o.remotes.isEmpty { return "No remote configured" }
        guard o.upstream != nil else { return "Not published yet" }
        var parts: [String] = []
        if o.ahead > 0 { parts.append("\(o.ahead) to push") }
        if o.behind > 0 { parts.append("\(o.behind) to pull") }
        let sync = parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
        return sync + " · " + (o.lastFetch.map { "fetched \(Format.ago($0)) ago" } ?? "never fetched")
    }

    private func confirmPush(_ o: GitOverview) {
        let branch = o.branch ?? "HEAD"
        let remote = o.upstream ?? "\(o.remotes.first(where: { $0.name == "origin" })?.name ?? o.remotes.first?.name ?? "origin")/\(branch)"
        let title = o.upstream == nil ? "Publish \(branch) to \(remote)?"
            : "Push \(o.ahead) commit\(o.ahead == 1 ? "" : "s") to \(remote)?"
        model.confirm = ConfirmRequest(title: title,
                                       message: "This sends your commits to the remote, where others can see them. Platform never force-pushes.",
                                       actionTitle: o.upstream == nil ? "Publish" : "Push", destructive: false) {
            model.send(.runGit(.push))
        }
    }
}

private struct ChangeRow: View {
    @Environment(AppModel.self) private var model
    let change: GitOverview.Change

    var body: some View {
        let name = (change.path as NSString).lastPathComponent
        let dir = (change.path as NSString).deletingLastPathComponent
        HStack(spacing: 7) {
            Image(systemName: icon).font(.system(size: 11)).foregroundStyle(Palette.textFaint).frame(width: 14)
            Text(name).font(.system(size: 12.5)).foregroundStyle(change.code == "D" ? Palette.textMuted : Palette.textSoft)
                .strikethrough(change.code == "D", color: Palette.textFaint).lineLimit(1).layoutPriority(1)
            if !dir.isEmpty {
                Text(dir).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 4)
            if change.staged {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.textFaint).help("Staged")
            }
            // Untracked files read "U" as in other editors, so a conflict (git's own "U") reads "C".
            Text(change.code == "?" ? "U" : change.code == "U" ? "C" : change.code)
                .font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(color).frame(width: 12)
        }
        .padding(.leading, 26).padding(.trailing, 8).frame(height: 24)
        .contentShape(Rectangle())
        .help("\(label) · \(change.path)")
        .contextMenu {
            if let root = model.status.repositoryPath {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root).appendingPathComponent(change.path)])
                }
            }
            Button("Copy Path") { copy(change.path) }
        }
    }

    private var icon: String { change.code == "D" ? "doc" : "doc.text" }
    private var color: Color {
        switch change.code {
        case "A", "?": Palette.pass
        case "D": Palette.fail
        case "U": Palette.warn
        default: Palette.accent
        }
    }
    private var label: String {
        switch change.code {
        case "A": "Added"
        case "D": "Deleted"
        case "R": "Renamed"
        case "U": "Conflict"
        case "?": "Untracked"
        default: "Modified"
        }
    }
}

private struct CommitRow: View {
    let commit: GitOverview.Commit

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .strokeBorder(commit.unpushed ? Palette.accent : Palette.textFaint, lineWidth: 1.5)
                .background(Circle().fill(commit.unpushed ? Palette.accent : .clear))
                .frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 1) {
                Text(commit.subject).font(.system(size: 12.5)).foregroundStyle(Palette.textSoft).lineLimit(1)
                HStack(spacing: 6) {
                    Text(String(commit.sha.prefix(7))).font(.system(size: 10.5, design: .monospaced))
                    Text(commit.author).lineLimit(1)
                    Text(Format.ago(commit.date))
                }
                .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 26).padding(.trailing, 8).padding(.vertical, 3)
        .contentShape(Rectangle())
        .help("\(commit.subject)\n\(commit.sha)\n\(commit.author) · \(commit.date.formatted())\(commit.unpushed ? "\nNot pushed yet" : "")")
        .contextMenu {
            Button("Copy SHA") { copy(commit.sha) }
            Button("Copy Subject") { copy(commit.subject) }
        }
    }
}

@MainActor func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

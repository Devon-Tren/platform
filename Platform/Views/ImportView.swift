import AppKit
import SwiftUI
import PlatformKit

/// The parts of the Add a Project sheet.
enum ImportTab: String, CaseIterable, Identifiable {
    case open, history, gitHub

    var id: String { rawValue }
    var title: String {
        switch self {
        case .open: "Open a Repository"
        case .history: "Claude Code & Codex"
        case .gitHub: "GitHub"
        }
    }
    var symbol: String {
        switch self {
        case .open: "folder"
        case .history: "clock.arrow.circlepath"
        case .gitHub: "arrow.down.circle"
        }
    }
}

/// Import a folder Claude Code or Codex worked in. Platform makes its own project from it: the
/// repository (or a general project when the folder has no git), their memory and recent sessions
/// as context files, and the AIs that will work on it. Other folders' history (another app's project for
/// the same work) can be merged in, and the whole can go into a project that already exists.
struct ImportProjectSheet: View {
    @Environment(AppModel.self) private var model
    @State private var selectedPath: String?
    @State private var extra: [ImportableProject] = []
    @State private var query = ""
    @State private var participants: [ModelSelection] = []
    @State private var includeMemory = true
    @State private var includeSessions = true
    @State private var sessionLimit = 6
    /// Folders merged into the selected one, in the order they were picked.
    @State private var mergePaths: [String] = []
    @State private var showAllOthers = false
    /// nil: the selected folder's own project. Otherwise an existing project in the open workspace.
    @State private var destination: UUID?

    private var everything: [ImportableProject] {
        extra + model.importables.filter { p in !extra.contains { $0.path == p.path } }
    }

    /// The selected folder first, then the ones merged into it.
    private var chosen: [ImportableProject] {
        guard let selected else { return [] }
        return [selected] + mergePaths.compactMap { path in path == selected.path ? nil : everything.first { $0.path == path } }
    }

    private var target: ChatFolder? { model.workspace.folder(destination) }

    private var projects: [ImportableProject] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? everything : everything.filter { project in
            project.name.lowercased().contains(q) || project.path.lowercased().contains(q)
                || (project.appProjects ?? []).contains { $0.name.lowercased().contains(q) }
        }
    }

    private var selected: ImportableProject? {
        projects.first { $0.path == selectedPath } ?? (selectedPath == nil ? projects.first : nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar.padding(.horizontal, 20)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            switch model.importTab {
            case .open:
                OpenRepositoryPane { path in
                    selectedPath = path
                    model.showImportTab(.history)
                }
            case .history:
                if let export = model.chatExport {
                    ChatExportPane(export: export)
                } else {
                    HStack(spacing: 0) {
                        list.frame(width: 300)
                        Rectangle().fill(Palette.hairline).frame(width: 1)
                        detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Rectangle().fill(Palette.hairline).frame(height: 1)
                    footer
                }
            case .gitHub:
                GitHubPane()
            }
        }
        .frame(width: 900, height: 640)
        .background(Palette.base)
        .toggleStyle(.lavender)
        .onAppear { if participants.isEmpty { participants = model.defaultImportAIs } }
        .onChange(of: selected?.path) { _, path in
            mergePaths.removeAll { $0 == path }
            showAllOthers = false
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Add a project").font(.system(size: 16, weight: .semibold)).foregroundStyle(Palette.text)
                // Two lines kept for every tab, so the tabs don't jump when switching.
                Text(headerText)
                    .font(.system(size: 12)).foregroundStyle(Palette.textMuted).lineLimit(2)
                    .frame(height: 32, alignment: .topLeading)
            }
            Spacer()
            Button { model.showImport = false } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)) }
                .buttonStyle(.icon).keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 12)
    }

    private var headerText: String {
        switch model.importTab {
        case .open:
            "A git repository on this Mac. Platform plans, runs and merges work in it, each task in its own worktree."
        case .history:
            "Folders Claude Code and Codex have worked in on this Mac, with their history as context; both apps' projects for the same work can merge into one. A project that only lives in the Claude app or ChatGPT comes in from the data export they let you download."
        case .gitHub:
            "Your repositories on GitHub, through the GitHub CLI's sign-in. Platform clones one into a folder you pick and opens it; your token stays with the CLI."
        }
    }

    private var tabBar: some View {
        HStack(spacing: 22) {
            ForEach(ImportTab.allCases) { tab in
                let on = model.importTab == tab
                Button { model.showImportTab(tab) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.symbol).font(.system(size: 11.5))
                        Text(tab.title).font(.system(size: 13, weight: on ? .semibold : .medium))
                    }
                    .foregroundStyle(on ? Palette.accentBright : Palette.textMuted)
                    .padding(.bottom, 9)
                    .overlay(alignment: .bottom) { Capsule().fill(on ? Palette.accent : .clear).frame(height: 2) }
                    .fixedSize()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                TextField("Filter", text: $query).textFieldStyle(.plain).font(.system(size: 12.5))
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
            .padding(12)
            if model.scanningImports && model.importables.isEmpty {
                VStack(spacing: 10) {
                    Spinner(size: 14)
                    Text("Reading Claude Code and Codex histories…").font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if projects.isEmpty {
                Text(query.isEmpty ? "Nothing found. Choose a folder instead." : "No match.")
                    .font(.system(size: 12)).foregroundStyle(Palette.textFaint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(projects) { project in
                            Button { selectedPath = project.path } label: { row(project) }
                                .buttonStyle(SideRowStyle(selected: project.path == selected?.path))
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .scrollIndicators(.never)
            }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack(spacing: 8) {
                Button { chooseFolder() } label: { Label("Choose Folder…", systemImage: "folder").fixedSize() }
                    .buttonStyle(.secondary)
                Button { model.openChatExport() } label: {
                    HStack(spacing: 6) {
                        if model.readingExport { Spinner(size: 10) } else { Image(systemName: "shippingbox") }
                        Text(model.readingExport ? "Reading…" : "App Export…")
                    }
                    .fixedSize()
                }
                .buttonStyle(.secondary)
                .disabled(model.readingExport)
                .help("A project that only lives in the Claude app or ChatGPT (Codex): open the data export the app sends you")
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Palette.raised.opacity(0.5))
    }

    private func row(_ project: ImportableProject) -> some View {
        HStack(spacing: 10) {
            Image(systemName: project.isGitRepository ? "folder" : "folder.badge.questionmark")
                .font(.system(size: 13)).foregroundStyle(Palette.lavenderGray).frame(width: 18)
                .help(project.isGitRepository ? "A Git repository" : "Not a Git repository yet: it can join your general chats, but plans need Git")
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1)
                Text(subtitle(project)).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                    .lineLimit(1).truncationMode(project.appProjects == nil ? .middle : .tail)
            }
            Spacer(minLength: 4)
            if mergePaths.contains(project.path) {
                Image(systemName: "arrow.triangle.merge").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Palette.accent)
                    .help("Merged into \(selected?.name ?? "the selected project")")
            }
            HStack(spacing: 3) { ForEach(project.sources, id: \.self) { ProviderAvatar(provider: $0, size: 15) } }
            Text(project.lastActive > .distantPast ? Format.ago(project.lastActive) : "")
                .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).lineLimit(1).frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 8).frame(height: 44)
    }

    /// What happens to the folder's CLAUDE.md or AGENTS.md.
    private func instructionsNote(_ project: ImportableProject) -> String {
        let files = project.instructionFiles
        guard !files.isEmpty else { return "No CLAUDE.md or AGENTS.md in the folder." }
        let names = files.joined(separator: " and ")
        if project.isGitRepository {
            return "The AIs read \(names) straight from the repository."
        }
        return "\(names) \(files.count == 1 ? "is" : "are") copied into the project."
    }

    /// The app's own name for the project when it has one, else the folder.
    private func subtitle(_ project: ImportableProject) -> String {
        if let app = project.appProjects?.first { return "\(app.source.displayName) · \(app.name)" }
        return (project.path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if let project = selected {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(project.name).font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                        Text((project.path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Palette.textFaint).textSelection(.enabled)
                        HStack(spacing: 6) {
                            tag(project.isGitRepository ? "Git repository — plan, run and merge" : "No git — chats only", symbol: project.isGitRepository ? "arrow.triangle.branch" : "bubble.left")
                            ForEach(project.sources, id: \.self) { tag($0.displayName, symbol: nil) }
                            ForEach(project.appProjects ?? [], id: \.self) { tag("\($0.source.displayName) project “\($0.name)”", symbol: "folder") }
                        }
                        if let checkouts = project.checkouts, !checkouts.isEmpty {
                            Text("Includes sessions from \(checkouts.count) worktree checkout\(checkouts.count == 1 ? "" : "s") of this repository.")
                                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                        }
                    }
                    let memoryCount = chosen.reduce(0) { $0 + $1.memoryFiles.count }
                    let sessionCount = chosen.reduce(0) { $0 + $1.sessions.count }
                    section("What comes with it") {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle(isOn: $includeMemory) {
                                Text("Claude Code memory · \(memoryCount) file\(memoryCount == 1 ? "" : "s")")
                            }
                            .disabled(memoryCount == 0)
                            HStack {
                                Toggle(isOn: $includeSessions) {
                                    Text("Recent sessions · \(sessionCount) found")
                                }
                                .disabled(sessionCount == 0)
                                Spacer()
                                MenuPicker(selection: $sessionLimit, options: [3, 6, 12]) { "Last \($0) per AI" }.frame(width: 140)
                                    .disabled(!includeSessions || sessionCount == 0)
                            }
                            Text(instructionsNote(project))
                                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                            Text("Plus an overview: the folder's layout and the start of its README.")
                                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                        }
                    }
                    if !project.sessions.isEmpty {
                        section("History") {
                            VStack(spacing: 0) {
                                ForEach(project.sessions.prefix(6)) { session in
                                    HStack(spacing: 8) {
                                        ProviderAvatar(provider: session.source, size: 15)
                                        Text(session.title).font(.system(size: 12.5)).foregroundStyle(Palette.text).lineLimit(1)
                                        Spacer()
                                        Text(session.updatedAt.formatted(date: .abbreviated, time: .omitted))
                                            .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                                    }
                                    .padding(.horizontal, 10).frame(height: 30)
                                }
                            }
                            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                        }
                    }
                    mergeSection(project)
                    destinationSection(project)
                    if target == nil {
                        section("AIs on this project") {
                            ProjectAIsEditor(participants: participants) { participants = $0 }
                        }
                    }
                }
                .padding(20)
            }
            .scrollIndicators(.never)
        } else {
            ZStack {
                ChevronWatermark(width: 420)
                Text("Pick a project, or choose a folder.").font(.system(size: 13)).foregroundStyle(Palette.textMuted)
            }
        }
    }

    /// Other folders whose history joins this project: another app's project for the same work, likely ones first.
    @ViewBuilder private func mergeSection(_ project: ImportableProject) -> some View {
        let others = everything.filter { $0.path != project.path }
            .sorted { a, b in
                let ka = project.kinship(with: a), kb = project.kinship(with: b)
                return ka != kb ? ka > kb : a.lastActive > b.lastActive
            }
        if !others.isEmpty {
            let likely = others.filter { project.kinship(with: $0) > 0 || mergePaths.contains($0.path) }
            let shown = showAllOthers ? others : likely
            section("Bring in history from") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Another app's project for the same work, in a different folder: its sessions, memory and overview join this one, so both apps' history is in one place.")
                        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
                    if !shown.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(shown) { other in
                                Toggle(isOn: Binding(
                                    get: { mergePaths.contains(other.path) },
                                    set: { on in
                                        mergePaths.removeAll { $0 == other.path }
                                        if on { mergePaths.append(other.path) }
                                    })) {
                                    HStack(spacing: 8) {
                                        HStack(spacing: -4) { ForEach(other.sources, id: \.self) { ProviderAvatar(provider: $0, size: 15) } }
                                            .frame(width: 28, alignment: .leading)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(other.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1)
                                            Text(subtitle(other)).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                                                .lineLimit(1).truncationMode(other.appProjects == nil ? .middle : .tail)
                                        }
                                        Spacer(minLength: 4)
                                        Text("\(other.sessions.count) session\(other.sessions.count == 1 ? "" : "s")")
                                            .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                                    }
                                }
                                .padding(.horizontal, 10).frame(height: 40)
                            }
                        }
                        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                    }
                    if others.count > likely.count {
                        Button(showAllOthers ? "Show likely matches only" : likely.isEmpty ? "Show all \(others.count) folders" : "Show all \(others.count)") {
                            showAllOthers.toggle()
                        }
                        .buttonStyle(.ghost)
                    }
                }
            }
        }
    }

    /// A project of its own (opening its repository), or an existing project in the open workspace.
    @ViewBuilder private func destinationSection(_ project: ImportableProject) -> some View {
        let folders = model.workspace.folders
        if !folders.isEmpty {
            section("Where it goes") {
                VStack(alignment: .leading, spacing: 6) {
                    MenuPicker(selection: $destination, options: [nil] + folders.map { Optional($0.id) }) { id in
                        guard let folder = model.workspace.folder(id) else { return "Its own project" }
                        return "Add to “\(folder.name)”"
                    }
                    .frame(width: 320)
                    Text(target.map { folder in
                        "Adds the history to “\(folder.name)” as context files. Its instructions, your files, chats and AIs stay, and Platform stays on the repository that is open now."
                            + (folder.importedFrom.map { " It keeps what it imported before (\($0.allPaths.count) folder\($0.allPaths.count == 1 ? "" : "s"))." } ?? "")
                    } ?? (project.isGitRepository ? "A project in \(project.name)'s repository, with this history and the AIs below." : "A project in your general chats, with this history and the AIs below."))
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            if let project = selected {
                let merged = chosen.count > 1 ? " Merges \(chosen.count) folders." : ""
                Text(target.map { "Adds this history to “\($0.name)”.\(merged)" }
                     ?? ((project.isGitRepository ? "Opens \(project.name) as the repository Platform works in, with a project that holds this context."
                          : "Adds a project to your general chats. Run `git init` in the folder to plan and run work there.") + merged))
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).lineLimit(2)
            }
            Spacer()
            Button("Cancel") { model.showImport = false }.buttonStyle(.secondary)
            Button {
                guard let project = selected else { return }
                model.importing = true
                let merged = chosen.dropFirst().map(\.path)
                model.send(.importProject(ImportRequest(path: project.path, participants: participants, includeMemory: includeMemory,
                                                        includeSessions: includeSessions, sessionLimit: sessionLimit,
                                                        additionalPaths: merged.isEmpty ? nil : Array(merged), intoFolderID: target?.id)))
            } label: {
                HStack(spacing: 6) {
                    if model.importing { Spinner(size: 10) }
                    Text(model.importing ? "Importing…" : target != nil ? "Add to Project" : chosen.count > 1 ? "Merge and Import" : "Import")
                }
            }
            .buttonStyle(.primary)
            .keyboardShortcut(.defaultAction)
            .disabled(selected == nil || model.importing || (target == nil && participants.isEmpty))
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Palette.raised)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        ImportUI.section(title, content: content)
    }

    private func tag(_ text: String, symbol: String?) -> some View { ImportUI.tag(text, symbol: symbol) }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder to import into Platform"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.path
        if !model.importables.contains(where: { $0.path == path }), !extra.contains(where: { $0.path == path }) {
            var root = path
            var isGit = false
            while root != "/" {
                if FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(".git")) { isGit = true; break }
                root = (root as NSString).deletingLastPathComponent
            }
            extra.insert(ImportableProject(path: path, name: url.lastPathComponent, isGitRepository: isGit, sources: [], lastActive: Date()), at: 0)
        }
        selectedPath = path
    }
}

/// Pieces the Add a Project sheet's tabs share.
enum ImportUI {
    static func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.text)
            content()
        }
    }

    static func tag(_ text: String, symbol: String?) -> some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9.5)) }
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(Palette.lavenderGray)
        .padding(.horizontal, 7).frame(height: 20)
        .background(Palette.accentWash, in: Capsule())
    }

    static func filterField(_ text: Binding<String>, prompt: String = "Filter") -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Palette.textFaint)
            TextField(prompt, text: text).textFieldStyle(.plain).font(.system(size: 12.5))
        }
        .padding(.horizontal, 10).frame(height: 30)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
    }

    /// A list inside a detail pane: raised, with a hairline border.
    static func box<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
    }

    static func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
    }
}

/// The AIs on a project: the first one orchestrates and writes plans, the others add second opinions.
struct ProjectAIsEditor: View {
    @Environment(AppModel.self) private var model
    let participants: [ModelSelection]
    let onChange: ([ModelSelection]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(Array(participants.enumerated()), id: \.element.provider) { index, selection in
                    HStack(spacing: 10) {
                        ProviderAvatar(provider: selection.provider, size: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(selection.provider.displayName).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
                            Text(index == 0 ? "Orchestrator — decides who to ask, answers and writes plans" : "Team — consulted by the orchestrator")
                                .font(.system(size: 11)).foregroundStyle(index == 0 ? Palette.lavenderGray : Palette.textFaint)
                        }
                        Spacer()
                        Menu {
                            SelectionMenuItems(current: selection, providers: [selection.provider]) { picked in
                                onChange(participants.map { $0.provider == selection.provider ? picked : $0 })
                            }
                        } label: {
                            ChipLabel(text: model.shortLabel(selection))
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                        .help("Model and thinking effort")
                        if index > 0 {
                            Button("Make orchestrator") {
                                var list = participants
                                list.remove(at: index)
                                list.insert(selection, at: 0)
                                onChange(list)
                            }
                            .buttonStyle(.ghost)
                        }
                        Button { onChange(participants.filter { $0.provider != selection.provider }) } label: {
                            Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold))
                        }
                        .buttonStyle(IconButtonStyle(size: 22)).disabled(participants.count < 2).help("Remove")
                    }
                    .padding(.horizontal, 12).frame(height: 50)
                    if index < participants.count - 1 { Rectangle().fill(Palette.hairline).frame(height: 1).padding(.horizontal, 12) }
                }
            }
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
            let missing = model.chatAgents.filter { agent in !participants.contains { $0.provider == agent.provider } }
            if !missing.isEmpty {
                Menu {
                    ForEach(missing) { agent in
                        Button(agent.displayName + (agent.available ? "" : " — not ready")) {
                            onChange(participants + [ModelSelection(provider: agent.provider)])
                        }
                        .disabled(!agent.available)
                    }
                } label: {
                    ChipLabel(symbol: "plus", text: "Add AI", showsChevron: false)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
        }
    }
}

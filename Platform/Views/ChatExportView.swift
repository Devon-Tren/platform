import SwiftUI
import PlatformKit

/// A data export from the Claude app or ChatGPT (Codex), opened in Add a Project: pick a project and its chats, and
/// they become a Platform project's context (or join an existing one).
struct ChatExportPane: View {
    @Environment(AppModel.self) private var model
    let export: ChatExport
    /// nil: the chats that weren't in any project.
    @State private var projectID: String?
    @State private var started = false
    @State private var name = ""
    @State private var picked: Set<String> = []
    @State private var query = ""
    @State private var showAll = false
    @State private var destination: UUID?
    @State private var participants: [ModelSelection] = []

    private var project: ChatExport.Project? { export.projects.first { $0.id == projectID } }
    private var looseChats: [ChatExport.Chat] { export.chats.filter { $0.projectID == nil } }
    private var target: ChatFolder? { model.workspace.folder(destination) }

    /// The chats that most likely belong to what's selected.
    private var likely: [ChatExport.Chat] { project.map(export.likelyChats(for:)) ?? looseChats }

    /// Chats not in another project that aren't among the likely ones.
    private var others: [ChatExport.Chat] {
        guard project != nil else { return [] }
        let ids = Set(likely.map(\.id))
        return export.chats.filter { ($0.projectID == nil || $0.projectID == projectID) && !ids.contains($0.id) }
    }

    private var offered: [ChatExport.Chat] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = likely + (showAll || !q.isEmpty ? others : [])
        return q.isEmpty ? list : list.filter { $0.title.lowercased().contains(q) || $0.preview.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack(spacing: 0) {
                list.frame(width: 300)
                Rectangle().fill(Palette.hairline).frame(width: 1)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            footer
        }
        .onAppear {
            guard !started else { return }
            started = true
            if participants.isEmpty { participants = model.defaultImportAIs }
            select(export.projects.first?.id)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { model.chatExport = nil } label: { Label("Back", systemImage: "chevron.left") }.buttonStyle(.ghost)
            Text("\(export.app.displayName) export").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
            Text((export.path as NSString).lastPathComponent).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textFaint)
                .lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("\(export.projects.count) project\(export.projects.count == 1 ? "" : "s") · \(export.chats.count) chat\(export.chats.count == 1 ? "" : "s")")
                .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
        }
        .padding(.horizontal, 14).frame(height: 40)
        .background(Palette.raised.opacity(0.5))
    }

    // MARK: List

    private var list: some View {
        Group {
            if export.projects.isEmpty && looseChats.isEmpty {
                Text("Nothing in this export to import.").font(.system(size: 12)).foregroundStyle(Palette.textFaint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if !export.projects.isEmpty {
                            Text("Projects").sectionLabel().padding(.leading, 8).padding(.top, 10).padding(.bottom, 2)
                            ForEach(export.projects) { item in
                                Button { select(item.id) } label: { projectRow(item) }
                                    .buttonStyle(SideRowStyle(selected: projectID == item.id))
                            }
                        }
                        if !looseChats.isEmpty {
                            Text(export.app == .claude ? "Chats" : "Not in a project").sectionLabel().padding(.leading, 8).padding(.top, 10).padding(.bottom, 2)
                            Button { select(nil) } label: { looseRow }
                                .buttonStyle(SideRowStyle(selected: projectID == nil))
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 8)
                }
                .scrollIndicators(.never)
            }
        }
        .background(Palette.raised.opacity(0.5))
    }

    private func projectRow(_ item: ChatExport.Project) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "folder").font(.system(size: 13)).foregroundStyle(Palette.lavenderGray).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name.isEmpty ? "Unnamed project" : item.name).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(item.name.isEmpty ? Palette.textMuted : Palette.text).lineLimit(1)
                Text(contents(of: item)).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(item.updatedAt.map { Format.ago($0) } ?? "")
                .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).frame(width: 30, alignment: .trailing)
        }
        .padding(.horizontal, 8).frame(height: 44)
    }

    private var looseRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 12)).foregroundStyle(Palette.lavenderGray).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                // The Claude app's export doesn't link chats to projects, so for it these are all the chats.
                Text(export.app == .claude ? "All chats" : "Chats on their own").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
                Text("\(looseChats.count) chat\(looseChats.count == 1 ? "" : "s")").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            }
            Spacer()
        }
        .padding(.horizontal, 8).frame(height: 44)
    }

    private func contents(of item: ChatExport.Project) -> String {
        let linked = export.chats(in: item).count
        let parts = [item.hasInstructions ? "instructions" : nil,
                     item.documents.isEmpty ? nil : "\(item.documents.count) file\(item.documents.count == 1 ? "" : "s")",
                     linked == 0 ? nil : "\(linked) chat\(linked == 1 ? "" : "s")"].compactMap { $0 }
        return parts.isEmpty ? "No instructions or files" : parts.joined(separator: " · ")
    }

    // MARK: Detail

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(project.flatMap { $0.name.isEmpty ? nil : $0.name } ?? "Name this project", text: $name)
                        .textFieldStyle(.plain).font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                    Text(project == nil ? (export.app == .claude ? "Chats from the Claude app" : "Chats that weren't in a project in ChatGPT")
                         : "A project in the \(export.app.displayName)")
                        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                    HStack(spacing: 6) {
                        if project?.hasInstructions == true { ImportUI.tag("Instructions", symbol: "text.alignleft") }
                        if let count = project?.documents.count, count > 0 {
                            ImportUI.tag("\(count) knowledge file\(count == 1 ? "" : "s")", symbol: "doc.text")
                        }
                        ImportUI.tag("\(picked.count) chat\(picked.count == 1 ? "" : "s") picked", symbol: "bubble.left")
                    }
                    if let summary = project?.summary {
                        Text(summary).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let documents = project?.documents, !documents.isEmpty {
                    ImportUI.section("Knowledge files") {
                        ImportUI.box {
                            ForEach(documents, id: \.self) { document in
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text").font(.system(size: 11)).foregroundStyle(Palette.lavenderGray)
                                    Text(document).font(.system(size: 12.5)).foregroundStyle(Palette.text).lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 10).frame(height: 30)
                            }
                        }
                    }
                }
                chatsSection
                destinationSection
                if target == nil {
                    ImportUI.section("AIs on this project") {
                        ProjectAIsEditor(participants: participants) { participants = $0 }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
    }

    private var chatsExplanation: String {
        guard let project else {
            return export.app == .claude ? "Every chat in the export (it doesn't say which were in a project). Tick the ones to bring in."
                : "Chats that weren't in any project. Tick the ones to bring in."
        }
        if export.app == .chatgpt { return "The chats ChatGPT kept in this project. Show other chats to add ones from outside it." }
        let label = project.name.isEmpty ? "this project" : "“\(project.name)”"
        return likely.isEmpty
            ? "The Claude app's export doesn't say which chats were in a project. Search for \(label)'s chats and tick them."
            : "The Claude app's export doesn't say which chats were in a project, so the ones that mention \(label) are ticked. Tick any others that belong."
    }

    private var chatsSection: some View {
        ImportUI.section("Chats") {
            VStack(alignment: .leading, spacing: 8) {
                ImportUI.hint(chatsExplanation)
                HStack(spacing: 8) {
                    ImportUI.filterField($query, prompt: "Search chats").frame(maxWidth: 240)
                    Spacer()
                    if !others.isEmpty, query.isEmpty {
                        Button(showAll ? "Likely Chats Only" : "Show Other Chats (\(others.count))") { showAll.toggle() }.buttonStyle(.ghost)
                    }
                    Button("Tick Shown") { picked.formUnion(offered.map(\.id)) }.buttonStyle(.ghost).disabled(offered.isEmpty)
                    Button("Clear") { picked.removeAll() }.buttonStyle(.ghost).disabled(picked.isEmpty)
                }
                if offered.isEmpty {
                    ImportUI.hint(query.isEmpty ? "No chats here yet. Show other chats or search for them." : "No chats match.")
                } else {
                    ImportUI.box {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(offered) { chat in chatRow(chat) }
                            }
                        }
                        .scrollIndicators(.automatic)
                    }
                    .frame(height: min(CGFloat(offered.count) * 46, 46 * 6))
                }
            }
        }
    }

    private func chatRow(_ chat: ChatExport.Chat) -> some View {
        Toggle(isOn: Binding(get: { picked.contains(chat.id) }, set: { on in
            if on { picked.insert(chat.id) } else { picked.remove(chat.id) }
        })) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Text(chat.title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(chat.messageCount) message\(chat.messageCount == 1 ? "" : "s")\(chat.updatedAt.map { " · " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "")")
                        .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
                }
                if !chat.preview.isEmpty, chat.preview != chat.title {
                    Text(chat.preview).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 10).frame(height: 46)
    }

    @ViewBuilder private var destinationSection: some View {
        let folders = model.workspace.folders
        if !folders.isEmpty {
            ImportUI.section("Where it goes") {
                VStack(alignment: .leading, spacing: 6) {
                    MenuPicker(selection: $destination, options: [nil] + folders.map { Optional($0.id) }) { id in
                        guard let folder = model.workspace.folder(id) else { return "Its own project" }
                        return "Add to “\(folder.name)”"
                    }
                    .frame(width: 320)
                    ImportUI.hint(target.map { "Adds the files and chats to “\($0.name)” as context files. Its instructions, your files, chats and AIs stay." }
                                  ?? "A new project with \(project?.hasInstructions == true ? "the project's instructions, " : "")these files and chats as context, and the AIs below.")
                }
            }
        }
    }

    private var footer: some View {
        let parts = [project?.hasInstructions == true ? "instructions" : nil,
                     (project?.documents.count ?? 0) > 0 ? "\(project!.documents.count) file\(project!.documents.count == 1 ? "" : "s")" : nil,
                     picked.isEmpty ? nil : "\(picked.count) chat\(picked.count == 1 ? "" : "s")"].compactMap { $0 }
        return HStack {
            Text(parts.isEmpty ? "Pick chats to bring in." : "Brings in \(ListFormatter.localizedString(byJoining: parts)) as context files. Importing it again replaces just those.")
                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).lineLimit(2)
            Spacer()
            Button("Cancel") { model.showImport = false }.buttonStyle(.secondary)
            Button {
                model.importing = true
                model.send(.importChatExport(ChatExportImportRequest(
                    path: export.path, projectID: projectID, chatIDs: export.chats.map(\.id).filter(picked.contains),
                    name: name.trimmingCharacters(in: .whitespacesAndNewlines), participants: participants, intoFolderID: target?.id)))
            } label: {
                HStack(spacing: 6) {
                    if model.importing { Spinner(size: 10) }
                    Text(model.importing ? "Importing…" : target != nil ? "Add to Project" : "Import")
                }
            }
            .buttonStyle(.primary)
            .keyboardShortcut(.defaultAction)
            .disabled(model.importing || (project == nil && picked.isEmpty) || (target == nil && participants.isEmpty))
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Palette.raised)
    }

    private func select(_ id: String?) {
        projectID = id
        showAll = false
        query = ""
        let item = export.projects.first { $0.id == id }
        name = item.flatMap { $0.name.isEmpty ? export.chats(in: $0).first?.title : $0.name } ?? ""
        picked = item == nil ? [] : Set(export.likelyChats(for: item!).map(\.id))
    }
}

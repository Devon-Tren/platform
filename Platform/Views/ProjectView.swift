import AppKit
import SwiftUI
import PlatformKit

/// A project's page, like a ChatGPT/Claude project: instructions, context files, default AIs and its chats.
struct ProjectView: View {
    @Environment(AppModel.self) private var model
    let folder: ChatFolder
    @State private var name = ""
    @State private var instructions = ""
    @State private var dropTargeted = false
    @FocusState private var nameFocused: Bool

    private var instructionsChanged: Bool { instructions != folder.instructions }

    var body: some View {
        let chats = model.workspace.threads.filter { $0.folderID == folder.id }
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header(chats: chats)
                section("Instructions", note: "Given to every AI in every chat of this project, before your message.") {
                    EditorBox(text: $instructions, height: 130, font: .system(size: 13))
                        .overlay(alignment: .topLeading) {
                            if instructions.isEmpty {
                                Text("e.g. Answer briefly. The parser lives in Sources/Parser; prefer small, reviewable tasks.")
                                    .font(.system(size: 13)).foregroundStyle(Palette.textFaint)
                                    .padding(.horizontal, 11).padding(.vertical, 6).allowsHitTesting(false)
                            }
                        }
                    if instructionsChanged {
                        HStack(spacing: 8) {
                            Spacer()
                            Button("Revert") { instructions = folder.instructions }.buttonStyle(.secondary)
                            Button("Save instructions") { save { $0.instructions = instructions } }
                                .buttonStyle(.primary).keyboardShortcut("s")
                        }
                    }
                }
                section("Files", note: "Text files are given to the AIs in full; other files are only named. Platform keeps its own copy.") {
                    files
                }
                section("AIs on this project", note: "Every chat in this project starts with these. The orchestrator gives the one answer and writes plans, bringing in the others when their strengths help. Each chat can still change them.") {
                    ProjectAIsEditor(participants: projectAIs) { list in
                        save { $0.participants = list }
                    }
                }
                if let origin = folder.importedFrom {
                    section("Imported from", note: "Platform's own copy of what \(origin.sources.isEmpty ? "the folder" : origin.sources.map(\.displayName).joined(separator: " and ")) knew. The original folder is not changed.") {
                        imported(origin)
                    }
                }
                section("Chats", note: nil) {
                    VStack(spacing: 0) {
                        ForEach(chats) { thread in
                            Button { model.openChat(thread.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "bubble.left").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                    Text(thread.title).font(.system(size: 13)).foregroundStyle(Palette.text).lineLimit(1)
                                    Spacer()
                                    Text("\(thread.messageCount) message\(thread.messageCount == 1 ? "" : "s")")
                                        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                    Text(Format.ago(thread.updatedAt)).font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                                        .frame(width: 44, alignment: .trailing)
                                }
                                .padding(.horizontal, 12).frame(height: 36)
                            }
                            .buttonStyle(SideRowStyle(selected: false))
                            if thread.id != chats.last?.id { Rectangle().fill(Palette.hairline).frame(height: 1).padding(.horizontal, 12) }
                        }
                        if chats.isEmpty {
                            Text("No chats yet. Start one, or move a chat here from its ⋯ menu.")
                                .font(.system(size: 12)).foregroundStyle(Palette.textFaint).padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                }
            }
            .padding(.horizontal, 36).padding(.vertical, 30)
            .frame(maxWidth: 820).frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .onAppear { name = folder.name; instructions = folder.instructions }
        .onChange(of: folder.instructions) { old, new in if instructions == old { instructions = new } }
        .onChange(of: folder.name) { _, new in if !nameFocused { name = new } }
    }

    private func header(chats: [ChatThread]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill").font(.system(size: 22)).foregroundStyle(Palette.accent)
                TextField("Project name", text: $name)
                    .textFieldStyle(.plain).font(.system(size: 24, weight: .semibold)).foregroundStyle(Palette.text)
                    .focused($nameFocused)
                    .onSubmit { renameIfNeeded() }
                    .onChange(of: nameFocused) { _, f in if !f { renameIfNeeded() } }
                    // The name takes the room the buttons leave, rather than half of it beside a spacer.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                Button { model.newChat(in: folder.id) } label: { Label("New chat", systemImage: "square.and.pencil").lineLimit(1) }
                    .buttonStyle(.primary).fixedSize()
                Menu {
                    Button("Add Files…") { model.addContextFiles(to: .folder(folder.id)) }
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.directory)]) }
                    if folder.importedFrom != nil {
                        Button("Re-sync Import") { model.importing = true; model.send(.resyncImport(folderID: folder.id)) }
                    }
                    Divider()
                    Button("Delete Project…") {
                        let id = folder.id
                        model.confirm = ConfirmRequest(title: "Delete “\(folder.name)”?",
                                                       message: "Its instructions and context files are deleted. Its chats are kept and move to Recents.",
                                                       actionTitle: "Delete project") { model.send(.deleteFolder(folderID: id)) }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13)).foregroundStyle(Palette.textMuted)
                        .frame(width: 30, height: 28)
                        .background(Palette.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
            Text("\(chats.count) chat\(chats.count == 1 ? "" : "s") · \(folder.files.count) file\(folder.files.count == 1 ? "" : "s") · created \(folder.createdAt.formatted(date: .abbreviated, time: .omitted))")
                .font(.system(size: 12)).foregroundStyle(Palette.textFaint).padding(.leading, 40)
        }
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(folder.files) { file in
                    FileRow(file: file) { model.send(.removeContextFile(fileID: file.id, target: .folder(folder.id))) }
                    if file.id != folder.files.last?.id { Rectangle().fill(Palette.hairline).frame(height: 1).padding(.horizontal, 12) }
                }
                if folder.files.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "tray.and.arrow.down").font(.system(size: 18, weight: .light)).foregroundStyle(Palette.textFaint)
                        Text("Drop files here").font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
                        Text("Specs, notes, logs, schemas — anything the AIs should know.").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 22)
                }
            }
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(dropTargeted ? Palette.accent : Palette.hairline,
                              style: StrokeStyle(lineWidth: 1, dash: folder.files.isEmpty || dropTargeted ? [4, 3] : [])))
            .dropDestination(for: URL.self) { urls, _ in
                let paths = urls.filter(\.isFileURL).map(\.path)
                if !paths.isEmpty { model.send(.addContextFiles(paths: paths, target: .folder(folder.id))) }
                return !paths.isEmpty
            } isTargeted: { dropTargeted = $0 }
            Button { model.addContextFiles(to: .folder(folder.id)) } label: { Label("Add files…", systemImage: "plus") }
                .buttonStyle(.secondary)
        }
    }

    private var projectAIs: [ModelSelection] {
        if !folder.participants.isEmpty { return folder.participants }
        if let orchestrator = model.config?.orchestrator { return [orchestrator] }
        return Array(model.defaultImportAIs.prefix(1))
    }

    private func imported(_ origin: ImportOrigin) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                infoRow(origin.allPaths.count > 1 ? "Folders" : "Folder") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(origin.allPaths, id: \.self) { path in
                            Text((path as NSString).abbreviatingWithTildeInPath).font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Palette.text).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                divider
                infoRow("From") {
                    HStack(spacing: 6) {
                        ForEach(origin.sources, id: \.self) { source in
                            HStack(spacing: 5) {
                                ProviderAvatar(provider: source, size: 16)
                                Text(source.displayName).font(.system(size: 12.5)).foregroundStyle(Palette.text)
                            }
                        }
                        if origin.sources.isEmpty { Text("A folder you chose").font(.system(size: 12.5)).foregroundStyle(Palette.textMuted) }
                    }
                }
                divider
                infoRow("Context") {
                    Text(contextSummary(origin)).font(.system(size: 12.5)).foregroundStyle(Palette.text)
                }
                divider
                infoRow("Synced") {
                    Text(origin.importedAt.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 12.5)).foregroundStyle(Palette.text)
                }
            }
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
            HStack(spacing: 8) {
                Button {
                    model.importing = true
                    model.send(.resyncImport(folderID: folder.id))
                } label: {
                    HStack(spacing: 6) {
                        if model.importing { Spinner(size: 10) } else { Image(systemName: "arrow.triangle.2.circlepath") }
                        Text(model.importing ? "Re-syncing…" : "Re-sync")
                    }
                }
                .buttonStyle(.secondary).disabled(model.importing)
                .help("Read Claude Code's and Codex's latest history for this folder again. Your own files and chats stay.")
                Button("Reveal Folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: origin.path)]) }
                    .buttonStyle(.ghost)
            }
        }
    }

    private func contextSummary(_ origin: ImportOrigin) -> String {
        var parts: [String] = []
        if origin.includeMemory { parts.append("\(origin.memoryCount) memory file\(origin.memoryCount == 1 ? "" : "s")") }
        if origin.includeSessions { parts.append("\(origin.sessionCount) session\(origin.sessionCount == 1 ? "" : "s") (last \(origin.sessionLimit) per AI)") }
        parts.append("overview")
        return parts.joined(separator: " · ")
    }

    private var divider: some View { Rectangle().fill(Palette.hairline).frame(height: 1).padding(.horizontal, 12) }

    private func infoRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.system(size: 12)).foregroundStyle(Palette.textFaint).frame(width: 64, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 36)
    }

    private func section<Content: View>(_ title: String, note: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                if let note { Text(note).font(.system(size: 12)).foregroundStyle(Palette.textFaint) }
            }
            content()
        }
    }

    private func save(_ change: (inout ChatFolder) -> Void) {
        var f = folder
        change(&f)
        model.send(.updateFolder(f))
    }

    private func renameIfNeeded() {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { name = folder.name; return }
        if t != folder.name { save { $0.name = t } }
    }
}

private struct FileRow: View {
    let file: ContextFile
    let remove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: file.isText ? "doc.text" : "doc").font(.system(size: 13)).foregroundStyle(Palette.sage).frame(width: 18)
            Text(file.name).font(.system(size: 13)).foregroundStyle(Palette.text).lineLimit(1)
            Text(file.isText ? "text" : "name only").font(.system(size: 11)).foregroundStyle(file.isText ? Palette.textFaint : Palette.warn)
            Spacer()
            Text(Format.bytes(file.bytes)).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textFaint)
            Button(action: remove) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(IconButtonStyle(size: 22)).opacity(hovered ? 1 : 0).help("Remove file")
        }
        .padding(.leading, 12).padding(.trailing, 8).frame(height: 36)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)]) }
            Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
            Divider()
            Button("Remove", action: remove)
        }
    }
}

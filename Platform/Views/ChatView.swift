import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PlatformKit

/// One chat, ChatGPT/Claude style: a centered column of messages and a composer that picks the AIs.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.inChatPanel) private var inPanel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let column: CGFloat = 780
    /// You scrolled up from the newest message: the end of the chat is below the scroll view (or the lazy list has put
    /// it away). Changes only when you cross that line, so scrolling itself redraws nothing.
    @State private var readingAbove = false
    /// Something arrived below while you were reading further up.
    @State private var newBelow = false
    /// How far above the end still counts as the end, so a few points of scroll don't bring the arrow up.
    nonisolated private static let nearEnd: CGFloat = 80
    nonisolated private static let transcriptSpace = "transcript"
    private static let end = ["bottom"]

    var body: some View {
        VStack(spacing: 0) {
            ChatHeader()
            if model.chat.isEmpty && !replyingHere && visiblePlan == nil && commandRequestsHere.isEmpty {
                ChatEmptyState().frame(maxHeight: .infinity)
            } else {
                transcript
            }
            Composer()
        }
    }

    private var replyingHere: Bool {
        model.isBusy && (model.status.replyingThreadID == nil || model.status.replyingThreadID == model.workspace.activeThreadID)
    }

    private var commandRequestsHere: [CommandRequest] {
        (model.status.commandRequests ?? []).filter { $0.threadID == nil || $0.threadID == model.workspace.activeThreadID }
    }

    private var visiblePlan: ProposedPlan? {
        guard let p = model.proposedPlan else { return nil }
        return p.threadID == nil || p.threadID == model.workspace.activeThreadID ? p : nil
    }

    /// A message, or the work a plan approved in this chat is doing, placed where it was approved.
    enum Item: Identifiable {
        case message(ChatMessage)
        case work(ApprovedPlan, completion: ChatMessage?)
        var id: UUID {
            switch self {
            case .message(let m): m.id
            case .work(let plan, _): plan.id
            }
        }
    }

    /// The chat's messages with each plan approved here as a work card at the moment it was approved. The summary
    /// Platform posts when a plan finishes (a message with the plan's id) goes inside its card.
    private var items: [Item] {
        guard let threadID = model.workspace.activeThreadID else { return model.chat.map { .message($0) } }
        let plans = (model.ledger?.plans ?? []).filter { $0.threadID == threadID && $0.approvedAt != nil }
            .sorted { ($0.approvedAt ?? .distantPast) < ($1.approvedAt ?? .distantPast) }
        guard !plans.isEmpty else { return model.chat.map { .message($0) } }
        let byID = Dictionary(model.chat.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let planIDs = Set(plans.map(\.id))
        var out: [Item] = []
        var pending = plans[...]
        for message in model.chat where !planIDs.contains(message.id) {
            while let plan = pending.first, (plan.approvedAt ?? .distantPast) < message.timestamp {
                out.append(.work(plan, completion: byID[plan.id]))
                pending = pending.dropFirst()
            }
            out.append(.message(message))
        }
        for plan in pending { out.append(.work(plan, completion: byID[plan.id])) }
        return out
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            following(messages, proxy: proxy)
                .overlay(alignment: .bottom) { jumpToLatest(proxy) }
                .animation(arrowAnimation, value: readingAbove)
        }
    }

    private var messages: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: inPanel ? 20 : 26) {
                    ForEach(items) { item in
                        switch item {
                        case .message(let message): MessageView(message: message)
                        case .work(let plan, let completion): WorkCard(plan: plan, completion: completion)
                        }
                    }
                    if replyingHere {
                        let deltas = model.chatDelta.keys.sorted { $0.uuidString < $1.uuidString }
                        if deltas.isEmpty {
                            ThinkingRow(provider: model.status.replyingProvider ?? model.participants(of: model.activeThread).first?.provider,
                                        note: model.status.replyingNote)
                        }
                        ForEach(deltas, id: \.self) { run in
                            MessageView(message: ChatMessage(role: .assistant, text: model.chatDelta[run] ?? "",
                                                             provider: model.status.replyingProvider), streaming: true)
                        }
                    }
                    if let plan = visiblePlan { PlanCard(proposed: plan) }
                    ForEach(commandRequestsHere) { CommandRequestCard(request: $0) }
                    // The end of the chat. Made by a ForEach so the scroll view knows its id ("bottom") even while the
                    // lazy list hasn't made it: a jump from far up finds it (an `.id` alone is only known once made).
                    ForEach(Self.end, id: \.self) { _ in
                        Color.clear.frame(height: 1)
                            .onGeometryChange(for: Bool.self) { Self.belowView($0) } action: { readingAbove = $0 }
                            // The lazy list puts the marker away far up and makes it again near the end, where the
                            // geometry above may not report again: its coming and going say it too.
                            .onAppear { readingAbove = false }
                            .onDisappear { readingAbove = true }
                    }
                }
                .padding(.horizontal, inPanel ? 16 : 28).padding(.top, inPanel ? 18 : 28).padding(.bottom, 20)
                .frame(maxWidth: inPanel ? .infinity : Self.column + 56).frame(maxWidth: .infinity)
                .environment(\.markdownBaseDirectory, model.status.repositoryPath)
            }
            .scrollIndicators(.never)
            .coordinateSpace(.named(Self.transcriptSpace))
            // Opens at the newest message. A scroll view anchored at its bottom lays the lazy list out from there; a
            // jump to the bottom when the chat appeared could land past the end of a long chat and draw nothing.
            .defaultScrollAnchor(.bottom)
            // Another chat opens at its own bottom.
            .id(model.workspace.activeThreadID)
    }

    /// New work follows you down only while you are at the end; further up, the arrow says something came in. A message
    /// you just sent always takes you to it.
    private func following(_ content: some View, proxy: ScrollViewProxy) -> some View {
        content
            .onChange(of: model.chat.count) { follow(proxy, force: model.chat.last?.role == .user) }
            .onChange(of: model.ledger?.plans.count) { follow(proxy) }
            .onChange(of: model.chatDelta) { follow(proxy, animated: false) }
            .onChange(of: model.proposedPlan?.id) { follow(proxy) }
            .onChange(of: commandRequestsHere.count) { follow(proxy) }
            .onChange(of: model.workspace.activeThreadID) { newBelow = false }
            .onChange(of: readingAbove) { if !readingAbove { newBelow = false } }
            #if DEBUG
            .onChange(of: model.snapshotScrollTarget) { if let id = model.snapshotScrollTarget { proxy.scrollTo(id, anchor: .top) } }
            .onChange(of: model.snapshotJumpToLatest) { scroll(proxy, animated: !still) }
            #endif
    }

    @ViewBuilder private func jumpToLatest(_ proxy: ScrollViewProxy) -> some View {
        if readingAbove {
            JumpToLatestButton(newBelow: newBelow) { scroll(proxy, animated: !still) }
                .padding(.bottom, 12)
                .transition(arrowTransition)
        }
    }

    /// Reduce Motion, or a debug snapshot: the arrow comes and goes without moving.
    private var still: Bool { reduceMotion || DebugSnapshots.stillFrames }

    private var arrowTransition: AnyTransition {
        still ? .identity : AnyTransition.opacity.combined(with: .scale(scale: 0.85, anchor: .bottom))
    }

    private var arrowAnimation: Animation? {
        still ? nil : .spring(response: 0.25, dampingFraction: 0.85)
    }

    /// Whether the end-of-chat marker sits further below the scroll view than `nearEnd`.
    nonisolated private static func belowView(_ marker: GeometryProxy) -> Bool {
        guard let view = marker.bounds(of: .named(transcriptSpace)) else { return false }
        return marker.frame(in: .named(transcriptSpace)).minY > view.height + nearEnd
    }

    private func follow(_ proxy: ScrollViewProxy, animated: Bool = true, force: Bool = false) {
        if readingAbove && !force { newBelow = true; return }
        scroll(proxy, animated: animated)
    }

    private func scroll(_ proxy: ScrollViewProxy, animated: Bool = true) {
        if animated { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(Self.end[0], anchor: .bottom) } }
        else { proxy.scrollTo(Self.end[0], anchor: .bottom) }
    }
}

/// The round arrow over a chat you scrolled up in: one click back to the newest message. A dot on it when something
/// arrived below while you were reading.
struct JumpToLatestButton: View {
    var newBelow: Bool
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(hovering ? Palette.text : Palette.textSoft)
                .frame(width: 34, height: 34)
                .background(Circle().fill(hovering ? Palette.cardHover : Palette.raised))
                .overlay(Circle().strokeBorder(Palette.edge, lineWidth: 1))
                .overlay(alignment: .topTrailing) {
                    if newBelow {
                        Circle().fill(Palette.accent).frame(width: 8, height: 8)
                            .overlay(Circle().strokeBorder(Palette.raised, lineWidth: 1.5))
                            .offset(x: 1, y: -1)
                    }
                }
                .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(newBelow ? "New messages below. Jump to the latest" : "Jump to the latest message")
        .accessibilityLabel(newBelow ? "New messages below. Jump to the latest message" : "Jump to the latest message")
    }
}

// MARK: - Header

struct ChatHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(\.inChatPanel) private var inPanel
    @State private var editing = false
    @State private var title = ""
    @FocusState private var focused: Bool

    var body: some View {
        let thread = model.activeThread
        let folder = model.workspace.folder(thread?.folderID)
        HStack(spacing: 8) {
            if inPanel {
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.accent)
            }
            // Where this chat lives: the repository (or general chats), then its project.
            if !inPanel { HStack(spacing: 6) {
                Image(systemName: model.hasRepository ? "arrow.triangle.branch" : "bubble.left.and.bubble.right")
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(Palette.accent)
                Text(model.repositoryName ?? "General").font(.system(size: 12)).foregroundStyle(Palette.sage)
                    .lineLimit(1)
                if let folder {
                    crumbDivider
                    Button { model.selection = .project(folder.id) } label: {
                        Text(folder.name).font(.system(size: 12)).foregroundStyle(Palette.sage).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("Open project")
                }
                crumbDivider
            }
            .fixedSize() }
            if editing, let thread {
                TextField("Title", text: $title).textFieldStyle(.plain).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.text).focused($focused).frame(maxWidth: 360)
                    .onSubmit {
                        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty, t != thread.title { model.send(.renameChat(threadID: thread.id, title: t)) }
                        editing = false
                    }
                    .onExitCommand { editing = false }
                    .onAppear { title = thread.title; focused = true }
            } else {
                Text(thread?.title ?? "New chat").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                    .onTapGesture(count: 2) { if thread != nil { editing = true } }
                    .help("Double-click to rename")
            }
            Spacer(minLength: 12)
            if let thread {
                if inPanel {
                    HStack(spacing: -4) {
                        ForEach(Array(model.participants(of: thread).enumerated()), id: \.offset) { _, ai in
                            ProviderAvatar(provider: ai.provider, size: 16).help("\(ai.provider.displayName) · \(model.modelLabel(ai))")
                        }
                    }
                } else {
                    details(thread, folder: folder)
                }
                Button { model.newChat(in: thread.folderID) } label: { Image(systemName: "square.and.pencil").font(.system(size: 12)) }
                    .buttonStyle(IconButtonStyle(size: 24)).help("New chat (⌘N)")
                Menu { menu(thread) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13)).foregroundStyle(Palette.sage)
                        .frame(width: 26, height: 24).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("Chat actions")
            }
            if inPanel {
                Button { model.chatPanelVisible = false } label: { Image(systemName: "xmark").font(.system(size: 10.5, weight: .semibold)) }
                    .buttonStyle(IconButtonStyle(size: 24)).help("Hide the chat (⌥⌘B)")
            }
        }
        .padding(.horizontal, inPanel ? 12 : 16)
        .frame(height: inPanel ? 34 : 42)
        .background(Palette.base)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }

    private var crumbDivider: some View {
        Image(systemName: "chevron.compact.right").font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.textFaint)
    }

    /// The facts at a glance: who answers, how long the chat is, when it last moved, and its context files.
    @ViewBuilder private func details(_ thread: ChatThread, folder: ChatFolder?) -> some View {
        let ais = model.participants(of: thread)
        let messages = model.chat.filter { $0.role != .system }.count
        let files = thread.attachments.count + (folder?.files.count ?? 0)
        HStack(spacing: 12) {
            if !ais.isEmpty {
                HStack(spacing: 10) {
                    ForEach(Array(ais.enumerated()), id: \.offset) { _, ai in
                        HStack(spacing: 5) {
                            ProviderAvatar(provider: ai.provider, size: 16)
                            Text(model.modelLabel(ai)).font(.system(size: 11.5)).foregroundStyle(Palette.sage).lineLimit(1)
                        }
                        .help("\(ai.provider.displayName) · \(model.modelLabel(ai))")
                    }
                }
                .padding(.horizontal, 8).frame(height: 24)
                .background(Palette.accent.opacity(0.05), in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.edge, lineWidth: 1))
            }
            if messages > 0 {
                Label("\(messages)", systemImage: "text.bubble").labelStyle(DetailLabelStyle())
                    .help("\(messages) message\(messages == 1 ? "" : "s")")
            }
            if files > 0 {
                Label("\(files)", systemImage: "paperclip").labelStyle(DetailLabelStyle())
                    .help("\(files) context file\(files == 1 ? "" : "s") in this chat")
            }
            if messages > 0 {
                Label(Format.ago(thread.updatedAt) == "now" ? "now" : "\(Format.ago(thread.updatedAt)) ago", systemImage: "clock")
                    .labelStyle(DetailLabelStyle())
                    .help("Last message \(thread.updatedAt.formatted(date: .abbreviated, time: .shortened))")
            }
        }
        .fixedSize()
    }

    @ViewBuilder private func menu(_ thread: ChatThread) -> some View {
        Button("Rename") { editing = true }
        Button("Attach Files…") { model.addContextFiles(to: .thread(thread.id)) }
        Menu("Move to Project") {
            ForEach(model.workspace.folders) { f in
                Button(f.name) { model.send(.moveChat(threadID: thread.id, folderID: f.id)) }.disabled(f.id == thread.folderID)
            }
            if thread.folderID != nil {
                Divider()
                Button("Remove from Project") { model.send(.moveChat(threadID: thread.id, folderID: nil)) }
            }
            if model.workspace.folders.isEmpty { Text("No projects yet") }
        }
        Button("New Project from Chat") {
            model.send(.createFolder(name: thread.title == "New chat" ? "New project" : thread.title, fromThread: thread.id))
        }
        Divider()
        Button("Clear Messages") { model.send(.clearChat) }.disabled(model.chat.isEmpty || model.isBusy)
        Button("Delete Chat…") {
            let id = thread.id
            model.confirm = ConfirmRequest(title: "Delete “\(thread.title)”?",
                                           message: "The chat's messages and attached files are deleted. This cannot be undone.",
                                           actionTitle: "Delete chat") { model.send(.deleteChat(threadID: id)) }
        }
    }
}

/// Small icon + number pairs in headers: sage so they inform without glare.
struct DetailLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            configuration.title.font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Palette.sage)
        }
    }
}

// MARK: - Messages

struct ProviderAvatar: View {
    let provider: AgentProvider?
    var size: CGFloat = 24

    var body: some View {
        Text(monogram)
            .font(.system(size: size * 0.37, weight: .semibold, design: .rounded))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).strokeBorder(tint.opacity(0.3), lineWidth: 1))
    }

    private var monogram: String {
        switch provider {
        case .claude: "CC"
        case .codex: "CX"
        case .kimi: "KM"
        case nil: "PL"
        case let p?: String(p.displayName.prefix(2)).uppercased()
        }
    }

    private var tint: Color { Palette.agent(provider) }
}

struct MessageView: View {
    let message: ChatMessage
    var streaming = false
    @State private var hovered = false
    @State private var copied = false

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 120)
                UserBubble(message: message)
            }
        case .assistant:
            HStack(alignment: .top, spacing: 12) {
                ProviderAvatar(provider: message.provider)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(message.provider?.displayName ?? "Platform").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.text)
                        if streaming { Spinner(size: 10) } else {
                            Text(Format.time(message.timestamp)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Palette.textFaint)
                        }
                        Spacer()
                        if hovered && !streaming {
                            Button {
                                copy(message.text)
                                copied = true
                                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                            } label: {
                                Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 11))
                            }
                            .buttonStyle(IconButtonStyle(size: 22)).help("Copy message")
                        }
                    }
                    .frame(height: 22)
                    if let consultations = message.consultations, !consultations.isEmpty {
                        TeamInput(consultations: consultations, reason: message.orchestration)
                    }
                    RichText(text: message.text, streaming: streaming)
                }
            }
            .onHover { hovered = $0 }
        case .system where message.text.hasPrefix(CommandResultNote.marker):
            CommandResultNote(text: message.text).padding(.leading, 36)
        case .system:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "terminal").font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).padding(.top, 2)
                Text(message.text).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.textMuted)
                    .lineSpacing(2).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 36)
        }
    }
}

/// What you sent. A long paste (a spec, a log) folds to its first lines with Show all, and opens in pieces: one text
/// view thousands of lines tall is taller than macOS can draw, and it left the whole chat blank.
struct UserBubble: View {
    @Environment(AppModel.self) private var model
    let message: ChatMessage
    @State private var copied = false

    /// Longer than this folds.
    static let foldLines = 20
    static let foldCharacters = 2_400
    /// An open message is drawn in pieces this size, each far shorter than the tallest view macOS draws.
    static let pieceLines = 40
    static let pieceCharacters = 4_000

    var body: some View {
        let lines = message.text.split(separator: "\n", omittingEmptySubsequences: false)
        let long = lines.count > Self.foldLines || message.text.count > Self.foldCharacters
        let open = long && model.unfoldedMessages.contains(message.id)
        VStack(alignment: .leading, spacing: 3) {
            if !long {
                piece(message.text)
            } else if open {
                ForEach(Array(Self.pieces(lines).enumerated()), id: \.offset) { _, text in piece(text) }
            } else {
                piece(Self.preview(lines))
            }
            if long { footer(lines: lines.count, open: open) }
        }
        .padding(.horizontal, 15).padding(.vertical, 10)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
    }

    private func piece(_ text: String) -> some View {
        Text(text).font(.system(size: 14)).foregroundStyle(Palette.text).lineSpacing(3).textSelection(.enabled)
    }

    private func footer(lines: Int, open: Bool) -> some View {
        HStack(spacing: 16) {
            Button {
                if open { model.unfoldedMessages.remove(message.id) } else { model.unfoldedMessages.insert(message.id) }
            } label: {
                Label(open ? "Show less" : "Show all \(lines.formatted()) lines", systemImage: open ? "chevron.up" : "chevron.down")
            }
            Button {
                copy(message.text)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Palette.sage)
        .padding(.top, 8)
    }

    /// The first lines, at most `foldCharacters` of them, and an ellipsis.
    static func preview(_ lines: [Substring]) -> String {
        let head = lines.prefix(foldLines).joined(separator: "\n")
        return String(head.prefix(foldCharacters)) + "\n…"
    }

    /// The whole message in pieces of at most `pieceLines` lines and `pieceCharacters` characters; a line longer than a
    /// piece (minified JSON, a log line) is cut into runs of its own.
    static func pieces(_ lines: [Substring]) -> [String] {
        var out: [String] = []
        var current: [Substring] = []
        var size = 0
        func flush() {
            guard !current.isEmpty else { return }
            out.append(current.joined(separator: "\n"))
            current = []
            size = 0
        }
        for line in lines {
            var rest = line
            while rest.count > pieceCharacters {
                flush()
                let cut = rest.index(rest.startIndex, offsetBy: pieceCharacters)
                out.append(String(rest[..<cut]))
                rest = rest[cut...]
            }
            if current.count >= pieceLines || size + rest.count > pieceCharacters { flush() }
            current.append(rest)
            size += rest.count + 1
        }
        flush()
        return out
    }
}

struct ThinkingRow: View {
    let provider: AgentProvider?
    var note: String? = nil
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ProviderAvatar(provider: provider).breathing(depth: 0.04)
            Text(note.map { "\(provider?.displayName ?? "The orchestrator") · \($0)" } ?? "\(provider?.displayName ?? "The AI") is thinking…")
                .font(.system(size: 13)).foregroundStyle(Palette.textMuted).lineLimit(2)
                .shimmer()
                .id(note)
                .transition(.opacity)
        }
        .animation(.easeOut(duration: 0.25), value: note)
    }
}

/// What the orchestrator asked its team before answering, folded away under the answer's header.
struct TeamInput: View {
    @Environment(AppModel.self) private var model
    let consultations: [Consultation]
    let reason: String?
    #if DEBUG
    @State private var open = ProcessInfo.processInfo.environment["PLATFORM_OPEN_TEAM_INPUT"] == "1"
    #else
    @State private var open = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    HStack(spacing: -4) { ForEach(consultations) { ProviderAvatar(provider: $0.provider, size: 16) } }
                    Text(reason ?? "Consulted \(consultations.map(\.provider.displayName).joined(separator: " and "))")
                        .font(.system(size: 12)).foregroundStyle(Palette.textMuted).lineLimit(1)
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Palette.textFaint)
                }
                .padding(.leading, 4).padding(.trailing, 9).frame(height: 24)
                .background(Palette.accent.opacity(0.04), in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.edge, lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(open ? "Hide what the team said" : "Show what the orchestrator asked and what the team said")
            if open {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(consultations) { c in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                ProviderAvatar(provider: c.provider, size: 18)
                                Text(c.provider.displayName).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.text)
                                Text(model.shortLabel(ModelSelection(provider: c.provider, model: c.model, effort: c.effort)))
                                    .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                                Spacer()
                                CopyButton(text: c.reply)
                            }
                            Text("Asked: \(c.ask)").font(.system(size: 12).italic()).foregroundStyle(Palette.textMuted)
                                .fixedSize(horizontal: false, vertical: true)
                            if c.failed == true {
                                Text(c.reply).font(.system(size: 12)).foregroundStyle(Palette.warn)
                            } else {
                                RichText(text: c.reply, size: 13)
                            }
                        }
                        .padding(12)
                        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1.5).fill(Palette.accent.opacity(0.45)).frame(width: 3).padding(.vertical, 10)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}

// MARK: - Empty chat

struct ChatEmptyState: View {
    @Environment(AppModel.self) private var model
    @Environment(\.inChatPanel) private var inPanel

    var body: some View {
        let thread = model.activeThread
        let folder = model.workspace.folder(thread?.folderID)
        if inPanel {
            compact(thread: thread, folder: folder)
        } else {
            full(thread: thread, folder: folder)
        }
    }

    /// Beside the tabs: what to ask, and the ways to point at code.
    private func compact(thread: ChatThread?, folder: ChatFolder?) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 26, weight: .light)).foregroundStyle(Palette.accent.opacity(0.8))
            Text(folder.map { "New chat in \($0.name)" } ?? "Ask, or describe a change")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text).multilineTextAlignment(.center)
            Text(subtitle(thread: thread, folder: folder)).font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 7) {
                hintRow("text.line.first.and.arrowtriangle.forward", "Pick lines in a file's gutter, then Ask or Change…")
                hintRow("wand.and.rays", "Small changes come back as one-click jobs, checked and reviewed")
                hintRow("rectangle.righthalf.inset.filled", "Pages, diagrams and charts open beside this chat")
            }
            .padding(.top, 6)
            Spacer()
        }
        .padding(.horizontal, 22)
        .frame(maxWidth: .infinity)
    }

    private func hintRow(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Palette.sage).frame(width: 16)
            Text(text).font(.system(size: 12)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func full(thread: ChatThread?, folder: ChatFolder?) -> some View {
        ZStack {
            ChevronWatermark(width: 760)
            VStack(spacing: 26) {
                VStack(spacing: 6) {
                    Text(folder.map { "New chat in \($0.name)" }
                         ?? (model.hasRepository ? "What are we building in \(model.repositoryName ?? "this repository")?" : "What's on your mind?"))
                        .font(.system(size: 21, weight: .semibold)).foregroundStyle(Palette.text).multilineTextAlignment(.center)
                    Text(subtitle(thread: thread, folder: folder)).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
                        .multilineTextAlignment(.center)
                }
                VStack(spacing: 9) {
                    ShortcutRow(title: "Send", keys: "↩")
                    ShortcutRow(title: "New line", keys: "⇧ ↩")
                    if model.hasRepository { ShortcutRow(title: "Generate a plan", keys: "⇧ ⌘ ↩") }
                    ShortcutRow(title: "Commands", keys: "/")
                    if model.hasRepository {
                        ShortcutRow(title: "Go to file", keys: "⌘ P") { model.quickOpen = QuickOpenRequest(text: "") }
                    }
                    ShortcutRow(title: "All commands", keys: "⇧ ⌘ P") { model.quickOpen = QuickOpenRequest(text: ">") }
                    ShortcutRow(title: "New chat", keys: "⌘ N") { model.newChat(in: thread?.folderID) }
                    ShortcutRow(title: "Toggle side bar", keys: "⌘ B") { model.sidebarVisible.toggle() }
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity)
    }

    private func subtitle(thread: ChatThread?, folder: ChatFolder?) -> String {
        let ais = model.participants(of: thread).map(\.provider.displayName)
        let answerDescription: String
        if ais.isEmpty {
            answerDescription = "Pick an AI below"
        } else if ais.count == 1 {
            answerDescription = "\(ais[0]) answers"
        } else if thread?.effectiveReplyMode == .panel {
            answerDescription = ais.joined(separator: " and ") + " answer in turn"
        } else {
            answerDescription = "\(ais[0]) answers, bringing in the others when useful"
        }
        var parts = [answerDescription]
        let files = (thread?.attachments.count ?? 0) + (folder?.files.count ?? 0)
        if files > 0 { parts.append("\(files) context file\(files == 1 ? "" : "s")") }
        if !model.hasRepository { parts.append("general chat, no repository") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Composer

struct Composer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.inChatPanel) private var inPanel
    @FocusState private var focused: Bool
    @State private var dropTargeted = false

    private var trimmed: String { model.composerText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { !trimmed.isEmpty && !model.isBusy && model.receivedSnapshot }
    private var suggestions: [SlashCommand] { SlashCommand.matching(trimmed) }

    var body: some View {
        @Bindable var model = model
        let thread = model.activeThread
        VStack(spacing: 7) {
            if !suggestions.isEmpty {
                SlashSuggestions(commands: suggestions) { command in
                    if command.argument.isEmpty {
                        _ = model.runSlashCommand("/" + command.name)
                        model.composerText = ""
                    } else {
                        model.composerText = "/\(command.name) "
                    }
                    focused = true
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                if let thread, !thread.attachments.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(thread.attachments) { file in
                                AttachmentChip(file: file) { model.send(.removeContextFile(fileID: file.id, target: .thread(thread.id))) }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
                GrowingEditor(text: $model.composerText, placeholder: placeholder, focused: $focused, onReturn: send) {
                    // Esc while the mic is on drops what was heard.
                    guard model.dictation.isActive else { return false }
                    model.cancelDictation()
                    return true
                }
                HStack(spacing: 6) {
                    Menu {
                        Button("Attach Files to This Chat…") { if let id = thread?.id { model.addContextFiles(to: .thread(id)) } }
                            .disabled(thread == nil)
                        if let folderID = thread?.folderID {
                            Button("Add Files to Project…") { model.addContextFiles(to: .folder(folderID)) }
                        }
                    } label: {
                        Image(systemName: "plus").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.textMuted)
                            .frame(width: 28, height: 28)
                            .background(Palette.card, in: Circle())
                            .overlay(Circle().strokeBorder(Palette.edge, lineWidth: 1))
                            .contentShape(Circle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .help("Attach files")
                    if let thread {
                        let participants = model.participants(of: thread)
                        ParticipantsMenu(participants: participants, mergeAnswers: thread.mergeAnswers == true,
                                         onMerge: { model.send(.setMergeAnswers(threadID: thread.id, enabled: $0)) },
                                         replyMode: thread.effectiveReplyMode,
                                         onReplyMode: { model.send(.setReplyMode(threadID: thread.id, mode: $0)) },
                                         compact: inPanel) { new in
                            model.send(.setParticipants(threadID: thread.id, participants: new))
                        }
                        if let first = participants.first {
                            EffortMenu(selection: first, compact: inPanel) { level in model.updateOrchestrator { $0.effort = level } }
                        }
                    }
                    if model.hasRepository { DelegationButton(compact: inPanel) }
                    Spacer()
                    DictationButton()
                    if model.isBusy {
                        Button { model.send(.cancelPlanning) } label: {
                            Image(systemName: "stop.fill").font(.system(size: 10)).foregroundStyle(Palette.base)
                                .frame(width: 28, height: 28).background(Palette.text, in: Circle())
                        }
                        .buttonStyle(.plain).help("Stop")
                    } else {
                        Button { plan() } label: {
                            if inPanel {
                                Image(systemName: "list.bullet.rectangle").font(.system(size: 12, weight: .medium))
                            } else {
                                Label("Plan", systemImage: "list.bullet.rectangle").font(.system(size: 12, weight: .medium))
                            }
                        }
                        .buttonStyle(.secondary)
                        .keyboardShortcut(.return, modifiers: [.command, .shift])
                        .disabled(!canSend || !model.hasRepository)
                        .help("Ask the first AI for a task plan (⇧⌘↩)")
                        Button(action: send) {
                            Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold))
                                .foregroundStyle(canSend ? Palette.onAccent : Palette.textFaint)
                                .frame(width: 28, height: 28)
                                .background(canSend ? Palette.accent : Palette.accent.opacity(0.08), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(!canSend)
                        .help("Send (↩)")
                    }
                }
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 10)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(dropTargeted ? Palette.accent : (focused ? Palette.accent.opacity(0.55) : Palette.edge), lineWidth: 1))
            // While a reply is being written, a short stretch of light travels round the edge.
            .travellingEdge(model.isBusy, cornerRadius: 16)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            .dropDestination(for: URL.self) { urls, _ in
                guard let id = thread?.id else { return false }
                let files = urls.filter(\.isFileURL).map(\.path)
                if !files.isEmpty { model.send(.addContextFiles(paths: files, target: .thread(id))) }
                return !files.isEmpty
            } isTargeted: { dropTargeted = $0 }

            if !inPanel {
                Text(hint).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            }
        }
        .padding(.horizontal, inPanel ? 12 : 28).padding(.top, 6).padding(.bottom, inPanel ? 12 : 14)
        .frame(maxWidth: inPanel ? .infinity : ChatView.column + 56).frame(maxWidth: .infinity)
        .background(Palette.base)
        .onChange(of: model.composerFocusRequest) { focused = true }
        .onChange(of: model.composerText) { model.composerEdited() }
        .onAppear { focused = true }
    }

    private var hint: String {
        switch model.dictation.state {
        case .listening: return "Listening  ·  ↩ send  ·  ✓ or ⇧⌘D keep  ·  esc drop what was heard"
        case .downloading: return "Downloading the speech model for your language — once, then dictation works offline"
        case .starting, .finishing, .idle: break
        }
        // An empty chat lists the keys above the composer already; say only what that list doesn't.
        if model.chat.isEmpty {
            return model.hasRepository ? "drop files to attach  ·  ⇧⌘D dictate"
                                       : "general chat — open a repository to plan and run work"
        }
        return model.hasRepository ? "↩ send  ·  ⇧↩ new line  ·  ⇧⌘↩ plan  ·  / commands  ·  drop files to attach  ·  ⇧⌘D dictate"
                                   : "↩ send  ·  ⇧↩ new line  ·  / commands  ·  general chat — open a repository to plan and run work"
    }

    private var placeholder: String {
        let names = model.participants(of: model.activeThread).map(\.provider.displayName)
        guard let lead = names.first else { return "Message…" }
        if names.count > 1, model.activeThread?.effectiveReplyMode != .panel {
            return "Message \(lead) — it brings in \(names.dropFirst().joined(separator: " and ")) when useful…"
        }
        return "Message \(names.joined(separator: " + "))…"
    }

    private func send() {
        if model.dictation.isActive {
            // Return while the mic is on sends once the last words have landed.
            Task { await model.dictation.finish(); send() }
            return
        }
        guard canSend else { return }
        if let first = suggestions.first, trimmed.count > 1, !SlashCommand.all.contains(where: { "/" + $0.name == trimmed }) {
            // Return on a partly typed command picks the top suggestion.
            model.composerText = first.argument.isEmpty ? "" : "/\(first.name) "
            if first.argument.isEmpty { _ = model.runSlashCommand("/" + first.name) }
            return
        }
        if model.runSlashCommand(trimmed) {
            model.composerText = ""
            return
        }
        model.send(.sendMessage(text: trimmed))
        model.composerText = ""
    }

    private func plan() {
        if model.dictation.isActive {
            Task { await model.dictation.finish(); plan() }
            return
        }
        guard canSend else { return }
        model.send(.generatePlan(text: trimmed))
        model.composerText = ""
    }
}

/// The composer's mic. Idle: a mic in a circle. Listening: ✕ drops what was heard, the bars follow your voice, and
/// ✓ keeps it. The words appear in the message as they're recognised.
struct DictationButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let dictation = model.dictation
        switch dictation.state {
        case .idle:
            Button { model.toggleDictation() } label: {
                Image(systemName: "mic").font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Dictation.isSupported ? Palette.textMuted : Palette.textFaint)
                    .frame(width: 28, height: 28)
                    .background(Palette.card, in: Circle())
                    .overlay(Circle().strokeBorder(Palette.edge, lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!Dictation.isSupported)
            .help(Dictation.isSupported ? "Dictate (⇧⌘D)" : Dictation.unsupported)
            .accessibilityLabel("Dictate")
        case .starting, .downloading:
            Button { model.cancelDictation() } label: {
                Spinner(size: 12)
                    .frame(width: 28, height: 28)
                    .background(Palette.card, in: Circle())
                    .overlay(Circle().strokeBorder(Palette.sage.opacity(0.4), lineWidth: 1))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(dictation.state == .downloading ? "Downloading the speech model… click to cancel" : "Getting the microphone ready… click to cancel")
        case .listening, .finishing:
            HStack(spacing: 6) {
                Button { model.cancelDictation() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.textMuted)
                        .frame(width: 22, height: 22).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Drop what was heard (esc)")
                .accessibilityLabel("Cancel dictation")
                LevelBars(level: dictation.level, live: dictation.state == .listening)
                Button { model.toggleDictation() } label: {
                    Group {
                        if dictation.state == .finishing {
                            Spinner(size: 11, lineWidth: 1.6)
                        } else {
                            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Palette.onAccent)
                        }
                    }
                    .frame(width: 28, height: 28)
                    .background(dictation.state == .finishing ? Palette.card : Palette.accent, in: Circle())
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(dictation.state == .finishing)
                .help("Keep what was heard (⇧⌘D)")
                .accessibilityLabel("Stop dictation")
            }
            .padding(.leading, 4)
            .background(Palette.accentWash, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.sage.opacity(0.35), lineWidth: 1))
        }
    }
}

/// Five bars that rise with the mic's level.
private struct LevelBars: View {
    let level: Double
    let live: Bool
    private static let weights: [Double] = [0.45, 0.8, 1, 0.7, 0.4]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(Self.weights.indices, id: \.self) { index in
                Capsule()
                    .fill(Palette.accent.opacity(live ? 0.9 : 0.4))
                    .frame(width: 3, height: 3 + 13 * level * Self.weights[index])
            }
        }
        .frame(width: 26, height: 18)
        .animation(.easeOut(duration: 0.09), value: level)
        .accessibilityHidden(true)
    }
}

/// A text editor that grows with its text up to a limit; Return sends, Shift-Return adds a line.
struct GrowingEditor: View {
    @Binding var text: String
    let placeholder: String
    var focused: FocusState<Bool>.Binding
    let onReturn: () -> Void
    /// Esc; returns whether it was used.
    var onEscape: () -> Bool = { false }
    @State private var textHeight: CGFloat = 22

    var body: some View {
        ZStack(alignment: .topLeading) {
            // A hidden copy of the text, same font and wrap width, measures how tall the editor should be.
            Text(text.isEmpty || text.hasSuffix("\n") ? text + " " : text)
                .font(.system(size: 14)).lineSpacing(2)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .background(GeometryReader { geo in
                    Color.clear
                        .onAppear { textHeight = geo.size.height }
                        .onChange(of: geo.size.height) { _, h in textHeight = h }
                })
            TextEditor(text: $text)
                .focused(focused)
                .font(.system(size: 14)).lineSpacing(2)
                .scrollContentBackground(.hidden)
                .scrollIndicators(.never)
                .foregroundStyle(Palette.text)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) || press.modifiers.contains(.option) { return .ignored }
                    if press.modifiers.contains(.command) { return .ignored }
                    onReturn()
                    return .handled
                }
                .onKeyPress(.escape) { onEscape() ? .handled : .ignored }
            if text.isEmpty {
                Text(placeholder).font(.system(size: 14)).foregroundStyle(Palette.textFaint)
                    .padding(.horizontal, 5).allowsHitTesting(false)
            }
        }
        .frame(height: min(max(textHeight, 22), 220), alignment: .top)
        .clipped()
        .padding(.horizontal, 2)
    }
}

struct AttachmentChip: View {
    let file: ContextFile
    let remove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: file.isText ? "doc.text" : "doc").font(.system(size: 11)).foregroundStyle(Palette.accent)
            Text(file.name).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1)
            Text(Format.bytes(file.bytes)).font(.system(size: 10.5)).foregroundStyle(Palette.textFaint)
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold)).foregroundStyle(hovered ? Palette.text : Palette.textFaint)
            }
            .buttonStyle(.plain).help("Remove from chat")
        }
        .padding(.horizontal, 8).frame(height: 26)
        .background(Palette.base, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.edge, lineWidth: 1))
        .onHover { hovered = $0 }
        .help(file.isText ? "\(file.name) — given to the AIs in full" : "\(file.name) — not text; the AIs only see its name")
    }
}

/// Picks which AIs answer in a chat (or a project's new chats) and the model each one uses.
struct ParticipantsMenu: View {
    @Environment(AppModel.self) private var model
    let participants: [ModelSelection]
    var mergeAnswers = false
    /// Set in chats (not on project pages): offers merging several answers into one.
    var onMerge: ((Bool) -> Void)? = nil
    var replyMode: ChatReplyMode = .orchestrated
    /// Set in chats: one orchestrated answer, or every AI answering.
    var onReplyMode: ((ChatReplyMode) -> Void)? = nil
    /// In the chat panel beside the tabs: the AIs' marks only, the names in the help tag.
    var compact = false
    let onChange: ([ModelSelection]) -> Void
    @State private var hovered = false

    var body: some View {
        Menu {
            Section("Orchestrator — decides who to ask, answers and writes plans") {
                ForEach(model.chatAgents) { agent in
                    Button { makeFirst(agent.provider) } label: {
                        let title = agent.displayName + (agent.available ? "" : " — not ready")
                        if participants.first?.provider == agent.provider { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                    .disabled(!agent.available)
                }
            }
            Section(replyMode == .panel ? "Second opinions — also answer, after the orchestrator" : "Team — the orchestrator asks them for input") {
                ForEach(model.chatAgents.filter { $0.provider != participants.first?.provider }) { agent in
                    Toggle(agent.displayName + (agent.available ? "" : " — not ready"), isOn: included(agent.provider))
                        .disabled(!agent.available && !isIncluded(agent.provider))
                }
            }
            if participants.count > 1, let onReplyMode {
                Section("How they answer") {
                    Button { onReplyMode(.orchestrated) } label: {
                        let title = "One answer — the orchestrator consults the team"
                        if replyMode == .orchestrated { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                    Button { onReplyMode(.panel) } label: {
                        let title = "Each AI answers in turn"
                        if replyMode == .panel { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                    if replyMode == .panel, let onMerge {
                        Toggle("Then merge the answers into one", isOn: Binding(get: { mergeAnswers }, set: { onMerge($0) }))
                    }
                }
            }
            Section("Model and thinking effort") {
                ForEach(participants, id: \.provider) { p in
                    Menu("\(p.provider.displayName) — \(model.shortLabel(p))") {
                        SelectionMenuItems(current: p, providers: [p.provider]) { picked in
                            onChange(participants.map { $0.provider == p.provider ? picked : $0 })
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                HStack(spacing: -5) {
                    ForEach(participants, id: \.provider) { ProviderAvatar(provider: $0.provider, size: 18) }
                }
                if !compact {
                    Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(hovered ? Palette.text : Palette.textSoft).lineLimit(1)
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(Palette.textFaint)
            }
            .padding(.leading, 5).padding(.trailing, 9).frame(height: 28)
            .background(hovered ? Palette.accent.opacity(0.09) : Palette.accent.opacity(0.035), in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.edge, lineWidth: 1))
            .contentShape(Capsule())
            .onHover { hovered = $0 }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(compact ? "\(title): choose the AIs and models" : "Choose the AIs and models")
    }

    private var title: String {
        guard let first = participants.first else { return "Choose AI" }
        let lead = "\(first.provider.displayName) · \(model.modelLabel(first))"
        return participants.count == 1 ? lead : lead + " + \(participants.count - 1)"
    }

    private func isIncluded(_ provider: AgentProvider) -> Bool { participants.contains { $0.provider == provider } }

    private func included(_ provider: AgentProvider) -> Binding<Bool> {
        Binding(get: { isIncluded(provider) }, set: { on in
            var list = participants
            if on, !isIncluded(provider) { list.append(ModelSelection(provider: provider)) }
            if !on {
                guard list.count > 1 else { return }
                list.removeAll { $0.provider == provider }
            }
            onChange(list)
        })
    }

    /// The orchestrator moves to the front; it joins the chat if it was not in it.
    private func makeFirst(_ provider: AgentProvider) {
        var list = participants
        let existing = list.first { $0.provider == provider } ?? ModelSelection(provider: provider)
        list.removeAll { $0.provider == provider }
        list.insert(existing, at: 0)
        onChange(list)
    }
}

// MARK: - Plan

struct PlanCard: View {
    @Environment(\.inChatPanel) private var inPanel
    @Environment(AppModel.self) private var model
    let proposed: ProposedPlan
    /// Approve once: each task that passes is merged and the next one starts. Remembered between plans.
    @AppStorage("platform.plan.mergeWhenReady") private var mergeWhenReady = true

    var body: some View {
        let problems = model.status.repositoryProblems
        let tasks = proposed.plan.tasks
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.rectangle").font(.system(size: 12)).foregroundStyle(Palette.accent)
                Text(proposed.smallJob == true ? "Small job" : "Proposed plan").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.text)
                Text("\(tasks.count) task\(tasks.count == 1 ? "" : "s") · by \(proposed.orchestrator.provider.displayName)")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                if let check = proposed.check { checkBadge(check) }
                Spacer(minLength: 6)
                // The order of work; beside the tabs there's no room for it, and each task row shows its AI.
                if !inPanel { lineup(tasks).fixedSize() }
            }
            .lineLimit(1)
            .padding(.horizontal, 14).frame(height: 36)
            .background(Palette.well)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            VStack(alignment: .leading, spacing: 12) {
                Text(proposed.plan.goal).font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text)
                ForEach(tasks, id: \.id) { task in
                    HStack(alignment: .top, spacing: 10) {
                        Text(task.id).font(.system(size: 11.5, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.accent)
                            .frame(width: 26, alignment: .leading).padding(.top, 5)
                        VStack(alignment: .leading, spacing: 5) {
                            if inPanel {
                                // Narrow: the title on its own line, then what kind of work and who does it.
                                Text(task.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 8) {
                                    kindChip(task)
                                    Spacer(minLength: 4)
                                    workerMenu(task)
                                }
                            } else {
                                HStack(spacing: 8) {
                                    Text(task.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                                    kindChip(task)
                                    Spacer(minLength: 8)
                                    workerMenu(task)
                                }
                            }
                            Text(task.description).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(Array(task.acceptanceCriteria.enumerated()), id: \.offset) { _, c in
                                HStack(alignment: .top, spacing: 6) {
                                    Image(systemName: "checkmark").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Palette.textFaint).padding(.top, 4)
                                    Text(c).font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.top, 2)
                VStack(alignment: .leading, spacing: 8) {
                    Text(howItRuns).font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle(isOn: $mergeWhenReady) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Merge each task as it passes, then start the next")
                            Text("Approve once. You're only called back if a task fails after its retries or its review raises concerns. Nothing is pushed.")
                                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.themed)
                }
                if let paused = model.ledger?.activePlan, PlanProgress.isStalled(model.activePlanTasks) {
                    let unfinished = model.activePlanTasks.filter { $0.status != .merged }.map(\.definition.id).joined(separator: ", ")
                    Callout(text: "Approving this sets aside the paused plan \"\(paused.plan.goal)\" (\(unfinished) unfinished). Its merged work stays, and failed tasks keep their worktrees.",
                            tint: Palette.sage, icon: "pause.circle")
                }
                if let check = proposed.check, !check.passed, check.revised != true, !check.issues.isEmpty {
                    Callout(text: "\(model.longLabel(check.reviewer)) raised \(check.issues.count == 1 ? "a point" : "\(check.issues.count) points") the planner couldn't fix:\n"
                            + check.issues.prefix(5).map { "• " + $0 }.joined(separator: "\n"), tint: Palette.warn)
                }
                ForEach(problems, id: \.self) { ProblemCallout(problem: $0) }
                HStack(spacing: 8) {
                    Button(mergeWhenReady && tasks.count > 1 ? "Approve and run all \(tasks.count)" : "Approve and run") {
                        model.send(.approvePlan(planID: proposed.id, mergeWhenReady: mergeWhenReady))
                    }
                    .buttonStyle(.primary).disabled(!problems.isEmpty)
                    Button("Revise") {
                        model.composerText = "Revise the plan: "
                        model.composerFocusRequest += 1
                    }.buttonStyle(.secondary)
                    Spacer()
                    Button("Reject") { model.send(.rejectPlan(planID: proposed.id)) }.buttonStyle(.secondaryDestructive)
                }
                .padding(.top, 4)
            }
            .padding(14)
        }
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.sage.opacity(0.22), lineWidth: 1))
    }

    @ViewBuilder private func kindChip(_ task: TaskDefinition) -> some View {
        if let kind = task.kind {
            Label(kind.title, systemImage: kind.symbol).font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Palette.sage)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 6).frame(height: 18)
                .background(Palette.accentWash, in: Capsule())
        }
    }

    private func worker(for task: TaskDefinition) -> ModelSelection {
        proposed.assignments?[task.id] ?? proposed.routed?[task.id] ?? model.assignment(for: task)
    }

    /// Who read the plan before you: passed, revised after the check, or with points still open.
    private func checkBadge(_ check: PlanCheck) -> some View {
        let who = check.reviewer.provider.displayName
        let (text, symbol, tint): (String, String, Color) = check.passed
            ? ("Checked by \(who)", "checkmark.shield", Palette.sage)
            : check.revised == true
                ? ("Revised after \(who)'s check", "checkmark.shield", Palette.sage)
                : ("\(who) raised \(check.issues.count) point\(check.issues.count == 1 ? "" : "s")", "exclamationmark.shield", Palette.warn)
        let detail = check.issues.isEmpty ? check.summary : check.issues.map { "• " + $0 }.joined(separator: "\n")
        return Label(text, systemImage: symbol)
            .font(.system(size: 10.5, weight: .medium)).foregroundStyle(tint)
            .padding(.horizontal, 6).frame(height: 18)
            .background(Palette.accentWash, in: Capsule())
            .help(detail)
    }

    /// Who runs the task: the route for its kind, or the user's pick. Click to change the AI, model or effort.
    private func workerMenu(_ task: TaskDefinition) -> some View {
        let selection = worker(for: task)
        let picked = proposed.assignments?[task.id] != nil
        return Menu {
            SelectionMenuItems(current: selection, tasks: true) { choice in
                model.send(.setPlanWorker(planID: proposed.id, taskID: task.id, worker: choice))
            }
            if picked {
                Divider()
                Button("Use the \(task.kind?.title.lowercased() ?? "default") route") {
                    model.send(.setPlanWorker(planID: proposed.id, taskID: task.id, worker: nil))
                }
            }
        } label: {
            HStack(spacing: 5) {
                if !picked, proposed.routingNotes?[task.id] != nil {
                    Image(systemName: "arrow.triangle.swap").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Palette.accent)
                }
                ProviderAvatar(provider: selection.provider, size: 14)
                ChipLabel(text: model.shortLabel(selection), tint: picked ? Palette.accentBright : Palette.textSoft)
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(model.longLabel(selection) + (picked ? " · your pick"
            : proposed.routingNotes?[task.id].map { " · moved by this repository's record: \($0)" } ?? " · routed by the kind of work; click to change"))
    }

    /// T1 → T2 → T3, each with its AI's avatar.
    private func lineup(_ tasks: [TaskDefinition]) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(tasks.enumerated()), id: \.offset) { index, task in
                if index > 0 { Image(systemName: "arrow.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Palette.textFaint) }
                HStack(spacing: 3) {
                    ProviderAvatar(provider: worker(for: task).provider, size: 12)
                    Text(task.id).font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.textMuted)
                }
            }
        }
        .help("Runs in this order; each task starts from the work merged before it.")
    }

    private var howItRuns: String {
        let checks = (model.config?.verificationCommands ?? []).map(\.id)
        let gate = checks.isEmpty ? "your checks" : checks.joined(separator: ", ")
        let autopilot = model.config?.autopilot ?? Autopilot()
        let review = autopilot.crossReview ? " and a review by another AI" : ""
        let retry = autopilot.retries > 0 ? " A failed attempt is retried, thinking harder and then by the other AI, before you're asked." : ""
        return "Runs in order, each task in its own worktree from the work merged before it. Each must pass \(gate)\(review).\(retry)"
    }
}

/// Starts a new SwiftUI app (an Xcode project with tests) in a repository with nothing to check yet.
struct StartAppMenu: View {
    @Environment(AppModel.self) private var model
    @State private var hovered = false

    var body: some View {
        Menu {
            Button("Mac App") { model.send(.startSwiftUIApp(macOS: true, iOS: false)) }
            Button("iPhone and iPad App") { model.send(.startSwiftUIApp(macOS: false, iOS: true)) }
            Button("App for Mac, iPhone and iPad") { model.send(.startSwiftUIApp(macOS: true, iOS: true)) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "swift").font(.system(size: 11.5))
                Text("Start a SwiftUI App")
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Palette.sage)
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(hovered ? Palette.text : Palette.textSoft)
            .padding(.horizontal, 11).padding(.vertical, 5.5)
            .background(hovered ? Palette.cardHover : Palette.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Palette.sage.opacity(hovered ? 0.45 : 0.16), lineWidth: 1))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Writes a new SwiftUI app with a test target into this repository, commits it, and uses its build and tests as the checks")
    }
}

/// A repository problem, with the fix next to it when there is one.
struct ProblemCallout: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let problem: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Callout(text: problem, tint: Palette.warn)
            if problem == RepositoryProblem.noChecks {
                HStack(spacing: 8) {
                    Button { model.send(.detectCommands) } label: { Label("Find Checks", systemImage: "wand.and.stars") }
                        .buttonStyle(.primary)
                    Button("Commands Settings…") {
                        model.requestedSettingsTab = "Commands"
                        openSettings()
                    }
                    .buttonStyle(.secondary)
                    StartAppMenu()
                }
                Text("Checks are the commands (build, tests, lint) every task must pass before it merges. Starting a new app gives it a build and tests to pass.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

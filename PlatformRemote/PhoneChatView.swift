import PlatformKit
import SwiftUI

/// The Mac's active chat: read it, ask, ask for a plan, stop a reply, switch chats.
struct PhoneChatView: View {
    @Environment(RemoteModel.self) private var model
    @State private var draft = ""
    @FocusState private var composing: Bool

    private var board: RemoteBoard { model.board }
    private var thread: ChatThread? { board.workspace?.activeThread }
    private var replyingHere: Bool {
        (board.status.chatRunning || board.status.plannerRunning)
            && (board.status.replyingThreadID == nil || board.status.replyingThreadID == thread?.id)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ConnectionBanner()
                        if board.chat.isEmpty && board.hasSnapshot {
                            Text("Nothing in this chat yet. Ask anything about the repository, or ask for a plan with the clipboard button.")
                                .font(.system(size: 14)).foregroundStyle(Tone.textMuted).padding(.top, 20)
                        }
                        ForEach(board.chat) { message in MessageView(message: message) }
                        if let proposed = board.proposedPlan, proposed.threadID == nil || proposed.threadID == thread?.id {
                            PlanCard(proposed: proposed)
                        }
                        if replyingHere { replyingView }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: board.chat.count) { withAnimation { reader.scrollTo("end", anchor: .bottom) } }
                .onChange(of: board.streamingText?.count ?? 0) { reader.scrollTo("end", anchor: .bottom) }
                .onAppear { reader.scrollTo("end", anchor: .bottom) }
            }
            .safeAreaInset(edge: .bottom) { composer }
            .background(Tone.base.ignoresSafeArea())
            .navigationTitle(thread?.title ?? "Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Tone.base, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { chatsMenu } }
        }
    }

    private var replyingView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Tone.accent)
                Text(board.status.replyingNote ?? (board.status.plannerRunning ? "Planning…" : "Writing…"))
                    .font(.system(size: 13)).foregroundStyle(Tone.textMuted).lineLimit(2)
            }
            if let text = board.streamingText {
                RichText(text: text).opacity(0.9)
            }
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message the Mac's AIs", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($composing)
                .font(.system(size: 16))
                .foregroundStyle(Tone.text)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Tone.raised, in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(composing ? Tone.accent.opacity(0.7) : Tone.edge, lineWidth: 1))
            if replyingHere {
                circleButton("stop.fill", label: "Stop") { model.send(.cancelPlanning) }
            } else {
                circleButton("list.bullet.clipboard", label: "Ask for a plan", enabled: canSend) { submit(plan: true) }
                circleButton("arrow.up", label: "Send", enabled: canSend, prominent: true) { submit(plan: false) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Tone.base.opacity(0.96))
        .overlay(alignment: .top) { Rectangle().fill(Tone.hairline).frame(height: 1) }
    }

    private var canSend: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.isConnected }

    private func submit(plan: Bool) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        model.send(plan ? .generatePlan(text: text) : .sendMessage(text: text))
        draft = ""
    }

    private func circleButton(_ symbol: String, label: String, enabled: Bool = true, prominent: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(prominent ? Tone.accentBright : Tone.textSoft)
                .frame(width: 38, height: 38)
                .background(Tone.raised, in: Circle())
                .overlay(Circle().strokeBorder(prominent ? Tone.accent.opacity(0.85) : Tone.lavenderGray.opacity(0.45), lineWidth: 1))
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(label)
    }

    private var chatsMenu: some View {
        Menu {
            Button { model.send(.newChat(folderID: thread?.folderID)) } label: { Label("New Chat", systemImage: "square.and.pencil") }
            if let threads = board.workspace?.threads.filter({ $0.messageCount > 0 }), !threads.isEmpty {
                Section("Chats") {
                    ForEach(threads.prefix(25)) { item in
                        Button { model.send(.selectChat(threadID: item.id)) } label: {
                            if item.id == thread?.id { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "bubble.left.and.text.bubble.right").foregroundStyle(Tone.accent)
        }
        .accessibilityLabel("Chats")
    }
}

private struct MessageView: View {
    let message: ChatMessage

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 48)
                Text(message.text).font(.system(size: 15.5)).foregroundStyle(Tone.text)
                    .padding(.horizontal, 13).padding(.vertical, 9)
                    .background(Tone.accentWash, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Tone.edge, lineWidth: 1))
                    .textSelection(.enabled)
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 6) {
                Text(message.provider?.displayName ?? "Platform").font(.system(size: 12, weight: .semibold)).foregroundStyle(Tone.lavenderGray)
                RichText(text: message.text)
            }
        case .system:
            Text(message.text).font(.system(size: 12.5)).foregroundStyle(Tone.textFaint).frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
        }
    }
}

/// Markdown as a phone can show it: inline styling, fenced code and tables in monospace that scrolls sideways.
struct RichText: View {
    let text: String

    private enum Block: Identifiable {
        case prose(Int, String)
        case code(Int, String)
        case table(Int, [[String]])
        var id: Int { switch self { case .prose(let id, _), .code(let id, _), .table(let id, _): id } }
    }

    private var blocks: [Block] {
        var blocks: [Block] = []
        var prose: [String] = []
        var code: [String] = []
        var inFence = false
        var table: [[String]] = []
        func flushTable() {
            if !table.isEmpty { blocks.append(.table(blocks.count, table)) }
            table = []
        }
        func flushProse() {
            let joined = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.isEmpty { blocks.append(.prose(blocks.count, joined)) }
            prose = []
        }
        func flushCode() {
            blocks.append(.code(blocks.count, code.joined(separator: "\n")))
            code = []
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flushTable()
                if inFence { flushCode() } else { flushProse() }
                inFence.toggle()
            } else if inFence {
                code.append(line)
            } else if trimmed.hasPrefix("|") {
                if table.isEmpty { flushProse() }
                let cells = trimmed.split(separator: "|", omittingEmptySubsequences: false).dropFirst()
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                let row = cells.last == "" ? Array(cells.dropLast()) : Array(cells)
                // The |---|:--:| line under the header only shapes the table.
                if !row.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-:".contains($0) } }) { table.append(row) }
            } else {
                flushTable()
                prose.append(line)
            }
        }
        if inFence { flushCode() } else { flushTable(); flushProse() }
        return blocks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                switch block {
                case .prose(_, let text):
                    Text(Self.attributed(text)).font(.system(size: 15.5)).foregroundStyle(Tone.textSoft).tint(Tone.accent)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                case .code(_, let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Tone.textSoft)
                            .textSelection(.enabled).padding(10)
                    }
                    .background(Tone.raised, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Tone.hairline, lineWidth: 1))
                case .table(_, let rows):
                    TableView(rows: rows)
                }
            }
        }
    }

    /// A Markdown table as a grid: the header row bold, sideways scrolling when it's wider than the phone.
    private struct TableView: View {
        let rows: [[String]]

        var body: some View {
            let columns = rows.map(\.count).max() ?? 0
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(0..<columns, id: \.self) { column in
                                Text(RichText.attributed(column < row.count ? row[column] : ""))
                                    .font(.system(size: 14, weight: index == 0 ? .semibold : .regular))
                                    .foregroundStyle(index == 0 ? Tone.text : Tone.textSoft)
                                    .frame(maxWidth: 260, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.vertical, 8)
                            }
                        }
                        if index < rows.count - 1 {
                            Rectangle().fill(index == 0 ? Tone.edge : Tone.hairline).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .background(Tone.raised, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Tone.hairline, lineWidth: 1))
        }
    }

    static func attributed(_ text: String) -> AttributedString {
        // Headings and bullets keep their line; inline styling (bold, code, links) is rendered.
        let cleaned = text.components(separatedBy: "\n").map { line -> String in
            if line.hasPrefix("#") {
                let title = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                return title.isEmpty ? "" : "**\(title)**"
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") { return "• " + line.dropFirst(2) }
            return line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : line
        }.joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: cleaned, options: options)) ?? AttributedString(cleaned)
    }
}

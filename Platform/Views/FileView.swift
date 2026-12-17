import AppKit
import SwiftUI
import PlatformKit

/// A file of the repository in a tab: coloured, with line numbers. Click a line number (shift-click for a range) to
/// pick lines, then ask about them or ask for a change from the chat bar at the bottom or the chat beside it. Platform
/// doesn't edit files here: the AIs do, in their own worktrees, and you merge what passes. A file you started from the
/// explorer (New File) shows what it will be until an AI has made it.
struct FileView: View {
    @Environment(AppModel.self) private var model
    let path: String
    @State private var loaded: Loaded?
    @State private var lines: [AttributedString] = []

    enum Loaded: Equatable {
        case text(String)
        case image(NSImage)
        case binary(Int)
        case tooLarge(Int)
        case missing
        case unreadable(String)

        var isText: Bool { if case .text = self { true } else { false } }
    }

    nonisolated static let limit = 2_000_000

    private var url: URL? {
        model.status.repositoryPath.map { URL(fileURLWithPath: $0).appendingPathComponent(path) }
    }

    /// Changes when the file may have changed on disk: a merge, a pull, or git seeing new edits.
    private var reloadKey: String {
        let code = model.gitOverview?.changes.first { $0.path == path }?.code ?? "-"
        return "\(model.status.currentHead ?? "")|\(code)|\(model.gitOverview?.changes.count ?? 0)"
    }

    private var isDraft: Bool { model.draftFiles.contains(path) }

    var body: some View {
        VStack(spacing: 0) {
            Breadcrumbs(path: path, loaded: loaded)
            Group {
                switch loaded {
                case .missing where isDraft:
                    DraftNotice(path: path)
                case nil:
                    Spinner(size: 18).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .text:
                    CodeLines(path: path, lines: lines)
                case .image(let image):
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                            .frame(maxWidth: min(image.size.width, 1600), maxHeight: min(image.size.height, 1600))
                            .padding(24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .binary(let size):
                    notice("doc.zipper", "A binary file", "\(Format.bytes(size)). Platform shows text and images.")
                case .tooLarge(let size):
                    notice("doc.text.magnifyingglass", "Too large to show here", "\(Format.bytes(size)); Platform shows files up to \(Format.bytes(Self.limit)).")
                case .missing:
                    notice("questionmark.folder", "Not in the working tree", "It was deleted or moved.")
                case .unreadable(let why):
                    notice("exclamationmark.triangle", "Couldn't read this file", why)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if isDraft || loaded.map(\.isText) == true {
                FileChatBar(path: path, code: pickedCode)
            }
        }
        .task(id: reloadKey + (isDraft ? "|draft" : "")) { await load() }
    }

    /// The lines picked in the gutter, to send with what's typed in the chat bar.
    private var pickedCode: String? {
        guard let range = model.fileSelection[path], !lines.isEmpty else { return nil }
        let low = max(1, range.lowerBound), high = min(lines.count, range.upperBound)
        guard low <= high else { return nil }
        return lines[(low - 1)...(high - 1)].map { String($0.characters) }.joined(separator: "\n")
    }

    private func notice(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 26, weight: .light)).foregroundStyle(Palette.textFaint)
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Palette.text)
            Text(detail).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
            if let url {
                Button("Open with Default App") { NSWorkspace.shared.open(url) }.buttonStyle(.secondary).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// What reading the file found, before it reaches the main thread.
    private enum Read: Sendable {
        case text(String, [AttributedString])
        case image(Data, Int)
        case binary(Int)
        case tooLarge(Int)
        case missing
        case unreadable(String)
    }

    private func load() async {
        guard let url else { loaded = .missing; return }
        let kind = FileKind(path: path)
        let ink = Syntax.Ink.current
        let read: Read = await Task.detached(priority: .userInitiated) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = attributes?[.size] as? Int else { return .missing }
            if kind.isImage {
                guard size <= 40_000_000, let data = try? Data(contentsOf: url) else { return .binary(size) }
                return .image(data, size)
            }
            guard size <= FileView.limit else { return .tooLarge(size) }
            let data: Data
            do { data = try Data(contentsOf: url) } catch { return .unreadable(error.localizedDescription) }
            if data.prefix(8_000).contains(0) { return .binary(size) }
            let text = String(decoding: data, as: UTF8.self)
            let family: Syntax.Family = data.count > 600_000 ? .plain : kind.family
            return .text(text, Syntax.lines(text.hasSuffix("\n") ? String(text.dropLast()) : text, family: family, ink: ink))
        }.value
        switch read {
        case .text(let text, let colored):
            loaded = .text(text)
            lines = colored
            // A file you started is here now (merged, or made some other way).
            if isDraft { model.draftFiles.removeAll { $0 == path } }
        case .image(let data, let size):
            loaded = NSImage(data: data).map(Loaded.image) ?? .binary(size)
            lines = []
        case .binary(let size): loaded = .binary(size); lines = []
        case .tooLarge(let size): loaded = .tooLarge(size); lines = []
        case .missing: loaded = .missing; lines = []
        case .unreadable(let why): loaded = .unreadable(why); lines = []
        }
    }
}

// MARK: - Header

private struct Breadcrumbs: View {
    @Environment(AppModel.self) private var model
    let path: String
    let loaded: FileView.Loaded?

    var body: some View {
        let parts = path.split(separator: "/").map(String.init)
        let change = model.gitOverview?.changes.first { $0.path == path }
        HStack(spacing: 5) {
            // The folders give way first (from the left, like VS Code), then the file's name.
            if parts.count > 1 {
                Text(parts.dropLast().joined(separator: "  ›  ") + "  ›")
                    .foregroundStyle(Palette.sage)
                    .truncationMode(.head)
                    .layoutPriority(0)
            }
            HStack(spacing: 5) {
                FileIcon(path: path, size: 11.5)
                Text(parts.last ?? path).foregroundStyle(Palette.text).truncationMode(.middle)
                if model.draftFiles.contains(path) {
                    Text("NEW").font(.system(size: 9, weight: .bold)).tracking(0.5).foregroundStyle(Palette.accent)
                        .padding(.horizontal, 4).frame(height: 15)
                        .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Palette.accent.opacity(0.5), lineWidth: 1))
                        .help("Not made yet: an AI writes it when you approve the job the chat proposes")
                } else if let change {
                    let added = change.code == "?" || change.code == "A"
                    Text(change.code == "?" ? "U" : change.code)
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(added ? Palette.pass : change.code == "D" ? Palette.fail : Palette.sky)
                        .help(change.code == "?" ? "Untracked: new, not committed yet" : added ? "Added" : "Modified since the last commit")
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            // Where you are in the file and what it is: what the status bar used to say.
            HStack(spacing: 8) {
                if let picked = model.fileSelection[path] {
                    Text(picked.count == 1 ? "Ln \(picked.lowerBound)" : "Ln \(picked.lowerBound)–\(picked.upperBound)").monospacedDigit()
                }
                Text(FileKind(path: path).language)
            }
            .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
            .layoutPriority(-1)
            Button {
                model.composerText = "About `\(path)`: "
                model.pin(.file(path))
                model.revealChat()
            } label: { Label("Ask", systemImage: "bubble.left").font(.system(size: 11.5, weight: .medium)) }
                .buttonStyle(HeaderChipStyle())
                .help("Ask about this file in the chat")
            if let root = model.status.repositoryPath {
                Menu {
                    Button("Open with Default App") { NSWorkspace.shared.open(URL(fileURLWithPath: root).appendingPathComponent(path)) }
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root).appendingPathComponent(path)])
                    }
                    Button("Copy Path") { copy(path) }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Palette.sage)
                        .frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(height: 30)
        .background(Palette.base)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }
}

// MARK: - Code

private struct CodeLines: View {
    @Environment(AppModel.self) private var model
    let path: String
    let lines: [AttributedString]
    @State private var anchor: Int?

    var body: some View {
        let picked = model.fileSelection[path]
        let gutter = CGFloat(max(3, String(lines.count).count)) * 8 + 22
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        let number = index + 1
                        let inPick = picked?.contains(number) == true
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            Text("\(number)")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(inPick ? Palette.accentBright : Palette.textFaint.opacity(0.75))
                                .frame(width: gutter - 14, alignment: .trailing)
                                .padding(.trailing, 14)
                                .contentShape(Rectangle())
                                .onTapGesture { pick(number) }
                                .help("Click to pick this line, shift-click for a range")
                            Indented(line: line)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.trailing, 20)
                        }
                        .padding(.vertical, 1.5)
                        .background(inPick ? Palette.accent.opacity(0.10) : .clear)
                        .overlay(alignment: .leading) {
                            if inPick { Rectangle().fill(Palette.accent).frame(width: 2) }
                        }
                        .id(number)
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 10)
            }
            .scrollIndicators(.automatic)
            .onAppear {
                if let picked { proxy.scrollTo(max(1, picked.lowerBound - 4), anchor: .top) }
            }
            .onChange(of: model.lineRequest) { _, request in
                // Go to Line: a line past the end means the last one.
                guard let request, request.path == path, !lines.isEmpty else { return }
                let line = min(request.line, lines.count)
                if line != request.line { model.fileSelection[path] = line...line }
                // Unanimated: an animated jump to rows a lazy stack hasn't built yet can stop short.
                proxy.scrollTo(max(1, line - 4), anchor: .top)
                DispatchQueue.main.async { proxy.scrollTo(max(1, line - 4), anchor: .top) }
            }
        }
        .overlay(alignment: .bottom) {
            if let picked { PickBar(path: path, lines: picked, code: code(picked)) { model.fileSelection[path] = nil }.padding(.bottom, 14) }
        }
        .animation(.easeOut(duration: 0.12), value: picked)
    }

    private func pick(_ number: Int) {
        if NSEvent.modifierFlags.contains(.shift), let anchor {
            model.fileSelection[path] = min(anchor, number)...max(anchor, number)
        } else if model.fileSelection[path] == number...number {
            model.fileSelection[path] = nil
            anchor = nil
        } else {
            model.fileSelection[path] = number...number
            anchor = number
        }
    }

    private func code(_ range: ClosedRange<Int>) -> String {
        let low = max(1, range.lowerBound), high = min(lines.count, range.upperBound)
        guard low <= high else { return "" }
        return lines[(low - 1)...(high - 1)].map { String($0.characters) }.joined(separator: "\n")
    }
}

/// One line of code. A line too long for the pane wraps under its own indentation, as VS Code's wrapping does, so
/// the shape of the code survives a narrow pane.
private struct Indented: View {
    let line: AttributedString

    var body: some View {
        let chars = line.characters
        let start = chars.firstIndex { $0 != " " && $0 != "\t" } ?? chars.endIndex
        let width = chars.distance(from: chars.startIndex, to: start)
        if width == 0 || start == chars.endIndex || width > 48 {
            text(chars.isEmpty ? AttributedString(" ") : line)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                text(AttributedString(line[chars.startIndex..<start])).fixedSize()
                text(AttributedString(line[start..<chars.endIndex]))
            }
        }
    }

    private func text(_ string: AttributedString) -> some View {
        Text(string)
            .font(.system(size: 12.5, design: .monospaced))
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Floats over picked lines: ask about them or ask for a change, in the chat beside the file.
private struct PickBar: View {
    @Environment(AppModel.self) private var model
    let path: String
    let lines: ClosedRange<Int>
    let code: String
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(lines.count == 1 ? "Line \(lines.lowerBound)" : "Lines \(lines.lowerBound)–\(lines.upperBound)")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.text).monospacedDigit()
            Rectangle().fill(Palette.edge).frame(width: 1, height: 16)
            Button { model.discuss(path: path, lines: lines, code: code, change: false) } label: {
                Label("Ask", systemImage: "bubble.left")
            }
            .buttonStyle(HeaderChipStyle(tint: Palette.textSoft))
            .help("Put these lines in the chat to ask about them")
            Button { model.discuss(path: path, lines: lines, code: code, change: true) } label: {
                Label("Change…", systemImage: "wand.and.rays")
            }
            .buttonStyle(HeaderChipStyle(tint: Palette.accent))
            .help("Say what to change: the AI proposes it as a small job you approve in one click")
            Button { copy(code) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(HeaderChipStyle()).help("Copy")
            Button(action: clear) { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(Palette.textFaint).help("Clear")
        }
        .font(.system(size: 11.5, weight: .medium))
        .fixedSize()
        .padding(.horizontal, 12).frame(height: 38)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Palette.accent.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 16, y: 6)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

// MARK: - A file not made yet

/// The tab of a file you started: what happens next, above the chat bar where you say what it should hold.
private struct DraftNotice: View {
    @Environment(AppModel.self) private var model
    let path: String

    var body: some View {
        VStack(spacing: 12) {
            FileIcon(path: path, size: 30)
            Text((path as NSString).lastPathComponent).font(.system(size: 16, weight: .semibold, design: .monospaced))
                .foregroundStyle(Palette.text)
            Text("A new file, not made yet")
                .font(.system(size: 12.5)).foregroundStyle(Palette.accent)
            VStack(alignment: .leading, spacing: 7) {
                step("1", "Say below what it should hold, or what it's for.")
                step("2", "The chat proposes it as a small job; approve it with one click.")
                step("3", "An AI writes it in its own worktree, the checks run and another AI reviews it.")
                step("4", "Merge it, and it opens here.")
            }
            .padding(.top, 6)
            Button("Discard") { model.discardDraft(path) }
                .buttonStyle(.ghost).padding(.top, 4)
                .help("Forget this file")
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(number).font(.system(size: 10.5, weight: .bold, design: .monospaced)).foregroundStyle(Palette.accent)
                .frame(width: 18, height: 18)
                .overlay(Circle().strokeBorder(Palette.accent.opacity(0.45), lineWidth: 1))
            Text(text).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
        }
    }
}

// MARK: - Chat bar

/// The chat at the bottom of a file: "in this file, do …" or "make this file for …". What you type goes to the chat
/// beside the tabs with the file (and any picked lines) attached; the AI answers there, and proposes a change as a
/// small job you approve in one click.
struct FileChatBar: View {
    @Environment(AppModel.self) private var model
    let path: String
    let code: String?
    @FocusState private var focused: Bool

    var body: some View {
        let draft = model.draftFiles.contains(path)
        let name = (path as NSString).lastPathComponent
        let picked = model.fileSelection[path]
        let text = Binding(get: { model.fileChatText[path] ?? "" }, set: { model.fileChatText[path] = $0 })
        let canSend = !(model.fileChatText[path] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.isBusy && model.receivedSnapshot
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "sparkle").font(.system(size: 10.5)).foregroundStyle(Palette.accent)
                Text(draft ? "Make \(name)" : "Chat about \(name)")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.sage)
                if let picked, !draft {
                    HStack(spacing: 4) {
                        Text(picked.count == 1 ? "line \(picked.lowerBound)" : "lines \(picked.lowerBound)–\(picked.upperBound)")
                            .monospacedDigit()
                        Button { model.fileSelection[path] = nil } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                            .buttonStyle(.plain).help("Send without the picked lines")
                    }
                    .font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.accentBright)
                    .padding(.horizontal, 6).frame(height: 17)
                    .background(Palette.accentWash, in: Capsule())
                }
                Spacer(minLength: 0)
                Text(model.isBusy ? "the chat is answering…" : "↩ send · ⇧↩ new line · answers in the chat beside")
                    .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).lineLimit(1)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField(placeholder(draft: draft, name: name, picked: picked), text: text, axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Palette.text)
                    .lineLimit(1...6)
                    .focused($focused)
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) || press.modifiers.contains(.option) {
                            model.fileChatText[path, default: ""] += "\n"
                            return .handled
                        }
                        model.sendFileChat(path: path, code: code)
                        return .handled
                    }
                    .onExitCommand { focused = false }
                Button { model.sendFileChat(path: path, code: code) } label: {
                    Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold))
                        .foregroundStyle(canSend ? Palette.onAccent : Palette.textFaint)
                        .frame(width: 24, height: 24)
                        .background(canSend ? Palette.accent : Palette.card, in: Circle())
                }
                .buttonStyle(.plain).disabled(!canSend)
                .help(draft ? "Ask the chat to make this file" : "Send to the chat beside the tabs")
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Palette.base, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(focused ? Palette.accent.opacity(0.75) : Palette.edge, lineWidth: 1))
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 10)
        .background(Palette.chrome)
        .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 1) }
        .onChange(of: model.fileChatFocusRequest) { _, _ in if model.activeTab == .file(path) { focused = true } }
        .onAppear { if draft { DispatchQueue.main.async { focused = true } } }
    }

    private func placeholder(draft: Bool, name: String, picked: ClosedRange<Int>?) -> String {
        if draft { return "What should \(name) hold? e.g. “a date helper with format and parse, and tests”" }
        if let picked {
            return picked.count == 1 ? "Ask about line \(picked.lowerBound), or say what to change in it…"
                                     : "Ask about these lines, or say what to change in them…"
        }
        return "Ask about \(name), or tell it what to change: “in this file, …”"
    }
}

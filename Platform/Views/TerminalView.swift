import AppKit
import SwiftUI
import WebKit
import PlatformKit

extension TerminalSession.State {
    @MainActor var color: Color {
        switch self {
        case .running: Palette.accent
        case .exited: Palette.pass
        case .failed: Palette.fail
        case .stopped: Palette.textFaint
        }
    }
}

// MARK: - Side bar

struct TerminalSidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            SideBarHeader(title: "Terminal") {
                Button { model.selection = .terminal(nil) } label: { Image(systemName: "plus") }
                    .buttonStyle(.icon).help("Run a command")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    let requests = model.status.commandRequests ?? []
                    if !requests.isEmpty {
                        Text("Waiting for you").sectionLabel().padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 4)
                        ForEach(requests) { request in
                            CommandRequestCard(request: request, compact: true).padding(.horizontal, 4).padding(.bottom, 6)
                        }
                    }
                    let newSelected = model.selection == .terminal(nil)
                    Button { model.selection = .terminal(nil) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "plus.rectangle").font(.system(size: 12)).foregroundStyle(Palette.accent)
                            Text("New command").font(.system(size: 12.5)).foregroundStyle(newSelected ? Palette.text : Palette.textMuted)
                            Spacer()
                        }
                        .padding(.horizontal, 10).frame(height: 28)
                    }
                    .buttonStyle(SideRowStyle(selected: newSelected))
                    if model.terminals.isEmpty {
                        Text("Dev servers, tests and scripts you run here show up in this list, with their output.")
                            .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                            .padding(.horizontal, 10).padding(.top, 8)
                    }
                    ForEach(model.terminals.reversed()) { TerminalRow(session: $0) }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
    }
}

private struct TerminalRow: View {
    @Environment(AppModel.self) private var model
    let session: TerminalSession

    var body: some View {
        let selected = model.selection == .terminal(session.id)
        Button { model.selection = .terminal(session.id) } label: {
            HStack(alignment: .top, spacing: 8) {
                Group {
                    if session.isRunning { Spinner(size: 9) } else { Circle().fill(session.state.color).frame(width: 7, height: 7) }
                }
                .frame(width: 10, height: 10).padding(.top, 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(selected ? Palette.text : Palette.textSoft).lineLimit(1)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
        }
        .buttonStyle(SideRowStyle(selected: selected))
        .contextMenu {
            if session.isRunning {
                Button("Stop") { model.send(.stopTerminal(id: session.id)) }
            }
            Button("Restart") { model.send(.restartTerminal(id: session.id)) }
            Button("Ask in Chat") { model.askAbout(session) }
            Divider()
            Button("Remove") { model.send(.removeTerminal(id: session.id)) }
        }
        .help(session.summary())
    }

    private var subtitle: String {
        var parts = [session.state.label]
        if let url = session.urls.first { parts.append(url.replacingOccurrences(of: "http://", with: "")) }
        if session.errorCount > 0 { parts.append("\(session.errorCount) error\(session.errorCount == 1 ? "" : "s")") }
        if let by = session.requestedBy { parts.append("asked by \(by)") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Main area

struct TerminalView: View {
    @Environment(AppModel.self) private var model
    let sessionID: UUID?

    var body: some View {
        if let sessionID, let session = model.terminals.first(where: { $0.id == sessionID }) {
            TerminalSessionView(session: session)
        } else {
            NewCommandView()
        }
    }
}

/// "Run a command": a field, the repository's own commands, and what this runs with.
private struct NewCommandView: View {
    @Environment(AppModel.self) private var model
    @State private var command = ""
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Run a command").font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                    Text("Starts in \(model.status.repositoryPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "the repository") with your login shell and PATH, like typing it in Terminal. Dev servers keep running until you stop them or quit Platform.")
                        .font(.system(size: 12.5)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Text("$").font(.system(size: 13, design: .monospaced)).foregroundStyle(Palette.accent)
                    TextField("npm run dev", text: $command)
                        .textFieldStyle(.plain).font(.system(size: 13, design: .monospaced)).foregroundStyle(Palette.text)
                        .focused($focused)
                        .onSubmit(run)
                    Button("Run", action: run).buttonStyle(.primary)
                        .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(focused ? Palette.accent.opacity(0.7) : Palette.hairline, lineWidth: 1))

                let suggestions = model.status.runSuggestions ?? []
                if !suggestions.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("From this repository").sectionLabel()
                        VStack(spacing: 1) {
                            ForEach(suggestions, id: \.self) { suggestion in
                                Button { model.runCommand(suggestion) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "play").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.accent)
                                            .frame(width: 14)
                                        Text(suggestion).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Palette.text)
                                            .lineLimit(1)
                                        Spacer()
                                        if model.terminals.contains(where: { $0.command == suggestion && $0.isRunning }) {
                                            Text("running").font(.system(size: 11)).foregroundStyle(Palette.textFaint)
                                        }
                                    }
                                    .padding(.horizontal, 10).frame(height: 30)
                                }
                                .buttonStyle(SideRowStyle(selected: false))
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("The AIs and the terminal").sectionLabel()
                    Text("In a chat, an AI can ask Platform to run a command (tests, a build, starting the app). It waits for your Run, unless it is one of the repository's own verification commands or one you chose to always allow. When it finishes, or a server prints its address and Platform checks it, the AI gets the result and carries on.")
                        .font(.system(size: 12)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .onAppear { focused = true }
    }

    private func run() {
        model.runCommand(command)
        command = ""
    }
}

private struct TerminalSessionView: View {
    @Environment(AppModel.self) private var model
    let session: TerminalSession
    @State private var previewURL: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            if let previewURL {
                WebPreview(url: previewURL)
                    .frame(maxWidth: .infinity, minHeight: 220, maxHeight: .infinity)
                    .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
            }
            TerminalOutputView(lines: model.terminalOutput[session.id] ?? [], running: session.isRunning)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: session.id) {
            if model.terminalOutput[session.id] == nil { model.send(.requestTerminalOutput(id: session.id)) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("$ " + session.command).font(.system(size: 14, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.text).lineLimit(2).textSelection(.enabled)
                Spacer()
                if session.isRunning {
                    Button("Stop") { model.send(.stopTerminal(id: session.id)) }.buttonStyle(.secondaryDestructive)
                }
                Button(session.isRunning ? "Restart" : "Run Again") { model.send(.restartTerminal(id: session.id)) }
                    .buttonStyle(.secondary)
                Button("Ask in Chat") { model.askAbout(session) }.buttonStyle(.secondary)
                Button {
                    model.send(.removeTerminal(id: session.id))
                    model.selection = .terminal(nil)
                } label: { Image(systemName: "trash") }
                .buttonStyle(.icon).help(session.isRunning ? "Stop and remove" : "Remove")
            }
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(session.state.color).frame(width: 7, height: 7)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(Self.stateLine(session, now: context.date)).foregroundStyle(Palette.textMuted)
                    }
                }
                Text("·").foregroundStyle(Palette.textFaint)
                Text((session.cwd as NSString).abbreviatingWithTildeInPath).foregroundStyle(Palette.textFaint).lineLimit(1)
                if let by = session.requestedBy {
                    Text("·").foregroundStyle(Palette.textFaint)
                    Text("asked by \(by)").foregroundStyle(Palette.textFaint)
                }
                if session.errorCount > 0 {
                    Text("·").foregroundStyle(Palette.textFaint)
                    Text("\(session.errorCount) error line\(session.errorCount == 1 ? "" : "s")").foregroundStyle(Palette.fail)
                }
            }
            .font(.system(size: 11.5))
            ForEach(session.urls.prefix(3), id: \.self) { url in urlRow(url) }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Palette.raised)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }

    /// "running 4m, http://localhost:5173/" without the command, which the header already shows.
    static func stateLine(_ session: TerminalSession, now: Date) -> String {
        var copy = session
        copy.urls = []
        copy.lastCheck = nil
        copy.errorCount = 0
        return copy.summary(now: now).components(separatedBy: " — ").dropFirst().joined(separator: " — ")
    }

    private func urlRow(_ url: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(Palette.accent)
            Text(url).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.text).textSelection(.enabled)
            if let check = session.lastCheck, check.url == url {
                Text(check.summary).font(.system(size: 11.5)).foregroundStyle(check.passed ? Palette.pass : Palette.fail).lineLimit(1)
            }
            Spacer()
            Button("Check") { model.send(.checkURL(url: url, terminalID: session.id)) }.buttonStyle(.secondary)
            Button(previewURL == url ? "Hide Preview" : "Preview") { previewURL = previewURL == url ? nil : url }
                .buttonStyle(.secondary)
            Button { if let link = URL(string: url) { NSWorkspace.shared.open(link) } } label: {
                Image(systemName: "arrow.up.right.square")
            }
            .buttonStyle(.icon).help("Open in your browser")
        }
    }
}

/// Monospaced output that follows the end while new lines arrive, unless you scrolled up.
private struct TerminalOutputView: View {
    let lines: [String]
    let running: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if lines.isEmpty {
                        Text(running ? "Waiting for output…" : "No output.")
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.textFaint)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line.isEmpty ? " " : line)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(TerminalText.isErrorLine(line) ? Palette.fail : Palette.textSoft)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .id(index)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
            .background(Palette.base)
            .onChange(of: lines.count) { proxy.scrollTo("end", anchor: .bottom) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }
}

/// A local page shown inside Platform. Links that leave localhost open in your browser instead.
struct WebPreview: NSViewRepresentable {
    let url: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        load(url, in: view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if view.url?.absoluteString != url, context.coordinator.loaded != url { load(url, in: view) }
        context.coordinator.loaded = url
    }

    private func load(_ string: String, in view: WKWebView) {
        guard TerminalText.isLocal(string), let link = URL(string: string) else { return }
        view.load(URLRequest(url: link))
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: String?

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard let link = action.request.url else { return decisionHandler(.cancel) }
            if TerminalText.isLocal(link.absoluteString) || link.scheme == "about" || link.scheme == "data" || link.scheme == "blob" {
                decisionHandler(.allow)
            } else {
                if action.navigationType == .linkActivated { NSWorkspace.shared.open(link) }
                decisionHandler(.cancel)
            }
        }
    }
}

// MARK: - An AI asks to run something

struct CommandRequestCard: View {
    @Environment(AppModel.self) private var model
    let request: CommandRequest
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").font(.system(size: 11)).foregroundStyle(Palette.accent)
                Text("\(request.requestedBy) wants to run").font(.system(size: compact ? 11.5 : 12.5, weight: .semibold))
                    .foregroundStyle(Palette.text)
            }
            Text(request.command).font(.system(size: compact ? 11.5 : 12.5, design: .monospaced)).foregroundStyle(Palette.text)
                .lineLimit(compact ? 3 : 8).textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.base, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            if !request.reason.isEmpty, !compact {
                Text(request.reason).font(.system(size: 12)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button("Run") { model.answer(request, approve: true) }.buttonStyle(.primary)
                Button(compact ? "Always" : "Always Allow") { model.answer(request, approve: true, always: true) }
                    .buttonStyle(.secondary)
                    .help("Run it, and let the AIs run exactly this command in this repository without asking from now on")
                Spacer(minLength: 0)
                Button("Dismiss") { model.answer(request, approve: false) }.buttonStyle(.ghost)
            }
            if !compact {
                Text("Runs in your login shell in the repository, outside the AI's sandbox.")
                    .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
            }
        }
        .card(padding: compact ? 10 : 14, tint: Palette.accent)
    }
}

// MARK: - In the chat

/// A ```platform-run block in a reply: the command the AI asked Platform to run.
struct CommandAskBlock: View {
    let command: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "terminal").font(.system(size: 11)).foregroundStyle(Palette.accent).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("Asked to run").font(.system(size: 11, weight: .semibold)).foregroundStyle(Palette.textFaint)
                Text(command).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Palette.text).textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
    }
}

/// What a command the AI asked for did: its state, what the address answered, the last lines.
struct CommandResultNote: View {
    static let marker = "**Ran** "
    @Environment(AppModel.self) private var model
    let text: String

    private struct Entry: Hashable {
        var command: String
        var summary: String
        var output: String
    }

    private var entries: [Entry] {
        text.components(separatedBy: "\n\n" + Self.marker).enumerated().map { index, chunk in
            var body = index == 0 ? String(chunk.dropFirst(Self.marker.count)) : chunk
            var output = ""
            if let fence = body.range(of: "\n```text\n") {
                output = String(body[fence.upperBound...])
                if output.hasSuffix("\n```") { output.removeLast(4) } else if output.hasSuffix("```") { output.removeLast(3) }
                body = String(body[..<fence.lowerBound])
            }
            var command = ""
            var summary = body
            if body.hasPrefix("`"), let close = body.dropFirst().firstIndex(of: "`") {
                command = String(body[body.index(after: body.startIndex)..<close])
                summary = String(body[body.index(after: close)...]).replacingOccurrences(of: " — ", with: "", options: .anchored)
            }
            return Entry(command: command, summary: summary, output: output)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(entries, id: \.self) { entry in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "terminal").font(.system(size: 11)).foregroundStyle(color(entry))
                        Text(entry.command).font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(Palette.text)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let session = model.terminals.last(where: { $0.command == entry.command }) {
                            Button("Open in Terminal") {
                                model.show(.terminal, toggle: false)
                                model.selection = .terminal(session.id)
                            }
                            .buttonStyle(.ghost)
                        }
                    }
                    Text(entry.summary).font(.system(size: 11.5)).foregroundStyle(Palette.textMuted).textSelection(.enabled)
                    if !entry.output.isEmpty {
                        Text(entry.output).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textSoft)
                            .lineSpacing(2).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Palette.chrome, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
    }

    private func color(_ entry: Entry) -> Color {
        if entry.summary.hasPrefix("failed") || entry.summary.hasPrefix("did not start") { return Palette.fail }
        if entry.summary.hasPrefix("finished") { return Palette.pass }
        return Palette.accent
    }
}

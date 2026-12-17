import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import PlatformKit

extension Artifact.Kind {
    var icon: String {
        switch self {
        case .page: "macwindow"
        case .svg: "photo"
        case .diagram: "point.3.connected.trianglepath.dotted"
        case .chart: "chart.bar"
        }
    }
}

// MARK: - Side bar

struct ArtifactsSidebar: View {
    @Environment(AppModel.self) private var model
    @State private var filter: Artifact.Kind?
    @State private var query = ""

    private var shown: [Artifact] {
        model.artifacts.filter { artifact in
            (filter == nil || artifact.kind == filter)
                && (query.isEmpty || artifact.title.localizedCaseInsensitiveContains(query)
                    || artifact.threadTitle.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SideBarHeader(title: "Artifacts") {
                Button { model.send(.requestArtifacts) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.icon).help("Refresh")
            }
            VStack(spacing: 8) {
                TextField("Search", text: $query).textFieldStyle(.plain).font(.system(size: 12.5)).inputField()
                HStack(spacing: 4) {
                    chip(nil, "All")
                    ForEach(Artifact.Kind.allCases, id: \.self) { kind in
                        if model.artifacts.contains(where: { $0.kind == kind }) { chip(kind, kind.label) }
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if shown.isEmpty {
                        Text(model.artifacts.isEmpty
                             ? "Pages, diagrams, charts and SVGs the AIs make in your chats collect here, so you can open them full-size and save them."
                             : "Nothing matches.")
                            .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                            .padding(.horizontal, 10).padding(.top, 6)
                    }
                    ForEach(shown) { ArtifactRow(artifact: $0) }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
    }

    private func chip(_ kind: Artifact.Kind?, _ title: String) -> some View {
        let on = filter == kind
        return Button { filter = kind } label: {
            Text(title).font(.system(size: 11, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Palette.text : Palette.textMuted)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(on ? Palette.accentWash : Color.clear, in: Capsule())
                .overlay(Capsule().strokeBorder(on ? Palette.accent.opacity(0.5) : Palette.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

private struct ArtifactRow: View {
    @Environment(AppModel.self) private var model
    let artifact: Artifact

    var body: some View {
        let selected = model.selection == .artifact(artifact.id)
            || (model.selection == .artifact(nil) && model.artifacts.first?.id == artifact.id)
        Button { model.selection = .artifact(artifact.id) } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: artifact.kind.icon).font(.system(size: 11.5)).foregroundStyle(Palette.accent)
                    .frame(width: 16).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(artifact.title).font(.system(size: 12.5)).foregroundStyle(selected ? Palette.text : Palette.textSoft)
                        .lineLimit(2)
                    Text("\(artifact.kind.label) · \(artifact.threadTitle) · \(Format.ago(artifact.createdAt))")
                        .font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .buttonStyle(SideRowStyle(selected: selected))
    }
}

// MARK: - Main area

struct ArtifactView: View {
    @Environment(AppModel.self) private var model
    let artifactID: String?
    @State private var showSource = false

    private var artifact: Artifact? {
        if let artifactID { return model.artifacts.first { $0.id == artifactID } }
        return model.artifacts.first
    }

    var body: some View {
        if let artifact {
            VStack(spacing: 0) {
                header(artifact)
                Group {
                    if showSource {
                        ScrollView([.vertical, .horizontal]) {
                            Text(artifact.source).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.textSoft)
                                .textSelection(.enabled).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        content(artifact).environment(\.inArtifactTab, true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.base)
            }
            .id(artifact.id)
            // A new version cross-fades in over the one before.
            .transition(.opacity.animation(.easeInOut(duration: 0.35)))
        } else {
            VStack(spacing: 10) {
                Image(systemName: "square.on.square").font(.system(size: 28, weight: .light)).foregroundStyle(Palette.textFaint)
                Text("No artifacts yet").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text)
                Text("Ask for a prototype, a diagram or a chart in a chat. What the AIs make shows up here.")
                    .font(.system(size: 12.5)).foregroundStyle(Palette.textMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task { if model.artifacts.isEmpty { model.send(.requestArtifacts) } }
        }
    }

    /// An editor-style bar: what it is and where it came from, then Change… and the small actions as icons, so it
    /// fits a tab beside the chat.
    private func header(_ artifact: Artifact) -> some View {
        HStack(spacing: 10) {
            Image(systemName: artifact.kind.icon).font(.system(size: 13)).foregroundStyle(Palette.accent)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 8) {
                    Text(artifact.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Palette.text)
                    versions(artifact)
                }
                HStack(spacing: 4) {
                    Text("\(artifact.kind.label) · \(artifact.provider?.displayName ?? "an AI") · \(Format.ago(artifact.createdAt)) ·")
                        .foregroundStyle(Palette.textFaint)
                    Button(artifact.threadTitle) { model.openChat(artifact.threadID); model.revealChat() }
                        .buttonStyle(.ghost)
                        .help("Open the chat it came from")
                }
                .font(.system(size: 11))
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                Button {
                    if model.workspace.activeThreadID != artifact.threadID { model.openChat(artifact.threadID) }
                    model.composerText = "Change “\(artifact.title)”: "
                    model.revealChat()
                } label: { Label("Change…", systemImage: "wand.and.rays").font(.system(size: 11.5, weight: .medium)) }
                    .buttonStyle(HeaderChipStyle(tint: Palette.accent))
                    .help("Say what to change in the chat it came from")
                    .padding(.trailing, 4)
                if artifact.kind == .page || artifact.kind == .svg {
                    DevicePicker(device: Binding(get: { model.device(for: artifact) }, set: { model.setDevice($0, for: artifact) }))
                }
                Button { showSource.toggle() } label: {
                    Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 11.5))
                        .foregroundStyle(showSource ? Palette.accentBright : Palette.sage)
                }
                .buttonStyle(IconButtonStyle(size: 26)).help(showSource ? "Show the preview" : "Show the source")
                Button { copy(artifact.source) } label: { Image(systemName: "doc.on.doc").font(.system(size: 11.5)) }
                    .buttonStyle(IconButtonStyle(size: 26)).help("Copy the source")
                if artifact.kind == .page || artifact.kind == .svg {
                    Button { openInBrowser(artifact) } label: { Image(systemName: "safari").font(.system(size: 12)) }
                        .buttonStyle(IconButtonStyle(size: 26)).help("Open in your browser")
                }
                Button { save(artifact) } label: { Image(systemName: "square.and.arrow.down").font(.system(size: 12)) }
                    .buttonStyle(IconButtonStyle(size: 26)).help("Save…")
            }
            .fixedSize()
        }
        .padding(.leading, 16).padding(.trailing, 10)
        .frame(height: 46)
        .background(Palette.base)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }

    /// "‹ 2 of 3 ›" when the AI has revised it: each version it sent with the same title, oldest first.
    @ViewBuilder private func versions(_ artifact: Artifact) -> some View {
        let all = model.versions(of: artifact)
        if all.count > 1, let index = all.firstIndex(where: { $0.id == artifact.id }) {
            HStack(spacing: 2) {
                Button { model.showVersion(all[index - 1].id, replacing: artifact.id) } label: { Image(systemName: "chevron.left") }
                    .disabled(index == 0).help("The version before")
                Text("\(index + 1) of \(all.count)").monospacedDigit()
                Button { model.showVersion(all[index + 1].id, replacing: artifact.id) } label: { Image(systemName: "chevron.right") }
                    .disabled(index == all.count - 1).help("The version after")
            }
            .buttonStyle(.plain)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Palette.sage)
            .padding(.horizontal, 6).frame(height: 18)
            .background(Palette.card, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
            .fixedSize()
        }
    }

    @ViewBuilder private func content(_ artifact: Artifact) -> some View {
        let device = model.device(for: artifact)
        switch artifact.kind {
        case .page where device != .fill:
            DevicePreview(device: device, html: artifact.source, title: artifact.title).id(device)
        case .svg where device != .fill:
            DevicePreview(device: device, html: SandboxedPage.wrapSVG(artifact.source), title: artifact.title).id(device)
        case .page:
            SandboxedPage(html: artifact.source)
        case .svg:
            SandboxedPage(html: SandboxedPage.wrapSVG(artifact.source))
        case .diagram:
            ScrollView { DiagramBlock(source: artifact.source).padding(24).frame(maxWidth: 1100).frame(maxWidth: .infinity) }
        case .chart:
            ScrollView { ChartBlock(source: artifact.source).padding(24).frame(maxWidth: 1000).frame(maxWidth: .infinity) }
        }
    }

    private func save(_ artifact: Artifact) {
        let panel = NSSavePanel()
        let base = artifact.title.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
        panel.nameFieldStringValue = String(base.prefix(80)) + "." + artifact.kind.fileExtension
        if let type = UTType(filenameExtension: artifact.kind.fileExtension) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do { try Data(artifact.source.utf8).write(to: url, options: .atomic) }
            catch { model.toast("Couldn't save: \(error.localizedDescription)") }
        }
    }

    private func openInBrowser(_ artifact: Artifact) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Platform Artifacts", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(artifact.id).\(artifact.kind.fileExtension)")
        do {
            try Data(artifact.source.utf8).write(to: file, options: .atomic)
            NSWorkspace.shared.open(file)
        } catch {
            model.toast("Couldn't open it: \(error.localizedDescription)")
        }
    }
}

// MARK: - In a reply

/// A page made by an AI, shown with its scripts but cut off from the network and from your files: a
/// Content-Security-Policy allows only what is inline, and navigation away is refused (links open in your browser).
struct SandboxedPage: NSViewRepresentable {
    let html: String
    /// Below 1 the page is drawn smaller but lays out at its full size, as in a device frame.
    var zoom: CGFloat = 1
    /// Told the colour at the top of the page once it has loaded, for a device's status bar.
    var onTopColor: (@MainActor (NSColor) -> Void)? = nil

    static let policy = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; media-src data: blob:; form-action 'none'; base-uri 'none'">"#

    static func wrapSVG(_ svg: String) -> String {
        """
        <!doctype html><html><head><style>html,body{margin:0;height:100%;background:#0E0D12;display:flex;align-items:center;justify-content:center}
        svg{max-width:92vw;max-height:92vh;height:auto}</style></head><body>\(svg)</body></html>
        """
    }

    /// The page with the policy placed first in <head>, so nothing in it loads before the policy applies.
    static func locked(_ html: String) -> String {
        if let head = html.range(of: "<head[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var out = html
            out.insert(contentsOf: policy, at: head.upperBound)
            return out
        }
        if let open = html.range(of: "<html[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            var out = html
            out.insert(contentsOf: "<head>\(policy)</head>", at: open.upperBound)
            return out
        }
        return "<!doctype html><html><head>\(policy)<style>body{background:#0E0D12;color:#E8E5F1;font-family:-apple-system}</style></head><body>\(html)</body></html>"
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        view.pageZoom = zoom
        context.coordinator.onTopColor = onTopColor
        context.coordinator.loaded = html
        view.loadHTMLString(Self.locked(html), baseURL: nil)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if view.pageZoom != zoom { view.pageZoom = zoom }
        context.coordinator.onTopColor = onTopColor
        guard context.coordinator.loaded != html else { return }
        context.coordinator.loaded = html
        view.loadHTMLString(Self.locked(html), baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: String?
        var onTopColor: (@MainActor (NSColor) -> Void)?

        /// The first background colour found at the top middle of the page, walking up from what's drawn there;
        /// white when the page sets none, as a browser shows it.
        static let topColorScript = """
        (function(){function bg(e){var c=getComputedStyle(e).backgroundColor;return c&&c!=='transparent'&&!/rgba\\(.*,\\s*0\\)$/.test(c)?c:null}
        var e=document.elementFromPoint(Math.max(1,innerWidth/2),2),c=null;while(e&&!c){c=bg(e);e=e.parentElement}
        return c||(document.body&&bg(document.body))||bg(document.documentElement)||'rgb(255, 255, 255)'})()
        """

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard onTopColor != nil else { return }
            webView.evaluateJavaScript(Self.topColorScript) { [weak self] value, _ in
                guard let text = value as? String, let color = Self.color(css: text) else { return }
                MainActor.assumeIsolated { self?.onTopColor?(color) }
            }
        }

        /// "rgb(12, 34, 56)" or "rgba(12, 34, 56, 0.5)".
        static func color(css: String) -> NSColor? {
            let numbers = css.split(whereSeparator: { !"0123456789.".contains($0) }).compactMap { Double($0) }
            guard numbers.count >= 3 else { return nil }
            return NSColor(srgbRed: numbers[0] / 255, green: numbers[1] / 255, blue: numbers[2] / 255, alpha: 1)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.cancel) }
            if url.scheme == "about" || (url.scheme == "data" && action.targetFrame?.isMainFrame == false) {
                return decisionHandler(.allow)
            }
            // In-page anchors stay; everything else leaves the sandbox, so it opens in the browser when clicked.
            if url.fragment != nil, url.scheme == "about" || url.absoluteString.hasPrefix("about:blank") {
                return decisionHandler(.allow)
            }
            if action.navigationType == .linkActivated, ["http", "https"].contains(url.scheme ?? "") {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }
}

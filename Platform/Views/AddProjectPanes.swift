import AppKit
import SwiftUI
import PlatformKit

/// Add a Project → Open a Repository: recent repositories and any git folder on this Mac.
struct OpenRepositoryPane: View {
    @Environment(AppModel.self) private var model
    /// Shows Claude Code & Codex with this folder picked, to bring its history in.
    let importHistory: (String) -> Void
    @State private var selectedPath: String?
    @State private var chosen: [String] = []
    @State private var query = ""

    private var paths: [String] {
        let all = chosen + model.status.recentRepositories.filter { !chosen.contains($0) }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { $0.lowercased().contains(q) }
    }

    private var selected: String? { paths.first { $0 == selectedPath } ?? (selectedPath == nil ? paths.first : nil) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ImportUI.filterField($query).padding(12)
                    if paths.isEmpty {
                        Text(query.isEmpty ? "No recent repositories yet. Choose a folder." : "No match.")
                            .font(.system(size: 12)).foregroundStyle(Palette.textFaint)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(paths, id: \.self) { path in
                                    Button { selectedPath = path } label: { row(path) }
                                        .buttonStyle(SideRowStyle(selected: path == selected))
                                }
                            }
                            .padding(.horizontal, 8)
                        }
                        .scrollIndicators(.never)
                    }
                    Rectangle().fill(Palette.hairline).frame(height: 1)
                    Button { choose() } label: { Label("Choose a Folder…", systemImage: "folder") }
                        .buttonStyle(.secondary).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 300)
                .background(Palette.raised.opacity(0.5))
                Rectangle().fill(Palette.hairline).frame(width: 1)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            footer
        }
    }

    private func row(_ path: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "folder").font(.system(size: 13)).foregroundStyle(Palette.lavenderGray).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text((path as NSString).lastPathComponent).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1)
                Text(((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if path == model.status.repositoryPath {
                Text("Open").font(.system(size: 10.5, weight: .medium)).foregroundStyle(Palette.accent)
            }
        }
        .padding(.horizontal, 8).frame(height: 44)
    }

    @ViewBuilder private var detail: some View {
        if let path = selected {
            let isGit = Self.isGitRepository(path)
            let history = model.importables.first { $0.path == path }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text((path as NSString).lastPathComponent).font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                        Text((path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Palette.textFaint).textSelection(.enabled)
                        HStack(spacing: 6) {
                            ImportUI.tag(isGit ? "Git repository" : "No git here", symbol: isGit ? "arrow.triangle.branch" : "exclamationmark.triangle")
                            if path == model.status.repositoryPath { ImportUI.tag("Open now", symbol: "checkmark") }
                            ForEach(history?.sources ?? [], id: \.self) { ImportUI.tag($0.displayName, symbol: nil) }
                        }
                    }
                    ImportUI.section("What happens") {
                        ImportUI.hint(isGit
                            ? "Platform opens it as its repository: you plan with the AIs, each task runs in its own worktree, passes verification and review, and merges locally (fast-forward). Nothing is pushed unless you push."
                            : "Platform needs a git repository to plan and run work. Run `git init` in this folder first, or import it from Claude Code & Codex to use it for chats only.")
                    }
                    if let history, !history.sessions.isEmpty || !history.memoryFiles.isEmpty {
                        ImportUI.section("Claude Code & Codex history") {
                            VStack(alignment: .leading, spacing: 8) {
                                ImportUI.hint("\(history.sessions.count) session\(history.sessions.count == 1 ? "" : "s") from \(history.sources.map(\.displayName).joined(separator: " and ")) here. Import it instead to bring that history and memory in as the project's context.")
                                Button { importHistory(path) } label: { Label("Import With History", systemImage: "clock.arrow.circlepath") }
                                    .buttonStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
        } else {
            ZStack {
                ChevronWatermark(width: 420)
                Text("Pick a repository, or choose a folder.").font(.system(size: 13)).foregroundStyle(Palette.textMuted)
            }
        }
    }

    private var footer: some View {
        HStack {
            if let path = selected {
                Text(path == model.status.repositoryPath ? "This repository is open now." : "Opens \((path as NSString).lastPathComponent) as Platform's repository.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).lineLimit(2)
            }
            Spacer()
            Button("Cancel") { model.showImport = false }.buttonStyle(.secondary)
            Button("Open") {
                guard let path = selected else { return }
                model.send(.openRepository(path: path))
                model.showImport = false
            }
            .buttonStyle(.primary)
            .keyboardShortcut(.defaultAction)
            .disabled(selected.map { !Self.isGitRepository($0) || $0 == model.status.repositoryPath } ?? true)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Palette.raised)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        panel.message = "Choose a git repository"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosen.removeAll { $0 == url.path }
        chosen.insert(url.path, at: 0)
        query = ""
        selectedPath = url.path
    }

    /// The folder or one above it has a .git.
    static func isGitRepository(_ path: String) -> Bool {
        var root = path
        while !root.isEmpty, root != "/" {
            if FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(".git")) { return true }
            root = (root as NSString).deletingLastPathComponent
        }
        return false
    }
}

/// Add a Project → GitHub: the account the GitHub CLI is signed in to, its repositories, and cloning one.
struct GitHubPane: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var selectedName: String?
    @State private var parentFolder = GitHubPane.defaultParentFolder
    @State private var folderName = ""

    private static let parentKey = "gitHubCloneFolder"

    /// Where clones went last time, else the usual code folder in your home, else home.
    static var defaultParentFolder: String {
        var isDirectory: ObjCBool = false
        if let saved = UserDefaults.standard.string(forKey: parentKey),
           FileManager.default.fileExists(atPath: saved, isDirectory: &isDirectory), isDirectory.boolValue { return saved }
        for name in ["Developer", "Projects", "Code", "code", "src", "GitHub"] {
            let path = (NSHomeDirectory() as NSString).appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue { return path }
        }
        return NSHomeDirectory()
    }

    private var account: GitHubAccount { model.gitHub }

    private var repositories: [GitHubRepository] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty, typed == nil else { return account.repositories }
        return account.repositories.filter { $0.fullName.lowercased().contains(q) || ($0.summary ?? "").lowercased().contains(q) }
    }

    /// A repository typed or pasted that isn't in the list (someone else's, or a public one).
    private var typed: GitHubRepository? {
        guard let name = GitHubRepository.fullName(from: query) else { return nil }
        return account.repositories.first { $0.fullName.lowercased() == name.lowercased() } ?? GitHubRepository(fullName: name)
    }

    private var candidates: [GitHubRepository] {
        guard let typed else { return repositories }
        return [typed] + repositories.filter { $0.fullName != typed.fullName }
    }

    private var selected: GitHubRepository? {
        candidates.first { $0.fullName == selectedName } ?? (selectedName == nil ? candidates.first : nil)
    }

    private var destination: String? {
        selected.map { GitHubCloneRequest(fullName: $0.fullName, parentFolder: parentFolder, folderName: folderName).destination }
    }

    var body: some View {
        VStack(spacing: 0) {
            accountBar
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack(spacing: 0) {
                list.frame(width: 300)
                Rectangle().fill(Palette.hairline).frame(width: 1)
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            footer
        }
        .onChange(of: query) { _, _ in selectedName = nil }
        .onChange(of: selected?.fullName) { _, _ in folderName = "" }
    }

    // MARK: Account

    private var accountBar: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Palette.accentWash)
                if account.state == .signedIn, let login = account.login {
                    Text(String(login.prefix(1)).uppercased()).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.accentBright)
                } else {
                    Image(systemName: "person").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.lavenderGray)
                }
            }
            .frame(width: 30, height: 30)
            if account.signingIn {
                signInPrompt
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(accountTitle).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
                    Text(accountDetail).font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(2)
                }
                Spacer()
                if account.loading { Spinner(size: 12) }
                switch account.state {
                case .signedOut:
                    Button("Connect GitHub") { model.send(.connectGitHub) }.buttonStyle(.primary).disabled(account.loading)
                case .noCLI:
                    Button("Check Again") { model.loadGitHub() }.buttonStyle(.secondary).disabled(account.loading)
                case .signedIn:
                    Button { model.loadGitHub() } label: { Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .semibold)) }
                        .buttonStyle(.icon).disabled(account.loading || account.cloning != nil).help("Look again")
                case .unknown:
                    EmptyView()
                }
            }
        }
        .padding(.horizontal, 20).frame(height: 60)
        .background(Palette.raised.opacity(0.5))
    }

    @ViewBuilder private var signInPrompt: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(account.signInCode == nil ? "Starting the GitHub CLI…" : "Enter this code on GitHub")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
            Text(account.signInCode == nil ? "It gives a one-time code to approve Platform in your browser."
                 : "It's on your clipboard. Paste it on the page that opened, approve, then come back here.")
                .font(.system(size: 11)).foregroundStyle(Palette.textFaint).lineLimit(2)
        }
        Spacer()
        if let code = account.signInCode {
            Text(code).font(.system(size: 18, weight: .semibold, design: .monospaced)).foregroundStyle(Palette.accentBright)
                .textSelection(.enabled)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            } label: { Image(systemName: "doc.on.doc").font(.system(size: 11)) }
                .buttonStyle(.icon).help("Copy the code")
        } else {
            Spinner(size: 12)
        }
        Button("Open GitHub") {
            if let page = account.verificationURL.flatMap(URL.init(string:)), page.host == "github.com" { NSWorkspace.shared.open(page) }
        }
        .buttonStyle(.secondary).disabled(account.verificationURL == nil)
        Button("Cancel") { model.send(.cancelGitHubSignIn) }.buttonStyle(.secondary)
    }

    private var accountTitle: String {
        switch account.state {
        case .unknown: "Asking the GitHub CLI…"
        case .noCLI: "The GitHub CLI isn't installed"
        case .signedOut: "Not connected"
        case .signedIn: account.login ?? "Connected"
        }
    }

    private var accountDetail: String {
        switch account.state {
        case .unknown: "Platform uses its sign-in; it never sees your token."
        case .noCLI: "Install it with Homebrew (brew install gh), then check again. Public repositories still clone by their address."
        case .signedOut: "Sign in with the GitHub CLI in your browser to list your repositories. Public ones still clone by their address."
        case .signedIn: "Connected through the GitHub CLI · \(account.repositories.count) repositor\(account.repositories.count == 1 ? "y" : "ies")"
        }
    }

    // MARK: List

    private var list: some View {
        VStack(spacing: 0) {
            ImportUI.filterField($query, prompt: "Filter, or paste owner/name").padding(12)
            if account.state == .signedIn, account.loading, account.repositories.isEmpty {
                VStack(spacing: 10) {
                    Spinner(size: 14)
                    Text("Listing your repositories…").font(.system(size: 12)).foregroundStyle(Palette.textMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if candidates.isEmpty {
                Text(emptyListText).font(.system(size: 12)).foregroundStyle(Palette.textFaint).multilineTextAlignment(.center)
                    .padding(.horizontal, 24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(candidates) { repo in
                            Button { selectedName = repo.fullName } label: { row(repo) }
                                .buttonStyle(SideRowStyle(selected: repo.fullName == selected?.fullName))
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 8)
                }
                .scrollIndicators(.never)
            }
        }
        .background(Palette.raised.opacity(0.5))
    }

    private var emptyListText: String {
        if !query.isEmpty { return "No match. Paste owner/name or a github.com link to clone any repository you can reach." }
        return account.state == .signedIn ? "No repositories on this account yet."
            : "Paste a repository's address (owner/name or a github.com link) to clone it."
    }

    private func row(_ repo: GitHubRepository) -> some View {
        let listed = account.repositories.contains { $0.fullName == repo.fullName }
        return HStack(spacing: 10) {
            Image(systemName: !listed ? "link" : repo.isPrivate ? "lock" : "book.closed")
                .font(.system(size: 12.5)).foregroundStyle(Palette.lavenderGray).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(repo.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text).lineLimit(1)
                Text(listed ? repo.owner + (repo.summary.map { " · \($0)" } ?? "") : "\(repo.owner) · clone by address")
                    .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(repo.pushedAt.map { Format.ago($0) } ?? "")
                .font(.system(size: 10.5)).foregroundStyle(Palette.textFaint).frame(width: 30, alignment: .trailing)
        }
        .padding(.horizontal, 8).frame(height: 44)
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if let repo = selected, let destination {
            let listed = account.repositories.contains { $0.fullName == repo.fullName }
            let exists = FileManager.default.fileExists(atPath: destination)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(repo.name).font(.system(size: 20, weight: .semibold)).foregroundStyle(Palette.text)
                        Text(repo.fullName).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Palette.textFaint).textSelection(.enabled)
                        if let summary = repo.summary {
                            Text(summary).font(.system(size: 12.5)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
                        }
                        if listed {
                            HStack(spacing: 6) {
                                ImportUI.tag(repo.isPrivate ? "Private" : "Public", symbol: repo.isPrivate ? "lock" : "globe")
                                if repo.isFork { ImportUI.tag("Fork", symbol: "tuningfork") }
                                if repo.isArchived { ImportUI.tag("Archived", symbol: "archivebox") }
                                if let language = repo.language { ImportUI.tag(language, symbol: nil) }
                                if let branch = repo.defaultBranch { ImportUI.tag(branch, symbol: "arrow.triangle.branch") }
                            }
                        } else {
                            ImportUI.hint("Not in your list: it clones if it's public or your GitHub account can reach it.")
                        }
                    }
                    ImportUI.section("Where it goes") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text(((parentFolder as NSString).abbreviatingWithTildeInPath as NSString).appendingPathComponent(""))
                                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.textMuted)
                                    .lineLimit(1).truncationMode(.middle)
                                TextField(repo.name, text: $folderName).textFieldStyle(.plain)
                                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.text)
                                    .padding(.horizontal, 8).frame(width: 190, height: 26)
                                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
                                Spacer(minLength: 8)
                                Button("Change…") { chooseParentFolder() }.buttonStyle(.secondary)
                            }
                            if exists {
                                HStack(spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(Palette.warn)
                                    Text("\((destination as NSString).abbreviatingWithTildeInPath) already exists.")
                                        .font(.system(size: 11.5)).foregroundStyle(Palette.textMuted)
                                    if OpenRepositoryPane.isGitRepository(destination) {
                                        Button("Open It") {
                                            model.send(.openRepository(path: destination))
                                            model.showImport = false
                                        }
                                        .buttonStyle(.ghost)
                                    }
                                }
                            } else {
                                ImportUI.hint("Cloned with the GitHub CLI and its sign-in, then opened as Platform's repository, like Open Repository. Nothing is pushed.")
                            }
                        }
                    }
                    ImportUI.section("Afterwards") {
                        ImportUI.hint("Plans run in worktrees off its default branch. If Claude Code or Codex worked on it in another folder, Claude Code & Codex can bring that history in.")
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
        } else {
            ZStack {
                ChevronWatermark(width: 420)
                Text(account.state == .signedIn ? "Pick a repository to clone." : "Connect GitHub, or paste a repository's address.")
                    .font(.system(size: 13)).foregroundStyle(Palette.textMuted)
            }
        }
    }

    private var footer: some View {
        let cloningThis = account.cloning != nil && account.cloning == selected?.fullName
        let exists = destination.map { FileManager.default.fileExists(atPath: $0) } ?? false
        return HStack {
            if let problem = account.problem {
                Label(problem, systemImage: "exclamationmark.circle").font(.system(size: 11.5)).foregroundStyle(Palette.fail).lineLimit(2)
            } else if let repo = selected, let destination {
                Text(cloningThis ? "Cloning \(repo.fullName)… large repositories take a while."
                     : "Clones \(repo.fullName) into \((destination as NSString).abbreviatingWithTildeInPath) and opens it.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).lineLimit(2)
            }
            Spacer()
            Button("Cancel") { model.showImport = false }.buttonStyle(.secondary)
            Button {
                guard let repo = selected else { return }
                UserDefaults.standard.set(parentFolder, forKey: Self.parentKey)
                let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
                model.send(.cloneGitHubRepository(GitHubCloneRequest(fullName: repo.fullName, parentFolder: parentFolder,
                                                                     folderName: name.isEmpty ? nil : name)))
            } label: {
                HStack(spacing: 6) {
                    if account.cloning != nil { Spinner(size: 10) }
                    Text(account.cloning != nil ? "Cloning…" : "Clone and Open")
                }
            }
            .buttonStyle(.primary)
            .keyboardShortcut(.defaultAction)
            .disabled(selected == nil || account.cloning != nil || account.signingIn || exists)
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(Palette.raised)
    }

    private func chooseParentFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: parentFolder)
        panel.prompt = "Choose"
        panel.message = "Choose the folder to clone into"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        parentFolder = url.path
    }
}

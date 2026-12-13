import AppKit
import SwiftUI
import PlatformKit

// MARK: - Agents

/// Every agent on this Mac, each one editable (its name and where its program is), a form to add another, and, with
/// a repository open, its default AI and worker models. Agent changes save at once and apply to every repository.
struct AgentsSettings: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: ProjectConfig?
    @State private var editing: String?

    var body: some View {
        SettingsPage {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Agents").sectionLabel()
                    Spacer()
                    Button { model.send(.resolveExecutables) } label: { Label("Look again", systemImage: "arrow.clockwise") }
                        .buttonStyle(.secondary)
                        .help("Find every agent through your shell again and check each one runs")
                }
                Text("Found on this Mac, for every repository. Every agent here can chat, plan, run tasks and review; route each kind of work to the one you want, or let Platform route it. Claude Code and Codex run in their own sandboxes. Kimi Code and agents you add always run in a macOS sandbox that lets them change only a task's own worktree (nothing when they plan or review) and never read your keys or logins.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(model.status.agents) { agent in
                    AgentRow(agent: agent, editing: Binding(get: { editing == agent.id }, set: { editing = $0 ? agent.id : nil }))
                    if agent.id != model.status.agents.last?.id { Rectangle().fill(Palette.hairline).frame(height: 1) }
                }
                if model.status.agents.isEmpty {
                    HStack(spacing: 8) { Spinner(size: 11); Text("Looking for agents…") }
                        .font(.system(size: 12)).foregroundStyle(Palette.lavenderGray).padding(14)
                }
            }
            .card(padding: 0)

            CapabilitiesCard()

            AddAgentCard()

            if let draft, !draft.customAgents.isEmpty {
                RepositoryAgentsNote(draft: $draft)
            }

            if draft != nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Default AI").sectionLabel()
                    Text("New chats in this repository start with this AI, and it writes plans unless a chat picks another.")
                        .font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray.opacity(0.8))
                }
                HStack(spacing: 8) {
                    let providers = model.workAgents.map(\.provider)
                    MenuPicker(selection: Binding(get: { draft?.orchestrator.provider ?? .claude },
                                                  set: { draft?.orchestrator = ModelSelection(provider: $0) }),
                               options: providers.isEmpty ? [draft?.orchestrator.provider ?? .claude] : providers,
                               title: { model.agent($0)?.displayName ?? $0.displayName })
                        .frame(width: 180)
                    ModelField(provider: draft?.orchestrator.provider ?? .claude,
                               value: Binding(get: { draft?.orchestrator.model }, set: { draft?.orchestrator.model = $0 }))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Worker model per agent").sectionLabel()
                    Text("The model each agent uses when it runs a task.").font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray.opacity(0.8))
                }
                VStack(spacing: 8) {
                    ForEach(model.taskAgents) { agent in
                        HStack(spacing: 8) {
                            Text(agent.displayName).foregroundStyle(Palette.text).frame(width: 180, alignment: .leading)
                            ModelField(provider: agent.provider, value: Binding(
                                get: { draft?.workerModels[agent.id] },
                                set: { draft?.workerModels[agent.id] = $0 }))
                        }
                    }
                }
            }
        }
    }
}

/// What an agent can do, in a word or two.
private enum AgentState {
    case ready, chatsOnly, notFound, noAdapter, attention

    init(_ agent: AgentHealth) {
        if agent.available { self = agent.hasAdapter || agent.canWrite ? .ready : .chatsOnly }
        else if agent.executablePath == nil { self = .notFound }
        else if !agent.canChat { self = .noAdapter }
        else { self = .attention }
    }

    var label: String {
        switch self {
        case .ready: "Ready"
        case .chatsOnly: "Ready for chats"
        case .notFound: "Not found"
        case .noAdapter: "Found · no adapter yet"
        case .attention: "Needs attention"
        }
    }

    var tint: Color {
        switch self {
        case .ready, .chatsOnly: Palette.pass
        case .notFound, .noAdapter: Palette.textFaint
        case .attention: Palette.warn
        }
    }
}

/// One agent: status, what it can do, where its program is, and an inline editor.
private struct AgentRow: View {
    @Environment(AppModel.self) private var model
    let agent: AgentHealth
    @Binding var editing: Bool
    @State private var name = ""
    @State private var command = ""
    @State private var profile = AgentProfile(arguments: ["-p"])
    /// Whether this editor sent the last save, so another form's refusal isn't shown here.
    @State private var submitted = false

    var body: some View {
        let state = AgentState(agent)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                ProviderAvatar(provider: agent.provider, size: 26)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(agent.displayName).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                        Badge(text: state.label, tint: state.tint)
                        if !agent.isBuiltIn { Badge(text: "Added", tint: Palette.accent) }
                    }
                    Text(roles).font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray)
                    Text(agent.executablePath ?? agent.command ?? "not found")
                        .font(Palette.monoSmall).foregroundStyle(Palette.textFaint)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .help(agent.executablePath ?? "")
                    if let problem = agent.problem, state != .ready, state != .chatsOnly {
                        Text(problem).font(.system(size: 11.5)).foregroundStyle(state == .attention ? Palette.warn : Palette.lavenderGray)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 6) {
                    Text(agent.version ?? "—").font(Palette.monoSmall).foregroundStyle(Palette.textMuted).lineLimit(1)
                    if !editing {
                        Button("Edit") { start() }.buttonStyle(.secondary)
                    }
                }
            }
            .padding(14)
            if editing { editor.transition(.opacity) }
        }
        .background(editing ? Palette.accent.opacity(0.04) : .clear)
        .animation(.easeOut(duration: 0.14), value: editing)
    }

    private var roles: String {
        if agent.hasAdapter { return "Chats, plans, tasks and reviews" }
        if model.agentSettings.entry(agent.id)?.profile != nil {
            return "Chats, plans, tasks and reviews · sandboxed, writes only a task's worktree: \(agent.command ?? agent.id) \(model.agentSettings.entry(agent.id)?.profile?.summary ?? "")"
        }
        if agent.canWrite && agent.leads { return "Chats, plans, tasks and reviews · sandboxed: edits only a task's worktree, runs no commands" }
        if agent.canWrite { return "Chats and tasks · sandboxed: edits only the task's worktree, runs no commands" }
        if agent.canChat { return "Chats only · reads and searches, never writes or runs commands" }
        return "Listed and checked; edit it to tell Platform how to talk to it"
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack(alignment: .bottom, spacing: 10) {
                LabeledField(label: "Name") {
                    TextField(agent.displayName, text: $name).inputField().frame(width: 170)
                }
                LabeledField(label: "Command or program path") {
                    HStack(spacing: 6) {
                        TextField(agent.isBuiltIn ? agent.id : "command", text: $command).inputField().font(Palette.mono)
                        Button("Choose…") { if let path = AgentProgramPicker.choose(startingAt: agent.executablePath) { command = path } }
                            .buttonStyle(.secondary)
                    }
                }
            }
            Text(agent.isBuiltIn
                 ? "A command name is looked up in your shell's PATH; a full path is used as it is. Leave it empty for the default (\(agent.id))."
                 : "A command name is looked up in your shell's PATH; a full path is used as it is.")
                .font(.system(size: 11)).foregroundStyle(Palette.textFaint)
            if !agent.isBuiltIn {
                ProfileFields(profile: $profile, command: command)
            }
            if submitted, let error = model.agentSettingsError {
                Callout(text: error, tint: Palette.fail)
            }
            HStack(spacing: 8) {
                if agent.isBuiltIn {
                    Button("Use Default") { var s = model.agentSettings; s.remove(agent.id); save(s) }
                        .buttonStyle(.secondary)
                        .disabled(model.agentSettings.entry(agent.id) == nil)
                } else {
                    Button("Remove Agent") {
                        let id = agent.id
                        model.confirm = ConfirmRequest(title: "Remove “\(agent.displayName)”?",
                                                       message: "Platform stops listing it. The program itself isn't touched.",
                                                       actionTitle: "Remove") {
                            var s = model.agentSettings
                            s.remove(id)
                            save(s)
                        }
                    }
                    .buttonStyle(.secondaryDestructive)
                }
                Spacer()
                if model.savingAgents { Spinner(size: 11) }
                Button("Cancel") { editing = false; model.agentSettingsError = nil }.buttonStyle(.secondary).keyboardShortcut(.cancelAction)
                Button("Save") {
                    var s = model.agentSettings
                    s.set(ProjectConfig.CustomAgent(id: agent.id, displayName: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                                    command: command.trimmingCharacters(in: .whitespaces),
                                                    profile: agent.isBuiltIn ? nil : profile))
                    save(s)
                }
                .buttonStyle(.primary)
                .disabled(model.savingAgents)
            }
        }
        .padding(.horizontal, 14).padding(.bottom, 14)
    }

    private func start() {
        let entry = model.agentSettings.entry(agent.id)
        name = entry?.displayName.nilIfBlank ?? agent.displayName
        command = entry?.command.nilIfBlank ?? agent.command ?? ""
        profile = entry?.profile ?? AgentProfile.preset(forCommand: command)
        model.agentSettingsError = nil
        submitted = false
        editing = true
    }

    private func save(_ settings: AgentSettings) {
        submitted = true
        model.saveAgentSettings(settings)
        Task { @MainActor in
            // Close once the engine has taken it; stay open with the reason if it refused.
            for _ in 0..<100 where model.savingAgents { try? await Task.sleep(for: .milliseconds(100)) }
            if model.agentSettingsError == nil { editing = false }
        }
    }
}

/// "Add an agent": a name and where the program is. The ID comes from the name.
private struct AddAgentCard: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var command = ""
    @State private var added: String?
    @State private var profile: AgentProfile?
    @State private var customising = false
    /// Whether this form sent the last save, so an agent editor's refusal isn't shown here.
    @State private var submitted = false

    var body: some View {
        let id = AgentSettings.id(forName: name)
        let taken = id.map { id in model.status.agents.contains { $0.id == id } } ?? false
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        VStack(alignment: .leading, spacing: 4) {
            Text("Add an agent").sectionLabel()
            Text("Any coding-agent CLI on this Mac. Platform finds it, checks it runs, and lets it chat, plan, review and take tasks from inside a macOS sandbox that lets it change only a task's own worktree and never read your keys or logins.")
                .font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 10) {
            if let found = model.status.foundAgents, !found.isEmpty {
                HStack(spacing: 8) {
                    Text("Found on this Mac").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                    ForEach(found) { agent in
                        Button { save(id: agent.id, displayName: agent.displayName, command: agent.command, profile: nil) } label: {
                            Label(agent.displayName, systemImage: "plus")
                        }
                        .buttonStyle(.secondary)
                        .disabled(model.savingAgents)
                        .help("Add \(agent.displayName) (\(agent.command)), run in Platform's sandbox")
                    }
                }
                Rectangle().fill(Palette.hairline).frame(height: 1)
            }
            HStack(alignment: .bottom, spacing: 10) {
                LabeledField(label: "Name") {
                    TextField("e.g. Gemini CLI", text: $name).inputField().frame(width: 170)
                }
                LabeledField(label: "Command or program path") {
                    HStack(spacing: 6) {
                        TextField("e.g. gemini, or /usr/local/bin/gemini", text: $command).inputField().font(Palette.mono)
                        Button("Choose…") {
                            if let path = AgentProgramPicker.choose(startingAt: nil) {
                                command = path
                                if name.trimmingCharacters(in: .whitespaces).isEmpty { name = URL(fileURLWithPath: path).lastPathComponent }
                            }
                        }
                        .buttonStyle(.secondary)
                    }
                }
            }
            if !trimmed.isEmpty {
                let current = profile ?? AgentProfile.preset(forCommand: trimmed)
                if customising {
                    ProfileFields(profile: Binding(get: { profile ?? current }, set: { profile = $0 }), command: trimmed)
                } else {
                    HStack(spacing: 6) {
                        Text("Runs as").foregroundStyle(Palette.textFaint)
                        Text("\((trimmed as NSString).lastPathComponent) \(current.summary)").font(Palette.monoSmall).foregroundStyle(Palette.lavenderGray)
                        Text("in Platform's sandbox").foregroundStyle(Palette.textFaint)
                        Button("Change…") { profile = current; customising = true }.buttonStyle(.ghost)
                    }
                    .font(.system(size: 11.5))
                }
            }
            HStack(spacing: 8) {
                if let id {
                    Text(taken ? "“\(id)” is already listed" : "ID  \(id)")
                        .font(.system(size: 11, design: taken ? .default : .monospaced))
                        .foregroundStyle(taken ? Palette.warn : Palette.textFaint)
                } else if !name.isEmpty {
                    Text("Start the name with a letter").font(.system(size: 11)).foregroundStyle(Palette.warn)
                }
                if let added, model.agentSettingsError == nil, !model.savingAgents {
                    Label("Added \(added)", systemImage: "checkmark").font(.system(size: 11.5)).foregroundStyle(Palette.pass)
                }
                Spacer()
                if model.savingAgents { Spinner(size: 11) }
                Button { add(id: id) } label: { Label("Add Agent", systemImage: "plus") }
                    .buttonStyle(.primary)
                    .disabled(id == nil || taken || trimmed.isEmpty || model.savingAgents)
            }
            if submitted, added == nil, let error = model.agentSettingsError {
                Callout(text: error, tint: Palette.fail)
            }
        }
        .card(padding: 14)
    }

    private func add(id: String?) {
        guard let id else { return }
        save(id: id, displayName: name.trimmingCharacters(in: .whitespacesAndNewlines),
             command: command.trimmingCharacters(in: .whitespaces), profile: profile)
    }

    /// Adds the agent with its own profile, or the preset for its command.
    private func save(id: String, displayName: String, command trimmedCommand: String, profile chosen: AgentProfile?) {
        var settings = model.agentSettings
        settings.set(ProjectConfig.CustomAgent(id: id, displayName: displayName, command: trimmedCommand,
                                               profile: chosen ?? AgentProfile.preset(forCommand: trimmedCommand)))
        added = nil
        submitted = true
        model.saveAgentSettings(settings)
        Task { @MainActor in
            for _ in 0..<100 where model.savingAgents { try? await Task.sleep(for: .milliseconds(100)) }
            if model.agentSettingsError == nil {
                submitted = false
                added = displayName
                name = ""
                command = ""
                profile = nil
                customising = false
            }
        }
    }
}

/// What agents may do beyond reading and editing: run the checks, look at screenshots, search the web.
private struct CapabilitiesCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let capabilities = model.agentSettings.effectiveCapabilities
        VStack(alignment: .leading, spacing: 4) {
            Text("What agents can do").sectionLabel()
            Text("Beyond reading and editing in their own worktree. Every repository; the host still verifies, reviews and merges.")
                .font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray.opacity(0.8))
        }
        VStack(spacing: 0) {
            row("Run the checks while they work", icon: "checkmark.seal",
                detail: "Workers run this repository's checks themselves, exactly as verification will, and fix what fails before they hand in.",
                isOn: capabilities.runChecks) { $0.workersRunChecks = $1 }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            row("Run their own commands, in a sandbox", icon: "terminal",
                detail: "Claude Code workers run any command they need in their worktree: reproduce a bug, run one test, try a script, start a server and call it. The sandbox lets them write only the worktree, temporary folders and build caches, read no credentials and reach only this Mac. Codex does this in its own sandbox.",
                isOn: capabilities.runCommands) { $0.workersRunCommands = $1 }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            row("Use the app", icon: "cursorarrow.click.2",
                detail: "On a web project, Claude Code workers start the app and use it in a headless browser (open pages, click, type, read what it shows, take pictures) to reproduce bugs and prove their change works. Same sandbox: the app and the browser reach only this Mac.",
                isOn: capabilities.useTheApp) { $0.workersUseTheApp = $1 }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            row("Helpers", icon: "person.2",
                detail: "Claude Code planners and workers may hand side questions to helpers of their own (subagents with the same tools and limits) to search wide or check two ideas at once.",
                isOn: capabilities.useHelpers) { $0.helpers = $1 }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            row("Look at the interface", icon: "photo.on.rectangle",
                detail: "Platform takes screenshots of web apps by itself, and of any app with a screenshots script (Settings → Commands). Claude Code workers look at what they changed; reviewers of interface work see the pictures.",
                isOn: capabilities.takeScreenshots) { $0.screenshots = $1 }
            Rectangle().fill(Palette.hairline).frame(height: 1)
            row("Search the web in chats and planning", icon: "globe",
                detail: "Claude Code and Codex may search the web and read pages when they answer and plan. Workers and reviewers never do.",
                isOn: capabilities.searchWeb) { $0.webResearch = $1 }
        }
        .card(padding: 0)
    }

    private func row(_ title: String, icon: String, detail: String, isOn: Bool,
                     set: @escaping (inout AgentCapabilities, Bool) -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 13)).foregroundStyle(Palette.accent).frame(width: 22).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: Binding(get: { isOn }, set: { on in
                var settings = model.agentSettings
                var capabilities = settings.effectiveCapabilities
                set(&capabilities, on)
                settings.capabilities = capabilities
                model.saveAgentSettings(settings)
            }))
            .labelsHidden()
            .disabled(model.savingAgents)
        }
        .padding(14)
    }
}

/// How Platform talks to an agent it has no adapter for: its arguments, where the prompt goes, the model flag and
/// the folders it may write inside its sandbox.
private struct ProfileFields: View {
    @Binding var profile: AgentProfile
    let command: String
    @State private var arguments = ""
    @State private var modelArguments = ""
    @State private var folders = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 10) { argumentsField; promptField }
            HStack(alignment: .bottom, spacing: 10) { modelField; foldersField }
            Text(note).font(.system(size: 11)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear(perform: load)
        .onChange(of: arguments) { _, text in profile.arguments = Self.words(text) }
        .onChange(of: modelArguments) { _, text in profile.modelArguments = Self.words(text) }
        .onChange(of: folders) { _, text in profile.writableFolders = Self.list(text) }
    }

    private var argumentsField: some View {
        LabeledField(label: "Arguments before the prompt") {
            TextField("-p", text: $arguments).inputField().font(Palette.mono)
        }
    }

    private var promptField: some View {
        LabeledField(label: "Prompt goes") {
            MenuPicker(selection: $profile.promptInput, options: AgentProfile.PromptInput.allCases, title: { $0.title })
                .frame(width: 160)
        }
    }

    private var modelField: some View {
        LabeledField(label: "When a model is chosen") {
            TextField("--model {model}", text: $modelArguments).inputField().font(Palette.mono).frame(width: 190)
        }
    }

    private var foldersField: some View {
        LabeledField(label: "Folders it may write (its settings, sessions)") {
            TextField("~/.gemini", text: $folders).inputField().font(Palette.mono)
        }
    }

    private var note: String {
        let name = (command as NSString).lastPathComponent
        return "Runs as \(name) \(profile.summary) inside a macOS sandbox: it can read and reach the network, but it can't write anywhere except temporary folders and the folders above."
    }

    private func load() {
        arguments = profile.arguments.joined(separator: " ")
        modelArguments = profile.modelArguments.joined(separator: " ")
        folders = profile.writableFolders.joined(separator: ", ")
    }

    private static func words(_ text: String) -> [String] { text.split(separator: " ").map(String.init) }

    private static func list(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// Agents an older version saved inside this repository's settings. They still work; editing them is kept here.
private struct RepositoryAgentsNote: View {
    @Binding var draft: ProjectConfig?

    var body: some View {
        let agents = Binding(get: { draft?.customAgents ?? [] }, set: { draft?.customAgents = $0 })
        VStack(alignment: .leading, spacing: 4) {
            Text("This repository's own agents").sectionLabel()
            Text("Saved with this repository by an earlier version. New agents go in Add an agent, for every repository.")
                .font(.system(size: 11.5)).foregroundStyle(Palette.lavenderGray.opacity(0.8))
        }
        VStack(spacing: 8) {
            ForEach(agents.wrappedValue.indices, id: \.self) { i in
                let a = element(agents, i, fallback: .init(id: "", displayName: "", command: ""))
                HStack(spacing: 8) {
                    TextField("id", text: a.id).inputField().frame(width: 110)
                    TextField("Display name", text: a.displayName).inputField().frame(width: 160)
                    TextField("command or absolute path", text: a.command).inputField().font(Palette.mono)
                    Button { agents.wrappedValue.remove(at: i) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.ghost).frame(width: 18).help("Remove")
                }
            }
        }
    }
}

/// An Open panel for an agent's program, showing hidden folders (Kimi Code lives in ~/.kimi-code/bin).
@MainActor
enum AgentProgramPicker {
    static func choose(startingAt path: String?) -> String? {
        let panel = NSOpenPanel()
        panel.title = "Choose the agent's program"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        if let path { panel.directoryURL = URL(fileURLWithPath: path).deletingLastPathComponent() }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.path
    }
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

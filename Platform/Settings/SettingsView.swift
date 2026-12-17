import SwiftUI
import PlatformKit

enum SettingsTab: String, CaseIterable, Identifiable {
    case repository = "Repository", agents = "Agents", delegation = "Delegation", commands = "Commands", general = "General", appearance = "Appearance", diagnostics = "Diagnostics", remote = "Remote"
    var id: String { rawValue }
    /// Edits a draft that Save and Revert apply; the other tabs save as you go or have nothing to save.
    var editsDraft: Bool { [.repository, .agents, .commands, .general].contains(self) }
    var icon: String {
        switch self {
        case .repository: "folder"
        case .agents: "cpu"
        case .delegation: "arrow.triangle.branch"
        case .commands: "terminal"
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .diagnostics: "stethoscope"
        case .remote: "iphone"
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var draft: ProjectConfig?
    @State private var baseline: ProjectConfig?
    @State private var tab: SettingsTab = SettingsTab(rawValue: ProcessInfo.processInfo.environment["PLATFORM_SETTINGS_TAB"] ?? "") ?? .repository

    /// Delegation saves itself, so it never counts as an unsaved change here.
    private var dirty: Bool {
        guard var d = draft, let b = baseline else { return draft != baseline }
        d.routing = b.routing
        d.autopilot = b.autopilot
        return d != b
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Rectangle().fill(Palette.hairline).frame(height: 1)
            Group {
                switch tab {
                case .repository: RepositorySettings(draft: $draft)
                case .agents: AgentsSettings(draft: $draft)
                case .delegation: ScrollView { DelegationPanel().padding(24) }.scrollIndicators(.never)
                case .commands: CommandsSettings(draft: $draft)
                case .general: GeneralSettings(draft: $draft)
                case .appearance: AppearanceSettings()
                case .diagnostics: DiagnosticsSettings()
                case .remote: RemoteSettings()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Shown on the tabs that edit the draft, and anywhere while it has unsaved changes so they aren't forgotten.
            if tab.editsDraft || dirty { footer }
        }
        .frame(width: 720, height: 600)
        .background(Palette.base)
        .background(WindowChrome(hideTitle: true))
        .toggleStyle(.themed)
        .tint(Palette.accent)
        .onChange(of: model.requestedSettingsTab, initial: true) { _, requested in
            if let requested, let wanted = SettingsTab(rawValue: requested) { tab = wanted }
            // With no repository open there is nothing on the Repository tab: start with the agents.
            else if !model.hasRepository, tab == .repository, ProcessInfo.processInfo.environment["PLATFORM_SETTINGS_TAB"] == nil { tab = .agents }
            model.requestedSettingsTab = nil
        }
        .onChange(of: model.config, initial: true) { _, new in
            if draft == nil || draft == baseline { draft = new }
            baseline = new
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack {
                if dirty {
                    Circle().fill(Palette.accent).frame(width: 6, height: 6)
                    Text("Unsaved changes").font(.system(size: 12)).foregroundStyle(Palette.accent)
                }
                Spacer()
                Button("Revert") { draft = model.config; baseline = model.config }.buttonStyle(.secondary).disabled(!dirty)
                Button("Save") {
                    // Delegation saves as you change it; keep that over an older draft.
                    if var d = draft {
                        d.routing = model.config?.routing
                        d.autopilot = model.config?.autopilot
                        model.send(.saveConfig(d))
                    }
                }.buttonStyle(.primary).disabled(!dirty || draft == nil)
                    .keyboardShortcut("s")
            }
            .padding(14)
            .background(Palette.raised)
        }
    }
}

extension SettingsView {
    var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { t in
                Button { tab = t } label: {
                    VStack(spacing: 4) {
                        Image(systemName: t.icon).font(.system(size: 15))
                        Text(t.rawValue).font(.system(size: 11, weight: tab == t ? .semibold : .medium))
                    }
                    .foregroundStyle(tab == t ? Palette.accentBright : Palette.textMuted)
                    .frame(width: 80, height: 48)
                }
                .buttonStyle(RowButtonStyle(selected: tab == t))
            }
        }
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background(Palette.raised)
    }
}

// MARK: - Helpers

struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content }
                .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .background(Palette.base)
    }
}

struct NoRepositoryNote: View {
    var body: some View {
        Text("Open a repository to edit its settings.").foregroundStyle(Palette.textFaint).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.base)
    }
}

func element<T: Sendable>(_ array: Binding<[T]>, _ i: Int, fallback: T) -> Binding<T> {
    Binding(get: { array.wrappedValue.indices.contains(i) ? array.wrappedValue[i] : fallback },
            set: { if array.wrappedValue.indices.contains(i) { array.wrappedValue[i] = $0 } })
}

struct LabeledField<Field: View>: View {
    let label: String
    @ViewBuilder var field: Field
    var body: some View {
        VStack(alignment: .leading, spacing: 5) { Text(label).sectionLabel(); field }
    }
}

// MARK: - Repository

struct RepositorySettings: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: ProjectConfig?
    @State private var goals = ""
    @State private var constraints = ""

    private var savedGoals: String { (model.ledger?.goals ?? []).joined(separator: "\n") }
    private var savedConstraints: String { (model.ledger?.constraints ?? []).joined(separator: "\n") }

    var body: some View {
        if draft == nil { NoRepositoryNote() } else {
            SettingsPage {
                LabeledField(label: "Repository path") {
                    Text(draft?.repositoryPath ?? "").font(Palette.mono).foregroundStyle(Palette.text).textSelection(.enabled)
                }
                LabeledField(label: "Target branch") {
                    TextField("main", text: Binding(get: { draft?.targetBranch ?? "" }, set: { draft?.targetBranch = $0 }))
                        .inputField().font(Palette.mono)
                }
                LabeledField(label: "Goals (one per line)") { EditorBox(text: $goals) }
                LabeledField(label: "Constraints (one per line)") { EditorBox(text: $constraints) }
                Text("Goals and constraints go into every planner and worker prompt.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                HStack {
                    Spacer()
                    Button("Save goals & constraints") {
                        model.send(.setGoalsAndConstraints(goals: lines(goals), constraints: lines(constraints)))
                    }
                    .buttonStyle(.secondary)
                    .disabled(lines(goals) == (model.ledger?.goals ?? []) && lines(constraints) == (model.ledger?.constraints ?? []))
                }
            }
            .onChange(of: savedGoals, initial: true) { _, v in goals = v }
            .onChange(of: savedConstraints, initial: true) { _, v in constraints = v }
        }
    }

    private func lines(_ s: String) -> [String] {
        s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

/// A model choice: the agent's own list when Platform can read it, or a name typed in.
struct ModelField: View {
    @Environment(AppModel.self) private var model
    let provider: AgentProvider
    @Binding var value: String?
    @State private var custom = false
    @State private var text = ""

    var body: some View {
        let options = model.agent(provider)?.models ?? []
        let known = value.map { v in options.contains { $0.id == v } } ?? true
        if options.isEmpty || custom || !known {
            HStack(spacing: 6) {
                TextField(defaultTitle, text: Binding(get: { value ?? "" }, set: {
                    let t = $0.trimmingCharacters(in: .whitespaces)
                    value = t.isEmpty ? nil : t
                }))
                .inputField().font(Palette.mono)
                if !options.isEmpty {
                    Button("List") { custom = false; if !known { value = nil } }.buttonStyle(.ghost)
                        .help("Choose from the models this CLI offers")
                }
            }
        } else {
            HStack(spacing: 8) {
                MenuPicker(selection: Binding(get: { value ?? "" }, set: { value = $0.isEmpty ? nil : $0 }),
                           options: [""] + options.map(\.id),
                           title: { id in id.isEmpty ? defaultTitle : (options.first { $0.id == id }.map { o in o.detail.map { "\(o.name) — \($0)" } ?? o.name } ?? id) },
                           mono: true)
                Button("Custom…") { custom = true }.buttonStyle(.ghost).help("Type a model name")
            }
        }
    }

    private var defaultTitle: String {
        model.agent(provider)?.defaultModel.map { "CLI default (\($0))" } ?? "CLI default"
    }
}

// MARK: - Commands

struct CommandsSettings: View {
    @Environment(AppModel.self) private var model
    @Binding var draft: ProjectConfig?

    var body: some View {
        if draft == nil { NoRepositoryNote() } else {
            SettingsPage {
                HStack {
                    Text("Detected commands are saved by the engine. Revert to load them if you have unsaved edits.")
                        .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                    Spacer()
                    Button("Detect from repository") { model.send(.detectCommands) }.buttonStyle(.secondary)
                }
                Text("Commands run in a sandbox: they write only the task's worktree, temporary folders and build caches, and read no credentials. Setup reaches the internet; checks reach only this Mac unless you allow them more. Off runs a command as you (Xcode's macOS tests need it: their runner starts outside any sandbox).")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                CommandListEditor(title: "Setup commands", note: "Run in each new worktree before the agent starts, and again before verification.",
                                  specs: Binding(get: { draft?.setupCommands ?? [] }, set: { draft?.setupCommands = $0 }), setup: true)
                CommandListEditor(title: "Verification commands", note: "Every one must exit 0 before a task can be merged.",
                                  specs: Binding(get: { draft?.verificationCommands ?? [] }, set: { draft?.verificationCommands = $0 }))
                CommandListEditor(title: "Screenshot command",
                                  note: "Takes pictures of the app; {out} in its arguments becomes the folder to write PNG or JPEG files to. Platform sets one up for web apps, at the top of the repository or in a subfolder (it starts the dev server and uses a browser already on this Mac), and for repositories with scripts/screenshots.sh. Workers look at their change with it, and reviewers of interface work see the pictures.",
                                  specs: Binding(get: { draft?.screenshotCommand.map { [$0] } ?? [] },
                                                 set: { draft?.screenshotCommand = $0.first }),
                                  limit: 1)
                if draft?.screenshotCommand == nil { ScreenshotSetupNote() }
                VStack(alignment: .leading, spacing: 10) {
                    Text("Map'd").sectionLabel()
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Run the Map'd check after verification", isOn: Binding(get: { draft?.mapd.enabled ?? false }, set: { draft?.mapd.enabled = $0 }))
                        Text("One extra command gate. Exit 0 passes; anything else fails the task.")
                            .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                        if draft?.mapd.command != nil {
                            CommandHeader()
                            CommandRow(spec: Binding(get: { draft?.mapd.command ?? CommandSpec(id: "mapd", executable: "") },
                                                     set: { draft?.mapd.command = $0 }), onDelete: { draft?.mapd.command = nil })
                        } else {
                            Button { draft?.mapd.command = CommandSpec(id: "mapd", executable: "") } label: {
                                Label("Add command", systemImage: "plus")
                            }.buttonStyle(.ghost)
                        }
                    }
                    .card()
                }
            }
        }
    }
}

struct CommandHeader: View {
    var body: some View {
        HStack(spacing: 8) {
            Text("ID").frame(width: 100, alignment: .leading)
            Text("Executable").frame(width: 200, alignment: .leading)
            Text("Arguments").frame(maxWidth: .infinity, alignment: .leading)
            Text("Timeout (s)").frame(width: 72, alignment: .leading)
            Text("Sandbox").frame(width: 136, alignment: .leading)
            Color.clear.frame(width: 18, height: 1)
        }
        .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Palette.textFaint).padding(.horizontal, 2)
    }
}

/// No way to take screenshots: an agent can add one, through an ordinary plan you approve.
struct ScreenshotSetupNote: View {
    @Environment(AppModel.self) private var model
    @State private var asked = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(asked ? "Planning it in the chat. Approve the plan there; once it merges, Platform uses the script by itself."
                       : "Native and other apps need a small screenshot hook in the app. An agent can add one (scripts/screenshots.sh and a debug-only way for the app to draw its screens) through a plan you approve.")
                .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                model.send(.generatePlan(text: ScreenshotHook.planRequest))
                asked = true
            } label: { Label("Ask an Agent to Add One", systemImage: "camera.viewfinder") }
                .buttonStyle(.secondary)
                .disabled(asked || model.isBusy)
        }
    }
}

struct CommandListEditor: View {
    let title: String
    var note: String? = nil
    @Binding var specs: [CommandSpec]
    /// At most this many commands (the screenshot command is one).
    var limit: Int? = nil
    /// Setup commands: their sandbox reaches the internet by default.
    var setup = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).sectionLabel()
                if let note { Text(note).font(.system(size: 11.5)).foregroundStyle(Palette.textFaint) }
            }
            if specs.isEmpty {
                Text("None.").font(.system(size: 12)).foregroundStyle(Palette.textFaint)
            } else {
                CommandHeader()
            }
            ForEach(specs.indices, id: \.self) { i in
                CommandRow(spec: element($specs, i, fallback: CommandSpec(id: "", executable: "")), setup: setup, onDelete: {
                    if specs.indices.contains(i) { specs.remove(at: i) }
                })
            }
            if specs.count < (limit ?? .max) {
                Button { specs.append(CommandSpec(id: "", executable: "")) } label: { Label("Add command", systemImage: "plus") }
                    .buttonStyle(.ghost)
            }
        }
    }
}

struct CommandRow: View {
    @Binding var spec: CommandSpec
    var setup = false
    var onDelete: () -> Void
    @State private var argsText = ""

    var body: some View {
        HStack(spacing: 8) {
            TextField("id", text: $spec.id).inputField().font(Palette.mono).frame(width: 100)
            TextField("executable", text: $spec.executable).inputField().font(Palette.mono).frame(width: 200)
                .help(spec.executable)
            TextField("arguments", text: $argsText).inputField().font(Palette.mono)
                .help(argsText)
            TextField("180", value: $spec.timeoutSeconds, format: .number).inputField().font(Palette.mono).frame(width: 72)
            // Nil follows the default for the command (it can change with the command: Xcode's macOS tests run outside).
            MenuPicker(selection: $spec.sandbox, options: [nil] + CommandSandbox.allCases.map { Optional($0) },
                       title: { $0?.title ?? "\(spec.defaultSandbox(setup: setup).title) (default)" })
                .frame(width: 136)
                .help("Sandbox: This Mac and Internet write only the worktree, temporary folders and caches, and read no credentials. Off runs it as you.")
            Button(action: onDelete) { Image(systemName: "minus.circle") }.buttonStyle(.ghost).frame(width: 18).help("Remove")
        }
        .onAppear { argsText = spec.arguments.joined(separator: " ") }
        .onChange(of: argsText) { _, t in
            let parsed = t.split(whereSeparator: \.isWhitespace).map(String.init)
            if parsed != spec.arguments { spec.arguments = parsed }
        }
        .onChange(of: spec.arguments) { _, a in
            if argsText.split(whereSeparator: \.isWhitespace).map(String.init) != a { argsText = a.joined(separator: " ") }
        }
    }
}

// MARK: - General / Remote

struct GeneralSettings: View {
    @Binding var draft: ProjectConfig?
    var body: some View {
        if draft == nil { NoRepositoryNote() } else {
            SettingsPage {
                LabeledField(label: "Agent timeout (seconds)") {
                    TextField("1800", value: Binding(get: { draft?.agentTimeoutSeconds ?? 1800 }, set: { draft?.agentTimeoutSeconds = $0 }), format: .number)
                        .inputField().frame(width: 120)
                }
                LabeledField(label: "Planner timeout (seconds)") {
                    TextField("300", value: Binding(get: { draft?.plannerTimeoutSeconds ?? 300 }, set: { draft?.plannerTimeoutSeconds = $0 }), format: .number)
                        .inputField().frame(width: 120)
                }
                Toggle("Notify when a task needs attention", isOn: Binding(get: { draft?.notificationsEnabled ?? true }, set: { draft?.notificationsEnabled = $0 }))
                Toggle("Start the next task automatically after a merge", isOn: Binding(get: { draft?.autoStartNextTask ?? true }, set: { draft?.autoStartNextTask = $0 }))
            }
        }
    }
}


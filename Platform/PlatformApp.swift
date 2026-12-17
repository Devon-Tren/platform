import AppKit
import SwiftUI
import PlatformKit
import PlatformEngine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        DebugSnapshots.prepareQuietLaunch()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        ThemeStore.shared.paintIconAtLaunch()
    }
    /// The engine keeps running from the menu bar after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Set by AppModel: quitting stops running agents (their tasks resume at the next launch) and the dev servers
    /// and scripts the terminal started.
    static var engine: Engine?
    /// Set by AppModel: a clean quit clears this run's record, so the next launch doesn't report it as a crash.
    static var diagnostics: Diagnostics?

    func applicationWillTerminate(_ notification: Notification) {
        Self.diagnostics?.endSession()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine = Self.engine else { return .terminateNow }
        Task {
            await engine.prepareToQuit()
            await engine.stopAllTerminals()
            await ProcessLeases.shared.stopAll()   // a chat's or a review's agent still running
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct PlatformApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    /// ⌘W closes a tab only while the main window is in front and has one.
    private var closesTab: Bool {
        model.activeTab != nil && (NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") ?? true)
    }

    var body: some Scene {
        // One main window: `openWindow(id: "main")` brings it back instead of making a second one.
        Window("Platform", id: "main") {
            ContentView()
                .environment(model)
                .preferredColorScheme(.dark)
                .frame(minWidth: 980, minHeight: 640)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Chat") {
                    if !model.hasRepository { model.generalChat = true; model.selection = .chat }
                    model.newChat(in: model.activeThread?.folderID)
                }
                .keyboardShortcut("n")
                Button("New File…") { model.newFile() }
                    .keyboardShortcut("n", modifiers: [.command, .option])
                    .disabled(!model.hasRepository)
                Button("Open Repository…") { model.chooseRepository() }
                    .keyboardShortcut("o")
                Button("Import Project…") { model.openImport() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Clone from GitHub…") { model.openImport(.gitHub) }
            }
            // ⌘W closes the tab in front, as in VS Code; with no tab (or in another window) it closes the window.
            CommandGroup(replacing: .saveItem) {
                Button(closesTab ? "Close Tab" : "Close Window") {
                    if closesTab, let tab = model.activeTab { model.closeTab(tab) } else { NSApp.keyWindow?.performClose(nil) }
                }
                .keyboardShortcut("w")
                Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                    .keyboardShortcut("w", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .printItem) {}
            CommandGroup(replacing: .sidebar) {
                Button("Command Palette…") { model.quickOpen = QuickOpenRequest(text: ">") }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Divider()
                Button(model.sidebarVisible ? "Hide Side Bar" : "Show Side Bar") { model.sidebarVisible.toggle() }
                    .keyboardShortcut("b")
                Divider()
                Button(model.chatPanelVisible ? "Hide Chat Beside Tabs" : "Show Chat Beside Tabs") {
                    if model.chatPanelVisible { model.chatPanelVisible = false } else { model.revealChat() }
                }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(model.tabs.isEmpty)
                Button("Close All Tabs") { model.closeAllTabs() }
                    .disabled(model.tabs.isEmpty)
                Divider()
                Button("Explorer") { model.show(.explorer, toggle: false) }.keyboardShortcut("e", modifiers: [.command, .shift])
                Button("Search") { model.findInFiles() }.keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(!model.hasRepository)
                Button("Chats") { model.show(.chats, toggle: false) }.keyboardShortcut("1")
                Button("Tasks") { model.show(.tasks, toggle: false) }.keyboardShortcut("2")
                Button("Source Control") { model.show(.git, toggle: false) }.keyboardShortcut("3")
                Button("Terminal") { model.show(.terminal, toggle: false) }.keyboardShortcut("4")
                Button("Artifacts") { model.show(.artifacts, toggle: false) }.keyboardShortcut("5")
                Divider()
            }
            CommandMenu("Go") {
                Button("Go to File…") { model.quickOpen = QuickOpenRequest(text: "") }
                    .keyboardShortcut("p")
                Button("Go to Line…") { model.quickOpen = QuickOpenRequest(text: ":") }
                    .keyboardShortcut("g", modifiers: .control)
                    .disabled(!(model.activeTab?.isFile ?? false))
                Divider()
                Button("Next Tab") { model.cycleTab(by: 1) }
                    .keyboardShortcut(.tab, modifiers: .control)
                    .disabled(model.tabs.count < 2)
                Button("Previous Tab") { model.cycleTab(by: -1) }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift])
                    .disabled(model.tabs.count < 2)
                Button("Reopen Closed Tab") { model.reopenClosedTab() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
            }
            CommandGroup(after: .textEditing) {
                Divider()
                Button(model.dictation.isActive ? "Keep Dictation" : "Dictate Message") { model.toggleDictation() }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(!Dictation.isSupported)
            }
            CommandMenu("Tasks") {
                Button("Merge Selected Task") {
                    if let t = model.selectedTask, t.status == .readyToMerge, !model.status.merging {
                        model.send(.mergeTask(taskID: t.id))
                    }
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(model.selectedTask?.status != .readyToMerge || model.status.merging)
            }
        }

        Settings {
            SettingsView()
                .environment(model)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarContent().environment(model)
        } label: {
            MenuBarLabel().environment(model)
        }
    }
}

/// The app icon's < > mark: a slash while agents work, a count when something needs you.
/// It is always on screen, so it also makes sure the main window exists after launch: a launch that
/// overlaps the previous copy quitting can come up with no window at all.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: model.status.activity != nil ? "chevron.left.forwardslash.chevron.right" : "chevron.left.chevron.right")
            if model.attentionCount > 0 { Text("\(model.attentionCount)") }
        }
        .task {
            try? await Task.sleep(for: .seconds(1.5))
            let hasMain = NSApp.windows.contains { $0.identifier?.rawValue.hasPrefix("main") == true }
            if !hasMain { openWindow(id: "main") }
        }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let active = model.status.activity != nil
        Text("\(active ? "●" : "○")  \(model.status.activity ?? "Idle")")
        if model.attentionCount > 0 {
            Divider()
            Text("\(model.attentionCount) need attention")
            if model.proposedPlan != nil { Text("   Plan awaiting approval") }
            if model.readyToMergeCount > 0 { Text("   \(model.readyToMergeCount) ready to merge") }
            if model.failedCount > 0 { Text("   \(model.failedCount) failed") }
        }
        Divider()
        Button("Open Platform") { openMain() }
        Button("Quit") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func openMain() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.canBecomeMain && !($0 is NSPanel) }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
    }
}

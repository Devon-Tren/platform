import PlatformKit
import SwiftUI
import UIKit

@main
struct PlatformRemoteApp: App {
    @State private var model = RemoteModel(demo: Self.demo)
    @Environment(\.scenePhase) private var scenePhase

    /// Debug builds launched with `-demo` show sample data, for screenshots; they never use the network.
    private static var demo: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-demo")
        #else
        false
        #endif
    }

    init() {
        let bar = UITabBarAppearance()
        bar.configureWithOpaqueBackground()
        bar.backgroundColor = UIColor(Tone.base)
        bar.shadowColor = UIColor(Tone.hairline)
        UITabBar.appearance().standardAppearance = bar
        UITabBar.appearance().scrollEdgeAppearance = bar
        let navigation = UINavigationBarAppearance()
        navigation.configureWithOpaqueBackground()
        navigation.backgroundColor = UIColor(Tone.base)
        navigation.shadowColor = .clear
        navigation.titleTextAttributes = [.foregroundColor: UIColor(Tone.text)]
        navigation.largeTitleTextAttributes = [.foregroundColor: UIColor(Tone.text)]
        UINavigationBar.appearance().standardAppearance = navigation
        UINavigationBar.appearance().scrollEdgeAppearance = navigation
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .tint(Tone.accent)
                .preferredColorScheme(.dark)
                .onOpenURL { model.handle(url: $0) }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { model.connect() } else if phase == .background { model.disconnect() }
                }
        }
    }
}

struct RootView: View {
    @Environment(RemoteModel.self) private var model
    @State private var tab = Self.initialTab

    private static var initialTab: Int {
        #if DEBUG
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-tab"),
           index + 1 < ProcessInfo.processInfo.arguments.count {
            return Int(ProcessInfo.processInfo.arguments[index + 1]) ?? 0
        }
        #endif
        return 0
    }

    var body: some View {
        Group {
            if model.mac == nil {
                PairingView()
            } else {
                TabView(selection: $tab) {
                    BoardView().tabItem { Label("Board", systemImage: "square.grid.2x2") }.tag(0)
                    PhoneChatView().tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }.tag(1)
                    MacView().tabItem { Label("Mac", systemImage: "desktopcomputer") }.tag(2)
                }
            }
        }
        .background(Tone.base.ignoresSafeArea())
        .overlay(alignment: .top) { NoticeBanner() }
        #if DEBUG
        .task {
            // `-pair <link>` pairs as if the link had been scanned (the Simulator asks before opening links).
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "-pair"), index + 1 < arguments.count { model.handle(text: arguments[index + 1]) }
        }
        #endif
        .sheet(isPresented: Binding(get: { model.mac != nil && (model.pairing || model.pairingError != nil) },
                                    set: { if !$0 { model.pairingError = nil } })) {
            RepairSheet()
        }
    }
}

/// A short note at the top: a refused command, an error, or something on the Mac that needs the user.
private struct NoticeBanner: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        if let notice = model.notice {
            Button { model.dismissNotice() } label: {
                Text(notice).font(.system(size: 14)).foregroundStyle(Tone.text).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Tone.raised, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Tone.accent.opacity(0.6), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.top, 4)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// Pairing again (a new code opened while already paired): its progress or why it failed.
private struct RepairSheet: View {
    @Environment(RemoteModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.pairing {
                HStack(spacing: 10) {
                    ProgressView().tint(Tone.accent)
                    Text("Pairing with your Mac…").font(.system(size: 16)).foregroundStyle(Tone.text)
                }
            } else if let error = model.pairingError {
                Label(error, systemImage: "exclamationmark.triangle").font(.system(size: 15)).foregroundStyle(Tone.warn)
                Button("OK") { model.pairingError = nil }.buttonStyle(.secondary)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Tone.base.ignoresSafeArea())
        .presentationDetents([.height(180)])
    }
}

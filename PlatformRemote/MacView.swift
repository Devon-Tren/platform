import PlatformKit
import SwiftUI

/// The paired Mac: whether it's connected, what it has open, its AIs, and forgetting it.
struct MacView: View {
    @Environment(RemoteModel.self) private var model
    @State private var confirm: Confirmation?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let mac = model.mac { macCard(mac) }
                    ConnectionBanner()
                    if !model.board.status.agents.isEmpty { agentsCard }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("What stays on the Mac").sectionLabel()
                        Text("Pushing, terminals, settings and opening other folders. The Mac checks every command this iPhone sends "
                             + "and refuses those.")
                            .font(.system(size: 14)).foregroundStyle(Tone.textSoft)
                    }
                    .card()
                    Button("Forget This Mac") {
                        confirm = Confirmation(title: "Forget \(model.mac?.name ?? "this Mac")?",
                                               message: "This iPhone disconnects and needs a new code from the Mac to connect again. "
                                                   + "Forget it on the Mac too, in Settings › Remote.",
                                               action: "Forget", destructive: true) { model.forgetMac() }
                    }
                    .buttonStyle(.destructive)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Tone.base.ignoresSafeArea())
            .navigationTitle("Mac")
            .toolbarBackground(Tone.base, for: .navigationBar)
        }
        .confirmation($confirm)
    }

    private func macCard(_ mac: PairedMac) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "desktopcomputer").font(.system(size: 22, weight: .light)).foregroundStyle(Tone.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mac.name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Tone.text)
                    HStack(spacing: 6) {
                        Circle().fill(model.isConnected ? Tone.pass : Tone.textFaint).frame(width: 7, height: 7)
                        Text(model.isConnected ? "Connected · encrypted" : "Not connected")
                            .font(.system(size: 13)).foregroundStyle(Tone.textMuted)
                    }
                }
            }
            Divider().overlay(Tone.hairline)
            row("Open", model.board.status.repositoryPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "General chats")
            if let branch = model.board.status.currentBranch { row("Branch", branch) }
            row("Paired", mac.pairedAt.formatted(date: .abbreviated, time: .shortened))
            row("Key", RemoteProtocol.fingerprint(mac.publicKey).prefix(16).uppercased().chunked(4))
        }
        .card()
    }

    private var agentsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AIs on the Mac").sectionLabel()
            ForEach(model.board.status.agents) { agent in
                HStack {
                    Text(agent.displayName).font(.system(size: 14.5)).foregroundStyle(Tone.text)
                    Spacer()
                    Text(agent.executablePath == nil ? "not found" : agent.version ?? "ready")
                        .font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Tone.textFaint).lineLimit(1)
                }
            }
        }
        .card()
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.system(size: 13.5)).foregroundStyle(Tone.textMuted).frame(width: 64, alignment: .leading)
            Text(value).font(.system(size: 14)).foregroundStyle(Tone.textSoft).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }
}

private extension StringProtocol {
    /// "1A2B3C4D" → "1A2B 3C4D", to read a key fingerprint aloud or compare it.
    func chunked(_ size: Int) -> String {
        var parts: [String] = []
        var index = startIndex
        while index < endIndex {
            let end = self.index(index, offsetBy: size, limitedBy: endIndex) ?? endIndex
            parts.append(String(self[index..<end]))
            index = end
        }
        return parts.joined(separator: " ")
    }
}

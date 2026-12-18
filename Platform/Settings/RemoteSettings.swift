import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import PlatformEngine
import PlatformKit
import SwiftUI

/// Settings › Remote: turn the iPhone remote on, pair a phone with a QR code, and see or forget paired phones.
struct RemoteSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirm: ConfirmRequest?

    private var status: RemoteServer.Status { model.remoteStatus }

    var body: some View {
        SettingsPage {
            Text("Follow and steer Platform from your iPhone on the same Wi-Fi: watch tasks run, approve plans, merge, retry and chat. "
                 + "Only iPhones you pair here can connect, and everything between them and this Mac is encrypted. "
                 + "Pushing, terminals and settings stay on this Mac.")
                .font(.system(size: 12.5)).foregroundStyle(Palette.textMuted).fixedSize(horizontal: false, vertical: true)
            switchCard
            if let invitation = status.invitation { PairingCard(invitation: invitation) }
            devicesCard
            appCard
            commandLineCard
        }
        .confirmOverlay($confirm)
    }

    private var switchCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { model.remoteEnabled }, set: { model.setRemote(enabled: $0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Let paired iPhones connect").font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
                    Text(stateLine).font(.system(size: 11.5)).foregroundStyle(status.problem != nil ? Palette.warn : Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Button(status.invitation == nil ? "Pair an iPhone…" : "Show a New Code") { model.pairPhone() }
                    .buttonStyle(.primary).disabled(!status.listening)
                if !status.listening && model.remoteEnabled == false {
                    Text("Turn it on to pair.").font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var stateLine: String {
        if let problem = status.problem { return problem }
        guard model.remoteEnabled else { return "Off. Nothing listens on the network." }
        guard status.listening else { return "Starting…" }
        let count = status.connected.count
        let connected = count == 0 ? "no iPhone connected" : "\(count) iPhone\(count == 1 ? "" : "s") connected"
        return "On: listening on this Mac's local network (port \(status.port.map(String.init) ?? "?")), \(connected)."
    }

    private var devicesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Paired iPhones").sectionLabel()
            if status.devices.isEmpty {
                Text("None yet.").font(.system(size: 12.5)).foregroundStyle(Palette.textSoft)
            } else {
                ForEach(status.devices) { device in
                    HStack(spacing: 10) {
                        Image(systemName: "iphone").font(.system(size: 14)).foregroundStyle(Palette.sage).frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.text)
                            Text(detail(device)).font(.system(size: 11.5)).foregroundStyle(Palette.textFaint)
                        }
                        Spacer()
                        if status.connected.contains(device.id) {
                            HStack(spacing: 5) {
                                Circle().fill(Palette.pass).frame(width: 6, height: 6)
                                Text("Connected").font(.system(size: 11.5)).foregroundStyle(Palette.textSoft)
                            }
                        }
                        Button("Forget") {
                            confirm = ConfirmRequest(title: "Forget \(device.name)?",
                                                     message: "It disconnects now and can't connect again until you pair it with a new code.",
                                                     actionTitle: "Forget") { model.forgetPhone(device.id) }
                        }
                        .buttonStyle(.secondaryDestructive)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func detail(_ device: RemoteDevice) -> String {
        var parts = ["paired \(device.pairedAt.formatted(date: .abbreviated, time: .omitted))"]
        if let seen = device.lastSeen, !status.connected.contains(device.id) {
            parts.append("last connected \(seen.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }

    private var appCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Getting the app").sectionLabel()
            Text("Platform Remote is the PlatformRemote target in this repository. Open Platform.xcodeproj in Xcode, choose your iPhone "
                 + "as the destination and press Run. A free Apple ID works; without a developer membership the app needs installing "
                 + "again every 7 days.")
                .font(.system(size: 12)).foregroundStyle(Palette.textSoft).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

extension RemoteSettings {
    /// The `platform` command line on this Mac: for scripts, and for a Claude Code session you steer from your phone.
    fileprivate var commandLineCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Command line").sectionLabel()
            Toggle(isOn: Binding(get: { model.commandLineEnabled }, set: { model.setCommandLine(enabled: $0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Let the platform command on this Mac control Platform").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.text)
                    Text(commandLineLine).font(.system(size: 11.5))
                        .foregroundStyle(model.controlStatus.problem != nil ? Palette.warn : Palette.textFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("It can do what a paired iPhone can, and open a repository: ask, plan, approve, merge, retry. Only programs you run "
                 + "yourself get in; checks and AIs working in Platform can't reach it. Install it with scripts/install-cli.sh, "
                 + "then run platform help.")
                .font(.system(size: 12)).foregroundStyle(Palette.textSoft).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var commandLineLine: String {
        let status = model.controlStatus
        if let problem = status.problem { return problem }
        guard model.commandLineEnabled else { return "Off. Nothing listens." }
        guard status.listening else { return "Starting…" }
        let count = status.connections
        return "On: listening on this Mac only" + (count == 0 ? "." : ", \(count) connected.")
    }
}

/// The pairing code: a QR code for the phone's camera and the same link to paste (the Simulator has no camera).
private struct PairingCard: View {
    @Environment(AppModel.self) private var model
    let invitation: PairingInvitation

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            if let image = Self.qrCode(invitation.url.absoluteString) {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: 176, height: 176)
                    .padding(10).background(Color(hex: 0xF4F2FA), in: RoundedRectangle(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Pair an iPhone").font(.system(size: 15, weight: .semibold)).foregroundStyle(Palette.text)
                VStack(alignment: .leading, spacing: 4) {
                    Text("1. Open Platform Remote on your iPhone, on the same Wi-Fi as this Mac.")
                    Text("2. Tap Scan Code and point the camera at this code.")
                }
                .font(.system(size: 12.5)).foregroundStyle(Palette.textSoft).fixedSize(horizontal: false, vertical: true)
                Text("It works once, until \(invitation.expires.formatted(date: .omitted, time: .shortened)). Anyone who sees it before then can pair, so show it only to your own phone.")
                    .font(.system(size: 11.5)).foregroundStyle(Palette.textFaint).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(invitation.url.absoluteString, forType: .string)
                        model.toast("Copied. Paste it in Platform Remote (for the Simulator); it works once.", isError: false)
                    }
                    .buttonStyle(.secondary)
                    .help("For the iOS Simulator, which has no camera")
                    Button("Cancel") { model.endPairing() }.buttonStyle(.secondary)
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(tint: Palette.accent)
    }

    /// Dark modules on a light field, as phone cameras expect.
    static func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let tinted = output.applyingFilter("CIFalseColor", parameters: [
            "inputColor0": CIColor(red: 0x0B / 255, green: 0x0A / 255, blue: 0x10 / 255),
            "inputColor1": CIColor(red: 0xF4 / 255, green: 0xF2 / 255, blue: 0xFA / 255),
        ])
        let scaled = tinted.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width / 2, height: scaled.extent.height / 2))
    }
}

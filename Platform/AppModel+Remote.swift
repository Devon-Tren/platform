import Foundation
import PlatformEngine
import PlatformKit
import SystemConfiguration

/// The iPhone remote's switch, pairing and paired phones. The server itself (and every rule about what a phone may
/// do) is the engine's `RemoteServer`; this only turns it on and off and shows its status.
extension AppModel {
    /// The Mac's name as the user set it in System Settings, shown on the phone after pairing.
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    }

    func startRemote() {
        let remote = remote
        remoteEnabled = remote.store.settings.enabled
        Task { [weak self] in
            for await status in await remote.updates() { self?.remoteStatus = status }
        }
        // A Debug build taking screenshots of itself never listens on the network.
        guard remoteEnabled, !DebugSnapshots.isSnapshotting else { return }
        Task { try? await remote.start() }   // a problem shows in Settings › Remote
    }

    func setRemote(enabled: Bool) {
        remoteEnabled = enabled
        let remote = remote
        do {
            try remote.store.updateSettings { $0.enabled = enabled }
        } catch {
            toast("Couldn't save the remote setting: \(error.localizedDescription)")
        }
        Task { [weak self] in
            if enabled {
                do { try await remote.start() } catch { self?.toast("The remote couldn't start: \(error.localizedDescription)") }
            } else {
                await remote.stop()
            }
        }
    }

    func startCommandLine() {
        let control = control
        commandLineEnabled = remote.store.settings.commandLine == true
        Task { [weak self] in
            for await status in await control.updates() { self?.controlStatus = status }
        }
        // A Debug build taking screenshots of itself never listens.
        guard commandLineEnabled, !DebugSnapshots.isSnapshotting else { return }
        Task { try? await control.start() }   // a problem shows in Settings › Remote
    }

    func setCommandLine(enabled: Bool) {
        commandLineEnabled = enabled
        let control = control
        do {
            try remote.store.updateSettings { $0.commandLine = enabled ? true : nil }
        } catch {
            toast("Couldn't save the command-line setting: \(error.localizedDescription)")
        }
        Task { [weak self] in
            if enabled {
                do { try await control.start() } catch { self?.toast("The command line couldn't start: \(error)") }
            } else {
                await control.stop()
            }
        }
    }

    func pairPhone() {
        let remote = remote
        Task { [weak self] in
            do { _ = try await remote.beginPairing() } catch { self?.toast(error.localizedDescription) }
        }
    }

    func endPairing() {
        let remote = remote
        Task { await remote.endPairing() }
    }

    func forgetPhone(_ id: String) {
        let remote = remote
        Task { [weak self] in
            do { try await remote.removeDevice(id: id) } catch { self?.toast("Couldn't forget that iPhone: \(error.localizedDescription)") }
        }
    }
}

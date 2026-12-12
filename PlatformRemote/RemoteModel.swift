import CryptoKit
import Foundation
import Observation
import PlatformKit
import UIKit

/// The phone's side of the remote: the Mac it paired with, the connection to it, and the board the Mac's events
/// build. Every change on the Mac goes through the same commands the Mac app sends; the Mac decides which a phone
/// may send.
@Observable @MainActor
final class RemoteModel {
    enum Connection: Equatable {
        case connecting
        case connected
        /// Not connected; the reason, while it keeps trying.
        case offline(String)
    }

    private(set) var mac: PairedMac?
    private(set) var board = RemoteBoard()
    private(set) var connection = Connection.connecting
    /// The Mac turned this phone away: it was forgotten there, so only a new code helps.
    private(set) var refused = false
    private(set) var pairing = false
    var pairingError: String?
    /// A short note shown at the top for a few seconds: a refused command, an error, something that needs the user.
    private(set) var notice: String?
    /// A Debug build showing sample data (for screenshots); it never touches the network.
    let isDemo: Bool

    @ObservationIgnored private var session: RemoteSession?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var noticeTimer: Task<Void, Never>?
    @ObservationIgnored private var identity: Curve25519.KeyAgreement.PrivateKey?
    private static let macKey = "pairedMac"

    init(demo: Bool = false) {
        isDemo = demo
        if demo {
            #if DEBUG
            (mac, board) = DemoData.make()
            connection = .connected
            #endif
            return
        }
        if let data = UserDefaults.standard.data(forKey: Self.macKey) {
            mac = try? RemoteProtocol.decoder().decode(PairedMac.self, from: data)
        }
    }

    var isConnected: Bool { connection == .connected }

    private var hello: RemoteHello {
        RemoteHello(deviceName: UIDevice.current.name,
                    appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
    }

    private func key() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let identity { return identity }
        let loaded = try PhoneIdentity.load()
        identity = loaded
        return loaded
    }

    // MARK: Pairing

    /// A `platform-remote://pair` link: from the camera, the Camera app or the clipboard.
    func handle(url: URL) {
        guard let invitation = PairingInvitation(url: url) else {
            pairingError = "That isn't a pairing code from Platform."
            return
        }
        pair(invitation)
    }

    func handle(text: String) {
        guard let invitation = PairingInvitation(text: text) else {
            pairingError = "That isn't a pairing link from Platform. Copy it again from Settings › Remote on your Mac."
            return
        }
        pair(invitation)
    }

    func pair(_ invitation: PairingInvitation) {
        guard !isDemo, !pairing else { return }
        pairing = true
        pairingError = nil
        disconnect()
        Task {
            do {
                let (mac, session) = try await RemoteConnector.pair(invitation, identity: try key(), hello: hello)
                pairing = false
                remember(mac)
                board = RemoteBoard()
                connection = .connecting
                start(with: session)
            } catch {
                pairing = false
                pairingError = error.localizedDescription
                if mac != nil { connect() }   // a failed new pairing leaves the old one as it was
            }
        }
    }

    private func remember(_ mac: PairedMac) {
        self.mac = mac
        if let data = try? RemoteProtocol.encoder().encode(mac) { UserDefaults.standard.set(data, forKey: Self.macKey) }
    }

    /// Forgets the Mac on this phone. The Mac keeps listing the phone until it's forgotten there too, but this phone
    /// can't connect again without a new code.
    func forgetMac() {
        disconnect()
        mac = nil
        refused = false
        board = RemoteBoard()
        UserDefaults.standard.removeObject(forKey: Self.macKey)
    }

    // MARK: Connection

    /// Connects (and keeps reconnecting) while the app is in front.
    func connect() {
        guard !isDemo, mac != nil, loop == nil else { return }
        start(with: nil)
    }

    /// The app went to the background: iOS would suspend the connection anyway, so close it cleanly.
    func disconnect() {
        guard !isDemo else { return }
        loop?.cancel()
        loop = nil
        session?.close()
        session = nil
    }

    /// Asks the Mac for everything again (pull to refresh, or a stuck connection).
    func refresh() {
        guard !isDemo else { return }
        if let session {
            _ = try? session.send(.subscribe(afterSequence: 0))
        } else {
            disconnect()
            connect()
        }
    }

    private func start(with opened: RemoteSession?) {
        loop?.cancel()
        connection = .connecting
        loop = Task {
            var opened = opened
            var delay = Duration.seconds(1)
            while !Task.isCancelled, let mac {
                var connected = false
                do {
                    let session: RemoteSession
                    if let ready = opened {
                        session = ready
                        opened = nil
                    } else {
                        // While it keeps trying, the reason it isn't connected stays on screen.
                        session = try await RemoteConnector.connect(to: mac, identity: try key(), hello: hello)
                    }
                    connected = true
                    delay = .seconds(1)
                    try await serve(session)
                    if !Task.isCancelled { connection = .offline("The Mac closed the connection. Connecting again…") }
                } catch is CancellationError {
                    break
                } catch {
                    if Task.isCancelled { break }
                    refused = (error as? RemoteClientError) == .notPaired
                    connection = .offline(connected ? "Lost the connection to the Mac. Connecting again…" : error.localizedDescription)
                }
                session = nil
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(30))
            }
        }
    }

    /// Reads the Mac's events until the connection ends. Every new connection starts from a fresh snapshot, so the
    /// board never mixes what it knew from before with what changed in between.
    private func serve(_ session: RemoteSession) async throws {
        self.session = session
        defer { session.close() }
        let events = session.events()
        try session.send(.subscribe(afterSequence: 0))
        if let updated = mac, updated.hosts != session.welcome.hosts || updated.port != session.welcome.port,
           !session.welcome.hosts.isEmpty {
            var changed = updated
            changed.hosts = session.welcome.hosts
            changed.port = session.welcome.port
            remember(changed)
        }
        for try await envelope in events {
            if case .snapshot = envelope.event {
                connection = .connected
                refused = false
            }
            if let note = board.apply(envelope) { show(note) }
        }
    }

    // MARK: Commands

    func send(_ command: EngineCommand) {
        if isDemo {
            show("Sample data: nothing was sent.")
            return
        }
        guard let session, isConnected else {
            show("Not connected to the Mac right now.")
            return
        }
        do { try session.send(command) } catch { show("Couldn't send that: \(error.localizedDescription)") }
    }

    func show(_ text: String) {
        notice = text
        noticeTimer?.cancel()
        noticeTimer = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { notice = nil }
        }
    }

    func dismissNotice() {
        noticeTimer?.cancel()
        notice = nil
    }
}

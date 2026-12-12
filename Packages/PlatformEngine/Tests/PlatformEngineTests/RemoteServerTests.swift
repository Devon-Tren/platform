import CryptoKit
import Foundation
import Network
import Testing
@testable import PlatformEngine
@testable import PlatformKit

/// The iPhone remote end to end on this Mac: pairing with the QR code's token, connecting again, what a phone may
/// and may not do, and who is refused. The server listens on 127.0.0.1 only and isn't advertised.
@Suite(.timeLimit(.minutes(1)), .serialized)
struct RemoteServerTests {
    let base: URL
    let store: RemoteStore
    let hello = RemoteHello(deviceName: "Test iPhone", appVersion: "1")

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        store = RemoteStore(supportDirectory: base.appendingPathComponent("support"))
    }

    func makeServer() async throws -> (RemoteServer, NWEndpoint) {
        let engine = Engine(supportDirectory: base.appendingPathComponent("support"))
        await engine.openGeneral()
        let server = RemoteServer(engine: engine, store: store, macName: "Test Mac", appVersion: "1", advertise: false, loopbackOnly: true)
        try await server.start(port: 0)
        let port = try #require(await server.currentStatus().port)
        return (server, .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
    }

    /// The next event that matches, skipping others.
    func next(_ events: inout AsyncThrowingStream<EventEnvelope, Error>.Iterator,
              _ match: (EngineEvent) -> Bool) async throws -> EngineEvent {
        for _ in 0..<500 {
            guard let envelope = try await events.next() else { break }
            if match(envelope.event) { return envelope.event }
        }
        throw RemoteChannelError.closed
    }

    @Test func aPairedPhoneDrivesTheEngineWithinItsLimits() async throws {
        let (server, endpoint) = try await makeServer()
        let invitation = try await server.beginPairing()
        #expect(await server.currentStatus().invitation == invitation)
        let phone = Curve25519.KeyAgreement.PrivateKey()

        let (mac, session) = try await RemoteConnector.pair(invitation, identity: phone, hello: hello, endpoints: [endpoint])
        #expect(mac.name == "Test Mac" && mac.publicKey == invitation.macKey)
        #expect(store.devices().map(\.name) == ["Test iPhone"])
        #expect(store.devices().first?.publicKey == phone.publicKey.rawRepresentation)
        #expect(await server.currentStatus().invitation == nil, "a code works once")

        var events = session.events().makeAsyncIterator()
        try session.send(.subscribe(afterSequence: 0))
        guard case .snapshot(let snapshot) = try await next(&events, { if case .snapshot = $0 { true } else { false } }) else { return }
        #expect(snapshot.terminals == nil && snapshot.agentSettings == nil && snapshot.config == nil)

        // Mac-only commands are refused for the phone; remote-allowed ones reach the engine.
        let terminal = try session.send(.runTerminal(command: "echo hi", cwd: nil))
        let refused = try await next(&events) { if case .commandRejected(let id, _) = $0 { id == terminal } else { false } }
        if case .commandRejected(_, let reason) = refused { #expect(reason == "Only the Mac can do that.") }
        let push = try session.send(.runGit(.push))
        _ = try await next(&events) { if case .commandRejected(let id, _) = $0 { id == push } else { false } }
        let chat = try session.send(.newChat(folderID: nil))
        _ = try await next(&events) { if case .commandAccepted(let id) = $0 { id == chat } else { false } }
        try await waitUntil { await server.currentStatus().connected == [RemoteProtocol.fingerprint(phone.publicKey.rawRepresentation)] }

        // The used code doesn't pair another phone.
        await #expect(throws: RemoteClientError.pairingRefused) {
            _ = try await RemoteConnector.pair(invitation, identity: Curve25519.KeyAgreement.PrivateKey(), hello: hello, endpoints: [endpoint])
        }
        #expect(store.devices().count == 1)

        // The paired phone connects again without a code; a phone the Mac doesn't know can't.
        let again = try await RemoteConnector.connect(to: mac, identity: phone, hello: hello, endpoints: [endpoint])
        #expect(again.welcome.macName == "Test Mac")
        again.close()
        await #expect(throws: RemoteClientError.notPaired) {
            _ = try await RemoteConnector.connect(to: mac, identity: Curve25519.KeyAgreement.PrivateKey(), hello: hello, endpoints: [endpoint])
        }

        // Forgetting the phone closes its connection.
        try await server.removeDevice(id: RemoteProtocol.fingerprint(phone.publicKey.rawRepresentation))
        var ended = false
        do {
            while try await events.next() != nil {}
            ended = true
        } catch {
            ended = true
        }
        #expect(ended && store.devices().isEmpty)
        await #expect(throws: RemoteClientError.notPaired) {
            _ = try await RemoteConnector.connect(to: mac, identity: phone, hello: hello, endpoints: [endpoint])
        }
        await server.stop()
        try? FileManager.default.removeItem(at: base)
    }

    @Test func wrongCodesEndPairingAndNoCodeMeansNoPairing() async throws {
        let (server, endpoint) = try await makeServer()
        let phone = Curve25519.KeyAgreement.PrivateKey()
        var invitation = try await server.beginPairing()
        let real = invitation.token
        invitation.token = Data(repeating: 9, count: 32)
        for _ in 0..<RemoteServer.maxPairingFailures {
            await #expect(throws: RemoteClientError.pairingRefused) {
                _ = try await RemoteConnector.pair(invitation, identity: phone, hello: hello, endpoints: [endpoint])
            }
        }
        try await waitUntil { await server.currentStatus().invitation == nil }
        // The real code was ended by the wrong ones.
        invitation.token = real
        await #expect(throws: RemoteClientError.pairingRefused) {
            _ = try await RemoteConnector.pair(invitation, identity: phone, hello: hello, endpoints: [endpoint])
        }
        #expect(store.devices().isEmpty)
        // An expired code isn't even tried.
        var old = try await server.beginPairing()
        old.expires = Date().addingTimeInterval(-1)
        await #expect(throws: RemoteClientError.invitationExpired) {
            _ = try await RemoteConnector.pair(old, identity: phone, hello: hello, endpoints: [endpoint])
        }
        await server.stop()
        try? FileManager.default.removeItem(at: base)
    }

    @Test func theMacKeyIsPrivateAndStaysTheSame() throws {
        let key = try store.identity()
        #expect(try store.identity().rawRepresentation == key.rawRepresentation)
        let attributes = try FileManager.default.attributesOfItem(atPath: store.folder.appendingPathComponent("mac.key").path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: store.folder.path)
        #expect((folder[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(!store.settings.enabled, "the remote is off until the user turns it on")
        try? FileManager.default.removeItem(at: base)
    }

    @Test func onlyLocalAddressesGetIn() throws {
        func endpoint(_ host: String) -> NWEndpoint { .hostPort(host: NWEndpoint.Host(host), port: 1) }
        for local in ["192.168.1.20", "10.0.0.5", "172.16.0.1", "172.31.255.254", "127.0.0.1", "169.254.3.4",
                      "fe80::1", "fd12:3456::1", "::1", "::ffff:192.168.0.2"] {
            #expect(RemoteServer.isLocalNetwork(endpoint(local), subnets: []), "\(local)")
        }
        for outside in ["8.8.8.8", "172.32.0.1", "100.64.0.1", "2001:db8::1", "::ffff:8.8.8.8"] {
            #expect(!RemoteServer.isLocalNetwork(endpoint(outside), subnets: []), "\(outside)")
        }
        // A network that hands out shared addresses (100.64.0.0/10), as the Mac's Wi-Fi sees it: a phone on the same
        // one gets in, one on another doesn't.
        let flags = UInt32(IFF_UP | IFF_BROADCAST | IFF_RUNNING)
        let wifi = try #require(RemoteServer.Subnet.of(address: [100, 70, 87, 10], mask: [255, 255, 255, 128], flags: flags))
        for same in ["100.70.87.50", "100.70.87.127", "::ffff:100.70.87.50"] {
            #expect(RemoteServer.isLocalNetwork(endpoint(same), subnets: [wifi]), "\(same)")
        }
        for other in ["100.70.87.200", "100.70.88.1", "100.64.0.1", "8.8.8.8"] {
            #expect(!RemoteServer.isLocalNetwork(endpoint(other), subnets: [wifi]), "\(other)")
        }
        // Only Wi-Fi and Ethernet networks count: not a VPN's point-to-point tunnel, loopback, link-local, or a network
        // wider than a /16.
        #expect(RemoteServer.Subnet.of(address: [100, 101, 1, 2], mask: [255, 255, 255, 255], flags: UInt32(IFF_UP | IFF_POINTOPOINT)) == nil)
        #expect(RemoteServer.Subnet.of(address: [100, 70, 87, 10], mask: [255, 192, 0, 0], flags: flags) == nil)
        #expect(RemoteServer.Subnet.of(address: [169, 254, 3, 4], mask: [255, 255, 0, 0], flags: flags) == nil)
        #expect(RemoteServer.Subnet.of(address: [127, 0, 0, 1], mask: [255, 0, 0, 0], flags: UInt32(IFF_UP | IFF_LOOPBACK)) == nil)
        #expect(RemoteServer.Subnet.of(address: [100, 70, 87, 10], mask: [255, 255, 255, 128], flags: UInt32(IFF_BROADCAST)) == nil)
        // A virtual network that looks like Ethernet by its flags (ZeroTier's feth) isn't the Mac's own network.
        let interfaces: [(name: String, address: [UInt8], mask: [UInt8], flags: UInt32)] = [
            ("en0", [100, 70, 87, 10], [255, 255, 255, 128], flags),
            ("feth3417", [100, 99, 1, 2], [255, 255, 255, 0], flags),
        ]
        let subnets = RemoteServer.subnets(of: interfaces, hardware: ["en0"])
        #expect(subnets == [wifi])
        #expect(!RemoteServer.isLocalNetwork(endpoint("100.99.1.7"), subnets: subnets))
        #expect(!RemoteServer.isLocalNetwork(.service(name: "x", type: RemoteProtocol.serviceType, domain: "local.", interface: nil)))
        #expect(RemoteServer.localAddresses().allSatisfy { !$0.hasPrefix("127.") })
        #expect(RemoteServer.clean("  \u{7}Sam’s iPhone\n") == "Sam’s iPhone" && RemoteServer.clean("") == "iPhone")
    }

    func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("condition never held")
    }
}

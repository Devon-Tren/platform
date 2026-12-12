import CryptoKit
import Darwin
import Foundation
import Network
import os
import PlatformKit
import SystemConfiguration

/// The Mac's side of the iPhone remote. While it's on, it listens on the local network (advertised over Bonjour
/// under the Mac key's fingerprint) and gives each paired phone an encrypted connection to the engine:
///
/// - Only phones paired through a code shown on this Mac's screen get in (Noise IK; see `RemoteNoise`). A code works
///   once, for 10 minutes, and a few wrong attempts end it.
/// - Connections from outside the local network (anything but private, link-local or loopback addresses) are closed
///   before the handshake.
/// - A phone is an engine client like the Mac's own window, limited to `EngineCommand.isRemoteAllowed`: chats,
///   planning, approving, merging, retrying and cancelling. Never pushing, terminals, settings or opening folders.
/// - It sees the board and chats (`RemoteEvents.forPhone`), not terminals, agent settings or other repositories.
public actor RemoteServer {
    public struct Status: Sendable, Equatable {
        public var listening = false
        public var port: UInt16?
        /// Paired phones connected right now, by device ID.
        public var connected: Set<String> = []
        /// The pairing code on screen, while there is one.
        public var invitation: PairingInvitation?
        public var devices: [RemoteDevice] = []
        public var problem: String?
        public init() {}
    }

    public nonisolated let store: RemoteStore
    private let engine: Engine
    private let macName: String
    private let appVersion: String
    private let advertise: Bool
    /// Tests listen on 127.0.0.1 only.
    private let loopbackOnly: Bool
    private let queue = DispatchQueue(label: "dev.platform.remote.server")

    private var listener: NWListener?
    private var identity: Curve25519.KeyAgreement.PrivateKey?
    private var sessions: [UUID: Session] = [:]
    private var handshakes = 0
    private var invitation: PairingInvitation?
    private var pairingFailures = 0
    private var status = Status()
    private var watchers: [UUID: AsyncStream<Status>.Continuation] = [:]

    private struct Session {
        let deviceID: String
        let channel: RemoteChannel
        let task: Task<Void, Never>
    }

    static let maxHandshakes = 8
    static let maxPairingFailures = 5
    /// A phone this far behind (bytes queued for it) is dropped; it reconnects and picks up from where it was.
    static let maxBacklog = 16 * 1024 * 1024

    public init(engine: Engine, store: RemoteStore, macName: String, appVersion: String, advertise: Bool = true) {
        self.init(engine: engine, store: store, macName: macName, appVersion: appVersion, advertise: advertise, loopbackOnly: false)
    }

    init(engine: Engine, store: RemoteStore, macName: String, appVersion: String, advertise: Bool, loopbackOnly: Bool) {
        self.engine = engine
        self.store = store
        self.macName = macName
        self.appVersion = appVersion
        self.advertise = advertise
        self.loopbackOnly = loopbackOnly
        status.devices = store.devices()
    }

    // MARK: Status

    public func currentStatus() -> Status { status }

    /// The status now and after every change.
    public func updates() -> AsyncStream<Status> {
        let (stream, continuation) = AsyncStream<Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        watchers[id] = continuation
        continuation.yield(status)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeWatcher(id) } }
        return stream
    }

    private func removeWatcher(_ id: UUID) { watchers[id] = nil }

    private func publish() {
        status.devices = store.devices()
        status.connected = Set(sessions.values.map(\.deviceID))
        if let invitation, invitation.isExpired() { self.invitation = nil }
        status.invitation = invitation
        for watcher in watchers.values { watcher.yield(status) }
    }

    // MARK: Listening

    /// Starts listening (on the port it used last when it's free).
    public func start(port requested: UInt16? = nil) async throws {
        guard listener == nil else { return }
        let identity = try store.identity()
        self.identity = identity
        let preferred = requested ?? store.settings.port
        do {
            try await listen(on: preferred, identity: identity)
        } catch where preferred != nil && preferred != 0 {
            try await listen(on: nil, identity: identity)
        } catch {
            status.problem = "Couldn't listen on the network: \(error.localizedDescription)"
            publish()
            throw error
        }
    }

    private func listen(on port: UInt16?, identity: Curve25519.KeyAgreement.PrivateKey) async throws {
        let parameters = RemoteFrames.parameters()
        if loopbackOnly { parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        let listener: NWListener
        if let port, let value = NWEndpoint.Port(rawValue: port) {
            listener = try NWListener(using: parameters, on: value)
        } else {
            listener = try NWListener(using: parameters)
        }
        if advertise {
            listener.service = NWListener.Service(name: RemoteProtocol.serviceName(forMacKey: identity.publicKey.rawRepresentation),
                                                  type: RemoteProtocol.serviceType)
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        let resumed = OSAllocatedUnfairLock(initialState: false)
        @Sendable func claim() -> Bool { resumed.withLock { done in defer { done = true }; return !done } }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self, listener] state in
                switch state {
                case .ready:
                    if claim() { continuation.resume() }
                case .failed(let error):
                    listener.cancel()
                    if claim() { continuation.resume(throwing: error) } else { Task { await self?.listenerStopped(error.localizedDescription) } }
                case .cancelled:
                    if claim() { continuation.resume(throwing: RemoteChannelError.closed) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        status.listening = true
        status.problem = nil
        status.port = listener.port?.rawValue
        if let port = status.port { try? store.updateSettings { $0.port = port } }
        Log.remote.notice("listening on port \(self.status.port ?? 0, privacy: .public)")
        publish()
    }

    private func listenerStopped(_ reason: String) {
        Log.remote.error("stopped listening: \(reason, privacy: .public)")
        listener = nil
        status.listening = false
        status.problem = "Stopped listening: \(reason)"
        publish()
    }

    /// Stops listening and closes every phone's connection.
    public func stop() {
        listener?.cancel()
        listener = nil
        for session in sessions.values {
            session.channel.close()
            session.task.cancel()
        }
        sessions = [:]
        invitation = nil
        status.listening = false
        status.port = nil
        publish()
        Log.remote.notice("stopped")
    }

    // MARK: Pairing and devices

    /// A one-time pairing code for the QR code on screen. Replaces any earlier one.
    public func beginPairing(now: Date = Date()) throws -> PairingInvitation {
        guard listener != nil, let identity, let port = status.port else { throw RemoteChannelError.failed("The remote isn't on.") }
        let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let made = PairingInvitation(macName: macName, macKey: identity.publicKey.rawRepresentation, token: token,
                                     hosts: addresses, port: port, expires: now.addingTimeInterval(RemoteProtocol.invitationLifetime))
        invitation = made
        pairingFailures = 0
        publish()
        return made
    }

    public func endPairing() {
        invitation = nil
        publish()
    }

    /// Forgets a phone and closes its connections.
    public func removeDevice(id: String) throws {
        try store.remove(id: id)
        for (sessionID, session) in sessions where session.deviceID == id {
            session.channel.close()
            session.task.cancel()
            sessions[sessionID] = nil
        }
        publish()
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard let identity, listener != nil, Self.isLocalNetwork(connection.endpoint), handshakes < Self.maxHandshakes else {
            connection.cancel()
            // Kept in the system log (no address), so a phone that can't get in shows up there.
            Log.remote.notice("closed a connection from outside the local network or over the limit")
            return
        }
        handshakes += 1
        let frames = RemoteFrames(connection)
        Task { await self.handshake(frames, identity: identity) }
    }

    private enum Refusal: Error, CustomStringConvertible {
        case noPairing, unknownDevice, badHello, codeUsed
        var description: String {
            switch self {
            case .noPairing: "a pairing attempt with no code on screen"
            case .unknownDevice: "a phone that isn't paired"
            case .badHello: "a malformed hello"
            case .codeUsed: "a pairing code that was used, replaced or expired"
            }
        }
    }

    private func handshake(_ frames: RemoteFrames, identity: Curve25519.KeyAgreement.PrivateKey) async {
        defer { handshakes -= 1 }
        do {
            try await frames.start(timeout: .seconds(5))
            let timer = Task { [frames] in
                try? await Task.sleep(for: .seconds(10))
                if !Task.isCancelled { frames.cancel() }
            }
            defer { timer.cancel() }
            let first = try await frames.receive(maxLength: RemoteProtocol.maxHandshakeFrame)
            let mode = RemoteNoise.Responder.mode(of: first)
            let token = mode == .pair ? currentInvitation()?.token : nil
            if mode == .pair, token == nil { throw Refusal.noPairing }
            var responder = RemoteNoise.Responder(localStatic: identity)
            let read: (mode: RemoteNoise.Mode, initiator: Curve25519.KeyAgreement.PublicKey, payload: Data)
            do {
                read = try responder.readFirst(first) { _ in token }
            } catch {
                if mode == .pair { pairingFailed() }
                throw error
            }
            guard let hello = try? RemoteProtocol.decoder().decode(RemoteHello.self, from: read.payload) else { throw Refusal.badHello }
            let key = read.initiator.rawRepresentation
            let device: RemoteDevice
            switch read.mode {
            case .pair:
                // The code works once: the first phone to use it pairs, and it's gone.
                guard let invitation = currentInvitation(), invitation.token == token else { throw Refusal.codeUsed }
                self.invitation = nil
                device = RemoteDevice(name: Self.clean(hello.deviceName), publicKey: key, pairedAt: Date(), lastSeen: Date())
                try store.add(device)
                Log.remote.notice("paired a new phone \(device.id, privacy: .public)")
            case .connect:
                guard let known = store.device(publicKey: key) else { throw Refusal.unknownDevice }
                device = known
            }
            let welcome = RemoteWelcome(macName: macName, appVersion: appVersion, hosts: addresses, port: status.port ?? 0)
            let (second, ciphers) = try responder.writeSecond(payload: try RemoteProtocol.encoder().encode(welcome))
            frames.send(second)
            store.touch(id: device.id)
            startSession(device: device, channel: RemoteChannel(frames: frames, ciphers: ciphers))
        } catch {
            frames.cancel()
            Log.remote.info("refused a connection: \(String(describing: error), privacy: .public)")
            publish()
        }
    }

    private func currentInvitation() -> PairingInvitation? {
        guard let invitation, !invitation.isExpired() else { return nil }
        return invitation
    }

    private func pairingFailed() {
        pairingFailures += 1
        if pairingFailures >= Self.maxPairingFailures {
            invitation = nil
            Log.remote.error("ended pairing after \(Self.maxPairingFailures) wrong attempts")
        }
        publish()
    }

    private func startSession(device: RemoteDevice, channel: RemoteChannel) {
        let id = UUID()
        let engine = engine
        let task = Task { [weak self] in
            await Self.serve(channel: channel, engine: engine)
            await self?.sessionEnded(id)
        }
        sessions[id] = Session(deviceID: device.id, channel: channel, task: task)
        Log.remote.notice("phone \(device.id, privacy: .public) connected")
        publish()
    }

    private func sessionEnded(_ id: UUID) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        store.touch(id: session.deviceID)
        Log.remote.notice("phone \(session.deviceID, privacy: .public) disconnected")
        publish()
    }

    /// One phone's connection: its commands in, the engine's events out, until either side closes.
    static func serve(channel: RemoteChannel, engine: Engine) async {
        let client = LocalEngineClient(engine: engine)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await receiveCommands(channel: channel, client: client) }
            group.addTask { await sendEvents(channel: channel, events: client.events) }
            await group.next()
            channel.close()
            group.cancelAll()
        }
    }

    static func receiveCommands(channel: RemoteChannel, client: LocalEngineClient) async {
        while !Task.isCancelled {
            let envelope: CommandEnvelope
            do {
                envelope = try await channel.receive(CommandEnvelope.self)
            } catch is DecodingError {
                // A command this Mac doesn't know (a newer phone): say so and carry on.
                try? channel.send(EventEnvelope(sequence: 0, event: .error(message: "The Mac didn't understand that. Update Platform on the Mac.")))
                continue
            } catch {
                return
            }
            if envelope.command.isRemoteAllowed {
                client.send(envelope)
            } else {
                try? channel.send(EventEnvelope(sequence: 0, event: .commandRejected(commandID: envelope.id, reason: "Only the Mac can do that.")))
            }
        }
    }

    private enum Outgoing: Sendable {
        case event(EventEnvelope)
        case tick
    }

    /// Forwards the phone's events. The newest ledger, status, chat list or plan waits up to a quarter second, so a
    /// burst of updates goes out once; everything else goes at once, in order.
    static func sendEvents(channel: RemoteChannel, events: AsyncStream<EventEnvelope>) async {
        let (merged, input) = AsyncStream<Outgoing>.makeStream()
        let forward = Task {
            for await envelope in events { input.yield(.event(envelope)) }
            input.finish()
        }
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                input.yield(.tick)
            }
        }
        defer {
            forward.cancel()
            ticker.cancel()
            input.finish()
        }
        var held: [EventEnvelope] = []
        func flush() throws {
            for envelope in held.sorted(by: { $0.sequence < $1.sequence }) { try channel.send(envelope) }
            held = []
        }
        do {
            for await item in merged {
                if Task.isCancelled { return }
                switch item {
                case .tick:
                    try flush()
                case .event(let envelope):
                    guard let event = RemoteEvents.forPhone(envelope.event) else { continue }
                    let outgoing = EventEnvelope(sequence: envelope.sequence, timestamp: envelope.timestamp, event: event)
                    if case .snapshot = event {
                        held = []
                        try channel.send(outgoing)
                    } else if Self.waits(event) {
                        held.removeAll { RemoteEvents.supersedes(event, $0.event) }
                        held.append(outgoing)
                    } else {
                        try flush()
                        try channel.send(outgoing)
                    }
                }
                if channel.frames.pendingBytes > maxBacklog {
                    Log.remote.notice("a phone fell too far behind; closing its connection")
                    return
                }
            }
        } catch {
            return
        }
    }

    static func waits(_ event: EngineEvent) -> Bool {
        switch event {
        case .ledgerUpdated, .statusUpdated, .workspaceUpdated, .planProposed: true
        default: false
        }
    }

    // MARK: Network helpers

    /// Private, link-local and loopback addresses, and any address on one of the networks this Mac's Wi-Fi or Ethernet is
    /// on (`subnets`): some networks hand out addresses outside the private ranges (100.64.0.0/10 on many campus and
    /// building networks), and a phone on the same one is just as local.
    static func isLocalNetwork(_ endpoint: NWEndpoint, subnets: [Subnet] = localSubnets()) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        func local(_ ipv4: [UInt8]) -> Bool { isLocal(ipv4: ipv4) || subnets.contains { $0.contains(ipv4) } }
        switch host {
        case .ipv4(let address): return local([UInt8](address.rawValue))
        case .ipv6(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return false }
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }          // ::1
            if bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 { return true }                       // fe80::/10
            if bytes[0] & 0xFE == 0xFC { return true }                                           // fc00::/7
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {  // ::ffff:a.b.c.d
                return local(Array(bytes[12..<16]))
            }
            return false
        default:
            return false
        }
    }

    /// One of this Mac's IPv4 networks: an interface's address and netmask.
    struct Subnet: Equatable, Sendable {
        var address: [UInt8]
        var mask: [UInt8]

        func contains(_ ipv4: [UInt8]) -> Bool {
            ipv4.count == 4 && address.count == 4 && mask.count == 4 && (0..<4).allSatisfy { ipv4[$0] & mask[$0] == address[$0] & mask[$0] }
        }

        var prefixLength: Int { mask.reduce(0) { $0 + $1.nonzeroBitCount } }

        /// The network a Wi-Fi or Ethernet interface is on: not loopback or a point-to-point link (a VPN's tunnel), not
        /// a link-local address, and no wider than a /16. Nil for anything else.
        static func of(address: [UInt8], mask: [UInt8], flags: UInt32) -> Subnet? {
            guard address.count == 4, mask.count == 4, flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_BROADCAST) != 0,
                  flags & UInt32(IFF_LOOPBACK) == 0, flags & UInt32(IFF_POINTOPOINT) == 0,
                  address[0] != 127, !(address[0] == 169 && address[1] == 254) else { return nil }
            let subnet = Subnet(address: address, mask: mask)
            return subnet.prefixLength >= 16 ? subnet : nil
        }
    }

    /// The networks this Mac's Wi-Fi and Ethernet are on.
    static func localSubnets() -> [Subnet] {
        subnets(of: ipv4Interfaces(), hardware: hardwareInterfaces())
    }

    /// Only an interface macOS lists as Wi-Fi or Ethernet hardware counts: a virtual network (ZeroTier's `feth`, a VM's
    /// bridge) can look like Ethernet by its flags, and its peers may be anywhere.
    static func subnets(of interfaces: [(name: String, address: [UInt8], mask: [UInt8], flags: UInt32)],
                        hardware: Set<String>) -> [Subnet] {
        interfaces.filter { hardware.contains($0.name) }.compactMap { Subnet.of(address: $0.address, mask: $0.mask, flags: $0.flags) }
    }

    /// The BSD names of this Mac's Wi-Fi and Ethernet hardware ("en0", …), as System Settings › Network knows them.
    static func hardwareInterfaces() -> Set<String> {
        let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        let kinds: Set<String> = [kSCNetworkInterfaceTypeIEEE80211 as String, kSCNetworkInterfaceTypeEthernet as String]
        return Set(all.compactMap { interface -> String? in
            guard let kind = SCNetworkInterfaceGetInterfaceType(interface) as String?, kinds.contains(kind) else { return nil }
            return SCNetworkInterfaceGetBSDName(interface) as String?
        })
    }

    /// Each IPv4 address of an interface that is up and not loopback.
    static func ipv4Interfaces() -> [(name: String, address: [UInt8], mask: [UInt8], flags: UInt32)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        func bytes(_ address: UnsafeMutablePointer<sockaddr>) -> [UInt8] {
            let ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return withUnsafeBytes(of: ipv4.s_addr) { Array($0) }
        }
        var found: [(name: String, address: [UInt8], mask: [UInt8], flags: UInt32)] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            found.append((String(cString: entry.ifa_name), bytes(address), entry.ifa_netmask.map(bytes) ?? [255, 255, 255, 255],
                          entry.ifa_flags))
        }
        return found
    }

    static func isLocal(ipv4 bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        default: return false
        }
    }

    /// Where a phone can reach this server: the Mac's local addresses (a server for tests listens on 127.0.0.1 only).
    private var addresses: [String] { loopbackOnly ? ["127.0.0.1"] : Self.localAddresses() }

    /// This Mac's IPv4 addresses on the local network (private ones, and those of its Wi-Fi and Ethernet whatever their
    /// range), Wi-Fi and Ethernet first.
    static func localAddresses() -> [String] {
        var found: [(name: String, address: String)] = []
        let interfaces = ipv4Interfaces()
        let onHardware = Set(subnets(of: interfaces, hardware: hardwareInterfaces()).map(\.address))
        for interface in interfaces {
            let bytes = interface.address
            guard bytes[0] != 127, !(bytes[0] == 169 && bytes[1] == 254), isLocal(ipv4: bytes) || onHardware.contains(bytes) else { continue }
            found.append((interface.name, bytes.map(String.init).joined(separator: ".")))
        }
        return found.sorted { ($0.name.hasPrefix("en") ? 0 : 1, $0.name) < ($1.name.hasPrefix("en") ? 0 : 1, $1.name) }
            .map(\.address).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    static func clean(_ name: String) -> String {
        let trimmed = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "iPhone" : String(trimmed.prefix(60))
    }
}

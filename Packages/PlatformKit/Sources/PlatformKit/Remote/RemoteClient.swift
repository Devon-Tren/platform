import CryptoKit
import Foundation
import Network

public enum RemoteClientError: Error, LocalizedError, Equatable, Sendable {
    /// The Mac isn't on this network, isn't running Platform, or has the remote turned off.
    case notFound
    /// The Mac closed the connection during the handshake: it doesn't know this phone (any more).
    case notPaired
    /// The pairing code was refused: used already, expired, or the Mac stopped pairing.
    case pairingRefused
    case invitationExpired
    /// The Mac's answer didn't decrypt: not the Mac this phone paired with.
    case wrongMac

    public var errorDescription: String? {
        switch self {
        case .notFound: "Couldn't reach the Mac. It needs to be on the same Wi-Fi, with Platform open and its remote turned on."
        case .notPaired: "The Mac didn't accept this iPhone. Pair again from Platform's Settings › Remote."
        case .pairingRefused: "The Mac refused the code. It works once and for 10 minutes: show a new one in Settings › Remote."
        case .invitationExpired: "This code has expired. Show a new one in Platform's Settings › Remote."
        case .wrongMac: "Something answered that isn't the Mac this iPhone paired with, so the connection was closed."
        }
    }
}

/// An open, encrypted connection to the Mac.
public final class RemoteSession: Sendable {
    public let welcome: RemoteWelcome
    let channel: RemoteChannel

    init(welcome: RemoteWelcome, channel: RemoteChannel) {
        self.welcome = welcome
        self.channel = channel
    }

    /// Sends a command; its outcome comes back as events.
    @discardableResult
    public func send(_ command: EngineCommand) throws -> UUID {
        let envelope = CommandEnvelope(command: command)
        try channel.send(envelope)
        return envelope.id
    }

    /// The Mac's events, until the connection closes. Read it once.
    public func events() -> AsyncThrowingStream<EventEnvelope, Error> {
        let channel = channel
        return AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    while !Task.isCancelled {
                        continuation.yield(try await channel.receive(EventEnvelope.self))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
                channel.close()
            }
        }
    }

    public func close() { channel.close() }
}

/// Finds the Mac on the local network and opens the encrypted channel.
public enum RemoteConnector {
    /// Where a Mac may be: its Bonjour name first, then the addresses it last gave.
    public static func endpoints(macKey: Data, hosts: [String], port: UInt16) -> [NWEndpoint] {
        var list: [NWEndpoint] = [.service(name: RemoteProtocol.serviceName(forMacKey: macKey), type: RemoteProtocol.serviceType,
                                           domain: "local.", interface: nil)]
        if let port = NWEndpoint.Port(rawValue: port) {
            list += hosts.map { NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: port) }
        }
        return list
    }

    /// Pairs with the Mac that showed the invitation and stays connected. Returns the Mac to remember.
    public static func pair(_ invitation: PairingInvitation, identity: Curve25519.KeyAgreement.PrivateKey, hello: RemoteHello,
                            endpoints: [NWEndpoint]? = nil, now: Date = Date()) async throws -> (mac: PairedMac, session: RemoteSession) {
        guard !invitation.isExpired(now: now) else { throw RemoteClientError.invitationExpired }
        guard let macKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: invitation.macKey) else {
            throw RemoteClientError.pairingRefused
        }
        let frames = try await open(endpoints ?? Self.endpoints(macKey: invitation.macKey, hosts: invitation.hosts, port: invitation.port))
        let session: RemoteSession
        do {
            session = try await handshake(frames, mode: .pair, identity: identity, macKey: macKey, token: invitation.token, hello: hello)
        } catch RemoteClientError.notPaired {
            throw RemoteClientError.pairingRefused
        }
        let mac = PairedMac(name: session.welcome.macName, publicKey: invitation.macKey,
                            hosts: session.welcome.hosts.isEmpty ? invitation.hosts : session.welcome.hosts,
                            port: session.welcome.port == 0 ? invitation.port : session.welcome.port, pairedAt: now)
        return (mac, session)
    }

    /// Connects to a Mac this phone has paired with.
    public static func connect(to mac: PairedMac, identity: Curve25519.KeyAgreement.PrivateKey, hello: RemoteHello,
                               endpoints: [NWEndpoint]? = nil) async throws -> RemoteSession {
        guard let macKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: mac.publicKey) else { throw RemoteClientError.wrongMac }
        let frames = try await open(endpoints ?? Self.endpoints(macKey: mac.publicKey, hosts: mac.hosts, port: mac.port))
        return try await handshake(frames, mode: .connect, identity: identity, macKey: macKey, token: nil, hello: hello)
    }

    /// The first endpoint that accepts a connection.
    static func open(_ endpoints: [NWEndpoint]) async throws -> RemoteFrames {
        for endpoint in endpoints {
            try Task.checkCancellation()
            let frames = RemoteFrames(NWConnection(to: endpoint, using: RemoteFrames.parameters()))
            do {
                try await frames.start(timeout: .seconds(4))
                return frames
            } catch {
                frames.cancel()
            }
        }
        throw RemoteClientError.notFound
    }

    static func handshake(_ frames: RemoteFrames, mode: RemoteNoise.Mode, identity: Curve25519.KeyAgreement.PrivateKey,
                          macKey: Curve25519.KeyAgreement.PublicKey, token: Data?, hello: RemoteHello) async throws -> RemoteSession {
        var initiator = RemoteNoise.Initiator(mode: mode, localStatic: identity, remoteStatic: macKey, preSharedKey: token)
        let first = try initiator.writeFirst(payload: try RemoteProtocol.encoder().encode(hello))
        frames.send(first)
        // The Mac answers at once or closes; don't wait on a silent peer.
        let timer = Task {
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { frames.cancel() }
        }
        defer { timer.cancel() }
        let second: Data
        do {
            second = try await frames.receive(maxLength: RemoteProtocol.maxHandshakeFrame)
        } catch {
            frames.cancel()
            throw RemoteClientError.notPaired
        }
        do {
            let (payload, ciphers) = try initiator.readSecond(second)
            let welcome = try RemoteProtocol.decoder().decode(RemoteWelcome.self, from: payload)
            return RemoteSession(welcome: welcome, channel: RemoteChannel(frames: frames, ciphers: ciphers))
        } catch {
            frames.cancel()
            throw RemoteClientError.wrongMac
        }
    }
}

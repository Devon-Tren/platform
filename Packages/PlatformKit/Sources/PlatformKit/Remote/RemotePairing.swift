import CryptoKit
import Foundation

/// What the iPhone remote and the Mac agree on.
public enum RemoteProtocol {
    public static let serviceType = "_platform-remote._tcp"
    public static let version = 1
    /// Handshake messages are a few hundred bytes; anything bigger before the phone is known is refused.
    public static let maxHandshakeFrame = 4 * 1024
    /// A whole ledger or chat fits many times over.
    public static let maxFrame = 32 * 1024 * 1024
    /// How long a pairing code works.
    public static let invitationLifetime: TimeInterval = 10 * 60

    /// The first 8 bytes of the key's SHA-256, as hex: how a Mac or phone is named without saying whose it is.
    public static func fingerprint(_ publicKey: Data) -> String {
        SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The Bonjour name a Mac advertises: its key's fingerprint, so a phone finds the Mac it paired with and the
    /// network learns nothing about whose Mac it is.
    public static func serviceName(forMacKey publicKey: Data) -> String { "Platform-\(fingerprint(publicKey))" }

    public static func encoder() -> JSONEncoder { JSONEncoder() }
    public static func decoder() -> JSONDecoder { JSONDecoder() }
}

/// What the Mac's pairing QR code holds: its public key, a one-time token, and where to find it.
public struct PairingInvitation: Codable, Sendable, Equatable {
    public var macName: String
    /// The Mac's Curve25519 public key.
    public var macKey: Data
    /// 32 random bytes; works once, until `expires`.
    public var token: Data
    /// The Mac's addresses on the local network, tried when Bonjour can't find it.
    public var hosts: [String]
    public var port: UInt16
    public var expires: Date

    public init(macName: String, macKey: Data, token: Data, hosts: [String], port: UInt16, expires: Date) {
        self.macName = macName
        self.macKey = macKey
        self.token = token
        self.hosts = hosts
        self.port = port
        self.expires = expires
    }

    public static let scheme = "platform-remote"

    /// `platform-remote://pair?…`: what the QR code shows and what can be pasted on the phone.
    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "v", value: "\(RemoteProtocol.version)"),
            URLQueryItem(name: "n", value: macName),
            URLQueryItem(name: "k", value: macKey.base64URL),
            URLQueryItem(name: "t", value: token.base64URL),
            URLQueryItem(name: "h", value: hosts.joined(separator: ",")),
            URLQueryItem(name: "p", value: "\(port)"),
            URLQueryItem(name: "x", value: "\(Int(expires.timeIntervalSince1970))"),
        ]
        return components.url!
    }

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == Self.scheme, components.host == "pair" else { return nil }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        guard query["v"] == "\(RemoteProtocol.version)",
              let key = query["k"].flatMap(Data.init(base64URL:)), key.count == 32,
              let token = query["t"].flatMap(Data.init(base64URL:)), token.count == 32,
              let port = query["p"].flatMap(UInt16.init), port > 0,
              let expires = query["x"].flatMap(TimeInterval.init) else { return nil }
        macName = String((query["n"] ?? "Mac").prefix(80))
        macKey = key
        self.token = token
        hosts = (query["h"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }.prefix(8).map { String($0) }
        self.port = port
        self.expires = Date(timeIntervalSince1970: expires)
    }

    /// A pasted link, with whatever space or quotes came with it.
    public init?(text: String) {
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'<>")))
        guard let url = URL(string: trimmed) else { return nil }
        self.init(url: url)
    }

    public func isExpired(now: Date = Date()) -> Bool { now >= expires }
}

/// The Mac a phone has paired with, as the phone remembers it.
public struct PairedMac: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var publicKey: Data
    public var hosts: [String]
    public var port: UInt16
    public var pairedAt: Date

    public init(name: String, publicKey: Data, hosts: [String], port: UInt16, pairedAt: Date) {
        self.name = name
        self.publicKey = publicKey
        self.hosts = hosts
        self.port = port
        self.pairedAt = pairedAt
    }

    public var id: String { RemoteProtocol.fingerprint(publicKey) }
    public var serviceName: String { RemoteProtocol.serviceName(forMacKey: publicKey) }
}

/// A phone the Mac has paired with, as the Mac remembers it.
public struct RemoteDevice: Codable, Sendable, Equatable, Identifiable {
    public var name: String
    public var publicKey: Data
    public var pairedAt: Date
    public var lastSeen: Date?

    public init(name: String, publicKey: Data, pairedAt: Date, lastSeen: Date? = nil) {
        self.name = name
        self.publicKey = publicKey
        self.pairedAt = pairedAt
        self.lastSeen = lastSeen
    }

    public var id: String { RemoteProtocol.fingerprint(publicKey) }
}

/// The phone's payload in the first handshake message.
public struct RemoteHello: Codable, Sendable, Equatable {
    public var deviceName: String
    public var appVersion: String
    public init(deviceName: String, appVersion: String) {
        self.deviceName = deviceName
        self.appVersion = appVersion
    }
}

/// The Mac's payload in the second.
public struct RemoteWelcome: Codable, Sendable, Equatable {
    public var macName: String
    public var appVersion: String
    /// The Mac's current addresses and port, so the phone can update what it remembers.
    public var hosts: [String]
    public var port: UInt16
    public init(macName: String, appVersion: String, hosts: [String], port: UInt16) {
        self.macName = macName
        self.appVersion = appVersion
        self.hosts = hosts
        self.port = port
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL: String) {
        var text = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        self.init(base64Encoded: text)
    }
}

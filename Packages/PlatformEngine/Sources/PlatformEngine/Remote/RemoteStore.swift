import CryptoKit
import Foundation
import PlatformKit

/// What the Mac keeps for the iPhone remote, in `<support>/remote/` (only the user can open the folder):
/// the Mac's own key, the phones it has paired with, and whether the remote is on.
public final class RemoteStore: @unchecked Sendable {   // every file access holds `lock`
    public struct Settings: Codable, Sendable, Equatable {
        /// Off until the user turns it on: nothing listens on the network before then.
        public var enabled = false
        /// The port it listened on last, asked for again so a phone's remembered address stays right.
        public var port: UInt16?
        /// Whether the `platform` command line on this Mac may control Platform (`ControlServer`). Off (nil) until the
        /// user turns it on; independent of the phones' switch.
        public var commandLine: Bool?
        public init() {}
    }

    public let folder: URL
    private let lock = NSLock()

    public init(supportDirectory: URL) {
        folder = supportDirectory.appendingPathComponent("remote", isDirectory: true)
    }

    private var keyURL: URL { folder.appendingPathComponent("mac.key") }
    private var devicesURL: URL { folder.appendingPathComponent("devices.json") }
    private var settingsURL: URL { folder.appendingPathComponent("settings.json") }

    private func makeFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    /// The Mac's own key, made the first time. Readable only by the user; never logged or sent (only its public half is).
    public func identity() throws -> Curve25519.KeyAgreement.PrivateKey {
        try lock.withLock {
            if let data = try? Data(contentsOf: keyURL), let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
                return key
            }
            try makeFolder()
            let key = Curve25519.KeyAgreement.PrivateKey()
            try? FileManager.default.removeItem(at: keyURL)
            // Created with its permissions, so it's never readable by others even for a moment.
            guard FileManager.default.createFile(atPath: keyURL.path, contents: key.rawRepresentation,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return key
        }
    }

    public func devices() -> [RemoteDevice] {
        lock.withLock { readDevices() }
    }

    private func readDevices() -> [RemoteDevice] {
        ((try? AtomicJSON.read([RemoteDevice].self, from: devicesURL)) ?? nil) ?? []
    }

    private func writeDevices(_ devices: [RemoteDevice]) throws {
        try makeFolder()
        try AtomicJSON.write(devices, to: devicesURL)
    }

    /// Adds a phone, replacing one with the same key.
    public func add(_ device: RemoteDevice) throws {
        try lock.withLock {
            var devices = readDevices().filter { $0.id != device.id }
            devices.append(device)
            try writeDevices(devices)
        }
    }

    public func remove(id: String) throws {
        try lock.withLock { try writeDevices(readDevices().filter { $0.id != id }) }
    }

    public func device(publicKey: Data) -> RemoteDevice? {
        let id = RemoteProtocol.fingerprint(publicKey)
        return devices().first { $0.id == id && $0.publicKey == publicKey }
    }

    public func touch(id: String, at date: Date = Date()) {
        lock.withLock {
            var devices = readDevices()
            guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
            devices[index].lastSeen = date
            try? writeDevices(devices)
        }
    }

    public var settings: Settings {
        lock.withLock { ((try? AtomicJSON.read(Settings.self, from: settingsURL)) ?? nil) ?? Settings() }
    }

    public func updateSettings(_ change: (inout Settings) -> Void) throws {
        try lock.withLock {
            var settings = ((try? AtomicJSON.read(Settings.self, from: settingsURL)) ?? nil) ?? Settings()
            change(&settings)
            try makeFolder()
            try AtomicJSON.write(settings, to: settingsURL)
        }
    }
}

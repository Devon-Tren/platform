import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Where the Mac app listens for the `platform` command line: a Unix socket in `<support>/control/`, a folder only the
/// user can open, while Settings › Remote › Command line is on. `ControlServer` (PlatformEngine) is the Mac's end.
/// Each side writes one JSON envelope per line: `CommandEnvelope`s in, `EventEnvelope`s out (the phone's events).
public enum ControlSocket {
    public static let folderName = "control"
    public static let fileName = "platform.sock"
    /// `sockaddr_un.sun_path` holds 104 bytes, the last a NUL.
    public static let maxPathBytes = 103
    /// A command line never needs more in one line; a longer one ends the connection.
    public static let maxLine = 4 * 1024 * 1024

    public static func folder(supportDirectory: URL) -> URL {
        supportDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    public static func path(supportDirectory: URL) -> String {
        folder(supportDirectory: supportDirectory).appendingPathComponent(fileName).path
    }

    /// One envelope as a line. JSON escapes newlines inside strings, so a line is always one envelope.
    public static func line<T: Encodable>(_ value: T) throws -> Data {
        var data = try RemoteProtocol.encoder().encode(value)
        data.append(0x0A)
        return data
    }

    #if canImport(Darwin)
    /// The socket's address. Nil when the path is too long for one.
    public static func address(_ path: String) -> sockaddr_un? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maxPathBytes else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
        }
        return address
    }
    #endif
}

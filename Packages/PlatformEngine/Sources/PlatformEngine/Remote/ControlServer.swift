import Darwin
import Foundation
import PlatformKit

/// The `platform` command line's way in (`ControlSocket`): a Unix socket in `<support>/control/`, off until the user
/// turns it on in Settings › Remote › Command line. What keeps it safe:
/// - only this user's processes get in: the folder is 0700, the socket 0600, and every connection's peer must be this
///   user (`getpeereid`), or it is closed before a byte is read;
/// - code an AI wrote never reaches it: every sandbox Platform runs such code in refuses to connect to the folder
///   (`WorkerTools.sandboxProfile` for checks, setup, `run` and `browse`; `AgentSandbox.profile` for Kimi Code and
///   agents the user added), and Codex's own sandbox allows no local sockets at all;
/// - a connection is an engine client like a paired phone: it may send only `EngineCommand.isCommandLineAllowed` (what a
///   phone may, and opening a repository) and gets only the phone's events (`RemoteEvents.forPhone`).
public actor ControlServer {
    public struct Status: Sendable, Equatable {
        public var listening = false
        public var connections = 0
        public var problem: String?
        public init() {}
    }

    public enum Failure: Error, CustomStringConvertible {
        case pathTooLong(String)
        case inUse
        case notASocket(String)
        case system(String, Int32)

        public var description: String {
            switch self {
            case .pathTooLong(let path): "The socket's path is too long for macOS (\(path.utf8.count) bytes, at most \(ControlSocket.maxPathBytes))."
            case .inUse: "Another copy of Platform is already listening for the command line."
            case .notASocket(let path): "Something that isn't a socket is in the way at \(path)."
            case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))."
            }
        }
    }

    public nonisolated let socketPath: String
    private let folder: URL
    private let engine: Engine
    private var listener: ControlListener?
    private var connections: [UUID: Task<Void, Never>] = [:]
    private var status = Status()
    private var watchers: [UUID: AsyncStream<Status>.Continuation] = [:]

    public init(engine: Engine, supportDirectory: URL) {
        self.engine = engine
        folder = ControlSocket.folder(supportDirectory: supportDirectory)
        socketPath = ControlSocket.path(supportDirectory: supportDirectory)
    }

    public func currentStatus() -> Status { status }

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
        for watcher in watchers.values { watcher.yield(status) }
    }

    public func start() throws {
        guard listener == nil else { return }
        do {
            listener = try ControlListener(folder: folder, path: socketPath) { [weak self] socket in
                Task { await self?.accepted(socket) }
            }
            status.listening = true
            status.problem = nil
            Log.remote.notice("command line listening")
        } catch {
            status.listening = false
            status.problem = "\(error)"
            publish()
            throw error
        }
        publish()
    }

    public func stop() {
        listener?.close()
        listener = nil
        for task in connections.values { task.cancel() }
        connections = [:]
        status.listening = false
        status.connections = 0
        publish()
    }

    private func accepted(_ socket: Int32) {
        guard listener != nil else {
            Darwin.close(socket)
            return
        }
        let connection = ControlConnection(socket)
        let id = UUID()
        let engine = engine
        connections[id] = Task { [weak self] in
            await Self.serve(connection, engine: engine)
            await self?.ended(id)
        }
        status.connections = connections.count
        publish()
    }

    private func ended(_ id: UUID) {
        guard connections.removeValue(forKey: id) != nil else { return }
        status.connections = connections.count
        publish()
    }

    /// One command line's connection: its commands in, the engine's events out, until either side closes.
    static func serve(_ connection: ControlConnection, engine: Engine) async {
        let client = LocalEngineClient(engine: engine)
        let lines = connection.lines()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await receiveCommands(lines, connection: connection, client: client) }
            group.addTask { await sendEvents(connection, events: client.events) }
            await group.next()
            connection.shutdown()
            group.cancelAll()
        }
        connection.shutdown()
    }

    static func receiveCommands(_ lines: AsyncStream<Data>, connection: ControlConnection, client: LocalEngineClient) async {
        for await line in lines {
            if Task.isCancelled { return }
            guard !line.isEmpty else { continue }
            guard let envelope = try? RemoteProtocol.decoder().decode(CommandEnvelope.self, from: line) else {
                try? connection.send(EventEnvelope(sequence: 0, event: .error(
                    message: "Platform didn't understand that command. Update the platform command or Platform.")))
                continue
            }
            if envelope.command.isCommandLineAllowed {
                client.send(envelope)
            } else {
                try? connection.send(EventEnvelope(sequence: 0, event: .commandRejected(
                    commandID: envelope.id, reason: "Only Platform's window can do that.")))
            }
        }
    }

    static func sendEvents(_ connection: ControlConnection, events: AsyncStream<EventEnvelope>) async {
        for await envelope in events {
            if Task.isCancelled { return }
            guard let event = RemoteEvents.forPhone(envelope.event) else { continue }
            do {
                try connection.send(EventEnvelope(sequence: envelope.sequence, timestamp: envelope.timestamp, event: event))
            } catch {
                return
            }
        }
    }
}

/// The listening socket. Accepts on its own queue and hands over only connections from this user.
final class ControlListener: @unchecked Sendable {   // `source` is set once in init; Dispatch serialises its handlers
    private let source: DispatchSourceRead

    init(folder: URL, path: String, accept: @escaping @Sendable (Int32) -> Void) throws {
        guard var address = ControlSocket.address(path) else { throw ControlServer.Failure.pathTooLong(path) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        // A socket an earlier run left behind is removed; one another copy of Platform listens on, or anything else, isn't.
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw ControlServer.Failure.notASocket(path) }
            if Self.answers(&address) { throw ControlServer.Failure.inUse }
            unlink(path)
        }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw ControlServer.Failure.system("socket", errno) }
        // Created inside a folder only the user can open, so it is never reachable by others even before the chmod.
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(socket)
            throw ControlServer.Failure.system("bind", code)
        }
        chmod(path, 0o600)
        guard listen(socket, 16) == 0 else {
            let code = errno
            Darwin.close(socket)
            unlink(path)
            throw ControlServer.Failure.system("listen", code)
        }
        _ = fcntl(socket, F_SETFL, fcntl(socket, F_GETFL) | O_NONBLOCK)
        source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: DispatchQueue(label: "dev.platform.control"))
        source.setEventHandler {
            while true {
                let client = Darwin.accept(socket, nil, nil)
                guard client >= 0 else { return }
                var uid: uid_t = 0
                var gid: gid_t = 0
                guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                    Darwin.close(client)
                    continue
                }
                // An accepted socket inherits the listener's O_NONBLOCK; its reads and writes block (writes with a limit).
                _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
                accept(client)
            }
        }
        source.setCancelHandler {
            Darwin.close(socket)
            unlink(path)
        }
        source.resume()
    }

    func close() { source.cancel() }

    /// Whether something is listening at the address.
    private static func answers(_ address: inout sockaddr_un) -> Bool {
        let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { return false }
        defer { Darwin.close(probe) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }
}

/// One accepted connection. Its reading thread is the only one that closes the socket, after its last read, so a
/// socket number is never used again while anything still holds it; writes and `shutdown` check it is still open.
final class ControlConnection: @unchecked Sendable {   // `closed` and every write hold `lock`
    private let socket: Int32
    private let lock = NSLock()
    private var closed = false

    init(_ socket: Int32) {
        self.socket = socket
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // A command line that stops reading ends its connection instead of holding the engine's events.
        var limit = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
    }

    /// The peer's lines, until it closes, the socket is shut down, or a line passes `ControlSocket.maxLine`. Call once.
    func lines() -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        Thread.detachNewThread { [self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            reading: while true {
                let count = chunk.withUnsafeMutableBytes { read(socket, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk[0..<count])
                while let newline = buffer.firstIndex(of: 0x0A) {
                    continuation.yield(Data(buffer[buffer.startIndex..<newline]))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
                if buffer.count > ControlSocket.maxLine { break reading }
            }
            continuation.finish()
            finish()
        }
        return stream
    }

    func send(_ envelope: EventEnvelope) throws {
        let data = try ControlSocket.line(envelope)
        try lock.withLock {
            guard !closed else { throw ControlServer.Failure.system("write", EBADF) }
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = write(socket, raw.baseAddress! + offset, raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw ControlServer.Failure.system("write", errno)
                    }
                    offset += written
                }
            }
        }
    }

    /// Ends both directions: the reading thread wakes, finishes and closes the socket.
    func shutdown() {
        lock.withLock {
            if !closed { _ = Darwin.shutdown(socket, SHUT_RDWR) }
        }
    }

    private func finish() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            Darwin.close(socket)
        }
    }
}

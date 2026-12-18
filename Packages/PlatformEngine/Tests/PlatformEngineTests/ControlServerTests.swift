import Darwin
import Foundation
import Testing
@testable import PlatformEngine
@testable import PlatformKit

/// The `platform` command line's socket: in a folder only the user can open, only this user's processes, only what a
/// paired phone may do (and opening a repository), and never reachable from the sandboxes code an AI wrote runs in.
@Suite(.timeLimit(.minutes(1)), .serialized)
struct ControlServerTests {
    /// Short on purpose: a socket's path holds at most 103 bytes.
    let base: URL
    let support: URL

    init() throws {
        base = URL(fileURLWithPath: "/private/tmp/pc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        support = base.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    }

    func makeServer(supportDirectory: URL? = nil) async throws -> (ControlServer, Engine) {
        let engine = Engine(supportDirectory: supportDirectory ?? support)
        await engine.openGeneral()
        let server = ControlServer(engine: engine, supportDirectory: supportDirectory ?? support)
        try await server.start()
        return (server, engine)
    }

    @Test func itListensInAFolderOnlyTheUserCanOpenAndCleansUp() async throws {
        let (server, _) = try await makeServer()
        #expect(await server.currentStatus().listening)
        var folder = stat()
        var socket = stat()
        #expect(lstat(ControlSocket.folder(supportDirectory: support).path, &folder) == 0)
        #expect(lstat(server.socketPath, &socket) == 0)
        #expect(folder.st_mode & 0o777 == 0o700)
        #expect(socket.st_mode & S_IFMT == S_IFSOCK && socket.st_mode & 0o777 == 0o600)

        // A second copy of Platform doesn't take the socket from the first.
        await #expect(throws: ControlServer.Failure.self) { try await makeServer() }

        await server.stop()
        #expect(!(await server.currentStatus().listening))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!FileManager.default.fileExists(atPath: server.socketPath))
    }

    @Test func aSocketLeftByAnEarlierRunIsReplacedButNothingElseIs() async throws {
        let path = ControlSocket.path(supportDirectory: support)
        try FileManager.default.createDirectory(at: ControlSocket.folder(supportDirectory: support), withIntermediateDirectories: true)
        let stale = try Probe.listen(at: path)
        Darwin.close(stale)   // the file stays, nothing listens
        let (server, _) = try await makeServer()
        #expect(await server.currentStatus().listening)
        await server.stop()

        try await Task.sleep(for: .milliseconds(200))
        try Data("not a socket".utf8).write(to: URL(fileURLWithPath: path))
        await #expect(throws: ControlServer.Failure.self) { try await makeServer() }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "not a socket")
    }

    @Test func aCommandLineSeesWhatAPhoneSeesAndSendsOnlyWhatItMay() async throws {
        let (server, _) = try await makeServer()
        defer { Task { await server.stop() } }
        let client = try Probe.Client(path: server.socketPath)

        try client.send(.subscribe(afterSequence: 0))
        guard case .snapshot(let snapshot) = try client.next(where: { if case .snapshot = $0 { true } else { false } }) else { return }
        #expect(snapshot.terminals == nil && snapshot.agentSettings == nil && snapshot.config == nil && snapshot.otherWorkspaces == nil)
        #expect(await server.currentStatus().connections == 1)

        for command: EngineCommand in [.runTerminal(command: "echo hi", cwd: nil), .runGit(.push), .refreshGit, .closeRepository] {
            let id = try client.send(command)
            let answer = try client.next { if case .commandRejected(let rejected, _) = $0 { rejected == id } else { false } }
            guard case .commandRejected(_, let reason) = answer else { return }
            #expect(reason == "Only Platform's window can do that.")
        }

        let chat = try client.send(.newChat(folderID: nil))
        _ = try client.next { if case .commandAccepted(let accepted) = $0 { accepted == chat } else { false } }

        try client.sendRaw("{\"not\":\"a command\"}\n")
        _ = try client.next { if case .error = $0 { true } else { false } }
    }

    @Test func aCommandLineMayOpenARepository() async throws {
        let repository = base.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        for arguments in [["init", "-q", "-b", "main"], ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                                                         "commit", "-q", "--allow-empty", "-m", "start"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            git.arguments = arguments
            git.currentDirectoryURL = repository
            try git.run()
            git.waitUntilExit()
            #expect(git.terminationStatus == 0)
        }
        let (server, engine) = try await makeServer()
        defer { Task { await server.stop() } }
        let client = try Probe.Client(path: server.socketPath)
        try client.send(.subscribe(afterSequence: 0))
        _ = try client.next { if case .snapshot = $0 { true } else { false } }
        let path = ProfileAdapter.realPath(repository.path)
        let open = try client.send(.openRepository(path: path))
        let answer = try client.next {
            switch $0 {
            case .commandAccepted(let id), .commandRejected(let id, _): id == open
            default: false
            }
        }
        guard case .commandAccepted = answer else {
            Issue.record("refused: \(answer)")
            return
        }
        #expect(await engine.snapshot().status.repositoryPath.map(ProfileAdapter.realPath) == path)
    }

    @Test func codeAnAIWroteCantReachTheSocket() async throws {
        // A home folder of the test's own, so the sandbox profiles name this server's folder as they would the real one.
        let home = base.appendingPathComponent("h", isDirectory: true)
        let platform = home.appendingPathComponent("Library/Application Support/Platform", isDirectory: true)
        try FileManager.default.createDirectory(at: platform, withIntermediateDirectories: true)
        let worktree = base.appendingPathComponent("wt", isDirectory: true)
        let run = base.appendingPathComponent("run", isDirectory: true)
        for folder in [worktree, run] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let (server, _) = try await makeServer(supportDirectory: platform)
        defer { Task { await server.stop() } }
        // Other local sockets stay reachable, also one elsewhere in Platform's folder: the rule is about this one.
        let elsewhere = platform.appendingPathComponent("other.sock").path
        let other = base.appendingPathComponent("other.sock").path
        let listeners = try [Probe.listen(at: elsewhere), Probe.listen(at: other)]
        defer { listeners.forEach { Darwin.close($0) } }

        #expect(Probe.connects(server.socketPath, profile: nil), "outside any sandbox it answers")
        let profiles = [
            "checks and run": WorkerTools.sandboxProfile(worktree: worktree.path, home: home.path),
            "setup": WorkerTools.sandboxProfile(worktree: worktree.path, home: home.path, internet: true),
            "kimi and added agents": AgentSandbox.profile(home: home.path, runDirectory: run.path, workingDirectory: worktree.path,
                                                         writesWorkingDirectory: true, ownFolders: []),
        ]
        for (name, profile) in profiles {
            #expect(!Probe.connects(server.socketPath, profile: profile), "\(name) reached the command line")
            #expect(Probe.connects(other, profile: profile), "\(name) lost other local sockets")
            #expect(Probe.connects(elsewhere, profile: profile), "\(name) lost sockets elsewhere in Platform's folder")
        }
    }

    @Test func oldRemoteSettingsStillRead() throws {
        let store = RemoteStore(supportDirectory: support)
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try Data(#"{"enabled":true,"port":5001}"#.utf8).write(to: store.folder.appendingPathComponent("settings.json"))
        #expect(store.settings.enabled && store.settings.port == 5001 && store.settings.commandLine == nil)
    }
}

/// Raw sockets for the tests: a listener, a connection probe, and a line client.
enum Probe {
    static func listen(at path: String) throws -> Int32 {
        guard var address = ControlSocket.address(path) else { throw ControlServer.Failure.pathTooLong(path) }
        unlink(path)
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(socket, 4) == 0 else { throw ControlServer.Failure.system("bind", errno) }
        return socket
    }

    /// Whether another process connects to the socket, inside the sandbox profile when there is one. It connects once
    /// and exits (`nc` would wait on a socket that stays open), and is stopped after 10 seconds.
    static func connects(_ path: String, profile: String?) -> Bool {
        let connect = ["/usr/bin/perl", "-MIO::Socket::UNIX", "-e", "exit(IO::Socket::UNIX->new(Peer => $ARGV[0]) ? 0 : 3)", path]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: profile == nil ? connect[0] : "/usr/bin/sandbox-exec")
        process.arguments = (profile.map { ["-p", $0] + connect } ?? Array(connect.dropFirst()))
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        guard (try? process.run()) != nil else { return false }
        guard ended.wait(timeout: .now() + 10) == .success else {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }

    final class Client {
        let socket: Int32
        var buffer = Data()

        init(path: String) throws {
            guard var address = ControlSocket.address(path) else { throw ControlServer.Failure.pathTooLong(path) }
            socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard connected == 0 else { throw ControlServer.Failure.system("connect", errno) }
        }

        deinit { Darwin.close(socket) }

        @discardableResult
        func send(_ command: EngineCommand) throws -> UUID {
            let envelope = CommandEnvelope(command: command)
            try sendRaw(String(decoding: ControlSocket.line(envelope), as: UTF8.self))
            return envelope.id
        }

        func sendRaw(_ text: String) throws {
            let data = Data(text.utf8)
            let written = data.withUnsafeBytes { write(socket, $0.baseAddress, $0.count) }
            guard written == data.count else { throw ControlServer.Failure.system("write", errno) }
        }

        /// The next event that matches, within 20 seconds.
        func next(where match: (EngineEvent) -> Bool) throws -> EngineEvent {
            let deadline = Date().addingTimeInterval(20)
            while Date() < deadline {
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    let envelope = try RemoteProtocol.decoder().decode(EventEnvelope.self, from: line)
                    if match(envelope.event) { return envelope.event }
                }
                var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
                guard poll(&descriptor, 1, 500) > 0 else { continue }
                var chunk = [UInt8](repeating: 0, count: 65_536)
                let count = chunk.withUnsafeMutableBytes { read(socket, $0.baseAddress, $0.count) }
                guard count > 0 else { throw ControlServer.Failure.system("read", errno) }
                buffer.append(contentsOf: chunk[0..<count])
            }
            throw ControlServer.Failure.system("timed out", ETIMEDOUT)
        }
    }
}

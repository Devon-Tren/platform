import Foundation
import Testing
@testable import PlatformEngine

private func sh(
    _ script: String,
    stdin: Data? = nil,
    cwd: String = "/",
    environment: [String: String] = ["PATH": "/usr/bin:/bin"],
    timeout: Duration = .seconds(30)
) -> SpawnRequest {
    SpawnRequest(executable: "/bin/sh", arguments: ["-c", script], cwd: cwd, environment: environment, stdin: stdin, timeout: timeout)
}

/// True once the pid no longer exists. Orphans are reaped by launchd, which takes a moment.
private func waitUntilGone(_ pid: pid_t, within limit: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while ContinuousClock.now < deadline {
        if kill(pid, 0) == -1 && errno == ESRCH { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return false
}

private func firstLines(_ count: Int, of stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
    var lines: [String] = []
    for try await line in stream {
        lines.append(line)
        if lines.count == count { break }
    }
    return lines
}

@Suite(.timeLimit(.minutes(1)))
struct SubprocessTests {

    @Test func reassemblesJSONLSplitAcrossWrites() async throws {
        // Writes are split mid-object and mid-UTF-8 sequence; one line ends in CRLF; one line
        // contains U+2028 (legal unescaped inside a JSON string); the last has no newline.
        let script = #"printf '{"a":'; sleep 0.2; printf '1}\n{"b":"\303'; sleep 0.2; printf '\251"}\r\n{"c":"x\342\200\250y"}\n{"d":4}'"#
        let output = try await Subprocess.run(sh(script))
        #expect(output.stdout == ["{\"a\":1}", "{\"b\":\"\u{E9}\"}", "{\"c\":\"x\u{2028}y\"}", "{\"d\":4}"])
        #expect(output.status == ExitStatus(exitCode: 0, signal: nil))
        for line in output.stdout {
            #expect((try? JSONSerialization.jsonObject(with: Data(line.utf8))) != nil, "not JSON: \(line)")
        }
    }

    @Test func invalidUTF8IsReplacedNotThrown() async throws {
        let output = try await Subprocess.run(sh(#"printf 'a\377b\n'"#))
        #expect(output.stdout == ["a\u{FFFD}b"])
    }

    @Test func separatesStdoutAndStderr() async throws {
        let output = try await Subprocess.run(sh("echo out; echo err 1>&2"))
        #expect(output.stdout == ["out"])
        #expect(output.stderr == ["err"])
    }

    @Test func stdinLargerThanPipeBufferRoundTrips() async throws {
        let lines = (0..<40_000).map { "line-\($0)-0123456789abcdef" }   // ~1.2 MB
        let request = SpawnRequest(
            executable: "/bin/cat", cwd: "/", environment: [:],
            stdin: Data((lines.joined(separator: "\n") + "\n").utf8), timeout: .seconds(30)
        )
        let output = try await Subprocess.run(request)
        #expect(output.stdout.count == lines.count)
        #expect(output.stdout == lines)
        #expect(output.status.isCleanSuccess)
    }

    @Test func childThatIgnoresStdinDoesNotKillOrHangTheHost() async throws {
        let output = try await Subprocess.run(sh("exit 0", stdin: Data(repeating: 0x61, count: 2_000_000)))
        #expect(output.status.isCleanSuccess)
    }

    @Test func usesRequestedCwdAndOnlyTheGivenEnvironment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("platform-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let resolved = try #require(realpath(directory.path, nil))
        defer { free(resolved) }

        let output = try await Subprocess.run(sh(
            #"pwd -P; echo "$FOO"; echo "${HOME-unset}""#,
            cwd: directory.path,
            environment: ["PATH": "/usr/bin:/bin", "FOO": "bar"]
        ))
        #expect(output.stdout == [String(cString: resolved), "bar", "unset"])
    }

    @Test func childLeadsItsOwnSessionAndGroup() async throws {
        let process = try Subprocess.spawn(sh("sleep 5"))
        #expect(getpgid(process.pid) == process.pid)
        #expect(getsid(process.pid) == process.pid)
        #expect(getpgid(process.pid) != getpgrp())
        await process.terminateGroup(grace: .seconds(1))
    }

    @Test func reportsExitCodeAndSignal() async throws {
        let exited = try await Subprocess.run(sh("exit 7"))
        #expect(exited.status == ExitStatus(exitCode: 7, signal: nil))
        let killed = try await Subprocess.run(sh("kill -9 $$"))
        #expect(killed.status == ExitStatus(exitCode: nil, signal: SIGKILL))
        #expect(!killed.status.isCleanSuccess)
    }

    @Test func cancelKillsTheWholeGroup() async throws {
        let process = try Subprocess.spawn(sh("sleep 300 & echo $!; sleep 300 & echo $!; wait"))
        let children = try await firstLines(2, of: process.stdoutLines).compactMap { pid_t($0) }
        try #require(children.count == 2)
        for child in children { #expect(kill(child, 0) == 0) }

        await process.terminateGroup(grace: .seconds(2))
        let status = await process.exitStatus()
        #expect(status.cancelled)
        #expect(!status.timedOut)
        #expect(status.signal == SIGTERM)
        for child in children { #expect(await waitUntilGone(child), "child \(child) survived cancel") }
    }

    @Test func escalatesToSIGKILLWhenSIGTERMIsIgnored() async throws {
        // The ignored disposition is inherited by the background sleep as well.
        let process = try Subprocess.spawn(sh(#"trap "" TERM; sleep 300 & echo $!; wait"#))
        let children = try await firstLines(1, of: process.stdoutLines).compactMap { pid_t($0) }
        try #require(children.count == 1)

        let started = ContinuousClock.now
        await process.terminateGroup(grace: .milliseconds(300))
        let status = await process.exitStatus()
        #expect(status.signal == SIGKILL)
        #expect(status.cancelled)
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(await waitUntilGone(children[0]))
    }

    @Test func timeoutFiresAndKillsTheGroup() async throws {
        let started = ContinuousClock.now
        let process = try Subprocess.spawn(sh("sleep 300 & echo $!; wait", timeout: .milliseconds(500)))
        let children = try await firstLines(1, of: process.stdoutLines).compactMap { pid_t($0) }
        try #require(children.count == 1)

        let status = await process.exitStatus()
        #expect(status.timedOut)
        #expect(!status.cancelled)
        #expect(status.signal == SIGTERM)
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(await waitUntilGone(children[0]))
    }

    @Test func noTimeoutFlagWhenTheProcessFinishesInTime() async throws {
        let output = try await Subprocess.run(sh("exit 0", timeout: .seconds(5)))
        #expect(output.status == ExitStatus(exitCode: 0, signal: nil, timedOut: false, cancelled: false))
    }

    @Test func leaderExitSweepsStragglersSoStreamsReachEOF() async throws {
        // The background sleep keeps the stdout pipe open; without the sweep `run` would hang.
        let output = try await Subprocess.run(sh("sleep 300 & echo $!; exit 0"))
        let child = try #require(output.stdout.first.flatMap { pid_t($0) })
        #expect(output.status.isCleanSuccess)
        #expect(await waitUntilGone(child))
    }

    @Test func terminateAfterExitIsANoOp() async throws {
        let process = try Subprocess.spawn(sh("exit 3"))
        let status = await process.exitStatus()
        await process.terminateGroup()
        #expect(status == ExitStatus(exitCode: 3, signal: nil))
        #expect(await process.exitStatus() == status)
    }

    @Test func rejectsBadRequestsBeforeSpawning() throws {
        #expect(throws: SubprocessError.executableNotAbsolute("sleep")) {
            _ = try Subprocess.spawn(SpawnRequest(executable: "sleep", cwd: "/", environment: [:], timeout: .seconds(1)))
        }
        #expect(throws: SubprocessError.workingDirectoryMissing("/definitely/not/here")) {
            _ = try Subprocess.spawn(SpawnRequest(executable: "/bin/sh", cwd: "/definitely/not/here", environment: [:], timeout: .seconds(1)))
        }
        #expect(throws: SubprocessError.spawnFailed(executable: "/definitely/not/a/binary", errno: ENOENT)) {
            _ = try Subprocess.spawn(SpawnRequest(executable: "/definitely/not/a/binary", cwd: "/", environment: [:], timeout: .seconds(1)))
        }
        #expect(throws: SubprocessError.invalidEnvironmentKey("A=B")) {
            _ = try Subprocess.spawn(SpawnRequest(executable: "/bin/sh", cwd: "/", environment: ["A=B": "1"], timeout: .seconds(1)))
        }
    }
}

import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

@Suite struct TerminalTextTests {
    @Test func outputIsCleanedOfColourAndRedraws() {
        #expect(TerminalText.clean("\u{1B}[32m✓\u{1B}[0m built in 1.2s") == "✓ built in 1.2s")
        #expect(TerminalText.clean("progress 10%\rprogress 100%") == "progress 100%")
        #expect(TerminalText.clean("\u{1B}]0;title\u{07}ready") == "ready")
    }

    @Test func localAddressesAreFoundAndOnlyThoseAreCheckable() {
        #expect(TerminalText.localURLs(in: "  ➜  Local:   http://localhost:5173/") == ["http://localhost:5173/"])
        #expect(TerminalText.localURLs(in: "Listening on http://0.0.0.0:3000.") == ["http://localhost:3000"])
        #expect(TerminalText.localURLs(in: "see https://example.com/docs") == [])
        #expect(TerminalText.isLocal("http://127.0.0.1:8000/"))
        #expect(TerminalText.isLocal("http://app.localhost:8080"))
        #expect(!TerminalText.isLocal("https://example.com"))
        #expect(!TerminalText.isLocal("file:///etc/passwd"))
    }

    @Test func errorLinesAreCounted() {
        #expect(TerminalText.isErrorLine("error: cannot find 'x' in scope"))
        #expect(TerminalText.isErrorLine("Error: listen EADDRINUSE: address already in use :::3000"))
        #expect(!TerminalText.isErrorLine("Found 0 errors."))
        #expect(!TerminalText.isErrorLine("compiled successfully"))
    }

    @Test func suggestionsComeFromTheRepository() {
        let files: [String: String] = [
            "/r/package.json": #"{"scripts":{"build":"vite build","dev":"vite","lint":"eslint ."}}"#,
            "/r/pnpm-lock.yaml": "",
            "/r/Makefile": "",
        ]
        let suggestions = TerminalText.suggestions(root: "/r", fileExists: { files[$0] != nil },
                                                   read: { files[$0].map { Data($0.utf8) } })
        #expect(suggestions == ["pnpm dev", "pnpm build", "pnpm lint", "make"])
    }

    @Test func commandAsksAreReadFromReplies() {
        let reply = """
        The failing case is in the parser.

        Running the suite will confirm it:
        ```platform-run
        swift test --filter ParserTests
        ```

        ```platform-run
        swift test --filter ParserTests
        ```
        ```swift
        let x = 1
        ```
        """
        let asks = CommandAsk.parse(reply)
        #expect(asks == [CommandAsk(command: "swift test --filter ParserTests", reason: "Running the suite will confirm it:")])
        let many = (1...5).map { "```platform-run\necho \($0)\n```" }.joined(separator: "\n")
        #expect(CommandAsk.parse(many).map(\.command) == ["echo 1", "echo 2", "echo 3"])
    }

    @Test func configuredCommandsReadAsShellLines() {
        let plain = CommandSpec(id: "test", executable: "/usr/bin/swift", arguments: ["test", "--package-path", "Packages/Kit"], timeoutSeconds: 60)
        #expect(Engine.shellText(plain) == "swift test --package-path Packages/Kit")
        let shell = CommandSpec(id: "lint", executable: "/bin/zsh", arguments: ["-lc", "npm run lint && echo ok"], timeoutSeconds: 60)
        #expect(Engine.shellText(shell) == "npm run lint && echo ok")
        #expect(Engine.quoted("it's") == #"'it'\''s'"#)
    }

    @Test func resultsTellTheAIWhatHappened() {
        var session = TerminalSession(command: "npm test", cwd: "/r", startedAt: Date(timeIntervalSinceNow: -12))
        session.state = .failed
        session.exitCode = 1
        session.finishedAt = Date()
        session.errorCount = 2
        let report = Engine.resultReport(session, tail: ["FAIL src/a.test.ts", "Error: expected 3"])
        #expect(report.contains("$ npm test"))
        #expect(report.contains("exit 1"))
        #expect(report.contains("Error: expected 3"))
        let note = Engine.resultNote(session, tail: ["FAIL src/a.test.ts"])
        #expect(note.hasPrefix("**Ran** `npm test` — failed after"))
    }
}

@Suite(.serialized) struct TerminalManagerTests {
    let environment: [String: String] = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]

    private func manager() -> TerminalManager { TerminalManager { _ in } }

    @Test func aCommandRunsToItsExitStatus() async throws {
        let terminals = manager()
        let started = try await terminals.start(command: "echo hello; echo 'error: boom' >&2; exit 3", cwd: NSTemporaryDirectory(),
                                                environment: environment)
        let session = try #require(await terminals.settle(started.id, timeout: .seconds(20)))
        #expect(session.state == .failed)
        #expect(session.exitCode == 3)
        #expect(session.errorCount == 1)
        let output = await terminals.output(started.id)
        #expect(output.contains("hello"))
        #expect(output.contains("error: boom"))
        let numbered = await terminals.numberedOutput(started.id)
        #expect(numbered.firstLine == 0)
        #expect(numbered.lines.count == 2)
    }

    @Test func stopEndsTheWholeCommand() async throws {
        let terminals = manager()
        let started = try await terminals.start(command: "sleep 30 & sleep 30; wait", cwd: NSTemporaryDirectory(), environment: environment)
        try await Task.sleep(for: .milliseconds(300))
        await terminals.stop(started.id)
        for _ in 0..<60 where await terminals.session(started.id)?.isRunning == true { try await Task.sleep(for: .milliseconds(100)) }
        #expect(await terminals.session(started.id)?.state == .stopped)
        await terminals.remove(started.id)
        #expect(await terminals.list.isEmpty)
    }

    @Test func aServerIsFoundAndChecked() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("<html><head><title>Hello Platform</title></head></html>".utf8).write(to: folder.appendingPathComponent("index.html"))
        let port = Int.random(in: 20_000..<60_000)
        let terminals = manager()
        let started = try await terminals.start(command: "/usr/bin/python3 -u -m http.server \(port) --bind 127.0.0.1",
                                                cwd: folder.path, environment: environment)
        defer { Task { await terminals.stopAll() } }
        let session = try #require(await terminals.settle(started.id, timeout: .seconds(30)))
        let url = try #require(session.urls.first)
        #expect(url.contains("127.0.0.1:\(port)"))
        let check = await URLChecker.check(url)
        #expect(check.passed)
        #expect(check.statusCode == 200)
        #expect(check.title == "Hello Platform")
        await terminals.stopAll()
        let refused = await URLChecker.check("https://example.com")
        #expect(!refused.passed)
        #expect(refused.error?.contains("Only local addresses") == true)
    }
}

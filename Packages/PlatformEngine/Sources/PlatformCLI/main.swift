import Darwin
import Foundation
import PlatformKit

// `platform`: tells the Platform app on this Mac what to do, through its command-line socket (`ControlSocket`; on only
// while Settings › Remote › Command line is). It can do what a paired iPhone can, and open a repository: nothing runs
// until a plan is approved, and pushing, git, terminals and settings stay in Platform's window.

let usage = """
Usage: platform <command> [options]

  status                 What Platform has open, the plan waiting for approval and the running plan's tasks
  open <folder>          Open a git repository in Platform
  ask <message>          Send a message to the chat and print the reply
  plan <request>         Ask for a plan and print it (nothing runs until it is approved)
  approve [--hold]       Approve the proposed plan and merge each task as it passes, like the app's
                         "Approve and run all" (--hold: wait for you to merge each one)
  reject                 Reject the proposed plan
  merge <T#>             Merge a task that is ready
  retry <T#>             Retry a task that stopped
  cancel <T#>            Cancel a task
  stop                   Stop the running plan
  watch [--seconds N]    Print what happens, until Ctrl-C or N seconds
        [--merge]        Also merge each task Platform would merge by itself if the plan merged as it
                         goes: checks passed, an AI approved the review, what it builds on merged.
                         Stops when the plan is no longer running.

Options for ask and plan:
  --new-chat             Start a new chat first
  --wait N               Seconds to wait for the answer (default 1800)
  --no-wait              Send it and return at once

PLATFORM_SUPPORT_DIR picks a Platform started with the same variable.
"""

struct Failure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

/// The connection to Platform: command lines out, event lines in.
final class Connection {
    private let socket: Int32
    private var buffer = Data()

    init(path: String) throws {
        let notListening = Failure("Platform isn't listening for the command line. Open Platform and turn on Settings › Remote › Command line.")
        guard var address = ControlSocket.address(path) else { throw Failure("The socket's path is too long: \(path)") }
        socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Failure("Couldn't make a socket: \(String(cString: strerror(errno)))") }
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(socket)
            if code == ENOENT || code == ECONNREFUSED { throw notListening }
            throw Failure("Couldn't reach Platform: \(String(cString: strerror(code)))")
        }
    }

    deinit { Darwin.close(socket) }

    @discardableResult
    func send(_ command: EngineCommand) throws -> UUID {
        let envelope = CommandEnvelope(command: command)
        let data = try ControlSocket.line(envelope)
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(socket, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Failure("Platform closed the connection.")
                }
                offset += written
            }
        }
        return envelope.id
    }

    /// The next event Platform sends, or nil once `deadline` passes. Events this command doesn't know are skipped.
    func next(until deadline: Date) throws -> EventEnvelope? {
        while true {
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if let envelope = try? RemoteProtocol.decoder().decode(EventEnvelope.self, from: line) { return envelope }
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining, 1) * 1000))
            if ready < 0, errno != EINTR { throw Failure("Lost the connection to Platform.") }
            guard ready > 0 else { continue }
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            let count = chunk.withUnsafeMutableBytes { read(socket, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure("Platform closed the connection (did it quit, or was the command line turned off?).") }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}

/// Platform's board as the phone sees it, kept up to date from the connection.
final class Session {
    let connection: Connection
    var board = RemoteBoard()
    /// Answers to the commands this session sent, by command ID: nil accepted, otherwise the reason it was refused.
    var answers: [UUID: String?] = [:]
    /// Messages worth showing (errors, refusals, attention notes) since they were last printed.
    var notes: [String] = []

    init() throws {
        let support = ProcessInfo.processInfo.environment["PLATFORM_SUPPORT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Platform", isDirectory: true)
        connection = try Connection(path: ControlSocket.path(supportDirectory: support))
        try connection.send(.subscribe(afterSequence: 0))
        try pump(for: 20) { $0.board.hasSnapshot }
        guard board.hasSnapshot else { throw Failure("Platform didn't answer.") }
    }

    /// Applies events until `done` says so or `seconds` pass. Returns whether `done` was met.
    @discardableResult
    func pump(for seconds: TimeInterval, onEvent: (EngineEvent) -> Void = { _ in }, until done: (Session) -> Bool) throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        if board.hasSnapshot, done(self) { return true }
        while let envelope = try connection.next(until: deadline) {
            switch envelope.event {
            case .commandAccepted(let id): answers[id] = .some(nil)
            case .commandRejected(let id, let reason): answers[id] = .some(reason)
            default: break
            }
            if let note = board.apply(envelope) { notes.append(note) }
            onEvent(envelope.event)
            if done(self) { return true }
        }
        return false
    }

    /// Sends a command and waits for Platform to take it. Throws its reason when Platform refuses it.
    func run(_ command: EngineCommand, seconds: TimeInterval = 120) throws {
        let id = try connection.send(command)
        guard try pump(for: seconds, until: { $0.answers[id] != nil }) else { throw Failure("Platform didn't answer in time.") }
        if case .some(.some(let reason)) = answers[id] { throw Failure(reason) }
    }

    func printNotes() {
        for note in notes { FileHandle.standardError.write(Data("Platform: \(note)\n".utf8)) }
        notes = []
    }

    func task(_ label: String) throws -> AgentTask {
        let wanted = label.uppercased()
        guard let task = board.activeTasks.first(where: { $0.definition.id.uppercased() == wanted }) else {
            let known = board.activeTasks.map(\.definition.id).joined(separator: ", ")
            throw Failure("No task \(label) in the current plan\(known.isEmpty ? "" : " (it has \(known))").")
        }
        return task
    }
}

// MARK: Printing

func describe(_ plan: ProposedPlan) -> String {
    var lines = ["Plan waiting for approval: \(plan.plan.goal)"]
    for task in plan.plan.tasks {
        lines.append("  \(task.id)  \(task.title)  (\(task.agent.displayName))")
        for criterion in task.acceptanceCriteria { lines.append("        ✓ \(criterion)") }
    }
    return lines.joined(separator: "\n")
}

func describe(_ board: RemoteBoard) -> String {
    var lines: [String] = []
    let status = board.status
    if let path = status.repositoryPath {
        lines.append("Repository: \(path)\(status.currentBranch.map { " (\($0))" } ?? "")")
    } else {
        lines.append("No repository open.")
    }
    for problem in status.repositoryProblems { lines.append("  ! \(problem)") }
    if status.chatRunning { lines.append("Replying\(status.replyingProvider.map { ": \($0.displayName)" } ?? "")…") }
    if status.plannerRunning { lines.append("Planning…") }
    if let activity = status.activity, !activity.isEmpty { lines.append("Now: \(activity)") }
    if let proposed = board.proposedPlan { lines.append(describe(proposed)) }
    if let plan = board.activePlan, board.ledger?.activePlanID == plan.id {
        let tasks = board.activeTasks
        let merged = tasks.filter { $0.status == .merged }.count
        lines.append("Running plan: \(plan.plan.goal) (\(merged) of \(tasks.count) merged)")
        for task in tasks {
            var line = "  \(task.definition.id)  [\(task.status.label)]  \(task.definition.title)"
            if task.status == .failed, let reason = task.failureReason { line += " — \(reason)" }
            lines.append(line)
        }
        let waiting = board.waitingTasks
        if !waiting.isEmpty {
            lines.append("Needs you: " + waiting.map { "\($0.definition.id) \($0.status == .failed ? "stopped" : "is ready to merge")" }.joined(separator: ", "))
        }
    } else if board.proposedPlan == nil {
        lines.append("No plan running.")
    }
    return lines.joined(separator: "\n")
}

extension AgentProvider {
    var displayName: String {
        switch rawValue {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "kimi": "Kimi Code"
        default: rawValue
        }
    }
}

// MARK: Commands

func option(_ name: String, in arguments: inout [String]) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func value(_ name: String, in arguments: inout [String]) throws -> String? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    guard index + 1 < arguments.count else { throw Failure("\(name) needs a value.") }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

/// Sends a chat message or a plan request and waits for what comes back.
func converse(_ text: String, planning: Bool, newChat: Bool, wait: TimeInterval?) throws {
    let session = try Session()
    if newChat { try session.run(.newChat(folderID: nil)) }
    let before = Set(session.board.chat.map(\.id))
    let previousPlan = session.board.proposedPlan?.id
    try session.run(planning ? .generatePlan(text: text) : .sendMessage(text: text))
    guard let wait else {
        print(planning ? "Asked Platform for a plan." : "Sent.")
        return
    }
    var sawWork = false
    let finished = try session.pump(for: wait) { session in
        let status = session.board.status
        if status.chatRunning || status.plannerRunning { sawWork = true }
        let busy = status.chatRunning || status.plannerRunning
        if planning, let plan = session.board.proposedPlan, plan.id != previousPlan { return true }
        let replied = session.board.chat.contains { !before.contains($0.id) && $0.role != .user }
        return !busy && (replied || sawWork)
    }
    session.printNotes()
    for message in session.board.chat where !before.contains(message.id) && message.role != .user {
        let who = message.provider?.displayName ?? (message.role == .system ? "Platform" : "Reply")
        print("\(who):\n\(message.text)\n")
    }
    if let plan = session.board.proposedPlan, plan.id != previousPlan {
        print(describe(plan))
        print("\nApprove it with: platform approve")
    }
    if !finished { throw Failure("Still working after \(Int(wait)) seconds; check again with: platform status") }
}

/// The tasks Platform would merge by itself if the plan merged as it goes (`Engine.mergesWhenReady`): ready, their
/// checks passed, an AI approved the review, and nothing they build on in this plan is still unmerged. A change no AI
/// reviewed, or one whose review still asks for changes, waits for you.
func mergeable(_ board: RemoteBoard) -> [AgentTask] {
    let tasks = board.activeTasks
    let unmerged = Set(tasks.filter { $0.status != .merged }.map(\.definition.id))
    return tasks.filter { task in
        task.status == .readyToMerge && task.verification?.passed == true && task.review?.verdict == .approve
            && (task.definition.dependsOn ?? []).allSatisfy { !unmerged.contains($0) }
    }
}

func main() throws -> Int32 {
    var arguments = Array(CommandLine.arguments.dropFirst())
    guard let command = arguments.first else {
        print(usage)
        return 2
    }
    arguments.removeFirst()
    switch command {
    case "status":
        let session = try Session()
        try session.pump(for: 0.5) { _ in false }
        print(describe(session.board))
    case "open":
        guard let folder = arguments.first else { throw Failure("Which folder? platform open <folder>") }
        let path = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        let session = try Session()
        try session.run(.openRepository(path: path))
        try session.pump(for: 1) { _ in false }
        session.printNotes()
        print(describe(session.board))
    case "ask", "plan":
        let newChat = option("--new-chat", in: &arguments)
        let noWait = option("--no-wait", in: &arguments)
        let wait = try value("--wait", in: &arguments).map { seconds -> TimeInterval in
            guard let number = TimeInterval(seconds), number > 0 else { throw Failure("--wait needs a number of seconds.") }
            return number
        } ?? 1800
        let text = arguments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure("What should it say? platform \(command) \"…\"") }
        try converse(text, planning: command == "plan", newChat: newChat, wait: noWait ? nil : wait)
    case "approve":
        let hold = option("--hold", in: &arguments)
        let session = try Session()
        guard let plan = session.board.proposedPlan else { throw Failure("No plan is waiting for approval.") }
        try session.run(.approvePlan(planID: plan.id, mergeWhenReady: !hold))
        print("Approved: \(plan.plan.goal) (\(plan.plan.tasks.count) task\(plan.plan.tasks.count == 1 ? "" : "s"))")
    case "reject":
        let session = try Session()
        guard let plan = session.board.proposedPlan else { throw Failure("No plan is waiting for approval.") }
        try session.run(.rejectPlan(planID: plan.id))
        print("Rejected: \(plan.plan.goal)")
    case "merge", "retry", "cancel":
        guard let label = arguments.first else { throw Failure("Which task? platform \(command) T1") }
        let session = try Session()
        let task = try session.task(label)
        switch command {
        case "merge": try session.run(.mergeTask(taskID: task.id), seconds: 900)
        case "retry": try session.run(.retryTask(taskID: task.id))
        default: try session.run(.cancelTask(taskID: task.id))
        }
        session.printNotes()
        print("\(command.capitalized): \(task.definition.id) \(task.definition.title)")
    case "stop":
        let session = try Session()
        guard let id = session.board.ledger?.activePlanID else { throw Failure("No plan is running.") }
        try session.run(.abortPlan(planID: id))
        print("Stopped the plan.")
    case "watch":
        let merge = option("--merge", in: &arguments)
        let seconds = try value("--seconds", in: &arguments).flatMap(TimeInterval.init) ?? .infinity
        let session = try Session()
        print(describe(session.board))
        var statuses = Dictionary(uniqueKeysWithValues: session.board.activeTasks.map { ($0.id, $0.status) })
        var activity = session.board.status.activity
        let deadline = Date().addingTimeInterval(seconds.isFinite ? seconds : 365 * 24 * 3600)
        let show: (EngineEvent) -> Void = { event in
            session.printNotes()
            switch event {
            case .chatMessage(let message) where message.role != .user:
                print("\(message.provider?.displayName ?? "Platform"): \(message.text)")
            case .planProposed(let plan?):
                print(describe(plan))
            case .ledgerUpdated:
                for task in session.board.activeTasks where statuses[task.id] != task.status {
                    statuses[task.id] = task.status
                    print("\(task.definition.id) \(task.status.label): \(task.definition.title)")
                }
            case .statusUpdated(let status) where status.activity != activity:
                activity = status.activity
                if let activity, !activity.isEmpty { print("… \(activity)") }
            default:
                break
            }
            fflush(stdout)
        }
        guard merge else {
            _ = try session.pump(for: deadline.timeIntervalSinceNow, onEvent: show, until: { _ in false })
            break
        }
        guard let planID = session.board.ledger?.activePlanID else { throw Failure("No plan is running.") }
        // A merge Platform refused (it conflicts, or its replay failed its checks) is tried again only once the task
        // has changed, so a refusal never repeats in a loop.
        var refused: [UUID: TaskStatus] = [:]
        func next() -> AgentTask? {
            mergeable(session.board).first { refused[$0.id] == nil }
        }
        while Date() < deadline {
            for task in session.board.activeTasks where refused[task.id] != nil && refused[task.id] != task.status { refused[task.id] = nil }
            if session.board.ledger?.activePlanID != planID {
                print("The plan is no longer running.")
                break
            }
            if let task = next() {
                print("Merging \(task.definition.id): \(task.definition.title)")
                do {
                    try session.run(.mergeTask(taskID: task.id), seconds: 1800)
                } catch {
                    print("\(task.definition.id) didn't merge: \(error)")
                    refused[task.id] = .readyToMerge
                }
                session.printNotes()
                fflush(stdout)
                continue
            }
            _ = try session.pump(for: min(deadline.timeIntervalSinceNow, 300), onEvent: show, until: { session in
                session.board.ledger?.activePlanID != planID || next() != nil
            })
        }
    case "help", "-h", "--help":
        print(usage)
    default:
        FileHandle.standardError.write(Data("Unknown command: \(command)\n\n\(usage)\n".utf8))
        return 2
    }
    return 0
}

do {
    exit(try main())
} catch {
    FileHandle.standardError.write(Data("platform: \(error)\n".utf8))
    exit(1)
}

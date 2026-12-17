import Foundation

/// Which engine events the phone gets, and in what shape.
public enum RemoteEvents {
    /// The phone's view of an event: the board, chat and tasks; never terminals, imports, the user's agent settings or
    /// every agent stream event (its activity line comes with the status). `nil` for an event the phone doesn't get.
    public static func forPhone(_ event: EngineEvent) -> EngineEvent? {
        switch event {
        case .snapshot(var snapshot):
            snapshot.terminals = nil
            snapshot.agentSettings = nil
            snapshot.otherWorkspaces = nil
            snapshot.config = nil
            return .snapshot(snapshot)
        case .commandAccepted, .commandRejected, .chatMessage, .chatCleared, .chatReplaced, .workspaceUpdated, .chatDelta,
             .planProposed, .ledgerUpdated, .statusUpdated, .verificationProgress, .diff, .attention, .error:
            return event
        case .configUpdated, .gitOverview, .gitActionFinished, .agentEvent, .logs, .importableProjects, .chatExportScanned,
             .gitHubUpdated, .gitHubCloned, .projectImported, .terminalsUpdated, .artifacts, .terminalOutput, .files, .fileSearch:
            return nil
        }
    }

    /// Events where only the newest matters: a phone that falls behind gets the latest ledger or status, not every
    /// one in between.
    public static func supersedes(_ newer: EngineEvent, _ older: EngineEvent) -> Bool {
        switch (newer, older) {
        case (.ledgerUpdated, .ledgerUpdated), (.statusUpdated, .statusUpdated), (.workspaceUpdated, .workspaceUpdated),
             (.planProposed, .planProposed):
            true
        default:
            false
        }
    }
}

/// The phone's copy of what the Mac shows: applied from the engine's events, like the Mac app's own model.
public struct RemoteBoard: Sendable {
    public var ledger: Ledger?
    public var status = EngineStatus()
    /// Messages of the active chat.
    public var chat: [ChatMessage] = []
    public var proposedPlan: ProposedPlan?
    public var workspace: ChatWorkspace?
    /// Text an AI is writing right now, by run.
    public var streaming: [UUID: String] = [:]
    /// The newest event seen, to pick up from after reconnecting.
    public var lastSequence: UInt64 = 0
    public var hasSnapshot = false

    public init() {}

    /// Applies one event. Returns a message worth showing the user (a refused command, an error, an attention note).
    @discardableResult
    public mutating func apply(_ envelope: EventEnvelope) -> String? {
        if envelope.sequence > 0 { lastSequence = max(lastSequence, envelope.sequence) }
        switch envelope.event {
        case .snapshot(let snapshot):
            ledger = snapshot.ledger
            status = snapshot.status
            chat = snapshot.chat
            proposedPlan = snapshot.proposedPlan
            workspace = snapshot.workspace
            streaming = [:]
            hasSnapshot = true
            lastSequence = envelope.sequence
        case .chatMessage(let message):
            if let index = chat.firstIndex(where: { $0.id == message.id }) { chat[index] = message } else { chat.append(message) }
            if message.role == .assistant { streaming = [:] }
        case .chatCleared:
            chat = []
            streaming = [:]
        case .chatReplaced(_, let messages):
            chat = messages
            streaming = [:]
        case .workspaceUpdated(let updated):
            workspace = updated
        case .chatDelta(let runID, let text):
            streaming[runID, default: ""] += text
        case .planProposed(let plan):
            proposedPlan = plan
        case .ledgerUpdated(_, let updated):
            ledger = updated
        case .statusUpdated(let updated):
            if !updated.chatRunning && !updated.plannerRunning { streaming = [:] }
            status = updated
        case .commandRejected(_, let reason):
            return reason
        case .error(let message):
            return message
        case .attention(let title, let body):
            return body.isEmpty ? title : "\(title): \(body)"
        default:
            break
        }
        return nil
    }

    /// The plan that is running (or last ran) and its tasks, in order.
    public var activePlan: ApprovedPlan? {
        guard let ledger else { return nil }
        if let id = ledger.activePlanID { return ledger.plans.first { $0.id == id } }
        return ledger.plans.last
    }

    public var activeTasks: [AgentTask] {
        guard let ledger, let plan = activePlan else { return [] }
        return ledger.tasks.filter { $0.planID == plan.id }
    }

    /// Tasks that wait for the user: ready to merge but not merging by themselves, or failed.
    public var waitingTasks: [AgentTask] {
        activeTasks.filter { $0.status == .readyToMerge || $0.status == .failed }
    }

    /// What an AI is writing right now, if anything.
    public var streamingText: String? {
        let text = streaming.values.joined(separator: "\n")
        return text.isEmpty ? nil : text
    }
}

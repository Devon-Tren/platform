import Foundation

// MARK: - Agents

/// Identifies a coding-agent CLI. Open on purpose (SPEC §3.1 had a closed claude/codex enum):
/// Platform ships adapters for some IDs, and the user can connect more.
public struct AgentProvider: RawRepresentable, Codable, Sendable, Hashable, Comparable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static let claude = AgentProvider("claude")
    public static let codex = AgentProvider("codex")
    public static let kimi = AgentProvider("kimi")

    public var description: String { rawValue }
    public static func < (a: AgentProvider, b: AgentProvider) -> Bool { a.rawValue < b.rawValue }

    public var displayName: String {
        switch rawValue {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "kimi": "Kimi Code"
        default: rawValue
        }
    }
}

public enum AgentRole: String, Codable, Sendable { case planner, worker, chat, reviewer }

public struct ModelSelection: Codable, Sendable, Hashable {
    public var provider: AgentProvider
    public var model: String?          // nil = CLI default
    /// Thinking effort ("low" … "max"/"ultra"); nil = the CLI's own default.
    public var effort: String?
    public init(provider: AgentProvider, model: String? = nil, effort: String? = nil) {
        self.provider = provider
        self.model = model
        self.effort = effort
    }
}

/// What the engine knows about one agent CLI on this Mac.
public struct AgentHealth: Codable, Sendable, Hashable, Identifiable {
    public var provider: AgentProvider
    public var displayName: String
    public var executablePath: String?
    public var version: String?
    /// One of the CLIs Platform has a built-in adapter for that runs in its own sandbox and gets Platform's host scripts
    /// (`check`, `run`, `look`): Claude Code and Codex. Others run inside Platform's sandbox instead (see `leads`).
    public var hasAdapter: Bool
    /// It can answer and be consulted in chats (read-only).
    public var canChat: Bool
    /// It can be given tasks: a built-in adapter, or one Platform runs in a sandbox that writes only the task's worktree
    /// (Kimi Code, agents you add).
    public var canWrite: Bool
    /// It can plan and review: a built-in adapter, or one Platform runs in a sandbox that writes nothing of the
    /// repository in those roles (Kimi Code, agents you add), so it reads the code and answers, never changes it.
    public var leads: Bool
    /// Installed, new enough, and can run at least in chats. Tasks also need `canWrite`; plans and reviews `leads`.
    public var available: Bool
    public var problem: String?
    /// Models this CLI offers, best first. Empty when Platform cannot list them.
    public var models: [ModelOption]
    /// The model the CLI uses when none is given, when Platform can tell.
    public var defaultModel: String?
    /// Thinking-effort levels the CLI accepts, lowest first. Empty when it has no such setting.
    public var efforts: [String]
    /// The effort the CLI uses when none is given, when Platform can tell.
    public var defaultEffort: String?
    /// How Platform finds it: a command name looked up in your shell, or an absolute path.
    public var command: String?
    /// One of the agents Platform knows without being told (Claude Code, Codex, Kimi Code).
    public var isBuiltIn: Bool
    public var id: String { provider.rawValue }

    public init(provider: AgentProvider, displayName: String, executablePath: String? = nil, version: String? = nil,
                hasAdapter: Bool, canChat: Bool? = nil, canWrite: Bool? = nil, leads: Bool? = nil, available: Bool, problem: String? = nil, models: [ModelOption] = [],
                defaultModel: String? = nil, efforts: [String] = [], defaultEffort: String? = nil, command: String? = nil, isBuiltIn: Bool = false) {
        self.provider = provider
        self.displayName = displayName
        self.executablePath = executablePath
        self.version = version
        self.hasAdapter = hasAdapter
        self.canChat = canChat ?? hasAdapter
        self.canWrite = canWrite ?? hasAdapter
        self.leads = leads ?? hasAdapter
        self.available = available
        self.problem = problem
        self.models = models
        self.defaultModel = defaultModel
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.command = command
        self.isBuiltIn = isBuiltIn
    }

    /// Can plan, review and run tasks right now.
    public var canWork: Bool { available && leads && canWrite }
    /// Can plan, review and be consulted right now.
    public var canLead: Bool { available && leads }
    /// Can be given a task right now (perhaps only that: see `canWrite`).
    public var takesTasks: Bool { available && canWrite }

    /// Effort levels a model accepts: its own list when the CLI reports one, else the CLI's.
    public func efforts(for model: String?) -> [String] {
        let id = model ?? defaultModel
        return models.first { $0.id == id }?.efforts ?? efforts
    }

    private enum CodingKeys: String, CodingKey {
        case provider, displayName, executablePath, version, hasAdapter, canChat, canWrite, leads, available, problem, models, defaultModel, efforts,
             defaultEffort, command, isBuiltIn
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(AgentProvider.self, forKey: .provider)
        displayName = try c.decode(String.self, forKey: .displayName)
        executablePath = try c.decodeIfPresent(String.self, forKey: .executablePath)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        hasAdapter = try c.decode(Bool.self, forKey: .hasAdapter)
        canChat = try c.decodeIfPresent(Bool.self, forKey: .canChat) ?? hasAdapter
        canWrite = try c.decodeIfPresent(Bool.self, forKey: .canWrite) ?? hasAdapter
        leads = try c.decodeIfPresent(Bool.self, forKey: .leads) ?? hasAdapter
        available = try c.decode(Bool.self, forKey: .available)
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
        models = try c.decodeIfPresent([ModelOption].self, forKey: .models) ?? []
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        efforts = try c.decodeIfPresent([String].self, forKey: .efforts) ?? []
        defaultEffort = try c.decodeIfPresent(String.self, forKey: .defaultEffort)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
    }
}

// MARK: - Plans and tasks

public enum TaskStatus: String, Codable, Sendable, CaseIterable {
    case queued, running, verifying, failed
    case readyToMerge = "ready-to-merge"
    case merged

    public var isActive: Bool { self == .running || self == .verifying }

    public var label: String {
        switch self {
        case .queued: "Queued"
        case .running: "Running"
        case .verifying: "Verifying"
        case .failed: "Failed"
        case .readyToMerge: "Ready to merge"
        case .merged: "Merged"
        }
    }
}

public struct TaskDefinition: Codable, Sendable, Hashable {
    public var id: String              // "T1", "T2", …
    public var title: String
    public var description: String
    public var agent: AgentProvider
    public var acceptanceCriteria: [String]
    /// What sort of work this is; routing picks the AI for it. Nil in plans from older versions.
    public var kind: WorkKind?
    /// Earlier tasks whose merged work this one needs. A stuck task holds up only the tasks that depend on it.
    /// Nil (plans from older versions): every earlier task.
    public var dependsOn: [String]?
    /// Existing files the planner found most relevant, so the worker starts there instead of surveying the
    /// whole repository. Pointers only: the worker reads and changes whatever the task needs.
    public var startHere: [String]?
    /// Files (or a folder, for new files in one place) the planner expects the task to create or change. Only these
    /// decide whether two tasks may run side by side: tasks that merely read the same files don't clash. Nil (plans
    /// from older versions): `startHere` stands in.
    public var changes: [String]?

    public init(id: String, title: String, description: String, agent: AgentProvider, acceptanceCriteria: [String],
                kind: WorkKind? = nil, dependsOn: [String]? = nil, startHere: [String]? = nil, changes: [String]? = nil) {
        self.id = id
        self.startHere = startHere
        self.changes = changes
        self.title = title
        self.description = description
        self.agent = agent
        self.dependsOn = dependsOn
        self.acceptanceCriteria = acceptanceCriteria
        self.kind = kind
    }
}

public struct TaskPlan: Codable, Sendable, Hashable {
    public var version: Int            // must be 1
    public var goal: String
    public var tasks: [TaskDefinition]

    public init(version: Int = 1, goal: String, tasks: [TaskDefinition]) {
        self.version = version
        self.goal = goal
        self.tasks = tasks
    }
}

/// A validated plan waiting for the user's decision. Nothing runs from it until approved.
public struct ProposedPlan: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var plan: TaskPlan
    public var orchestrator: ModelSelection
    public var requestText: String
    public var createdAt: Date
    /// The chat the plan was asked for in; its card shows there.
    public var threadID: UUID?
    /// Task ID ("T1") -> the AI, model and effort the user picked on the plan card instead of the route's.
    public var assignments: [String: ModelSelection]?
    /// Task ID -> who the engine routed it to when the plan was drafted (route plus this repository's record).
    public var routed: [String: ModelSelection]?
    /// Task ID -> why the engine moved it off its usual route, from the track record.
    public var routingNotes: [String: String]?
    /// A second AI's check of the draft before the user saw it.
    public var check: PlanCheck?
    /// A small job from a chat reply (`SmallJob`): one task, with no separate planning round.
    public var smallJob: Bool?

    public init(id: UUID = UUID(), plan: TaskPlan, orchestrator: ModelSelection, requestText: String, createdAt: Date = Date(),
                threadID: UUID? = nil, assignments: [String: ModelSelection]? = nil, routed: [String: ModelSelection]? = nil,
                routingNotes: [String: String]? = nil, check: PlanCheck? = nil) {
        self.id = id
        self.plan = plan
        self.orchestrator = orchestrator
        self.requestText = requestText
        self.createdAt = createdAt
        self.threadID = threadID
        self.assignments = assignments
        self.routed = routed
        self.routingNotes = routingNotes
        self.check = check
    }
}

/// A second AI's read of someone else's work: a draft plan before the user sees it, or a finished plan's
/// merged change against what the user asked for.
public struct PlanCheck: Codable, Sendable, Hashable {
    public var reviewer: ModelSelection
    /// Nothing needed fixing (plan), or nothing the user asked for is missing (result).
    public var passed: Bool
    public var summary: String
    public var issues: [String]
    /// The planner revised the draft to address the issues.
    public var revised: Bool?
    public var checkedAt: Date

    public init(reviewer: ModelSelection, passed: Bool, summary: String, issues: [String], revised: Bool? = nil, checkedAt: Date = Date()) {
        self.reviewer = reviewer
        self.passed = passed
        self.summary = summary
        self.issues = issues
        self.revised = revised
        self.checkedAt = checkedAt
    }
}

public struct ApprovedPlan: Codable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable { case active, completed, aborted }
    public var id: UUID
    public var plan: TaskPlan
    public var approvedAt: Date?
    public var initialCommit: String
    public var expectedTargetHead: String
    public var targetBranch: String
    public var configHash: String
    public var ledgerRevision: Int
    /// provider id -> model. A missing entry means the CLI's default model.
    public var workerModels: [String: String]
    public var status: Status
    /// Approved with "merge as they pass": each task that passes verification (and isn't sent back by its
    /// review) is merged by the engine, and the next one starts. Nil or false: each waits for the user.
    public var mergeWhenReady: Bool?
    /// The chat that requested the plan. Legacy plans resolve this when they complete.
    public var threadID: UUID?
    /// Saved before publishing to chat and cleared only after the message is durable.
    public var pendingCompletion: String?
    /// The user's words the plan was drafted from; the finished work is checked against them.
    public var requestText: String?
    /// Who drafted the plan; a different AI checks the result.
    public var orchestrator: ModelSelection?
    /// The check of the merged work against `requestText` once every task merged.
    /// The second AI's check of the draft before it was approved.
    public var planCheck: PlanCheck?
    public var resultCheck: PlanCheck?
    /// Its tasks record whether you picked their AI on the plan card (`AgentTask.workerPicked`). In a plan approved
    /// before they did, any task's AI may have been yours, so each moves only when its AI is at its usage limit.
    public var picksRecorded: Bool?

    public init(id: UUID, plan: TaskPlan, approvedAt: Date?, initialCommit: String, expectedTargetHead: String,
                targetBranch: String, configHash: String, ledgerRevision: Int, workerModels: [String: String], status: Status,
                mergeWhenReady: Bool? = nil, threadID: UUID? = nil, requestText: String? = nil,
                orchestrator: ModelSelection? = nil) {
        self.id = id
        self.plan = plan
        self.approvedAt = approvedAt
        self.initialCommit = initialCommit
        self.expectedTargetHead = expectedTargetHead
        self.targetBranch = targetBranch
        self.configHash = configHash
        self.ledgerRevision = ledgerRevision
        self.workerModels = workerModels
        self.status = status
        self.mergeWhenReady = mergeWhenReady
        self.threadID = threadID
        self.requestText = requestText
        self.orchestrator = orchestrator
    }
}

public struct TaskRunUsage: Codable, Sendable, Hashable {
    public var runID: UUID
    public var attempt: Int?
    public var role: AgentRole
    public var provider: AgentProvider
    public var usage: AgentUsage?

    public init(runID: UUID, attempt: Int?, role: AgentRole, provider: AgentProvider, usage: AgentUsage? = nil) {
        self.runID = runID
        self.attempt = attempt
        self.role = role
        self.provider = provider
        self.usage = usage
    }
}

public struct TaskUsageHistory: Codable, Sendable, Hashable {
    public var runs: [TaskRunUsage]
    public var hasLegacyGaps: Bool

    public init(runs: [TaskRunUsage] = [], hasLegacyGaps: Bool = false) {
        self.runs = runs
        self.hasLegacyGaps = hasLegacyGaps
    }
}

public struct AgentTask: Codable, Sendable, Identifiable {
    public var id: UUID                // app-generated
    public var definition: TaskDefinition
    public var planID: UUID
    public var status: TaskStatus
    public var model: String?
    public var worktreePath: String?
    public var branch: String?
    public var baseCommit: String?
    public var candidateCommit: String?
    public var runID: UUID?
    /// Every run of this task, oldest first (a retry adds one).
    public var runIDs: [UUID]
    public var attempt: Int
    public var startedAt: Date?
    public var finishedAt: Date?
    public var mergedAt: Date?
    public var agentResult: AgentResult?
    public var report: TaskReport?
    public var verification: VerificationResult?
    public var failureReason: String?
    /// Paths changed by the candidate, recorded from git (never from the agent's claims).
    public var changedFiles: [String]
    /// A cleanup step (worktree or branch removal) that failed after a merge and can be retried.
    public var cleanupError: String?
    /// The AI, model and effort the next attempt runs with (routing and escalation set it; `Engine.startingWorker` may
    /// move it as the attempt starts).
    public var worker: ModelSelection?
    /// You picked this task's AI on the plan card: it moves only when that AI is at its usage limit.
    public var workerPicked: Bool?
    /// Who ran each attempt and how it went, oldest first.
    public var attempts: [TaskAttempt]?
    /// The second AI's review of the latest verified candidate.
    public var review: TaskReview?
    /// The review whose issues the work is fixing: a review that asked for changes, kept through a fix that fails its
    /// checks, until a later review rules on each of its issues (or the work starts over from a clean worktree).
    public var answering: TaskReview?
    /// The highest review issue number this task has used: a review that no longer has the one before it (a replay
    /// clears it) still numbers after it.
    public var reviewIssuesNumbered: Int?
    /// What the reviewing AI told the worker before the first attempt started (`Autopilot.pairUp`); later attempts and
    /// the reviews read it too.
    public var teamNotes: TeamNotes?
    /// The latest failed attempt as another AI read it before the retry (`Autopilot.diagnoseRetries`); each failed
    /// attempt is read once.
    public var diagnosis: RetryDiagnosis?
    /// An interrupted attempt runs again no earlier than this (its backoff), whatever else frees a lane first.
    public var retryAfter: Date?
    /// Dependencies of the approved plan that two AIs agreed this task didn't need (`DependencyCheck`), so it started
    /// without waiting for them.
    public var droppedDependencies: [String]?
    /// Whether two AIs have already read what this task waits for (`DependencyCheck`): it is asked once.
    public var dependenciesChecked: Bool?
    /// The task whose passed but unmerged candidate this attempt started on (`PlanLanes.stackBase`). Cleared once its
    /// candidate sits on merged work; it never merges before that task has.
    public var stackedOn: String?
    /// Nil when the task predates per-run usage records.
    public var usageHistory: TaskUsageHistory?
    /// A failed attempt's candidate commit that the next attempt continues from, fixing what broke,
    /// instead of starting over. Kept reachable under `refs/platform/repair/<task id>` until used.
    public var repairFrom: String?
    /// The latest progress the host saved while the agent worked (its heartbeat), kept under
    /// `refs/platform/checkpoint/<task id>`: what an interrupted run continues from when its worktree is gone.
    public var checkpoint: String?
    /// Platform stopped while this task's candidate was being checked: the next run checks the same candidate again
    /// (verification and review from the start) instead of running the agent again.
    public var resumeChecks: Bool?
    /// Screenshots the host took of the last attempt that passed its checks (absolute paths), when the repository
    /// has a screenshot command and the task changed the interface.
    public var screenshots: [String]?

    /// The AI that runs (or ran) this task.
    public var assignee: ModelSelection { worker ?? ModelSelection(provider: definition.agent, model: model) }

    public init(id: UUID = UUID(), definition: TaskDefinition, planID: UUID, status: TaskStatus = .queued, model: String? = nil) {
        self.id = id
        self.definition = definition
        self.planID = planID
        self.status = status
        self.model = model
        self.runIDs = []
        self.attempt = 0
        self.changedFiles = []
        self.usageHistory = TaskUsageHistory()
    }
}

// MARK: - Agent events and results

public struct AgentUsage: Codable, Sendable, Hashable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cachedInputTokens: Int?
    public var cacheCreationInputTokens: Int?
    public var reasoningOutputTokens: Int?
    public var reportedCostUSD: Double?   // provider-reported estimate, never a bill
    public var rawJSON: String            // provider payload, or the snapshots used for a partial aggregate
    /// True when the adapter only received usage snapshots before the run ended.
    public var isPartial: Bool?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, cachedInputTokens: Int? = nil,
                cacheCreationInputTokens: Int? = nil, reasoningOutputTokens: Int? = nil,
                reportedCostUSD: Double? = nil, rawJSON: String, isPartial: Bool? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.reasoningOutputTokens = reasoningOutputTokens
        self.reportedCostUSD = reportedCostUSD
        self.rawJSON = rawJSON
        self.isPartial = isPartial
    }
}

public enum AgentEventKind: Codable, Sendable, Hashable {
    case started(pid: Int32)
    case message(text: String)
    case textDelta(text: String)
    case toolStart(id: String, name: String, inputJSON: String)
    case toolEnd(id: String, outputJSON: String)
    case fileChange(paths: [String])
    case usage(AgentUsage)
    case stderr(text: String)
    case error(message: String)
    case raw(json: String)              // unknown events: never crash, never drop
    case finished(exitCode: Int32?)
}

public struct AgentEvent: Codable, Sendable, Hashable, Identifiable {
    public var runID: UUID
    public var sequence: UInt64
    public var timestamp: Date
    public var kind: AgentEventKind
    public var id: String { "\(runID.uuidString)-\(sequence)" }

    public init(runID: UUID, sequence: UInt64, timestamp: Date = Date(), kind: AgentEventKind) {
        self.runID = runID
        self.sequence = sequence
        self.timestamp = timestamp
        self.kind = kind
    }
}

public struct AgentResult: Codable, Sendable {
    /// `stalled`: the CLI went silent, with nothing of its own running, for longer than the run's `silenceLimit`.
    public enum Outcome: String, Codable, Sendable { case success, error, cancelled, timeout, stalled }
    public var runID: UUID
    public var exitCode: Int32?
    public var signal: Int32?
    public var outcome: Outcome
    public var finalText: String?
    public var structuredOutputJSON: String?
    public var sessionID: String?
    public var usage: AgentUsage?
    public var startedAt: Date
    public var finishedAt: Date
    public var error: String?
    /// CLI version string recorded for the run, so a parser break can be traced to an update.
    public var cliVersion: String?
    /// The subscription's usage as the CLI last reported it during the run.
    public var quota: ProviderQuota?

    public init(runID: UUID, exitCode: Int32?, signal: Int32?, outcome: Outcome, finalText: String? = nil,
                structuredOutputJSON: String? = nil, sessionID: String? = nil, usage: AgentUsage? = nil,
                startedAt: Date, finishedAt: Date, error: String? = nil, cliVersion: String? = nil) {
        self.runID = runID
        self.exitCode = exitCode
        self.signal = signal
        self.outcome = outcome
        self.finalText = finalText
        self.structuredOutputJSON = structuredOutputJSON
        self.sessionID = sessionID
        self.usage = usage
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.error = error
        self.cliVersion = cliVersion
    }
}

// MARK: - Ledger

public struct Decision: Codable, Sendable, Hashable, Identifiable {
    public var id, title, rationale: String
    public var sourceTaskID: String?
    public init(id: String, title: String, rationale: String, sourceTaskID: String? = nil) {
        self.id = id
        self.title = title
        self.rationale = rationale
        self.sourceTaskID = sourceTaskID
    }
}

public struct InterfaceContract: Codable, Sendable, Hashable, Identifiable {
    public var id, name, location, specification: String
    public var sourceTaskID: String?
    public init(id: String, name: String, location: String, specification: String, sourceTaskID: String? = nil) {
        self.id = id
        self.name = name
        self.location = location
        self.specification = specification
        self.sourceTaskID = sourceTaskID
    }
}

public struct TaskReport: Codable, Sendable, Hashable {
    public struct ProposedDecision: Codable, Sendable, Hashable {
        public var title, rationale: String
        public init(title: String, rationale: String) { self.title = title; self.rationale = rationale }
    }
    public struct ProposedContract: Codable, Sendable, Hashable {
        public var name, location, specification: String
        public init(name: String, location: String, specification: String) {
            self.name = name
            self.location = location
            self.specification = specification
        }
    }
    public var summary: String
    public var proposedDecisions: [ProposedDecision]
    public var proposedContracts: [ProposedContract]
    public var knownIssues: [String]
    /// A fix for a review: what became of each of its issues, with the evidence. Nil in reports from before.
    public var resolutions: [IssueResolution]?

    public init(summary: String, proposedDecisions: [ProposedDecision] = [], proposedContracts: [ProposedContract] = [], knownIssues: [String] = [],
                resolutions: [IssueResolution]? = nil) {
        self.summary = summary
        self.proposedDecisions = proposedDecisions
        self.proposedContracts = proposedContracts
        self.knownIssues = knownIssues
        self.resolutions = resolutions
    }
}

/// What the AI fixing a review did about one of its issues: the checklist the follow-up review checks.
public struct IssueResolution: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case fixed
        /// The AI says the issue isn't real, and why; the reviewer decides.
        case disputed
        case notFixed = "not_fixed"
    }
    /// The review issue's ID ("I2").
    public var issue: String
    public var status: Status
    /// For a fix, the test that shows it (failing before, passing now) and where the code changed; for a dispute, why.
    public var evidence: String

    public init(issue: String, status: Status, evidence: String) {
        self.issue = issue
        self.status = status
        self.evidence = evidence
    }
}

public struct Ledger: Codable, Sendable {
    public var schemaVersion: Int      // 1
    public var revision: Int
    public var projectID: String
    public var repositoryPath: String
    public var targetBranch: String
    public var goals: [String]
    public var constraints: [String]
    public var decisions: [Decision]
    public var contracts: [InterfaceContract]
    public var activePlanID: UUID?
    /// Oldest first. (SPEC §3.3 used UUID-keyed dictionaries; arrays keep order and encode cleanly.)
    public var plans: [ApprovedPlan]
    public var tasks: [AgentTask]
    /// What earlier tasks taught the engine (what failed, what fixed it). Newest last.
    public var lessons: [Lesson]?
    public var updatedAt: Date

    public init(projectID: String, repositoryPath: String, targetBranch: String) {
        schemaVersion = 1
        revision = 0
        self.projectID = projectID
        self.repositoryPath = repositoryPath
        self.targetBranch = targetBranch
        goals = []
        constraints = []
        decisions = []
        contracts = []
        plans = []
        tasks = []
        updatedAt = Date()
    }

    public var activePlan: ApprovedPlan? { plans.first { $0.id == activePlanID } }
    public func task(_ id: UUID) -> AgentTask? { tasks.first { $0.id == id } }
    public func tasks(inPlan planID: UUID) -> [AgentTask] { tasks.filter { $0.planID == planID } }
}

// MARK: - Commands and verification

public struct CommandSpec: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var executable: String      // absolute path after resolution
    public var arguments: [String]
    public var timeoutSeconds: Int
    /// How the host runs it, as picked in Settings › Commands; nil: its kind's default (`defaultSandbox(setup:)`).
    public var sandbox: CommandSandbox?

    public init(id: String, executable: String, arguments: [String] = [], timeoutSeconds: Int = 180, sandbox: CommandSandbox? = nil) {
        self.id = id
        self.executable = executable
        self.arguments = arguments
        self.timeoutSeconds = timeoutSeconds
        self.sandbox = sandbox
    }

    public var displayString: String {
        ([(executable as NSString).lastPathComponent] + arguments).joined(separator: " ")
    }

    /// The sandbox it runs in: the one picked for it, else its kind's default.
    public func effectiveSandbox(setup: Bool) -> CommandSandbox { sandbox ?? defaultSandbox(setup: setup) }

    /// Setup reaches the internet (installs need their registries); checks, the gate and the screenshot command reach
    /// only this Mac. Xcode's tests of a macOS app run outside the sandbox: Xcode starts their test runner through
    /// launchd, which no sandbox follows, so one around them would only be one in name (and the runner can't connect).
    public func defaultSandbox(setup: Bool) -> CommandSandbox {
        if setup { return .internet }
        return runsMacTestsInXcode ? .off : .local
    }

    /// Platform's Xcode helper testing a macOS app (`xcode.sh test <project> <scheme> macos`), or `xcodebuild` running
    /// tests anywhere but on a simulator.
    public var runsMacTestsInXcode: Bool {
        let program = (executable as NSString).lastPathComponent
        if program == "bash", let script = arguments.first, script.hasSuffix("/tools/xcode.sh") {
            return arguments.count >= 5 && arguments[1] == "test" && arguments[4] == "macos"
        }
        guard program == "xcodebuild", arguments.contains(where: { $0 == "test" || $0 == "test-without-building" }) else { return false }
        return !arguments.contains { $0.contains("Simulator") }
    }
}

/// How the host runs a repository's command: inside Platform's sandbox (it writes only the task's worktree, temporary
/// folders and developer caches, and reads no credentials), reaching only this Mac or the internet too; or outside it,
/// as you.
public enum CommandSandbox: String, Codable, Sendable, Hashable, CaseIterable {
    case local, internet, off

    public var title: String {
        switch self {
        case .local: "This Mac"
        case .internet: "Internet"
        case .off: "Off"
        }
    }
}

public struct CommandResult: Codable, Sendable, Hashable, Identifiable {
    public var commandID: String
    public var exitCode: Int32?
    public var signal: Int32?
    public var duration: TimeInterval
    public var passed: Bool
    public var timedOut: Bool
    public var logPath: String
    public var error: String?
    /// It failed, then passed when run again on the same commit: a flaky check. The failed run's log, which the reviewer
    /// is shown so it can judge whether the change could cause the intermittent failure. Nil for a command that passed
    /// (or failed) the first time.
    public var failedFirstLog: String?
    public var id: String { commandID }

    public init(commandID: String, exitCode: Int32?, signal: Int32?, duration: TimeInterval, passed: Bool,
                timedOut: Bool, logPath: String, error: String? = nil) {
        self.commandID = commandID
        self.exitCode = exitCode
        self.signal = signal
        self.duration = duration
        self.passed = passed
        self.timedOut = timedOut
        self.logPath = logPath
        self.error = error
    }
}

public struct MapdResult: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable { case passed, failed, disabled }
    public var status: Status
    public var exitCode: Int32?
    public var reportJSON: String?
    public var error: String?

    public init(status: Status, exitCode: Int32? = nil, reportJSON: String? = nil, error: String? = nil) {
        self.status = status
        self.exitCode = exitCode
        self.reportJSON = reportJSON
        self.error = error
    }
}

public struct VerificationResult: Codable, Sendable, Hashable {
    public var taskID: UUID
    public var commit: String
    public var configHash: String
    public var passed: Bool
    public var commands: [CommandResult]
    public var mapd: MapdResult
    public var startedAt: Date
    public var finishedAt: Date
    /// Why the gate failed when it was not a command (candidate moved, files changed, …).
    public var failure: String?

    public init(taskID: UUID, commit: String, configHash: String, passed: Bool, commands: [CommandResult],
                mapd: MapdResult, startedAt: Date, finishedAt: Date, failure: String? = nil) {
        self.taskID = taskID
        self.commit = commit
        self.configHash = configHash
        self.passed = passed
        self.commands = commands
        self.mapd = mapd
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.failure = failure
    }
}

public struct ProjectConfig: Codable, Sendable, Hashable {
    public struct MapdConfig: Codable, Sendable, Hashable {
        public var enabled: Bool
        public var command: CommandSpec?
        public init(enabled: Bool = false, command: CommandSpec? = nil) {
            self.enabled = enabled
            self.command = command
        }
    }

    /// An agent CLI the user connected beyond the built-in ones.
    public struct CustomAgent: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var displayName: String
        /// A plain command name looked up in the shell, or an absolute path.
        public var command: String
        /// How Platform talks to an agent it has no adapter for, so it can answer in chats (inside a macOS sandbox).
        /// Nil for the built-in agents.
        public var profile: AgentProfile?
        public init(id: String, displayName: String, command: String, profile: AgentProfile? = nil) {
            self.id = id
            self.displayName = displayName
            self.command = command
            self.profile = profile
        }
    }

    public var repositoryPath: String
    public var targetBranch: String
    /// tool or agent id -> absolute path, resolved from the login shell ("git", "claude", "codex", …).
    public var executables: [String: String]
    public var childPATH: String             // captured from the shell
    public var orchestrator: ModelSelection
    public var workerModels: [String: String]
    public var setupCommands: [CommandSpec]
    public var verificationCommands: [CommandSpec]
    public var mapd: MapdConfig
    public var agentTimeoutSeconds: Int      // default 1800
    public var plannerTimeoutSeconds: Int    // default 300
    public var customAgents: [CustomAgent]
    /// Post a macOS notification when a task needs attention.
    public var notificationsEnabled: Bool
    /// Run the next queued task as soon as the previous one is merged (default on).
    public var autoStartNextTask: Bool
    /// Which AI, model and effort each kind of work goes to. Nil until Platform fills in its recommendation.
    public var routing: WorkRouting?
    /// Self-healing retries, escalation, cross-review and lessons. Nil = defaults.
    public var autopilot: Autopilot?
    /// Terminal commands an AI may run from the chat without asking first (exact matches). The repository's
    /// own setup and verification commands are always allowed.
    public var allowedCommands: [String]?
    /// Takes screenshots of the app: `{out}` in its arguments becomes the folder the pictures (PNG or JPEG) must be
    /// written to. Workers run it to look at what they changed, and reviewers of interface work see its pictures.
    public var screenshotCommand: CommandSpec?
    /// This project has had a screenshot command, so when there is none now it was removed on purpose and Platform
    /// doesn't add one again by itself. Until then Platform looks each time the repository opens.
    public var screenshotCommandSeen: Bool?
    /// A front end in this folder became the screenshot target during a plan; its dependencies get a setup command
    /// once the plan finishes (setup is part of what a plan is approved with).
    public var pendingFrontEndSetup: String?

    public init(repositoryPath: String, targetBranch: String, executables: [String: String], childPATH: String,
                orchestrator: ModelSelection) {
        self.repositoryPath = repositoryPath
        self.targetBranch = targetBranch
        self.executables = executables
        self.childPATH = childPATH
        self.orchestrator = orchestrator
        workerModels = [:]
        setupCommands = []
        verificationCommands = []
        mapd = MapdConfig()
        agentTimeoutSeconds = 1800
        plannerTimeoutSeconds = 300
        customAgents = []
        notificationsEnabled = true
        autoStartNextTask = true
    }
}

// MARK: - Chat and diff

public struct ChatMessage: Codable, Sendable, Hashable, Identifiable {
    public enum Role: String, Codable, Sendable { case user, assistant, system }
    public var id: UUID
    public var role: Role
    public var text: String
    public var timestamp: Date
    public var provider: AgentProvider?
    /// Orchestrated answers: what the orchestrator asked the other AIs, and what they said.
    public var consultations: [Consultation]?
    /// Orchestrated answers: the orchestrator's one-line reason for whom it asked.
    public var orchestration: String?

    public init(id: UUID = UUID(), role: Role, text: String, timestamp: Date = Date(), provider: AgentProvider? = nil,
                consultations: [Consultation]? = nil, orchestration: String? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.provider = provider
        self.consultations = consultations
        self.orchestration = orchestration
    }
}

/// One AI the orchestrator asked for input before answering.
public struct Consultation: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var provider: AgentProvider
    public var model: String?
    public var effort: String?
    /// What the orchestrator asked it.
    public var ask: String
    public var reply: String
    /// The AI failed or timed out; `reply` says why.
    public var failed: Bool?

    public init(id: UUID = UUID(), provider: AgentProvider, model: String? = nil, effort: String? = nil, ask: String,
                reply: String, failed: Bool? = nil) {
        self.id = id
        self.provider = provider
        self.model = model
        self.effort = effort
        self.ask = ask
        self.reply = reply
        self.failed = failed
    }
}

public struct TaskDiff: Codable, Sendable, Hashable {
    public struct File: Codable, Sendable, Hashable, Identifiable {
        public var status: String      // git name-status letter: A, M, D, R…
        public var path: String
        public var id: String { path }
        public init(status: String, path: String) { self.status = status; self.path = path }
    }
    public var taskID: UUID
    public var baseCommit: String
    public var candidateCommit: String
    public var stat: String
    public var files: [File]
    public var unified: String
    /// Changed paths that are tests or build/lint configuration (SPEC §8 banner).
    public var verificationSurface: [String]
    /// The unified diff was cut for a remote client. Never silent.
    public var truncated: Bool

    public init(taskID: UUID, baseCommit: String, candidateCommit: String, stat: String, files: [File],
                unified: String, verificationSurface: [String], truncated: Bool = false) {
        self.taskID = taskID
        self.baseCommit = baseCommit
        self.candidateCommit = candidateCommit
        self.stat = stat
        self.files = files
        self.unified = unified
        self.verificationSurface = verificationSurface
        self.truncated = truncated
    }
}

/// Paths whose change means the candidate altered what verification checks.
public enum VerificationSurface {
    public static func matches(_ path: String) -> Bool {
        let lower = path.lowercased()
        let name = (lower as NSString).lastPathComponent
        let components = lower.split(separator: "/").map(String.init)
        if components.dropLast().contains(where: { ["test", "tests", "__tests__", "spec", "specs", "e2e"].contains($0) }) { return true }
        if name.contains(".test.") || name.contains(".spec.") || name.contains("_test.") || name.hasSuffix("tests.swift") || name.hasPrefix("test_") { return true }
        let configNames: Set<String> = [
            "package.json", "package-lock.json", "tsconfig.json", "package.swift", "cargo.toml", "makefile",
            "pyproject.toml", "setup.cfg", "tox.ini", "pytest.ini", "go.mod", "biome.json", ".swiftlint.yml",
        ]
        if configNames.contains(name) { return true }
        let configPrefixes = ["jest.config", "vitest.config", "vite.config", "eslint.config", ".eslintrc", ".prettierrc", "tsconfig.", "babel.config", "playwright.config"]
        if configPrefixes.contains(where: { name.hasPrefix($0) }) { return true }
        if components.first == ".github" { return true }
        return false
    }
}

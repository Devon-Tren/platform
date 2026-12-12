import Foundation

/// JSON Schemas handed to the CLIs (SPEC §4). They deliberately avoid `pattern`, `minLength`,
/// `minItems` and `maxItems`; the host enforces those rules itself in `PlanValidator`.
public enum Schemas {
    /// `agents` becomes the `agent` enum, so the planner can only pick agents that can run.
    public static func taskPlan(agents: [String]) -> Data {
        let string: [String: Any] = ["type": "string"]
        let task: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["id", "title", "description", "agent", "kind", "dependsOn", "startHere", "changes", "acceptanceCriteria"],
            "properties": [
                "id": string, "title": string, "description": string,
                "agent": ["type": "string", "enum": agents],
                "kind": ["type": "string", "enum": WorkKind.allCases.map(\.rawValue)],
                "dependsOn": ["type": "array", "items": string],
                "startHere": ["type": "array", "items": string],
                "changes": ["type": "array", "items": string],
                "acceptanceCriteria": ["type": "array", "items": string],
            ],
        ]
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["version", "goal", "tasks"],
            "properties": [
                "version": ["type": "integer", "enum": [1]],
                "goal": string,
                "tasks": ["type": "array", "items": task],
            ],
        ])
    }

    public static func taskReport() -> Data {
        let string: [String: Any] = ["type": "string"]
        func object(_ keys: [String]) -> [String: Any] {
            ["type": "object", "additionalProperties": false, "required": keys,
             "properties": Dictionary(uniqueKeysWithValues: keys.map { ($0, string) })]
        }
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["summary", "proposedDecisions", "proposedContracts", "knownIssues", "resolutions"],
            "properties": [
                "summary": string,
                "proposedDecisions": ["type": "array", "items": object(["title", "rationale"])],
                "proposedContracts": ["type": "array", "items": object(["name", "location", "specification"])],
                "knownIssues": ["type": "array", "items": string],
                // A fix for a review: one entry per review issue (empty otherwise).
                "resolutions": ["type": "array", "items": [
                    "type": "object", "additionalProperties": false, "required": ["issue", "status", "evidence"],
                    "properties": ["issue": string, "evidence": string,
                                   "status": ["type": "string", "enum": IssueResolution.Status.allCases.map(\.rawValue)]],
                ] as [String: Any]],
            ],
        ])
    }

    /// A second AI's verdict on a verified change. Each blocking issue says how to see it fail (the worker turns that into
    /// a failing test before fixing it) and, in a follow-up review, whether it is a problem the fix brought in or new.
    /// A follow-up review rules on each earlier issue by its ID (`rulings`; empty in a first review).
    public static func review() -> Data {
        let string: [String: Any] = ["type": "string"]
        let issue: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["problem", "reproduce", "origin", "breaksCriterion"],
            "properties": [
                "problem": string,
                "reproduce": string,
                "origin": ["type": "string", "enum": ReviewValidator.Issue.Origin.allCases.map(\.rawValue)],
                "breaksCriterion": ["type": "boolean"],
            ],
        ]
        let ruling: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["issue", "status", "note"],
            "properties": [
                "issue": string,
                "status": ["type": "string", "enum": IssueRuling.Status.allCases.map(\.rawValue)],
                "note": string,
            ],
        ]
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["verdict", "summary", "issues", "followUps", "rulings"],
            "properties": [
                "verdict": ["type": "string", "enum": ["approve", "request_changes"]],
                "summary": string,
                "issues": ["type": "array", "items": issue],
                "followUps": ["type": "array", "items": string],
                "rulings": ["type": "array", "items": ruling],
            ],
        ])
    }

    /// A plain verdict (plan checks, result checks): issues as text, without a code review's reproductions.
    public static func verdict() -> Data {
        let string: [String: Any] = ["type": "string"]
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["verdict", "summary", "issues", "followUps"],
            "properties": [
                "verdict": ["type": "string", "enum": ["approve", "request_changes"]],
                "summary": string,
                "issues": ["type": "array", "items": string],
                "followUps": ["type": "array", "items": string],
            ],
        ])
    }

    /// Which dependencies each waiting task really needs (`DependencyCheck`). `ids`: the waiting tasks.
    public static func dependencyCheck(ids: [String]) -> Data {
        let string: [String: Any] = ["type": "string"]
        let task: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["id", "needs", "why"],
            "properties": ["id": ["type": "string", "enum": ids], "needs": ["type": "array", "items": string], "why": string],
        ]
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["tasks"],
            "properties": ["tasks": ["type": "array", "items": task]],
        ])
    }

    /// A failed attempt read before the retry (`RetryDiagnosis`).
    public static func retryDiagnosis() -> Data {
        let string: [String: Any] = ["type": "string"]
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["cause", "summary", "rootCause", "fix", "evidence"],
            "properties": [
                "cause": ["type": "string", "enum": RetryDiagnosis.Cause.allCases.map(\.rawValue)],
                "summary": string,
                "rootCause": string,
                "fix": ["type": "array", "items": string],
                "evidence": string,
            ],
        ])
    }

    /// What the AI that will review a task tells the AI doing it, before it starts (`Autopilot.pairUp`).
    public static func teamNotes() -> Data {
        let string: [String: Any] = ["type": "string"]
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["approach", "risks", "tests"],
            "properties": [
                "approach": string,
                "risks": ["type": "array", "items": string],
                "tests": ["type": "array", "items": string],
            ],
        ])
    }

    /// The orchestrator's first step in a group chat: whom to ask for input, what to ask, and whether
    /// the message is work that needs a plan.
    public static func brief(agents: [String]) -> Data {
        let string: [String: Any] = ["type": "string"]
        let consult: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "required": ["agent", "ask"],
            "properties": ["agent": ["type": "string", "enum": agents], "ask": string],
        ]
        return encode([
            "type": "object",
            "additionalProperties": false,
            "required": ["consult", "plan", "reason"],
            "properties": [
                "consult": ["type": "array", "items": consult],
                "plan": ["type": "boolean"],
                "reason": string,
            ],
        ])
    }

    private static func encode(_ object: [String: Any]) -> Data {
        // Only literals above, so this cannot fail.
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}

public struct ValidationError: Error, Sendable, Equatable, CustomStringConvertible {
    public var problems: [String]
    public init(_ problems: [String]) { self.problems = problems }
    public init(_ problem: String) { problems = [problem] }
    public var description: String { problems.joined(separator: "\n") }
}

/// Strict JSON helpers shared by both validators. Codable ignores unknown keys, so key sets
/// are checked on the raw object first.
enum StrictJSON {
    static func object(from text: String) throws -> [String: Any] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else {
            throw ValidationError("The response is not a single JSON object (Markdown fences and surrounding text are rejected).")
        }
        guard let value = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)), let object = value as? [String: Any] else {
            throw ValidationError("The response is not valid JSON.")
        }
        return object
    }

    static func checkKeys(_ object: [String: Any], exactly keys: Set<String>, at path: String, into problems: inout [String]) {
        let actual = Set(object.keys)
        for key in actual.subtracting(keys).sorted() { problems.append("\(path): unknown key \"\(key)\"") }
        for key in keys.subtracting(actual).sorted() { problems.append("\(path): missing key \"\(key)\"") }
    }

    static func nonEmptyString(_ value: Any?, _ path: String, into problems: inout [String]) -> String {
        guard let string = value as? String else {
            if value != nil { problems.append("\(path): must be a string") }
            return ""
        }
        if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { problems.append("\(path): must not be empty") }
        return string
    }
}

/// SPEC §4 rules 1–2: shape, key sets and semantics of a plan. Pure and deterministic.
/// Repository, CLI and configuration checks (rules 3–6) belong to the engine at approval time.
public enum PlanValidator {
    public static let maxTasks = 20
    /// Files a task may list in `changes`. The list only keeps side-by-side tasks from clashing often; a candidate is
    /// still replayed on the latest commit and verified again before it merges.
    public static let maxChanges = 20

    public static func validate(_ text: String, allowedAgents: Set<String>) throws -> TaskPlan {
        let root = try StrictJSON.object(from: text)
        var problems: [String] = []
        StrictJSON.checkKeys(root, exactly: ["version", "goal", "tasks"], at: "plan", into: &problems)

        // JSONSerialization turns `true` into an NSNumber as well, so compare against the boolean type.
        if let number = root["version"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue == 1 {
        } else if root["version"] != nil {
            problems.append("plan.version: must be 1")
        }
        let goal = StrictJSON.nonEmptyString(root["goal"], "plan.goal", into: &problems)

        var tasks: [TaskDefinition] = []
        if let rawTasks = root["tasks"] as? [Any] {
            if rawTasks.isEmpty || rawTasks.count > maxTasks {
                problems.append("plan.tasks: must contain 1 to \(maxTasks) tasks, found \(rawTasks.count)")
            }
            for (index, raw) in rawTasks.enumerated() {
                let path = "plan.tasks[\(index)]"
                guard let object = raw as? [String: Any] else {
                    problems.append("\(path): must be an object")
                    continue
                }
                // "kind" and "dependsOn" are optional so plans from older versions still validate.
                var keys: Set<String> = ["id", "title", "description", "agent", "acceptanceCriteria"]
                if object["kind"] != nil { keys.insert("kind") }
                if object["dependsOn"] != nil { keys.insert("dependsOn") }
                if object["startHere"] != nil { keys.insert("startHere") }
                if object["changes"] != nil { keys.insert("changes") }
                // Pointers into the repository: relative paths only, a few at most.
                func paths(_ key: String, max: Int) -> [String]? {
                    (object[key] as? [Any])?.compactMap { $0 as? String }
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty && !$0.hasPrefix("/") && !$0.hasPrefix("~") && !$0.split(separator: "/").contains("..") }
                        .prefix(max).map { $0 }
                }
                let startHere = paths("startHere", max: 8)
                let changes = paths("changes", max: maxChanges)
                var dependsOn: [String]?
                if let raw = object["dependsOn"] {
                    if let list = raw as? [Any] {
                        var ids: [String] = []
                        for (i, item) in list.enumerated() {
                            guard let id = item as? String else { problems.append("\(path).dependsOn[\(i)]: must be a string"); continue }
                            // Only earlier tasks: tasks run in order, so a later one can't be waited for.
                            guard let n = Int(id.dropFirst()), id.hasPrefix("T"), n >= 1, n <= index else {
                                problems.append("\(path).dependsOn[\(i)]: \"\(id)\" is not an earlier task")
                                continue
                            }
                            if !ids.contains(id) { ids.append(id) }
                        }
                        dependsOn = ids
                    } else {
                        problems.append("\(path).dependsOn: must be an array")
                    }
                }
                StrictJSON.checkKeys(object, exactly: keys, at: path, into: &problems)
                var kind: WorkKind?
                if let raw = object["kind"] {
                    kind = (raw as? String).flatMap(WorkKind.init(rawValue:))
                    if kind == nil {
                        problems.append("\(path).kind: must be one of \(WorkKind.allCases.map(\.rawValue).joined(separator: ", "))")
                    }
                }
                let id = StrictJSON.nonEmptyString(object["id"], "\(path).id", into: &problems)
                if object["id"] is String, id != "T\(index + 1)" {
                    problems.append("\(path).id: must be \"T\(index + 1)\", found \"\(id)\"")
                }
                let title = StrictJSON.nonEmptyString(object["title"], "\(path).title", into: &problems)
                let description = StrictJSON.nonEmptyString(object["description"], "\(path).description", into: &problems)
                let agent = StrictJSON.nonEmptyString(object["agent"], "\(path).agent", into: &problems)
                if object["agent"] is String, !allowedAgents.contains(agent) {
                    problems.append("\(path).agent: \"\(agent)\" is not an available agent (\(allowedAgents.sorted().joined(separator: ", ")))")
                }
                var criteria: [String] = []
                if let rawCriteria = object["acceptanceCriteria"] as? [Any] {
                    if rawCriteria.isEmpty { problems.append("\(path).acceptanceCriteria: needs at least one entry") }
                    for (i, criterion) in rawCriteria.enumerated() {
                        if !(criterion is String) { problems.append("\(path).acceptanceCriteria[\(i)]: must be a string") }
                        criteria.append(StrictJSON.nonEmptyString(criterion as? String, "\(path).acceptanceCriteria[\(i)]", into: &problems))
                    }
                } else if object["acceptanceCriteria"] != nil {
                    problems.append("\(path).acceptanceCriteria: must be an array")
                }
                tasks.append(TaskDefinition(id: id, title: title, description: description, agent: AgentProvider(agent),
                                            acceptanceCriteria: criteria, kind: kind, dependsOn: dependsOn,
                                            startHere: startHere.flatMap { $0.isEmpty ? nil : $0 },
                                            changes: changes.flatMap { $0.isEmpty ? nil : $0 }))
            }
        } else if root["tasks"] != nil {
            problems.append("plan.tasks: must be an array")
        }

        guard problems.isEmpty else { throw ValidationError(problems) }
        return TaskPlan(version: 1, goal: goal, tasks: tasks)
    }
}

/// Validates a worker's final report against the task-report schema, strictly.
public enum ReportValidator {
    public static let maxSummaryLength = 8_000

    public static func validate(_ text: String) throws -> TaskReport {
        let root = try StrictJSON.object(from: text)
        var problems: [String] = []
        // "resolutions" is optional so reports in the older four-key form still validate.
        var keys: Set<String> = ["summary", "proposedDecisions", "proposedContracts", "knownIssues"]
        if root["resolutions"] != nil { keys.insert("resolutions") }
        StrictJSON.checkKeys(root, exactly: keys, at: "report", into: &problems)
        let summary = StrictJSON.nonEmptyString(root["summary"], "report.summary", into: &problems)
        if summary.count > maxSummaryLength { problems.append("report.summary: longer than \(maxSummaryLength) characters") }

        func objects(_ key: String, fields: [String]) -> [[String: String]] {
            guard let array = root[key] as? [Any] else {
                if root[key] != nil { problems.append("report.\(key): must be an array") }
                return []
            }
            return array.enumerated().compactMap { index, raw in
                let path = "report.\(key)[\(index)]"
                guard let object = raw as? [String: Any] else {
                    problems.append("\(path): must be an object")
                    return nil
                }
                StrictJSON.checkKeys(object, exactly: Set(fields), at: path, into: &problems)
                var result: [String: String] = [:]
                for field in fields { result[field] = StrictJSON.nonEmptyString(object[field], "\(path).\(field)", into: &problems) }
                return result
            }
        }
        let decisions = objects("proposedDecisions", fields: ["title", "rationale"])
            .map { TaskReport.ProposedDecision(title: $0["title"] ?? "", rationale: $0["rationale"] ?? "") }
        let contracts = objects("proposedContracts", fields: ["name", "location", "specification"])
            .map { TaskReport.ProposedContract(name: $0["name"] ?? "", location: $0["location"] ?? "", specification: $0["specification"] ?? "") }

        var issues: [String] = []
        if let rawIssues = root["knownIssues"] as? [Any] {
            for (index, issue) in rawIssues.enumerated() {
                guard let string = issue as? String else {
                    problems.append("report.knownIssues[\(index)]: must be a string")
                    continue
                }
                issues.append(string)
            }
        } else if root["knownIssues"] != nil {
            problems.append("report.knownIssues: must be an array")
        }

        guard problems.isEmpty else { throw ValidationError(problems) }
        return TaskReport(summary: summary, proposedDecisions: decisions, proposedContracts: contracts, knownIssues: issues,
                          resolutions: resolutions(root["resolutions"]))
    }

    /// The checklist of a fix for a review. Leniently: an entry it can't read is left out rather than costing the attempt
    /// (the follow-up review reads the change itself either way). Nil when there is none.
    static func resolutions(_ value: Any?) -> [IssueResolution]? {
        guard let raw = value as? [Any] else { return nil }
        var seen = Set<String>()
        let list: [IssueResolution] = raw.compactMap { item in
            guard let object = item as? [String: Any],
                  let id = (object["issue"] as? String).flatMap(ReviewIssue.normalizedID), seen.insert(id).inserted,
                  let status = (object["status"] as? String).flatMap(IssueResolution.Status.init(rawValue:)) else { return nil }
            let evidence = ((object["evidence"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return IssueResolution(issue: id, status: status, evidence: String(evidence.prefix(2_000)))
        }
        return list.isEmpty ? nil : Array(list.prefix(40))
    }
}

/// Validates a reviewer's verdict, strictly.
public enum ReviewValidator {
    public struct Issue: Sendable, Equatable {
        public enum Origin: String, Sendable, CaseIterable {
            /// Not raised before (every issue in a first review).
            case new
            /// An earlier review's issue that the fix didn't fix.
            case unfixed
            /// A problem the fix itself brought in.
            case regression
        }
        public var problem: String
        /// How to see it fail: inputs or steps, what happens and what should. Nil when a test can't show it.
        public var reproduce: String?
        /// Nil: an issue in the older plain-text form, which says nothing about where it came from.
        public var origin: Origin?
        /// An acceptance criterion isn't met.
        public var breaksCriterion: Bool

        public init(problem: String, reproduce: String? = nil, origin: Origin? = nil, breaksCriterion: Bool = false) {
            self.problem = problem
            self.reproduce = reproduce
            self.origin = origin
            self.breaksCriterion = breaksCriterion
        }

        /// As the task records it and the next attempt reads it.
        public var text: String { reproduce.map { "\(problem)\nReproduce: \($0)" } ?? problem }
    }

    public struct Parsed: Sendable, Equatable {
        public var verdict: TaskReview.Verdict
        public var summary: String
        /// Blocking problems: only these send work back.
        public var issues: [String]
        /// Worth doing later; never blocks.
        public var followUps: [String] = []
        /// The blocking problems with where they came from, in the order of `issues`.
        public var items: [Issue] = []
        /// A follow-up review's ruling on each earlier issue, by ID (normalized, each ID once).
        public var rulings: [IssueRuling] = []

        /// A follow-up review converges: it holds the change back only for an earlier issue that isn't fixed, a problem
        /// the fix brought in, or an acceptance criterion that isn't met. Anything else it finds now, in code the earlier
        /// review already read, is recorded for later (a follow-up) instead of starting another round. `moved`: how many.
        public func converging() -> (review: Parsed, moved: Int) {
            guard !items.isEmpty else { return (self, 0) }
            var result = self
            let kept = items.filter { $0.origin != .new || $0.breaksCriterion }
            let moved = items.filter { $0.origin == .new && !$0.breaksCriterion }
            guard !moved.isEmpty else { return (self, 0) }
            result.items = kept
            result.issues = kept.map(\.text)
            result.followUps = Array((moved.map { "Raised in a follow-up review: \($0.text)" } + followUps).prefix(20))
            if kept.isEmpty { result.verdict = .approve }
            return (result, moved.count)
        }
    }

    public static func validate(_ text: String) throws -> Parsed {
        let root = try StrictJSON.object(from: text)
        var problems: [String] = []
        // "followUps" and "rulings" are optional so reviews in older forms still validate.
        var keys: Set<String> = ["verdict", "summary", "issues"]
        if root["followUps"] != nil { keys.insert("followUps") }
        if root["rulings"] != nil { keys.insert("rulings") }
        StrictJSON.checkKeys(root, exactly: keys, at: "review", into: &problems)
        let verdict = (root["verdict"] as? String).flatMap(TaskReview.Verdict.init(rawValue:))
        if verdict == nil { problems.append("review.verdict: must be \"approve\" or \"request_changes\"") }
        let summary = StrictJSON.nonEmptyString(root["summary"], "review.summary", into: &problems)
        var items: [Issue] = []
        func clean(_ value: Any?, limit: Int) -> String? {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return String(text.prefix(limit))
        }
        if let raw = root["issues"] as? [Any] {
            for (index, issue) in raw.enumerated() {
                if let string = issue as? String {   // the older plain-text form
                    if let text = clean(string, limit: 2_000) { items.append(Issue(problem: text)) }
                    continue
                }
                guard let object = issue as? [String: Any] else { problems.append("review.issues[\(index)]: must be an object"); continue }
                StrictJSON.checkKeys(object, exactly: Set(object.keys).intersection(["problem", "reproduce", "origin", "breaksCriterion"])
                                        .union(["problem"]), at: "review.issues[\(index)]", into: &problems)
                guard let problem = clean(object["problem"], limit: 2_000) else { continue }
                let origin: Issue.Origin?
                if let value = object["origin"] {
                    origin = (value as? String).flatMap(Issue.Origin.init(rawValue:))
                    if origin == nil { problems.append("review.issues[\(index)].origin: must be \"new\", \"unfixed\" or \"regression\"") }
                } else {
                    origin = nil
                }
                items.append(Issue(problem: problem, reproduce: clean(object["reproduce"], limit: 2_000), origin: origin,
                                   breaksCriterion: object["breaksCriterion"] as? Bool ?? false))
            }
        } else if root["issues"] != nil {
            problems.append("review.issues: must be an array")
        }
        items = Array(items.prefix(20))
        var followUps: [String] = []
        if let raw = root["followUps"] as? [Any] {
            for (index, item) in raw.enumerated() {
                guard let string = item as? String else { problems.append("review.followUps[\(index)]: must be a string"); continue }
                let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { followUps.append(String(trimmed.prefix(2_000))) }
            }
        } else if root["followUps"] != nil {
            problems.append("review.followUps: must be an array")
        }
        var rulings: [IssueRuling] = []
        if let raw = root["rulings"] as? [Any] {
            var seen = Set<String>()
            for (index, item) in raw.enumerated() {
                let path = "review.rulings[\(index)]"
                guard let object = item as? [String: Any] else { problems.append("\(path): must be an object"); continue }
                StrictJSON.checkKeys(object, exactly: ["issue", "status", "note"], at: path, into: &problems)
                guard let rawStatus = object["status"] as? String, let status = IssueRuling.Status(rawValue: rawStatus) else {
                    problems.append("\(path).status: must be \"fixed\", \"not_fixed\" or \"withdrawn\"")
                    continue
                }
                // An ID it can't read names no earlier issue: nothing to rule on.
                guard let id = (object["issue"] as? String).flatMap(ReviewIssue.normalizedID), seen.insert(id).inserted else { continue }
                rulings.append(IssueRuling(issue: id, status: status, note: clean(object["note"], limit: 2_000) ?? ""))
            }
        } else if root["rulings"] != nil {
            problems.append("review.rulings: must be an array")
        }
        guard problems.isEmpty, var verdict else { throw ValidationError(problems) }
        // Sending work back needs at least one blocking issue (an earlier one ruled not fixed counts).
        if verdict == .requestChanges, items.isEmpty, !rulings.contains(where: { $0.status == .notFixed }) { verdict = .approve }
        return Parsed(verdict: verdict, summary: String(summary.prefix(4_000)), issues: items.map(\.text),
                      followUps: Array(followUps.prefix(20)), items: items, rulings: Array(rulings.prefix(40)))
    }
}

extension ReviewValidator.Parsed {
    /// The review as the task records it. Its blocking issues get IDs: a follow-up review (`earlier`: the review whose
    /// issues the fix answered) keeps the ID of each earlier issue it rules not fixed, and numbers what it raises after
    /// every ID used before (`numberedAfter` too: the review a re-review replaces; `atLeast`: the task's own count). An
    /// earlier issue it doesn't rule on counts as fixed. Rulings on IDs the earlier review didn't have are dropped.
    public func recorded(by reviewer: ModelSelection, following earlier: TaskReview?, numberedAfter: TaskReview? = nil,
                         atLeast used: Int = 0, at date: Date = Date()) -> TaskReview {
        var next = max(earlier?.lastIssueNumber ?? 0, numberedAfter?.lastIssueNumber ?? 0, used) + 1
        var tracked: [ReviewIssue] = []
        var kept: [IssueRuling] = []
        if let earlier {
            let before = earlier.tracked
            for ruling in rulings {
                guard let issue = before.first(where: { $0.id == ruling.issue }) else { continue }
                kept.append(ruling)
                if ruling.status == .notFixed {
                    var open = issue
                    open.stillWrong = ruling.note.isEmpty ? nil : ruling.note
                    tracked.append(open)
                }
            }
        }
        let stillOpen = !tracked.isEmpty
        for item in items {
            tracked.append(ReviewIssue(id: "I\(next)", problem: item.problem, reproduce: item.reproduce,
                                       breaksCriterion: item.breaksCriterion ? true : nil))
            next += 1
        }
        // An earlier blocking issue still not fixed holds the change back; without any blocking issue it is approved.
        let verdict: TaskReview.Verdict = stillOpen ? .requestChanges : tracked.isEmpty ? .approve : self.verdict
        var review = TaskReview(reviewer: reviewer, verdict: verdict, summary: summary, issues: tracked.map { "\($0.id): \($0.text)" },
                                followUps: followUps.isEmpty ? nil : followUps, reviewedAt: date, items: tracked,
                                rulings: earlier == nil || kept.isEmpty ? nil : kept)
        review.numberedTo = next - 1
        return review
    }
}

/// Checks the orchestrator's brief. Unknown agents and duplicate asks are dropped rather than rejected:
/// the brief only steers who is consulted, and the engine falls back to asking everyone.
public enum BriefValidator {
    public struct Ask: Sendable, Equatable {
        public var agent: AgentProvider
        public var ask: String
        public init(agent: AgentProvider, ask: String) { self.agent = agent; self.ask = ask }
    }
    public struct Parsed: Sendable, Equatable {
        public var consult: [Ask]
        public var plan: Bool
        public var reason: String
        public init(consult: [Ask], plan: Bool, reason: String) { self.consult = consult; self.plan = plan; self.reason = reason }
    }

    public static func validate(_ text: String, team: [AgentProvider]) throws -> Parsed {
        let root = try StrictJSON.object(from: text)
        var problems: [String] = []
        StrictJSON.checkKeys(root, exactly: ["consult", "plan", "reason"], at: "brief", into: &problems)
        guard let raw = root["consult"] as? [Any] else { throw ValidationError("brief.consult: must be an array") }
        guard let plan = root["plan"] as? Bool else { throw ValidationError("brief.plan: must be true or false") }
        guard problems.isEmpty else { throw ValidationError(problems) }
        var asks: [Ask] = []
        for item in raw {
            guard let object = item as? [String: Any],
                  let agent = (object["agent"] as? String).flatMap(AgentProvider.init(rawValue:)), team.contains(agent),
                  let ask = (object["ask"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !ask.isEmpty,
                  !asks.contains(where: { $0.agent == agent }) else { continue }
            asks.append(Ask(agent: agent, ask: String(ask.prefix(2_000))))
        }
        let reason = ((root["reason"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Parsed(consult: asks, plan: plan, reason: String(reason.prefix(300)))
    }
}

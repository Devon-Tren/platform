import Foundation

/// A small job asked for in a chat reply: a ```platform-job block with one task's title, description, acceptance
/// criteria and kind. The engine turns it into a one-task plan, without a separate planning round, and shows it for
/// approval like any plan: nothing runs until the user approves, and the work is still verified and cross-reviewed
/// before it merges.
public enum SmallJob {
    public static let fence = "platform-job"

    /// The reply without its job blocks (the plan card shows the job), and the first block's JSON, if any.
    public static func extract(_ text: String) -> (text: String, job: String?) {
        var kept: [String] = []
        var job: String?
        var lines = text.components(separatedBy: "\n")[...]
        while let line = lines.popFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("```"), trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased() == fence else {
                kept.append(line)
                continue
            }
            var body: [String] = []
            while let inner = lines.popFirst(), !inner.trimmingCharacters(in: .whitespaces).hasPrefix("```") { body.append(inner) }
            if job == nil { job = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        guard job != nil else { return (text, nil) }
        return (kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), job)
    }

    /// The job as a one-task plan for `agent`, checked exactly like a planner's plan.
    public static func plan(_ json: String, agent: AgentProvider) throws -> TaskPlan {
        let object = try StrictJSON.object(from: json)
        var problems: [String] = []
        StrictJSON.checkKeys(object, exactly: Set(object.keys).intersection(["title", "description", "acceptanceCriteria", "kind", "startHere", "changes"])
                                .union(["title", "description", "acceptanceCriteria"]), at: "job", into: &problems)
        guard problems.isEmpty else { throw ValidationError(problems) }
        let title = ((object["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var task: [String: Any] = ["id": "T1", "title": title, "description": object["description"] ?? "", "agent": agent.rawValue,
                                   "acceptanceCriteria": object["acceptanceCriteria"] ?? []]
        if let kind = object["kind"] { task["kind"] = kind }
        if let startHere = object["startHere"] { task["startHere"] = startHere }
        if let changes = object["changes"] { task["changes"] = changes }
        let plan: [String: Any] = ["version": 1, "goal": title, "tasks": [task]]
        let data = try JSONSerialization.data(withJSONObject: plan)
        return try PlanValidator.validate(String(decoding: data, as: UTF8.self), allowedAgents: [agent.rawValue])
    }
}

import Foundation
import PlatformKit

extension AgentTask {
    mutating func registerRun(_ runID: UUID, role: AgentRole, provider: AgentProvider) {
        if usageHistory == nil { usageHistory = TaskUsageHistory() }
        guard usageHistory?.runs.contains(where: { $0.runID == runID }) == false else { return }
        usageHistory?.runs.append(TaskRunUsage(runID: runID, attempt: attempt, role: role, provider: provider))
    }

    mutating func recordRunUsage(_ result: AgentResult) {
        guard let usage = result.usage, let index = usageHistory?.runs.firstIndex(where: { $0.runID == result.runID }) else { return }
        usageHistory?.runs[index].usage = usage
    }
}

enum TaskUsageAccounting {
    private struct SavedRequest: Decodable {
        let runID: UUID
        let role: AgentRole
        let provider: AgentProvider
    }

    /// Backfill legacy attribution and results that reached the run folder before they reached the ledger.
    static func history(for task: AgentTask, paths: ProjectPaths) -> TaskUsageHistory {
        if var history = task.usageHistory {
            for index in history.runs.indices where history.runs[index].usage == nil {
                let run = history.runs[index]
                history.runs[index].usage = savedUsage(for: run, task: task, paths: paths)
            }
            return history
        }

        var history = TaskUsageHistory()
        var seen = Set<UUID>()
        let ids = task.runIDs + [task.runID, task.agentResult?.runID].compactMap { $0 }
        for id in ids where seen.insert(id).inserted {
            let directory = paths.runDirectory(id)
            let request = try? AtomicJSON.read(SavedRequest.self, from: directory.appendingPathComponent("request.json"))
            let role: AgentRole
            let provider: AgentProvider
            if let request, request.runID == id {
                guard [.worker, .reviewer].contains(request.role) else {
                    history.hasLegacyGaps = true
                    continue
                }
                role = request.role
                provider = request.provider
            } else if task.agentResult?.runID == id, let worker = legacyWorker(for: task, runID: id) {
                role = .worker
                provider = worker
            } else {
                history.hasLegacyGaps = true
                continue
            }
            let attempt = role == .worker && task.runID == id && task.attempt > 0 ? task.attempt : nil
            var run = TaskRunUsage(runID: id, attempt: attempt, role: role, provider: provider)
            run.usage = savedUsage(for: run, task: task, paths: paths)
            history.runs.append(run)
        }
        let workerCount = history.runs.filter { $0.role == .worker }.count
        if workerCount < task.attempt {
            history.hasLegacyGaps = true
        } else if workerCount == task.attempt, let attempts = task.attempts {
            // Every worker run is known, so the n-th worker run opens attempt n and the reviews after it belong to it.
            var reviewed = Set<Int>()
            var number = 0
            for run in history.runs {
                if run.role == .worker { number += 1 } else if run.role == .reviewer { reviewed.insert(number) }
            }
            // A sent-back attempt proves a review ran, even after a retry cleared its verdict.
            if attempts.contains(where: { $0.outcome == .changesRequested && !reviewed.contains($0.number) }) {
                history.hasLegacyGaps = true
            }
        }
        if task.review != nil {
            let latestRuns = history.runs.drop(while: { $0.runID != task.runID })
            if !latestRuns.contains(where: { $0.role == .reviewer }) { history.hasLegacyGaps = true }
        }
        return history
    }

    private static func legacyWorker(for task: AgentTask, runID: UUID) -> AgentProvider? {
        if task.runID == runID, let attempt = task.attempts?.first(where: { $0.number == task.attempt }) {
            return attempt.worker.provider
        }
        // Before routing was introduced, the definition was the worker for every attempt.
        if task.attempts == nil, task.worker == nil { return task.definition.agent }
        return nil
    }

    private static func savedUsage(for run: TaskRunUsage, task: AgentTask, paths: ProjectPaths) -> AgentUsage? {
        let directory = paths.runDirectory(run.runID)
        if let result = try? AtomicJSON.read(AgentResult.self, from: directory.appendingPathComponent("result.json")),
           result.runID == run.runID, let usage = result.usage { return usage }
        if run.role == .worker, task.agentResult?.runID == run.runID, let usage = task.agentResult?.usage { return usage }

        // A quit can interrupt the runner before result.json exists. The adapter can still read
        // counters that were already written to the run's stdout log.
        guard var normalizer = AgentAdapters.adapter(for: run.provider)?.makeNormalizer(),
              let stdout = try? String(contentsOf: directory.appendingPathComponent("stdout.jsonl"), encoding: .utf8) else { return nil }
        for line in stdout.split(separator: "\n") { _ = normalizer.consume(line: String(line)) }
        return normalizer.summary.usage
    }
}

import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// The full loop through the same protocol the app uses, against real CLIs.
/// Costs real subscription usage, so it only runs when asked:
///   PLATFORM_E2E_REPO=/path/to/disposable/repo swift test --filter EndToEnd
@Suite(.timeLimit(.minutes(30)))
struct EndToEndTests {
    static let repository = ProcessInfo.processInfo.environment["PLATFORM_E2E_REPO"]

    @Test(.enabled(if: repository != nil))
    func planRunVerifyMergeAndRelaunch() async throws {
        let repository = try #require(Self.repository)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("platform-e2e-\(UUID().uuidString)")
        print("E2E support directory: \(support.path)")

        let engine = Engine(supportDirectory: support)
        await engine.start()
        let client = LocalEngineClient(engine: engine)
        _ = try await client.send(.subscribe(afterSequence: 0))
        _ = try await client.send(.openRepository(path: repository))

        var ledger: Ledger?
        var merged: Set<UUID> = []
        var requestedPlan = false
        var approved = false
        var sawDiff = false
        var agentEvents = 0
        var completed = false

        loop: for await envelope in client.events {
            switch envelope.event {
            case .snapshot(let snapshot):
                guard let config = snapshot.config, !requestedPlan else { continue }
                print("E2E agents: \(snapshot.status.agents.map { "\($0.provider)=\($0.available ? "ok" : $0.problem ?? "?")" })")
                print("E2E commands: \(config.setupCommands.map(\.displayString)) / \(config.verificationCommands.map(\.displayString))")
                #expect(!config.verificationCommands.isEmpty)
                #expect(snapshot.status.repositoryProblems.isEmpty, "\(snapshot.status.repositoryProblems)")
                var updated = config
                updated.orchestrator = ModelSelection(provider: AgentProvider(ProcessInfo.processInfo.environment["PLATFORM_E2E_ORCHESTRATOR"] ?? "codex"))
                _ = try await client.send(.saveConfig(updated))
                let request = ProcessInfo.processInfo.environment["PLATFORM_E2E_REQUEST"]
                    ?? "Add a farewell(name) function in src/farewell.ts that returns `Goodbye, ${name}!`, with a test. Then add src/index.ts that re-exports greet and farewell, with a test. Use exactly 2 tasks, both assigned to codex."
                _ = try await client.send(.generatePlan(text: request))
                requestedPlan = true

            case .planProposed(let plan?):
                print("E2E plan: \(plan.plan.tasks.map { "\($0.id) [\($0.agent), \($0.kind?.rawValue ?? "no kind")] \($0.title)" })")
                #expect(plan.plan.tasks.count == 2)
                _ = try await client.send(.approvePlan(planID: plan.id))
                approved = true

            case .ledgerUpdated(_, let updated):
                ledger = updated
                for task in updated.tasks {
                    // Autopilot retries a failed attempt by itself; only a task out of retries ends the run.
                    if task.status == .failed, task.attempt > Autopilot().retries {
                        Issue.record("\(task.definition.id) failed: \(task.failureReason ?? "?")")
                        break loop
                    }
                    if task.status == .readyToMerge, !merged.contains(task.id) {
                        merged.insert(task.id)
                        print("E2E \(task.definition.id) [\(task.definition.agent)] ready: \(task.changedFiles) verification=\(task.verification?.commands.map { "\($0.commandID):\($0.passed)" } ?? [])")
                        // The root repository is untouched until the user merges.
                        let root = try await GitManager(git: "/usr/bin/git", childPATH: "/usr/bin:/bin").inspect(repository)
                        #expect(root.isClean)
                        #expect(root.head == task.baseCommit)
                        #expect(task.verification?.passed == true)
                        _ = try await client.send(.requestDiff(taskID: task.id))
                        _ = try await client.send(.mergeTask(taskID: task.id))
                    }
                }
                if approved, updated.activePlanID == nil, updated.plans.last?.status == .completed {
                    completed = true
                    break loop
                }

            case .diff(let diff):
                sawDiff = true
                #expect(!diff.files.isEmpty)
                #expect(!diff.unified.isEmpty)

            case .agentEvent: agentEvents += 1
            case .commandRejected(_, let reason): Issue.record("command rejected: \(reason)"); break loop
            case .chatMessage(let message): print("E2E chat[\(message.role.rawValue)]: \(message.text.prefix(300))")
            default: break
            }
        }

        for task in ledger?.tasks ?? [] {
            let trail = (task.attempts ?? []).map { "\($0.number):\($0.worker.provider)/\($0.worker.model ?? "default")/\($0.worker.effort ?? "-")=\($0.outcome.rawValue)" }
            print("E2E \(task.definition.id) kind=\(task.definition.kind?.rawValue ?? "-") attempts=\(trail) review=\(task.review.map { "\($0.reviewer.provider) \($0.verdict.rawValue): \($0.summary)" } ?? "none")")
        }
        print("E2E lessons: \(ledger?.lessons?.map(\.text) ?? [])")
        #expect(completed)
        #expect(ledger?.tasks.allSatisfy { $0.definition.kind != nil && $0.worker != nil } == true)
        #expect(sawDiff)
        #expect(agentEvents > 0)
        let final = try #require(ledger)
        #expect(final.tasks.count == 2)
        #expect(final.tasks.allSatisfy { $0.status == .merged && $0.worktreePath == nil && $0.agentResult?.usage?.inputTokens != nil })
        let root = try await GitManager(git: "/usr/bin/git", childPATH: "/usr/bin:/bin").inspect(repository)
        #expect(root.isClean)
        #expect(root.head == final.tasks.last?.candidateCommit)
        #expect(FileManager.default.fileExists(atPath: repository + "/src/index.ts"))

        // T2's prompt carried T1's merged work.
        if let runID = final.tasks.last?.runID {
            let prompt = try String(contentsOf: ProjectPaths(supportDirectory: support, projectID: final.projectID).runDirectory(runID).appendingPathComponent("prompt.txt"), encoding: .utf8)
            #expect(prompt.contains("T1: merged"))
        }

        // Quit and relaunch: history, verification and usage are intact.
        let relaunched = Engine(supportDirectory: support)
        await relaunched.start()
        let restored = try #require(await relaunched.snapshot().ledger)
        #expect(restored.revision == final.revision)
        #expect(restored.tasks.map(\.status) == [.merged, .merged])
        #expect(restored.tasks.allSatisfy { $0.verification?.passed == true && $0.agentResult?.usage != nil })
        #expect(await relaunched.snapshot().chat.count > 0)
    }
}

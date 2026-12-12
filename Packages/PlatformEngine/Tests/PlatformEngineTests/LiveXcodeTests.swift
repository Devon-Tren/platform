import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

/// An iOS app with the real CLIs: Platform starts a SwiftUI app in an empty repository, then Claude Code writes its
/// model and Codex its screen, each reviewed by the other, each built and tested on an iPhone simulator before it
/// merges, with pictures of the screen for its review. Costs real subscription usage, so it only runs when asked,
/// against a disposable git repository with a commit and nothing to check yet:
///   PLATFORM_E2E_XCODE_REPO=/path/to/disposable/repo swift test --package-path Packages/PlatformEngine --filter LiveXcode
@Suite(.serialized, .timeLimit(.minutes(60)))
struct LiveXcodeTests {
    static let repository = ProcessInfo.processInfo.environment["PLATFORM_E2E_XCODE_REPO"]

    @Test(.enabled(if: repository != nil))
    func claudeAndCodexBuildAnIOSAppTogether() async throws {
        let repository = try #require(Self.repository)
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("platform-xcode-live-\(UUID().uuidString)")
        print("XCODE support directory: \(support.path)")
        let git = GitManager(git: "/usr/bin/git", childPATH: "/usr/bin:/bin")
        let engine = Engine(supportDirectory: support)
        await engine.start()
        try await engine.openRepository(path: repository)
        for provider in [AgentProvider.claude, .codex] {
            let health = await engine.agentHealth(provider)
            try #require(health?.canWork == true, "\(provider): \(health?.problem ?? "not found")")
        }

        // Start a SwiftUI App.
        try await engine.startSwiftUIApp(macOS: false, iOS: true)
        let config = try #require(await engine.project?.config)
        let name = XcodeStarter.appName(from: URL(fileURLWithPath: repository).lastPathComponent)
        print("XCODE app \(name): checks \(config.verificationCommands.map(\.displayString)), screenshots \(config.screenshotCommand?.displayString ?? "none")")
        #expect(config.verificationCommands.map(\.id) == ["xcode-test-\(name.lowercased())"])
        #expect(config.screenshotCommand != nil)
        let initial = try await git.head(repository)

        // T1 to Claude Code, T2 (after it) to Codex; the other AI reviews each.
        let model = TaskDefinition(
            id: "T1", title: "Add the Tally model",
            description: "Create \(name)/Tally.swift with a value type Tally: count (Int, starts at 0), increment(), decrement() "
                + "(never below 0) and reset(). Add \(name)Tests/TallyTests.swift with Swift Testing tests (import Testing, "
                + "@testable import \(name), @Test, #expect) covering each, including decrement at 0. Don't change the screen.",
            agent: .claude, acceptanceCriteria: ["Tally behaves as described", "The app builds and its tests pass"],
            kind: .implementation, dependsOn: [], startHere: ["\(name)/ContentView.swift", "\(name)Tests/\(name)Tests.swift"])
        let screen = TaskDefinition(
            id: "T2", title: "Show the tally on screen",
            description: "Make ContentView a tally counter using Tally in @State: the count in large rounded digits in the "
                + "middle, a − button and a + button below it, and a Reset button under them, disabled at 0. Give the buttons "
                + "accessibility labels (Decrease, Increase, Reset). Keep it simple and good-looking in light and dark mode.",
            agent: .codex, acceptanceCriteria: ["The count, −, + and Reset are on screen and work", "The app builds and its tests pass"],
            kind: .ui, dependsOn: ["T1"], startHere: ["\(name)/ContentView.swift", "\(name)/Tally.swift"])
        let request = "A tally counter app: a Tally model with tests, and a screen that shows the count with − , + and Reset."
        let proposed = ProposedPlan(plan: TaskPlan(goal: request, tasks: [model, screen]), orchestrator: ModelSelection(provider: .claude),
                                    requestText: request,
                                    assignments: ["T1": ModelSelection(provider: .claude), "T2": ModelSelection(provider: .codex)])
        await engine.setProposedPlanForTesting(proposed)
        try await engine.approvePlan(proposed.id, mergeWhenReady: true)

        // Watch it.
        let retries = config.effectiveAutopilot.retries
        let deadline = Date().addingTimeInterval(55 * 60)
        var last = ""
        var ledger = try #require(await engine.project?.store.ledger)
        while Date() < deadline {
            ledger = try #require(await engine.project?.store.ledger)
            let line = ledger.tasks.map { "\($0.definition.id)=\($0.status.rawValue)#\($0.attempt)" }.joined(separator: " ")
            if line != last { print("XCODE \(Date()) \(line)"); last = line }
            if ledger.activePlanID == nil, ledger.plans.last?.status == .completed { break }
            if let stuck = ledger.tasks.first(where: { $0.status == .failed && $0.attempt > retries }) {
                Issue.record("\(stuck.definition.id) ran out of retries: \(stuck.failureReason ?? "?")")
                break
            }
            if ledger.tasks.contains(where: { $0.status == .readyToMerge }), await engine.chat.contains(where: { $0.text.contains("still has concerns") }) {
                Issue.record("A review still had concerns after its rounds")
                break
            }
            try await Task.sleep(for: .seconds(3))
        }
        // The check of the merged work against the request.
        var check: PlanCheck?
        let checkDeadline = Date().addingTimeInterval(10 * 60)
        while ledger.activePlanID == nil, Date() < checkDeadline {
            if let found = await engine.project?.store.ledger.plans.last?.resultCheck { check = found; break }
            if await engine.chat.contains(where: { $0.text.hasPrefix("The check against your request didn't finish") }) { break }
            try await Task.sleep(for: .seconds(3))
        }

        // Report.
        let final = try #require(await engine.project?.store.ledger)
        for task in final.tasks {
            let trail = (task.attempts ?? []).map { "\($0.number):\($0.worker.provider)=\($0.outcome.rawValue)" }
            print("XCODE \(task.definition.id) status=\(task.status.rawValue) worker=\(task.worker?.provider.rawValue ?? "-") attempts=\(trail) "
                  + "started=\(task.startedAt.map { "\($0)" } ?? "-") finished=\(task.finishedAt.map { "\($0)" } ?? "-") files=\(task.changedFiles)")
            if let review = task.review {
                print("XCODE \(task.definition.id) review by \(review.reviewer.provider): \(review.verdict.rawValue): \(review.summary) issues=\(review.issues) followUps=\(review.followUps ?? [])")
            }
            print("XCODE \(task.definition.id) screenshots=\(task.screenshots ?? [])")
        }
        if let check { print("XCODE result check by \(check.reviewer.provider): passed=\(check.passed) \(check.summary) \(check.issues)") }
        for message in await engine.chat { print("XCODE chat[\(message.role.rawValue)]: \(message.text.prefix(600))") }
        for run in final.tasks.flatMap({ $0.usageHistory?.runs ?? [] }) { print("XCODE usage \(run.role.rawValue) \(run.provider) attempt \(run.attempt ?? 0): \(run.usage.map { "\($0)" } ?? "-")") }

        // Both merged, each by its own AI and reviewed by the other; the app on main builds and passes its tests.
        #expect(final.plans.last?.status == .completed)
        let byID = Dictionary(uniqueKeysWithValues: final.tasks.map { ($0.definition.id, $0) })
        #expect(byID["T1"]?.status == .merged && byID["T2"]?.status == .merged)
        #expect(byID["T1"]?.worker?.provider == .claude && byID["T2"]?.worker?.provider == .codex)
        #expect(byID["T1"]?.review?.reviewer.provider == .codex && byID["T2"]?.review?.reviewer.provider == .claude)
        let pictures = byID["T2"]?.screenshots ?? []
        #expect(pictures.count > 0, "no pictures of the screen")
        #expect(FileManager.default.fileExists(atPath: repository + "/\(name)/Tally.swift"))
        #expect(try await git.head(repository) != initial)
        #expect(try await git.inspect(repository).isClean)
        let verify = try #require(config.verificationCommands.first)
        let result = await CommandRunner.run(verify, cwd: repository, environment: ProcessInfo.processInfo.environment,
                                             logURL: support.appendingPathComponent("final-check.log"),
                                             sandbox: CheckSandbox(supportDirectory: support.path).use(verify.effectiveSandbox(setup: false)))
        #expect(result.passed, "the merged app doesn't pass its check: \(result.error ?? "")")
    }
}

import Foundation
import Testing
@testable import PlatformKit

@Suite struct SmallJobTests {
    @Test func aJobBlockBecomesAOneTaskPlanAndLeavesTheReply() throws {
        let reply = """
        The title says "Platfrom". That's a one-line fix.

        ```platform-job
        {"title": "Fix the README title", "description": "README.md line 1 says Platfrom; make it Platform.",
         "acceptanceCriteria": ["README.md's first heading reads Platform"], "kind": "quick", "startHere": ["README.md", "/etc/passwd"],
         "changes": ["README.md"]}
        ```
        """
        let (text, job) = SmallJob.extract(reply)
        #expect(text == "The title says \"Platfrom\". That's a one-line fix.")
        let plan = try SmallJob.plan(try #require(job), agent: .claude)
        #expect(plan.goal == "Fix the README title" && plan.tasks.count == 1)
        let task = try #require(plan.tasks.first)
        #expect(task.id == "T1" && task.agent == .claude && task.kind == .quick)
        #expect(task.acceptanceCriteria == ["README.md's first heading reads Platform"])
        // Pointers stay inside the repository, as in any plan.
        #expect(task.startHere == ["README.md"])
        #expect(task.changes == ["README.md"])

        // A reply without a block is left as it is.
        #expect(SmallJob.extract("Just an answer.") == ("Just an answer.", nil))
    }

    @Test func aJobIsCheckedLikeAnyPlan() {
        // No acceptance criteria, an unknown key, a kind that doesn't exist, prose instead of JSON: all rejected.
        for json in [#"{"title": "t", "description": "d", "acceptanceCriteria": []}"#,
                     #"{"title": "t", "description": "d", "acceptanceCriteria": ["a"], "agent": "codex"}"#,
                     #"{"title": "t", "description": "d", "acceptanceCriteria": ["a"], "kind": "magic"}"#,
                     #"{"title": "", "description": "d", "acceptanceCriteria": ["a"]}"#,
                     "fix the title"] {
            #expect(throws: (any Error).self, "\(json)") { try SmallJob.plan(json, agent: .codex) }
        }
    }
}

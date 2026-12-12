#if DEBUG
import Foundation
import PlatformKit

/// Sample data for screenshots of a Debug build launched with `-demo` (`-demo-plan` adds a plan waiting for approval).
enum DemoData {
    static func make(now: Date = Date()) -> (PairedMac, RemoteBoard) {
        let mac = PairedMac(name: "Studio Mac", publicKey: Data(repeating: 0x5A, count: 32), hosts: ["192.168.1.24"], port: 52731,
                            pairedAt: now.addingTimeInterval(-86_400 * 3))
        let claude = ModelSelection(provider: .claude, model: "opus", effort: "high")
        let codex = ModelSelection(provider: .codex, model: "gpt-5.5-codex", effort: "high")
        let definitions = [
            TaskDefinition(id: "T1", title: "Add the notes store with SQLite", description: "A NotesStore backed by SQLite with migrations.",
                           agent: .claude, acceptanceCriteria: ["Notes survive a relaunch", "Migrations run once"]),
            TaskDefinition(id: "T2", title: "Sync notes across devices", description: "CloudKit sync for the notes store.",
                           agent: .codex, acceptanceCriteria: ["Edits on one device appear on the other"]),
            TaskDefinition(id: "T3", title: "Search notes as you type", description: "Full-text search over titles and bodies.",
                           agent: .claude, acceptanceCriteria: ["Results update on each keystroke", "Matches are highlighted"]),
            TaskDefinition(id: "T4", title: "Export a note as PDF", description: "Share sheet action that renders the note to PDF.",
                           agent: .codex, acceptanceCriteria: ["Images and headings keep their layout"]),
            TaskDefinition(id: "T5", title: "Tag notes and filter by tag", description: "Tags on notes and a tag filter in the sidebar.",
                           agent: .claude, acceptanceCriteria: ["A note can have several tags", "Filtering is instant"]),
            TaskDefinition(id: "T6", title: "Widget with the latest note", description: "A Home Screen widget.", agent: .claude,
                           acceptanceCriteria: ["Updates when a note changes"]),
        ]
        let planID = UUID()
        var ledger = Ledger(projectID: "demo", repositoryPath: "/Users/demo/orbit-notes", targetBranch: "main")
        ledger.plans = [ApprovedPlan(id: planID, plan: TaskPlan(goal: "Make Orbit Notes a complete notes app: storage, sync, search, export, tags and a widget.",
                                                               tasks: definitions),
                                     approvedAt: now.addingTimeInterval(-7200), initialCommit: "a1b2c3d", expectedTargetHead: "a1b2c3d",
                                     targetBranch: "main", configHash: "", ledgerRevision: 1, workerModels: [:], status: .active,
                                     mergeWhenReady: true)]
        ledger.activePlanID = planID
        let statuses: [TaskStatus] = [.merged, .merged, .merged, .readyToMerge, .running, .queued]
        ledger.tasks = zip(definitions, statuses).map { definition, status in
            var task = AgentTask(definition: definition, planID: planID, status: status)
            let worker = definition.agent == .claude ? claude : codex
            task.worker = worker
            switch status {
            case .merged:
                task.attempts = [TaskAttempt(number: 1, worker: worker, startedAt: now.addingTimeInterval(-6000),
                                             finishedAt: now.addingTimeInterval(-5000), outcome: .passed)]
            case .readyToMerge:
                task.attempt = 2
                task.attempts = [
                    TaskAttempt(number: 1, worker: worker, startedAt: now.addingTimeInterval(-4200), finishedAt: now.addingTimeInterval(-3300),
                                outcome: .changesRequested, note: "Review: headings lost their size in the PDF."),
                    TaskAttempt(number: 2, worker: worker, startedAt: now.addingTimeInterval(-3200), finishedAt: now.addingTimeInterval(-2400),
                                outcome: .passed),
                ]
                task.review = TaskReview(reviewer: claude, verdict: .approve,
                                         summary: "Export works and keeps the layout. One thing worth a look before merging.",
                                         issues: ["Very long notes render as a single page; check that pages break."],
                                         followUps: ["Add a test for notes with more than 50 images."])
                task.changedFiles = ["OrbitNotes/Export/PDFExporter.swift", "OrbitNotes/Views/NoteView.swift",
                                     "OrbitNotesTests/PDFExporterTests.swift"]
            case .running:
                task.attempts = [TaskAttempt(number: 1, worker: worker, startedAt: now.addingTimeInterval(-600))]
            default:
                break
            }
            return task
        }

        var board = RemoteBoard()
        board.ledger = ledger
        board.hasSnapshot = true
        board.status = EngineStatus(repositoryPath: "/Users/demo/orbit-notes", currentBranch: "main",
                                    agents: [AgentHealth(provider: .claude, displayName: "Claude Code", executablePath: "/usr/local/bin/claude",
                                                         version: "2.4.1", hasAdapter: true, available: true),
                                             AgentHealth(provider: .codex, displayName: "Codex", executablePath: "/usr/local/bin/codex",
                                                         version: "0.98.0", hasAdapter: true, available: true)],
                                    activity: "Running T5 · Claude Code")
        let threadID = UUID()
        board.workspace = ChatWorkspace(threads: [ChatThread(id: threadID, title: "Orbit Notes roadmap", messageCount: 4)],
                                        activeThreadID: threadID)
        board.chat = [
            ChatMessage(role: .user, text: "What's left before we can ship a beta?", timestamp: now.addingTimeInterval(-9000)),
            ChatMessage(role: .assistant, text: "Storage and sync are the foundation, so they go first. After that:\n\n"
                        + "- **Search** as you type\n- **PDF export** from the share sheet\n- **Tags** with a sidebar filter\n"
                        + "- A **widget** with the latest note\n\n| Area | Risk |\n|---|---|\n| Sync | conflicts |\n| Export | long notes |\n\n"
                        + "I asked Codex to check the sync approach; it agrees CloudKit fits.",
                        timestamp: now.addingTimeInterval(-8900), provider: .claude),
            ChatMessage(role: .user, text: "Make that a plan.", timestamp: now.addingTimeInterval(-8000)),
            ChatMessage(role: .assistant, text: "Here's a six-task plan. Each task runs in its own worktree, is checked, then reviewed by the other AI before it merges.",
                        timestamp: now.addingTimeInterval(-7900), provider: .claude),
        ]
        if ProcessInfo.processInfo.arguments.contains("-demo-plan") {
            board.proposedPlan = ProposedPlan(plan: TaskPlan(goal: "Add reminders to notes", tasks: [
                TaskDefinition(id: "T1", title: "Reminder model and scheduling", description: "", agent: .claude, acceptanceCriteria: []),
                TaskDefinition(id: "T2", title: "Reminder picker in the note editor", description: "", agent: .codex, acceptanceCriteria: []),
                TaskDefinition(id: "T3", title: "Notification actions: done and snooze", description: "", agent: .claude, acceptanceCriteria: []),
            ]), orchestrator: claude, requestText: "Add reminders", threadID: threadID,
            routed: ["T1": claude, "T2": codex, "T3": claude],
            check: PlanCheck(reviewer: codex, passed: true, summary: "The order works and each task can be checked on its own.", issues: []))
        }
        return (mac, board)
    }
}
#endif

import Foundation
import Testing
@testable import PlatformKit

/// Which chats in an app export most likely belong to a project.
struct ChatExportModelTests {
    @Test func linkedChatsWinOtherwiseDistinctiveWordsOfTheNameMatch() {
        let orbit = ChatExport.Project(id: "p1", name: "Orbit glasses project")
        let exam = ChatExport.Project(id: "p2", name: "Final exam")
        let export = ChatExport(path: "/x.zip", app: .claude, projects: [orbit, exam], chats: [
            ChatExport.Chat(id: "a", title: "Lens supplier", messageCount: 2, preview: "Which lens fits the ORBIT budget?"),
            ChatExport.Chat(id: "b", title: "Project plan for the week", messageCount: 2),
            ChatExport.Chat(id: "c", title: "Glasses hinge", messageCount: 2),
            ChatExport.Chat(id: "d", title: "Exam timetable", projectID: "p2", messageCount: 2),
        ])
        // "project" is too common to count; "orbit" and "glasses" do, in the title or the opening words.
        #expect(export.likelyChats(for: orbit).map(\.id) == ["a", "c"])
        // A project the export links chats to keeps just those.
        #expect(export.likelyChats(for: exam).map(\.id) == ["d"])
        #expect(ChatExport.distinctiveWords("The new plan for Orbit v2") == ["orbit"])
        #expect(export.likelyChats(for: ChatExport.Project(id: "p3", name: "")).isEmpty)
    }
}

import Foundation
import PlatformKit
import Testing
@testable import PlatformEngine

@Suite struct ArtifactTests {
    let thread = UUID()

    @Test func pagesDiagramsChartsAndSVGsAreFound() {
        let text = """
        ## Checkout flow

        ```mermaid
        flowchart LR
          A[Cart] --> B[Pay] --> C[Done]
        ```

        A quick prototype:
        ```html
        <!doctype html><html><head><title>Checkout prototype</title></head><body><button>Pay</button></body></html>
        ```

        ```chart
        {"type":"bar","title":"Conversion by step","labels":["a"],"series":[{"name":"s","values":[1]}]}
        ```

        ```html
        <b>just a snippet</b>
        ```

        ```svg
        <svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"></svg>
        ```

        ```swift
        let x = 1
        ```
        """
        let message = ChatMessage(role: .assistant, text: text, provider: .claude)
        let found = ArtifactExtractor.extract(message, threadID: thread, threadTitle: "Payments")
        #expect(found.map(\.kind) == [.diagram, .page, .chart, .svg])
        #expect(found.map(\.title) == ["Checkout flow", "Checkout prototype", "Conversion by step", "Checkout flow (2)"])
        #expect(found[1].id == "\(message.id.uuidString)-1")
        #expect(Set(found.map(\.id)).count == 4)
    }

    @Test func userMessagesAndUnfinishedBlocksAreNotArtifacts() {
        let user = ChatMessage(role: .user, text: "```mermaid\nflowchart LR\n A --> B --> C\n```")
        #expect(ArtifactExtractor.extract(user, threadID: thread, threadTitle: "t").isEmpty)
        let open = ChatMessage(role: .assistant, text: "```mermaid\nflowchart LR\n A --> B --> C")
        #expect(ArtifactExtractor.extract(open, threadID: thread, threadTitle: "t").isEmpty)
    }

    @Test func aLabelAboveTheBlockNamesIt() {
        let text = "## Design\n\n**Request flow**\n```mermaid\nsequenceDiagram\n  A->>B: hi\n```\n\nThe states:\n```mermaid\nstateDiagram-v2\n  [*] --> Open\n```"
        let found = ArtifactExtractor.extract(ChatMessage(role: .assistant, text: text), threadID: thread, threadTitle: "t")
        #expect(found.map(\.title) == ["Request flow", "The states"])
    }

    @Test func untitledArtifactsAreNamedAfterTheirChat() {
        let message = ChatMessage(role: .assistant, text: "```mermaid\nsequenceDiagram\n  A->>B: hi\n```")
        #expect(ArtifactExtractor.extract(message, threadID: thread, threadTitle: "Auth")[0].title == "Diagram in “Auth”")
    }
}

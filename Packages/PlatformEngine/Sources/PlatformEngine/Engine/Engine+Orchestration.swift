import Foundation
import PlatformKit

/// An AI that can take part in a chat: its selection and how to run it.
struct ChatSpeaker: Sendable {
    let selection: ModelSelection
    let adapter: any AgentAdapter
    let executable: String
    let version: String?
}

/// Everything one orchestrated reply needs, captured before the run starts.
struct OrchestratedChat: Sendable {
    let text: String
    let lead: ChatSpeaker
    let team: [ChatSpeaker]
    let history: [ChatMessage]
    let ledger: Ledger
    let context: String?
    let extras: [AgentProvider: PromptExtras]
    let general: Bool
    let root: String
    let timeout: Int
    let threadID: UUID
    let environment: [String: String]
    let paths: ProjectPaths
    let canPlan: Bool
    let roster: String
}

extension Engine {
    /// The orchestrator as the lead: it reads the message, decides which teammates to ask and what,
    /// runs those asks in parallel (read-only, out of sight), then writes the one answer the user sees.
    /// Returns true when it decided the message is work that needs a plan.
    func runOrchestrated(_ run: OrchestratedChat) async -> Bool {
        let lead = run.lead
        let leadName = lead.selection.provider.displayName
        let teamProviders = run.team.map(\.selection.provider)
        let leadExtras = run.extras[lead.selection.provider] ?? PromptExtras()

        // 1. The brief: whom to ask, what to ask, and whether this needs a plan.
        var brief = BriefValidator.Parsed(
            consult: teamProviders.map {
                BriefValidator.Ask(agent: $0, ask: "Give your own take on the user's latest message: the key points, where you would disagree, and anything the lead might miss.")
            },
            plan: false, reason: "Asked the whole team for input.")
        // "thanks", "hi", "perfect": nobody to consult and nothing to plan, so skip a whole AI call.
        if Self.isSmallTalk(run.text) {
            brief = BriefValidator.Parsed(consult: [], plan: false, reason: "")
        } else {
            await setReplying(lead.selection.provider, note: "Deciding who to ask")
            do {
                let prompt = try Prompts.brief(message: run.text, ledger: run.ledger, conversation: run.history, lead: leadName,
                                               roster: run.roster, canPlan: run.canPlan, context: run.context, extras: leadExtras,
                                               general: run.general)
                let efforts = agentHealth(lead.selection.provider)?.efforts(for: lead.selection.model) ?? []
                let runID = UUID()
                let result = await runAgent(AgentRunRequest(
                    runID: runID, adapter: lead.adapter, executable: lead.executable, role: .chat,
                    model: lead.selection.model, effort: Effort.clamp("low", to: efforts), prompt: prompt,
                    schema: Schemas.brief(agents: teamProviders.map(\.rawValue)),
                    cwd: run.root, environment: run.environment, timeout: .seconds(min(run.timeout, 240)),
                    runDirectory: run.paths.runDirectory(runID), cliVersion: lead.version
                )) { event in await self.forwardQuietEvent(event) }
                if result.outcome == .cancelled || Task.isCancelled {
                    postSystemMessage("Stopped.", threadID: run.threadID)
                    return false
                }
                if result.outcome == .success,
                   let parsed = try? BriefValidator.validate(result.structuredOutputJSON ?? result.finalText ?? "", team: teamProviders) {
                    brief = parsed
                }
            } catch {
                postSystemMessage("\(error)", threadID: run.threadID)
                return false
            }
        }
        if !run.canPlan { brief.plan = false }

        // 2. The asks, in parallel. Their replies stay with the orchestrator; the user sees them folded in.
        var consultations: [Consultation] = []
        var asks: [(BriefValidator.Ask, ChatSpeaker)] = []
        for ask in brief.consult {
            if let speaker = run.team.first(where: { $0.selection.provider == ask.agent }) { asks.append((ask, speaker)) }
        }
        if !asks.isEmpty {
            let names = asks.map { $0.1.selection.provider.displayName }.joined(separator: " and ")
            let note = asks.count == 1 ? "Asking \(names): \(asks[0].0.ask)" : "Asking \(names)"
            await setReplying(lead.selection.provider, note: note)
            var jobs: [(Int, ChatSpeaker, String, AgentRunRequest)] = []
            for (index, (ask, speaker)) in asks.enumerated() {
                let prompt: String
                do {
                    prompt = try Prompts.consult(message: run.text, ledger: run.ledger, conversation: run.history,
                                                 name: speaker.selection.provider.displayName, lead: leadName, ask: ask.ask,
                                                 context: run.context, extras: run.extras[speaker.selection.provider] ?? PromptExtras(),
                                                 general: run.general)
                } catch { continue }
                let runID = UUID()
                jobs.append((index, speaker, ask.ask, AgentRunRequest(
                    runID: runID, adapter: speaker.adapter, executable: speaker.executable, role: .chat,
                    model: speaker.selection.model, effort: speaker.selection.effort, prompt: prompt, schema: nil,
                    cwd: run.root, environment: run.environment, timeout: .seconds(run.timeout),
                    runDirectory: run.paths.runDirectory(runID), cliVersion: speaker.version
                )))
            }
            consultations = await withTaskGroup(of: (Int, Consultation).self) { group in
                for (index, speaker, ask, request) in jobs {
                    group.addTask {
                        let result = await self.runAgent(request) { event in await self.forwardQuietEvent(event) }
                        let ok = result.outcome == .success && !(result.finalText ?? "").isEmpty
                        let reply = ok ? (result.finalText ?? "")
                            : result.outcome == .timeout ? "Timed out." : (result.error ?? "Failed.")
                        return (index, Consultation(provider: speaker.selection.provider, model: speaker.selection.model,
                                                    effort: speaker.selection.effort, ask: ask, reply: reply, failed: ok ? nil : true))
                    }
                }
                var done: [(Int, Consultation)] = []
                for await item in group { done.append(item) }
                return done.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        if Task.isCancelled {
            postSystemMessage("Stopped.", threadID: run.threadID)
            return false
        }

        // 3. The one answer.
        let heard = consultations.filter { $0.failed != true }.map(\.provider.displayName)
        await setReplying(lead.selection.provider, note: heard.isEmpty ? "Writing the answer" : "Writing the answer with \(heard.joined(separator: " and "))'s input")
        let prompt: String
        do {
            prompt = try Prompts.orchestratedAnswer(message: run.text, ledger: run.ledger, conversation: run.history, lead: leadName,
                                                    roster: run.roster, consultations: consultations, willPlan: brief.plan,
                                                    context: run.context, extras: leadExtras, general: run.general)
        } catch {
            postSystemMessage("\(error)", threadID: run.threadID)
            return false
        }
        let runID = UUID()
        let result = await runAgent(AgentRunRequest(
            runID: runID, adapter: lead.adapter, executable: lead.executable, role: .chat,
            model: lead.selection.model, effort: lead.selection.effort, prompt: prompt, schema: nil,
            cwd: run.root, environment: run.environment, timeout: .seconds(run.timeout),
            runDirectory: run.paths.runDirectory(runID), cliVersion: lead.version
        )) { event in await self.forwardOrchestratorEvent(event, planning: false) }
        switch result.outcome {
        case .success:
            let (text, job) = SmallJob.extract(result.finalText ?? "")
            let answer = ChatMessage(role: .assistant, text: text, provider: lead.selection.provider,
                                     consultations: consultations.isEmpty ? nil : consultations,
                                     orchestration: brief.reason.isEmpty ? nil : brief.reason)
            appendChat(answer, threadID: run.threadID)
            if !brief.plan {
                handleCommandAsks(in: [answer], threadID: run.threadID)
                if run.canPlan, let job { await proposeJob(job, from: lead.selection, request: run.text, threadID: run.threadID) }
            }
            return brief.plan
        case .cancelled:
            postSystemMessage("Stopped.", threadID: run.threadID)
        case .timeout:
            postSystemMessage("\(leadName) timed out. \(result.error ?? "")", threadID: run.threadID)
        default:
            postSystemMessage("\(leadName) failed: \(result.error ?? "unknown error")", threadID: run.threadID)
        }
        return false
    }

    /// Short acknowledgements and thanks: answered directly, with no brief.
    static func isSmallTalk(_ text: String) -> Bool {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" })
        guard words.count <= 4, text.count <= 32 else { return false }
        // Never "yes", "ok", "sure" or "do it": after a proposal those are a go-ahead to plan.
        let small: Set<String> = ["hi", "hey", "hello", "thanks", "thank", "you", "thx", "ty", "cool", "nice", "great",
                                  "perfect", "awesome", "bye", "lol"]
        return !words.isEmpty && words.allSatisfy { small.contains(String($0)) }
    }

    /// Runs whose output is for the orchestrator only: logged, never streamed into the chat.
    func forwardQuietEvent(_ event: AgentEvent) {
        emit(.agentEvent(taskID: nil, event))
    }

    /// The team as the orchestrator sees it: each AI, its model and effort, and the kinds of work the
    /// routing table gives it.
    func teamRoster(lead: ModelSelection, team: [ModelSelection], ledger: Ledger?) -> String {
        let routing = project?.config.routing ?? WorkRouting.recommended(agents: status.agents)
        func strengths(_ provider: AgentProvider) -> String {
            let kinds = routing.routes.filter { $0.worker.provider == provider }.map { $0.kind.title.lowercased() }
            return kinds.isEmpty ? "" : "; routed here for \(kinds.joined(separator: ", "))"
        }
        var lines = ["- \(describe(lead)) (you, the orchestrator\(strengths(lead.provider)))"]
        lines += team.map { "- \(describe($0))\(strengths($0.provider).isEmpty ? "" : " (" + strengths($0.provider).dropFirst(2) + ")")" }
        if let ledger, let record = trackRecordBlock(ledger) { lines.append(record) }
        return lines.joined(separator: "\n")
    }
}

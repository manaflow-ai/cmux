import CmuxHomeCore
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

/// Decode only authenticated tell tools (with the prompt's `_meta.cmux.sender`) and the Chief producer's report-note namespace.
nonisolated enum HomeAgentRunMapping {
    static func run(_ run: ConversationRunSummary, conversation: String, steps: [ConversationRunRows.Step],
                    author: (String) -> ParticipantID) -> HomeAgentRun {
        HomeAgentRun(conversation: ConversationID(conversation), id: run.id, author: author(run.author),
                     turn: run.turn.map { IdempotencyKey($0) }, answers: (run.answers ?? []).map { MessageID($0) },
                     threadRoot: run.threadRoot.map { MessageID($0) }, revision: run.rev ?? 0, messages: steps.flatMap { step -> [HomeAgentRun.Message] in
            let date = Date(timeIntervalSince1970: (step.at ?? step.tool?.startedAt ?? run.startedAt ?? 0) / 1000)
            if let spawned = spawned(step) {
                // A spawn is the Chief's first message to each agent it started: its task (with the `Title:` line
                // the agent's pill and chat are named by; user 2026-11-04, msg 21664).
                return spawned.map { peer, task, queued, failed in
                    HomeAgentRun.Message(id: "\(step.id):\(peer)", sequence: step.seq ?? 0, revision: step.rev ?? 0, peer: peer,
                                         outgoing: true, text: task, date: date, sender: step.tool?.input?.sender, queued: queued,
                                         failed: failed)
                }
            }
            let peer: String, text: String, outgoing: Bool
            var sender: String?
            var queued = false
            var failed = false
            if step.kind == "tool", let tool = step.tool,
               (["tell", "optchat.tell", "mcp__optchat__tell"].contains(tool.name) || tool.input?.isTellEnvelope == true),
               let id = tool.input?.id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let message = tool.input?.message {
                var body = message
                let reason = tool.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                // A successful tool invocation can refuse delivery (cancelled agent, deleted VM).
                let refused = reason == "outcome: refused" || reason.hasPrefix("outcome: refused.")
                failed = step.status == "failed" || tool.status == "failed" || refused || Self.isToolError(reason)
                if failed, let failureLabel = StatusIndicatorState.error.shortLabel {
                    body += reason.isEmpty ? "\n[\(failureLabel)]" : "\n[\(failureLabel): \(reason)]"
                }
                (peer, text, outgoing) = (id, body, true)
                sender = tool.input?.sender
                // A tell to an agent still in the Chief's queue waits with it (optchat-chief: "outcome: queued.").
                queued = reason == "outcome: queued" || reason.hasPrefix("outcome: queued.")
            } else if step.kind == "note", step.id.hasPrefix("report:"), let body = step.text,
                      body.hasPrefix("["), let end = body.range(of: "] ") {
                peer = String(body.dropFirst().prefix(upTo: end.lowerBound))
                text = String(body[end.upperBound...])
                outgoing = false
            } else {
                return []
            }
            return [HomeAgentRun.Message(id: step.id, sequence: step.seq ?? 0, revision: step.rev ?? 0,
                                         peer: peer, outgoing: outgoing, text: text, date: date, sender: sender,
                                         queued: queued, failed: failed)]
        })
    }

    /// A tell's answer that is the Chief's tool error, though the harness ended the call `completed`: `error: …`
    /// (optchat-chief fold.rs) or the brain's own refusal (`no subagent a12`, `tell: …`, brain/spawns.rs).
    static func isToolError(_ output: String) -> Bool {
        let lower = output.lowercased()
        return lower.hasPrefix("error:") || lower.hasPrefix("no subagent ") || lower.hasPrefix("tell: ")
    }

    /// A finished `spawn` step's agents, their tasks, whether each waits in the Chief's queue and whether it failed
    /// to start: its answer has one `- a<N>: …` line per task, in task order, whether it started, was queued
    /// (`- a<N>: queued (…)`) or failed (`- a<N>: did not start (…)`, optchat-chief subagents.rs). Nil for any other step, a spawn with
    /// no answer yet, or an answer whose lines name a different count of agents than it had tasks (a wrong name is
    /// worse than none).
    private static func spawned(_ step: ConversationRunRows.Step) -> [(peer: String, task: String, queued: Bool, failed: Bool)]? {
        guard step.kind == "tool", let tool = step.tool, let tasks = tool.input?.tasks, !tasks.isEmpty,
              ["spawn", "optchat.spawn", "mcp__optchat__spawn"].contains(tool.name) || tool.input?.isSpawnEnvelope == true,
              let output = tool.output else { return nil }
        let ids = output.split(separator: "\n").compactMap { line -> (id: String, queued: Bool, failed: Bool)? in
            guard line.hasPrefix("- a"), let colon = line.firstIndex(of: ":") else { return nil }
            let id = line[line.index(line.startIndex, offsetBy: 2)..<colon]
            guard id.count > 1, id.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            let outcome = line[line.index(after: colon)...].drop { $0 == " " }
            return (String(id), outcome == "queued" || outcome.hasPrefix("queued ") || outcome.hasPrefix("queued("),
                    outcome.hasPrefix("did not start"))
        }
        guard ids.count == tasks.count else { return nil }
        return zip(ids, tasks).map { ($0.id, $1, $0.queued, $0.failed) }
    }
}

import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// The person's message into a running turn (a steer: a mux `user_message` with `steer: true`), as the React pane
/// draws it (conversation/turns.ts `supersededFooters`, `foldSegments` in order, `steerDialogueIn`; hq
/// docs/design/transcript-steer-and-fold-order.md). The message ends a stretch of the turn: that stretch gets an older
/// turn's footer (Copy, Fork, Read aloud, More) over the bubble, and the turn goes on under it. Its reply's words after
/// the agent read the message (`steer_read`) start a new row under the bubble, as React's do (direct.ts: the read
/// ends the row; straddledReply.test.ts #45049). At the turn's end the person's messages and the reply over each stay
/// in sight: a stretch that ran something folds under its own "Worked for", and the turn's fold takes only the
/// stretch after the last message, timed from it.
///
/// Dogfood on 534fcb5 (a Codex reply steered mid-sentence): the turn's end folded the person's message, and the reply
/// over it, into its "Worked for".
nonisolated extension AgentPaneMetalRecords {
    /// The person's message `id` (record `seq`) into the running turn at `at` (ms): the footer of the stretch it ends
    /// (when that said or ran something; React's `superseded-<promptId>`, keyed `key`; its Fork forks through the record
    /// before the message), then its bubble (added by the caller).
    mutating func steered(id: String, key: String, seq: String, at: Double?) -> [Op] {
        defer { steers.append((id, at ?? 0)) }
        guard let running = turn else { return [] }
        let from = steers.last.flatMap { steer in items.lastIndex { $0.id == steer.id }.map { $0 + 1 } } ?? running.start
        guard from < items.count else { return [] }
        let stretch = items[from...].map { parts[$0.id] ?? $0 }.filter { !AgentPaneMetalReceived.isPart($0) }
        let reply = stretch.last { $0.role == .assistant && $0.kind == .text }
        guard reply != nil || stretch.contains(where: { $0.kind == .tool || $0.kind == .diff }) else { return [] }
        // Under the reply it ends on, the room a reply's footer keeps (``fold``); an older footer draws at rest.
        let tail = reply.map { String(decoding: $0.text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        let pad = reply.map { items.last?.id == $0.id } == true && !(tail?.hasSuffix("```") == true || tail?.hasSuffix("~~~") == true)
        let fields = ["footer-rest"] + (pad ? ["pad"] : []) + Self.footerButtons(reply: reply, work: stretch, seq: Int(seq).map { "\($0 - 1)" } ?? seq)
        let footer = TranscriptItem(id: "superseded-" + key, role: .assistant, kind: .tool,
                                    title: MacAgentPaneMarks.card + fields.joined(separator: MacAgentPaneMarks.field), text: [])
        return [add(footer)]
    }

    /// At the turn's end, each stretch a person's message ended: one that ran something folds under its own closed
    /// "Worked for" (from the stretch's start to the message), the reply over the message in sight under it, then its
    /// footer and the message. The last stretch's first row and start time, which the turn's own fold takes.
    mutating func foldStretches(_ running: (start: Int, at: Double)) -> (start: Int, at: Double) {
        defer { steers = [] }
        var start = running.start, from = running.at
        for steer in steers {
            guard start <= items.count, let bubble = items[start...].firstIndex(where: { $0.id == steer.id }) else { continue }
            let end = bubble > start && items[bubble - 1].id.hasPrefix("superseded-") ? bubble - 1 : bubble
            let work = items[start..<end].map { parts[$0.id] ?? $0 }
            let reply = work.last { $0.role == .assistant && $0.kind == .text && !AgentPaneMetalReceived.isPart($0) }
            let folded = work.filter { $0.id != reply?.id }
            if folded.contains(where: { $0.kind != .thought }) {
                let rowID = "fold-" + steer.id
                let title = "Worked for " + Self.durationLabel((steer.at - from) / 1000)
                let row = TranscriptItem(id: rowID, role: .assistant, kind: .tool,
                                         title: title + (opened.contains(rowID) ? MacAgentPaneMarks.open : ""),
                                         status: .completed, text: [])
                for each in folded where parents[each.id] == nil { nest(each.id, under: rowID) }
                for each in folded { parts[each.id] = each }
                folds[rowID] = (start, folded.map(mark))
                items.replaceSubrange(start..<end, with: [row] + folded.map { shows($0.id) ? mark($0) : Self.stub($0) }
                    + (reply.map { [$0] } ?? []))
            }
            start = (items.firstIndex { $0.id == steer.id } ?? items.count - 1) + 1
            from = steer.at
        }
        return (start, from)
    }

    /// A footer's buttons (TurnFooter: Copy, Fork, Timeline when it ran tools, Read aloud with a reply, More).
    static func footerButtons(reply: TranscriptItem?, work: [TranscriptItem], seq: String) -> [String] {
        [reply.map { "copy:\($0.id)=action.copy" } ?? "copy-turn=action.copy", "fork:\(seq)=agent.fork"]
            + (work.contains { $0.kind == .tool || $0.kind == .diff } ? ["timeline=time.waiting"] : [])
            + (reply.map { ["speak:\($0.id)=media.audio", "more:\($0.id)=action.more"] } ?? ["more=action.more"])
    }

    /// formatDuration (turns.ts): whole seconds, floored; a minute or more as `Nm Ns`.
    static func durationLabel(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        return whole < 60 ? "\(whole)s" : "\(whole / 60)m \(whole % 60)s"
    }
}

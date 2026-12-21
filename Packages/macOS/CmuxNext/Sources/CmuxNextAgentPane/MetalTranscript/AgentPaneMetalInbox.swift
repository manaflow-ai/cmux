import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation

/// acpmux's inbox notice (hub/inbox.rs `render`, provenance kind `inbox_notice`): the prompt that tells the agent other
/// agents wrote it (`[inbox] New messages from other agents in 1 thread.` and a line per thread), as the React pane
/// draws it (inboxNotice.ts, laneNoticeBatches.ts `inboxChildren`, LaneNoticeBatch.tsx). Its text is the agent's; the
/// pane draws the messages its threads carry, each another agent's received line (``AgentPaneMetalReceived``): one
/// message is its own line, several are one "Received N messages" row that opens to their lines. A thread that holds
/// its messages whole (`messages`) gives a line each; one that does not, a line for its newest (`newest`, else
/// `preview`). A tool's notice thread gives only its newest. A notice naming no thread draws nothing. Each line is
/// the notice's record's time `at` (laneNoticeBatches.ts `inboxChildren`: `at: row.at`), so pointed at it shows its
/// age, grouped or not, as React's lines do (each one a MessageRow with ReceivedActions).
///
/// Not ported: a tool notice's own look (its detector, severity and title), notices next to each other joined into one
/// row (`mergeInboxNotices`), and leaving out a message the chat already drew (`keepDelivery`).
nonisolated enum AgentPaneMetalInbox {
    static func rows(_ provenance: [String: Any], text: String, id: String, at: Double? = nil) -> AgentPaneMetalReceived.Rows {
        var deliveries: [(sender: String, text: String)] = []
        for thread in provenance["threads"] as? [[String: Any]] ?? [] {
            let threadID = thread["threadId"] as? String ?? ""
            guard !threadID.isEmpty else { continue }
            let held = (thread["messages"] as? [[String: Any]] ?? []).compactMap { message -> (sender: String, text: String)? in
                guard let words = message["text"] as? String else { return nil }
                let named = (message["fromName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return (named ?? bare(message["from"] as? String ?? ""), words)
            }
            let tool = thread["notice"] is [String: Any]
            if !held.isEmpty {
                deliveries += tool ? Array(held.suffix(1)) : held
                continue
            }
            let senders = (thread["from"] as? [String] ?? []).map(bare).filter { !$0.isEmpty }
            let preview = (thread["preview"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            let words = thread["newest"] as? String ?? (preview.isEmpty ? previewFromText(text, threadID: threadID) : preview)
            deliveries.append((senders.last ?? "inbox", words))
        }
        var rows = AgentPaneMetalReceived.Rows()
        rows.notice = true
        guard !deliveries.isEmpty else { return rows }
        func message(_ delivery: (sender: String, text: String), id: String) {
            // A delivery's words are its prompt as the agent got them: no Details.
            AgentPaneMetalReceived.message(delivery.sender, body: delivery.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                           raw: delivery.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                           tone: AgentPaneMetalReceived.tone(delivery.sender), id: id, at: at, into: &rows)
        }
        if deliveries.count == 1 {
            message(deliveries[0], id: id)
            return rows
        }
        // Several: the group's mark is its one sender's, else the messages glyph (MessageGroupHead `groupSender`).
        let senders = Set(deliveries.map(\.sender))
        let tone = senders.count == 1 ? AgentPaneMetalReceived.tone(deliveries[0].sender) : -1
        let fields = ["received-group", "Received \(deliveries.count) messages", "\(tone)"]
        rows.items.append(TranscriptItem(id: id, role: .assistant, kind: .tool,
                                         title: MacAgentPaneMarks.card + fields.joined(separator: MacAgentPaneMarks.field),
                                         text: []))
        for (n, delivery) in deliveries.enumerated() {
            let child = "\(id)-m\(n)"
            message(delivery, id: child)
            rows.parents[child] = id
        }
        return rows
    }

    /// A sender's name without the mark an older acpmux put on a self-named one (senderIdentity.ts `bareSender`).
    private static func bare(_ name: String) -> String {
        name.replacingOccurrences(of: #"(?i)\s*\(self-declared, unauthenticated\)\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// A thread's line in the notice's text (`- [blocker] N new in LABEL from A: PREVIEW (thread KEY)`), its preview,
    /// for a notice logged before the provenance carried one.
    private static func previewFromText(_ notice: String, threadID: String) -> String {
        let end = " (thread \(threadID))"
        guard let line = notice.components(separatedBy: "\n").first(where: { $0.hasPrefix("- ") && $0.hasSuffix(end) }) else {
            return ""
        }
        let body = line.dropFirst(2).dropLast(end.count)
        guard let colon = body.range(of: ": ") else { return "" }
        return String(body[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
    }
}

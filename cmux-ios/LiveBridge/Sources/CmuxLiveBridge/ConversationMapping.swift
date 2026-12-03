import CmuxAgentQuestion
import CmuxConversationCore
import CmuxDomain
import CmuxMobileChief
import Foundation

/// Maps the old conversation values (`ConversationMessage` and its parts, `ChiefLive`,
/// `AgentQuestion`, the old `ChiefTurnFailure`) to the new app's.
enum ConversationMapping {
    /// One stored message. `mine` holds this account's participant ids; `failure` is
    /// the Mac's record of a failed turn at this message; `question` the question part it carries.
    static func message(
        _ old: ConversationMessage, mine: Set<String>, failure: OldTurnFailure?, question: AgentQuestion?
    ) -> ChiefMessage {
        let isMine = mine.contains(old.senderID)
        return ChiefMessage(
            id: old.id,
            seq: old.seq,
            clientID: old.clientMessageID,
            author: isMine ? .me : .chief,
            sentAt: old.sentAt,
            // The old layer shows a failed turn as "reply, then a sentence": the port carries the
            // reply alone and names the failure, so the screen words it.
            text: old.isUnsent ? "" : (failure?.reply ?? old.text),
            replyToID: old.replyToID,
            editedAt: old.editedAt,
            retractedAt: old.unsentAt,
            reactions: old.isUnsent ? [] : old.reactions.map { mark in
                ChiefReaction(author: mine.contains(mark.participantID) ? .me : .chief, tapback: mark.reaction.rawValue)
            },
            attachments: old.isUnsent ? [] : old.attachments.map(attachment),
            delivery: isMine ? delivery(old.delivery) : nil,
            failure: failure.map { self.failure($0.kind) },
            question: question.flatMap(self.question)
        )
    }

    static func delivery(_ old: ConversationDelivery?) -> ChiefMessageDelivery? {
        switch old {
        case .sending: .sending
        case .sent: .sent
        case .delivered: .delivered
        case let .read(at): .read(at)
        // A stored message did not fail; the port reports a failed send by throwing.
        case .failed, nil: nil
        }
    }

    static func attachment(_ old: ConversationAttachment) -> ChiefAttachment {
        let isImage = old.kind == .image
        return ChiefAttachment(
            id: old.id,
            kind: isImage ? .image : .file,
            name: old.file?.name ?? (isImage ? "Image" : old.kind == .audio ? "Audio" : "File"),
            mimeType: old.file?.mimeType ?? (isImage ? "image/jpeg" : old.kind == .audio ? "audio/mp4" : "application/octet-stream"),
            byteCount: old.file?.byteCount ?? Int64(old.localData?.count ?? 0),
            width: old.width,
            height: old.height,
            url: old.url,
            data: old.localData
        )
    }

    static func failure(_ kind: OldTurnFailure.Kind) -> ChiefTurnFailure {
        switch kind {
        case .modelUnreachable: .modelUnreachable
        case .modelBusy: .modelBusy
        case .modelSignIn: .modelSignIn
        case .other: .other
        }
    }

    /// A question as the port shows it: its first item (Chief asks one thing per question).
    static func question(_ old: AgentQuestion) -> ChiefQuestion? {
        guard let item = old.items.first else { return nil }
        let state: ChiefQuestion.State
        switch old.state {
        case .pending: state = .pending
        case let .answered(answer): state = .answered(answer.selections[item.id]?.optionIDs ?? [])
        case .cancelled: state = .cancelled
        }
        return ChiefQuestion(
            id: old.id,
            prompt: item.prompt,
            options: item.options.map { ChiefQuestion.Option(id: $0.id, label: $0.label, detail: $0.detail) },
            state: state
        )
    }

    /// The id of the message a question belongs to (`<message>#<part index>`).
    static func messageID(ofQuestion id: String) -> String {
        guard let mark = id.lastIndex(of: "#") else { return id }
        return String(id[..<mark])
    }

    /// The running turn, from the old live feed's newest frame.
    static func activity(_ live: ChiefLive) -> ChiefActivity {
        ChiefActivity(
            id: live.key,
            replyID: live.step.map { "\(live.key)\u{0}\($0)" },
            reply: live.text,
            isReplyTruncated: live.truncated,
            status: live.activity,
            since: live.since,
            steps: live.details.map { detail in
                ChiefActivity.Step(
                    id: detail.id,
                    kind: ChiefActivity.Step.Kind(rawValue: detail.kind.rawValue) ?? .note,
                    title: detail.title,
                    text: detail.text,
                    isRunning: detail.isRunning
                )
            }
        )
    }
}

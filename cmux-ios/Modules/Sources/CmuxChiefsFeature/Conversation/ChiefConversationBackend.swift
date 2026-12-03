import CmuxConversationCore
import CmuxDomain
import Foundation
import ImageIO
import Synchronization

/// A domain ``ChiefConversation`` as the conversation library's backend: the one place the
/// domain's conversation types meet CmuxConversation's.
///
/// The library asks from any context; the port lives on the main actor, so every call hops there.
/// It keeps nothing of the transcript: pages and events pass through, mapped
/// (``ChiefMessageMapper``).
final class ChiefConversationBackend: ConversationFileBackend, @unchecked Sendable {
    // Read on the main actor only (the port is main-actor isolated).
    private let conversation: any ChiefConversation
    /// The task that forwards the port's events, until `close()`.
    private let pump = Mutex<Task<Void, Never>?>(nil)
    /// The header's info as last served, for list-state answers.
    @MainActor private var info: ChiefConversationInfo?
    /// Failed turns by message id (``ChiefConversationModel`` offers Try Again for the newest).
    @MainActor private var failures: [String: ChiefTurnFailure] = [:]

    @MainActor
    init(_ conversation: any ChiefConversation) {
        self.conversation = conversation
    }

    /// The failed turn `messageID` reports, if it does.
    @MainActor
    func failure(messageID: String) -> ChiefTurnFailure? { failures[messageID] }

    @MainActor
    var conversationID: String? { info?.id }

    // MARK: Events and history

    func events() -> AsyncStream<ConversationBackendEvent> {
        let (stream, continuation) = AsyncStream<ConversationBackendEvent>.makeStream(bufferingPolicy: .unbounded)
        let task = Task { @MainActor [self] in
            for await event in conversation.events() {
                if let mapped = map(event) { continuation.yield(mapped) }
            }
            continuation.finish()
        }
        pump.withLock { running in
            running?.cancel()
            running = task
        }
        return stream
    }

    func close() {
        pump.withLock { running in
            running?.cancel()
            running = nil
        }
    }

    @MainActor
    private func map(_ event: ChiefConversationEvent) -> ConversationBackendEvent? {
        switch event {
        case let .connected(info, missedChanges):
            self.info = info
            return .connected(info: ChiefMessageMapper.info(info), meID: ChiefMessageMapper.meID, lagged: missedChanges)
        case .disconnected:
            return .disconnected(reason: "")
        case let .message(message, revision):
            return .message(convert(message), eventSeq: revision)
        case let .typing(isTyping):
            return .typing(participantID: ChiefMessageMapper.chiefID, isTyping: isTyping)
        case let .read(state):
            return .readState(ConversationReadState(lastReadSeq: state.lastReadSeq, unreadCount: state.unreadCount, headSeq: state.headSeq))
        case let .info(info):
            self.info = info
            return .conversationChanged(ChiefMessageMapper.info(info))
        }
    }

    /// The library's message for a domain one, remembering whether it reports a failed turn.
    @MainActor
    private func convert(_ message: ChiefMessage) -> ConversationMessage {
        if message.author == .chief {
            // Only the newest failure is ever asked for; a long session keeps a few.
            if failures.count > 64 { failures.removeAll() }
            failures[message.id] = message.retractedAt == nil ? message.failure : nil
        }
        return ChiefMessageMapper.message(message)
    }

    @MainActor
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        do throws(UserFacingError) {
            let page = try await conversation.history(before: beforeSeq, limit: limit)
            return ConversationHistoryPage(messages: page.messages.map(convert), hasMore: page.hasOlder)
        } catch {
            throw Self.refusal(error)
        }
    }

    // MARK: Sending

    @MainActor
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
        do throws(UserFacingError) {
            let sent = try await conversation.send(ChiefOutgoingMessage(
                clientID: draft.clientMessageID, text: draft.text, replyToID: draft.replyToID, attachmentIDs: draft.attachmentIDs
            ))
            return convert(sent)
        } catch {
            throw Self.refusal(error)
        }
    }

    @MainActor
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment {
        do throws(UserFacingError) {
            let ext = mimeType.split(separator: "/").last.map(String.init) ?? "jpeg"
            var stored = try await conversation.upload(data, name: "Image.\(ext)", mimeType: mimeType)
            if stored.width == 0 || stored.height == 0 {
                let size = ChiefMessageMapper.imageSize(data)
                stored.width = size.width
                stored.height = size.height
            }
            if stored.data == nil, stored.url == nil { stored.data = data }
            stored.kind = .image
            return ChiefMessageMapper.attachment(stored)
        } catch {
            throw Self.refusal(error)
        }
    }

    @MainActor
    func uploadFileAttachment(_ data: Data, info: ConversationFileInfo) async throws -> ConversationAttachment {
        do throws(UserFacingError) {
            var stored = try await conversation.upload(data, name: info.name, mimeType: info.mimeType)
            if stored.data == nil, stored.url == nil { stored.data = data }
            stored.kind = .file
            return ChiefMessageMapper.attachment(stored)
        } catch {
            throw Self.refusal(error)
        }
    }

    // MARK: Changing a message

    @MainActor
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage {
        do throws(UserFacingError) {
            return convert(try await conversation.react(to: messageID, with: reaction?.rawValue))
        } catch {
            throw Self.refusal(error)
        }
    }

    @MainActor
    func edit(messageID: String, text: String) async throws -> ConversationMessage {
        do throws(UserFacingError) {
            return convert(try await conversation.edit(messageID, text: text))
        } catch {
            throw Self.refusal(error)
        }
    }

    @MainActor
    func unsend(messageID: String) async throws -> ConversationMessage {
        do throws(UserFacingError) {
            return convert(try await conversation.retract(messageID))
        } catch {
            throw Self.refusal(error)
        }
    }

    // MARK: Typing, read, this phone's settings

    @MainActor
    func setTyping(_ isTyping: Bool) async {
        await conversation.setTyping(isTyping)
    }

    @MainActor
    func markRead(upToSeq: Int) async {
        await conversation.markRead(through: upToSeq)
    }

    /// Hide Alerts and Send Read Receipts are the Chief's; pin, Mark as Unread and Delete belong to
    /// the Chiefs list (``ChiefRepository``) and are refused here.
    @MainActor
    func updateListState(_ change: ConversationListStateChange) async throws -> ConversationInfo {
        guard var info, change.pinned == nil, change.pinOrder == nil, change.markedUnread == nil, change.deleted == nil else {
            throw ConversationBackendError(code: -32601, message: "list state unsupported")
        }
        do throws(UserFacingError) {
            if let muted = change.muted {
                try await conversation.setMuted(muted)
                info.isMuted = muted
            }
            if let receipts = change.sendReadReceipts {
                try await conversation.setSendsReadReceipts(receipts)
                info.sendsReadReceipts = receipts
            }
        } catch {
            throw Self.refusal(error)
        }
        self.info = info
        return ChiefMessageMapper.info(info)
    }

    /// A port's failure as the library reads one: its title is what a failed row says.
    private static func refusal(_ error: UserFacingError) -> ConversationBackendError {
        ConversationBackendError(code: -1, message: error.title)
    }
}

/// Domain conversation values as the library's. Pure.
enum ChiefMessageMapper {
    static let meID = "me"
    static let chiefID = "chief"
    /// The grey Chief's monogram is drawn on, as in the Chiefs the current app shows.
    static let chiefColorHex = "#636366"

    static func info(_ info: ChiefConversationInfo) -> ConversationInfo {
        ConversationInfo(
            id: info.id, title: info.title, kind: .direct,
            participants: [
                ConversationParticipant(id: meID, name: "You", initials: "", colorHex: "#8E8E93", isMe: true),
                ConversationParticipant(id: chiefID, name: info.title, initials: info.avatar, colorHex: chiefColorHex, isMe: false),
            ],
            listState: ConversationListState(pinned: true, pinOrder: 0, muted: info.isMuted, sendReadReceipts: info.sendsReadReceipts)
        )
    }

    static func message(_ message: ChiefMessage) -> ConversationMessage {
        let mine = message.author == .me
        let retracted = message.retractedAt != nil
        var shown = retracted ? "" : message.text
        // A failed turn reads as a plain sentence after what Chief had said.
        if !mine, !retracted, let failure = message.failure {
            shown = ChiefFailureText.display(reply: shown, failure: failure)
        }
        // Chief writes Markdown: links show their labels, **bold** draws bold, tables show as
        // columns. My own text stays as typed (Edit must get it back verbatim).
        var text = shown
        var runs: [ConversationTextRun] = []
        var links: [ConversationTextLink] = []
        var tables: [ConversationTextTable] = []
        if !mine {
            let linked = ConversationMarkdownLinks.extract(shown)
            let styled = ChiefMarkdownBold.render(linked.text, links: linked.links)
            let tabled = ConversationMarkdownTables.extract(styled.text, runs: styled.runs, links: styled.links)
            text = tabled.text
            runs = tabled.runs
            links = tabled.links
            tables = tabled.tables
        }
        return ConversationMessage(
            id: message.id, seq: message.seq, clientMessageID: message.clientID,
            senderID: mine ? meID : chiefID, sentAt: message.sentAt, text: text,
            replyToID: message.replyToID, editedAt: message.editedAt, unsentAt: message.retractedAt,
            reactions: retracted ? [] : message.reactions.compactMap { mark in
                ConversationReaction(rawValue: mark.tapback).map {
                    ConversationReactionMark(participantID: mark.author == .me ? meID : chiefID, reaction: $0)
                }
            },
            attachments: retracted ? [] : message.attachments.map(attachment),
            delivery: mine ? delivery(message.delivery) : nil,
            textRuns: runs, links: links, tables: tables
        )
    }

    static func delivery(_ delivery: ChiefMessageDelivery?) -> ConversationDelivery? {
        switch delivery {
        case .sending: .sending
        case .sent: .sent
        case .delivered: .delivered
        case let .read(date): .read(date)
        case nil: nil
        }
    }

    static func attachment(_ attachment: ChiefAttachment) -> ConversationAttachment {
        switch attachment.kind {
        case .image:
            ConversationAttachment(
                id: attachment.id, kind: .image, width: attachment.width, height: attachment.height,
                url: attachment.url, localData: attachment.data
            )
        case .file:
            ConversationAttachment(
                id: attachment.id, kind: .file, width: 0, height: 0, url: attachment.url, localData: attachment.data,
                file: ConversationFileInfo(name: attachment.name, mimeType: attachment.mimeType, byteCount: attachment.byteCount)
            )
        }
    }

    /// An image's pixel size from its header, without decoding it.
    static func imageSize(_ data: Data) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return (0, 0) }
        // Orientations 5 to 8 are turned a quarter: the shown size swaps.
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (height, width) : (width, height)
    }
}

/// What the conversation says for a failed turn, in place of the raw error.
enum ChiefFailureText {
    /// The sentence in Chief's bubble.
    static func sentence(_ failure: ChiefTurnFailure) -> String {
        switch failure {
        case .modelUnreachable: "Chief couldn't reach its model."
        case .modelBusy: "Chief's model is busy."
        case .modelSignIn: "Sign in to Chief's model on your Mac."
        case .other: "Chief couldn't finish this reply."
        }
    }

    /// The bar's title while the failed turn is Chief's newest message.
    static func barTitle(_ failure: ChiefTurnFailure) -> String {
        switch failure {
        case .modelUnreachable: "Chief couldn't reach its model"
        case .modelBusy: "Chief's model was too busy"
        case .modelSignIn: "Chief's model sign-in failed"
        case .other: "Chief didn't finish"
        }
    }

    /// The message as shown: what Chief had said, then the sentence.
    static func display(reply: String, failure: ChiefTurnFailure) -> String {
        let reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        return reply.isEmpty ? sentence(failure) : "\(reply)\n\n\(sentence(failure))"
    }
}

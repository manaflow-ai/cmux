import CmuxConversationCore
import CmuxMobileDesign
import Foundation

/// The App Review demo account's Chief: the Chief of its simulated "MacBook Pro" (`AppStore.loadReviewDemo`),
/// answering in the phone with written replies, the way that Mac's terminals answer with the scripted shell
/// (`MockTerminalSession`). Compiled into every build, shipping ones included, and used only for an account the
/// server marks with Stack's read-only `cmuxReviewDemoContent` (``ChiefSources/useReviewDemo(macName:)``).
///
/// It sends nothing anywhere: no network, no AI model, no Mac. So it asks for no AI consent (there is nothing to
/// share), and its first message says it is a demonstration. Without it the demo account's Chief had no Mac to
/// link and no Cloud (CloudGate), and sat offline, sending nothing (App Review, 2026-12-03).
public final class ReviewDemoChiefBackend: ConversationBackend, Sendable {
    public typealias Sleep = @Sendable (Duration) async -> Void
    private let engine: Engine

    /// The simulated Mac's Chief runs Chief's default engine, Claude Code: its info page names the AI
    /// service a default Chief uses (``ChiefSession/aiProviders``), as a real account's does. It still asks nothing.
    static let engineReport = ChiefEngineReport(engine: .init(harness: ChiefAIProviders.claude))

    /// `sleep` paces the replies (a no-op in tests); `now` stamps the first message.
    public init(identity: ChiefIdentity, now: Date = Date(),
                sleep: @escaping Sleep = { try? await Task.sleep(for: $0) }) {
        engine = Engine(identity: identity, now: now, sleep: sleep)
    }

    public func events() -> AsyncStream<ConversationBackendEvent> {
        let (stream, continuation) = AsyncStream<ConversationBackendEvent>.makeStream(bufferingPolicy: .unbounded)
        Task { await engine.connect(continuation) }
        return stream
    }

    public func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        await engine.history(beforeSeq: beforeSeq, limit: limit)
    }

    public func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
        await engine.send(draft)
    }

    public func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage {
        try await engine.update(messageID) { message, me in
            message.reactions.removeAll { $0.participantID == me }
            if let reaction { message.reactions.append(ConversationReactionMark(participantID: me, reaction: reaction)) }
        }
    }

    public func edit(messageID: String, text: String) async throws -> ConversationMessage {
        try await engine.update(messageID) { message, _ in message.text = text; message.editedAt = Date(); message.editCount += 1 }
    }

    public func unsend(messageID: String) async throws -> ConversationMessage {
        try await engine.update(messageID) { message, _ in message.text = ""; message.unsentAt = Date(); message.reactions = [] }
    }

    public func setTyping(_ isTyping: Bool) async {}

    public func markRead(upToSeq: Int) async {
        await engine.markRead(upToSeq)
    }

    public func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment {
        ConversationAttachment(id: "att_review_demo_\(UUID().uuidString)", kind: .image, width: 0, height: 0, url: nil, localData: data)
    }

    public func close() {
        Task { await engine.close() }
    }

    /// The replies, in order of the words they answer (first match wins); ``Script/fallback`` otherwise.
    enum Script {
        static let greeting = """
            Hi, I'm Chief on the demo MacBook Pro. This account is a demonstration: I answer with written \
            replies, and nothing you send leaves this \(CmuxMobileDevice.name). On your own Mac, Chief keeps an eye on your \
            workspaces and runs tasks for you. Try the Workspaces tab: the website, api-server and notes \
            workspaces each have a terminal you can type in.
            """

        static let replies: [(words: [String], reply: String)] = [
            (["terminal", "shell", "command", "run"],
             "Open Workspaces, then website: its terminal is the demo Mac's shell. Type a command such as git status and tap Send; the answer shows right there."),
            (["browser", "web", "page", "site", "tab"],
             "In the website workspace, tap Tabs, then the WebKit docs tab: the page opens in the app, as a browser tab on your Mac would."),
            (["workspace", "project", "mac"],
             "The demo MacBook Pro has three workspaces: website, api-server and notes. Workspaces lists them with their branches; tap one to open its terminal."),
            (["delete", "account"],
             "Settings, then the account row at the top, then Delete Account. It asks before it deletes anything."),
            (["hello", "hi", "hey", "what can you do", "help"],
             "On your own Mac I watch your workspaces, tell you when an agent needs you, and run what you ask in a terminal. Here on the demo Mac, the terminals and the browser tab in Workspaces are the place to try."),
        ]

        static let fallback =
            "This is the demo Mac, so I answer with written replies. The Workspaces tab has its terminals and its browser tab to try."

        static func reply(to text: String) -> String {
            let lower = text.lowercased()
            return replies.first { entry in entry.words.contains { lower.contains($0) } }?.reply ?? fallback
        }
    }

    actor Engine {
        let identity: ChiefIdentity
        let sleep: Sleep
        let conversationID = "conv_review_demo_chief"
        private var messages: [ConversationMessage]
        private var eventSeq = 0
        private var continuation: AsyncStream<ConversationBackendEvent>.Continuation?

        init(identity: ChiefIdentity, now: Date, sleep: @escaping Sleep) {
            self.identity = identity
            self.sleep = sleep
            messages = [ConversationMessage(
                id: "msg_review_demo_1", seq: 1, clientMessageID: "review-demo-1", senderID: identity.chiefID,
                sentAt: now.addingTimeInterval(-120), text: Script.greeting
            )]
        }

        private var headSeq: Int { messages.compactMap(\.seq).max() ?? 0 }

        func connect(_ continuation: AsyncStream<ConversationBackendEvent>.Continuation) {
            self.continuation = continuation
            continuation.yield(.connected(info: identity.info(id: conversationID), meID: identity.meID, lagged: false))
            continuation.yield(.readState(ConversationReadState(lastReadSeq: headSeq, unreadCount: 0, headSeq: headSeq)))
        }

        func close() {
            continuation?.finish()
            continuation = nil
        }

        func history(beforeSeq: Int?, limit: Int) -> ConversationHistoryPage {
            let eligible = messages.filter { message in beforeSeq.map { (message.seq ?? 0) < $0 } ?? true }
            let page = Array(eligible.suffix(limit))
            return ConversationHistoryPage(messages: page, hasMore: eligible.count > page.count)
        }

        private func emit(_ message: ConversationMessage) {
            eventSeq += 1
            continuation?.yield(.message(message, eventSeq: eventSeq))
        }

        private func store(_ message: ConversationMessage) {
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index] = message
            } else {
                messages.append(message)
            }
        }

        func send(_ draft: ConversationOutgoingDraft) -> ConversationMessage {
            if let existing = messages.first(where: { $0.clientMessageID == draft.clientMessageID }) { return existing }
            let seq = headSeq + 1
            let message = ConversationMessage(
                id: "msg_review_demo_\(seq)", seq: seq, clientMessageID: draft.clientMessageID, senderID: identity.meID,
                sentAt: Date(), text: draft.text, replyToID: draft.replyToID, delivery: .delivered,
                mentions: draft.mentions, textRuns: draft.textRuns, effect: draft.effect
            )
            store(message)
            emit(message)
            Task { await self.respond(to: message) }
            return message
        }

        /// Read, typing, then the written reply.
        func respond(to message: ConversationMessage) async {
            await sleep(.milliseconds(500))
            guard var read = messages.first(where: { $0.id == message.id }) else { return }
            read.delivery = .read(Date())
            store(read)
            emit(read)
            continuation?.yield(.typing(participantID: identity.chiefID, isTyping: true))
            await sleep(.milliseconds(1100))
            let seq = headSeq + 1
            let answer = ConversationMessage(
                id: "msg_review_demo_\(seq)", seq: seq, clientMessageID: "review-demo-\(seq)", senderID: identity.chiefID,
                sentAt: Date(), text: Script.reply(to: message.text)
            )
            store(answer)
            emit(answer)
            continuation?.yield(.typing(participantID: identity.chiefID, isTyping: false))
        }

        func update(_ messageID: String, _ change: (inout ConversationMessage, String) -> Void) throws -> ConversationMessage {
            guard var message = messages.first(where: { $0.id == messageID }) else {
                throw ConversationBackendError(code: 404, message: "unknown message")
            }
            change(&message, identity.meID)
            store(message)
            emit(message)
            return message
        }

        func markRead(_ seq: Int) {
            let head = headSeq
            let read = min(seq, head)
            let unread = messages.filter { ($0.seq ?? 0) > read && $0.senderID != identity.meID }.count
            continuation?.yield(.readState(ConversationReadState(lastReadSeq: read, unreadCount: unread, headSeq: head)))
        }
    }
}

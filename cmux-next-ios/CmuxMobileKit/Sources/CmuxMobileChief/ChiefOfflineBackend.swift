import CmuxConversationCore
import Foundation

/// Chief with no Mac to talk to (no link yet, or the Mac does not offer
/// Chief): an empty conversation that reports itself disconnected and refuses
/// to send. The real Chief is `ChiefDaemonBackend`; the scripted mock exists
/// only in DEBUG builds with mock content on.
public final class ChiefOfflineBackend: ConversationBackend, Sendable {
    public let reason: String
    /// The link to the Mac dropped and is coming back (not a Mac without Chief, nor no Mac): a send
    /// waits in Chief's outbox (``ChiefSendOutbox``) instead of being refused.
    public let waitsForLink: Bool
    /// The conversation as this phone knows it (its name and who is in it), so a conversation
    /// opened while its Mac is away still shows its header instead of a blank one.
    public let info: ConversationInfo?

    public init(reason: String = "Chief isn't connected to a Mac", info: ConversationInfo? = nil, waitsForLink: Bool = false) {
        self.reason = reason
        self.info = info
        self.waitsForLink = waitsForLink
    }

    /// -1: no link now, the send waits for it; -3: Chief is not there to take it (Not Delivered).
    private var error: ConversationBackendError { ConversationBackendError(code: waitsForLink ? -1 : -3, message: reason) }

    public func events() -> AsyncStream<ConversationBackendEvent> {
        let (stream, continuation) = AsyncStream<ConversationBackendEvent>.makeStream(bufferingPolicy: .unbounded)
        if let info { continuation.yield(.conversationChanged(info)) }
        continuation.yield(.disconnected(reason: reason))
        return stream
    }

    public func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        ConversationHistoryPage(messages: [], hasMore: false)
    }

    public func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { throw error }
    public func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw error }
    public func edit(messageID: String, text: String) async throws -> ConversationMessage { throw error }
    public func unsend(messageID: String) async throws -> ConversationMessage { throw error }
    public func setTyping(_ isTyping: Bool) async {}
    public func markRead(upToSeq: Int) async {}
    public func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw error }
    public func close() {}
}

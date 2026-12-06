import Foundation

/// What a backend reports to the store. A backend owns its transport,
/// reconnects on its own, and resumes from the last event it delivered.
public enum ConversationBackendEvent: Sendable {
    /// The session is (re)established. `lagged` means events were missed and
    /// cannot be replayed; the store must fetch from the newest page back to
    /// the oldest kept message, refreshing retained rows and missing history.
    case connected(info: ConversationInfo, meID: String, lagged: Bool)
    /// A created or changed message, at a per-conversation event sequence.
    /// Duplicates are possible; the store dedupes on `eventSeq`.
    case message(ConversationMessage, eventSeq: Int)
    case typing(participantID: String, isTyping: Bool)
    /// A Send Later message left the queue: cancelled, or sent (its sent
    /// message arrives as `.message` with the same client id). Scheduled
    /// messages themselves arrive as `.message` with `scheduledAt` set.
    case scheduledRemoved(id: String, clientMessageID: String?, eventSeq: Int)
    case disconnected(reason: String)
    /// The read marker moved (any device read or sent) or the session began.
    case readState(ConversationReadState)
    /// The conversation's metadata or list state changed (pin, Hide Alerts,
    /// Mark as Unread, delete), from this or another device.
    case conversationChanged(ConversationInfo)
}

public struct ConversationBackendError: Error, Sendable, Hashable, CustomStringConvertible {
    public var code: Int
    public var message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
}

/// The seam between the transcript and any chat backend (acpmux, the
/// conversation simulator, a cloud relay). Everything above it is
/// backend-agnostic.
public protocol ConversationBackend: AnyObject, Sendable {
    /// Starts the session. The stream lives until `close()`.
    func events() -> AsyncStream<ConversationBackendEvent>
    /// `beforeSeq == nil` returns the newest page. Messages ascend by seq.
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage
    /// Idempotent on `draft.clientMessageID`.
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage
    /// Replaces the text of one of my messages.
    func edit(messageID: String, text: String) async throws -> ConversationMessage
    /// Takes back one of my messages (Undo Send). The result carries `unsentAt`.
    func unsend(messageID: String) async throws -> ConversationMessage
    /// Replaces the text and its formatting (an empty `textRuns` clears it).
    func edit(messageID: String, text: String, textRuns: [ConversationTextRun]) async throws -> ConversationMessage
    func setTyping(_ isTyping: Bool) async
    func markRead(upToSeq: Int) async
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment
    func close()
    /// Applies a conversation list action and returns the updated conversation.
    func updateListState(_ change: ConversationListStateChange) async throws -> ConversationInfo
    /// Fetches rich link metadata for `url` (composer preview, tap to load).
    func linkPreview(for url: URL) async throws -> ConversationLinkPreview?
    /// Adds (`selected`) or takes back my vote for one poll choice.
    func votePoll(messageID: String, optionID: String, selected: Bool) async throws -> ConversationMessage
    /// Appends a choice to a poll.
    func addPollOption(messageID: String, text: String) async throws -> ConversationMessage

    // MARK: Send Later (defaults throw: a backend without server-side scheduling)

    /// Every waiting or failed Send Later message, earliest first.
    func scheduledMessages() async throws -> [ConversationMessage]
    /// Queues a message for the server to send at `date`. Idempotent on the client id.
    func scheduleSend(_ draft: ConversationOutgoingDraft, at date: Date) async throws -> ConversationMessage
    /// Moves a waiting (or failed) message to a new time.
    func reschedule(scheduledID: String, to date: Date) async throws -> ConversationMessage
    func cancelScheduled(scheduledID: String) async throws
    /// Sends a waiting (or failed) message now; returns the sent message.
    func sendScheduledNow(scheduledID: String) async throws -> ConversationMessage
}

/// A backend that reads the newest page while its session starts, in the same round trip, so the store's
/// first page needs no read of its own. Only the store's first load after `.connected` takes it, once;
/// `history` stays a fresh read for everyone else.
public protocol ConversationOpeningPageBackend: ConversationBackend {
    /// The newest `limit` messages read while the session started (all of them when the conversation has
    /// fewer), or nil when there is none, `limit` is more than was read, or a change came after it. The
    /// page is handed out at most once.
    func takeOpeningPage(limit: Int) async -> ConversationHistoryPage?
}

extension ConversationBackend {
    /// Backends without a conversation list reject list actions.
    public func updateListState(_ change: ConversationListStateChange) async throws -> ConversationInfo {
        throw ConversationBackendError(code: -32601, message: "list state unsupported")
    }
}

extension ConversationBackend {
    /// Backends without rich text drop the formatting.
    public func edit(messageID: String, text: String, textRuns: [ConversationTextRun]) async throws -> ConversationMessage {
        try await edit(messageID: messageID, text: text)
    }
}
/// Audio messages. Optional for backends: the defaults refuse, so a backend
/// without audio support keeps compiling and the UI reports the failure.
extension ConversationBackend {
    /// Uploads a recording. `waveform` holds peak levels in 0...1.
    public func uploadAudio(_ data: Data, mimeType: String, info: ConversationAudioInfo) async throws -> ConversationAttachment {
        if let audio = self as? any ConversationAudioBackend {
            return try await audio.uploadAudioRecording(data, mimeType: mimeType, info: info)
        }
        throw ConversationBackendError(code: -1, message: "audio messages are not supported")
    }

    /// Keeps an audio message that would otherwise expire on this device.
    public func keepAudio(messageID: String) async throws -> ConversationMessage {
        if let audio = self as? any ConversationAudioBackend {
            return try await audio.keepAudioMessage(messageID: messageID)
        }
        throw ConversationBackendError(code: -1, message: "audio messages are not supported")
    }

    /// The reader finished listening; the backend starts the expiry clock.
    public func audioPlayed(messageID: String) async {
        if let audio = self as? any ConversationAudioBackend {
            await audio.markAudioPlayed(messageID: messageID)
        }
    }
}

/// Backends that carry audio messages adopt this beside `ConversationBackend`.
public protocol ConversationAudioBackend: ConversationBackend {
    func uploadAudioRecording(_ data: Data, mimeType: String, info: ConversationAudioInfo) async throws -> ConversationAttachment
    func keepAudioMessage(messageID: String) async throws -> ConversationMessage
    func markAudioPlayed(messageID: String) async
}

public extension ConversationBackend {
    func linkPreview(for url: URL) async throws -> ConversationLinkPreview? { nil }
}

/// Conversation backgrounds (iOS 26 / macOS 26 Messages). Optional for
/// backends: the defaults refuse, and `supportsBackgrounds` hides the picker.
public protocol ConversationBackgroundBackend: ConversationBackend {
    /// Sets (or, with nil, removes) the shared background and returns the
    /// conversation. The service broadcasts it and writes the system line.
    func setConversationBackground(_ draft: ConversationBackgroundDraft?) async throws -> ConversationInfo
}

extension ConversationBackend {
    public var supportsBackgrounds: Bool { self is any ConversationBackgroundBackend }

    public func setBackground(_ draft: ConversationBackgroundDraft?) async throws -> ConversationInfo {
        if let backgrounds = self as? any ConversationBackgroundBackend {
            return try await backgrounds.setConversationBackground(draft)
        }
        throw ConversationBackendError(code: -32601, message: "backgrounds are not supported")
    }
}

public extension ConversationBackend {
    func votePoll(messageID: String, optionID: String, selected: Bool) async throws -> ConversationMessage {
        throw ConversationBackendError(code: -1, message: "polls unsupported")
    }

    func addPollOption(messageID: String, text: String) async throws -> ConversationMessage {
        throw ConversationBackendError(code: -1, message: "polls unsupported")
    }
}

public extension ConversationBackend {
    static var sendLaterUnsupported: ConversationBackendError {
        ConversationBackendError(code: -32601, message: "send later unsupported")
    }

    func scheduledMessages() async throws -> [ConversationMessage] { [] }
    func scheduleSend(_ draft: ConversationOutgoingDraft, at date: Date) async throws -> ConversationMessage {
        throw Self.sendLaterUnsupported
    }
    func reschedule(scheduledID: String, to date: Date) async throws -> ConversationMessage {
        throw Self.sendLaterUnsupported
    }
    func cancelScheduled(scheduledID: String) async throws { throw Self.sendLaterUnsupported }
    func sendScheduledNow(scheduledID: String) async throws -> ConversationMessage {
        throw Self.sendLaterUnsupported
    }
}

/// Focus and Notify Anyway. Optional: a backend without notification state
/// never reports silenced participants, so the UI never offers the action.
public protocol ConversationNotificationStateBackend: ConversationBackend {
    /// Notify Anyway for one of my quietly delivered messages. The result
    /// carries `notifiedAnyway`.
    func notifyAnywayAbout(messageID: String) async throws -> ConversationMessage
}

extension ConversationBackend {
    public func notifyAnyway(messageID: String) async throws -> ConversationMessage {
        if let backend = self as? any ConversationNotificationStateBackend {
            return try await backend.notifyAnywayAbout(messageID: messageID)
        }
        throw ConversationBackendError(code: -32601, message: "notify anyway unsupported")
    }
}

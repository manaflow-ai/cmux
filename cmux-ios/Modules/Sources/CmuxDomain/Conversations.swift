import Foundation
import Observation

// A Chief's conversation, as the screen reads and writes it: history read page by page from the
// newest message back, live changes as they happen, and what the person can do in it. No UI type
// appears here; the conversation screen (CmuxChiefsFeature) adapts these to the list it draws.

/// Who wrote a message of a Chief conversation.
public enum ChiefMessageAuthor: String, Sendable, Equatable, Codable {
    case me
    case chief
}

/// How far one of my messages has got. Chief's messages carry none.
public enum ChiefMessageDelivery: Sendable, Equatable, Codable {
    case sending
    case sent
    case delivered
    /// Chief read it, at that time when known.
    case read(Date?)
}

/// A picture or a file on a message.
public struct ChiefAttachment: Identifiable, Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable {
        case image
        case file
    }

    public var id: String
    public var kind: Kind
    /// The file's name with its extension.
    public var name: String
    public var mimeType: String
    public var byteCount: Int64
    /// Pixel size of an image; 0 for a file.
    public var width: Int
    public var height: Int
    /// Where the bytes are, when they are served by URL.
    public var url: URL?
    /// The bytes themselves, when the port already holds them (a Mac serves them by hash).
    public var data: Data?

    public init(
        id: String, kind: Kind, name: String, mimeType: String, byteCount: Int64 = 0,
        width: Int = 0, height: Int = 0, url: URL? = nil, data: Data? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.width = width
        self.height = height
        self.url = url
        self.data = data
    }
}

/// A tapback on a message.
public struct ChiefReaction: Sendable, Equatable, Codable {
    public var author: ChiefMessageAuthor
    /// `heart`, `thumbsup`, `thumbsdown`, `haha`, `exclamation`, `question`, or one emoji.
    public var tapback: String

    public init(author: ChiefMessageAuthor, tapback: String) {
        self.author = author
        self.tapback = tapback
    }
}

/// Why a Chief turn ended without a finished reply, by what the person can do about it. The raw
/// error never reaches a screen: it names hosts and ports and is written for an operator.
public enum ChiefTurnFailure: String, Sendable, Equatable, Codable, CaseIterable {
    /// The model could not be reached or failed: usually temporary.
    case modelUnreachable
    /// The model is up but out of capacity.
    case modelBusy
    /// The model refused Chief's sign-in.
    case modelSignIn
    case other
}

/// Something Chief asks the person, with the answers it offers.
public struct ChiefQuestion: Identifiable, Sendable, Equatable, Codable {
    public struct Option: Identifiable, Sendable, Equatable, Codable {
        public var id: String
        public var label: String
        public var detail: String?

        public init(id: String, label: String, detail: String? = nil) {
            self.id = id
            self.label = label
            self.detail = detail
        }
    }

    public enum State: Sendable, Equatable, Codable {
        case pending
        /// Answered with these options.
        case answered([Option.ID])
        /// Chief no longer needs the answer.
        case cancelled
    }

    public var id: String
    public var prompt: String
    public var options: [Option]
    public var state: State

    public init(id: String, prompt: String, options: [Option], state: State = .pending) {
        self.id = id
        self.prompt = prompt
        self.options = options
        self.state = state
    }

    public var isPending: Bool { state == .pending }
}

/// One message of a Chief conversation.
public struct ChiefMessage: Identifiable, Sendable, Equatable, Codable {
    public var id: String
    /// The message's place in the conversation: rises by one per message. Nil until the Chief's
    /// side has stored it.
    public var seq: Int?
    /// The id the sender made up for it, so a send that is tried twice is stored once.
    public var clientID: String?
    public var author: ChiefMessageAuthor
    public var sentAt: Date
    /// What was said. Chief writes Markdown; my text is as typed. For a failed turn, what Chief
    /// said before it failed (maybe nothing). A question's prompt is part of the text.
    public var text: String
    /// The message this one replies to.
    public var replyToID: String?
    public var editedAt: Date?
    /// Set when the sender took the message back: its text and attachments are gone.
    public var retractedAt: Date?
    public var reactions: [ChiefReaction]
    public var attachments: [ChiefAttachment]
    public var delivery: ChiefMessageDelivery?
    /// Chief's turn failed at this message.
    public var failure: ChiefTurnFailure?
    /// A question this message asks.
    public var question: ChiefQuestion?

    public init(
        id: String, seq: Int?, clientID: String? = nil, author: ChiefMessageAuthor, sentAt: Date, text: String,
        replyToID: String? = nil, editedAt: Date? = nil, retractedAt: Date? = nil,
        reactions: [ChiefReaction] = [], attachments: [ChiefAttachment] = [],
        delivery: ChiefMessageDelivery? = nil, failure: ChiefTurnFailure? = nil, question: ChiefQuestion? = nil
    ) {
        self.id = id
        self.seq = seq
        self.clientID = clientID
        self.author = author
        self.sentAt = sentAt
        self.text = text
        self.replyToID = replyToID
        self.editedAt = editedAt
        self.retractedAt = retractedAt
        self.reactions = reactions
        self.attachments = attachments
        self.delivery = delivery
        self.failure = failure
        self.question = question
    }
}

/// One page of a conversation's history. Messages ascend by `seq` (oldest first).
public struct ChiefHistoryPage: Sendable, Equatable {
    public var messages: [ChiefMessage]
    /// Whether messages older than this page exist.
    public var hasOlder: Bool

    public init(messages: [ChiefMessage], hasOlder: Bool) {
        self.messages = messages
        self.hasOlder = hasOlder
    }
}

/// A message the person sends.
public struct ChiefOutgoingMessage: Sendable, Equatable {
    /// Made up by the sender: sending the same one twice stores one message.
    public var clientID: String
    public var text: String
    public var replyToID: String?
    /// Attachments uploaded with ``ChiefConversation/upload(_:name:mimeType:)``.
    public var attachmentIDs: [String]

    public init(clientID: String, text: String, replyToID: String? = nil, attachmentIDs: [String] = []) {
        self.clientID = clientID
        self.text = text
        self.replyToID = replyToID
        self.attachmentIDs = attachmentIDs
    }
}

/// What the conversation's header and info page show.
public struct ChiefConversationInfo: Sendable, Equatable {
    public var id: String
    public var title: String
    /// Chief's avatar text: an emoji, or one or two letters.
    public var avatar: String
    /// Hide Alerts, on this phone.
    public var isMuted: Bool
    public var sendsReadReceipts: Bool

    public init(id: String, title: String, avatar: String = "C", isMuted: Bool = false, sendsReadReceipts: Bool = true) {
        self.id = id
        self.title = title
        self.avatar = avatar
        self.isMuted = isMuted
        self.sendsReadReceipts = sendsReadReceipts
    }
}

/// Where the read marker is: everything from Chief at or below `lastReadSeq` has been read.
public struct ChiefReadState: Sendable, Equatable {
    public var lastReadSeq: Int
    public var unreadCount: Int
    /// The newest message's `seq` when this was counted.
    public var headSeq: Int

    public init(lastReadSeq: Int, unreadCount: Int, headSeq: Int) {
        self.lastReadSeq = lastReadSeq
        self.unreadCount = unreadCount
        self.headSeq = headSeq
    }
}

/// A live change to a conversation, in the order it happened.
public enum ChiefConversationEvent: Sendable, Equatable {
    /// The conversation is reachable (again). `missedChanges`: changes were lost while it was
    /// not, and cannot be replayed: the reader reads the newest history again.
    case connected(ChiefConversationInfo, missedChanges: Bool)
    case disconnected
    /// A new message, or a new value for one already served (an edit, a tapback, a receipt).
    /// `revision` rises with every change of the conversation; the same change may arrive twice.
    case message(ChiefMessage, revision: Int)
    /// Chief is typing, for a Chief that reports no ``ChiefActivity``. One or the other.
    case typing(Bool)
    case read(ChiefReadState)
    /// The title, avatar or this phone's settings changed.
    case info(ChiefConversationInfo)
}

/// Whether the Chief can take messages now.
public enum ChiefAvailability: Sendable, Equatable {
    case connecting
    case ready
    /// The Chief's Mac is away and the phone reads its copy in Cloud: what is sent waits for the
    /// Mac. `reason` says so in plain words ("Ada's Mac Studio is offline").
    case macAway(reason: String)
    /// The Chief can't be reached. `reason` is in plain words; `canRetry` when trying again can
    /// help, `isRetrying` while a try is on its way.
    case unavailable(reason: String, canRetry: Bool, isRetrying: Bool)

    /// Whether history and live changes flow.
    public var isConnected: Bool {
        switch self {
        case .ready, .macAway: true
        case .connecting, .unavailable: false
        }
    }
}

/// What Chief is doing right now, while a turn runs. Never a message: the finished reply arrives
/// as one, and the turn's end clears this.
public struct ChiefActivity: Sendable, Equatable {
    /// One thing the turn did.
    public struct Step: Identifiable, Sendable, Equatable {
        public enum Kind: String, Sendable, Equatable {
            case thought
            case tool
            case note
        }

        public var id: String
        public var kind: Kind
        /// A tool's name; empty for a thought.
        public var title: String
        public var text: String
        public var isRunning: Bool

        public init(id: String, kind: Kind, title: String = "", text: String = "", isRunning: Bool = false) {
            self.id = id
            self.kind = kind
            self.title = title
            self.text = text
            self.isRunning = isRunning
        }
    }

    /// The turn. A new turn has a new id.
    public var id: String
    /// The reply being written, when one is: its id changes when the turn starts another reply.
    public var replyID: String?
    /// That reply's text so far.
    public var reply: String
    /// Older text of the reply was dropped: it starts mid-way.
    public var isReplyTruncated: Bool
    /// "Editing src/app.ts in sb-3"; nil before the turn says what it is doing.
    public var status: String?
    /// When that status began.
    public var since: Date?
    /// The turn's thoughts and tool calls so far, oldest first.
    public var steps: [Step]

    public init(
        id: String, replyID: String? = nil, reply: String = "", isReplyTruncated: Bool = false,
        status: String? = nil, since: Date? = nil, steps: [Step] = []
    ) {
        self.id = id
        self.replyID = replyID
        self.reply = reply
        self.isReplyTruncated = isReplyTruncated
        self.status = status
        self.since = since
        self.steps = steps
    }
}

/// One Chief's conversation.
///
/// Implementations are `@Observable`: a view that reads `availability`, `activity` or `draft`
/// redraws when they change. The transcript itself is never held here as a whole: it is read by
/// page (``history(before:limit:)``) and followed by event (``events()``), so a conversation of
/// any length costs the reader the same.
@MainActor
public protocol ChiefConversation: AnyObject, Observable {
    var chief: Chief { get }
    var availability: ChiefAvailability { get }
    /// The running turn, or nil when Chief is idle.
    var activity: ChiefActivity? { get }
    /// Text written and not sent. It outlives the screen, so a reopened Chief opens with it.
    var draft: String { get set }
    /// Whether what is sent here goes to third-party AI models (false for made-up data). The
    /// screen asks for the person's agreement before the first send when it does.
    var sharesWithAIProviders: Bool { get }

    /// Live changes from now on, starting with `.connected` once the Chief is reachable. Each
    /// call is its own subscription; it ends when its reader stops.
    func events() -> AsyncStream<ChiefConversationEvent>
    /// The `limit` messages before `seq` (nil: the newest), oldest first.
    func history(before seq: Int?, limit: Int) async throws(UserFacingError) -> ChiefHistoryPage

    func send(_ message: ChiefOutgoingMessage) async throws(UserFacingError) -> ChiefMessage
    /// Stores bytes to send as an attachment.
    func upload(_ data: Data, name: String, mimeType: String) async throws(UserFacingError) -> ChiefAttachment
    /// Sets (or, with nil, removes) my tapback on a message.
    func react(to messageID: ChiefMessage.ID, with tapback: String?) async throws(UserFacingError) -> ChiefMessage
    func edit(_ messageID: ChiefMessage.ID, text: String) async throws(UserFacingError) -> ChiefMessage
    /// Takes one of my messages back.
    func retract(_ messageID: ChiefMessage.ID) async throws(UserFacingError) -> ChiefMessage
    func setTyping(_ isTyping: Bool) async
    func markRead(through seq: Int) async

    /// Answers a question with some of its options, or with words of the person's own.
    func answer(_ questionID: ChiefQuestion.ID, options: [ChiefQuestion.Option.ID], text: String?) async throws(UserFacingError)
    /// Stops the running turn. False: nothing was running.
    func stop() async throws(UserFacingError) -> Bool
    /// Tries an unavailable Chief again. Does nothing while a try is on its way.
    func retryConnecting()
    /// With the Mac away: hands `text` to the account's Cloud Chief, with this chat's recent
    /// messages as context.
    func askCloudChief(_ text: String) async throws(UserFacingError)

    func setMuted(_ muted: Bool) async throws(UserFacingError)
    func setSendsReadReceipts(_ on: Bool) async throws(UserFacingError)
}

/// The account's Chief conversations: one per Chief, the same object each time it is asked for,
/// so a draft and a running turn survive leaving the screen.
@MainActor
public protocol ChiefConversations: AnyObject {
    func conversation(for chief: Chief) -> any ChiefConversation
}

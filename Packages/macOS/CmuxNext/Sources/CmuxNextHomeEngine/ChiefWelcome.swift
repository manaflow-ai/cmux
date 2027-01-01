public import CmuxNextDaemon
internal import CmuxNextHomeModel
public import Foundation

/// Chief's first messages on a fresh install: Chief greets the person, says what it can do, then
/// offers a background, each as its own iMessage bubble after its own typing dots (user, 2026-10-30;
/// "more spaced out, better animation timings", 2026-10-31). The three bubbles are one run, as in
/// Messages: 3 pt apart, and only the last has the tail (user, 2026-11-04).
///
/// The messages are stored as real messages from Chief in the Chief conversation, through the
/// owner's `conversation-import` (which keeps an author other than the person), so the Home
/// transcript draws them with its own iMessage bubbles and motion. Each message has a fixed client
/// id, and the owner skips a message whose author and client id it already holds, so a relaunch, a
/// second window or a retry never stores a second copy.
///
/// The pacing follows Messages: in the lab's lossless Messages recording (`springs.json`,
/// `transcript.typing` at 8.970 s, `transcript.receive` at 10.567 s) the typing bubble shows 1.6 s
/// before a short text lands, and the transcript itself draws the dots' entry (0.27 s scale, 0.35 s
/// fade), their exit (0.27 s) and the bubble's arrival (0.30 s). ``beats`` gives each message a quiet
/// pause (no dots: the window settles, or the person reads the bubble above) and a typing time that
/// grows with the text, so three short bubbles arrive one by one instead of two long ones at once.
///
/// ```swift
/// let welcome = ChiefWelcome(conversation: id, owner: owner, showsTyping: Motion.home.animatesLoops)
/// try await welcome.play { pause in await deadline(pause) }
/// ```
public nonisolated struct ChiefWelcome: Sendable {
    /// One message of the welcome and the time before it.
    public struct Beat: Sendable, Equatable {
        /// The message's fixed client id (the owner's duplicate check).
        public let clientID: String
        /// The message's text.
        public let text: String
        /// The pause before Chief starts typing, with no dots.
        public let quiet: Duration
        /// How long Chief's dots show before the message lands.
        public let typing: Duration
    }

    /// The conversation the welcome goes to: the person's only Chief's.
    public let conversation: String
    /// The Chief participant that writes it.
    public let author: String
    /// Whether Chief types before each message; false sends all of them at once.
    public let showsTyping: Bool
    private let owner: any ChiefWelcomeOwner
    private let text: String

    /// - Parameters:
    ///   - conversation: The Chief conversation's id.
    ///   - author: The Chief participant's id (the local Chief's `agent_mux` by default).
    ///   - owner: The conversation owner the dots and the messages go through.
    ///   - showsTyping: Whether Chief types first (`Motion.home.animatesLoops`). False (Reduce
    ///     Motion, or Home animation off): no dots and no pauses, the messages show at once.
    ///   - text: What Chief can do, with the person's current shortcuts; nil uses the introductory text.
    public init(conversation: String, author: String = DaemonHomeSource.chief.id, owner: any ChiefWelcomeOwner,
                showsTyping: Bool, text: String? = nil) {
        self.conversation = conversation
        self.author = author
        self.owner = owner
        self.showsTyping = showsTyping
        self.text = text ?? HomeStrings.chiefWelcomeAbout
    }

    /// The welcome's messages in order, each with its quiet pause and typing time (`welcome.beats`).
    /// - Parameter about: What Chief can do, with the person's shortcuts.
    /// - Returns: The greeting, `about`, then the background offer.
    static func beats(about: String) -> [Beat] {
        let reply = welcomeRule("welcome.beats", texts(about), fallback: HomeRules.WelcomeBeatsReply(beats: []))
        return reply.beats.map(Beat.init)
    }

    /// The localized texts of the welcome ops (`welcome/script.rs`), with `about`.
    private static func texts(_ about: String, showsTyping: Bool = false) -> HomeRules.WelcomeBeatsRequest {
        HomeRules.WelcomeBeatsRequest(hello: HomeStrings.chiefWelcomeHello, about: about,
                                      backgroundFormat: HomeStrings.chiefWelcomeBackgroundFormat, showsTyping: showsTyping)
    }

    /// The import that stores `beats`, dated `now` (`welcome.importRequest`).
    /// - Parameters:
    ///   - beats: The messages to store.
    ///   - now: The messages' time (the owner refuses a time in the future).
    /// - Returns: One request with the messages in order.
    public func request(_ beats: [Beat], now: Date) -> ConversationImportRequest {
        let input = HomeRules.WelcomeImportRequest(conversation: conversation, author: author, beats: beats.map(\.wire),
                                                   now: now.timeIntervalSince1970)
        let reply = welcomeRule("welcome.importRequest", input,
                                fallback: HomeRules.WelcomeImportReply(request: .init(conversation: conversation, messages: [])))
        return ConversationImportRequest(conversation: reply.request.conversation, messages: reply.request.messages.map {
            ConversationImportedMessage(id: $0.id, clientMsgID: $0.clientMsgId, author: $0.author, parts: $0.parts, createdAt: $0.createdAt)
        })
    }

    /// Plays the welcome: for each beat, its quiet, Chief's dots for its typing time, then its message.
    /// Without typing, all messages land in one import, at once (`welcome.playSteps`).
    /// - Parameters:
    ///   - now: The messages' clock (each is dated when it lands).
    ///   - wait: Waits out a pause (the host's one-shot deadline; tests record it).
    /// - Throws: The owner's import error; the dots are gone and the later messages are not sent.
    public func play(now: @Sendable () -> Date = { Date() }, wait: @Sendable (Duration) async -> Void) async throws {
        let plan = welcomeRule("welcome.playSteps", Self.texts(text, showsTyping: showsTyping),
                               fallback: HomeRules.WelcomePlayReply(beats: [], steps: []))
        let beats = plan.beats.map(Beat.init)
        for step in plan.steps {
            switch step {
            // concurrency-allow: `wait` is the injected async pause (a one-shot deadline), not a semaphore or group wait
            // caller-isolation-allow: awaits the host's async pause; nothing blocks the caller's thread
            case .wait(let ms): await wait(.milliseconds(Int64(ms)))
            case .typing(let on): await owner.showChiefTyping(on)
            case .`import`(let indexes):
                do {
                    try await owner.importWelcome(request(indexes.filter(beats.indices.contains).map { beats[$0] }, now: now()))
                } catch {
                    await owner.showChiefTyping(false)
                    throw error
                }
            }
        }
    }
}

nonisolated extension ChiefWelcome.Beat {
    init(_ wire: HomeRules.WelcomeBeat) {
        self.init(clientID: wire.clientId, text: wire.text, quiet: .milliseconds(Int64(wire.quietMs)),
                  typing: .milliseconds(Int64(wire.typingMs)))
    }

    var wire: HomeRules.WelcomeBeat {
        let ms = { (d: Duration) in UInt64(max(0, d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000)) }
        return HomeRules.WelcomeBeat(clientId: clientID, text: text, quietMs: ms(quiet), typingMs: ms(typing))
    }
}

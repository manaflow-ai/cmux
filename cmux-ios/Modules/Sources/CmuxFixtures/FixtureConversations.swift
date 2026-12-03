import CmuxDomain
import Foundation
import Observation

/// How one made-up Chief conversation behaves.
public struct FixtureConversationScript: Sendable, Equatable {
    /// Messages already in the conversation. They are made on demand, page by page, so thousands
    /// cost nothing until they are read. 0: a new, empty conversation.
    public var historyCount: Int
    /// How long a read takes.
    public var latency: Duration
    /// Set: the Chief can't be reached and every read fails with this.
    public var failure: UserFacingError?
    /// Set: the Chief's Mac is away, with this reason.
    public var macAway: String?
    /// A turn is already running when the conversation opens.
    public var startsWorking: Bool
    /// Messages from Chief the person has not read yet.
    public var unreadCount: Int
    /// Multiplies every pause of a scripted reply (0: tests run without waiting).
    public var pace: Double

    public init(
        historyCount: Int = 3_000, latency: Duration = .milliseconds(250), failure: UserFacingError? = nil,
        macAway: String? = nil, startsWorking: Bool = false, unreadCount: Int = 0, pace: Double = 1
    ) {
        self.historyCount = historyCount
        self.latency = latency
        self.failure = failure
        self.macAway = macAway
        self.startsWorking = startsWorking
        self.unreadCount = unreadCount
        self.pace = pace
    }

    /// The script for a Chief of ``FixtureData/chiefs(_:now:)`` in a scenario, so every state of
    /// the conversation screen can be opened from the Chiefs list:
    /// - `populated`: a long history that ends in an open question. The Chief shown as typing
    ///   opens mid-turn; the one without a preview, and any Chief made in the app, is empty; the
    ///   seventh one's Mac is away.
    /// - `empty`: no messages. `slow`: reads take seconds. `failing`: the Chief can't be reached.
    public static func script(for chief: Chief, scenario: FixtureScenario) -> Self {
        switch scenario {
        case .empty, .signedOut:
            return Self(historyCount: 0)
        case .failing:
            return Self(failure: UserFacingError(title: "Chief isn't available", message: "Check your connection and try again."))
        case .slow:
            return Self(latency: .seconds(4), unreadCount: chief.unreadCount)
        case .populated, .large:
            var script = Self(unreadCount: chief.unreadCount)
            if chief.preview == nil { script.historyCount = 0 }
            if chief.isTyping { script.startsWorking = true }
            if chief.id == "chief-6", case let .mac(_, name) = chief.home { script.macAway = "\(name) is offline" }
            return script
        }
    }
}

/// Every Chief's conversation on made-up data: one scripted Chief per row of the Chiefs list.
@MainActor
public final class FixtureConversations: ChiefConversations {
    private let scenario: FixtureScenario
    private let now: Date
    private var open: [Chief.ID: FixtureConversation] = [:]

    public init(scenario: FixtureScenario = .populated, now: Date = .now) {
        self.scenario = scenario
        self.now = now
    }

    public func conversation(for chief: Chief) -> any ChiefConversation {
        fixture(for: chief)
    }

    /// The same conversation, with its fixture-only hooks, for tests.
    public func fixture(for chief: Chief) -> FixtureConversation {
        if let conversation = open[chief.id] { return conversation }
        let conversation = FixtureConversation(chief: chief, script: .script(for: chief, scenario: scenario), now: now)
        open[chief.id] = conversation
        return conversation
    }
}

/// A scripted Chief. It answers what is sent with a turn that runs (a status line, tool steps, a
/// reply that streams) and then posts the reply, marks my messages read, and keeps a long seeded
/// history that pages.
///
/// What to type to see each state:
/// - anything: a streamed reply.
/// - a message with "fail" in it: the send fails once (Not Delivered); trying it again works.
/// - a message with "error" in it: Chief's turn fails, and the screen offers Try Again.
@MainActor
@Observable
public final class FixtureConversation: ChiefConversation {
    public let chief: Chief
    public private(set) var availability: ChiefAvailability
    public private(set) var activity: ChiefActivity?
    public var draft = ""
    public let sharesWithAIProviders = false

    @ObservationIgnored public let script: FixtureConversationScript
    @ObservationIgnored private let now: Date
    @ObservationIgnored private var info: ChiefConversationInfo
    /// Messages sent or posted since the conversation was made, after the seeded ones.
    @ObservationIgnored private var added: [ChiefMessage] = []
    /// Seeded messages that were changed (a tapback, an edit, an answer), by id.
    @ObservationIgnored private var changed: [ChiefMessage.ID: ChiefMessage] = [:]
    @ObservationIgnored private var uploads: [String: ChiefAttachment] = [:]
    @ObservationIgnored private var listeners: [UUID: AsyncStream<ChiefConversationEvent>.Continuation] = [:]
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var lastReadSeq: Int
    @ObservationIgnored private var failedOnce: Set<String> = []
    @ObservationIgnored private var turn: Task<Void, Never>?
    @ObservationIgnored private var turnCount = 0
    /// How many pages were read, for tests.
    @ObservationIgnored public private(set) var pagesRead = 0

    public init(chief: Chief, script: FixtureConversationScript = FixtureConversationScript(), now: Date = .now) {
        self.chief = chief
        self.script = script
        self.now = now
        info = ChiefConversationInfo(id: "conversation-\(chief.id)", title: chief.name, isMuted: chief.isMuted)
        lastReadSeq = max(0, script.historyCount - script.unreadCount)
        if let failure = script.failure {
            availability = .unavailable(reason: failure.title, canRetry: true, isRetrying: false)
        } else if let reason = script.macAway {
            availability = .macAway(reason: reason)
        } else {
            availability = .ready
        }
        if script.startsWorking, script.failure == nil {
            activity = ChiefActivity(
                id: "turn-open", status: "Running the test suite", since: now.addingTimeInterval(-42),
                steps: [
                    ChiefActivity.Step(id: "open-1", kind: .thought, text: "The list test is flaky on small screens. Run it alone first."),
                    ChiefActivity.Step(id: "open-2", kind: .tool, title: "Run tests", isRunning: true),
                ]
            )
        }
    }

    // MARK: Reading

    private var headSeq: Int { script.historyCount + added.count }

    public func events() -> AsyncStream<ChiefConversationEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ChiefConversationEvent>.makeStream(bufferingPolicy: .unbounded)
        listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.listeners[id] = nil }
        }
        if availability.isConnected {
            continuation.yield(.connected(info, missedChanges: false))
            continuation.yield(.read(readState))
        }
        return stream
    }

    public func history(before seq: Int?, limit: Int) async throws(UserFacingError) -> ChiefHistoryPage {
        await pause(script.latency)
        if let failure = script.failure { throw failure }
        pagesRead += 1
        let upper = min((seq ?? headSeq + 1) - 1, headSeq)
        guard upper >= 1, limit > 0 else { return ChiefHistoryPage(messages: [], hasOlder: false) }
        let lower = max(1, upper - limit + 1)
        return ChiefHistoryPage(messages: (lower...upper).map(message(at:)), hasOlder: lower > 1)
    }

    /// The message at `seq`: a seeded one (made here, the same every time), or one added since.
    private func message(at seq: Int) -> ChiefMessage {
        if seq > script.historyCount { return added[seq - script.historyCount - 1] }
        let seeded = FixtureTranscript.message(at: seq, of: script.historyCount, now: now)
        return changed[seeded.id] ?? seeded
    }

    private func find(_ id: ChiefMessage.ID) -> ChiefMessage? {
        if let message = added.first(where: { $0.id == id }) { return message }
        guard let seq = FixtureTranscript.seq(of: id), (1...max(1, script.historyCount)).contains(seq), script.historyCount > 0 else { return nil }
        return message(at: seq)
    }

    private func store(_ message: ChiefMessage) {
        if let index = added.firstIndex(where: { $0.id == message.id }) {
            added[index] = message
        } else if let seq = message.seq, seq <= script.historyCount {
            changed[message.id] = message
        } else {
            added.append(message)
        }
        revision += 1
        emit(.message(message, revision: revision))
    }

    private var readState: ChiefReadState {
        var unread = 0
        var seq = max(lastReadSeq, 0) + 1
        while seq <= headSeq {
            if message(at: seq).author == .chief { unread += 1 }
            seq += 1
        }
        return ChiefReadState(lastReadSeq: lastReadSeq, unreadCount: unread, headSeq: headSeq)
    }

    private func emit(_ event: ChiefConversationEvent) {
        for listener in listeners.values { listener.yield(event) }
    }

    private func pause(_ duration: Duration) async {
        guard duration > .zero else { return }
        try? await Task.sleep(for: duration)
    }

    private func beat(_ milliseconds: Int) async {
        await pause(.milliseconds(Int(Double(milliseconds) * script.pace)))
    }

    // MARK: Writing

    public func send(_ message: ChiefOutgoingMessage) async throws(UserFacingError) -> ChiefMessage {
        if let failure = script.failure { throw failure }
        if let sent = added.first(where: { $0.clientID == message.clientID }) { return sent }
        await beat(150)
        if message.text.localizedCaseInsensitiveContains("fail"), failedOnce.insert(message.clientID).inserted {
            throw UserFacingError(title: "Not Delivered", message: "The message didn't reach Chief. Try again.")
        }
        let seq = headSeq + 1
        let sent = ChiefMessage(
            id: FixtureTranscript.id(seq), seq: seq, clientID: message.clientID, author: .me, sentAt: .now,
            text: message.text, replyToID: message.replyToID,
            attachments: message.attachmentIDs.compactMap { uploads[$0] }, delivery: .delivered
        )
        store(sent)
        lastReadSeq = seq
        // With the Mac away nothing answers: the message waits for the Mac.
        if script.macAway == nil { startTurn(answering: sent) }
        return sent
    }

    public func upload(_ data: Data, name: String, mimeType: String) async throws(UserFacingError) -> ChiefAttachment {
        if let failure = script.failure { throw failure }
        let attachment = ChiefAttachment(
            id: "upload-\(uploads.count + 1)", kind: mimeType.hasPrefix("image/") ? .image : .file,
            name: name, mimeType: mimeType, byteCount: Int64(data.count), data: data
        )
        uploads[attachment.id] = attachment
        return attachment
    }

    public func react(to messageID: ChiefMessage.ID, with tapback: String?) async throws(UserFacingError) -> ChiefMessage {
        try change(messageID) { message in
            message.reactions.removeAll { $0.author == .me }
            if let tapback { message.reactions.append(ChiefReaction(author: .me, tapback: tapback)) }
        }
    }

    public func edit(_ messageID: ChiefMessage.ID, text: String) async throws(UserFacingError) -> ChiefMessage {
        try change(messageID) { message in
            message.text = text
            message.editedAt = .now
        }
    }

    public func retract(_ messageID: ChiefMessage.ID) async throws(UserFacingError) -> ChiefMessage {
        try change(messageID) { message in
            message.text = ""
            message.attachments = []
            message.reactions = []
            message.retractedAt = .now
        }
    }

    private func change(_ id: ChiefMessage.ID, _ edit: (inout ChiefMessage) -> Void) throws(UserFacingError) -> ChiefMessage {
        guard var message = find(id) else { throw UserFacingError(title: "That message is gone", isRetryable: false) }
        edit(&message)
        store(message)
        return message
    }

    public func setTyping(_ isTyping: Bool) async {}

    public func markRead(through seq: Int) async {
        let read = min(seq, headSeq)
        guard read > lastReadSeq else { return }
        lastReadSeq = read
        emit(.read(readState))
    }

    public func answer(_ questionID: ChiefQuestion.ID, options: [ChiefQuestion.Option.ID], text: String?) async throws(UserFacingError) {
        guard script.historyCount > 0, var asking = find(FixtureTranscript.id(script.historyCount)),
              var question = asking.question, question.id == questionID else {
            throw UserFacingError(title: "Chief no longer needs this answer", isRetryable: false)
        }
        guard question.isPending else { return }
        await beat(600)
        question.state = .answered(options)
        asking.question = question
        store(asking)
        post(options.contains("allow")
            ? "Allowed. Claude is running the list tests in paged-list-rewrite now."
            : "Told Claude not to run it. It will ask before trying another way.")
    }

    public func stop() async throws(UserFacingError) -> Bool {
        guard activity != nil else { return false }
        turn?.cancel()
        turn = nil
        activity = nil
        return true
    }

    public func retryConnecting() {
        guard case let .unavailable(reason, canRetry, isRetrying) = availability, canRetry, !isRetrying else { return }
        availability = .unavailable(reason: reason, canRetry: true, isRetrying: true)
        Task {
            await pause(max(script.latency, .seconds(1)))
            // A failing Chief stays unavailable: the try comes back with the same answer.
            availability = .unavailable(reason: reason, canRetry: true, isRetrying: false)
        }
    }

    public func askCloudChief(_ text: String) async throws(UserFacingError) {
        await beat(300)
    }

    public func setMuted(_ muted: Bool) async throws(UserFacingError) {
        info.isMuted = muted
        emit(.info(info))
    }

    public func setSendsReadReceipts(_ on: Bool) async throws(UserFacingError) {
        info.sendsReadReceipts = on
        emit(.info(info))
    }

    // MARK: The scripted Chief

    /// A message from Chief now.
    public func post(_ text: String, failure: ChiefTurnFailure? = nil) {
        let seq = headSeq + 1
        store(ChiefMessage(
            id: FixtureTranscript.id(seq), seq: seq, clientID: "chief-\(seq)", author: .chief, sentAt: .now,
            text: text, failure: failure
        ))
        emit(.read(readState))
    }

    /// Reads my message, works for a moment, streams a reply, then posts it.
    private func startTurn(answering sent: ChiefMessage) {
        turn?.cancel()
        turnCount += 1
        let number = turnCount
        turn = Task { [weak self] in
            await self?.runTurn(number, answering: sent)
        }
    }

    private func runTurn(_ number: Int, answering sent: ChiefMessage) async {
        await beat(700)
        guard !Task.isCancelled else { return }
        var read = find(sent.id) ?? sent
        read.delivery = .read(.now)
        store(read)

        // Before the turn says anything: the screen shows "Thinking…".
        var live = ChiefActivity(id: "turn-\(number)")
        activity = live
        await beat(900)
        guard !Task.isCancelled else { return }

        live.status = "Reading the workspace"
        live.since = .now
        live.steps = [ChiefActivity.Step(id: "turn-\(number)-tool", kind: .tool, title: "Read files", isRunning: true)]
        activity = live
        await beat(1_100)
        guard !Task.isCancelled else { return }

        live.steps[0].isRunning = false
        live.steps.append(ChiefActivity.Step(
            id: "turn-\(number)-thought", kind: .thought,
            text: "Nothing here needs the person. Answer with what changed and what is next."
        ))
        live.status = "Writing the reply"
        live.since = .now
        activity = live

        let fails = sent.text.localizedCaseInsensitiveContains("error")
        let reply = FixtureTranscript.reply(to: sent.text, index: number)
        let words = reply.split(separator: " ", omittingEmptySubsequences: false)
        live.replyID = "turn-\(number)-reply"
        // A failing turn stops a third of the way in.
        let end = fails ? max(1, words.count / 3) : words.count
        var shown = 0
        while shown < end {
            shown = min(end, shown + 3)
            live.reply = words[..<shown].joined(separator: " ")
            activity = live
            await beat(70)
            guard !Task.isCancelled else { return }
        }
        if fails {
            post(live.reply, failure: .modelUnreachable)
        } else {
            post(reply)
        }
        activity = nil
        turn = nil
    }
}

/// The seeded transcript: every message is a function of its place, so a page is made when it is
/// read and nothing is kept.
enum FixtureTranscript {
    static func id(_ seq: Int) -> String { "m\(seq)" }

    static func seq(of id: String) -> Int? {
        id.hasPrefix("m") ? Int(id.dropFirst()) : nil
    }

    /// The question the newest seeded message asks.
    static func question(messageID: String) -> ChiefQuestion {
        ChiefQuestion(
            id: "\(messageID)#1",
            prompt: "Allow Claude in paged-list-rewrite to run the list tests?",
            options: [
                ChiefQuestion.Option(id: "allow", label: "Allow", detail: "Runs once, in the paged-list-rewrite workspace"),
                ChiefQuestion.Option(id: "deny", label: "Don't Allow"),
            ]
        )
    }

    /// The last messages of every seeded conversation, oldest first: a morning report, a task
    /// handed over, its result, and a question that still waits.
    private static let tail: [(mine: Bool, minutesAgo: Double, text: String)] = [
        (false, 26 * 60, "Morning. Overnight: Codex finished the pricing page fix (**14 tests pass**), and the build for the settings rework is **green**."),
        (true, 26 * 60 - 2, "nice. anything waiting on me?"),
        (false, 26 * 60 - 3, "One thing: Claude in sync-engine wants to know which transport to default to on cellular. It can wait until you're back."),
        (true, 95, "Can you start a Claude session on paged-list-rewrite to finish the list controller?"),
        (false, 94, "Started Claude in paged-list-rewrite on Ada's Mac Studio with your note as the first prompt. I'll tell you when it needs you."),
        (false, 41, "Claude finished the list controller. Here is where it stands:\n\n| Check | Result |\n| --- | --- |\n| Build | Passed |\n| Unit tests | 212 passed |\n| Scroll test | 120 fps |\n\nThe notes are in [the pull request](https://example.com/pull/482)."),
        (true, 40, "🙌 thanks"),
        (false, 3, "**Heads up:** Claude in paged-list-rewrite is asking to run the list tests. Want me to allow it?"),
    ]

    private static let asks = [
        "what's running right now?", "did the nightly pass?", "can you rebase that branch", "how long did the build take",
        "any reviews waiting on me?", "start an agent on the docs", "summarize yesterday", "is the Mac Studio online?",
    ]

    private static let answers = [
        "Three agents are working: Claude on the list controller, Codex on the billing webhooks, and Claude on the docs site.",
        "Yes. The nightly is green: every suite passed and the build is on your phone.",
        "Rebased onto main with no conflicts. The tests are running again; I'll tell you if anything fails.",
        "The build took 6 minutes 40 seconds, about a minute faster than last week.",
        "Two pull requests wait on you: the settings rework and the dependency bump. I can merge the bump on my own if you like.",
        "Started Claude on the docs site with your note. It will open a pull request when the pages build.",
        "Yesterday: 14 pull requests merged, 1 revert, no incidents. The revert was the terminal resize change; it is back in review.",
        "Ada's Mac Studio is online and connected. The MacBook Pro has been asleep since this morning.",
    ]

    static func message(at seq: Int, of count: Int, now: Date) -> ChiefMessage {
        let fromEnd = count - seq
        if fromEnd < tail.count {
            let line = tail[tail.count - 1 - fromEnd]
            let id = id(seq)
            return ChiefMessage(
                id: id, seq: seq, clientID: "seed-\(seq)", author: line.mine ? .me : .chief,
                sentAt: now.addingTimeInterval(-line.minutesAgo * 60), text: line.text,
                reactions: line.text.hasPrefix("Started Claude") ? [ChiefReaction(author: .me, tapback: "thumbsup")] : [],
                delivery: line.mine ? .read(nil) : nil,
                question: fromEnd == 0 ? question(messageID: id) : nil
            )
        }
        // Older history: a question from me, then Chief's answer, a few exchanges a day.
        let pair = seq / 2
        let mine = seq.isMultiple(of: 2)
        let age = 27 * 3600 + Double(fromEnd - tail.count) * 47 * 60 + (mine ? 60 : 0)
        return ChiefMessage(
            id: id(seq), seq: seq, clientID: "seed-\(seq)", author: mine ? .me : .chief,
            sentAt: now.addingTimeInterval(-age),
            text: mine ? asks[pair % asks.count] : "\(answers[pair % answers.count]) (#\(seq))",
            delivery: mine ? .read(nil) : nil
        )
    }

    private static let replies = [
        "On it. I started an agent for that in the workspace you had open; I'll tell you when it needs you.",
        "Done. I checked the three workspaces on Ada's Mac Studio: two are idle and one is still running its tests. **Nothing needs you right now.**",
        "Here's where things stand. The list rewrite is in review, the billing webhooks pass their tests, and the docs site builds. I'll merge the dependency bump once its checks are green, unless you'd rather look first.",
    ]

    static func reply(to text: String, index: Int) -> String {
        let lower = text.lowercased()
        if lower.contains("thank") { return "Any time." }
        if lower.contains("status") || lower.contains("running") { return answers[0] }
        return replies[index % replies.count]
    }
}

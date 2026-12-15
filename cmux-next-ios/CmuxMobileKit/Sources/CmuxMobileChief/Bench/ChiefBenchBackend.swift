import CmuxConversationCore
import Foundation

// The bench Chief is DEBUG and Demo only: never compiled into Production.
#if DEBUG
/// What the bench Chief serves, from `CMUX_MOBILE_CHIEF_BENCH` (`history=20000,seed=7,pageDelayMs=0`;
/// a bare `1` keeps the defaults; `pressure=1` makes it send by itself). See
/// `cmux-next-ios/verify/chief-bench.md`.
public struct ChiefBenchConfig: Sendable, Equatable {
    public static let environmentKey = "CMUX_MOBILE_CHIEF_BENCH"

    /// Messages the conversation holds before anything arrives live.
    public var history = 20_000
    /// The generator's seed: the same seed gives the same transcript, byte for byte.
    public var seed: UInt64 = 7
    /// How long each history page takes, as a link would (0: the next main-actor turn).
    public var pageDelayMs = 0
    /// The phone's kept history is removed at launch, so the open is a first open.
    public var fresh = false
    /// `bodies=long`: Chief's history messages are long Markdown reports (paragraphs, lists with
    /// bold labels, links, inline code: 120 to 350 words, a screen or more each), styled as the
    /// Mac's wire styles them, and a third of mine run to a paragraph. The default history is
    /// mostly one-liners, which a long working conversation is not.
    public var longBodies = false
    /// `away=N`: every Nth history message carries a tapback of mine that an earlier launch's
    /// copy does not: what was done from another device while this phone was away. A page
    /// that lands from the phone's history is then not the server's copy of it, which follows a
    /// round trip later and changes those messages in place.
    public var awayEvery = 0
    /// Pressure: the Chief sends by itself from launch until the app ends, for trying the
    /// conversation by hand (`pressure=1|2|3`; verify/chief-bench.md). Replies in flight at
    /// once: each shows as typing dots for its `pressureWords` at `pressureWordsPerSecond`, lands
    /// as a message, and the next starts `pressureRestMs` later (lengths vary around
    /// `pressureWords`).
    public var pressureStreams = 0
    public var pressureWords = 60
    public var pressureWordsPerSecond = 30
    public var pressureRestMs = 4_000
    /// Messages that arrive in one turn every `pressureBurstEveryMs`.
    public var pressureBurst = 0
    public var pressureBurstEveryMs = 9_000
    /// Under pressure, what the device's own display did is written to a file every ten
    /// seconds (``ChiefBenchPressureLog``, `log=`): 0 off, 1 on, 2 with the main thread's call
    /// stacks for a stretch that ran late. On by default on a phone, where no test reads the
    /// numbers; off in a simulator, where the bench's runner records.
    #if targetEnvironment(simulator)
    public var pressureLog = 0
    #else
    public var pressureLog = 1
    #endif

    /// The Chief drives itself: it stays this launch's Chief (``ChiefSession/holdsBenchPressure``).
    public var hasPressure: Bool { pressureStreams > 0 || pressureBurst > 0 }

    public init() {}

    public init?(_ raw: String?) {
        guard let raw, !raw.isEmpty, raw != "0" else { return nil }
        let pairs: [(String, String)] = raw.split(separator: ",").compactMap { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        // The level first, so `streams=`, `words=`, `wps=`, `restMs=`, `burst=` and `burstEveryMs=`
        // change it wherever they stand.
        if let level = pairs.last(where: { $0.0 == "pressure" }).flatMap({ Int($0.1) }) { usePressure(level) }
        for (name, value) in pairs {
            switch name {
            case "history": history = max(0, Int(value) ?? history)
            case "seed": seed = UInt64(value) ?? seed
            case "pageDelayMs": pageDelayMs = max(0, Int(value) ?? 0)
            case "fresh": fresh = value == "1"
            case "bodies": longBodies = value == "long"
            case "away": awayEvery = max(0, Int(value) ?? 0)
            case "streams": pressureStreams = min(32, max(0, Int(value) ?? pressureStreams))
            case "words": pressureWords = max(1, Int(value) ?? pressureWords)
            case "wps": pressureWordsPerSecond = max(1, Int(value) ?? pressureWordsPerSecond)
            case "burst": pressureBurst = max(0, Int(value) ?? pressureBurst)
            case "burstEveryMs": pressureBurstEveryMs = max(50, Int(value) ?? pressureBurstEveryMs)
            case "restMs": pressureRestMs = max(0, Int(value) ?? pressureRestMs)
            case "log": pressureLog = min(2, max(0, Int(value) ?? pressureLog))
            default: break
            }
        }
    }

    /// 1: a lively chat, a reply every six seconds or so and one more message now and then.
    /// 2: busy, a reply every three seconds and five messages every 5 s. 3: the bench's bulk
    /// case, four replies in flight at once and 40 messages every 5 s.
    private mutating func usePressure(_ level: Int) {
        switch level {
        case ...0: break
        case 1: set(streams: 1, words: 60, wordsPerSecond: 30, restMs: 4_000, burst: 1, burstEveryMs: 9_000)
        case 2: set(streams: 1, words: 120, wordsPerSecond: 60, restMs: 1_000, burst: 5, burstEveryMs: 5_000)
        default: set(streams: 4, words: 200, wordsPerSecond: 200, restMs: 400, burst: 40, burstEveryMs: 5_000)
        }
    }

    private mutating func set(streams: Int, words: Int, wordsPerSecond: Int, restMs: Int, burst: Int, burstEveryMs: Int) {
        pressureStreams = streams
        pressureWords = words
        pressureWordsPerSecond = wordsPerSecond
        pressureRestMs = restMs
        pressureBurst = burst
        pressureBurstEveryMs = burstEveryMs
    }

    /// The `turn`th reply's length: 40% to 160% of `pressureWords`, the same every launch.
    func pressureWords(turn: Int) -> Int {
        max(4, pressureWords * (40 + (turn &* 37) % 121) / 100)
    }

    public static let fromEnvironment = ChiefBenchConfig(ProcessInfo.processInfo.environment[environmentKey])
}

/// A Chief that answers as fast as the phone can draw, for the conversation bench: a history of
/// any length made from its sequence numbers (nothing is held, so the backend's own memory does
/// not grow with the conversation), replies that stream at a chosen rate, several at once, and
/// bursts of messages in one turn. It sits behind `ConversationBackend` and ``ChiefLiveSource``
/// like the Mac's Chief, so the screen, the store and the phone's SQLite history are the shipped
/// ones. `ChiefBenchRunner` drives it.
public final class ChiefBenchBackend: ConversationBackend, ChiefLiveSource, @unchecked Sendable {
    public let liveFeed = ChiefLiveFeed()
    public let config: ChiefBenchConfig
    let engine: Engine

    public init(config: ChiefBenchConfig = ChiefBenchConfig(), identity: ChiefIdentity = .standard) {
        self.config = config
        engine = Engine(script: ChiefBenchScript(identity: identity, seed: config.seed, longBodies: config.longBodies, awayEvery: config.awayEvery), history: config.history,
                        pageDelayMs: config.pageDelayMs, liveFeed: liveFeed)
    }

    public func events() -> AsyncStream<ConversationBackendEvent> {
        let (stream, continuation) = AsyncStream<ConversationBackendEvent>.makeStream(bufferingPolicy: .unbounded)
        Task {
            let connection = await engine.connect(continuation)
            if config.hasPressure {
                press(connection)
                #if os(iOS)
                if config.pressureLog > 0 { await ChiefBenchPressureLog.shared.start(stacks: config.pressureLog > 1) }
                #endif
            }
        }
        return stream
    }

    /// Pressure (``ChiefBenchConfig/hasPressure``): replies come one after another in each slot
    /// and bursts arrive on a timer, until this connection closes or another replaces it.
    private func press(_ connection: Int) {
        let config = config
        for slot in 0..<config.pressureStreams {
            Task { [engine] in
                // After the screen's first page, each slot a little out of step with the others.
                try? await Task.sleep(for: .milliseconds(1_500 + slot * 170))
                var turn = slot
                while await engine.isOpen(connection) {
                    await engine.stream(run: slot, words: config.pressureWords(turn: turn), wordsPerSecond: config.pressureWordsPerSecond, on: connection)
                    turn += config.pressureStreams
                    try? await Task.sleep(for: .milliseconds(config.pressureRestMs))
                }
            }
        }
        guard config.pressureBurst > 0 else { return }
        Task { [engine] in
            while true {
                try? await Task.sleep(for: .milliseconds(config.pressureBurstEveryMs))
                // Checked again inside the engine: the connection can close between the two hops.
                guard await engine.burst(config.pressureBurst, on: connection) else { return }
            }
        }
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

    public func markRead(upToSeq: Int) async { await engine.markRead(upToSeq) }

    public func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment {
        throw ConversationBackendError(code: -1, message: "the bench Chief takes no photos")
    }

    public func close() {
        liveFeed.update(nil)
        Task { await engine.close() }
    }

    // MARK: What the runner asks for

    /// The newest message's sequence number.
    public func head() async -> Int { await engine.head }

    /// `count` messages arrive in one turn, as a link coming back delivers what it missed.
    public func burst(_ count: Int) async { await engine.burst(count) }

    /// `runs` replies stream at once, each `words` long at `wordsPerSecond`, and each ends as a
    /// message. Returns when the last one has landed.
    public func stream(runs: Int, words: Int, wordsPerSecond: Int) async {
        await withTaskGroup(of: Void.self) { group in
            for run in 0..<max(1, runs) {
                group.addTask { await self.engine.stream(run: run, words: words, wordsPerSecond: wordsPerSecond) }
            }
        }
    }

    actor Engine {
        let script: ChiefBenchScript
        let pageDelayMs: Int
        let liveFeed: ChiefLiveFeed
        let conversationID = "conv_chief_bench"
        private(set) var head: Int
        private var eventSeq = 0
        private var continuation: AsyncStream<ConversationBackendEvent>.Continuation?
        /// Messages that are not what the generator makes for their number: my sends, edits and
        /// tapbacks (a handful per run).
        private var changed: [Int: ConversationMessage] = [:]
        /// Streamed replies by number: the run and length that make their text again.
        private var streamed: [Int: StreamedReply] = [:]
        private var runCounter = 0

        struct StreamedReply: Sendable {
            var run: Int
            var words: Int
            var sentAt: Date
        }

        init(script: ChiefBenchScript, history: Int, pageDelayMs: Int, liveFeed: ChiefLiveFeed) {
            self.script = script
            head = history
            seeded = history
            self.pageDelayMs = pageDelayMs
            self.liveFeed = liveFeed
        }

        /// Each connection's number: a pressure loop ends when its connection is no longer the one.
        private var connection = 0

        func isOpen(_ connection: Int) -> Bool { continuation != nil && connection == self.connection }

        @discardableResult
        func connect(_ continuation: AsyncStream<ConversationBackendEvent>.Continuation) -> Int {
            connection += 1
            self.continuation = continuation
            continuation.yield(.connected(info: script.identity.info(id: conversationID), meID: script.identity.meID, lagged: false))
            continuation.yield(.readState(ConversationReadState(lastReadSeq: head, unreadCount: 0, headSeq: head)))
            return connection
        }

        func close() {
            connection += 1
            continuation?.finish()
            continuation = nil
        }

        func message(seq: Int) -> ConversationMessage {
            if let message = changed[seq] { return message }
            if let reply = streamed[seq] {
                return script.reply(seq: seq, run: reply.run, words: reply.words, sentAt: reply.sentAt)
            }
            // A message that arrived after launch carries the launch's time, the same on every read.
            return script.message(seq: seq, liveAt: seq > seeded ? started.addingTimeInterval(Double(seq - seeded) * 0.001) : nil)
        }

        /// The seeded history's length, and when this run started.
        private let seeded: Int
        private let started = Date()

        func history(beforeSeq: Int?, limit: Int) async -> ConversationHistoryPage {
            if pageDelayMs > 0 { try? await Task.sleep(for: .milliseconds(pageDelayMs)) }
            let upper = min(head, (beforeSeq ?? head + 1) - 1)
            guard upper >= 1, limit > 0 else { return ConversationHistoryPage(messages: [], hasMore: false) }
            let lower = max(1, upper - limit + 1)
            return ConversationHistoryPage(messages: (lower...upper).map(message(seq:)), hasMore: lower > 1)
        }

        private func emit(_ message: ConversationMessage) {
            eventSeq += 1
            continuation?.yield(.message(message, eventSeq: eventSeq))
        }

        func send(_ draft: ConversationOutgoingDraft) -> ConversationMessage {
            if let existing = changed.values.first(where: { $0.clientMessageID == draft.clientMessageID }) { return existing }
            head += 1
            let message = ConversationMessage(
                id: ChiefBenchScript.id(head), seq: head, clientMessageID: draft.clientMessageID, senderID: script.identity.meID,
                sentAt: Date(), text: draft.text, replyToID: draft.replyToID, delivery: .delivered,
                mentions: draft.mentions, textRuns: draft.textRuns, effect: draft.effect
            )
            changed[head] = message
            emit(message)
            return message
        }

        func update(_ messageID: String, _ change: (inout ConversationMessage, String) -> Void) throws -> ConversationMessage {
            guard let seq = ChiefBenchScript.seq(ofID: messageID), seq >= 1, seq <= head else {
                throw ConversationBackendError(code: 404, message: "unknown message")
            }
            var message = message(seq: seq)
            change(&message, script.identity.meID)
            changed[seq] = message
            emit(message)
            return message
        }

        func markRead(_ seq: Int) {
            let read = min(seq, head)
            continuation?.yield(.readState(ConversationReadState(lastReadSeq: read, unreadCount: 0, headSeq: head)))
        }

        /// `count` messages; with `connection`, only while it is open (false: it closed, and
        /// nothing arrives).
        @discardableResult
        func burst(_ count: Int, on connection: Int? = nil) -> Bool {
            if let connection, !isOpen(connection) { return false }
            for _ in 0..<max(0, count) {
                head += 1
                emit(message(seq: head))
            }
            return true
        }

        /// One streamed reply: typing, the text so far every display frame, then the message
        /// under the run's own key (``ChiefSession/liveReplyMatches(_:message:)``), as the Mac's
        /// Chief posts it. With `connection`, a reply whose connection closed while it streamed
        /// does not land: nothing arrives after a close.
        func stream(run slot: Int, words: Int, wordsPerSecond: Int, on connection: Int? = nil) async {
            runCounter += 1
            let run = runCounter
            let runID = "bench-run-\(run)"
            let key = "\(conversationID)\u{0}\(script.identity.chiefID)\u{0}\(runID)"
            let all = script.replyWords(run: run, count: max(1, words))
            let rate = Double(max(1, wordsPerSecond))
            let clock = ContinuousClock()
            let started = clock.now
            let since = Date()
            continuation?.yield(.typing(participantID: script.identity.chiefID, isTyping: true))
            var shown = 0
            while shown < all.count {
                // A frame apart, each run a little out of step with the others.
                try? await Task.sleep(for: .milliseconds(12 + slot % 5))
                let elapsed = clock.now - started
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                let due = min(all.count, max(shown + 1, Int(seconds * rate)))
                guard due > shown else { continue }
                shown = due
                liveFeed.update(ChiefLive(key: key, step: "talk-1", text: all[..<shown].joined(separator: " "),
                                          activity: "Writing the reply", since: since))
            }
            if let connection, !isOpen(connection) {
                if liveFeed.current?.key == key { liveFeed.update(nil) }
                return
            }
            head += 1
            let reply = StreamedReply(run: run, words: all.count, sentAt: Date())
            streamed[head] = reply
            var message = script.reply(seq: head, run: run, words: all.count, sentAt: reply.sentAt)
            message.clientMessageID = "\(script.identity.chiefID):chief-reply:\(runID)"
            emit(message)
            continuation?.yield(.typing(participantID: script.identity.chiefID, isTyping: false))
            // The run's end frame clears the live state unless another run streams over it.
            if liveFeed.current?.key == key { liveFeed.update(nil) }
        }
    }
}

/// The bench transcript: each message is a function of its sequence number and the seed.
struct ChiefBenchScript: Sendable {
    let identity: ChiefIdentity
    let seed: UInt64
    /// Chief's messages are long reports (``ChiefBenchConfig/longBodies``).
    var longBodies = false
    var awayEvery = 0
    /// The newest seeded message's time: fixed, so day headers and time gaps fall on the same
    /// rows in every run.
    static let epoch = Date(timeIntervalSince1970: 1_780_000_000)

    static func id(_ seq: Int) -> String { "bench_\(seq)" }

    static func seq(ofID id: String) -> Int? {
        id.hasPrefix("bench_") ? Int(id.dropFirst(6)) : nil
    }

    /// SplitMix64 from the seed and a message number.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(1, bound))) }
        mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
    }

    func random(_ seq: Int, salt: UInt64 = 0) -> Random {
        Random(state: seed &* 0x1000_0000_01B3 &+ UInt64(truncatingIfNeeded: seq) &* 0xD6E8_FEB8_6659_FD93 &+ salt)
    }

    func message(seq: Int, liveAt: Date? = nil) -> ConversationMessage {
        var message = written(seq: seq, liveAt: liveAt)
        // Done from another device since (``ChiefBenchConfig/awayEvery``).
        if awayEvery > 0, seq % awayEvery == 0, message.senderID != identity.meID {
            message.reactions.removeAll { $0.participantID == identity.meID }
            message.reactions.append(ConversationReactionMark(participantID: identity.meID, reaction: .thumbsup))
        }
        return message
    }

    private func written(seq: Int, liveAt: Date?) -> ConversationMessage {
        var rng = random(seq)
        let mine = rng.below(100) < 34
        if longBodies { return longMessage(seq: seq, mine: mine, rng: &rng, liveAt: liveAt) }
        let raw = mine ? Self.mineText(&rng, seq: seq) : Self.chiefText(&rng, seq: seq)
        let shown = mine ? ChiefMarkdownBold.Rendered(text: raw, runs: [], links: [], mentions: []) : ChiefMarkdownBold.render(raw)
        var message = ConversationMessage(
            id: Self.id(seq), seq: seq, clientMessageID: "seed-\(seq)",
            senderID: mine ? identity.meID : identity.chiefID,
            sentAt: liveAt ?? Self.sentAt(seq: seq),
            text: shown.text, delivery: mine ? .read(nil) : nil, textRuns: shown.runs
        )
        // A few replies and tapbacks, so reply lines and tapback rows are part of every screen.
        if seq > 6, rng.below(100) < 3 { message.replyToID = Self.id(seq - 1 - rng.below(4)) }
        if rng.below(100) < 4 {
            message.reactions = [ConversationReactionMark(participantID: mine ? identity.chiefID : identity.meID,
                                                          reaction: rng.pick([.heart, .thumbsup, .haha, .exclamation]))]
        }
        return message
    }

    /// A long conversation's message (``ChiefBenchConfig/longBodies``): Chief's is a report,
    /// styled by the steps the Mac's wire takes (`ChiefWire.message`: links, then bold, then
    /// tables); mine is a line or, one time in three, a paragraph of instructions.
    private func longMessage(seq: Int, mine: Bool, rng: inout Random, liveAt: Date?) -> ConversationMessage {
        let raw = mine ? Self.mineLongText(&rng, seq: seq) : Self.reportText(&rng, seq: seq)
        var message = ConversationMessage(
            id: Self.id(seq), seq: seq, clientMessageID: "seed-\(seq)",
            senderID: mine ? identity.meID : identity.chiefID,
            sentAt: liveAt ?? Self.sentAt(seq: seq), text: raw, delivery: mine ? .read(nil) : nil
        )
        if !mine {
            let linked = ConversationMarkdownLinks.extract(raw, mentions: [])
            let styled = ChiefMarkdownBold.render(linked.text, links: linked.links, mentions: linked.mentions)
            let tabled = ConversationMarkdownTables.extract(styled.text, runs: styled.runs, links: styled.links, mentions: styled.mentions)
            message.text = tabled.text
            message.textRuns = tabled.runs
            message.links = tabled.links
            message.tables = tabled.tables
        }
        if seq > 6, rng.below(100) < 3 { message.replyToID = Self.id(seq - 1 - rng.below(4)) }
        return message
    }

    static func mineLongText(_ rng: inout Random, seq: Int) -> String {
        guard rng.below(100) < 34 else { return mineText(&rng, seq: seq) }
        let asks = (0..<(3 + rng.below(4))).map { _ in rng.pick(sentences) }.joined(separator: " ")
        let tasks = (0..<(2 + rng.below(3))).map { _ in "- task: \(rng.pick(steps)), then tell me what \(rng.pick(agents)) found" }
        return asks + "\n" + tasks.joined(separator: "\n")
    }

    /// A report as Chief writes one: an opening paragraph, a list with bold labels, a link, a
    /// line of inline code and a closing paragraph (120 to 350 words).
    static func reportText(_ rng: inout Random, seq: Int) -> String {
        var parts = ["**Update \(seq).** " + paragraph(&rng, from: 3, upTo: 4)]
        let labels = ["Test", "Dev build", "Report", "Risk", "A PR", "Still running", "Checked so far", "Needs you"]
        parts.append((0..<(3 + rng.below(5))).map { _ in "- **\(rng.pick(labels)):** \(paragraph(&rng, from: 1, upTo: 3))" }.joined(separator: "\n"))
        if rng.below(100) < 60 {
            parts.append("It is at [cmux#\(40_000 + seq)](https://github.com/manaflow-ai/cmux/pull/\(40_000 + seq)), and `cargo test -p \(rng.pick(crates)) \(rng.pick(tests))` passes.")
        }
        if rng.below(100) < 15 {
            let rows = (0..<(2 + rng.below(3))).map { _ in "| \(rng.pick(agents)) | \(rng.pick(steps)) |" }
            parts.append("| Agent | State |\n| --- | --- |\n" + rows.joined(separator: "\n"))
        }
        parts.append(paragraph(&rng, from: 2, upTo: 5))
        return parts.joined(separator: "\n\n")
    }

    /// `least` sentences and up to `more - 1` more.
    static func paragraph(_ rng: inout Random, from least: Int, upTo more: Int) -> String {
        let count = least + rng.below(more)
        return (0..<count).map { _ in rng.pick(sentences) }.joined(separator: " ")
    }

    /// About 47 s apart, with a 3 h gap every 97 messages (a timestamp row).
    static func sentAt(seq: Int) -> Date {
        epoch.addingTimeInterval(Double(seq) * 47 + Double(seq / 97) * 3 * 3600 - 400 * 24 * 3600)
    }

    func reply(seq: Int, run: Int, words: Int, sentAt: Date) -> ConversationMessage {
        let shown = ChiefMarkdownBold.render(replyWords(run: run, count: words).joined(separator: " "))
        return ConversationMessage(id: Self.id(seq), seq: seq, clientMessageID: "bench-reply-\(run)", senderID: identity.chiefID,
                                   sentAt: sentAt, text: shown.text, textRuns: shown.runs)
    }

    /// A streamed reply's words: sentences with a paragraph break every few.
    func replyWords(run: Int, count: Int) -> [String] {
        var rng = random(run, salt: 0x5EED)
        var words: [String] = []
        var sentence = 0
        while words.count < count {
            var parts = rng.pick(Self.sentences).split(separator: " ").map(String.init)
            sentence += 1
            if sentence % 4 == 0, let last = parts.popLast() { parts.append(last + "\n\n") }
            words.append(contentsOf: parts)
        }
        var cut = Array(words.prefix(count))
        if let last = cut.popLast() { cut.append(last.trimmingCharacters(in: .newlines)) }
        return cut
    }

    static func mineText(_ rng: inout Random, seq: Int) -> String {
        let short = ["ok", "nice", "ship it", "thanks", "what's the status?", "any update on that?", "do it", "which one is waiting on me?",
                     "hold on", "run the tests again", "looks right to me", "stop that one", "why did it fail?", "👍", "🙌 thanks"]
        if rng.below(100) < 70 { return rng.pick(short) }
        return (0..<(1 + rng.below(3))).map { _ in rng.pick(sentences) }.joined(separator: " ")
    }

    static func chiefText(_ rng: inout Random, seq: Int) -> String {
        switch rng.below(100) {
        case ..<40:
            return rng.pick(sentences)
        case ..<72:
            return (0..<(2 + rng.below(3))).map { _ in rng.pick(sentences) }.joined(separator: " ")
        case ..<88:
            let paragraphs = (0..<(2 + rng.below(3))).map { _ in
                (0..<(3 + rng.below(4))).map { _ in rng.pick(sentences) }.joined(separator: " ")
            }
            return "**Update \(seq).** " + paragraphs.joined(separator: "\n\n")
        case ..<95:
            let items = (0..<(4 + rng.below(6))).map { index in "- \(rng.pick(agents)) \(rng.pick(steps)) (\(index + 1))" }
            return "**\(rng.pick(headings)):**\n" + items.joined(separator: "\n")
        default:
            let lines = (0..<(8 + rng.below(18))).map { index in
                "test \(rng.pick(crates))::\(rng.pick(tests))_\(index) ... \(rng.below(20) == 0 ? "FAILED" : "ok")"
            }
            return "Ran `cargo test` in \(rng.pick(crates)):\n" + lines.joined(separator: "\n")
        }
    }

    static let agents = ["Claude in cmux", "Codex on cmux.com", "Claude on the fleet", "The docs agent", "Codex in cmux-next-ios", "The review agent"]
    static let steps = ["finished its checks", "is waiting on a permission", "opened a pull request", "is rebuilding after a merge",
                        "found 2 failing tests", "is reading the diff", "pushed a fix", "is idle"]
    static let headings = ["Agents right now", "What changed overnight", "Waiting on you", "Builds", "Open pull requests"]
    static let crates = ["cmux-mobile-link", "cmux-tui", "cmux-terminal-projection", "cmux-mobile-core", "acpmux"]
    static let tests = ["dials_direct_first", "reconnects_after_sleep", "keeps_order", "drops_stale_frames", "wraps_long_lines", "replays_from_seq"]
    static let sentences = [
        "The build for feat-cmux-next finished and every check passed.",
        "Claude in cmux is asking to run the link tests again; I allowed it once.",
        "Codex opened a pull request for the pricing page and is waiting on review.",
        "Nothing needs you right now.",
        "The fleet queue is short: two builds ahead of yours, about six minutes.",
        "I started a session on cmux mini 2 with your note as the first prompt.",
        "The simulator run failed on the keyboard test; the agent is looking at the trace.",
        "That branch is 14 commits behind, so I merged the base in before running anything.",
        "Three workspaces are active and one is waiting on a permission.",
        "The fix is in, and the same test passes five times in a row now.",
        "I'll tell you when it needs a decision and stay quiet otherwise.",
        "The archive uploaded, and TestFlight says the build is processing.",
        "Two agents touched the same file, so I asked the second one to rebase on the first.",
        "It took 41 minutes, most of it waiting for a build slot.",
        "The terminal reattached in one round trip and the scrollback came back whole.",
        "I could not reach your Mac for a minute; the messages you sent meanwhile were delivered when it came back.",
    ]
}
#endif

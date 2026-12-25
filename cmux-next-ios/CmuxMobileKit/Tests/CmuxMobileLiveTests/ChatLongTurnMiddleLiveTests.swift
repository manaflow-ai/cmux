import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileAgentChat
@testable import CmuxMobileLive

/// The middle of an older turn longer than a page, through the real hub, chat source and store
/// against a fake acpmux. An older page shows such a turn from its prompt and its newest records
/// (`ChatLongTurnOlderPageLiveTests`); its "Worked for" fold must never open looking whole without
/// the records between (Aziz, 2026-12-18: "im not a big fan of obscuring stuff in the collapsed
/// Worked for > because if it's unfinished when revealed itll look weird"). Opened, it shows a
/// loading row where they go, which reads them, the newest first; and a reader who scrolls up
/// waits 1 to 3 s at most for the next screen ("user waits 1-3s at most to see new page above").
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3))) struct ChatLongTurnMiddleLiveTests {
    typealias Ahead = ChatPagesAheadLiveTests

    /// What the fake was asked: each read of a long turn's middle (`afterSeq` and `beforeSeq`),
    /// and the bytes each answer held.
    final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var middle: [(before: Int, bytes: Int)] = []
        /// When the fake took each read of a middle (the request reached the Mac).
        private var middleAt: [ContinuousClock.Instant] = []
        private var others = 0
        /// The next read of a middle gets no answer, and the channel says nothing more until a
        /// fresh one opens (its `initialize`): a read lost on a channel that went dead.
        var stallNextMiddle = false
        private var silent = false

        func noteMiddle(_ before: Int, _ bytes: Int) {
            lock.withLock {
                middle.append((before, bytes))
                middleAt.append(.now)
            }
        }
        var middleTimes: [ContinuousClock.Instant] { lock.withLock { middleAt } }
        func noteOther() { lock.withLock { others += 1 } }
        var middleReads: [(before: Int, bytes: Int)] { lock.withLock { middle } }
        var otherReads: Int { lock.withLock { others } }

        /// Every request the fake was sent, when, and whether it answered (the stuck-read trace).
        private var sent: [(method: String, at: ContinuousClock.Instant, answered: Bool)] = []
        /// How many requests of `method` the fake got.
        func count(_ method: String) -> Int { lock.withLock { sent.filter { $0.method == method }.count } }
        func calls(since start: ContinuousClock.Instant) -> [(method: String, after: Duration, answered: Bool)] {
            lock.withLock { sent.filter { $0.at >= start }.map { ($0.method, $0.at - start, $0.answered) } }
        }

        /// Whether to answer `method`: false while the channel is dead.
        func answers(_ method: String, middle: Bool) -> Bool {
            let answer = decide(method, middle: middle)
            lock.withLock { sent.append((method, .now, answer)) }
            return answer
        }

        private func decide(_ method: String, middle: Bool) -> Bool {
            lock.withLock {
                if method == "initialize" { silent = false }
                if silent { return false }
                if middle, stallNextMiddle {
                    stallNextMiddle = false
                    silent = true
                    return false
                }
                return true
            }
        }
    }

    /// A chat of three turns: t0 (seqs 1-5), the long turn t1 from seq 6 (its prompt, its start,
    /// `steps` finished tool calls of `payload` bytes of output each, its answer and result),
    /// then the newest turn t2.
    nonisolated static func makeLog(steps: Int, payload: Int) -> [String] {
        var records = ChatOpenSnapshotLiveTests.turnRecords(0)
        var seq = 6
        func add(_ kind: String, _ dir: String, at: Int = 1_000, _ msg: String) {
            records.append(#"{"sessionId":"s1","seq":\#(seq),"at":\#(at),"dir":"\#(dir)","kind":"\#(kind)","msg":\#(msg)}"#)
            seq += 1
        }
        let output = String(repeating: "x", count: payload)
        add("user_message", "mux", #"{"text":"prompt 1","promptId":"p1","turnId":"t1"}"#)
        add("turn_started", "mux", #"{"turnId":"t1"}"#)
        for n in 0 ..< steps {
            add("tool_call", "in", #"{"method":"session/update","params":{"update":{"sessionUpdate":"tool_call","toolCallId":"c\#(n)","title":"Run \#(n)","kind":"execute","status":"completed","content":[{"type":"content","content":{"type":"text","text":"\#(n) \#(output)"}}]}}}"#)
        }
        add("agent_message_chunk", "in", at: 66_000, #"{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"done"}}}}"#)
        add("turn_result", "mux", at: 66_000, #"{"status":"completed","turnId":"t1"}"#)
        add("user_message", "mux", at: 62_000, #"{"text":"prompt 2","promptId":"p2","turnId":"t2"}"#)
        add("turn_started", "mux", at: 62_000, #"{"turnId":"t2"}"#)
        add("turn_result", "mux", at: 63_000, #"{"status":"completed","turnId":"t2"}"#)
        return records
    }

    /// A fake acpmux holding `log`, as acpmux pages it: `_acpmux/events` reads the records with
    /// `afterSeq < seq < beforeSeq` (the newest first with `beforeSeq`), at most `limit` of them
    /// and no more than `maxBytes` (at least one); `kinds: ["user_message"]` the user messages
    /// alone. `shape`: the link's round trip and bandwidth.
    nonisolated static func fake(_ wire: Wire, log: [String], stamp: Int?, shape: MockMacLink.Shape? = nil) -> MockMacLink {
        let said = stamp.map { #","logStamp":\#($0)"# } ?? ""
        let seqs = log.map(ChatLongTurnOlderPageLiveTests.seq)
        let newestPrompt = ChatLongTurnOlderPageLiveTests.newestPrompt(in: log)
        return MockMacLink(shape: shape) { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            let params = object["params"] as? [String: Any]
            let isMiddle = method == "_acpmux/events" && params?["afterSeq"] != nil && params?["beforeSeq"] != nil
            guard wire.answers(method, middle: isMiddle) else { return [] }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                if (params?["afterSeq"] as? NSNumber)?.intValue ?? 0 > 0 {
                    return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":false,"events":[]\#(said)}"#)]
                }
                let newest = zip(log, seqs).filter { $0.1 >= newestPrompt }.map(\.0).joined(separator: ",")
                return [reply(#"{"session":{"sessionId":"s1","status":"idle","pending":[]},"hasMore":true,"events":[\#(newest)]\#(said)}"#)]
            case "_acpmux/events":
                let after = (params?["afterSeq"] as? NSNumber)?.intValue ?? 0
                let before = (params?["beforeSeq"] as? NSNumber)?.intValue
                let onlyUser = (params?["kinds"] as? [String]) == ["user_message"]
                let limit = (params?["limit"] as? NSNumber)?.intValue ?? 5_000
                let maxBytes = (params?["maxBytes"] as? NSNumber)?.intValue ?? Int.max
                let range = zip(log, seqs).filter { $0.1 > after && $0.1 < (before ?? .max)
                    && (!onlyUser || ChatLongTurnOlderPageLiveTests.isUserMessage($0.0)) }.map(\.0)
                // Backwards with `beforeSeq` (the newest first), else forwards.
                let ordered = before == nil ? range : Array(range.reversed())
                var page: [String] = []
                var bytes = 0
                for record in ordered {
                    if page.count == limit || (!page.isEmpty && bytes + record.utf8.count > maxBytes) { break }
                    page.append(record)
                    bytes += record.utf8.count
                }
                if before != nil { page.reverse() }
                if isMiddle { wire.noteMiddle(before ?? 0, bytes) } else { wire.noteOther() }
                return [reply(#"{"hasMore":\#(range.count > page.count),"createdAt":1,"events":[\#(page.joined(separator: ","))]\#(said)}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    /// Waits on the clock until `done`, at most `seconds`.
    static func until(seconds: Double = 10, _ done: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(5)) // test: polls a state the chat's own tasks set; bounded
        }
    }

    /// A measurement for the report: printed, and kept as the test's attachment (the evidence's
    /// `kit-attachments`), since the simulator step keeps no test's standard output.
    static func timing(_ line: String) {
        let line = line + " [wire \(wireLabel)]"
        print(line)
        Attachment.record(line, named: "LONGTURN_TIMING.txt")
    }

    /// A link shape the run asks for in place of a test's own: `wire=RTT_MS:BYTES_PER_SECOND` on
    /// the simulator step (`CMUX_MOBILE_WIRE_RTT_MS`, `CMUX_MOBILE_WIRE_BPS`), to time the reads at a
    /// link measured on a phone. Nil when the run names none.
    static let askedWire: MockMacLink.Shape? = {
        let env = ProcessInfo.processInfo.environment
        guard let rtt = env["CMUX_MOBILE_WIRE_RTT_MS"].flatMap(Double.init), rtt >= 0,
              let bps = env["CMUX_MOBILE_WIRE_BPS"].flatMap(Double.init), bps > 0 else { return nil }
        return MockMacLink.Shape(roundTrip: .milliseconds(rtt), bytesPerSecond: bps)
    }()

    /// The shape a test runs at: the run's asked one, else the test's own.
    /// The run's link, else the test's own, in the link's own frames (``MockMacLink/Shape/partBytes``):
    /// a long reply delivers as it crosses, as in the app, never silent until its last byte.
    static func wire(_ own: MockMacLink.Shape?) -> MockMacLink.Shape? {
        guard var shape = askedWire ?? own else { return nil }
        shape.partBytes = shape.partBytes ?? MockMacLink.Shape.linkFrameBytes
        return shape
    }

    /// Whether a run holds these tests to their times. Beside the kit's other suites they share one
    /// main actor with some 1,500 tests, and a time measured there is mostly the neighbours' (the
    /// 3 s next screen took 2.4 s on one Mac and 3.4 s on another at the same code). So the times are
    /// printed in every run and held in the kit's serial pass (`CMUX_KIT_MEASURED_ALONE=1`,
    /// ci/steps.toml and cmux-next-ios-kit.yml), or when the run asks for a link of its own.
    /// What the tests do (reads, order, probes, rebinds) is held in every run.
    static var holdsTimes: Bool {
        ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1" || askedWire != nil
    }

    static var wireLabel: String {
        guard let asked = askedWire else { return "test's own" }
        return "asked: \(Self.ms(asked.roundTrip)) ms round trip, \(Int(asked.bytesPerSecond)) B/s"
    }

    /// Where a fill's time went: each step of it, when the fake Mac took each read, and how long
    /// the chat took to rebuild the turn each time, as one attachment.
    static func trace(_ name: String, _ source: AcpmuxSessionSource, _ store: AgentChatStore, _ wire: Wire, since start: ContinuousClock.Instant) {
        var lines = ["LONGTURN_TRACE \(name)"]
        lines += source.longTurnFills.values.flatMap(\.trace)
        lines += wire.middleTimes.enumerated().map { "fake Mac took middle read \($0.offset + 1) at \(ms($0.element - start)) ms" }
        lines += store.rebuildTimes.map { "chat rebuilt the turn from \($0.events) events in \(ms($0.took)) ms" }
        timing(lines.joined(separator: "\n"))
    }

    static func ms(_ duration: Duration) -> Int {
        Int(Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15)
    }

    /// The transcript's rows for turn `turnID`, its folds open or closed.
    static func rows(_ store: AgentChatStore, _ turnID: String, open: Bool) -> [ChatRow] {
        ChatTranscriptBuilder(diffs: ChatDiffCache()).build(turns: store.turns, pendingPermission: nil, askOpen: false,
                                                            permissionBarHidden: false, folds: { _ in open })
            .filter { $0.turnID == turnID }.flatMap(\.rows)
    }

    static func turn(_ store: AgentChatStore, _ id: String) -> AgentTurn? { store.turns.first { $0.id == id } }

    static func calls(_ turn: AgentTurn?) -> Int {
        turn?.items.reduce(0) { count, item in if case .tool = item { count + 1 } else { count } } ?? 0
    }

    /// The middle's bytes as the fake holds it: the records between the prompt and `missing.before`.
    static func middleBytes(_ log: [String], _ missing: MissingSteps) -> Int {
        log.filter { let seq = ChatLongTurnOlderPageLiveTests.seq($0); return seq > missing.after && seq < missing.before }
            .reduce(0) { $0 + $1.utf8.count }
    }

    /// The bug the row fixes: the long turn's fold opened on its newest calls alone and looked
    /// whole. Now, closed, it says how long the turn worked and holds no row; opened, a loading
    /// row stands right under its line; asked, the middle comes in reads of at most 4 MB (after a
    /// first of the reader's size and one of 1 MB) and the turn ends whole, every call in order.
    @Test func theOpenedFoldOfALongTurnShowsALoadingRowUntilItsMiddleIsRead() async throws {
        let steps = 2_400, log = Self.makeLog(steps: steps, payload: 2_000)
        let wire = Wire()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.fake(wire, log: log, stamp: nil).openChannel(service: "acpmux", args: [:]))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: Ahead.summary))
        defer { withExtendedLifetime((hub, store)) {} }
        await Self.until { store.turns.count == 1 }
        store.loadEarlier()
        await Self.until { Self.turn(store, "t1") != nil }
        let shown = try #require(Self.turn(store, "t1"))
        let missing = try #require(shown.missingSteps, "the long turn says its middle is not read")
        #expect(missing.after == 6)
        #expect(Self.calls(shown) < steps, "an older page shows the turn's newest calls only")

        let closed = Self.rows(store, "t1", open: false)
        let closedHasRow = closed.contains { $0.isMissingSteps }
        #expect(!closedHasRow, "a closed fold draws nothing of its work")
        let line = closed.compactMap { if case .worked(let line) = $0.kind { line } else { nil } }.first
        #expect(line?.label == "Worked for 1m 5s", "the fold's line is true without the middle: \(line?.label ?? "none")")

        let open = Self.rows(store, "t1", open: true)
        let at = try #require(open.firstIndex { if case .worked(let line) = $0.kind { line.id == MacTurnFold.key(turnID: "t1") } else { false } })
        #expect(open[at + 1].isMissingSteps, "the loading row is the opened fold's first row, where the middle goes")
        #expect(open.filter(\.isMissingSteps).count == 1)

        let asked = ContinuousClock.now
        store.loadMissingSteps(turnID: "t1")
        await Self.until(seconds: 30) { Self.turn(store, "t1")?.missingSteps == nil }
        let whole = try #require(Self.turn(store, "t1"))
        #expect(whole.missingSteps == nil)
        #expect(Self.calls(whole) == steps, "every call of the turn, once")
        let ids = whole.items.compactMap { if case .tool(let call) = $0 { call.id } else { nil } }
        #expect(ids == (0 ..< steps).map { "c\($0)" }, "in order")
        let wholeHasRow = Self.rows(store, "t1", open: true).contains { $0.isMissingSteps }
        #expect(!wholeHasRow, "a whole turn draws no loading row")
        let bytes = Self.middleBytes(log, missing)
        let bound = Int((Double(bytes) / Double(ChatPagePrefetcher.turnFillBytes)).rounded(.up)) + 2
        let reads = wire.middleReads
        #expect(reads.count <= bound, "\(reads.count) reads for \(bytes) bytes")
        #expect(reads.first?.before == missing.before, "the newest of the middle first")
        Self.timing("LONGTURN_TIMING fold-whole direct: \(bytes) bytes in \(reads.count) reads (bound \(bound)), \(Self.ms(ContinuousClock.now - asked)) ms")
    }

    /// A read of the middle lost on a channel that went dead (no reply, nothing more on it): the
    /// stall watch opens a fresh channel and asks again, and the fold ends whole. It sat on its
    /// spinner before (Aziz: "sometimes it gets stuck and doesn't fetch"). At the app's own stall
    /// time, on the link Aziz's 16 Plus measured over the relay (55 ms round trip; 2.5 MB/s), the
    /// fold's next screen still comes within 3 s of the ask: at a 6 s stall time it came 13 to
    /// 19 s after it (6 s of silence, 6 s more for the probe, then the read again).
    @Test func aStuckReadOfTheMiddleIsAskedAgainAndTheTurnEndsWhole() async throws {
        let steps = 600, log = Self.makeLog(steps: steps, payload: 2_000)
        let wire = Wire()
        let phone = Self.wire(MockMacLink.Shape(roundTrip: .milliseconds(55), bytesPerSecond: 2_500_000))
        let link = Self.fake(wire, log: log, stamp: nil, shape: phone)
        let hub = AcpmuxHub()
        #expect(hub.stallAfter == AcpmuxHub.defaultStallAfter, "the app's own stall time: a slow reply is not a lost one")
        var rebinds: [(ContinuousClock.Instant, ContinuousClock.Instant)] = []
        hub.onStall = {
            let start = ContinuousClock.now
            await hub.bind(try? await link.openChannel(service: "acpmux", args: [:]))
            rebinds.append((start, .now))
        }
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        let store = AgentChatStore(source: source)
        defer { withExtendedLifetime((hub, store, source)) {} }
        await Self.until { store.turns.count == 1 }
        store.loadEarlier()
        await Self.until { Self.turn(store, "t1")?.missingSteps != nil }
        let first = try #require(Self.turn(store, "t1")?.missingSteps)

        wire.stallNextMiddle = true
        let asked = ContinuousClock.now
        store.loadMissingSteps(turnID: "t1")
        await Self.until(seconds: 60) { (Self.turn(store, "t1")?.missingSteps?.before ?? 0) != first.before }
        let screen = ContinuousClock.now - asked
        await Self.until(seconds: 60) { Self.turn(store, "t1")?.missingSteps == nil }
        let whole = ContinuousClock.now - asked
        Self.trace("stuck-retry", source, store, wire, since: asked)
        Self.timing((wire.calls(since: asked).map { "fake Mac got \($0.method) at \(Self.ms($0.after)) ms\($0.answered ? "" : ", no answer")" }
                     + rebinds.map { "rebind from \(Self.ms($0.0 - asked)) to \(Self.ms($0.1 - asked)) ms" })
            .joined(separator: "\n"))
        Self.timing("LONGTURN_TIMING stuck-retry: fold's next screen \(Self.ms(screen)) ms, whole \(Self.ms(whole)) ms after the ask, \(wire.middleReads.count) answered middle reads")
        #expect(Self.turn(store, "t1")?.missingSteps == nil, "the turn ended whole after the lost read")
        #expect(Self.calls(Self.turn(store, "t1")) == steps)
        #expect(wire.middleReads.isEmpty == false)
        #expect(!Self.holdsTimes || screen < .seconds(3), "the fold's next screen came \(Self.ms(screen)) ms after a lost read")
        #expect(hub.stallProbes >= 1 && rebinds.count == 1, "the lost read was probed and recovered once (\(hub.stallProbes) probes, \(rebinds.count) rebinds)")
    }

    /// The older reads stop while the opened fold's middle is being read (the first page landing
    /// on the oldest turn held stops them, `stopEarlier`): the fill starts again by itself, and
    /// the read that was on the wire when it stopped adds nothing. Before, the row spun until it
    /// was scrolled away and back, and a run started then could add that stretch twice
    /// (review of 2026-12-19).
    @Test func aFillStoppedMidReadGoesOnAndAddsNoStretchTwice() async throws {
        let steps = 600, log = Self.makeLog(steps: steps, payload: 2_000)
        let wire = Wire()
        let hub = AcpmuxHub()
        let relay = Self.wire(MockMacLink.Shape(roundTrip: .milliseconds(200), bytesPerSecond: 20_000_000 / 8))
        await hub.bind(try await Self.fake(wire, log: log, stamp: nil, shape: relay).openChannel(service: "acpmux", args: [:]))
        let source = hub.source(sessionID: "s1", summary: Ahead.summary)
        let store = AgentChatStore(source: source)
        defer { withExtendedLifetime((hub, store, source)) {} }
        await Self.until { store.turns.count == 1 }
        store.loadEarlier()
        await Self.until(seconds: 30) { Self.turn(store, "t1")?.missingSteps != nil }
        #expect(Self.turn(store, "t1")?.missingSteps != nil)

        store.loadMissingSteps(turnID: "t1")
        // A middle read reached the Mac and its answer is on the wire: stop the reads then.
        await Self.until(seconds: 30) { !wire.middleReads.isEmpty }
        source.stopEarlier()
        await Self.until(seconds: 60) { Self.turn(store, "t1")?.missingSteps == nil }
        let whole = try #require(Self.turn(store, "t1"))
        #expect(whole.missingSteps == nil, "the fill went on with nobody asking again")
        let ids = whole.items.compactMap { if case .tool(let call) = $0 { call.id } else { nil } }
        #expect(ids == (0 ..< steps).map { "c\($0)" }, "every call once, in order")
    }

    /// The app's stall recovery on `hub` (`LiveCoordinator` sets one; a hub without it runs no stall
    /// watch): a fresh channel on `link`, counted.
    final class Rebinds { var count = 0 }
    static func recovers(_ hub: AcpmuxHub, on link: MockMacLink) -> Rebinds {
        let rebinds = Rebinds()
        hub.onStall = { [weak hub] in
            rebinds.count += 1
            await hub?.bind(try? await link.openChannel(service: "acpmux", args: [:]))
        }
        return rebinds
    }

    /// Aziz's bar: from the moment the reader reaches the top of what is drawn (the chat's top,
    /// or the fold's loading row), the next screen shows within 3 s on a relay (300 ms round trip,
    /// 20 Mbps) when nothing is on disk, and within 1 s once the read-ahead ran. The turn's
    /// middle here is about 6 MB, as a long Codex turn's is after the output cut.
    @Test func theNextScreenAboveComesWithinThreeSecondsColdAndOneSecondFromDisk() async throws {
        let relay = Self.wire(MockMacLink.Shape(roundTrip: .milliseconds(300), bytesPerSecond: 20_000_000 / 8))
        let steps = 3_000, log = Self.makeLog(steps: steps, payload: 2_000)

        // Cold: nothing on disk (a Mac that says no log stamp keeps nothing ahead).
        do {
            let wire = Wire()
            let hub = AcpmuxHub()
            let link = Self.fake(wire, log: log, stamp: nil, shape: relay)
            let rebinds = Self.recovers(hub, on: link)
            await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
            let source = hub.source(sessionID: "s1", summary: Ahead.summary)
            let store = AgentChatStore(source: source)
            defer { withExtendedLifetime((hub, store)) {} }
            await Self.until { store.turns.count == 1 }
            var start = ContinuousClock.now
            store.loadEarlier()
            await Self.until { Self.turn(store, "t1") != nil }
            let older = ContinuousClock.now - start
            let first = try #require(Self.turn(store, "t1")?.missingSteps)
            start = ContinuousClock.now
            store.loadMissingSteps(turnID: "t1")
            await Self.until { (Self.turn(store, "t1")?.missingSteps?.before ?? 0) != first.before }
            let screen = ContinuousClock.now - start
            await Self.until(seconds: 60) { Self.turn(store, "t1")?.missingSteps == nil }
            let whole = ContinuousClock.now - start
            Self.trace("relay cold", source, store, wire, since: start)
            Self.timing("LONGTURN_TIMING relay cold: older page \(Self.ms(older)) ms; fold's next screen \(Self.ms(screen)) ms; whole middle (\(Self.middleBytes(log, first)) bytes, \(wire.middleReads.count) reads) \(Self.ms(whole)) ms; stall probes \(hub.stallProbes), rebinds \(rebinds.count)")
            // The app's 1 s stall watch on a healthy, pipelined path: never a probe, never a rebind.
            #expect(hub.stallProbes == 0 && rebinds.count == 0, "\(hub.stallProbes) probes, \(rebinds.count) rebinds on a healthy link")
            #expect(!Self.holdsTimes || older < .seconds(3), "the older page above came in \(Self.ms(older)) ms")
            #expect(!Self.holdsTimes || screen < .seconds(3), "the fold's next screen came in \(Self.ms(screen)) ms")
            #expect(Self.turn(store, "t1")?.missingSteps == nil)
        }

        // Warm: the read-ahead ran first (every older page and the turn's middle on disk).
        do {
            let directory = Ahead.folder()
            defer { try? FileManager.default.removeItem(at: directory) }
            let cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })
            let wire = Wire()
            let link = Self.fake(wire, log: log, stamp: 0, shape: relay)
            let (hub, source) = try await Ahead.opened(link, cache: cache)
            let rebinds = Self.recovers(hub, on: link)
            let store = AgentChatStore(source: source)
            defer { withExtendedLifetime((hub, store)) {} }
            await Self.until { store.turns.count == 1 }
            let filled = ContinuousClock.now
            await Self.until(seconds: 60) { source.keptAhead?.state == .whole && source.keptAhead?.longTurns.isEmpty == false }
            #expect(source.keptAhead?.state == .whole, "the read-ahead kept every page and the middle")
            let aheadMs = Self.ms(ContinuousClock.now - filled)
            let asked = wire.otherReads + wire.middleReads.count
            var start = ContinuousClock.now
            store.loadEarlier()
            await Self.until { Self.turn(store, "t1") != nil }
            let older = ContinuousClock.now - start
            let first = try #require(Self.turn(store, "t1")?.missingSteps)
            start = ContinuousClock.now
            store.loadMissingSteps(turnID: "t1")
            await Self.until { (Self.turn(store, "t1")?.missingSteps?.before ?? 0) != first.before }
            let screen = ContinuousClock.now - start
            await Self.until(seconds: 30) { Self.turn(store, "t1")?.missingSteps == nil }
            let whole = ContinuousClock.now - start
            Self.trace("relay warm", source, store, wire, since: start)
            Self.timing("LONGTURN_TIMING relay warm: read-ahead whole in \(aheadMs) ms; older page \(Self.ms(older)) ms; fold's next screen \(Self.ms(screen)) ms; whole middle \(Self.ms(whole)) ms; Mac asked \(wire.otherReads + wire.middleReads.count - asked) times; stall probes \(hub.stallProbes), rebinds \(rebinds.count)")
            // The read-ahead's pages and the fold's reads pipelined on one channel: still no probe.
            #expect(hub.stallProbes == 0 && rebinds.count == 0, "\(hub.stallProbes) probes, \(rebinds.count) rebinds during the read-ahead")
            #expect(!Self.holdsTimes || older < .seconds(1), "the older page came off disk in \(Self.ms(older)) ms")
            #expect(!Self.holdsTimes || screen < .seconds(1), "the fold's next screen came off disk in \(Self.ms(screen)) ms")
            #expect(Self.calls(Self.turn(store, "t1")) == steps)
            #expect(wire.otherReads + wire.middleReads.count == asked, "everything came off disk")
        }
    }
}

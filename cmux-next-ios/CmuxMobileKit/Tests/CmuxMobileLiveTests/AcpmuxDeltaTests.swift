import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone asks the Mac for compact chunks (`_acpmux/chunk`) and row patches
/// (`_acpmux/session_patch`), and reads them back into exactly the records and rows the whole
/// forms gave (`AcpmuxDeltas`): chunks by `seq` with no text lost or doubled, patches applied to
/// the row held, and a resync on an unknown `ref` or a patch whose base is not the row held.
@MainActor
@Suite struct AcpmuxDeltaTests {
    // MARK: The wire, both ways

    nonisolated static func json(_ text: String) -> JSONValue {
        try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    nonisolated static func encode(_ value: JSONValue) -> String {
        String(data: try! JSONEncoder().encode(value), encoding: .utf8)!
    }

    /// A streamed text chunk's `_acpmux/event` params, as the whole form carries it.
    static func chunkEvent(seq: Int, at: Int, text: String, segment: Int = 1) -> JSONValue {
        json(#"""
        {"sessionId":"s1","seq":\#(seq),"at":\#(at),"dir":"in","kind":"agent_message_chunk",
         "msg":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agent-1",
          "update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":\#(encode(.string(text)))}},
          "_meta":{"acpmux":{"segment":\#(segment)}}}}}
        """#)
    }

    /// A tool call between chunks: never compact, and it leaves the chat's template as it was.
    static func toolEvent(seq: Int, at: Int) -> JSONValue {
        json(#"""
        {"sessionId":"s1","seq":\#(seq),"at":\#(at),"dir":"in","kind":"tool_call",
         "msg":{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agent-1",
          "update":{"sessionUpdate":"tool_call","toolCallId":"c\#(seq)","title":"ls","status":"pending"}}}}
        """#)
    }

    /// One streamed answer as the whole form sends it: chunks every 50 ms, a tool call in the
    /// middle, then a new reply segment (its chunks match the old template in no way).
    static let wholeStream: [JSONValue] = {
        var out: [JSONValue] = []
        var at = 1_795_000_000_000
        for seq in 2...40 {
            at += 50
            switch seq {
            case 15: out.append(toolEvent(seq: seq, at: at))
            case 16...: out.append(chunkEvent(seq: seq, at: at, text: "w\(seq) ", segment: 2))
            default: out.append(chunkEvent(seq: seq, at: at, text: seq == 3 ? "" : "w\(seq) é ", segment: 1))
            }
        }
        return out
    }()

    /// The same stream as `server/chunk_deltas.rs` sends it to a client that asked: per chat, a
    /// chunk whose record matches the last full chunk event in all but `seq`, `at` and the text
    /// goes as `_acpmux/chunk`; anything else as the event, a chunk event with a new `chunkRef`.
    static func compact(_ events: [JSONValue]) -> [(method: String, params: JSONValue)] {
        var out: [(String, JSONValue)] = []
        var template: (ref: Int, shape: JSONValue, seq: Double, at: Double)?
        var nextRef = 0
        func shape(_ v: JSONValue) -> JSONValue {
            guard case .object(var o) = v else { return v }
            o["seq"] = nil
            o["at"] = nil
            let text = AcpmuxDeltas.apply(json(#"{"msg":{"params":{"update":{"content":{"text":null}}}}}"#), to: .object(o))!
            return text
        }
        for event in events {
            guard event["kind"]?.stringValue == "agent_message_chunk", let text = event["msg"]?["params"]?["update"]?["content"]?["text"]?.stringValue else {
                out.append(("_acpmux/event", event))
                continue
            }
            let seq = event["seq"]!.numberValue!, at = event["at"]!.numberValue!
            if let t = template, seq > t.seq, at >= t.at, t.shape == shape(event) {
                out.append(("_acpmux/chunk", .object(["ref": .number(Double(t.ref)), "seq": .number(seq),
                                                      "dt": .number(at - t.at), "text": .string(text)])))
                template = (t.ref, t.shape, seq, at)
                continue
            }
            nextRef += 1
            template = (nextRef, shape(event), seq, at)
            guard case .object(var o) = event else { continue }
            o["chunkRef"] = .number(Double(nextRef))
            out.append(("_acpmux/event", .object(o)))
        }
        return out
    }

    // MARK: Chunks

    @Test func compactChunksReadBackIntoTheWholeEvents() {
        var deltas = AcpmuxDeltas()
        let frames = Self.compact(Self.wholeStream)
        #expect(frames.filter { $0.method == "_acpmux/chunk" }.count >= 30)
        var read: [JSONValue] = []
        for frame in frames {
            if frame.method == "_acpmux/event" {
                read.append(deltas.event(frame.params))
            } else if case let .event(sessionID, params) = deltas.chunk(frame.params) {
                #expect(sessionID == "s1")
                read.append(params)
            } else {
                Issue.record("a known ref read as unknown: \(frame.params)")
            }
        }
        #expect(read == Self.wholeStream)
    }

    @Test func aChunkOfARefNeverHeardIsAResync() {
        var deltas = AcpmuxDeltas()
        #expect(deltas.chunk(Self.json(#"{"ref":7,"seq":3,"dt":50,"text":"x"}"#)) == .unknownRef)
        // A chat's new ref retires its old one: the Mac keeps one template per chat.
        var first = Self.chunkEvent(seq: 2, at: 10, text: "a")
        if case .object(var o) = first { o["chunkRef"] = .number(1); first = .object(o) }
        _ = deltas.event(first)
        var second = Self.chunkEvent(seq: 3, at: 20, text: "b", segment: 2)
        if case .object(var o) = second { o["chunkRef"] = .number(2); second = .object(o) }
        #expect(deltas.event(second) == Self.chunkEvent(seq: 3, at: 20, text: "b", segment: 2))
        #expect(deltas.chunk(Self.json(#"{"ref":1,"seq":4,"dt":5,"text":"c"}"#)) == .unknownRef)
        #expect(deltas.chunk(Self.json(#"{"ref":2,"seq":4,"dt":5,"text":"c"}"#))
            == .event(sessionID: "s1", params: Self.chunkEvent(seq: 4, at: 25, text: "c", segment: 2)))
    }

    // MARK: Rows

    /// A chat's row as a long turn moves it: the status, the preview, a time breakdown whose
    /// spans grow at the end and drop the oldest, a key that goes away.
    static func row(_ n: Int) -> JSONValue {
        let spans = (max(0, n - 6)...n).map { #"{"kind":"model","ms":\#($0 * 10)}"# }.joined(separator: ",")
        let gone = n < 3 ? #","indicator":"working""# : ""
        return json(#"""
        {"sessionId":"s1","name":"Fix","harness":"claude","cwd":"/tmp/w","status":"\#(n % 2 == 0 ? "running" : "idle")",
         "preview":"step \#(n)","lastSeq":\#(100 + n),"pendingPermissions":0,"turnCount":\#(n),
         "timeBreakdown":{"spans":[\#(spans)]},"tools":["Read","Edit"]\#(gone)}
        """#)
    }

    /// `row(n - 1)` to `row(n)` as `server/session_patch.rs` diffs it.
    static func patch(_ n: Int) -> JSONValue {
        let from = max(0, n - 6) - max(0, n - 7)
        let keep = (max(0, n - 6)...(n - 1)).count
        let gone = n == 3 ? #","indicator":null"# : ""
        return json(#"""
        {"status":"\#(n % 2 == 0 ? "running" : "idle")","preview":"step \#(n)","lastSeq":\#(100 + n),"turnCount":\#(n),
         "timeBreakdown":{"spans":{"$splice":[\#(from),\#(keep),[{"kind":"model","ms":\#(n * 10)}]]}}\#(gone)}
        """#)
    }

    @Test func patchesTakeTheHeldRowToTheWholeOne() {
        var deltas = AcpmuxDeltas()
        let first = Self.json(#"{"sessionId":"s1","kind":"updated","recordKind":"agent_message_chunk","seq":101,"rowSeq":1}"#)
        guard case .object(var o) = first else { return }
        o["session"] = Self.row(1)
        _ = deltas.changed(.object(o))
        for n in 2...12 {
            let params = Self.json(#"{"sessionId":"s1","kind":"updated","recordKind":"agent_message_chunk","seq":\#(100 + n),"listSeq":\#(n),"rowSeq":\#(n),"baseRowSeq":\#(n - 1)}"#)
            guard case .object(var p) = params else { return }
            p["patch"] = Self.patch(n)
            guard case let .changed(changed) = deltas.patch(.object(p)) else {
                Issue.record("patch \(n) read as a gap")
                return
            }
            #expect(changed["session"] == Self.row(n), "row \(n)")
            #expect(changed["patch"] == nil && changed["baseRowSeq"] == nil)
            #expect(changed["recordKind"]?.stringValue == "agent_message_chunk")
        }
    }

    @Test func aPatchOnAnotherBaseIsAGapUntilTheNextWholeRow() {
        var deltas = AcpmuxDeltas()
        guard case .object(var o) = Self.json(#"{"sessionId":"s1","kind":"updated","rowSeq":4}"#) else { return }
        o["session"] = Self.row(4)
        _ = deltas.changed(.object(o))
        func patch(_ n: Int, base: Int) -> JSONValue {
            guard case .object(var p) = Self.json(#"{"sessionId":"s1","kind":"updated","rowSeq":\#(n),"baseRowSeq":\#(base)}"#) else { return .null }
            p["patch"] = Self.patch(n)
            return .object(p)
        }
        // Row 5 was lost: 6 applies to a row this phone does not hold.
        #expect(deltas.patch(patch(6, base: 5)) == .gap(sessionID: "s1"))
        #expect(deltas.heldRow("s1") == nil)
        #expect(deltas.patch(patch(7, base: 6)) == .gap(sessionID: "s1"))
        // A patch before any row, and a `$splice` past the array held, are gaps too.
        var fresh = AcpmuxDeltas()
        #expect(fresh.patch(patch(2, base: 1)) == .gap(sessionID: "s1"))
        #expect(AcpmuxDeltas.apply(Self.json(#"{"a":{"$splice":[2,5,[]]}}"#), to: Self.json(#"{"a":[1,2]}"#)) == nil)
    }

    // MARK: Through the hub

    /// What the Mac was asked, and the notifications it sends after the attach and watch replies.
    final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var initialize: JSONValue?
        private var watched = 0
        let afterAttach: [(String, JSONValue)]
        let afterWatch: [(String, JSONValue)]
        /// What the Mac's acpmux says it serves, and how it answers `_acpmux/session_resync`: the
        /// notifications it sends before the reply, and the reply's `sent`.
        let capabilities: [String]
        let onResync: [(String, JSONValue)]
        let afterResync: [(String, JSONValue)]
        /// nil: the Mac refuses the method (one from before the resync).
        let resyncSends: Bool?
        private var resynced: [String] = []
        init(afterAttach: [(String, JSONValue)] = [], afterWatch: [(String, JSONValue)] = [],
             capabilities: [String] = ["session-changed-delta-v1"], onResync: [(String, JSONValue)] = [],
             afterResync: [(String, JSONValue)] = [], resyncSends: Bool? = true) {
            self.afterAttach = afterAttach
            self.afterWatch = afterWatch
            self.capabilities = capabilities
            self.onResync = onResync
            self.afterResync = afterResync
            self.resyncSends = resyncSends
        }
        var resyncs: [String] { lock.withLock { resynced } }
        var initializeParams: JSONValue? { lock.withLock { initialize } }
        var watches: Int { lock.withLock { watched } }

        func link() -> MockMacLink {
            MockMacLink { [self] _, data in
                guard let object = try? JSONDecoder().decode(JSONValue.self, from: data),
                      let method = object["method"]?.stringValue else { return [] }
                let id = object["id"].map(AcpmuxDeltaTests.encode) ?? "null"
                func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
                func notes(_ list: [(String, JSONValue)]) -> [Data] {
                    list.map { Data(#"{"jsonrpc":"2.0","method":"\#($0.0)","params":\#(AcpmuxDeltaTests.encode($0.1))}"#.utf8) }
                }
                switch method {
                case "initialize":
                    lock.withLock { initialize = object["params"] }
                    let caps = AcpmuxDeltaTests.encode(.array(capabilities.map(JSONValue.string)))
                    return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":\#(caps)}}}"#)]
                case "_acpmux/session_resync":
                    lock.withLock { resynced.append(object["params"]?["sessionId"]?.stringValue ?? "") }
                    guard let resyncSends else {
                        return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32601,"message":"Method not found"}}"#.utf8)]
                    }
                    return notes(onResync) + [reply(#"{"sent":\#(resyncSends)}"#)] + notes(afterResync)
                case "_acpmux/watch":
                    let first = lock.withLock { () -> Bool in
                        watched += 1
                        return watched == 1
                    }
                    let list = reply(#"{"sessions":[{"sessionId":"s1","name":"Fix","harness":"claude","cwd":"/tmp/w","status":"idle","lastSeq":1}]}"#)
                    return first ? [list] + notes(afterWatch) : [list]
                case "_acpmux/attach":
                    return [reply(#"{"session":{"sessionId":"s1","status":"running","pending":[]},"hasMore":false,"lastSeq":1,"events":[]}"#)]
                        + notes(afterAttach)
                default: return [reply("{}")]
                }
            }
        }
    }

    static let summary = AgentSessionSummary(id: "s1", name: "Fix", harness: "claude", agentName: "Claude",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")

    static func waitUntil(_ done: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(20)
        while !done(), ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(5)) // test: polls the condition, bounded above
        }
    }

    @Test func initializeAsksForBothCompactForms() async throws {
        let mac = Mac()
        let hub = AcpmuxHub()
        await hub.bind(try await mac.link().openChannel(service: "acpmux", args: [:]))
        #expect(hub.isReady)
        let meta = mac.initializeParams?["_meta"]?["acpmux"]
        #expect(meta?["chunkDeltas"] == .bool(true))
        #expect(meta?["sessionChangedDelta"] == .bool(true))
    }

    /// The chat applies the same records, in the same order, from the compact stream as from the
    /// whole one.
    @Test func anOpenChatAppliesTheSameRecordsFromCompactChunks() async throws {
        func journal(_ frames: [(String, JSONValue)]) async throws -> [JSONValue] {
            let hub = AcpmuxHub()
            await hub.bind(try await Mac(afterAttach: frames).link().openChannel(service: "acpmux", args: [:]))
            let source = hub.source(sessionID: "s1", summary: Self.summary)
            let store = AgentChatStore(source: source)
            await Self.waitUntil { source.journal.events.count >= Self.wholeStream.count }
            _ = store
            return source.journal.events.map(\.record)
        }
        let whole = try await journal(Self.wholeStream.map { ("_acpmux/event", $0) })
        let compact = try await journal(Self.compact(Self.wholeStream))
        #expect(whole == Self.wholeStream)
        #expect(compact == whole)
    }

    /// The hub's row of a chat is the same from patches as from whole rows.
    @Test func theHubsRowIsTheSameFromPatches() async throws {
        let notice = Self.json(#"{"sessionId":"s1","kind":"updated","recordKind":"agent_message_chunk","seq":101}"#)
        func with(_ extra: [String: JSONValue]) -> JSONValue {
            guard case .object(var o) = notice else { return notice }
            for (k, v) in extra { o[k] = v }
            return .object(o)
        }
        let whole = (1...8).map { ("_acpmux/session_changed", with(["session": Self.row($0)])) }
        let patched = [("_acpmux/session_changed", with(["session": Self.row(1), "rowSeq": .number(1)]))]
            + (2...8).map { ("_acpmux/session_patch", with(["patch": Self.patch($0), "rowSeq": .number(Double($0)), "baseRowSeq": .number(Double($0 - 1))])) }
        func row(_ frames: [(String, JSONValue)]) async throws -> AcpmuxSession? {
            let hub = AcpmuxHub()
            await hub.bind(try await Mac(afterWatch: frames).link().openChannel(service: "acpmux", args: [:]))
            await Self.waitUntil { hub.sessions["s1"]?.preview == "step 8" }
            return hub.sessions["s1"]
        }
        let fromWhole = try await row(whole)
        let fromPatches = try await row(patched)
        #expect(fromWhole?.preview == "step 8")
        #expect(fromPatches == fromWhole)
    }

    /// A chunk of a ref the phone never heard has the open chat read on from its last record
    /// (a second attach), so its text comes from the Mac's log instead of being guessed.
    @Test func anUnknownRefAttachesTheOpenChatAgain() async throws {
        let attaches = Attaches()
        let hub = AcpmuxHub()
        let link = MockMacLink { _, data in
            guard let object = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let method = object["method"]?.stringValue else { return [] }
            let id = object["id"].map(AcpmuxDeltaTests.encode) ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch": return [reply(#"{"sessions":[]}"#)]
            case "_acpmux/attach":
                let n = attaches.add()
                let page = reply(#"{"session":{"sessionId":"s1","status":"running","pending":[]},"hasMore":false,"lastSeq":1,"events":[]}"#)
                return n == 1 ? [page, Data(#"{"jsonrpc":"2.0","method":"_acpmux/chunk","params":{"ref":9,"seq":2,"dt":50,"text":"lost"}}"#.utf8)] : [page]
            default: return [reply("{}")]
            }
        }
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        let store = AgentChatStore(source: hub.source(sessionID: "s1", summary: Self.summary))
        await Self.waitUntil { attaches.count >= 2 }
        #expect(attaches.count == 2)
        _ = store
    }

    /// A patch on a base the phone does not hold, from a Mac that cannot send the row again,
    /// recovers the channel once: the next connection starts the Mac's side again, whole rows first.
    @Test func aRowGapRecoversTheChannelOnce() async throws {
        let notice = Self.json(#"{"sessionId":"s1","kind":"updated","rowSeq":3,"baseRowSeq":2,"patch":{"preview":"x"}}"#)
        let hub = AcpmuxHub()
        let recoveries = Attaches()
        hub.onStall = { _ = recoveries.add() }
        await hub.bind(try await Mac(afterWatch: [("_acpmux/session_patch", notice), ("_acpmux/session_patch", notice)], resyncSends: nil)
            .link().openChannel(service: "acpmux", args: [:]))
        await Self.waitUntil { recoveries.count >= 1 }
        try? await Task.sleep(for: .milliseconds(100)) // test: lets a second recovery show, if any
        #expect(recoveries.count == 1)
        #expect(hub.sessions["s1"]?.preview != "x")
    }

    // MARK: A missed patch

    static func changedNotice(_ n: Int, kind: String = "agent_message_chunk") -> JSONValue {
        guard case .object(var o) = json(#"{"sessionId":"s1","kind":"updated","recordKind":"\#(kind)","seq":\#(100 + n),"rowSeq":\#(n)}"#) else { return .null }
        o["session"] = row(n)
        return .object(o)
    }

    static func patchNotice(_ n: Int, base: Int) -> JSONValue {
        guard case .object(var p) = json(#"{"sessionId":"s1","kind":"updated","recordKind":"agent_message_chunk","seq":\#(100 + n),"rowSeq":\#(n),"baseRowSeq":\#(base)}"#) else { return .null }
        p["patch"] = patch(n)
        return .object(p)
    }

    /// A patch never came (acpmux dropped it for a slow connection): the phone asks for that one
    /// chat's row, once, shows nothing guessed meanwhile, and ends on exactly the row a phone that
    /// hears whole rows holds. The channel is not rebuilt and the list is not read again.
    @Test func aMissedPatchAsksForThatChatsRowAndNothingElse() async throws {
        let mac = Mac(
            // Row 1, then patches 3 and 4: patch 2 was lost.
            afterWatch: [("_acpmux/session_changed", Self.changedNotice(1)),
                         ("_acpmux/session_patch", Self.patchNotice(3, base: 2)),
                         ("_acpmux/session_patch", Self.patchNotice(4, base: 3))],
            capabilities: ["session-changed-delta-v1", "session-changed-delta-v2"],
            // The Mac's answer: row 5 whole, then the reply, then patches that build on it.
            onResync: [("_acpmux/session_changed", Self.changedNotice(5, kind: "resync"))],
            afterResync: [("_acpmux/session_patch", Self.patchNotice(6, base: 5)),
                          ("_acpmux/session_patch", Self.patchNotice(7, base: 6))])
        let hub = AcpmuxHub()
        let recoveries = Attaches()
        hub.onStall = { _ = recoveries.add() }
        var shown: [String] = []
        hub.onWatchEvent = { event in
            if case let .sessionChanged(session, _, _) = event { shown.append(session.preview ?? "") }
        }
        await hub.bind(try await mac.link().openChannel(service: "acpmux", args: [:]))
        await Self.waitUntil { hub.sessions["s1"]?.preview == "step 7" }
        // Every row shown was a real one, in order: none from a patch on a row it did not hold.
        #expect(shown == ["step 1", "step 5", "step 6", "step 7"])
        #expect(mac.resyncs == ["s1"], "one ask for the one chat, not one per gap")
        #expect(recoveries.count == 0, "the channel is not rebuilt")
        #expect(mac.watches == 1, "the list is not read again")
        let whole = AcpmuxSession(Self.row(7))
        #expect(hub.sessions["s1"] == whole)
        #expect(Self.differingFields(hub.sessions["s1"], whole).isEmpty)
    }

    /// A Mac that says it sent nothing, and one from before the resync (it refuses the method):
    /// the channel is recovered once, as before.
    @Test(arguments: [false, nil] as [Bool?]) func aRefusedResyncRecoversTheChannelOnce(_ sends: Bool?) async throws {
        let mac = Mac(afterWatch: [("_acpmux/session_changed", Self.changedNotice(1)),
                                   ("_acpmux/session_patch", Self.patchNotice(3, base: 2)),
                                   ("_acpmux/session_patch", Self.patchNotice(4, base: 3))],
                      capabilities: sends == nil ? ["session-changed-delta-v1"] : ["session-changed-delta-v1", "session-changed-delta-v2"],
                      resyncSends: sends)
        let hub = AcpmuxHub()
        let recoveries = Attaches()
        hub.onStall = { _ = recoveries.add() }
        await hub.bind(try await mac.link().openChannel(service: "acpmux", args: [:]))
        await Self.waitUntil { recoveries.count >= 1 }
        try? await Task.sleep(for: .milliseconds(100)) // test: lets a second recovery show, if any
        #expect(recoveries.count == 1)
        #expect(mac.resyncs == ["s1"])
        #expect(hub.sessions["s1"]?.preview == "step 1", "the last row applied stays; nothing is guessed")
    }

    // MARK: Field by field against a phone that hears whole rows

    /// The stored properties of two rows that differ, by name.
    static func differingFields(_ a: AcpmuxSession?, _ b: AcpmuxSession?) -> [String] {
        guard let a, let b else { return a == nil && b == nil ? [] : ["(one is missing)"] }
        return zip(Mirror(reflecting: a).children, Mirror(reflecting: b).children).compactMap { x, y in
            "\(x.value)" == "\(y.value)" ? nil : "\(x.label ?? "?"): \(x.value) != \(y.value)"
        }
    }

    /// A small fixed generator (the same rows on every run).
    struct Dice {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    /// Every field the phone reads of a chat's row (`AcpmuxSession.init`), each moving on its own:
    /// set, changed, and taken away again.
    static func nextRow(_ old: [String: JSONValue], _ id: String, _ step: Int, _ dice: inout Dice) -> [String: JSONValue] {
        var row = old
        row["sessionId"] = .string(id)
        row["lastSeq"] = .number(Double(step))
        row["updatedAt"] = .number(Double(1_800_000_000_000 + step * 1000))
        for _ in 0..<(1 + dice.next(4)) {
            switch dice.next(16) {
            case 0: row["status"] = .string(["idle", "running", "waiting", "error"][dice.next(4)])
            case 1: row["indicator"] = dice.next(3) == 0 ? nil : .string(["working", "input", "done"][dice.next(3)])
            case 2: row["preview"] = dice.next(5) == 0 ? nil : .string("preview \(step)")
            case 3: row["lastPrompt"] = .string("prompt \(step)")
            case 4: row["pendingPermissions"] = .number(Double(dice.next(3)))
            case 5:
                row["lastTurn"] = dice.next(6) == 0 ? nil : .object([
                    "turnId": .string("t\(dice.next(50))"), "status": .string(["completed", "cancelled", "failed"][dice.next(3)]),
                    "endedAt": .number(Double(1_800_000_000_000 + step)),
                ].merging(dice.next(3) == 0 ? ["errorText": .string("failed at \(step)")] : [:]) { $1 })
            case 6: row["title"] = dice.next(4) == 0 ? nil : .string("Title \(dice.next(9))")
            case 7: row["titleSource"] = dice.next(4) == 0 ? nil : .string(["prompt", "harness", "generated", "named"][dice.next(4)])
            case 8: row["name"] = .string(["claude-3", "Fix the list", "optchat-home-1"][dice.next(3)])
            case 9: row["agentSessionId"] = dice.next(3) == 0 ? nil : .string("agent-\(dice.next(5))")
            case 10: row["watching"] = dice.next(2) == 0 ? nil : .string("terminal")
            case 11: row["tags"] = dice.next(2) == 0 ? nil : .object(dice.next(2) == 0 ? ["archived": .string("1")] : ["pinned": .string("1")])
            case 12: row["currentModeId"] = dice.next(3) == 0 ? nil : .string(["default", "plan", "acceptEdits"][dice.next(3)])
            case 13: row["peer"] = dice.next(4) == 0 ? .string("mini") : nil
            case 14: row["tools"] = .array((0..<dice.next(4)).map { .string("tool\($0)") })
            default: row["cwd"] = .string("/tmp/w\(dice.next(3))")
            }
        }
        return row
    }

    /// `old` to `new` as a JSON merge patch (RFC 7386, what `server/session_patch.rs` sends
    /// without its `$splice`): a key that went is `null`, an object merges, anything else replaces.
    static func mergePatch(_ old: [String: JSONValue], _ new: [String: JSONValue]) -> [String: JSONValue] {
        var patch: [String: JSONValue] = [:]
        for key in old.keys where new[key] == nil { patch[key] = .null }
        for (key, value) in new where old[key] != value {
            if case .object(let a)? = old[key], case .object(let b) = value {
                patch[key] = .object(mergePatch(a, b))
            } else {
                patch[key] = value
            }
        }
        return patch
    }

    /// 400 changes over 3 chats, every field the phone reads moving: a phone that hears patches
    /// shows, at every change and at the end, exactly what a phone that hears whole rows shows.
    @Test func everyFieldIsTheSameFromPatchesAsFromWholeRows() async throws {
        var dice = Dice(state: 20261211)
        var rows: [String: [String: JSONValue]] = [:]
        var rowSeqs: [String: Int] = [:]
        var whole: [(String, JSONValue)] = []
        var patched: [(String, JSONValue)] = []
        let steps = 400
        for step in 1...steps {
            let id = ["s1", "s2", "s3"][dice.next(3)]
            let kind = ["agent_message_chunk", "status", "turn_started", "turn_result", "permission_request", "permission_resolved"][dice.next(6)]
            let old = rows[id]
            let new = Self.nextRow(old ?? ["name": .string("Fix"), "harness": .string("claude"), "cwd": .string("/tmp/w"), "status": .string("idle")], id, step, &dice)
            rows[id] = new
            let rowSeq = (rowSeqs[id] ?? 0) + 1
            rowSeqs[id] = rowSeq
            let notice: [String: JSONValue] = ["sessionId": .string(id), "kind": .string("updated"), "recordKind": .string(kind), "seq": .number(Double(step))]
            whole.append(("_acpmux/session_changed", .object(notice.merging(["session": .object(new)]) { $1 })))
            // The first row of a chat goes whole; so does about one in 25 after it (acpmux lets a
            // row go, or its kind changed with an attach), and the patches after build on it.
            if let old, dice.next(25) != 0 {
                patched.append(("_acpmux/session_patch", .object(notice.merging([
                    "patch": .object(Self.mergePatch(old, new)), "rowSeq": .number(Double(rowSeq)), "baseRowSeq": .number(Double(rowSeq - 1)),
                ]) { $1 })))
            } else {
                patched.append(("_acpmux/session_changed", .object(notice.merging(["session": .object(new), "rowSeq": .number(Double(rowSeq))]) { $1 })))
            }
        }
        #expect(patched.filter { $0.0 == "_acpmux/session_patch" }.count > 300)

        struct Shown { var session: AcpmuxSession; var kind: String; var seq: Int }
        func run(_ frames: [(String, JSONValue)]) async throws -> (rows: [String: AcpmuxSession], shown: [Shown], resolved: Int) {
            let hub = AcpmuxHub()
            var shown: [Shown] = []
            var resolved = 0
            hub.onWatchEvent = { event in
                switch event {
                case let .sessionChanged(session, kind, seq): shown.append(Shown(session: session, kind: kind, seq: seq))
                case .permissionResolved: resolved += 1
                default: break
                }
            }
            await hub.bind(try await Mac(afterWatch: frames).link().openChannel(service: "acpmux", args: [:]))
            await Self.waitUntil { shown.count >= steps }
            return (hub.sessions, shown, resolved)
        }
        let a = try await run(whole)
        let b = try await run(patched)
        #expect(a.shown.count == steps && b.shown.count == steps)
        #expect(a.resolved == b.resolved)
        // Every change, in order: the same row, the same kind, the same seq.
        for (index, (x, y)) in zip(a.shown, b.shown).enumerated() {
            let differing = Self.differingFields(x.session, y.session)
            guard differing.isEmpty, x.kind == y.kind, x.seq == y.seq else {
                Issue.record("change \(index + 1) of \(x.session.id): \(differing) \(x.kind)/\(y.kind) \(x.seq)/\(y.seq)")
                break
            }
        }
        // The rows held at the end, each field by its name.
        #expect(Set(a.rows.keys) == Set(b.rows.keys))
        for id in a.rows.keys.sorted() {
            #expect(Self.differingFields(a.rows[id], b.rows[id]).isEmpty, "\(id)")
            #expect(a.rows[id] == b.rows[id], "\(id)")
        }
    }

    final class Attaches: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() -> Int { lock.withLock { n += 1; return n } }
        var count: Int { lock.withLock { n } }
    }
}

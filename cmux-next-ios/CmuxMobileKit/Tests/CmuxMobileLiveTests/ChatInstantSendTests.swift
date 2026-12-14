import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-11: "build out message sending for the gui on ios such that it doesn't just wait
/// for the mac to approve the message. I want to see my message appear in the gui instantly".
/// Before, a message sent on a live link left the composer and the chat drew nothing until the
/// Mac's record of it came back over the link (seconds, on a slow one).
///
/// Every message shows in the chat in the send's own call, where the Mac's record of it will
/// draw: the chat's new turn, a steer in the running turn, or a row of its queue. The record takes
/// the shown one's place in one change (one turn, never two, in the same place); a message the Mac
/// refuses leaves the transcript and comes back to the composer.
@MainActor
@Suite struct ChatInstantSendTests {
    /// The fake acpmux. While `holds`, a prompt's records are kept back (a slow link) and come with
    /// the reply to the next request after `release()`.
    final class Mac: @unchecked Sendable {
        struct Prompt {
            var text: String
            var promptID: String
            var steer: Bool
            var resend: Bool
        }
        private let lock = NSLock()
        private var _prompts: [Prompt] = []
        private var kept: [Data] = []
        private var _holds = false
        private var _refuses = false
        private var _loses = false
        private var _lost = 0
        private var log: [String] = []
        /// The Mac serves the compact forms (cmux#79431): a chat's row comes as a patch of the row
        /// held, an answer's later chunks as `_acpmux/chunk`.
        private var _compact = false
        var compact: Bool {
            get { lock.withLock { _compact } }
            set { lock.withLock { _compact = newValue } }
        }
        /// The row's patch names a base this phone never held: the phone asks for the row whole.
        private var _gap = false
        var gap: Bool {
            get { lock.withLock { _gap } }
            set { lock.withLock { _gap = newValue } }
        }
        private var _resyncs = 0
        var resyncs: Int { lock.withLock { _resyncs } }
        func resynced() { lock.withLock { _resyncs += 1 } }
        private var rowSeq = 0

        private func note(_ method: String, _ params: String) -> Data {
            Data(#"{"jsonrpc":"2.0","method":"\#(method)","params":\#(params)}"#.utf8)
        }

        /// The chat's row whole, as `_acpmux/session_changed` carries it.
        func wholeRow(status: String, preview: String) -> Data {
            lock.withLock {
                rowSeq += 1
                return note("_acpmux/session_changed", #"{"sessionId":"s1","kind":"updated","recordKind":"user_message","seq":\#(seq),"rowSeq":\#(rowSeq),"session":{"sessionId":"s1","name":"lane","harness":"codex","cwd":"/tmp/w","status":"\#(status)","preview":"\#(preview)","lastSeq":\#(seq)}}"#)
            }
        }

        /// What a compact Mac sends around a new turn's records: the row first as a patch, then
        /// the records, then the answer as one whole chunk and one compact one.
        private func compacted(_ records: [Data], text: String) -> [Data] {
            let base = _gap ? rowSeq + 7 : rowSeq
            rowSeq += 1
            let patch = note("_acpmux/session_patch", #"{"sessionId":"s1","kind":"updated","recordKind":"user_message","seq":\#(seq),"rowSeq":\#(rowSeq),"baseRowSeq":\#(base),"patch":{"status":"running","preview":"\#(text)","lastSeq":\#(seq)}}"#)
            func chunk(_ text: String) -> String {
                #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agent-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}},"_meta":{"acpmux":{"segment":1}}}}"#
            }
            seq += 1
            log.append(#"{"sessionId":"s1","seq":\#(seq),"at":1700000000000,"dir":"in","kind":"agent_message_chunk","msg":\#(chunk("Hello"))}"#)
            let first = note("_acpmux/event", #"{"sessionId":"s1","seq":\#(seq),"at":1700000000000,"dir":"in","kind":"agent_message_chunk","chunkRef":1,"msg":\#(chunk("Hello"))}"#)
            seq += 1
            log.append(#"{"sessionId":"s1","seq":\#(seq),"at":1700000000005,"dir":"in","kind":"agent_message_chunk","msg":\#(chunk(" there"))}"#)
            let second = note("_acpmux/chunk", #"{"ref":1,"seq":\#(seq),"dt":5,"text":" there"}"#)
            return [patch] + records + [first, second]
        }
        /// The link loses a prompt on its way: the Mac never has it and nothing answers.
        var loses: Bool {
            get { lock.withLock { _loses } }
            set { lock.withLock { _loses = newValue } }
        }
        var lost: Int { lock.withLock { _lost } }
        var running: Bool { lock.withLock { openTurn != nil } }
        /// The session's log after `seq`, as an attach reads it.
        func records(after: Int) -> (events: String, last: Int) {
            lock.withLock { (log.dropFirst(after).joined(separator: ","), seq) }
        }
        private var seq = 0
        private var turns = 0
        private var openTurn: String?
        var prompts: [Prompt] { lock.withLock { _prompts } }
        var holds: Bool {
            get { lock.withLock { _holds } }
            set { lock.withLock { _holds = newValue } }
        }
        var refuses: Bool {
            get { lock.withLock { _refuses } }
            set { lock.withLock { _refuses = newValue } }
        }

        private func event(_ kind: String, _ msg: String) -> Data {
            seq += 1
            log.append(#"{"sessionId":"s1","seq":\#(seq),"at":1700000000000,"dir":"mux","kind":"\#(kind)","msg":\#(msg)}"#)
            return Data(#"{"jsonrpc":"2.0","method":"_acpmux/event","params":{"sessionId":"s1","seq":\#(seq),"at":1700000000000,"dir":"mux","kind":"\#(kind)","msg":\#(msg)}}"#.utf8)
        }

        /// What the Mac writes for a prompt: a new turn's message and start, or a steer's message in
        /// the running turn.
        func prompted(_ prompt: Prompt) -> [Data] {
            lock.withLock {
                if _loses {
                    _lost += 1
                    return []
                }
                // acpmux runs a prompt id once: a resend of one it has is not run again.
                let known = _prompts.contains { $0.promptID == prompt.promptID }
                _prompts.append(prompt)
                guard !known else { return [] }
                var records: [Data] = []
                if let turn = openTurn, prompt.steer {
                    records.append(event("user_message", #"{"text":"\#(prompt.text)","promptId":"\#(prompt.promptID)","turnId":"\#(turn)"}"#))
                } else if openTurn != nil {
                    records.append(event("queued", #"{"text":"\#(prompt.text)","promptId":"\#(prompt.promptID)","position":0}"#))
                } else {
                    turns += 1
                    let turn = "t\(turns)"
                    openTurn = turn
                    records.append(event("user_message", #"{"text":"\#(prompt.text)","promptId":"\#(prompt.promptID)","turnId":"\#(turn)"}"#))
                    records.append(event("turn_started", #"{"turnId":"\#(turn)"}"#))
                }
                if _compact, !prompt.steer, records.count == 2 { records = compacted(records, text: prompt.text) }
                if _holds {
                    kept.append(contentsOf: records)
                    return []
                }
                return records
            }
        }

        /// The records kept back, once the link carries them.
        func takeKept() -> [Data] {
            lock.withLock {
                guard !_holds else { return [] }
                defer { kept = [] }
                return kept
            }
        }
    }

    nonisolated static func link(_ mac: Mac) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize":
                let caps = mac.compact ? #","capabilities":["session-changed-delta-v1"]"# : ""
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"fullAccess":true\#(caps)}}}"#)]
            case "_acpmux/session_resync":
                mac.resynced()
                return [mac.wholeRow(status: "running", preview: "resynced"), reply(#"{"sent":true}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"lane","harness":"codex","cwd":"/tmp/w","status":"idle"}]}"#)]
                    + (mac.compact ? [mac.wholeRow(status: "idle", preview: "before")] : [])
            case "_acpmux/attach":
                let after = ((object["params"] as? [String: Any])?["afterSeq"] as? Int) ?? 0
                let read = mac.records(after: after)
                let status = mac.running ? "running" : "idle"
                return [reply(#"{"session":{"sessionId":"s1","status":"\#(status)","pending":[]},"hasMore":false,"lastSeq":\#(read.last),"events":[\#(read.events)]}"#)]
            case "session/prompt":
                if mac.refuses {
                    return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"Codex is signed out on mini."}}"#.utf8)]
                }
                let params = object["params"] as? [String: Any]
                let text = ((params?["prompt"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
                let meta = (params?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
                return mac.prompted(.init(text: text, promptID: meta?["promptId"] as? String ?? "",
                                          steer: meta?["steer"] as? Bool ?? false, resend: meta?["resend"] as? Bool ?? false))
            default:
                return mac.takeKept() + [reply("{}")]
            }
        }
    }

    static let summary = AgentSessionSummary(id: "s1", name: "lane", harness: "codex", agentName: "Codex",
                                             cwd: "/tmp/w", workspaceTitle: "w", macName: "mini")

    /// - Parameter suite: where the hub keeps messages across an app close (a run of the app shares
    ///   one; by default each chat opened here has its own, so no test reads another's).
    func openChat(_ mac: Mac, suite: String = "instant-send-\(UUID().uuidString)",
                  configure: (AcpmuxHub) -> Void = { _ in }) async throws -> (AcpmuxHub, MockMacLink, AcpmuxSessionSource, AgentChatStore) {
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        hub.pendingPrompts = PendingPromptStore(suite: suite)
        configure(hub)
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        #expect(hub.isReady)
        let source = hub.source(sessionID: "s1", summary: Self.summary)
        let store = AgentChatStore(source: source)
        for _ in 0..<200 { await Task.yield() }
        return (hub, link, source, store)
    }

    func settle(_ until: () -> Bool) async {
        for _ in 0..<3000 where !until() { await Task.yield() }
    }

    /// The slow link delivers: any request's reply brings the records kept back.
    func deliver(_ mac: Mac, _ source: AcpmuxSessionSource) {
        mac.holds = false
        source.send(.setMode("default"))
    }

    @Test func aMessageOnALiveLinkShowsInTheSendsOwnCallBeforeTheMacAnswers() async throws {
        let mac = Mac()
        mac.holds = true // the Mac's record of it is seconds away
        let (hub, _, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        let promptID = try #require(store.send(prompt: "fix the build"))
        // Before anything is awaited: the source already shows it (the store draws it on its next turn
        // of the main queue, in the same frame).
        #expect(source.shown.map(\.promptID) == [promptID], "shown in the send's own call")
        await settle { !store.turns.isEmpty }
        #expect(store.turns.map(\.prompt) == ["fix the build"])
        #expect(store.turns.first?.promptID == promptID)
        let shownTurn = try #require(store.turns.first?.id)
        #expect(shownTurn == AcpmuxSessionSource.shownTurnID(promptID))
        #expect(store.isRunning, "the composer offers Stop at once, as ChatGPT's does")
        #expect(store.startLabels[shownTurn] == nil, "a live link: its working row says Working, not Waiting for mini")
        #expect(store.isReplayed(shownTurn), "drawn in place: the list adds no fade of its own under the flight")
        #expect(store.clientError == nil)
        #expect(store.returnedDraft == nil)
        // It went to the Mac at once too: showing it waits for nothing and holds nothing back.
        await settle { mac.prompts.count == 1 }
        #expect(mac.prompts.map(\.promptID) == [promptID])
        #expect(mac.prompts.first?.resend == false)

        // The Mac's record arrives: one turn, the Mac's, where the shown one was, in one change.
        let watcher = TurnWatcher(store)
        deliver(mac, source)
        await settle { store.turns.first?.id == "t1" }
        for _ in 0..<200 { await Task.yield() }
        #expect(store.turns.map(\.id) == ["t1"], "one turn, never the shown one beside the Mac's")
        #expect(store.turns.map(\.prompt) == ["fix the build"])
        #expect(store.turns.first?.promptID == promptID)
        #expect(store.isReplayed("t1"), "the record replaces it in place: no second animation")
        let changes = watcher.changes
        #expect(!changes.contains { $0.isEmpty }, "never a change with the message gone: \(changes)")
        #expect(!changes.contains { $0.count > 1 }, "never a change with it twice: \(changes)")
        #expect(source.shown.isEmpty)
        #expect(store.returnedDraft == nil)
        #expect(mac.prompts.count == 1, "sent once")
    }

    @Test func theMacsRecordArrivingTwiceDrawsOneMessage() async throws {
        let mac = Mac()
        let (hub, link, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        let promptID = try #require(store.send(prompt: "once"))
        await settle { store.turns.first?.id == "t1" }
        // The link drops and comes back: the attach replays the same records, and the phone, not
        // sure its prompt arrived, sends it again as a resend under the same id.
        await hub.bind(nil)
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        for _ in 0..<500 { await Task.yield() }
        #expect(store.turns.map(\.id) == ["t1"])
        #expect(store.turns.map(\.prompt) == ["once"])
        #expect(Set(mac.prompts.map(\.promptID)) == [promptID], "the same id every time it goes")
        #expect(mac.prompts.dropFirst().allSatisfy { $0.resend }, "again only as a resend, which acpmux runs once")
        #expect(source.shown.isEmpty)
        #expect(store.returnedDraft == nil)
    }

    @Test func aSecondMessageBehindOneTheMacHasNotRecordedWaitsInTheQueueRow() async throws {
        let mac = Mac()
        mac.holds = true
        let (hub, _, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        let first = try #require(store.send(prompt: "one"))
        let second = try #require(store.send(prompt: "two"))
        #expect(source.shown.map(\.promptID) == [first, second])
        await settle { store.turns.count == 1 && store.queue.count == 1 }
        #expect(store.turns.map(\.prompt) == ["one"], "the first is the turn")
        #expect(store.queue.map(\.text) == ["two"], "the second waits under it, where the Mac will queue it")
        deliver(mac, source)
        await settle { store.turns.first?.id == "t1" && source.shown.isEmpty }
        for _ in 0..<200 { await Task.yield() }
        #expect(store.turns.map(\.id) == ["t1"])
        #expect(store.queue.map(\.id) == [second], "the Mac's queue row took the shown one's place")
        #expect(mac.prompts.map(\.text) == ["one", "two"], "in the order they were sent")
    }

    @Test func aSteerShowsInTheRunningTurnAtOnceAndStaysWhereItIsDrawn() async throws {
        let mac = Mac()
        let (hub, _, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.send(prompt: "start")
        await settle { store.turns.first?.id == "t1" && source.shown.isEmpty }
        mac.holds = true
        let steer = try #require(store.send(prompt: "also the tests", steer: true))
        func steers() -> [String] {
            store.turns.flatMap(\.items).compactMap { if case .steer(let message) = $0 { message.promptID } else { nil } }
        }
        await settle { !steers().isEmpty }
        #expect(steers() == [steer], "in the running turn, before the Mac has it")
        #expect(store.turns.map(\.id) == ["t1"], "no turn of its own")
        #expect(store.queue.isEmpty, "not a queue row that then turns into a steer")
        deliver(mac, source)
        await settle { source.shown.isEmpty }
        for _ in 0..<200 { await Task.yield() }
        #expect(steers() == [steer], "the Mac's record adds none and moves none")
        #expect(store.turns.map(\.id) == ["t1"])
    }

    @Test func aMessageTheMacRefusesLeavesTheTranscriptAndComesBackToTheComposer() async throws {
        let mac = Mac()
        mac.refuses = true
        let (hub, _, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        store.send(prompt: "ship it")
        #expect(source.shown.count == 1)
        await settle { store.returnedDraft != nil }
        #expect(store.turns.isEmpty, "it never ran: it is not left in the transcript as if it had")
        #expect(store.returnedDraft?.text == "ship it", "the text is never lost")
        #expect(store.clientError?.contains("signed out") == true, "with the Mac's reason: \(store.clientError ?? "nil")")
        #expect(store.canRetryPrompt)
        #expect(source.shown.isEmpty)
        // Sent again from the composer, it goes under the same id (acpmux would run it once).
        mac.refuses = false
        let again = try #require(store.send(prompt: "ship it"))
        #expect(again == store.turns.first?.promptID || again == source.shown.first?.promptID)
        await settle { store.turns.first?.id == "t1" }
        #expect(store.turns.map(\.prompt) == ["ship it"])
        #expect(mac.prompts.map(\.promptID) == [again])
    }

    @Test func aMessageWhoseLinkDropsUnderItStaysShownAndGoesOnce() async throws {
        let mac = Mac()
        mac.holds = true
        let (hub, link, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        let promptID = try #require(store.send(prompt: "keep going"))
        await settle { !store.turns.isEmpty && mac.prompts.count == 1 }
        let shownTurn = AcpmuxSessionSource.shownTurnID(promptID)
        // The link drops before the Mac's record comes: the message stays, saying what it waits for.
        await hub.bind(nil)
        await settle { store.startLabels[shownTurn] != nil }
        #expect(store.turns.map(\.prompt) == ["keep going"])
        #expect(store.startLabels[shownTurn] == "Waiting for mini…")
        #expect(store.returnedDraft == nil)
        // Back: it goes again as a resend under its id, and the Mac's one record takes its place.
        mac.holds = false
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { store.turns.first?.id == "t1" }
        deliver(mac, source)
        await settle { store.turns.first?.id == "t1" }
        for _ in 0..<200 { await Task.yield() }
        #expect(store.turns.map(\.id) == ["t1"])
        #expect(store.turns.map(\.prompt) == ["keep going"])
        #expect(Set(mac.prompts.map(\.promptID)) == [promptID])
        #expect(mac.prompts.dropFirst().allSatisfy { $0.resend })
        #expect(source.shown.isEmpty)
        #expect(store.returnedDraft == nil)
    }

    // MARK: Offline, never recorded, and the app closing under a message

    @Test func aMessageSentWithTheLinkDownShowsWaitsAndGoesOnceWhenItIsBack() async throws {
        let mac = Mac()
        let (hub, link, source, store) = try await openChat(mac)
        await hub.bind(nil)
        await settle { !hub.isReady }
        let promptID = try #require(store.send(prompt: "while offline"))
        await settle { !store.turns.isEmpty }
        let shownTurn = AcpmuxSessionSource.shownTurnID(promptID)
        #expect(store.turns.map(\.prompt) == ["while offline"], "in the transcript at once, with no link")
        #expect(store.startLabels[shownTurn] == "Waiting for mini…", "saying what it waits for")
        #expect(mac.prompts.isEmpty)
        #expect(hub.pendingPrompts.count == 1, "and on disk, in case the app closes")
        await hub.bind(try await link.openChannel(service: "acpmux", args: [:]))
        await settle { store.turns.first?.id == "t1" }
        for _ in 0..<300 { await Task.yield() }
        #expect(store.turns.map(\.id) == ["t1"])
        #expect(mac.prompts.map(\.promptID) == [promptID], "delivered exactly once")
        #expect(source.shown.isEmpty)
        #expect(hub.pendingPrompts.count == 0, "the Mac's record ends the wait on disk too")
    }

    @Test func aMessageTheAppClosedUnderGoesOnceWhenItsChatOpensAgain() async throws {
        let suite = "instant-send-\(UUID().uuidString)"
        let mac = Mac()
        mac.loses = true // the app is killed with the message on its way: the Mac never has it
        let (first, _, _, firstStore) = try await openChat(mac, suite: suite)
        let promptID = try #require(firstStore.send(prompt: "before the app closed"))
        await settle { mac.lost == 1 }
        #expect(PendingPromptStore(suite: suite).count == 1)
        await first.bind(nil) // that run of the app is gone

        mac.loses = false
        let (hub, _, source, store) = try await openChat(mac, suite: suite)
        defer { withExtendedLifetime(hub) {} }
        await settle { store.turns.first?.id == "t1" }
        for _ in 0..<300 { await Task.yield() }
        #expect(store.turns.map(\.prompt) == ["before the app closed"], "its text is not lost with the app")
        #expect(mac.prompts.map(\.promptID) == [promptID], "under the id it was sent with, once")
        #expect(mac.prompts.first?.resend == true, "as a resend: the Mac checks its log before it runs it")
        #expect(source.shown.isEmpty)
        #expect(store.returnedDraft == nil)
        #expect(PendingPromptStore(suite: suite).count == 0)
    }

    @Test func aMessageTheMacRecordedBeforeTheAppClosedIsNotSentAgain() async throws {
        let suite = "instant-send-\(UUID().uuidString)"
        let mac = Mac()
        mac.holds = true // the Mac has it and wrote its record; the app closes before the record comes
        let (first, _, _, firstStore) = try await openChat(mac, suite: suite)
        let promptID = try #require(firstStore.send(prompt: "ran already"))
        await settle { mac.prompts.count == 1 }
        #expect(PendingPromptStore(suite: suite).count == 1)
        await first.bind(nil)

        let (hub, _, source, store) = try await openChat(mac, suite: suite)
        defer { withExtendedLifetime(hub) {} }
        await settle { store.turns.first?.id == "t1" }
        for _ in 0..<500 { await Task.yield() }
        #expect(store.turns.map(\.id) == ["t1"], "the Mac's record is the message: one turn")
        #expect(store.turns.first?.promptID == promptID)
        #expect(mac.prompts.count == 1, "not sent a second time")
        #expect(source.shown.isEmpty)
        #expect(PendingPromptStore(suite: suite).count == 0)
    }

    @Test func aMessageKeptTooLongComesBackToTheComposerInsteadOfRunning() async throws {
        let suite = "instant-send-\(UUID().uuidString)"
        let mac = Mac()
        mac.loses = true
        let (first, _, _, firstStore) = try await openChat(mac, suite: suite)
        firstStore.send(prompt: "from hours ago")
        await settle { mac.lost == 1 }
        await first.bind(nil)

        mac.loses = false
        let (hub, _, _, store) = try await openChat(mac, suite: suite) { $0.pendingResendWindow = .zero }
        defer { withExtendedLifetime(hub) {} }
        await settle { store.returnedDraft != nil }
        #expect(store.returnedDraft?.text == "from hours ago", "its text is back in the composer")
        #expect(store.turns.isEmpty, "no agent turn starts from a message that old")
        #expect(mac.prompts.isEmpty)
        #expect(store.clientError?.contains("closed") == true, "saying why: \(store.clientError ?? "nil")")
        #expect(PendingPromptStore(suite: suite).count == 0)
    }

    @Test func aMessageWhoseRecordIsLateSaysItWaitsAndIsNotTakenBack() async throws {
        let mac = Mac()
        mac.holds = true // written to a live link; the Mac's record does not come
        let (hub, _, source, store) = try await openChat(mac) { $0.unrecordedNoticeAfter = .milliseconds(40) }
        defer { withExtendedLifetime(hub) {} }
        let promptID = try #require(store.send(prompt: "anyone there"))
        let shownTurn = AcpmuxSessionSource.shownTurnID(promptID)
        await settle { mac.prompts.count == 1 }
        #expect(store.startLabels[shownTurn] == nil)
        try await waitUntil("the working row says it waits for the Mac") { store.startLabels[shownTurn] != nil }
        #expect(store.startLabels[shownTurn] == "Waiting for mini…")
        #expect(store.turns.map(\.prompt) == ["anyone there"], "still in the transcript")
        #expect(store.returnedDraft == nil, "not taken back: the Mac may only be slow")
        deliver(mac, source)
        await settle { store.turns.first?.id == "t1" }
        #expect(store.turns.map(\.id) == ["t1"])
        #expect(mac.prompts.count == 1)
    }

    /// With cmux#79431 a Mac sends the chat's row as a patch and an answer's later chunks compact.
    /// The message shown at the send is still replaced by the Mac's record in one change: one
    /// turn at every step, the answer under it, the row as the patch left it. With a patch on a
    /// base the phone never held, the phone asks for the row whole and the chat is the same.
    @Test(arguments: [false, true]) func theMacsRecordReplacesTheShownMessageWhenItsRowComesAsAPatch(_ gap: Bool) async throws {
        let mac = Mac()
        mac.compact = true
        mac.gap = gap
        let (hub, _, source, store) = try await openChat(mac)
        defer { withExtendedLifetime(hub) {} }
        // The row came whole once after the list (the base the patch applies to).
        try await waitUntil("the row held") { hub.sessions["s1"]?.preview == "before" }
        let watcher = TurnWatcher(store)
        let promptID = try #require(store.send(prompt: "fix the build"))
        // The source shows it in the send's own call; the store draws it on its next turn of the main queue.
        #expect(source.shown.map(\.promptID) == [promptID] || store.turns.first?.id == "t1", "shown in the send's own call")
        try await waitUntil("the Mac's record and its answer") { store.turns.first?.id == "t1" && store.turns.first?.answerMarkdown == "Hello there" }
        let changes = watcher.changes
        #expect(changes.allSatisfy { $0.count == 1 }, "one turn at every change, never none and never two: \(changes)")
        #expect(store.turns.map(\.prompt) == ["fix the build"])
        #expect(mac.prompts.count == 1, "sent once")
        #expect(hub.pendingPrompts.count == 0, "nothing waits on disk once the Mac has it")
        try await waitUntil("the row") { hub.sessions["s1"]?.preview == (gap ? "resynced" : "fix the build") }
        #expect(mac.resyncs == (gap ? 1 : 0))
    }
}

/// Every state of a store's turns after a change to them (their ids), for as long as it lives.
@MainActor
private final class TurnWatcher {
    private let store: AgentChatStore
    private(set) var changes: [[String]] = []

    init(_ store: AgentChatStore) {
        self.store = store
        watch()
    }

    private func watch() {
        withObservationTracking { _ = store.turns } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.changes.append(self.store.turns.map(\.id))
                self.watch()
            }
        }
    }

}

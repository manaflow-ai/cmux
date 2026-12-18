import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A chat that is gone from the Mac never leaves a dead tab on the phone (verifier, 2026-12-13,
/// V7.2: tapping the row of a chat deleted on the Mac opened a tab that said "Session exposure
/// could not be resolved" over a "Loading chat…" spinner that never ended, 90 s and counting).
///
/// - Open asks the Mac first, also when the phone still holds the chat's row (a row can outlive
///   its chat: a removal still on its way, a link that stalled): a chat the Mac says is gone
///   makes no tab, and the person is told.
/// - A tab whose chat is gone (deleted after it opened, or opened by another route) stops
///   asking for its history, says so once, and reports it so its tab can close.
/// - A Mac that cannot say (an older phone host) still ends: a history read refused as an
///   unresolved session a bounded number of times in a row is a chat that is gone.
/// - Nothing but the Mac's own "gone" stops an open: an answer the phone cannot read opens the
///   chat as before (real pair, 43a45600: every open ended in "Can't reach agents").
///
/// The stand-in Mac (``Mac``) is a phone's view of one: acpmux behind the Mac's phone host. It
/// answers only what `phone-chat-presence.json` writes, the file acpmux's test
/// (`the_phones_presence_check_hears_here_and_gone_from_this_daemon`) and the phone host's
/// (`tests/chat_presence.rs`, through the real link and splice) hold their ends to. Two earlier
/// stand-ins answered questions no Mac answers a phone (`_acpmux/sessions {ids}`, then rows by
/// key), and these tests passed while the product failed on a real pair.
@MainActor
@Suite struct AgentChatGoneTests {
    typealias Seen = AgentChatsLiveTests.Seen

    /// The Mac's agent service as a phone reaches it (acpmux behind the Mac's phone host).
    struct Mac: Sendable {
        /// The phone host says when acpmux knows no such chat (`data.reason` `session.unknown`).
        /// False: an older Mac, whose refusal of a chat that is gone reads as a slow service's.
        var saysUnknown = true
        /// What `initialize` lists. Rows by key are listed by every acpmux and refused to a phone.
        var capabilities = ["info-rows-v1"]
        /// The rows its list answers: `sess-stale` is a row that outlived its chat.
        var listed = ["sess-a", "sess-stale"]
        /// The chats it has: `sess-b` is past the list's first page.
        var has: Set<String> = ["sess-a", "sess-b"]
        /// Chats it has whose history read is refused all the same (a slow agent service is
        /// refused as an unresolved session too).
        var attachRefused: Set<String> = []
        /// Chats it has whose info read is refused as unresolved, with no reason (slow service).
        var infoRefused: Set<String> = []
        var whole = false

        static func row(_ id: String) -> String { #"{"sessionId":"\#(id)","harness":"claude","cwd":"/Users/me/src/app","status":"idle","lastSeq":0}"# }
        /// The phone host's answer to a request whose session it could not resolve in time
        /// (`services.rs` `unresolved_reply`; the fixture's `phone.unresolved`).
        static let unresolved = #"{"code":-32602,"message":"Session exposure could not be resolved"}"#
        /// The same when acpmux said no session matches (the fixture's `phone.gone`).
        static let unknown = #"{"code":-32602,"message":"Session exposure could not be resolved","data":{"reason":"session.unknown"}}"#
        /// acpmux's refusal of rows by key on any connection but the Mac's own socket (the
        /// fixture's `acpmux.rowsByKey`), which the phone host passes back as it is.
        static let rowsByKey = #"{"code":-32602,"message":"sessionIds is read on this machine's socket only"}"#

        /// The refusal of a request that names chat `id`, which this Mac does not have.
        var gone: String { saysUnknown ? Self.unknown : Self.unresolved }
    }

    nonisolated static func acpmux(_ seen: Seen, _ mac: Mac = Mac()) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            seen.acpmux(method, params)
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            func refuse(_ error: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"error":\#(error)}"#.utf8) }
            let named = params["sessionId"] as? String ?? ""
            switch method {
            case "initialize":
                let listed = mac.capabilities.map { #""\#($0)""# }.joined(separator: ",")
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":[\#(listed)]}}}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[\#(mac.listed.map(Mac.row).joined(separator: ","))],"nextCursor":\#(mac.whole ? "null" : #""c1""#)}"#)]
            case "_acpmux/sessions":
                // No Mac reads `ids`: it answers the list it was asked for, and no `missing`.
                return [reply(#"{"sessions":[],"nextCursor":null}"#)]
            case "_acpmux/info":
                if params["sessionIds"] != nil { return [refuse(Mac.rowsByKey)] }
                guard mac.has.contains(named) else { return [refuse(mac.gone)] }
                return [mac.infoRefused.contains(named) ? refuse(Mac.unresolved) : reply(Mac.row(named))]
            case "_acpmux/attach":
                guard mac.has.contains(named) else { return [refuse(mac.gone)] }
                guard !mac.attachRefused.contains(named) else { return [refuse(Mac.unresolved)] }
                return [reply(#"{"events":[],"lastSeq":0,"hasMore":false}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    func connected(_ seen: Seen, _ mac: Mac = Mac()) async throws -> (LiveWorkspaceCreationBackend, WorkspaceSync, AcpmuxHub) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await AgentChatsLiveTests.daemon(seen).openChannel(service: "daemon", args: [:]), macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen, mac).openChannel(service: "acpmux", args: [:]))
        await hub.restOfList?.value
        hold.hub = hub
        #expect(hub.isReady)
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), sync, hub)
    }

    /// What the test heard from the hub and the chat's events.
    @MainActor final class Heard {
        var reported: [(String, Bool)] = []
        var said: [String] = []
        var loading: Bool?
    }

    static func flat(_ event: AgentSessionEvent) -> [AgentSessionEvent] {
        if case .batch(let events) = event { return events.flatMap(flat) }
        return [event]
    }

    static func chat(_ id: String) -> AgentChatListing {
        AgentChatListing(id: id, title: "A chat", harness: "claude", cwd: "/x", status: "idle", updatedAt: nil, archived: false)
    }

    /// The chats the phone asked the Mac about, one id per `_acpmux/info` read.
    static func asks(_ seen: Seen) -> [String] {
        seen.acpmuxCalls.filter { $0.0 == "_acpmux/info" }.compactMap { $0.1["sessionId"] as? String }
    }

    static func attaches(_ seen: Seen, _ id: String) -> Int {
        seen.acpmuxCalls.filter { $0.0 == "_acpmux/attach" && $0.1["sessionId"] as? String == id }.count
    }

    /// The row of a chat deleted on the Mac is tapped: the Mac is asked, says it has none, and no
    /// tab is made. The person is told in a sentence.
    @Test func openingAChatTheMacNoLongerHasMakesNoTab() async throws {
        let seen = Seen()
        let (backend, sync, _) = try await connected(seen)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        do {
            _ = try await backend.openAgentChat(Self.chat("sess-gone"), in: workspace)
            Issue.record("a tab was opened on a chat the Mac no longer has")
        } catch let error as WorkspaceCreationError {
            #expect(error.isForPerson)
            #expect(error.message == "This chat is no longer on your Mac.")
        }
        #expect(seen.mutations.isEmpty, "the Mac was asked for a tab of a chat it no longer has: \(seen.mutations)")

        do {
            _ = try await backend.openAgentChatInNewWorkspace(Self.chat("sess-gone"), on: "m")
            Issue.record("a workspace was made for a chat the Mac no longer has")
        } catch let error as WorkspaceCreationError {
            #expect(error.message == "This chat is no longer on your Mac.")
        }
        #expect(seen.mutations.isEmpty, "a workspace was made for a chat the Mac no longer has: \(seen.mutations)")
    }

    /// The phone still holds the row of a chat the Mac deleted (the removal has not arrived: the
    /// link stalled). Tapping it asks the Mac all the same, and makes no tab (verifier,
    /// 2026-12-13: the open answered "here" from the held row and a dead tab opened).
    @Test func openingAChatWhoseRowThePhoneStillHoldsAsksTheMac() async throws {
        let seen = Seen()
        let (backend, sync, hub) = try await connected(seen)
        #expect(hub.sessions["sess-stale"] != nil, "the phone holds the stale row")
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        do {
            _ = try await backend.openAgentChat(Self.chat("sess-stale"), in: workspace)
            Issue.record("a tab was opened on a chat the Mac no longer has")
        } catch let error as WorkspaceCreationError {
            #expect(error.message == "This chat is no longer on your Mac.")
        }
        #expect(seen.mutations.isEmpty, "the Mac was asked for a tab of a chat it no longer has: \(seen.mutations)")
        #expect(Self.asks(seen).contains("sess-stale"))
    }

    /// A chat the Mac has opens after one read by id, whether or not the phone holds its row.
    @Test func openingAChatTheMacHasAsksOnce() async throws {
        let seen = Seen()
        let (backend, sync, _) = try await connected(seen)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        _ = try await backend.openAgentChat(Self.chat("sess-b"), in: workspace)
        #expect(seen.mutations.map { $0["cmd"] as? String } == ["new-conversation-tab"])
        #expect(Self.asks(seen).filter { $0 == "sess-b" }.count == 1)
    }

    /// Only the Mac's own "gone" stops an open. A live chat whose check is refused with no
    /// reason, on a Mac that cannot say, or on a hub that is not connected, opens as it did
    /// before the check existed: never "Can't reach agents" for a chat the list shows (real
    /// pair, 43a45600: the check asked what the Mac refuses a phone, and no chat opened).
    @Test func anAnswerThePhoneCannotReadNeverStopsAnOpen() async throws {
        for mac in [Mac(infoRefused: ["sess-a", "sess-b"]), Mac(saysUnknown: false, infoRefused: ["sess-b"]), Mac(saysUnknown: false)] {
            let seen = Seen()
            let (backend, sync, _) = try await connected(seen, mac)
            let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
            _ = try await backend.openAgentChat(Self.chat("sess-b"), in: workspace)
            #expect(seen.mutations.map { $0["cmd"] as? String } == ["new-conversation-tab"], "\(mac)")
        }
        // No rows-by-key read is ever sent: acpmux refuses it to a phone.
        let seen = Seen()
        let (backend, sync, hub) = try await connected(seen)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        _ = try await backend.openAgentChat(Self.chat("sess-a"), in: workspace)
        _ = await hub.presence(of: "sess-gone")
        #expect(!seen.acpmuxCalls.contains { $0.0 == "_acpmux/info" && $0.1["sessionIds"] != nil })
        #expect(!seen.acpmuxCalls.contains { $0.0 == "_acpmux/sessions" && $0.1["ids"] != nil })
    }

    /// The hub's own word: the Mac's row is here, a chat it names missing and refuses is gone
    /// (held row or not), and a Mac that does not answer, or cannot say, is unknown: never gone.
    @Test func presenceSaysHereGoneOrUnknown() async throws {
        let seen = Seen()
        let (_, _, hub) = try await connected(seen)
        #expect(await hub.presence(of: "sess-a") == .here)
        #expect(await hub.presence(of: "sess-b") == .here)
        #expect(await hub.presence(of: "sess-gone") == .gone)
        #expect(await hub.presence(of: "sess-stale") == .gone)
        await hub.bind(nil)
        #expect(await hub.presence(of: "sess-gone") == .unknown)

        // An older Mac: its refusal of a chat that is gone is a slow service's too.
        let old = Seen()
        let (_, _, before) = try await connected(old, Mac(saysUnknown: false))
        #expect(await before.presence(of: "sess-a") == .here)
        #expect(await before.presence(of: "sess-gone") == .unknown)
        // A chat the Mac has, refused with no reason (slow service): unknown, never gone.
        let slow = Seen()
        let (_, _, slowHub) = try await connected(slow, Mac(infoRefused: ["sess-b"]))
        #expect(await slowHub.presence(of: "sess-b") == .unknown)
        // acpmux's own not-found, with no phone host between, is gone; another error is not.
        #expect(AcpmuxHub.saysGone(AcpmuxConnection.RPCError(code: -32002, message: #"no session matches "x""#, reason: nil)))
        #expect(!AcpmuxHub.saysGone(AcpmuxConnection.RPCError(code: -32002, message: #"no peer "far""#, reason: nil)))
        #expect(!AcpmuxHub.saysGone(AcpmuxConnection.RPCError(code: -32602, message: "sessionIds is read on this machine's socket only", reason: nil)))
    }

    /// A chat's tab: its source, which the hub holds only weakly (a chat nobody keeps goes away
    /// and its reads stop), and the task that hears it.
    @MainActor final class Tab {
        let source: AcpmuxSessionSource
        let reading: Task<Void, Never>
        init(source: AcpmuxSessionSource, reading: Task<Void, Never>) { (self.source, self.reading) = (source, reading) }
        func close() { reading.cancel() }
    }

    /// The tab of chat `id`, and what the test heard of it.
    func tab(of id: String, on hub: AcpmuxHub, _ heard: Heard) -> Tab {
        hub.onChatGone = { id, nothingShown in heard.reported.append((id, nothingShown)) }
        let summary = AgentSessionSummary(id: "s20", name: "A chat", harness: "claude", agentName: "Claude", cwd: "/x", workspaceTitle: "main",
                                          macName: "Studio", macID: "m")
        let source = hub.source(sessionID: id, summary: summary)
        let events = source.events()
        return Tab(source: source, reading: Task { @MainActor in
            for await event in events {
                for one in Self.flat(event) {
                    if case .clientError(let message) = one { heard.said.append(message) }
                    if case .historyLoading(let on) = one { heard.loading = on }
                }
            }
        })
    }

    /// A tab is open on a chat the Mac no longer has. Its history read is refused; the phone
    /// asks whether the chat is there, hears it is not, and stops: no more reads, the loading
    /// state ends, the person is told once, and the tab is reported so it can close.
    @Test(.timeLimit(.minutes(1))) func aTabOfAChatThatIsGoneStopsLoadingAndSaysSo() async throws {
        let seen = Seen()
        let (_, _, hub) = try await connected(seen)
        let heard = Heard()
        let open = tab(of: "sess-gone", on: hub, heard)
        defer { open.close() }
        // The first refusal is said too; the last word is that the chat is gone.
        await ReattachCatchUpLiveTests.waitUntil { !heard.reported.isEmpty && heard.said.last == "This chat is no longer on Studio." }
        #expect(heard.reported.map(\.0) == ["sess-gone"])
        #expect(heard.reported.first?.1 == true)
        #expect(heard.said.last == "This chat is no longer on Studio.")
        #expect(heard.loading == false, "the chat still says it is loading")
        // The Mac said so after the first refusal: one read, not a run of them.
        let attaches = Self.attaches(seen, "sess-gone")
        #expect(attaches == 1)
        try await Task.sleep(for: .seconds(2)) // test: two retry delays (250 ms, 500 ms) would have fired
        #expect(Self.attaches(seen, "sess-gone") == attaches, "the tab kept asking for a chat that is gone")
        #expect(heard.reported.count == 1)
    }

    /// A Mac that cannot say whether it has the chat (an older phone host): the history read
    /// is refused as an unresolved session again and again. The phone stops after
    /// ``AcpmuxSessionSource/goneAfterRefusals`` in a row and says the chat is gone; it never
    /// asks for ever (verifier, 2026-12-13: nine reads in 47 s and counting).
    @Test(.timeLimit(.minutes(1))) func aTabOnAMacThatCannotSayStopsAfterABoundedNumberOfReads() async throws {
        let seen = Seen()
        let (_, _, hub) = try await connected(seen, Mac(saysUnknown: false))
        let heard = Heard()
        let open = tab(of: "sess-gone", on: hub, heard)
        defer { open.close() }
        // Four waits between five reads (250 ms doubling): under 4 s. Bounded here so a tab that
        // never stops fails with what it did, not with the suite's time limit.
        let deadline = ContinuousClock.now + .seconds(30)
        // The tab hears the chat's events on its own task: the report alone can come a turn before
        // the last word and the end of loading are heard (seen once in a whole-target run).
        await ReattachCatchUpLiveTests.waitUntil {
            !heard.reported.isEmpty && heard.said.last == "This chat is no longer on Studio." && heard.loading == false
                || ContinuousClock.now > deadline
        }
        let infos = seen.acpmuxCalls.filter { $0.0 == "_acpmux/info" && $0.1["sessionId"] as? String == "sess-gone" }.count
        #expect(heard.reported.map(\.0) == ["sess-gone"], "attaches \(Self.attaches(seen, "sess-gone")), infos \(infos), said \(heard.said)")
        #expect(heard.said.last == "This chat is no longer on Studio.")
        #expect(heard.loading == false, "the chat still says it is loading")
        #expect(Self.attaches(seen, "sess-gone") == AcpmuxSessionSource.goneAfterRefusals)
        try await Task.sleep(for: .seconds(2)) // test: long enough for a read the stop did not prevent to show
        #expect(Self.attaches(seen, "sess-gone") == AcpmuxSessionSource.goneAfterRefusals, "the tab kept asking")
    }

    /// The same refusal for a chat the Mac says it has (its agent service was slow to resolve
    /// it): the tab keeps trying and is never called gone, however many refusals.
    @Test(.timeLimit(.minutes(1))) func aRefusedChatTheMacStillHasIsNeverCalledGone() async throws {
        let seen = Seen()
        let (_, _, hub) = try await connected(seen, Mac(attachRefused: ["sess-b"]))
        let heard = Heard()
        let open = tab(of: "sess-b", on: hub, heard)
        defer { open.close() }
        await ReattachCatchUpLiveTests.waitUntil { Self.attaches(seen, "sess-b") > AcpmuxSessionSource.goneAfterRefusals }
        #expect(heard.reported.isEmpty, "a chat the Mac has was called gone")
        #expect(!heard.said.contains("This chat is no longer on Studio."))
    }

    #if os(macOS)
    /// The hub and the stand-in Mac against `phone-chat-presence.json`, the file acpmux's test
    /// and the phone host's test hold their ends to: the hub sends exactly the request written
    /// there and no other, and the stand-in's refusals are the ones written there.
    /// macOS only: the file is read from the checkout.
    @Test func theStandInMacSaysOnlyWhatTheRealOneDoes() async throws {
        var root = URL(fileURLWithPath: CheckoutPath.of(#filePath))
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let text = try String(contentsOf: root.appendingPathComponent("cmux-tui/crates/acpmux/tests/fixtures/phone-chat-presence.json"), encoding: .utf8)
        func parsed(_ json: String) throws -> NSDictionary {
            try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
        }
        let written = try parsed(text.replacingOccurrences(of: "$KEY", with: "sess-gone"))
        let phone = try #require(written["phone"] as? NSDictionary)
        let acpmux = try #require(written["acpmux"] as? NSDictionary)
        let (gone, unresolved, rows) = (try parsed(Mac.unknown), try parsed(Mac.unresolved), try parsed(Mac.rowsByKey))
        #expect(gone == phone["gone"] as? NSDictionary)
        #expect(unresolved == phone["unresolved"] as? NSDictionary)
        #expect(rows == acpmux["rowsByKey"] as? NSDictionary)
        let reason = ((phone["gone"] as? NSDictionary)?["data"] as? NSDictionary)?["reason"] as? String
        #expect(reason == AcpmuxHub.unknownSessionReason)

        let seen = Seen()
        let (_, _, hub) = try await connected(seen)
        let before = seen.acpmuxCalls.count
        #expect(await hub.presence(of: "sess-gone") == .gone)
        let sent = Array(seen.acpmuxCalls.dropFirst(before))
        let ask = try #require(written["ask"] as? NSDictionary)
        #expect(sent.map(\.0) == [ask["method"] as? String])
        let params = sent.first.map { $0.1 as NSDictionary }
        #expect(params == ask["params"] as? NSDictionary)
    }
    #endif
}

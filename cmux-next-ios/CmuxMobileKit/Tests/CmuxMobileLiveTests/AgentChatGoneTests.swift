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
/// - A Mac that cannot say (no `info-rows-v1`) still ends: a history read refused as an
///   unresolved session a bounded number of times in a row is a chat that is gone.
///
/// The stand-in Mac (``Mac``) lists and answers only what the real one does: the first version
/// of these tests had it list `session-list-ids-v1` and answer `_acpmux/sessions {ids}` with
/// `missing`, which no Mac does, and they passed while the product spun for ever
/// (``theStandInMacSaysOnlyWhatTheRealOneDoes()`` and acpmux's
/// `the_phones_presence_check_hears_here_and_gone_from_this_daemon` hold both ends to one file).
@MainActor
@Suite struct AgentChatGoneTests {
    typealias Seen = AgentChatsLiveTests.Seen

    /// The Mac's agent service as a phone reaches it (acpmux behind the Mac's phone host).
    struct Mac: Sendable {
        /// What `initialize` lists. `tests/fixtures/phone-chat-presence.json` names them.
        var capabilities = ["info-rows-v1"]
        /// The rows its list answers: `sess-stale` is a row that outlived its chat.
        var listed = ["sess-a", "sess-stale"]
        /// The chats it has: `sess-b` is past the list's first page.
        var has: Set<String> = ["sess-a", "sess-b"]
        /// Chats it has whose history read is refused all the same (a slow agent service is
        /// refused as an unresolved session too).
        var attachRefused: Set<String> = []
        var whole = false

        static func row(_ id: String) -> String { #"{"sessionId":"\#(id)","harness":"claude","cwd":"/Users/me/src/app","status":"idle","lastSeq":0}"# }
        /// The phone host's answer to a request whose session it cannot resolve (`services.rs`
        /// `unresolved_reply`): a chat that is gone, and one whose `_acpmux/info` was slow.
        static let unresolved = #"{"code":-32602,"message":"Session exposure could not be resolved"}"#

        /// `_acpmux/info {sessionIds, row: true}` (acpmux `info.rs` `rows_reply`).
        func rows(_ keys: [String]) -> String {
            let (known, missing) = (keys.filter(has.contains), keys.filter { !has.contains($0) })
            return #"{"rows":[\#(known.map(Self.row).joined(separator: ","))],"missing":[\#(missing.map { #""\#($0)""# }.joined(separator: ","))],"rest":[]}"#
        }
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
                if let keys = params["sessionIds"] as? [String] {
                    guard mac.capabilities.contains("info-rows-v1"), params["row"] as? Bool == true else {
                        return [refuse(#"{"code":-32602,"message":"missing sessionId"}"#)]
                    }
                    return [reply(mac.rows(keys))]
                }
                return [mac.has.contains(named) ? reply(Mac.row(named)) : refuse(Mac.unresolved)]
            case "_acpmux/attach":
                guard mac.has.contains(named), !mac.attachRefused.contains(named) else { return [refuse(Mac.unresolved)] }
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

    static func asks(_ seen: Seen) -> [[String]] {
        seen.acpmuxCalls.filter { $0.0 == "_acpmux/info" }.compactMap { $0.1["sessionIds"] as? [String] }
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
        #expect(Self.asks(seen).contains(["sess-stale"]))
    }

    /// A chat the Mac has opens after one read by id, whether or not the phone holds its row.
    @Test func openingAChatTheMacHasAsksOnce() async throws {
        let seen = Seen()
        let (backend, sync, _) = try await connected(seen)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        _ = try await backend.openAgentChat(Self.chat("sess-b"), in: workspace)
        #expect(seen.mutations.map { $0["cmd"] as? String } == ["new-conversation-tab"])
        #expect(Self.asks(seen).filter { $0 == ["sess-b"] }.count == 1)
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

        // A Mac from before rows by key: its refusal of a chat's info is a slow service's too.
        let old = Seen()
        let (_, _, before) = try await connected(old, Mac(capabilities: []))
        #expect(await before.presence(of: "sess-a") == .here)
        #expect(await before.presence(of: "sess-gone") == .unknown)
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

    /// A Mac that cannot say whether it has the chat (from before rows by key): the history read
    /// is refused as an unresolved session again and again. The phone stops after
    /// ``AcpmuxSessionSource/goneAfterRefusals`` in a row and says the chat is gone; it never
    /// asks for ever (verifier, 2026-12-13: nine reads in 47 s and counting).
    @Test(.timeLimit(.minutes(1))) func aTabOnAMacThatCannotSayStopsAfterABoundedNumberOfReads() async throws {
        let seen = Seen()
        let (_, _, hub) = try await connected(seen, Mac(capabilities: []))
        let heard = Heard()
        let open = tab(of: "sess-gone", on: hub, heard)
        defer { open.close() }
        // Four waits between five reads (250 ms doubling): under 4 s. Bounded here so a tab that
        // never stops fails with what it did, not with the suite's time limit.
        let deadline = ContinuousClock.now + .seconds(30)
        await ReattachCatchUpLiveTests.waitUntil { !heard.reported.isEmpty || ContinuousClock.now > deadline }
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
    /// The stand-in Mac and the hub against `phone-chat-presence.json`, the file acpmux's own
    /// test runs on the real daemon: the stand-in lists exactly the capabilities written there
    /// and answers here and gone as written, and the hub's two questions are the ones written.
    /// macOS only: the file is read from the checkout.
    @Test func theStandInMacSaysOnlyWhatTheRealOneDoes() async throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let text = try String(contentsOf: root.appendingPathComponent("cmux-tui/crates/acpmux/tests/fixtures/phone-chat-presence.json"), encoding: .utf8)
        func written(_ key: String) throws -> NSDictionary {
            try #require(try JSONSerialization.jsonObject(with: Data(text.replacingOccurrences(of: "$KEY", with: key).utf8)) as? NSDictionary)
        }
        func parsed(_ json: String) throws -> NSDictionary {
            try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
        }
        let mac = Mac()
        let listed = try written("")["capabilities"] as? [String]
        #expect(mac.capabilities == listed)
        let here = try parsed(mac.rows(["sess-a"]))
        let wantHere = try #require(try written("sess-a")["here"] as? NSDictionary)
        #expect(((here["rows"] as? [NSDictionary])?.map { $0["sessionId"] as? String }) == ((wantHere["rows"] as? [NSDictionary])?.map { $0["sessionId"] as? String }))
        #expect(here["missing"] as? [String] == wantHere["missing"] as? [String])
        #expect(here["rest"] as? [String] == wantHere["rest"] as? [String])
        let gone = try parsed(mac.rows(["sess-gone"]))
        let wantGone = try written("sess-gone")["gone"] as? NSDictionary
        #expect(gone == wantGone)

        let seen = Seen()
        let (_, _, hub) = try await connected(seen)
        let before = seen.acpmuxCalls.count
        #expect(await hub.presence(of: "sess-gone") == .gone)
        let sent = seen.acpmuxCalls.dropFirst(before).filter {
            $0.0 == "_acpmux/info" && ($0.1["sessionIds"] as? [String] == ["sess-gone"] || $0.1["sessionId"] as? String == "sess-gone")
        }
        let want = try written("sess-gone")
        let (ask, confirm) = (try #require(want["ask"] as? NSDictionary), try #require(want["confirm"] as? NSDictionary))
        #expect(sent.map(\.0) == ["_acpmux/info", "_acpmux/info"])
        #expect(ask["method"] as? String == "_acpmux/info" && confirm["method"] as? String == "_acpmux/info")
        let (first, last) = (sent.first.map { $0.1 as NSDictionary }, sent.last.map { $0.1 as NSDictionary })
        #expect(first == ask["params"] as? NSDictionary)
        #expect(last == confirm["params"] as? NSDictionary)
    }
    #endif
}

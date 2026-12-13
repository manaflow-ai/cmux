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
/// Two halves, both on the base before any chat list is kept on disk: a row can be stale for the
/// length of a list read (the rows a page opened again starts from, a removal still on its way).
/// - Open asks the Mac first when the phone does not hold the chat's row: a chat the Mac says is
///   gone makes no tab, and the person is told.
/// - A tab whose chat is gone (deleted after it opened, or opened by another route) stops
///   asking for its history, says so once, and reports it so its tab can close.
@MainActor
@Suite struct AgentChatGoneTests {
    typealias Seen = AgentChatsLiveTests.Seen

    /// acpmux with `sess-a` in its list, `sess-b` only by id (past the list's first page), and
    /// nothing else: every other id is `missing`, and its attach is refused the way the Mac's
    /// phone host refuses a request whose session it cannot resolve.
    nonisolated static func acpmux(_ seen: Seen, whole: Bool = false) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            seen.acpmux(method, params)
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            func row(_ id: String) -> String { #"{"sessionId":"\#(id)","harness":"claude","cwd":"/Users/me/src/app","status":"idle","lastSeq":0}"# }
            switch method {
            case "initialize":
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":["session-list-ids-v1","session-list-pending-v1"]}}}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[\#(row("sess-a"))],"nextCursor":\#(whole ? "null" : #""c1""#)}"#)]
            case "_acpmux/sessions":
                if let ids = params["ids"] as? [String] {
                    let known = ids.filter { ["sess-a", "sess-b"].contains($0) }
                    let missing = ids.filter { !["sess-a", "sess-b"].contains($0) }
                    return [reply(#"{"sessions":[\#(known.map(row).joined(separator: ","))],"missing":[\#(missing.map { #""\#($0)""# }.joined(separator: ","))]}"#)]
                }
                return [reply(#"{"sessions":[],"nextCursor":null}"#)]
            case "_acpmux/attach":
                guard ["sess-a", "sess-b"].contains(params["sessionId"] as? String ?? "") else {
                    return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32602,"message":"Session exposure could not be resolved"}}"#.utf8)]
                }
                return [reply(#"{"events":[],"lastSeq":0,"hasMore":false}"#)]
            default:
                return [reply("{}")]
            }
        }
    }

    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    func connected(_ seen: Seen) async throws -> (LiveWorkspaceCreationBackend, WorkspaceSync, AcpmuxHub) {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await AgentChatsLiveTests.daemon(seen).openChannel(service: "daemon", args: [:]), macID: "m", owner: MockMacLink())
        let hub = AcpmuxHub()
        await hub.bind(try await Self.acpmux(seen).openChannel(service: "acpmux", args: [:]))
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

    /// A chat the phone holds no row of but the Mac has (past the rows the hub keeps) opens,
    /// after one read by id; a chat whose row the hub holds opens with no read at all.
    @Test func openingAChatTheMacHasAsksAtMostOnce() async throws {
        let seen = Seen()
        let (backend, sync, _) = try await connected(seen)
        let workspace = try #require(sync.tree?.workspaces.first { $0.id == "wk1" })
        let before = seen.acpmuxCalls.filter { $0.0 == "_acpmux/sessions" && $0.1["ids"] != nil }.count
        _ = try await backend.openAgentChat(Self.chat("sess-b"), in: workspace)
        #expect(seen.mutations.map { $0["cmd"] as? String } == ["new-conversation-tab"])
        let asked = seen.acpmuxCalls.filter { $0.0 == "_acpmux/sessions" && $0.1["ids"] != nil }
        #expect(asked.count == before + 1)
        #expect(asked.last?.1["ids"] as? [String] == ["sess-b"])
    }

    /// The hub's own word: held is here, named missing is gone, and a Mac that does not answer
    /// is unknown (never gone).
    @Test func presenceSaysHereGoneOrUnknown() async throws {
        let seen = Seen()
        let (_, _, hub) = try await connected(seen)
        #expect(await hub.presence(of: "sess-a") == .here)
        #expect(await hub.presence(of: "sess-b") == .here)
        #expect(await hub.presence(of: "sess-gone") == .gone)
        await hub.bind(nil)
        #expect(await hub.presence(of: "sess-gone") == .unknown)
    }

    /// A tab is open on a chat the Mac no longer has. Its history read is refused; the phone
    /// asks whether the chat is there, hears it is not, and stops: no more reads, the loading
    /// state ends, the person is told once, and the tab is reported so it can close.
    @Test(.timeLimit(.minutes(1))) func aTabOfAChatThatIsGoneStopsLoadingAndSaysSo() async throws {
        let seen = Seen()
        let (_, _, hub) = try await connected(seen)
        let heard = Heard()
        hub.onChatGone = { id, nothingShown in heard.reported.append((id, nothingShown)) }
        let summary = AgentSessionSummary(id: "s20", name: "A chat", harness: "claude", agentName: "Claude", cwd: "/x", workspaceTitle: "main",
                                          macName: "Studio", macID: "m")
        let source = hub.source(sessionID: "sess-gone", summary: summary)
        let events = source.events()
        let reading = Task { @MainActor in
            for await event in events {
                for one in Self.flat(event) {
                    if case .clientError(let message) = one { heard.said.append(message) }
                    if case .historyLoading(let on) = one { heard.loading = on }
                }
            }
        }
        defer { reading.cancel() }
        // The first refusal is said too; the last word is that the chat is gone.
        await ReattachCatchUpLiveTests.waitUntil { !heard.reported.isEmpty && heard.said.last == "This chat is no longer on Studio." }
        #expect(heard.reported.map(\.0) == ["sess-gone"])
        #expect(heard.reported.first?.1 == true)
        #expect(heard.said.last == "This chat is no longer on Studio.")
        #expect(heard.loading == false, "the chat still says it is loading")
        // It stopped: no attach is asked for from here on, however long the tab stays.
        let attaches = seen.acpmuxCalls.filter { $0.0 == "_acpmux/attach" }.count
        try await Task.sleep(for: .seconds(2)) // test: two retry delays (250 ms, 500 ms) would have fired
        #expect(seen.acpmuxCalls.filter { $0.0 == "_acpmux/attach" }.count == attaches, "the tab kept asking for a chat that is gone")
        #expect(heard.reported.count == 1)
    }
}

import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import os
import Testing
@testable import CmuxMobileLive

// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
/// The Feed answers on the Mac whose agent asked (user report 2026-10-21: a
/// Codex "Needs permission" card from the second Mac said "Not connected to
/// your Mac. Nothing was sent." while both Macs read "Connected").
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct MultiMacFeedTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"
    static let teamKey = "cmuxMobile.live.mac.t-multimac-feed"

    /// What each Mac's acpmux was asked to do, by Mac.
    final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var byMac: [String: [String]] = [:]
        func append(_ mac: String, _ line: String) { lock.withLock { byMac[mac, default: []].append(line) } }
        func of(_ mac: String) -> [String] { lock.withLock { byMac[mac] ?? [] } }
    }

    /// Each Mac's acpmux: one Codex session `sess-<mac>` waiting on permission
    /// `perm-<mac>`; a permission answer is recorded under its Mac.
    static func acpmux(_ answers: Answers) -> @Sendable (String, Data) -> [Data] {
        { mac, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize":
                return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"sess-\#(mac)","name":"Codex","harness":"codex","cwd":"/tmp/\#(mac)","status":"waiting","pendingPermissions":1,"lastSeq":3}]}"#)]
            case "_acpmux/events":
                return [reply(#"{"events":[{"sessionId":"sess-\#(mac)","seq":3,"at":3,"dir":"mux","kind":"permission_request","msg":{"permissionId":"perm-\#(mac)","request":{"toolCall":{"toolCallId":"c","title":"git push","kind":"execute"},"options":[{"optionId":"allow","name":"Allow once","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}}]}"#)]
            case "_acpmux/permission_respond":
                let params = object["params"] as? [String: Any]
                answers.append(mac, "\(params?["sessionId"] as? String ?? "-") \(params?["permissionId"] as? String ?? "-") \(params?["optionId"] as? String ?? "-")")
                return [reply("{}")]
            default:
                return [reply("{}")]
            }
        }
    }

    /// The coordinator's clock: its links' heartbeats and probe bounds, the idle close and its
    /// other timers move only when a test moves it, never because the runner was slow.
    let clock = LinkTestClock()

    func coordinator(store: AppStore, feed: FeedStore, dialer: PerMacDialer) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-multimac-feed-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: "t-multimac-feed", teamName: "One",
            macs: [MacDevice(id: "m1", name: "Aziz's MacBook Pro", isOnline: true),
                   MacDevice(id: "m2", name: "Abdulaziz's MacBook Pro (2)", isOnline: true)],
            linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: [], savedAt: saved), "m2": .init(workspaces: [], savedAt: saved)]
        ), accountID: userID)
        snapshots.flush()
        return LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: feed, snapshots: snapshots, clock: clock
        )
    }

    func emptyStore() -> AppStore {
        AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
    }

    /// Ends a test: its coordinator stopped, the clock lets every timer still waiting go.
    func end(_ live: LiveCoordinator) {
        live.stop()
        clock.stop()
    }

    func settle(_ done: () -> Bool) async {
        // No deadline of its own: 3000 sleeps ended before a busy kit run's main actor had
        // applied the state waited for (cmux#40635). The suite's time limit bounds a hang.
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    func deny(_ feed: FeedStore, _ id: String) throws {
        let item = try #require(feed.item(id: id))
        guard case .permission(let request) = item.kind else {
            Issue.record("\(id) is not a permission")
            return
        }
        let option = try #require(request.options.first { !$0.isAllow })
        feed.respond(id, option: option)
    }

    /// The Feed keeps a way to answer for as long as the coordinator lives.
    /// Its actions were made and dropped at once (a weak reference), so every
    /// inline answer failed with "Not connected to your Mac. Nothing was sent."
    @Test func theFeedCanAnswerWhileSignedIn() {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let feed = FeedStore(items: [])
        let live = coordinator(store: emptyStore(), feed: feed, dialer: PerMacDialer())
        defer { end(live) }
        #expect(feed.actions != nil)
    }

    @Test func silentTerminalLedgerHasABoundedRequestAndFeedStillRefreshes() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let feed = FeedStore(items: [])
        let live = coordinator(store: emptyStore(), feed: feed,
                               dialer: PerMacDialer(acpmux: Self.acpmux(Answers()), silentNotifications: true))
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m1"]?.acpmux.isReady == true }
        #expect(live.sessions["m1"]?.acpmux.isReady == true)
        let session = try #require(live.sessions["m1"])
        session.terminalFeed.requestDeadline = .milliseconds(20)
        let request = try #require(session.terminalFeed.request)
        do {
            _ = try await request("list-notifications", ["limit": 100], session.workspaces.connectionSerial)
            Issue.record("The silent ledger unexpectedly replied")
        } catch let error as LinkError {
            #expect(error.code == DaemonClient.replyTimeout)
        }
        await feed.retry { await live.reconnectFeeds() }
        #expect(feed.refreshError == nil)
        #expect(session.acpmux.isReady)
    }

    @Test func feedRecoverySkipsSleepingMacsAndStartsOnlineMacsTogether() async {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let store = emptyStore()
        let live = coordinator(store: store, feed: FeedStore(items: []), dialer: PerMacDialer())
        defer { end(live) }
        store.teams[0].macs.append(MacDevice(id: "sleeping", name: "Demo sleeping Mac", isOnline: false))
        let (entered, record) = AsyncStream<String>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        var started = Set<String>()
        let deadline = Task {
            // A watchdog only: it ends the streams if the two calls never both enter.
            do { try await Task.sleep(for: .seconds(60)) } catch { return } // test: a watchdog that only ends a hang; it is cancelled once both calls enter
            record.finish()
            resume.finish()
        }
        defer { deadline.cancel() }
        let work = Task { @MainActor in
            await live.reconnectFeeds { macID in
                started.insert(macID)
                record.yield(macID)
                // Both calls must enter before either can complete.
                if macID == "m1" { for await _ in release { break } }
            }
            record.finish()
        }
        for await _ in entered {
            if started.count == 2 { break }
        }
        #expect(started == ["m1", "m2"])
        resume.yield(())
        resume.finish()
        await work.value
    }

    @Test func retryReopensFailedFeedChannelOnConnectedMac() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let feed = FeedStore(items: [])
        let store = emptyStore()
        let dialer = PerMacDialer(acpmux: Self.acpmux(Answers()))
        let live = coordinator(store: store, feed: feed, dialer: dialer)
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m1"]?.acpmux.isReady == true }
        #expect(live.sessions["m1"]?.acpmux.isReady == true)
        let session = try #require(live.sessions["m1"])
        let link = try #require(session.currentLink)
        let dials = dialer.dialCount("m1")
        let channel = try await link.openChannel(service: "acpmux", args: [:])
        await session.acpmux.bind(channel)
        #expect(session.acpmux.isReady)
        // End the channel's receive stream while its Mac link stays connected.
        // Do not reset the hub or inject a diagnostic: teardown must do that.
        await channel.close(code: "eof", reason: "remote closed")
        await settle { !session.acpmux.isReady }
        #expect(!session.acpmux.isReady)
        #expect(session.acpmux.lastError != nil)
        await feed.refresh()
        #expect(feed.refreshError != nil)

        await feed.retry { await live.reconnectFeed(macID: "m1") }

        #expect(session.currentLink === link)
        #expect(dialer.dialCount("m1") == dials)
        #expect(session.acpmux.isReady)
        #expect(session.chatsError == nil)
        #expect(feed.refreshError == nil)
        #expect(feed.item(id: "ask-perm-m1") != nil)
    }

    /// cmux#74478: on a Mac at full load the chats channel's first `watch` failed while the link
    /// stayed up, and nothing bound again until the link changed: every chat with nothing kept on
    /// the phone said "Connecting to <Mac>…" for good. The coordinator now binds again on its own
    /// (2 s, then longer), on the same link, with no redial and no tap.
    @Test func aChatsChannelThatFailedToBindIsBoundAgainOnTheSameLink() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        final class Watches: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
            var asked: Int { lock.withLock { count } }
        }
        let watches = Watches()
        let healthy = Self.acpmux(Answers())
        let acpmux: @Sendable (String, Data) -> [Data] = { mac, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["method"] as? String == "_acpmux/watch" else { return healthy(mac, data) }
            // The first watch fails as a Mac at full load's did; every later one is answered.
            guard watches.next() == 1 else { return healthy(mac, data) }
            let id = object["id"].map { "\($0)" } ?? "null"
            return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"the Mac didn't answer in time"}}"#.utf8)]
        }
        let store = emptyStore()
        let dialer = PerMacDialer(acpmux: acpmux)
        let live = coordinator(store: store, feed: FeedStore(items: []), dialer: dialer)
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m1"]?.currentLink != nil && watches.asked >= 1 }
        let session = try #require(live.sessions["m1"])
        let link = try #require(session.currentLink)
        let dials = dialer.dialCount("m1")
        await settle { session.chatsError != nil || session.acpmux.isReady }
        #expect(!session.acpmux.isReady, "the first watch was answered")
        #expect(session.chatsError != nil, "a failed chats channel is shown at once, not after the retries")
        // Ready inside the rebind's `bind`; the rebind clears the shown error right after.
        await settle { session.acpmux.isReady && session.chatsError == nil }
        #expect(session.acpmux.isReady)
        #expect(watches.asked == 2)
        #expect(session.currentLink === link)
        #expect(dialer.dialCount("m1") == dials)
        #expect(session.chatsError == nil)
    }

    /// Leo 2026-11-21: "i keep seeing "the mac didnt answer in time" i dont want to see that".
    /// A read that stalls or loses its channel asks the hub's `onStall`, which the coordinator
    /// answers with a fresh channel on the same link: no redial, no prompt, ready again.
    @Test func aStalledChannelIsRebuiltOnTheSameLinkWithoutARedial() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let store = emptyStore()
        let dialer = PerMacDialer(acpmux: Self.acpmux(Answers()))
        let live = coordinator(store: store, feed: FeedStore(items: []), dialer: dialer)
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m1"]?.acpmux.isReady == true }
        let session = try #require(live.sessions["m1"])
        let link = try #require(session.currentLink)
        let dials = dialer.dialCount("m1")
        let channel = try await link.openChannel(service: "acpmux", args: [:])
        await session.acpmux.bind(channel)
        await channel.close(code: "eof", reason: "remote closed")
        await settle { !session.acpmux.isReady }
        #expect(!session.acpmux.isReady)

        let onStall = try #require(session.acpmux.onStall, "the coordinator wires the hub's recovery")
        await onStall()

        #expect(session.currentLink === link)
        #expect(dialer.dialCount("m1") == dials)
        #expect(session.acpmux.isReady)
        #expect(session.chatsError == nil)
    }

    /// Moves the coordinator's clock until `done`, at most `steps` seconds of it: the agents
    /// channel's recovery waits on that clock (``AgentsChannelKeeper/delays``).
    func advance(steps: Int = 120, until done: () -> Bool) async {
        for _ in 0..<steps where !done() {
            clock.advance(by: .seconds(1))
            for _ in 0..<20 where !done() { try? await Task.sleep(for: .milliseconds(2)) } // test: lets the rebind run
        }
    }

    /// Aziz, I62 (2026-12-03): creating an agent chat on the phone said "Agents on Aziz's MacBook
    /// Pro (NIGHTLY) aren't connected. Try again in a moment." The Mac app had just restarted its
    /// agents, so the phone's `acpmux` channel closed while its link stayed up, and nothing opened
    /// another until the person pressed the Feed's Retry or the link redialed. Now the coordinator
    /// reopens it on the same link by itself: no redial, no Retry.
    @Test func aClosedAgentsChannelComesBackOnItsOwn() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let dialer = PerMacDialer(acpmux: Self.acpmux(Answers()))
        let live = coordinator(store: emptyStore(), feed: FeedStore(items: []), dialer: dialer)
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m1"]?.acpmux.isReady == true }
        let session = try #require(live.sessions["m1"])
        let link = try #require(session.currentLink)
        let dials = dialer.dialCount("m1")
        let channel = try await link.openChannel(service: "acpmux", args: [:])
        await session.acpmux.bind(channel)
        #expect(session.acpmux.isReady)
        await channel.close(code: "eof", reason: "the Mac restarted its agents")
        await settle { !session.acpmux.isReady }

        await advance { session.acpmux.isReady }

        #expect(session.acpmux.isReady, "the agents channel came back with nobody retrying")
        #expect(session.currentLink === link, "on the same link")
        #expect(dialer.dialCount("m1") == dials, "no redial")
        #expect(session.chatsError == nil)
    }

    /// I62: the link's own first bind failed (the Mac's agents were still starting): it is tried
    /// again until it binds, instead of leaving agents off for as long as the link lives.
    @Test func aFailedFirstAgentsBindIsTriedAgain() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let refusals = OSAllocatedUnfairLock(initialState: 2)
        let answer = Self.acpmux(Answers())
        let dialer = PerMacDialer(acpmux: { mac, data in
            let method = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["method"] as? String
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if method == "initialize", refusals.withLock({ left in defer { left -= 1 }; return left > 0 }) {
                let id = object?["id"].map { "\($0)" } ?? "null"
                return [Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"agents are starting"}}"#.utf8)]
            }
            return answer(mac, data)
        })
        let live = coordinator(store: emptyStore(), feed: FeedStore(items: []), dialer: dialer)
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m1"]?.acpmux.lastError != nil || live.sessions["m1"]?.acpmux.isReady == true }
        let session = try #require(live.sessions["m1"])

        await advance { session.acpmux.isReady }

        #expect(session.acpmux.isReady, "bound once the Mac's agents answered")
        #expect(dialer.dialCount("m1") == 1, "on the first link")
    }

    /// I62: while the agents channel comes back, New Agent Chat stays offered (never a tap that
    /// says agents aren't connected); opening it waits for the channel, or needs none.
    @Test func newAgentChatStaysOfferedWhileAgentsComeBack() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let dialer = PerMacDialer(acpmux: Self.acpmux(Answers()))
        let live = coordinator(store: emptyStore(), feed: FeedStore(items: []), dialer: dialer)
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { live.sessions["m1"]?.acpmux.isReady == true && live.sessions["m1"]?.creation.canManage(on: "m1") == true }
        let session = try #require(live.sessions["m1"])
        let link = try #require(session.currentLink)
        let channel = try await link.openChannel(service: "acpmux", args: [:])
        await session.acpmux.bind(channel)
        await channel.close(code: "eof", reason: "the Mac restarted its agents")
        await settle { !session.acpmux.isReady }

        #expect(session.creation.tabKinds(on: "m1").contains(.agentChat), "New Agent Chat is offered")
        #expect(!session.creation.unavailableTabKinds(on: "m1").contains { $0.kind.family == NewTabKind.agentChat.family },
                "never listed as unavailable")
    }

    /// The user's report: the second Mac's agent asks, the first Mac is the
    /// chosen one, and both are connected. Deny reaches the second Mac only.
    @Test func anAskFromTheOtherMacIsAnsweredOnThatMac() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let answers = Answers()
        let feed = FeedStore(items: [])
        let store = emptyStore()
        let live = coordinator(store: store, feed: feed, dialer: PerMacDialer(acpmux: Self.acpmux(answers)))
        defer { end(live) }
        // The Feed shows every Mac.
        live.showing(macIDs: nil)
        await settle { feed.item(id: "ask-perm-m1") != nil && feed.item(id: "ask-perm-m2") != nil }
        #expect(live.focusedMacID == "m1")
        try deny(feed, "ask-perm-m2")
        await settle { !answers.of("m2").isEmpty || feed.item(id: "ask-perm-m2")?.error != nil }
        #expect(feed.item(id: "ask-perm-m2")?.error == nil)
        #expect(feed.item(id: "ask-perm-m2")?.resolution == "Denied")
        #expect(answers.of("m2") == ["sess-m2 perm-m2 deny"])
        #expect(answers.of("m1").isEmpty)
    }

    /// An ask this launch never read from its Mac (its Mac's feed does not own
    /// it): the answer links that Mac, reads its asks again and answers there.
    @Test func anAskNoFeedOwnsIsReadAgainOnItsMac() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let answers = Answers()
        let feed = FeedStore(items: [])
        let store = emptyStore()
        let dialer = PerMacDialer(acpmux: Self.acpmux(answers))
        let live = coordinator(store: store, feed: feed, dialer: dialer)
        defer { end(live) }
        live.showing(macIDs: ["m1"])
        await settle { feed.item(id: "ask-perm-m1") != nil }
        #expect(dialer.dialCount("m2") == 0)
        let request = ACPPermissionRequest(
            id: "perm-m2", toolCall: ACPToolCall(id: "c", title: "git push", kind: .execute),
            options: [ACPPermissionOption(id: "allow", name: "Allow once", kind: .allowOnce),
                      ACPPermissionOption(id: "deny", name: "Deny", kind: .rejectOnce)])
        var item = FeedItem(id: "ask-perm-m2", kind: .permission(request), workspaceID: "", tabID: "sess-m2", agentName: "Codex",
                            harness: "codex", workspaceTitle: "m2", markdown: "git push", quote: nil, createdAt: Date())
        item.macID = "m2"
        feed.upsert(item, atTop: true)
        try deny(feed, "ask-perm-m2")
        await settle { !answers.of("m2").isEmpty || feed.item(id: "ask-perm-m2")?.error != nil }
        #expect(feed.item(id: "ask-perm-m2")?.error == nil)
        #expect(answers.of("m2") == ["sess-m2 perm-m2 deny"])
        #expect(dialer.dialCount("m2") == 1)
        #expect(answers.of("m1").isEmpty)
    }

    /// An ask whose Mac's link went idle (nothing showed that Mac for a while)
    /// opens that Mac's link and answers there, instead of failing.
    @Test func anAnswerOpensTheIdleLinkOfItsMac() async throws {
        UserDefaults.standard.removeObject(forKey: Self.teamKey)
        defer { UserDefaults.standard.removeObject(forKey: Self.teamKey) }
        let answers = Answers()
        let feed = FeedStore(items: [])
        let store = emptyStore()
        let dialer = PerMacDialer(acpmux: Self.acpmux(answers))
        let live = coordinator(store: store, feed: feed, dialer: dialer)
        defer { end(live) }
        live.linkPolicy = MacLinkPolicy(idleAfter: .milliseconds(200))
        live.showing(macIDs: nil)
        await settle { feed.item(id: "ask-perm-m2") != nil }
        // Only the first Mac is on screen now: the second Mac's link closes once it was idle
        // for `idleAfter` on the coordinator's clock.
        live.showing(macIDs: ["m1"])
        #expect(store.macConnection["m2"] != nil, "closed before it was idle")
        let idle = clock.now.advanced(by: .milliseconds(200))
        await settle { clock.isSleeping(until: idle) }
        clock.advance(by: .milliseconds(200))
        await settle { store.macConnection["m2"] == nil }
        #expect(store.macConnection["m2"] == nil)
        #expect(dialer.dialCount("m2") == 1)
        try deny(feed, "ask-perm-m2")
        await settle { !answers.of("m2").isEmpty || feed.item(id: "ask-perm-m2")?.error != nil }
        #expect(feed.item(id: "ask-perm-m2")?.error == nil)
        #expect(answers.of("m2") == ["sess-m2 perm-m2 deny"])
        #expect(dialer.dialCount("m2") == 2)
        #expect(answers.of("m1").isEmpty)
    }
}
#endif

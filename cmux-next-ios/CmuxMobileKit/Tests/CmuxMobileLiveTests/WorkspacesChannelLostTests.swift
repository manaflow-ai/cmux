import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A `daemon` channel the Mac's side can end while its link stays up: its daemon dropping the
/// connection, as it does when a write to it stalls 2 s (`STREAM_WRITE_TIMEOUT`).
final class MacClosableChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32
    private let inner: any LinkChannel
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator
    private let pump: Task<Void, Never>
    private let sent: @Sendable (Data) -> Void

    init(_ inner: any LinkChannel, sent: @escaping @Sendable (Data) -> Void) {
        id = inner.id
        self.inner = inner
        self.sent = sent
        let (inbox, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        iterator = inbox.makeAsyncIterator()
        pump = Task {
            while let data = try? await inner.receive() { continuation.yield(data) }
            continuation.finish()
        }
    }

    func send(_ data: Data) async throws {
        sent(data)
        try await inner.send(data)
    }

    func receive() async throws -> Data? { await iterator.next() }

    func close(code: String, reason: String) async {
        continuation.finish()
        pump.cancel()
        await inner.close(code: code, reason: reason)
    }

    /// The Mac's side ends the channel.
    func closeFromMac() { continuation.finish() }
}

/// Dials links to one Mac with one workspace in a group, whose `daemon` channels the test can end
/// from the Mac's side. Records each `workspace_group.update` the Mac gets.
final class ClosingDaemonDialer: MacLinkDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [MacClosableChannel] = []
    private var updates: [[String: Any]] = []

    var daemonChannels: Int { lock.withLock { channels.count } }
    var groupUpdates: Int { lock.withLock { updates.count } }

    /// Every `daemon` channel opened so far ends from the Mac's side; the link stays up.
    func closeDaemonChannels() {
        for channel in lock.withLock({ channels }) { channel.closeFromMac() }
    }

    final class Link: MacLink, @unchecked Sendable {
        let inner: MockMacLink
        weak var dialer: ClosingDaemonDialer?
        init(_ inner: MockMacLink, dialer: ClosingDaemonDialer) {
            self.inner = inner
            self.dialer = dialer
        }
        var transport: CmuxMobileTransport.TransportKind { inner.transport }
        var states: AsyncStream<LinkState> { inner.states }
        var connectedPath: LinkPathKind? { inner.connectedPath }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            let channel = try await inner.openChannel(service: service, args: args)
            guard service == "daemon", let dialer else { return channel }
            let closable = MacClosableChannel(channel) { [weak dialer] data in dialer?.saw(data) }
            dialer.lock.withLock { dialer.channels.append(closable) }
            return closable
        }
        func ping() async throws -> UInt32 { try await inner.ping() }
        func close() async { await inner.close() }
    }

    fileprivate func saw(_ data: Data) {
        for line in data.split(separator: 0x0A) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["operation"] as? String == "workspace_group.update",
                  let params = object["params"] as? [String: Any] else { continue }
            lock.withLock { updates.append(params) }
        }
    }

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        let mock = MockMacLink(transport: transport) { service, data in
            guard service == "daemon" else { return [] }
            return data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                let line: String
                if object["operation"] != nil {
                    line = #"{"id":"\#(id)","ok":true,"result":{}}"#
                } else if object["cmd"] as? String == "list-workspaces" {
                    line = #"{"id":"\#(id)","ok":true,"data":{"workspaces":[{"id":1,"key":"ws-one","name":"One","screens":[{"id":1,"active":true,"active_pane":1,"panes":[{"id":1,"active_tab":0,"tabs":[{"surface":1,"kind":"pty","title":"zsh"}]}]}]}]}}"#
                } else if object["cmd"] as? String == "list-agents" {
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                } else {
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
        return Link(mock, dialer: self)
    }
}

/// The workspace list's `daemon` channel closed under a link that stayed up (2026-11-28: the Mac's
/// daemon dropped the phone's connection while a 505 KB list could not drain over a stalled TURN
/// link). Nothing bound the list again: it stopped updating, and every folder tap failed at once
/// on the closed channel ("Couldn't expand Pressure agents (Nov 28)").
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct WorkspacesChannelLostTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    let userID = "user-\(UUID().uuidString)"

    func coordinator(store: AppStore, dialer: ClosingDaemonDialer) -> LiveCoordinator {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-wslost-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: "t-wslost", teamName: "One",
            macs: [MacDevice(id: "m1", name: "Aziz's MacBook Pro", isOnline: true)],
            linkedMacID: "m1",
            workspaces: ["m1": .init(workspaces: [], savedAt: saved)]
        ), accountID: userID)
        snapshots.flush()
        return LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: FeedStore(items: []), snapshots: snapshots
        )
    }

    func settle(_ done: () -> Bool) async {
        // No deadline of its own: the suite's time limit bounds a hang (as MultiMacLinkTests).
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    /// The sync itself: a channel the Mac closes leaves it unbound (the Mac no longer reads as
    /// connected for edits), its rows still on screen marked stale, and it says the channel was lost.
    @Test func aChannelTheMacClosesUnbindsTheSync() async throws {
        let channel = KnownDaemonChannel(workspaces: 3, advertisesKnown: true)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var lost = 0
        sync.onChannelLost = { lost += 1 }
        await sync.bind(channel, macID: "mac")
        #expect(sync.tree?.workspaces.count == 3)
        #expect(sync.daemon != nil)

        channel.finish()
        // `daemon` clears before the close is awaited; the loss is said after it.
        await settle { lost > 0 }
        #expect(lost == 1)
        #expect(sync.daemon == nil)
        #expect(sync.isStale)
        #expect(sync.tree?.workspaces.count == 3, "the rows went with the channel")

        // Its own unbind is not a loss.
        let next = KnownDaemonChannel(workspaces: 3, advertisesKnown: true)
        await sync.bind(next, macID: "mac")
        #expect(sync.daemon != nil)
        #expect(!sync.isStale)
        await sync.bind(nil, macID: "mac")
        next.finish()
        #expect(lost == 1)
    }

    @Test func theListBindsAgainAndAFolderTapReachesTheMac() async throws {
        let key = "cmuxMobile.live.mac.t-wslost"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let dialer = ClosingDaemonDialer()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        await settle { store.macConnection["m1"] == .connected && store.macDataPhase("m1") == .live }
        let session = try #require(live.sessions["m1"])
        await settle { session.workspaces.daemon != nil }
        let first = try #require(session.workspaces.daemon)
        let opened = dialer.daemonChannels

        // The Mac's daemon drops the connection; the link stays up.
        dialer.closeDaemonChannels()
        await settle { session.workspaces.daemon.map { $0 !== first } ?? false }

        #expect(dialer.daemonChannels > opened, "the list never opened a new channel")
        #expect(store.macConnection["m1"] == .connected)
        #expect(store.macDataPhase("m1") == .live)
        #expect(session.creation.canManage(on: "m1"))
        // A folder tap now reaches the Mac on the new channel instead of failing on the closed one.
        let group = MacWorkspaceGroup(id: "grp_p", name: "Pressure agents", color: "blue")
        try await session.creation.updateGroup(group, on: "m1", name: nil, color: nil, collapsed: true)
        #expect(dialer.groupUpdates == 1)
    }
}

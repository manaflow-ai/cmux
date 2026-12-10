import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The Workspaces list over cellular (2026-12-09): its pages were read on the channel every other
/// stream of the link shares, a page that brought nothing for 15 s ended the bind, and each new
/// bind started the snapshot at its first page. The pages now have a channel of their own
/// (`WorkspaceListLane`), and a read that was cut goes on from its next page (`WholeListResume`).
@Suite struct WholeListResumeLaneTests {
    typealias Daemon = WholeListSnapshotTests.SnapshotDaemon

    final class Kept: @unchecked Sendable {
        private let lock = NSLock()
        private var value: WorkspaceSync.WholeListResume?
        private var shownRows: [Int] = []
        func save(_ resume: WorkspaceSync.WholeListResume?) { lock.withLock { value = resume } }
        var resume: WorkspaceSync.WholeListResume? { lock.withLock { value } }
        func show(_ rows: Int) { lock.withLock { shownRows.append(rows) } }
        var shown: [Int] { lock.withLock { shownRows } }
    }

    struct Cut: Error {}

    /// A read cut at `after` (the channel stalled), then read again with what it kept.
    static func cutRead(_ daemon: Daemon, at cut: Int, kept: Kept) async {
        do {
            _ = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true,
                                                  macID: "mac", saved: { kept.save($0) }) { json in
                let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
                if params["after"] as? Int == cut { throw Cut() }
                return daemon.answer(json)
            }
            Issue.record("the cut read finished")
        } catch {}
    }

    /// A read cut mid-snapshot goes on from its next page on the next channel: the first page is not
    /// asked again, the rows read before the cut are shown at once, and the tree is whole.
    @Test func aReadCutMidSnapshotGoesOnFromItsNextPage() async throws {
        let daemon = Daemon(count: 40, perPage: 10)
        let kept = Kept()
        await Self.cutRead(daemon, at: 20, kept: kept)
        let resume = try #require(kept.resume)
        #expect(resume.snapshot == "s1")
        #expect(resume.rows.count == 20)
        #expect(resume.next == 20)
        let before = daemon.requests.count

        let reply = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true, resume: resume, macID: "mac",
            saved: { kept.save($0) }, firstRows: { kept.show(WholeListSnapshotTests.ids($0).count) }
        ) { daemon.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<40))
        let asked = Array(daemon.requests[before...])
        // Two pages of the same snapshot and the catch-up: no first page, no new snapshot.
        #expect(asked.count == 3)
        #expect(asked[0]["after"] as? Int == 20 && asked[0]["snapshot"] as? String == "s1")
        #expect(asked[1]["after"] as? Int == 30 && asked[1]["snapshot"] as? String == "s1")
        #expect(asked[2]["since"] != nil)
        #expect(daemon.made == 1)
        // The rows kept from before the cut were shown before any page was read.
        #expect(kept.shown.first == 20)
        // Whole: nothing is kept to go on from.
        #expect(kept.resume == nil)
    }

    /// A resumed snapshot the Mac no longer holds starts the read over, once, and the tree is whole.
    @Test func aResumedSnapshotTheMacDroppedStartsOver() async throws {
        let daemon = Daemon(count: 40, perPage: 10)
        let kept = Kept()
        await Self.cutRead(daemon, at: 20, kept: kept)
        let resume = try #require(kept.resume)
        daemon.snapshots = [:]
        let before = daemon.requests.count
        let reply = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true,
                                                      resume: resume, macID: "mac", saved: { kept.save($0) }) { daemon.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<40))
        let asked = Array(daemon.requests[before...])
        #expect(asked[0]["snapshot"] as? String == "s1")
        #expect(asked.filter { $0["snapshot"] as? Bool == true }.count == 1)
        #expect(daemon.made == 2)
        #expect(kept.resume == nil)
    }

    /// Another Mac's kept read, or one of the live list's pages, is not gone on from in a snapshot.
    @Test func onlyThisMacsSnapshotReadIsGoneOnFrom() async throws {
        let daemon = Daemon(count: 40, perPage: 10)
        let kept = Kept()
        await Self.cutRead(daemon, at: 20, kept: kept)
        var other = try #require(kept.resume)
        other.macID = "another"
        var live = try #require(kept.resume)
        live.snapshot = nil
        for resume in [other, live] {
            let before = daemon.requests.count
            let reply = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true,
                                                          resume: resume, macID: "mac") { daemon.answer($0) }
            #expect(WholeListSnapshotTests.ids(reply) == Array(0..<40))
            #expect(daemon.requests[before]["snapshot"] as? Bool == true)
        }
    }

    // MARK: - The list's own channel

    /// A `daemon` channel answered by `daemon`, recording each request's params.
    final class Channel: LinkChannel, @unchecked Sendable {
        let id: UInt32
        private let daemon: Daemon
        private let lock = NSLock()
        private var seen: [[String: Any]] = []
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator
        /// Closes at its first request, before answering (a Mac that refuses the channel).
        var refuses = false

        init(id: UInt32, daemon: Daemon) {
            self.id = id
            self.daemon = daemon
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        var requests: [[String: Any]] { lock.withLock { seen } }

        func send(_ data: Data) async throws {
            for line in data.split(separator: 0x0A) {
                guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let id = object["id"] as? String else { continue }
                lock.withLock { seen.append(object) }
                if refuses {
                    continuation.finish()
                    return
                }
                var reply: [String: Any] = ["id": id, "ok": true, "data": [String: Any]()]
                if object["cmd"] as? String == "list-workspaces" {
                    var params = object
                    params.removeValue(forKey: "id")
                    params.removeValue(forKey: "cmd")
                    let answered = lock.withLock { daemon.answer(try! JSONSerialization.data(withJSONObject: params)) }
                    reply["data"] = WholeListSnapshotTests.data(answered)
                }
                continuation.yield(try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys]) + Data([0x0A]))
            }
        }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async { continuation.finish() }
    }

    /// A link that gives `lane` as its input-lane channel (nil: it has none to give).
    final class Link: MacLink, @unchecked Sendable {
        let inner = MockMacLink()
        let lane: Channel?
        private let lock = NSLock()
        private var inputOpens: [String] = []
        init(lane: Channel?) { self.lane = lane }
        var opens: [String] { lock.withLock { inputOpens } }
        var transport: CmuxMobileTransport.TransportKind { inner.transport }
        var states: AsyncStream<LinkState> { inner.states }
        var connectedPath: LinkPathKind? { inner.connectedPath }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            throw LinkError(code: "test", message: "the list's channel opens on the input lane")
        }
        func openInputChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            lock.withLock { inputOpens.append(service + (args == DeflatedMessage.channelArgs ? "+deflate" : "")) }
            guard let lane else { throw LinkError(code: "forbidden", message: "no channel") }
            return lane
        }
        func ping() async throws -> UInt32 { 1 }
        func close() async {}
    }

    static func listCommands(_ channel: Channel) -> [[String: Any]] {
        channel.requests.filter { $0["cmd"] as? String == "list-workspaces" }
    }

    /// The setup's first page as the bound channel read it: a page of the live list, with more after it.
    static func livePage(_ daemon: Daemon) -> Data {
        daemon.answer(WholeListSnapshotTests.json(["limit": WorkspaceSync.wholeListPageLimit]))
    }

    /// The pages of a list are read on the list's own channel, opened on the input lane and declared
    /// as the phone; the catch-up stays on the bound channel, with its events.
    @Test func pagesAreReadOnTheListsOwnChannel() async throws {
        let daemon = Daemon(count: 40, perPage: 10)
        let first = Self.livePage(daemon)
        let boundChannel = Channel(id: 1, daemon: daemon)
        let laneChannel = Channel(id: 3, daemon: daemon)
        let link = Link(lane: laneChannel)
        let bound = DaemonClient(channel: boundChannel, orderedEvents: true, compressed: true)
        let lane = WorkspaceListLane(link: link, bound: bound, deviceID: "device", deviceName: "iPhone", liveness: nil)
        let reply = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json(["known": [String: Any]()]),
                                                      pages: true, snapshots: true, first: first, macID: "mac") {
            try await lane.request($0)
        }
        await lane.close()
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<40))
        #expect(link.opens == ["daemon+deflate"])
        // The list's channel: declared first, then the snapshot's pages, every one of them.
        #expect(laneChannel.requests.first?["cmd"] as? String == "set-client-info")
        #expect((laneChannel.requests.first?["capabilities"] as? [String])?.contains(WorkspaceSync.snapshotCapability) == true)
        let pages = Self.listCommands(laneChannel)
        #expect(pages.count == 4)
        #expect(pages[0]["snapshot"] as? Bool == true)
        #expect(pages[1...].allSatisfy { $0["snapshot"] as? String == "s1" && $0["after"] != nil })
        // The bound channel: only the catch-up.
        let rest = Self.listCommands(boundChannel)
        #expect(rest.count == 1)
        #expect(rest[0]["since"] != nil)
        #expect(await lane.opened == 1)
        await bound.close()
    }

    /// A first request that says what the phone holds is answered on the bound channel: no list
    /// channel is opened for a list that is most often `unchanged`.
    @Test func aKnownFirstRequestOpensNoListChannel() async throws {
        #expect(!WorkspaceListLane.isPage(["known": ["tree_revision": "r1"], "limit": 100, "snapshot": true]))
        #expect(!WorkspaceListLane.isPage(["known": ["tree_revision": "r1"]]))
        #expect(!WorkspaceListLane.isPage(["since": ["epoch": "e", "seq": 1], "limit": 100]))
        #expect(WorkspaceListLane.isPage(["known": [String: Any](), "limit": 100, "snapshot": true]))
        #expect(WorkspaceListLane.isPage(["limit": 100, "snapshot": true]))
        #expect(WorkspaceListLane.isPage(["limit": 100, "after": 10]))
        #expect(WorkspaceListLane.isPage(["limit": 100, "after": 10, "snapshot": "s1"]))
    }

    /// A link with no channel to give, and a Mac that closes the list's channel before answering
    /// anything, leave the pages on the bound channel: the list is whole either way.
    @Test func withoutAListChannelThePagesStayOnTheBoundChannel() async throws {
        for refused in [false, true] {
            let daemon = Daemon(count: 40, perPage: 10)
            let first = Self.livePage(daemon)
            let boundChannel = Channel(id: 1, daemon: daemon)
            let laneChannel = Channel(id: 3, daemon: daemon)
            laneChannel.refuses = true
            let link = Link(lane: refused ? laneChannel : nil)
            let bound = DaemonClient(channel: boundChannel, orderedEvents: true, compressed: true)
            let lane = WorkspaceListLane(link: link, bound: bound, deviceID: "device", deviceName: "iPhone", liveness: nil)
            let reply = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json([:]), pages: true,
                                                          snapshots: true, first: first, macID: "mac") {
                try await lane.request($0)
            }
            await lane.close()
            #expect(WholeListSnapshotTests.ids(reply) == Array(0..<40), "refused=\(refused)")
            // One try for the list's channel, then every page on the bound one.
            #expect(link.opens.count == 1)
            #expect(Self.listCommands(boundChannel).count == 5, "refused=\(refused)")
            #expect(await lane.opened == (refused ? 1 : 0))
            await bound.close()
        }
    }
}

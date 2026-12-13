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

    /// Closed until `open`: everyone who waits at it goes on then, and whoever comes after does not wait.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func open() {
            let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
                isOpen = true
                defer { waiting = [] }
                return waiting
            }
            for waiter in ready { waiter.resume() }
        }

        func passed() async {
            await withCheckedContinuation { continuation in
                let through: Bool = lock.withLock {
                    if !isOpen { waiting.append(continuation) }
                    return isOpen
                }
                if through { continuation.resume() }
            }
        }
    }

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

    // MARK: - Several pages at once

    /// A Mac that answers snapshot pages by their rows, from any number of requests at once: a page
    /// holds at most `cap(after)` rows (the byte bound), whatever `limit` asks.
    final class WindowDaemon: @unchecked Sendable {
        let total: Int
        let cap: @Sendable (Int) -> Int
        private let lock = NSLock()
        private var seen: [[String: Any]] = []
        private var running = 0
        private var most = 0
        var holdsSnapshot = true

        init(total: Int, cap: @escaping @Sendable (Int) -> Int) {
            self.total = total
            self.cap = cap
        }

        var requests: [[String: Any]] { lock.withLock { seen } }
        var mostAtOnce: Int { lock.withLock { most } }

        func answer(_ json: Data) async -> Data {
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            let held: Bool = lock.withLock {
                seen.append(params)
                running += 1
                most = max(most, running)
                return holdsSnapshot
            }
            // Long enough that the requests of one window overlap.
            try? await Task.sleep(for: .milliseconds(20)) // test: the fake Mac's answer time, so a window's requests overlap; load only lengthens it
            lock.withLock { running -= 1 }
            var data: [String: Any] = ["registry_id": "reg", "generation": "gen", "workspace_revision": 7, "groups": [] as [Any]]
            if params["since"] != nil {
                data["delta"] = true
                data["epoch"] = "e"
                data["seq"] = 5
                data["changed"] = [] as [Any]
                data["removed"] = [] as [Any]
                data["workspaces"] = [] as [Any]
                return WholeListSnapshotTests.FakeDaemonLine.line(data)
            }
            if params["snapshot"] is String, !held {
                return WholeListSnapshotTests.FakeDaemonLine.line(["snapshot_expired": true, "workspaces": [] as [Any], "total": 0])
            }
            let after = params["after"] as? Int ?? 0
            let end = min(total, after + min(params["limit"] as? Int ?? total, cap(after)))
            data["workspaces"] = (after..<end).map(Daemon.row)
            data["total"] = total
            if end < total { data["next"] = end }
            data["snapshot"] = "s1"
            data["page_tree_revision"] = "rev7"
            if params["snapshot"] as? Bool == true {
                data["epoch"] = "e"
                data["seq"] = 5
            }
            return WholeListSnapshotTests.FakeDaemonLine.line(data)
        }
    }

    /// Past the snapshot's first page, several pages are on their way at once, each asked for by its
    /// rows; a page the Mac cut short is followed by one for the rows it left out; the rows join in
    /// the Mac's order, and what is kept to go on from always ends where the joined rows end.
    @Test func severalPagesOfASnapshotAreReadAtOnce() async throws {
        // A page holds 12 rows, but only 5 at some positions (rows that are large).
        let daemon = WindowDaemon(total: 203) { after in after % 4 == 1 ? 5 : 12 }
        let kept = Kept()
        let frontiers = Kept()
        let reply = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true, macID: "mac", window: 4,
            saved: { resume in
                kept.save(resume)
                // Where the kept read goes on is where its rows end: no row is skipped or read twice.
                if let resume { frontiers.show(resume.next == resume.rows.count ? 1 : 0) }
            }
        ) { await daemon.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<203))
        #expect(daemon.mostAtOnce > 1)
        #expect(daemon.mostAtOnce <= 4)
        #expect(!frontiers.shown.isEmpty && frontiers.shown.allSatisfy { $0 == 1 })
        #expect(kept.resume == nil)
        // The first page asks for the snapshot; every page after names it and its rows (9 at most:
        // three quarters of the 12 the first page held).
        let pages = daemon.requests.filter { $0["snapshot"] is String }
        #expect(pages.allSatisfy { ($0["limit"] as? Int ?? 0) <= 9 && $0["after"] != nil })
        #expect(daemon.requests.filter { $0["snapshot"] as? Bool == true }.count == 1)
        #expect(daemon.requests.last?["since"] != nil)
    }

    /// A read with several pages on their way that is cut goes on from where its joined rows ended,
    /// and a snapshot the Mac dropped under such a read starts it over.
    @Test func aWindowedReadGoesOnAndStartsOverLikeASerialOne() async throws {
        let daemon = WindowDaemon(total: 120) { _ in 12 }
        let kept = Kept()
        // The link is cut once the read has kept a place. Cut whenever its request came, the cut
        // could come before the page the joined rows wait for (the pages after it had arrived, in
        // any order, and none was joined): nothing was kept, and the test had nothing to go on from
        // (once on a loaded host, 2026-12-12).
        let keptOne = Gate()
        do {
            _ = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true,
                                                  macID: "mac", window: 4, saved: { resume in
                kept.save(resume)
                if resume != nil { keptOne.open() }
            }) { json in
                let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
                if let after = params["after"] as? Int, after >= 60 {
                    await keptOne.passed()
                    throw Cut()
                }
                return await daemon.answer(json)
            }
            Issue.record("the cut read finished")
        } catch {}
        let resume = try #require(kept.resume)
        #expect(resume.next == resume.rows.count)
        // The first page (12 rows) and at least one request's (9); at most every row before the cut
        // (the requests from 12 to 57, 9 rows each).
        #expect(resume.rows.count >= 21 && resume.rows.count <= 66)
        let before = daemon.requests.count
        let reply = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true,
                                                      resume: resume, macID: "mac", window: 4,
                                                      saved: { kept.save($0) }) { await daemon.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<120))
        let asked = Array(daemon.requests[before...])
        #expect(asked.filter { $0["snapshot"] as? Bool == true }.isEmpty)
        #expect(asked.compactMap { $0["after"] as? Int }.min() == resume.rows.count)

        // Dropped under a resumed read: one new snapshot, the whole list.
        daemon.holdsSnapshot = false
        let dropped = WindowDaemon(total: 120) { _ in 12 }
        dropped.holdsSnapshot = false
        let flips = Kept()
        let again = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json([:]), pages: true, snapshots: true,
                                                      resume: resume, macID: "mac", window: 4) { json in
            let params = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
            // The Mac holds the new snapshot it makes at the read's second first page.
            if params["snapshot"] as? Bool == true {
                dropped.holdsSnapshot = true
                flips.show(1)
            }
            return await dropped.answer(json)
        }
        #expect(WholeListSnapshotTests.ids(again) == Array(0..<120))
        #expect(flips.shown.count == 1)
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
        private var listLaneOpens: [String] = []
        /// Whether the link has a list lane: without one a list-lane open is the input lane's,
        /// as the real link's is.
        let hasListLane: Bool
        init(lane: Channel?, hasListLane: Bool = true) {
            self.lane = lane
            self.hasListLane = hasListLane
        }
        var opens: [String] { lock.withLock { inputOpens } }
        var listOpens: [String] { lock.withLock { listLaneOpens } }
        var transport: CmuxMobileTransport.TransportKind { inner.transport }
        var states: AsyncStream<LinkState> { inner.states }
        var connectedPath: LinkPathKind? { inner.connectedPath }
        var hasInputLane: Bool { true }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            throw LinkError(code: "test", message: "the list's channel opens on the input lane")
        }
        func openInputChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            lock.withLock { inputOpens.append(service + (args == DeflatedMessage.channelArgs ? "+deflate" : "")) }
            guard let lane else { throw LinkError(code: "forbidden", message: "no channel") }
            return lane
        }
        func openListChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            guard hasListLane else { return try await openInputChannel(service: service, args: args) }
            lock.withLock { listLaneOpens.append(service + (args == DeflatedMessage.channelArgs ? "+deflate" : "")) }
            guard let lane else { throw LinkError(code: "forbidden", message: "no channel") }
            return lane
        }
        func ping() async throws -> UInt32 { 1 }
        func close() async {}
    }

    /// A whole list read through `lane`: the ids it returned.
    static func readWholeList(_ daemon: Daemon, lane: WorkspaceListLane) async throws -> [Int] {
        let reply = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json(["known": [String: Any]()]),
                                                      pages: true, snapshots: true, first: livePage(daemon),
                                                      macID: "mac") {
            try await lane.request($0)
        }
        await lane.close()
        return WholeListSnapshotTests.ids(reply)
    }

    /// With lane routing on, the list's pages are read on the list's own lane, not the input
    /// lane: a keystroke then never waits behind a page.
    @Test func withLaneRoutingOnThePagesAreReadOnTheListLane() async throws {
        let daemon = Daemon(count: 40, perPage: 10)
        let laneChannel = Channel(id: 3, daemon: daemon)
        let link = Link(lane: laneChannel)
        let bound = DaemonClient(channel: Channel(id: 1, daemon: daemon), orderedEvents: true, compressed: true)
        let lane = WorkspaceListLane(link: link, bound: bound, deviceID: "device", deviceName: "iPhone",
                                     liveness: nil, ownLane: true)
        #expect(try await Self.readWholeList(daemon, lane: lane) == Array(0..<40))
        #expect(link.listOpens == ["daemon+deflate"])
        #expect(link.opens.isEmpty)
        #expect(Self.listCommands(laneChannel).count == 4)
        await bound.close()
    }

    /// A link with no list lane (an older Mac, a carrier without one) reads the pages on the
    /// input lane, as before the lane; and with routing off they stay there on any link.
    @Test func withoutAListLaneOrWithRoutingOffThePagesAreReadOnTheInputLane() async throws {
        for (hasListLane, ownLane) in [(false, true), (true, false)] {
            let daemon = Daemon(count: 40, perPage: 10)
            let laneChannel = Channel(id: 3, daemon: daemon)
            let link = Link(lane: laneChannel, hasListLane: hasListLane)
            let bound = DaemonClient(channel: Channel(id: 1, daemon: daemon), orderedEvents: true, compressed: true)
            let lane = WorkspaceListLane(link: link, bound: bound, deviceID: "device", deviceName: "iPhone",
                                         liveness: nil, ownLane: ownLane)
            #expect(try await Self.readWholeList(daemon, lane: lane) == Array(0..<40))
            #expect(link.opens == ["daemon+deflate"], "list lane \(hasListLane), routing \(ownLane)")
            #expect(link.listOpens.isEmpty)
            #expect(Self.listCommands(laneChannel).count == 4)
            await bound.close()
        }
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
        let lane = WorkspaceListLane(link: link, bound: bound, deviceID: "device", deviceName: "iPhone", liveness: nil, ownLane: false)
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
            let lane = WorkspaceListLane(link: link, bound: bound, deviceID: "device", deviceName: "iPhone", liveness: nil, ownLane: false)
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

    // MARK: - The first page of a full fetch

    /// A setup that reads the whole list (it holds no place in the Mac's changes: a cold launch)
    /// asks the first page on the list's lane, beside its other four requests: before, that page
    /// (and all of a list that fits one page) came on the bound channel, on the stream the chats
    /// share, behind whatever was queued there.
    @Test func aFullFetchReadsItsFirstPageOnTheListLane() async throws {
        let daemon = Daemon(count: 40, perPage: 10)
        let boundChannel = Channel(id: 1, daemon: daemon)
        let laneChannel = Channel(id: 3, daemon: daemon)
        let link = Link(lane: laneChannel)
        let prepared = await WorkspaceSync.prepare(boundChannel, deviceID: "device", deviceName: "iPhone", pages: true,
                                                   known: true, snapshot: true, listLink: link, ownFirstPage: true)
        let replies = await prepared.replies.value
        #expect(replies.count == 5)
        #expect(WholeListSnapshotTests.ids(try #require(replies.last).get().data) == Array(0..<10))
        #expect(link.listOpens == ["daemon+deflate"])
        #expect(link.opens.isEmpty)
        #expect(Self.listCommands(boundChannel).isEmpty)
        let pages = Self.listCommands(laneChannel)
        #expect(pages.count == 1)
        #expect(pages.first?["snapshot"] as? Bool == true)
        #expect(boundChannel.requests.compactMap { $0["cmd"] as? String } == ["set-client-info", "identify", "subscribe", "list-agents"])
        // The pages after it go on the channel that read the first.
        #expect(prepared.lane != nil)
        await prepared.lane?.close()
        await prepared.client.close()
    }

    /// Only a snapshot's first page goes beside the bound channel: it says its place in the Mac's
    /// changes, which is what orders it against the bound channel's events. A Mac not known to
    /// make snapshots, routing off, and a link with no channel to give keep the setup as it was.
    @Test func aSetupThatCannotOrderItsFirstPageKeepsItOnTheBoundChannel() async throws {
        for (snapshot, own, gives) in [(false, true, true), (true, false, true), (true, true, false)] {
            let daemon = Daemon(count: 40, perPage: 10)
            let boundChannel = Channel(id: 1, daemon: daemon)
            let laneChannel = Channel(id: 3, daemon: daemon)
            let link = Link(lane: gives ? laneChannel : nil)
            let prepared = await WorkspaceSync.prepare(boundChannel, deviceID: "device", deviceName: "iPhone", pages: true,
                                                       known: true, snapshot: snapshot, listLink: link, ownFirstPage: own)
            let replies = await prepared.replies.value
            let said = "snapshot \(snapshot), routing \(own), channel \(gives)"
            #expect(replies.count == 5, "\(said)")
            #expect(WholeListSnapshotTests.ids(try #require(replies.last).get().data) == Array(0..<10), "\(said)")
            #expect(Self.listCommands(boundChannel).count == 1, "\(said)")
            #expect(Self.listCommands(laneChannel).isEmpty, "\(said)")
            await prepared.lane?.close()
            await prepared.client.close()
        }
    }

    /// A list that fits the page read beside the bound channel has no pages after it to end in
    /// the catch-up, so it asks one itself, on the bound channel, after the subscription there:
    /// what changed between the snapshot and the subscription is in it.
    @Test func aOnePageListReadBesideTheBoundChannelIsCaughtUpOnIt() async throws {
        for settle in [true, false] {
            let daemon = Daemon(count: 8, perPage: 10)
            let first = daemon.answer(WholeListSnapshotTests.json(["known": [String: Any](), "snapshot": true,
                                                                   "limit": WorkspaceSync.wholeListPageLimit]))
            let boundChannel = Channel(id: 1, daemon: daemon)
            let link = Link(lane: Channel(id: 3, daemon: daemon))
            let bound = DaemonClient(channel: boundChannel, orderedEvents: true, compressed: true)
            let lane = WorkspaceListLane(link: link, bound: bound, deviceID: "device", deviceName: "iPhone",
                                         liveness: nil, ownLane: true)
            let reply = try await WorkspaceSync.wholeList(params: WholeListSnapshotTests.json(["known": [String: Any]()]),
                                                          pages: true, snapshots: true, first: first, macID: "mac",
                                                          settle: settle) {
                try await lane.request($0)
            }
            await lane.close()
            #expect(WholeListSnapshotTests.ids(reply) == Array(0..<8))
            let asked = Self.listCommands(boundChannel)
            #expect(asked.count == (settle ? 1 : 0), "settle \(settle)")
            #expect(asked.allSatisfy { $0["since"] != nil })
            #expect(link.listOpens.isEmpty, "a catch-up opens no list channel")
            await bound.close()
        }
    }
}

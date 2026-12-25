import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// After its first whole read, the phone's Workspaces list asks the Mac only what changed past the
/// place it holds (`list-workspaces {since, limit}`), on a live channel and on a new one, and reads
/// the whole list again only when the Mac cannot answer that place.
///
/// 2026-12-11, a phone on cellular: 40 whole reads of 1,500 workspaces (2.7 MB each) in 44
/// foreground minutes. 34 were on a channel that never dropped (17 after a notification, 10 after an
/// arrangement change, 7 others), 6 at a new channel. Each test below is one of those, and fails
/// without the change: it counts the pages the Mac was asked for.
@MainActor
@Suite(.serialized) struct WorkspaceListCatchUpTests {
    /// A list on a live channel after rows changed on the Mac (what a notification, an arrangement
    /// change or a caller's own `listNow` asks): one catch-up with the changed rows, no page.
    @Test func aListOnALiveChannelAsksOnlyWhatChanged() async throws {
        let mac = CatchUpMac(workspaces: 300)
        let channel = CatchUpChannel(mac)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "catch-up-live", owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(sync.tree?.workspaces.count == 300)
        let wholeReads = mac.snapshotsMade
        #expect(wholeReads >= 1)
        let pagesBefore = mac.pageRequests
        let pageBytes = mac.pageBytes

        // Three rows change, one closes, one opens: the Mac posts a notification, the phone lists.
        mac.rename(7, "renamed seven")
        mac.rename(150, "renamed one-fifty")
        mac.rename(299, "renamed last")
        mac.close(42)
        let made = mac.add("made while listed")
        await sync.waitForUpdates()
        var trees = 0
        sync.onTree = { _ in trees += 1 }
        let bytesBefore = mac.catchUpBytes
        let tree = try await sync.listNow()

        #expect(mac.pageRequests == pagesBefore, "the list was read as pages again")
        #expect(mac.snapshotsMade == wholeReads)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(7) }?.title == "renamed seven")
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(299) }?.title == "renamed last")
        #expect(!tree.workspaces.contains { $0.id == CatchUpMac.key(42) })
        #expect(tree.workspaces.contains { $0.id == CatchUpMac.key(made) })
        #expect(trees == 1, "one publication for the merged list, as for a list read whole")
        let catchUp = mac.catchUpBytes - bytesBefore
        #expect(catchUp * 10 < pageBytes, "the catch-up took \(catchUp) bytes against \(pageBytes) for the pages")

        // Nothing changed: five more lists read no page and publish nothing.
        let quiet = mac.catchUpBytes
        for _ in 0..<5 { _ = try await sync.listNow() }
        #expect(mac.pageRequests == pagesBefore)
        #expect(trees == 1, "a catch-up that changed nothing republished the list")
        #expect(mac.catchUpBytes - quiet < 5 * 4_000)
        print("CATCH-UP-LIVE workspaces=300 pages_bytes=\(pageBytes) catch_up_bytes=\(catchUp) quiet_bytes_each=\((mac.catchUpBytes - quiet) / 5)")
        await sync.unbind()
    }

    /// A notification event on a live channel: the phone cannot apply it (unread markers live in the
    /// list), so it lists. That list is a catch-up too.
    @Test func aNotificationEventDoesNotReadTheListAgain() async throws {
        let mac = CatchUpMac(workspaces: 200)
        let channel = CatchUpChannel(mac)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "catch-up-notification", owner: MockMacLink())
        _ = try await sync.listNow()
        let pagesBefore = mac.pageRequests
        let asksBefore = mac.sinceRequests

        mac.rename(11, "agent finished")
        channel.event(#"{"event":"notification","id":1,"surface":11,"source":"agent","title":"done","body":"finished"}"#)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(20)
        while sync.tree?.workspaces.first(where: { $0.id == CatchUpMac.key(11) })?.title != "agent finished", clock.now < deadline {
            await sync.waitForUpdates()
            try await Task.sleep(for: .milliseconds(2)) // test: polls for the event's list; the deadline above bounds it
        }
        #expect(sync.tree?.workspaces.first { $0.id == CatchUpMac.key(11) }?.title == "agent finished")
        #expect(mac.sinceRequests > asksBefore)
        #expect(mac.pageRequests == pagesBefore, "a notification read the whole list again")
        await sync.unbind()
    }

    /// A new channel after the link dropped: its setup asks what changed since the rows the list
    /// still shows, and the list is whole with no page read.
    @Test func aNewChannelAfterALinkLossAsksOnlyWhatChanged() async throws {
        let mac = CatchUpMac(workspaces: 300)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: "catch-up-rebind", owner: link)
        _ = try await sync.listNow()
        let pagesBefore = mac.pageRequests
        first.finish()

        // The Mac goes on while the phone is away.
        mac.rename(3, "renamed while away")
        mac.close(200)
        let made = mac.add("made while away")
        mac.move(250, to: 0)

        let second = CatchUpChannel(mac)
        defer { second.finish() }
        await sync.bind(second, macID: "catch-up-rebind", owner: link)
        let tree = try await sync.listNow()
        #expect(second.setupAskedSince, "the new channel's setup asked for the list, not for what changed")
        #expect(mac.pageRequests == pagesBefore, "the reconnect read the list as pages again")
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.first?.id == CatchUpMac.key(250))
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(3) }?.title == "renamed while away")
        #expect(!tree.workspaces.contains { $0.id == CatchUpMac.key(200) })
        #expect(tree.workspaces.contains { $0.id == CatchUpMac.key(made) })

        // And the channel after that one, with nothing changed between.
        second.finish()
        let third = CatchUpChannel(mac)
        defer { third.finish() }
        await sync.bind(third, macID: "catch-up-rebind", owner: link)
        let again = try await sync.listNow()
        #expect(mac.pageRequests == pagesBefore)
        #expect(again.workspaces.map(\.id) == mac.keysInOrder)
        await sync.unbind()
    }

    /// A channel that died before its setup answered (a cut bind: 2 of the 7 new channels on
    /// 2026-12-11) holds no rows. The channel after it still asks what changed since the last list
    /// that went live, and reads no page.
    @Test func aChannelAfterACutBindStillAsksOnlyWhatChanged() async throws {
        let mac = CatchUpMac(workspaces: 200)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: "catch-up-cut-bind", owner: link)
        _ = try await sync.listNow()
        let pagesBefore = mac.pageRequests
        first.finish()

        let dead = CatchUpChannel(mac)
        dead.finish()
        await sync.bind(dead, macID: "catch-up-cut-bind", owner: link)
        mac.rename(8, "renamed while away")

        let third = CatchUpChannel(mac)
        defer { third.finish() }
        await sync.bind(third, macID: "catch-up-cut-bind", owner: link)
        let tree = try await sync.listNow()
        #expect(third.setupAskedSince)
        #expect(mac.pageRequests == pagesBefore, "the channel after a cut bind read the list as pages again")
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(8) }?.title == "renamed while away")
        await sync.unbind()
    }

    /// A Mac that restarted (another daemon run) cannot answer the place the phone holds: it says so
    /// in a few bytes, and the list is read whole, once. The lists after it are catch-ups again.
    @Test func aMacThatRestartedIsReadWholeOnce() async throws {
        let mac = CatchUpMac(workspaces: 120)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: "catch-up-restart", owner: link)
        _ = try await sync.listNow()
        first.finish()
        let before = mac.snapshotsMade

        mac.restart()
        mac.rename(5, "after the restart")
        let second = CatchUpChannel(mac)
        defer { second.finish() }
        await sync.bind(second, macID: "catch-up-restart", owner: link)
        let tree = try await sync.listNow()
        #expect(second.setupAskedSince)
        #expect(mac.staleReplies == 1)
        #expect(mac.snapshotsMade == before + 1, "a stale place is one whole read")
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(5) }?.title == "after the restart")

        let pages = mac.pageRequests
        mac.rename(6, "later")
        let later = try await sync.listNow()
        #expect(mac.pageRequests == pages)
        #expect(later.workspaces.first { $0.id == CatchUpMac.key(6) }?.title == "later")
        await sync.unbind()
    }

    /// More changed than the Mac keeps (its ring moved past the place the phone holds): the list on a
    /// live channel is read whole, never shown with a gap, and the next one is a catch-up again.
    @Test func aPlaceOlderThanTheMacKeepsIsReadWhole() async throws {
        let mac = CatchUpMac(workspaces: 120)
        let channel = CatchUpChannel(mac)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "catch-up-ring", owner: MockMacLink())
        _ = try await sync.listNow()
        let before = mac.snapshotsMade

        mac.rename(1, "one")
        mac.rename(2, "two")
        mac.dropRing()
        let tree = try await sync.listNow()
        #expect(mac.staleReplies == 1)
        #expect(mac.snapshotsMade == before + 1)
        #expect(tree.workspaces.count == 120)
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(2) }?.title == "two")

        let pages = mac.pageRequests
        mac.rename(3, "three")
        let next = try await sync.listNow()
        #expect(mac.pageRequests == pages)
        #expect(next.workspaces.first { $0.id == CatchUpMac.key(3) }?.title == "three")
        await sync.unbind()
    }

    /// A catch-up whose rows do not add up to the Mac's (its order names a row the phone never
    /// held, and the catch-up after it does not bring the row either) ends in a whole read: the
    /// list is never left with a hole.
    @Test func aCatchUpThatDoesNotAddUpIsNotMerged() async throws {
        let mac = CatchUpMac(workspaces: 60)
        let channel = CatchUpChannel(mac)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "catch-up-hole", owner: MockMacLink())
        _ = try await sync.listNow()
        let before = mac.snapshotsMade

        // A row the Mac made without noting it in its changes.
        let hidden = mac.add("never said", noted: false)
        mac.rename(9, "nine")
        let asks = mac.sinceRequests
        var published: [[String]] = []
        sync.onTree = { published.append($0.workspaces.map(\.id)) }
        _ = try await sync.listNow()
        // The catch-up that follows the one that was behind, and the whole read after it.
        await sync.waitForUpdates()
        let tree = try #require(sync.tree)
        #expect(mac.sinceRequests >= asks + 2, "the row was not asked for once more before the whole read")
        #expect(mac.snapshotsMade == before + 1, "a catch-up with a hole was shown")
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.contains { $0.id == CatchUpMac.key(hidden) })
        // No list on the way there held a row the Mac does not have, or a row twice.
        for ids in published {
            #expect(Set(ids).count == ids.count)
            #expect(Set(ids).isSubset(of: Set(mac.keysInOrder)))
        }
        await sync.unbind()
    }

    // MARK: One whole read per launch (2026-12-12)

    /// A launch against a Mac of 1,500 workspaces: one bind is exactly one whole read, and the
    /// refresh right after the bind and a pull after it are catch-ups. On a Mac this phone has
    /// met (it is remembered as making snapshots) no page is asked twice; on one it meets for the
    /// first time only the setup's first page is (it was written before the Mac said what it
    /// serves). Before, every setup's first page was asked without `snapshot` and asked again.
    @Test func aBindOfALongListIsOneWholeReadAndTheRefreshAfterItACatchUp() async throws {
        let met = try await launch(macID: "catch-up-launch-long", met: true)
        let new = try await launch(macID: "catch-up-launch-first", met: false)
        #expect(met.askedSnapshot)
        #expect(!new.askedSnapshot)
        for read in [met, new] {
            #expect(read.rows == 1_500)
            #expect(read.whole == 1, "the list was read whole \(read.whole) times in one bind")
            #expect(read.asks >= 2)
            #expect(read.stale == 0)
        }
        #expect(new.pages == met.pages + 1, "a Mac met before was asked \(met.pages) pages, a new one \(new.pages)")
        #expect(met.pageBytes < new.pageBytes)
        #expect(WorkspaceSync.snapshotsFirstPage("catch-up-launch-first"), "the next setup asks a snapshot's first page")
        WorkspaceSync.forgetPages(macID: "catch-up-launch-first")
        print("CATCH-UP-LAUNCH workspaces=1500 met_pages=\(met.pages) met_bytes=\(met.pageBytes) new_pages=\(new.pages) new_bytes=\(new.pageBytes) whole_reads=\(met.whole)")
    }

    private struct Launch {
        var rows = 0
        var whole = 0
        var pages = 0
        var pageBytes = 0
        var asks = 0
        var stale = 0
        var askedSnapshot = false
    }

    /// One launch against a Mac of 1,500 workspaces: the bind, the refresh it ends with, a pull.
    private func launch(macID: String, met: Bool) async throws -> Launch {
        WorkspaceSync.forgetAllCursors()
        WorkspaceSync.forgetPages(macID: macID)
        if met { WorkspaceSync.noteSnapshots(true, macID: macID) }
        let mac = CatchUpMac(workspaces: 1_500)
        let channel = CatchUpChannel(mac)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: macID, owner: MockMacLink())
        _ = try await sync.listNow()
        await sync.refresh(joining: true)
        let read = Launch(rows: sync.tree?.workspaces.count ?? 0, whole: mac.snapshotsMade, pages: mac.pageRequests,
                          pageBytes: mac.pageBytes, asks: mac.sinceRequests, stale: mac.staleReplies,
                          askedSnapshot: channel.setupAskedSnapshot)
        await sync.unbind()
        if met { WorkspaceSync.forgetPages(macID: macID) }
        return read
    }

    /// A list that fits the setup's one page (2 workspaces): the setup's page is the list and gives
    /// its place, so the refresh after the bind and the first pull ask only what changed. Before,
    /// that page gave no place: the refresh after every bind and the first pull read the list whole
    /// again (4 whole reads in a launch's first 7 s).
    @Test func aListThatFitsTheSetupsPageIsReadOnce() async throws {
        let macID = "catch-up-launch-short"
        WorkspaceSync.forgetAllCursors()
        WorkspaceSync.noteSnapshots(true, macID: macID)
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let mac = CatchUpMac(workspaces: 2)
        let channel = CatchUpChannel(mac)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: macID, owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(mac.pageRequests == 1, "the list was read \(mac.pageRequests) times at its bind")
        // The first pull after the launch, after a rename on the Mac.
        mac.rename(1, "renamed before the first pull")
        await sync.refresh(joining: true)
        _ = try await sync.listNow()
        #expect(mac.pageRequests == 1, "the first pull read the whole list")
        #expect(mac.snapshotsMade == 1)
        #expect(sync.tree?.workspaces.map(\.id) == mac.keysInOrder)
        #expect(sync.tree?.workspaces.first { $0.id == CatchUpMac.key(1) }?.title == "renamed before the first pull")
        await sync.unbind()
    }

    /// A second link whose setup was written before the first link's list gave a place (two dials
    /// at a launch, the later landing 7 s after the first): its bind asks what changed on its own
    /// channel and reads no page past the one its setup asked.
    @Test func aSecondBindWhoseSetupAskedNoPlaceStillAsksOnlyWhatChanged() async throws {
        let macID = "catch-up-second-link"
        WorkspaceSync.forgetAllCursors()
        WorkspaceSync.noteSnapshots(true, macID: macID)
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let mac = CatchUpMac(workspaces: 1_500)
        let first = CatchUpChannel(mac)
        let second = CatchUpChannel(mac)
        defer {
            first.finish()
            second.finish()
        }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        // Both setups are written at their dials, before any list holds a place.
        let early = await WorkspaceSync.prepare(second, deviceID: "test", deviceName: "iPhone", pages: true, known: true,
                                                since: WorkspaceSync.heldCursor(macID), snapshot: true, compressed: false)
        await sync.bind(first, macID: macID, owner: link)
        _ = try await sync.listNow()
        let pagesBefore = mac.pageRequests
        mac.rename(700, "renamed between the two links")
        let made = mac.add("made between the two links")

        await sync.bind(early, macID: macID, owner: link)
        let tree = try await sync.listNow()
        #expect(!second.setupAskedSince)
        #expect(mac.pageRequests == pagesBefore, "the second link read \(mac.pageRequests - pagesBefore) more pages")
        #expect(mac.staleReplies == 0)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(700) }?.title == "renamed between the two links")
        #expect(tree.workspaces.contains { $0.id == CatchUpMac.key(made) })
        await sync.unbind()
    }

    // MARK: A catch-up whose order is ahead of its rows (2026-12-12)

    /// The Mac reads a catch-up's order after the tree its rows are cut from. A workspace made
    /// between the two is named in the order with no row: the rows held go out in the Mac's order,
    /// with no place kept for the missing one (the row the person looks at stays where it is), and
    /// one more catch-up right after brings it. No whole read. Before, such a catch-up was `stale`
    /// and the list was read whole (1 in about 50 under a burst of new workspaces).
    @Test func anOrderAheadOfItsRowsIsCaughtUpWithoutAWholeRead() async throws {
        let mac = CatchUpMac(workspaces: 300)
        let channel = CatchUpChannel(mac)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "catch-up-order-ahead", owner: MockMacLink())
        _ = try await sync.listNow()
        let whole = mac.snapshotsMade
        let pages = mac.pageRequests
        let asks = mac.sinceRequests
        let anchor = CatchUpMac.key(120)
        let held: [String] = sync.tree?.workspaces.map(\.id) ?? []
        #expect(held.firstIndex(of: anchor) == 120)

        var published: [[String]] = []
        sync.onTree = { published.append($0.workspaces.map(\.id)) }
        mac.rename(9, "nine")
        // Made above the row the person looks at, after the catch-up's rows were cut.
        mac.raceNextOrder(adding: "made under the catch-up", at: 3)
        let tree = try await sync.listNow()
        await sync.waitForUpdates()

        #expect(mac.snapshotsMade == whole, "an order ahead of its rows read the whole list")
        #expect(mac.pageRequests == pages)
        #expect(mac.staleReplies == 0)
        #expect(mac.sinceRequests == asks + 2, "one catch-up follows the one that was behind")
        // The first publication: the rows held, each where it was; no gap, no row without a workspace.
        #expect(published.first == held)
        #expect(published.first?.firstIndex(of: anchor) == 120)
        // The second: the Mac's list, the new row at its place.
        #expect(published.last == mac.keysInOrder)
        #expect(published.count == 2)
        #expect(sync.tree?.workspaces.map(\.id) == mac.keysInOrder)
        #expect(sync.tree?.workspaces.count == 301)
        #expect(sync.tree?.workspaces.first { $0.id == CatchUpMac.key(9) }?.title == "nine")
        #expect(tree.workspaces.allSatisfy { !$0.title.isEmpty })
        await sync.unbind()
    }

    // MARK: A Mac that no longer makes snapshots

    /// A Mac remembered as making snapshots runs an older build now (a downgrade, or another Mac
    /// under the same id): it refuses the setup's `snapshot`, and the list is read as that build
    /// serves it, whole and right, and the next setup asks no snapshot.
    @Test func aMacThatStoppedMakingSnapshotsIsReadAsItServes() async throws {
        let macID = "catch-up-downgrade"
        WorkspaceSync.forgetAllCursors()
        WorkspaceSync.noteSnapshots(true, macID: macID)
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let mac = CatchUpMac(workspaces: 130)
        mac.downgrade()
        let channel = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(channel, macID: macID, owner: link)
        let tree = try await sync.listNow()
        #expect(channel.setupAskedSnapshot)
        #expect(sync.lastError == nil)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(tree.workspaces.count == 130)
        #expect(!WorkspaceSync.snapshotsFirstPage(macID))

        // Its next channel asks neither, and lists right.
        channel.finish()
        mac.rename(4, "after the downgrade")
        let next = CatchUpChannel(mac)
        defer { next.finish() }
        await sync.bind(next, macID: macID, owner: link)
        let again = try await sync.listNow()
        #expect(!next.setupAskedSnapshot)
        #expect(!next.setupAskedSince)
        #expect(again.workspaces.map(\.id) == mac.keysInOrder)
        #expect(again.workspaces.first { $0.id == CatchUpMac.key(4) }?.title == "after the downgrade")
        await sync.unbind()
    }

    /// A Mac that made snapshots and whose rows the phone holds with a place is downgraded while
    /// the phone is away: the new channel's `since` is refused, and the list is read whole from
    /// the older build, right.
    @Test func aDowngradeUnderAHeldPlaceIsReadWhole() async throws {
        let macID = "catch-up-downgrade-held"
        WorkspaceSync.forgetAllCursors()
        WorkspaceSync.noteSnapshots(true, macID: macID)
        defer { WorkspaceSync.forgetPages(macID: macID) }
        let mac = CatchUpMac(workspaces: 130)
        let first = CatchUpChannel(mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let link = MockMacLink()
        await sync.bind(first, macID: macID, owner: link)
        _ = try await sync.listNow()
        first.finish()

        mac.downgrade()
        mac.close(17)
        mac.rename(5, "on the older build")
        let second = CatchUpChannel(mac)
        defer { second.finish() }
        await sync.bind(second, macID: macID, owner: link)
        let tree = try await sync.listNow()
        #expect(second.setupAskedSince)
        #expect(sync.lastError == nil)
        #expect(tree.workspaces.map(\.id) == mac.keysInOrder)
        #expect(!tree.workspaces.contains { $0.id == CatchUpMac.key(17) })
        #expect(tree.workspaces.first { $0.id == CatchUpMac.key(5) }?.title == "on the older build")
        await sync.unbind()
    }
}

/// A Mac's daemon as the phone's list reads it: `list-workspaces` as the pages of one snapshot
/// (`list-workspaces-snapshot-v1`) and `since` catch-ups from a ring of changed ids
/// (`workspace-list-delta-v1`), as cmux-tui's `workspace_delta.rs` answers them: a delta of the
/// changed rows with the list's order, or `since_stale` for a place it cannot answer.
final class CatchUpMac: @unchecked Sendable {
    static let perPage = 50
    private let lock = NSLock()
    private var order: [Int]
    private var names: [Int: String] = [:]
    private var nextID: Int
    private var revision = 1
    private var epoch = "run-1"
    private var runs = 1
    private var seq = 1
    private var floor = 1
    private var ring: [(seq: Int, id: Int)] = []
    private var snapshots: [String: [Int]] = [:]
    /// The places a snapshot gave, with the order its pages had.
    private var paged: [Int: [Int]] = [:]
    private var made = 0
    private var pages = 0
    private var pagesSize = 0
    private var asks = 0
    private var asksSize = 0
    private var stale = 0
    /// The next catch-up's order is read after a workspace by this name is made (`raceNextOrder`).
    private var racing: (name: String, at: Int?)?
    /// An older build runs: no snapshots, no catch-ups (`downgrade`).
    private var old = false

    /// Rows carry their digest and `have` is answered (`list-workspaces-row-digest-v1`,
    /// `list-workspaces-have-v1`; `WorkspaceListHeldTests`).
    let digests: Bool
    /// Added to a row's id for its slot numbers: a restart that numbers the slots again moves it.
    private var slotBase = 0
    private var haves = 0
    private var havesSize = 0
    private var lastHaveCounts: (changed: Int, renumbered: Int, removed: Int) = (0, 0, 0)

    init(workspaces: Int, digests: Bool = false) {
        order = Array(0..<workspaces)
        nextID = workspaces
        self.digests = digests
    }

    var haveRequests: Int { lock.withLock { haves } }
    var haveBytes: Int { lock.withLock { havesSize } }
    /// What the last `have` was answered with.
    var lastHave: (changed: Int, renumbered: Int, removed: Int) { lock.withLock { lastHaveCounts } }

    static func key(_ id: Int) -> String { "cu-ws-\(id)" }

    var keysInOrder: [String] { lock.withLock { order.map(Self.key) } }
    var snapshotsMade: Int { lock.withLock { made } }
    /// Requests for a page of the list (a snapshot's, or a live one).
    var pageRequests: Int { lock.withLock { pages } }
    var pageBytes: Int { lock.withLock { pagesSize } }
    var sinceRequests: Int { lock.withLock { asks } }
    var catchUpBytes: Int { lock.withLock { asksSize } }
    var staleReplies: Int { lock.withLock { stale } }

    private func changed(_ id: Int, noted: Bool = true) {
        revision += 1
        guard noted else { return }
        seq += 1
        ring.append((seq, id))
    }

    func rename(_ id: Int, _ name: String) {
        lock.withLock {
            names[id] = name
            changed(id)
        }
    }

    func close(_ id: Int) {
        lock.withLock {
            order.removeAll { $0 == id }
            changed(id)
        }
    }

    @discardableResult
    func add(_ name: String, noted: Bool = true) -> Int {
        lock.withLock { () -> Int in
            let id = nextID
            nextID += 1
            order.append(id)
            names[id] = name
            changed(id, noted: noted)
            return id
        }
    }

    func move(_ id: Int, to index: Int) {
        lock.withLock {
            order.removeAll { $0 == id }
            order.insert(id, at: index)
            changed(id)
        }
    }

    /// Another daemon run: every place given before is unknown to it. `renumbering`: every
    /// screen, pane and tab has another number, as after the daemon's restore.
    func restart(renumbering: Bool = false) {
        lock.withLock {
            if renumbering { slotBase += 10_000 }
            runs += 1
            epoch = "run-\(runs)"
            seq = 1
            floor = 1
            ring = []
            snapshots = [:]
            paged = [:]
            revision += 1
        }
    }

    /// The Mac's daemon reads the order after the tree a catch-up's rows are cut from
    /// (`catch_up_order`): a workspace made between the two is in the next catch-up's order and
    /// not in its rows, which come with the catch-up after it. `at`: its place (nil: last).
    func raceNextOrder(adding name: String, at index: Int? = nil) {
        lock.withLock { racing = (name, index) }
    }

    /// An older build of the Mac's app runs from here: another daemon run that makes no snapshots,
    /// answers no `since`, and refuses both fields.
    func downgrade() {
        restart()
        lock.withLock { old = true }
    }

    var isOld: Bool { lock.withLock { old } }

    /// Whether this Mac refuses `params` (a field its build does not know).
    func refuses(_ params: [String: Any]) -> Bool {
        lock.withLock { old && (params["snapshot"] != nil || params["since"] != nil || params["have"] != nil) }
    }

    /// The ring moved on: no place given so far can be answered.
    func dropRing() {
        lock.withLock {
            seq += 1
            floor = seq
            ring = []
        }
    }

    private func row(_ id: Int) -> [String: Any] {
        let slot: Int = id + slotBase
        let tab: [String: Any] = ["surface": slot, "kind": "pty", "title": "zsh \(id)", "cwd": "/Users/dev/projects/repo-\(id)",
                                  "git_branch": "feature/a-branch-with-a-long-name-\(id)"]
        var row: [String: Any] = ["id": id, "key": Self.key(id), "name": names[id] ?? "Workspace \(id)",
                                  "screens": [["id": slot, "active": true, "panes": [["id": slot, "tabs": [tab]]]]]]
        if digests { row["h"] = digest(id) }
        return row
    }

    /// A row's digest as the daemon cuts it: 12 characters of the row without its slot numbers,
    /// 8 of the numbers.
    private func digest(_ id: Int) -> String {
        let name: String = names[id] ?? "Workspace \(id)"
        let sum: UInt64 = name.utf8.reduce(UInt64(id) &+ 1_469_598_103_934_665_603) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        let row = String(("000000000000" + String(sum, radix: 16)).suffix(12))
        return row + String(("00000000" + String((id + slotBase) % 65_536, radix: 16)).suffix(8))
    }

    /// The row the Mac has for `id` now, as a fresh read gives it.
    func rowNow(_ id: Int) -> [String: Any] { lock.withLock { row(id) } }

    /// `have`: the rows that differ from the ones the phone says it holds, the ids that are gone,
    /// the slot numbers of the rows a restart only numbered again (cmux-tui `list_workspaces_have.rs`).
    private func held(_ have: [String: Any], into data: [String: Any]) -> [String: Any] {
        haves += 1
        guard digests, let ids = have["ids"] as? [Int], let text = have["digests"] as? String, text.count == ids.count * 20 else {
            stale += 1
            return ["since_stale": true, "workspaces": [] as [Any], "epoch": epoch, "seq": seq]
        }
        var said: [Int: Substring] = [:]
        var rest = Substring(text)
        for id in ids {
            said[id] = rest.prefix(20)
            rest = rest.dropFirst(20)
        }
        var changed: [[String: Any]] = []
        var renumbered: [[Int]] = []
        var ends = ""
        for id in order {
            let now: String = digest(id)
            guard let was = said[id], was.prefix(12) == now.prefix(12) else {
                changed.append(row(id))
                continue
            }
            // Its numbers, always: the daemon never takes them on the digest's word.
            let slot: Int = id + slotBase
            renumbered.append([id, slot, slot, slot])
            ends += now.suffix(8)
        }
        let present = Set(order)
        let removed: [Int] = ids.filter { !present.contains($0) }
        lastHaveCounts = (changed.count, renumbered.count, removed.count)
        var reply = data
        reply["delta"] = true
        reply["held"] = true
        reply["epoch"] = epoch
        reply["seq"] = seq
        reply["changed"] = changed
        reply["removed"] = removed
        reply["renumbered"] = renumbered
        reply["renumbered_h"] = ends
        reply["order"] = order
        reply["groups"] = [] as [Any]
        reply["workspaces"] = [] as [Any]
        reply["tree_revision"] = "cu-\(revision)"
        havesSize += (try? JSONSerialization.data(withJSONObject: reply))?.count ?? 0
        return reply
    }

    /// `list-workspaces` with `params`: the reply's `data`.
    func list(_ params: [String: Any]) -> [String: Any] {
        lock.withLock { () -> [String: Any] in
            var data: [String: Any] = ["registry_id": "cu-registry", "generation": "cu-gen", "workspace_revision": revision,
                                       "pane_revision": 1, "terminal_revision": 1]
            if let have = params["have"] as? [String: Any] { return held(have, into: data) }
            if let since = params["since"] as? [String: Any] {
                asks += 1
                let reply = catchUp(since, into: data)
                asksSize += (try? JSONSerialization.data(withJSONObject: reply))?.count ?? 0
                return reply
            }
            pages += 1
            let after = params["after"] as? Int ?? 0
            let limit = min(params["limit"] as? Int ?? Self.perPage, Self.perPage)
            var rows = order
            if params["snapshot"] as? Bool == true {
                made += 1
                let id = "cu-snapshot-\(made)"
                snapshots = [id: order]
                paged[seq] = order
                data["snapshot"] = id
                data["epoch"] = epoch
                data["seq"] = seq
            } else if let id = params["snapshot"] as? String {
                guard let held = snapshots[id] else {
                    let expired: [String: Any] = ["snapshot_expired": true, "workspaces": [] as [Any], "total": 0]
                    return expired
                }
                rows = held
                data["snapshot"] = id
            }
            let end = min(rows.count, after + limit)
            let cut: [[String: Any]] = after < end ? rows[after..<end].map { self.row($0) } : []
            data["workspaces"] = cut
            data["total"] = rows.count
            data["page_tree_revision"] = "cu-\(revision)"
            if end < rows.count { data["next"] = end }
            pagesSize += (try? JSONSerialization.data(withJSONObject: data))?.count ?? 0
            return data
        }
    }

    private func catchUp(_ since: [String: Any], into data: [String: Any]) -> [String: Any] {
        guard since["epoch"] as? String == epoch, let from = since["seq"] as? Int, from >= floor, from <= seq else {
            stale += 1
            return ["since_stale": true, "workspaces": [] as [Any], "epoch": epoch, "seq": seq]
        }
        var reply = data
        let present = Set(order)
        var seen: Set<Int> = []
        var changed: [[String: Any]] = []
        var removed: [Int] = []
        for entry in ring where entry.seq > from && seen.insert(entry.id).inserted {
            if present.contains(entry.id) { changed.append(row(entry.id)) } else { removed.append(entry.id) }
        }
        reply["delta"] = true
        reply["epoch"] = epoch
        reply["seq"] = seq
        reply["changed"] = changed
        reply["removed"] = removed
        reply["workspaces"] = [] as [Any]
        reply["tree_revision"] = "cu-\(revision)"
        if let race = racing {
            // Made after the tree above was read, before the order below is.
            racing = nil
            let id = nextID
            nextID += 1
            order.insert(id, at: race.at ?? order.count)
            names[id] = race.name
            self.changed(id)
        }
        // The order goes out unless it is the one the pages that gave this place had.
        if paged[from] != order { reply["order"] = order }
        return reply
    }
}

/// One `daemon` channel to a ``CatchUpMac``.
final class CatchUpChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let mac: CatchUpMac
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var closed = false
    private var lists = 0
    private var firstListSince = false
    private var firstListSnapshot = false

    init(_ mac: CatchUpMac) { self.mac = mac }

    /// The first `list-workspaces` on this channel (its setup's) asked `since`.
    var setupAskedSince: Bool { lock.withLock { firstListSince } }

    /// The first `list-workspaces` on this channel (its setup's) asked for a snapshot's first page.
    var setupAskedSnapshot: Bool { lock.withLock { firstListSnapshot } }

    func send(_ data: Data) async throws {
        // A closed channel reaches no Mac.
        if lock.withLock({ closed }) { throw LinkError(code: "closed", message: "channel closed") }
        for line in data.split(separator: 0x0A) {
            guard let request = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = request["id"] as? String else { continue }
            if request["operation"] != nil {
                push(["id": id, "ok": true, "result": [String: Any]()])
                continue
            }
            switch request["cmd"] as? String {
            case "identify":
                var capabilities = ["list-workspaces-known-v1", "list-workspaces-page-v1"]
                if !mac.isOld { capabilities += ["list-workspaces-snapshot-v1", "workspace-list-delta-v1"] }
                if !mac.isOld, mac.digests { capabilities.append("list-workspaces-have-v1") }
                push(["id": id, "ok": true, "data": ["app": "cmux-tui", "version": "test", "protocol": 12, "capabilities": capabilities]])
            case "list-agents":
                push(["id": id, "ok": true, "data": ["agents": [] as [Any]]])
            case "list-workspaces":
                lock.withLock {
                    if lists == 0 {
                        firstListSince = request["since"] != nil
                        firstListSnapshot = request["snapshot"] as? Bool == true
                    }
                    lists += 1
                }
                if mac.refuses(request) {
                    push(["id": id, "ok": false, "error": ["message": "unknown field"]])
                    continue
                }
                push(["id": id, "ok": true, "data": mac.list(request)])
            default:
                push(["id": id, "ok": true, "data": [String: Any]()])
            }
        }
    }

    /// An event line from the Mac.
    func event(_ json: String) { deliver(Data((json + "\n").utf8)) }

    func receive() async throws -> Data? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if !inbox.isEmpty { continuation.resume(returning: inbox.removeFirst()) }
                else if closed { continuation.resume(returning: nil) }
                else { waiter = continuation }
            }
        }
    }

    func close(code: String, reason: String) async { finish() }

    func finish() {
        lock.withLock {
            closed = true
            waiter?.resume(returning: nil)
            waiter = nil
        }
    }

    private func push(_ object: [String: Any]) {
        guard var bytes = try? JSONSerialization.data(withJSONObject: object) else { return }
        bytes.append(0x0A)
        deliver(bytes)
    }

    private func deliver(_ data: Data) {
        lock.withLock {
            guard !closed else { return }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: data)
            } else {
                inbox.append(data)
            }
        }
    }
}

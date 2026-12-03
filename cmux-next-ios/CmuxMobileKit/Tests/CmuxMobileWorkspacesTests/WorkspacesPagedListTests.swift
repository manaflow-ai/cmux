#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list on PagedList (WS-PAGE-*, MEM-CAP, WS-9, WS-10, WS-14): its source pages the
/// whole list the Mac sends, a change costs O(changed), a burst is one list update, and the model
/// holds at most its window of rows however long the list.
@MainActor
@Suite(.serialized) struct WorkspacesPagedListTests {
    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    static func row(_ index: Int, title: String? = nil, status: WorkspaceStatus = .idle) -> WorkspacesListItem {
        let ws = Workspace(id: "w\(index)", macID: "mac-1", title: title ?? "agent \(index)", directory: "~/p\(index)",
                           branch: "main", tabs: [], lastActivityAt: now)
        return .row(WorkspaceRowModel(workspace: ws, status: status, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    /// `count` rows in Recent (`w0` first), or the given order.
    static func model(_ count: Int, order: [Int]? = nil, needs: [Int] = [], version: Int = 1) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let recent = (order ?? Array(0..<count)).filter { !needs.contains($0) }
        if !needs.isEmpty {
            model.sections.append(ListSectionIDs(id: "needs", items: ["title.needs"] + needs.map { WorkspacesListModel.rowID("w\($0)") }))
            model.items["title.needs"] = .title("Needs You")
            for index in needs { model.items[WorkspacesListModel.rowID("w\(index)")] = row(index, status: .needsYou) }
        }
        model.sections.append(ListSectionIDs(id: "recent", items: recent.map { WorkspacesListModel.rowID("w\($0)") }))
        for index in recent { model.items[WorkspacesListModel.rowID("w\(index)")] = row(index) }
        model.version = version
        return model
    }

    /// Lets the model's coalesced flush and any disk reads land.
    private func settle() async {
        for _ in 0..<6 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func ids(_ feed: WorkspacesListFeed) -> [String] { feed.model.items.map(\.id) }

    // MARK: Paging

    @Test func aLongListPagesInFromItsFirstPage() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(500), stamp: 1)
        // The first page is on hand: the list's first frame draws it.
        #expect(feed.model.phase == .loaded)
        #expect(feed.model.items.count == 40)
        #expect(feed.model.edge == .more)
        var pages = 0
        while feed.model.edge == .more, pages < 30 {
            await feed.model.loadMore()
            pages += 1
        }
        // Every workspace exactly once, in the list's order (WS-PAGE-3).
        #expect(ids(feed) == (0..<500).map { WorkspacesListModel.rowID("w\($0)") })
        #expect(pages == 12)
        #expect(feed.model.edge == .end)
    }

    @Test func aNewRowPastTheRowsReadWaitsForItsPageAndOneInsideLandsAtOnce() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(100), stamp: 1)
        // A new workspace at the top of Recent: inside the run read, it shows at once.
        var model = Self.model(101, order: [100] + Array(0..<100))
        model.version = 2
        feed.publish(model, stamp: 2)
        await settle()
        #expect(ids(feed).first == WorkspacesListModel.rowID("w100"))
        #expect(feed.model.items.count == 41)
        // One past the rows read (the end of a list not read to its end): its page brings it.
        model = Self.model(102, order: [100] + Array(0..<100) + [101])
        model.version = 3
        feed.publish(model, stamp: 3)
        await settle()
        #expect(!ids(feed).contains(WorkspacesListModel.rowID("w101")))
        while feed.model.edge == .more { await feed.model.loadMore() }
        #expect(ids(feed).last == WorkspacesListModel.rowID("w101"))
        #expect(Set(ids(feed)).count == 102)
    }

    @Test func aRowIntoNeedsYouMovesWithItsTitleAndNothingElse() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 300)
        feed.publish(Self.model(200), stamp: 1)
        feed.publish(Self.model(200, needs: [150], version: 2), stamp: 2)
        await settle()
        let shown = ids(feed)
        #expect(Array(shown.prefix(3)) == ["title.needs", WorkspacesListModel.rowID("w150"), WorkspacesListModel.rowID("w0")])
        #expect(shown.count == 201)
        let sections = WorkspacesListFeed.sections(feed.model.items)
        #expect(sections.map(\.id) == ["needs", "recent"])
        #expect(sections[0].items.count == 2)
    }

    /// Review of #73366 (High): a row from a page not read yet that moves into Needs You lands
    /// there with its title, and the page read stays (it was all removed).
    @Test func aRowFromAPageNotReadYetIntoNeedsYouKeepsThePageRead() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(200), stamp: 1)
        #expect(feed.model.items.count == 40)
        feed.publish(Self.model(200, needs: [150], version: 2), stamp: 2)
        await settle()
        let shown = ids(feed)
        #expect(Array(shown.prefix(3)) == ["title.needs", WorkspacesListModel.rowID("w150"), WorkspacesListModel.rowID("w0")])
        #expect(shown.count == 42)
        #expect(feed.source.listedIDs == shown)
        // The next page reads on from the run's last row: w40 onward, each row once.
        await feed.model.loadMore()
        await settle()
        #expect(ids(feed).count == 82)
        #expect(ids(feed).last == WorkspacesListModel.rowID("w79"))
        #expect(Set(ids(feed)).count == ids(feed).count)
    }

    /// A row from an unread page that moves into the middle of the rows read lands there; the rows
    /// around it stay.
    @Test func aRowFromAPageNotReadYetIntoTheMiddleLandsThere() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(200), stamp: 1)
        let order = Array(0..<20) + [150] + Array(20..<150) + Array(151..<200)
        feed.publish(Self.model(200, order: order, version: 2), stamp: 2)
        await settle()
        let shown = ids(feed)
        #expect(shown.count == 41)
        #expect(shown[20] == WorkspacesListModel.rowID("w150"))
        #expect(shown.last == WorkspacesListModel.rowID("w39"))
    }

    /// A held row that moves far down (past more than a page of rows not read) leaves the rows
    /// held; the rows above it stay, and its page lists it again where it is.
    @Test func aHeldRowMovedFarDownWaitsForItsPage() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(200), stamp: 1)
        let order = Array(0..<5) + Array(6..<180) + [5] + Array(180..<200)
        feed.publish(Self.model(200, order: order, version: 2), stamp: 2)
        await settle()
        let shown = ids(feed)
        #expect(!shown.contains(WorkspacesListModel.rowID("w5")))
        #expect(shown.first == WorkspacesListModel.rowID("w0"))
        while feed.model.edge == .more { await feed.model.loadMore() }
        #expect(ids(feed) == order.map { WorkspacesListModel.rowID("w\($0)") })
    }

    /// Review r2 of #73366 (High): in a list read to its end, more than a page of rows opening in the
    /// middle (a fold, a group) or arriving at the top (a second Mac) all land, and nothing is lost.
    @Test(arguments: [0, 60])
    func aCompleteListTakesMoreThanAPageOfNewRowsAnywhere(at: Int) async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(120), stamp: 1)
        while feed.model.edge == .more { await feed.model.loadMore() }
        #expect(feed.model.edge == .end)
        let added = Array(1000..<1045)
        let order = Array(0..<at) + added + Array(at..<120)
        var model = Self.model(165, order: order, version: 2)
        for index in added { model.items[WorkspacesListModel.rowID("w\(index)")] = Self.row(index) }
        feed.publish(model, stamp: 2)
        await settle()
        #expect(ids(feed) == order.map { WorkspacesListModel.rowID("w\($0)") })
        #expect(feed.source.listedIDs == ids(feed))
    }

    /// Review r3 of #73366: a row that ended a page and moved far down ends a later page too; the
    /// list still reads to its true end (a row id as the cursor stopped the model at the repeat).
    @Test func aRowEndingTwoPagesStillReadsToTheEnd() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(200), stamp: 1)
        await settle()
        let order = Array(0..<39) + Array(40..<199) + [39, 199]
        feed.publish(Self.model(200, order: order, version: 2), stamp: 2)
        await settle()
        var reads = 0
        while feed.model.edge == .more, reads < 20 {
            await feed.model.loadMore()
            await settle()
            reads += 1
        }
        #expect(ids(feed) == order.map { WorkspacesListModel.rowID("w\($0)") })
        #expect(feed.model.edge == .end)
    }

    /// A page asked for before a restart reads nothing and leaves the new list's rows alone.
    @Test func aPageFromBeforeARestartReadsNothing() async throws {
        let source = WorkspacesListSource(pageSize: 10)
        _ = source.publish(Self.feedRows(30))
        let first = try #require(source.firstPageNow())
        let stale = try #require(first.nextCursor)
        source.restart()
        _ = source.publish(Self.feedRows(30))
        _ = source.firstPageNow()
        let page = try await source.page(after: stale)
        #expect(page.items.isEmpty)
        #expect(page.nextCursor == nil)
        #expect(source.heldCount == 10)
    }

    static func feedRows(_ count: Int) -> [WorkspacesListEntry] {
        WorkspacesListFeed().entries(model(count))
    }

    /// A held row that moved up past many rows is one change, not one per row it passed.
    @Test func aRowMovedUpIsOneChange() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 200)
        feed.publish(Self.model(200), stamp: 1)
        await settle()
        let sent = feed.changesSent
        let order = [150] + Array(0..<150) + Array(151..<200)
        feed.publish(Self.model(200, order: order, version: 2), stamp: 2)
        await settle()
        #expect(feed.changesSent - sent == 1)
        #expect(ids(feed) == order.map { WorkspacesListModel.rowID("w\($0)") })
    }

    /// Every row the list held goes (another team): the new rows are read from a first page.
    @Test func everyRowGoneStartsAgainFromAFirstPage() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 40)
        feed.publish(Self.model(100), stamp: 1)
        let models = feed.models
        var other = WorkspacesListModel()
        other.sections = [ListSectionIDs(id: "recent", items: (500..<600).map { WorkspacesListModel.rowID("w\($0)") })]
        for index in 500..<600 { other.items[WorkspacesListModel.rowID("w\(index)")] = Self.row(index) }
        other.version = 2
        feed.publish(other, stamp: 2)
        await settle()
        #expect(feed.models == models + 1)
        #expect(ids(feed) == (500..<540).map { WorkspacesListModel.rowID("w\($0)") })
    }

    @Test func longestIncreasingFindsTheRowsThatKeptTheirOrder() {
        #expect(WorkspacesListSource.longestIncreasing([]) == [])
        #expect(WorkspacesListSource.longestIncreasing([0, 1, 2]) == [0, 1, 2])
        // 30 moved to the top: every other row kept its order.
        #expect(WorkspacesListSource.longestIncreasing([3, 0, 1, 2]) == [1, 2, 3])
        #expect(WorkspacesListSource.longestIncreasing([0, 2, 3, 1, 4]).count == 4)
    }

    /// Review of #73366 (High): Reveal in List of a row on a page not read yet, with the reader at
    /// the top: the pages down to it are read and the window centers on it.
    @Test func bringingAFarRowIntoTheWindowReadsDownToIt() async {
        let feed = WorkspacesListFeed(window: 200, pageSize: 40)
        feed.publish(Self.model(5000), stamp: 1)
        feed.model.reading(WorkspacesListModel.rowID("w0"))
        let target = WorkspacesListModel.rowID("w3000")
        #expect(feed.bringIntoWindow(target))
        await settle()
        #expect(feed.source.holds(target))
        #expect(ids(feed).contains(target))
        #expect(feed.model.valuesInMemory <= 200 + 40)
        #expect(!feed.bringIntoWindow("no-such-row"))
    }

    /// The page draws the list on every store change; the section runs are built once per change
    /// of the rows the model shows, and a changed row's new value is in the next ones.
    @Test func sectionRunsAreBuiltOncePerChangeOfTheRowsShown() async {
        let feed = WorkspacesListFeed(window: 200, pageSize: 40)
        feed.publish(Self.model(100), stamp: 1)
        await settle()
        let first = feed.sections(feed.model.items)
        let built = feed.sectionsBuilt
        for _ in 0..<5 { _ = feed.sections(feed.model.items) }
        #expect(feed.sectionsBuilt == built)
        #expect(first.map(\.items.count) == feed.sections(feed.model.items).map(\.items.count))
        var model = Self.model(100, version: 2)
        model.items[WorkspacesListModel.rowID("w3")] = Self.row(3, title: "renamed")
        feed.publish(model, stamp: 2)
        await settle()
        let after = feed.sections(feed.model.items)
        #expect(feed.sectionsBuilt == built + 1)
        let row = after.flatMap(\.items).first { $0.id == WorkspacesListModel.rowID("w3") }
        if case .row(let value)? = row?.kind {
            #expect(value.workspace.title == "renamed")
        } else {
            Issue.record("w3 is not in the sections")
        }
    }

    // MARK: O(changed) and bursts

    @Test func aPatchedModelHashesOnlyItsChangedRows() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 600)
        feed.publish(Self.model(500), stamp: 1)
        let before = feed.source.rehashed
        var patched = Self.model(500, version: 2)
        let changed = WorkspacesListModel.rowID("w7")
        patched.items[changed] = Self.row(7, title: "renamed")
        patched.patchedFrom = 1
        patched.patchedItems = [changed]
        feed.publish(patched, stamp: 2)
        // One row's hash computed, one change sent (WS-10: rows touched per event = 1 for 500 rows).
        #expect(feed.source.rehashed - before == 1)
        #expect(feed.changesSent == 1)
        await settle()
        #expect(feed.model.items.first { $0.id == changed }.map { entry -> String? in
            if case .row(let row) = entry.kind { return row.workspace.title }
            return nil
        } == "renamed")
    }

    @Test func aThousandEditsInOneTurnAreOneListUpdate() async {
        let feed = WorkspacesListFeed(window: 1000, pageSize: 600)
        feed.publish(Self.model(500), stamp: 1)
        await settle()
        let flushes = feed.model.flushes
        for edit in 0..<1000 {
            var model = Self.model(500, version: 2 + edit)
            model.items[WorkspacesListModel.rowID("w\(edit % 500)")] = Self.row(edit % 500, title: "edit \(edit)")
            feed.publish(model, stamp: 2 + edit)
        }
        await settle()
        // WS-14: one apply for the burst.
        #expect(feed.model.flushes - flushes == 1)
    }

    @Test func theSameModelTwiceIsOnePublish() {
        let feed = WorkspacesListFeed()
        feed.publish(Self.model(50), stamp: 1)
        let published = feed.source.published
        feed.publish(Self.model(50), stamp: 1)
        #expect(feed.source.published == published)
    }

    // MARK: Memory (MEM-CAP, WS-PAGE-31)

    @Test func tenThousandRowsHoldAtMostTheWindowScrolledToTheEndAndBack() async {
        let window = 200
        let feed = WorkspacesListFeed(window: window, pageSize: 40)
        feed.publish(Self.model(10_000), stamp: 1)
        var most = feed.model.valuesInMemory
        var steps = 0
        // To the end: the reader follows the rows the list shows, as the list reports it.
        while (feed.model.edge == .more || feed.model.edge == .loading), steps < 2000 {
            if let last = feed.model.items.last { feed.model.reading(last.id) }
            await feed.model.loadMore()
            await settle()
            most = max(most, feed.model.valuesInMemory)
            steps += 1
        }
        #expect(feed.model.total == 10_000)
        #expect(feed.model.items.last?.id == WorkspacesListModel.rowID("w9999"))
        // And back to the top, from disk.
        steps = 0
        while feed.model.newerEdge != .end, steps < 2000 {
            if let first = feed.model.items.first { feed.model.reading(first.id) }
            feed.model.loadNewer()
            await settle()
            most = max(most, feed.model.valuesInMemory)
            steps += 1
        }
        #expect(feed.model.items.first?.id == WorkspacesListModel.rowID("w0"))
        #expect(feed.model.lostRows == 0)
        // At every step, at most the window (and a page landing past it) in memory.
        #expect(most <= window + 40)
    }

    @Test func aRowChangedWhileOnDiskShowsItsNewValueWhenItComesBack() async {
        let feed = WorkspacesListFeed(window: 120, pageSize: 40)
        feed.publish(Self.model(1000), stamp: 1)
        while feed.model.edge == .more || feed.model.edge == .loading {
            if let last = feed.model.items.last { feed.model.reading(last.id) }
            await feed.model.loadMore()
            await settle()
        }
        // w3 is on disk now; the Mac renames it.
        #expect(!ids(feed).contains(WorkspacesListModel.rowID("w3")))
        var model = Self.model(1000, version: 2)
        model.items[WorkspacesListModel.rowID("w3")] = Self.row(3, title: "renamed while away")
        feed.publish(model, stamp: 2)
        await settle()
        #expect(feed.bringIntoWindow(WorkspacesListModel.rowID("w3")))
        await settle()
        let back = feed.model.items.first { $0.id == WorkspacesListModel.rowID("w3") }
        if case .row(let row)? = back?.kind {
            #expect(row.workspace.title == "renamed while away")
        } else {
            Issue.record("w3 did not come back into the window")
        }
    }

    // MARK: Search (WS-5, WS-PAGE-29)

    @Test func aSearchIsItsOwnListAndClearingItGivesBackTheRowBeingRead() async {
        let feeds = WorkspacesFeeds()
        feeds.main.publish(Self.model(300), stamp: 1)
        let search = feeds.feed(searching: true, reading: WorkspacesListModel.rowID("w20"))
        #expect(search !== feeds.main)
        // A second look while searching is the same results list; the place read at the start stays.
        #expect(feeds.feed(searching: true, reading: WorkspacesListModel.rowID("w0")) === search)
        search.publish(Self.model(3, order: [1, 2, 3]), stamp: 2)
        // The list's rows are untouched by the search.
        #expect(feeds.main.model.items.count == 40)
        #expect(feeds.endSearch() == WorkspacesListModel.rowID("w20"))
        #expect(feeds.search == nil)
        #expect(feeds.feed(searching: false, reading: nil) === feeds.main)
    }

    // MARK: Folds

    @Test func entriesCarryTheirSectionAndAFoldDrawsItsCurrentLine() {
        let feed = WorkspacesListFeed()
        let model = Self.model(3, needs: [1])
        let rows = feed.entries(model)
        #expect(rows.map(\.section) == ["needs", "needs", "recent", "recent"])
        #expect(rows.map(\.id) == ["title.needs", WorkspacesListModel.rowID("w1"), WorkspacesListModel.rowID("w0"),
                                   WorkspacesListModel.rowID("w2")])
    }
}
#endif

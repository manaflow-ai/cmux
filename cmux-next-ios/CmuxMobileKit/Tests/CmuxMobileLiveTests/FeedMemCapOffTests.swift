#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileFeed
@testable import CmuxMobileLive

/// MEM-CAP with the Feed hidden (`FeedGate` off, #73886): the coordinator gives the store no spill and
/// no archive, and the store, the coordinator and the list behave as the merge base's do. Everything
/// MEM-CAP adds (the newer spill, the head, `onHeadChange`, the scan, the sliding window, the list's
/// edge requests and head insert) is reached only through a spill.
@MainActor
@Suite(.serialized) struct FeedMemCapOffTests {
    static func event(_ index: Int) -> FeedItem { FeedSpillTests.item(index, ask: index % 97 == 0) }

    /// The store with no spill: the shipped window (its newest `memoryLimit` events and every older
    /// open ask), nothing on disk, no head, no page to read, the "N new" count and a memory warning
    /// as the base store did them.
    @Test func withoutASpillTheStoreIsTheMergeBases() {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(nil)
        var heads = 0
        store.onHeadChange = { heads += 1 }
        for start in stride(from: 0, to: 3000, by: 500) { store.mergeHistory((start..<start + 500).map(Self.event)) }
        let asks = (0..<2500).filter { $0 % 97 == 0 }.reversed().map { "e\($0)" }
        let window = (2500..<3000).reversed().map { "e\($0)" }
        #expect(store.items.map(\.id) == window + asks)
        #expect(store.olderOnDisk == 0 && store.newerOnDisk == 0 && !store.hasNewerOnDisk)
        #expect(store.rowsHeld() == store.items.count)
        #expect(store.newestRows == store.items)
        #expect(!store.loadOlder() && !store.scanOlder() && !store.showHead() && !store.showsHead)

        // Live events at the top, a late one in the window, one older than the window: as the base did.
        for index in 3000..<3010 { store.insert(Self.event(index), atTop: true) }
        #expect(store.items.first?.id == "e3009")
        #expect(store.items.count == window.count + asks.count)
        var late = Self.event(2995)
        late.id = "late"
        store.insert(late, atTop: false)
        #expect(store.unseenNewIDs == ["late"])
        var old = Self.event(1)
        old.id = "old"
        store.insert(old, atTop: false)
        #expect(store.item(id: "old") == nil)
        #expect(store.unseenNewIDs == ["late"], "an event the window dropped counts as new")
        store.clearUnseen()
        #expect(store.unseenNewIDs.isEmpty)
        #expect(heads == 0, "the head changed with no spill")

        // Filters see the window only; one chosen at the top reads nothing.
        store.filter = .finished
        #expect(store.visibleItems.allSatisfy { FeedFilter.finished.matches($0) })
        #expect(!store.loadOlder() && !store.scanOlder() && !store.isLoadingOlder && !store.isLoadingNewer)
        store.filter = .all
        store.restoreWindow()
        #expect(store.items.count == window.count + asks.count)

        // Mark All as Read and a memory warning: the base's.
        store.markAllRead()
        #expect(store.items.allSatisfy { $0.isRead })
        store.relieveMemoryPressure()
        let kept = store.items.prefix(FeedStore.pressureLimit)
        #expect(store.items.count == FeedStore.pressureLimit + store.items.dropFirst(FeedStore.pressureLimit).count)
        #expect(store.items.dropFirst(FeedStore.pressureLimit).allSatisfy { $0.needsYou && !$0.isDone })
        #expect(kept.first?.id == "e3009")
        #expect(heads == 0)
    }

    /// The coordinator with the Feed hidden sets no spill and no head save: the store stays at the
    /// shipped window however many events come, and a live event never schedules an archive save.
    @Test func aHiddenFeedGivesTheStoreNoSpillAndNoHeadSave() {
        let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
        ServiceStub.install(host: host) { _ in nil }
        let clock = LinkTestClock()
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-memcap-off-\(UUID().uuidString)")
        let feedStore = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        let live = LiveCoordinator(
            store: AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory()),
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: "user-\(UUID().uuidString)", deviceName: "iPhone", transport: .wireGuard, dialer: MockDialer(fail: false),
            feedStore: feedStore, snapshots: LiveSnapshotStore(directory: directory), clock: clock,
            watchesConnectivity: false, feedOverride: false
        )
        defer {
            live.stop()
            clock.stop()
        }
        #expect(feedStore.onHeadChange == nil, "a hidden Feed saves its head")
        feedStore.mergeHistory((0..<1500).map(Self.event))
        #expect(feedStore.olderOnDisk == 0, "a hidden Feed spilled \(feedStore.olderOnDisk) events to disk")
        #expect(feedStore.items.count == FeedStore.memoryLimit + (0..<1000).filter { $0 % 97 == 0 }.count)
        #expect(!feedStore.loadOlder())
    }

    /// The list over a store with no spill: a fold line opened below the list's top commits as the
    /// merge base's does (animated, the rows above it where they were), and the list asks for no page
    /// and puts no head in.
    @Test func aFoldOpenedBelowTheTopWithNoSpillIsTheMergeBases() async throws {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(nil)
        // 60 events, each its own chat but e40...e44, one chat: e44 leads a stack standing for e40...e43.
        store.mergeHistory((0..<60).map { index in
            var item = FeedReadBackPillTests.item(index)
            if (40..<45).contains(index) { item.tabID = "stack" }
            return item
        })
        let control = FeedListControl()
        let list = FeedListController(context: FeedRowContext(store: store), swipe: FeedSwipeCoordinator(), control: control)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let table = try #require(list.collectionView)
        func update() { list.update(items: store.visibleItems, header: AnyView(EmptyView()), signature: AnyHashable(0), headerContent: AnyHashable(0)) }
        func quiet() async {
            var calm = 0
            var deadline = AwakeDeadline(.seconds(60))
            while calm < 6, deadline.hasTimeLeft() {
                update()
                window.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(16)) // test: one display frame for the list to lay out
                calm = list.hasPendingWork ? 0 : calm + 1
            }
        }
        update()
        await quiet()
        let rowsBefore = table.numberOfRows(inSection: 1)
        // The reader a few screens down, the fold line on screen.
        let source = table.dataSource as? UITableViewDiffableDataSource<FeedListController.Section, String>
        let head = try #require(source?.indexPath(for: "e44"))
        table.scrollToRow(at: head, at: .middle, animated: false)
        window.layoutIfNeeded()
        await quiet()
        let reader = try #require(FeedReadBackPillTests.topRow(table))
        let readerY = try #require(source?.indexPath(for: reader).map { table.rectForRow(at: $0).minY - table.contentOffset.y })
        list.setStack(head: "e44", expanded: true)
        await quiet()
        #expect(table.numberOfRows(inSection: 1) == rowsBefore + 4, "the stack did not open: \(table.numberOfRows(inSection: 1)) rows")
        let after = source?.indexPath(for: reader).map { table.rectForRow(at: $0).minY - table.contentOffset.y }
        #expect(after.map { abs($0 - readerY) <= 0.5 } == true, "the row above the fold line moved from \(readerY) to \(after.map { "\($0)" } ?? "gone")")
        #expect(list.edgeLog.isEmpty, "the list asked for pages with no spill: \(list.edgeLog)")
        #expect(!store.showsHead && store.newerOnDisk == 0 && store.olderOnDisk == 0)
    }
}
#endif

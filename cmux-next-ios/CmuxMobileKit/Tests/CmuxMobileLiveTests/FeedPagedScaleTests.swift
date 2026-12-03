#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit

/// The Feed on PagedList at any length (MEM-CAP, FEED-12): the list does work for the rows on screen and a
/// bounded overscan, never for the whole list, and what it holds in memory is capped.
/// - 1,000 and 10,000 events given to the list: the rows laid out on the main thread and the cells made are the
///   same few at both lengths (within 10%).
/// - 10,000 events into the Feed's store: the store keeps its window (`FeedStore.memoryLimit`) and spills the
///   rest to disk, and the list holds no more rows than the window, with the older edge open for the rest.
@MainActor @Suite(.serialized) struct FeedPagedScaleTests {
    static let layoutBudget = 80
    static let cellBudget = 60

    /// Event `index`: a body of one to four lines, so rows differ in height, each from its own chat.
    static func item(_ index: Int) -> FeedItem {
        let lines = (0 ... index % 4).map { "Line \($0) of event \(index): the agent finished a step." }
        var item = FeedListPlanTests.item("e\(index)", lines.joined(separator: "\n"), ago: Double(index))
        item.tabID = "t\(index)"
        return item
    }

    struct Host: View {
        let model: FeedPagedModel
        var body: some View {
            FeedEventsList(model: model) { EmptyView() } pill: { _ in EmptyView() }
        }
    }

    struct Run: CustomStringConvertible {
        var laidOut = 0, held = 0, shown = 0, cells = 0
        var description: String { "laidOut=\(laidOut) held=\(held) shown=\(shown) cells=\(cells)" }
    }

    static func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        for child in view.subviews {
            if let list = collectionView(in: child) { return list }
        }
        return nil
    }

    /// Lays the window out until the list shows `rows` event rows (bounded), then counts.
    static func settle(_ window: UIWindow, _ model: FeedPagedModel) async -> Run {
        var run = Run()
        let deadline = Date().addingTimeInterval(30)
        var quiet = 0
        while Date() < deadline, quiet < 4 {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
            let list = collectionView(in: window)
            let shown = list.map { list in (0 ..< list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) } } ?? 0
            quiet = shown > 0 && shown == run.shown ? quiet + 1 : 0
            run.shown = shown
            run.cells = list?.subviews.filter { $0 is UICollectionViewCell }.count ?? 0
        }
        run.laidOut = model.rowsLaidOut
        run.held = model.rows.count
        return run
    }

    func run(_ n: Int) async -> Run {
        let model = FeedPagedModel(store: FeedStore(items: []))
        model.update((0 ..< n).map { Self.item($0) })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: Host(model: model))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        return await Self.settle(window, model)
    }

    static func flat(_ a: Int, _ b: Int) -> Bool { abs(a - b) <= max(3, max(a, b) / 10) }

    @Test func workIsForTheRowsOnScreenAtAnyLength() async {
        let small = await run(1_000)
        let large = await run(10_000)
        print("FEED-PAGED-COUNTS n=1000 {\(small)} n=10000 {\(large)}")
        for (n, r) in [(1_000, small), (10_000, large)] {
            #expect(r.held == n, "n=\(n): the list was given \(n) rows and holds \(r.held)")
            #expect(r.shown >= n, "n=\(n): the list shows \(r.shown) cells for \(n) rows")
            #expect(r.laidOut <= Self.layoutBudget, "n=\(n): \(r.laidOut) rows laid out on the main thread")
            #expect(r.cells <= Self.cellBudget, "n=\(n): \(r.cells) cells made")
        }
        #expect(Self.flat(small.laidOut, large.laidOut), "layouts \(small.laidOut) vs \(large.laidOut)")
        #expect(Self.flat(small.cells, large.cells), "cells \(small.cells) vs \(large.cells)")
    }

    /// MEM-CAP: 10,000 events from the Mac leave the window in memory and the rest on disk; the list holds
    /// the window's rows, and its older edge reads the rest back as the reader nears the end.
    @Test func tenThousandEventsHoldTheWindow() async {
        let store = FeedStore(items: [])
        store.useSpill(FeedSpillTests.spill())
        defer { store.useSpill(nil) }
        let before = TickFootprint.bytes()
        for index in 0 ..< 10_000 { store.insert(Self.item(index), atTop: true) }
        let model = FeedPagedModel(store: store)
        model.update(store.visibleItems)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: Host(model: model))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let run = await Self.settle(window, model)
        let grew = TickFootprint.bytes() - before
        print("FEED-PAGED-MEMCAP events=10000 window=\(store.items.count) onDisk=\(store.olderOnDisk) \(run) footprintGrowth=\(grew / 1024) KiB")
        #expect(store.items.count <= FeedStore.memoryLimit, "the store holds \(store.items.count) events")
        #expect(run.held <= FeedStore.memoryLimit, "the list holds \(run.held) rows")
        #expect(store.olderOnDisk >= 10_000 - FeedStore.memoryLimit, "\(store.olderOnDisk) events on disk")
        #expect(model.olderEdge == .more, "the older edge reads the rest back")
        #expect(run.laidOut <= Self.layoutBudget, "\(run.laidOut) rows laid out on the main thread")
    }
}
#endif

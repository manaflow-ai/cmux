#if os(iOS)
@testable import CmuxMobileFeed
import CmuxMobileMarkdown
import Foundation
import SwiftUI
import Testing
import UIKit

/// The Feed holds a bounded number of web views (each live `WKWebView` is its own
/// `com.apple.WebKit.WebContent` process, about 13 MB): only rows the list shows on screen hold
/// one, and a row that leaves the screen gives its own back at once.
///
/// On 2026-11-29 a FeedNewPillTapUITests run held 4,481 WebContent processes (58 GB) in one
/// simulator: XCTest's accessibility walk asks UIKit for a prepared cell for every row
/// (`_createPreparedCellForRowAtIndexPath:willDisplay:`), each math row's cell took a new web view
/// from the pool, and nothing gave it back while the walk (and the table's reuse queue) kept the
/// cell: the only way back was `prepareForReuse`, which runs when a cell is dequeued again.
@MainActor @Suite(.serialized) struct FeedWebEngineBoundTests {
    static var renderer: WebMarkdownRenderer { .shared }
    static let bound = WebMarkdownRenderer.engineCap

    /// A body only the web renderer draws (inline math), different for every row.
    static func mathItem(_ index: Int) -> FeedItem {
        let body = "Step \(index): the backoff follows $d_n = \\min(d_{\\max}, d_0 2^n)$ with jitter, "
            + "so retry \(index) waits about $\(index % 9 + 1)\\,\\text{s}$."
        var item = FeedListPlanTests.item("m\(index)", body, ago: Double(index))
        // Each event from its own chat, so no rows fold into a stack.
        item.tabID = "t\(index)"
        return item
    }

    @MainActor struct Rig {
        let list: FeedListController
        let window: UIWindow
        var table: UITableView { list.collectionView! }
    }

    static func rig(rows n: Int, height: CGFloat = 874) async -> Rig {
        let list = FeedListController(context: FeedRowContext(store: FeedStore(items: [])), swipe: FeedSwipeCoordinator(),
                                      control: FeedListControl())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: height))
        window.rootViewController = FeedCollectionController(collection: list.makeView())
        window.makeKeyAndVisible()
        list.update(items: (0 ..< n).map { mathItem($0) }, header: AnyView(EmptyView()), signature: AnyHashable(0),
                    headerContent: AnyHashable(0))
        await FeedVisibleRowsTests.settle(window, list, rows: n)
        await idle(window, seconds: 0.4)
        return Rig(list: list, window: window)
    }

    /// Lets the run loop turn (layout, the list's settle task, web view callbacks) for `seconds`.
    static func idle(_ window: UIWindow, seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Event rows the table shows on screen (every row here has a web body).
    static func visibleWebRows(_ table: UITableView) -> Int {
        (table.indexPathsForVisibleRows ?? []).filter { $0.section == 1 && table.bounds.intersects(table.rectForRow(at: $0)) }.count
    }

    static func webHost(in view: UIView) -> WebMarkdownUIView? {
        if let host = view as? WebMarkdownUIView { return host }
        for subview in view.subviews { if let host = webHost(in: subview) { return host } }
        return nil
    }

    /// The cell's body holds a web view.
    static func holdsWebView(_ cell: UITableViewCell) -> Bool { webHost(in: cell)?.isShowing == true }

    /// What UIKit's accessibility does for a row XCTest (or VoiceOver) asks about: a prepared cell for it, made
    /// through the data source and announced to `willDisplay`, whether or not the row is on screen.
    static func accessibilityCell(_ table: UITableView, _ indexPath: IndexPath) -> UITableViewCell? {
        let selector = NSSelectorFromString("_createPreparedCellForRowAtIndexPath:willDisplay:")
        if table.responds(to: selector) {
            typealias Prepare = @convention(c) (UITableView, Selector, NSIndexPath, Bool) -> Unmanaged<UITableViewCell>?
            let prepare = unsafeBitCast(table.method(for: selector), to: Prepare.self)
            return prepare(table, selector, indexPath as NSIndexPath, true)?.takeUnretainedValue()
        }
        guard let source = table.dataSource else { return nil }
        let cell = source.tableView(table, cellForRowAt: indexPath)
        table.delegate?.tableView?(table, willDisplay: cell, forRowAt: indexPath)
        return cell
    }

    // MARK: Accessibility walk

    /// XCTest's snapshot (and VoiceOver, Voice Control, Switch Control) walks every row: the cells it gets for
    /// rows off screen hold no web view, and the app never holds more than the bound.
    @Test func anAccessibilityWalkOfEveryRowMakesNoWebViews() async {
        let n = 48
        let rig = await Self.rig(rows: n)
        defer { rig.window.isHidden = true }
        Self.renderer.resetPeak()
        let before = Self.renderer.census
        var kept: [UITableViewCell] = []
        for row in 0 ..< n {
            if let cell = Self.accessibilityCell(rig.table, IndexPath(row: row, section: 1)) { kept.append(cell) }
        }
        await Self.idle(rig.window, seconds: 0.5)
        let after = Self.renderer.census
        let onScreen = Set(rig.table.visibleCells.map(ObjectIdentifier.init))
        let offScreenHolders = kept.filter { !onScreen.contains(ObjectIdentifier($0)) && Self.holdsWebView($0) }.count
        let visible = Self.visibleWebRows(rig.table)
        print("WEBBOUND ax-walk rows=\(n) visible=\(visible) kept=\(kept.count) offScreenHolders=\(offScreenHolders) before{\(before)} after{\(after)}")
        #expect(kept.count == n, "the walk got \(kept.count) cells for \(n) rows")
        #expect(offScreenHolders == 0, "\(offScreenHolders) cells the walk built for rows off screen hold a web view")
        #expect(after.peak <= Self.bound, "\(after.peak) web views alive at once (bound \(Self.bound)): \(after)")
        #expect(after.held <= visible, "\(after.held) web views held by hosts with \(visible) web rows on screen: \(after)")
        kept.removeAll()
    }

    // MARK: Long scroll

    /// Scrolling through many web rows, pausing so they settle: the rows on screen hold web views, nothing else
    /// does, and the app never holds more than the bound.
    @Test func aLongScrollHoldsOnlyTheRowsOnScreen() async {
        let n = 150
        let rig = await Self.rig(rows: n)
        defer { rig.window.isHidden = true }
        Self.renderer.resetPeak()
        let table = rig.table
        var worst = ""
        var step = 0
        while table.contentOffset.y + table.bounds.height < table.contentSize.height - 1 {
            step += 1
            table.setContentOffset(CGPoint(x: 0, y: table.contentOffset.y + 380), animated: false)
            rig.window.layoutIfNeeded()
            // Every third step the Feed rests long enough to settle (150 ms without a scroll).
            await Self.idle(rig.window, seconds: step % 3 == 0 ? 0.35 : 0.03)
            let census = Self.renderer.census
            let visible = Self.visibleWebRows(table)
            if census.live > Self.bound || census.held > visible, worst.isEmpty {
                worst = "step \(step) y=\(Int(table.contentOffset.y)): \(census) visible=\(visible)"
            }
        }
        await Self.idle(rig.window, seconds: 0.4)
        let end = Self.renderer.census
        let visible = Self.visibleWebRows(table)
        print("WEBBOUND long-scroll rows=\(n) steps=\(step) visible=\(visible) end{\(end)} first-over{\(worst)}")
        #expect(step > 20, "the scroll took \(step) steps")
        #expect(worst.isEmpty, "over the bound or held off screen: \(worst)")
        #expect(end.peak <= Self.bound, "\(end.peak) web views alive at once (bound \(Self.bound)): \(end)")
        #expect(end.held <= visible, "\(end.held) web views held with \(visible) web rows on screen: \(end)")
    }

    // MARK: Why they outlived their cells

    /// A row that leaves the screen gives its web view back then, not when the table next reuses its cell: a
    /// cell parked in the reuse queue (or kept by an accessibility walk) is never dequeued again on time.
    @Test func aRowThatLeavesTheScreenGivesItsWebViewBack() async {
        let rig = await Self.rig(rows: 30)
        defer { rig.window.isHidden = true }
        let table = rig.table
        // The settled Feed: its rows on screen render their web bodies.
        let shown = table.visibleCells.filter(Self.holdsWebView)
        #expect(!shown.isEmpty, "no row on screen holds a web view after the Feed settled")
        // The Feed gets shorter (no new row comes in to reuse a cell): the rows below its new bottom leave.
        rig.window.frame.size.height = 260
        await Self.idle(rig.window, seconds: 0.4)
        let onScreen = Set(table.visibleCells.map(ObjectIdentifier.init))
        let departed = shown.filter { !onScreen.contains(ObjectIdentifier($0)) }
        let stillHolding = departed.filter(Self.holdsWebView).count
        let census = Self.renderer.census
        let visible = Self.visibleWebRows(table)
        print("WEBBOUND leave shown=\(shown.count) departed=\(departed.count) stillHolding=\(stillHolding) visible=\(visible) {\(census)}")
        #expect(!departed.isEmpty, "no row left the screen")
        #expect(stillHolding == 0, "\(stillHolding) of \(departed.count) cells that left the screen still hold a web view")
        #expect(census.held <= visible, "\(census.held) web views held with \(visible) web rows on screen: \(census)")
    }

    /// Not the cause: nothing but a row's cell keeps its web view alive (no retain cycle through the script
    /// message handler, the navigation delegate or a JavaScript callback). When the Feed and its cells go, every
    /// web view they held is deallocated, and its WebContent process with it.
    @Test func whenTheCellsGoTheirWebViewsGo() async {
        // Web views other suites' Feeds still hold (none once rows give theirs back).
        let before = Self.renderer.census.held
        var rig: Rig? = await Self.rig(rows: 20)
        let held = Self.renderer.census.held
        #expect(held > before, "no web view held after the Feed settled")
        rig?.window.isHidden = true
        rig?.window.rootViewController = nil
        rig = nil
        let deadline = Date().addingTimeInterval(8)
        var census = Self.renderer.census
        while census.held > before, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            census = Self.renderer.census
        }
        print("WEBBOUND teardown heldBefore=\(before) heldWithFeed=\(held) {\(census)}")
        #expect(census.held <= before, "\(census.held - before) web views still alive with no Feed: \(census)")
    }

    // MARK: Measuring ahead

    /// Heights measured ahead of display use one web view, the measurer, however many are queued.
    @Test func measuringAheadUsesOneWebView() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        Self.renderer.resetPeak()
        let before = Self.renderer.census
        let width: CGFloat = 342
        let bodies = (0 ..< 24).map { "Measure \($0) (\(UUID().uuidString)): $x_\($0) = \\frac{a}{b}$ and some words after it." }
        Self.renderer.prefetchHeights(bodies, style: .body, width: width)
        let deadline = Date().addingTimeInterval(30)
        var measured = 0
        while Date() < deadline {
            measured = bodies.filter { Self.renderer.cachedHeight(markdown: $0, style: .body, width: width) != nil }.count
            if measured == bodies.count { break }
            await Self.idle(window, seconds: 0.05)
        }
        let after = Self.renderer.census
        print("WEBBOUND measure queued=\(bodies.count) measured=\(measured) before{\(before)} after{\(after)}")
        #expect(measured == bodies.count, "measured \(measured) of \(bodies.count) bodies")
        #expect(after.measuring <= 1)
        #expect(after.peak - before.live <= 1, "measuring made \(after.peak - before.live) web views: \(after)")
    }

    /// A web row the table prefetches (about a screen ahead of a scroll) is measured then, so it scrolls in at
    /// its own height: when its web view attaches and paints, the row does not change height.
    @Test func aRowPrefetchedAheadScrollsInAtItsHeight() async throws {
        let rig = await Self.rig(rows: 60)
        defer { rig.window.isHidden = true }
        let table = rig.table
        Self.renderer.resetPeak()
        let target = 40
        let paths = (34 ... 46).map { IndexPath(row: $0, section: 1) }
        rig.list.tableView(table, prefetchRowsAt: paths)
        // The measurer works through them while the reader stays where they are.
        await Self.idle(rig.window, seconds: 4)
        let measuredPeak = Self.renderer.census
        rig.list.scrollTo(id: "m\(target)", animated: false)
        await Self.idle(rig.window, seconds: 0.05)
        let path = IndexPath(row: target, section: 1)
        let arrived = table.rectForRow(at: path).height
        // It settles, its web view attaches, renders and reports its height.
        await Self.idle(rig.window, seconds: 2.5)
        let attached = table.cellForRow(at: path).map(Self.holdsWebView) ?? false
        let settledHeight = table.rectForRow(at: path).height
        print("WEBBOUND prefetch arrived=\(arrived) settled=\(settledHeight) attached=\(attached) measure{\(measuredPeak)}")
        #expect(attached, "the row on screen holds no web view after it settled")
        #expect(abs(arrived - settledHeight) <= 0.5, "the row scrolled in at \(arrived) pt and changed to \(settledHeight) pt when its web body painted")
        #expect(measuredPeak.peak <= Self.bound)
    }
}
#endif
